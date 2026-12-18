import Foundation
import AMSMB2
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 本补丁的边界（务必先读）
//
// 这个文件的目标是**显著降低**后台/前台切换、断开与在飞请求交叉时的
// use-after-free 概率，而**不是彻底消除**：
//
// - AMSMB2 4.0.3 的 `SMB2Client.wait_for_reply`（AMSMB2/Context.swift:364-384）
//   在超时后把 Swift 栈上的 `CBData` 指针留在 libsmb2 的未完成 PDU 上；
//   之后同一 context 上的任何 `smb2_service` 都可能解引用这块已销毁的栈内存。
// - 本文件通过「串行闸门 + 传输错误整条退役保活」保证 app 层不会再 service
//   这些 context；但 AMSMB2 内部仍有三条路径不受 app 控制：
//   1) `SMB2FileHandle.deinit`（AMSMB2/FileHandle.swift:118-124）在读写超时后
//      仍直接 `smb2_close_async` + `wait_for_reply`；
//   2) `connectShare` 的 echo 回退（AMSMB2/AMSMB2.swift:245-253）失败后替换
//      `client`，旧 `SMB2Client` 释放时可能 service 残留 echo PDU；
//   3) `listShares` 内部的 `with(shareName:)` defer（AMSMB2/AMSMB2.swift:1483-1497）
//      在 handler 抛错时会 `try? client.disconnect()`，这次 disconnect 本身
//      可能先于 app 层拿到控制权而 service 残留 PDU。
//
// 因此：零闪退需要 AMSMB2 把 `CBData` 改为随 PDU 生命周期持有（上游修复），
// 本文件只能把「app 可控制的所有释放路径」收紧到不可能触发 deinit 二次
// disconnect。发布说明/提交信息必须保留这一表述。

/// A share advertised by the server (SMB `shareEnum`). `comment` is the
/// server-side remark, often empty; `name` is what `connectShare` expects.
struct RemoteShare: Identifiable, Hashable, Sendable {
    let name: String
    let comment: String

    var id: String { name.lowercased() }
    var displayName: String {
        let remark = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return remark.isEmpty ? name : "\(name) — \(remark)"
    }
}

/// A file or folder on the SMB server.
struct RemoteEntry: Identifiable, Hashable {
    let path: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?

    var id: String { path }

    /// Lower-cased extension without the dot ("epub", "pdf", …).
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    var isBookFile: Bool {
        ["epub", "pdf"].contains(fileExtension)
    }
}

/// `attributesOfItem` 的最小投影：墓碑探测只关心「是不是空文件」与「什么时候写的」。
/// 不直接暴露 `[URLResourceKey: Any]`，避免 Sendable 与调用方的类型耦合。
struct RemoteFileAttributes: Equatable {
    let byteCount: Int64
    let modifiedAt: Date?
}

enum SMBClientError: LocalizedError {
    case notConfigured
    case connectionFailed(String)
    case authenticationFailed(String)
    case timeout(String)
    /// 本次调用**没有真正发起建连**：被传输失败退避窗口或饱和恢复闸拦截。
    /// 这是合成错误，不能被当成「一次新的传输失败」再推进退避（P0-1 自锁的根因）。
    case attemptSuppressed(String)
    case notFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message): return "连接失败：\(message)"
        case .authenticationFailed(let message): return "登录失败：\(message)"
        case .timeout(let message): return "连接超时：\(message)"
        case .attemptSuppressed(let message): return message
        case .notFound(let path): return "找不到 \(path)"
        case .ioFailed(let message): return "读写失败：\(message)"
        }
    }

    /// Message without the Chinese prefix, for composing longer hints.
    var detail: String {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message), .authenticationFailed(let message),
             .timeout(let message), .ioFailed(let message), .attemptSuppressed(let message):
            return message
        case .notFound(let path):
            return "找不到 \(path)"
        }
    }
}

/// `writeAtomically` 失败路径的纯决策层：不碰 SMB，可直接单测。
///
/// 核心不变量：只有**确认读到过旧内容**才允许删目标文件。
/// 读旧内容超时/断线时无法判断服务器上有没有旧记录，必须当作「未知」原样失败，
/// 不能降级成「没有旧内容」—— 否则 rename 失败后删旧会把主记录彻底弄丢且无备份。
enum AtomicWritePolicy {
    /// 写临时文件之前，读旧内容的结果。
    enum Prior: Equatable {
        /// 读到了旧内容（可能为空文件）。
        case content(Data)
        /// 服务器明确回答目标不存在（首次写）。
        case missing
        /// 读超时/断线：无法确认旧内容是否存在。
        case failed
    }

    /// 删旧之后第二次 rename 之前，失败发生在哪一步。
    enum Step: Equatable {
        case deleteTarget
        case retryMove
    }

    /// 第一次 rename 失败后的走向。
    enum Fallback: Equatable {
        /// rename 成功，无需回滚。
        case complete
        /// 没有确认过的旧内容：禁止删目标，只清 temp 后抛错。
        case abortKeepingTarget
        /// 旧内容已确认存在：允许删旧再改名。
        case deleteTargetThenRetry
    }

    /// 删旧/二次改名失败后怎么收尾。
    enum Recovery: Equatable {
        /// 写回这份旧内容（previous 存在时）。
        case restore(Data)
        /// 没有可写回的副本：不碰目标，只清 temp（previous 不存在时不能删）。
        case keepTarget
    }

    /// 读旧内容失败时必须在写 temp 之前中止，保留原文件。
    static func shouldAbortBeforeWrite(_ prior: Prior) -> Bool {
        prior == .failed
    }

    static func fallback(for prior: Prior, moveFailed: Bool) -> Fallback {
        guard moveFailed else { return .complete }
        switch prior {
        case .content:
            return .deleteTargetThenRetry
        case .missing, .failed:
            // 目标不存在或状态未知：删旧既无收益又可能丢记录。
            return .abortKeepingTarget
        }
    }

    /// 删旧失败或二次改名失败后，能写回的旧内容。两条路径都必须写回，
    /// 因为 removeFile 报错时服务器可能已经删掉了目标。
    static func recovery(after step: Step, prior: Prior) -> Recovery {
        // 删旧失败与二次改名失败都要写回：removeFile 报错时服务器可能已经删掉了目标。
        switch (step, prior) {
        case (_, .content(let data)):
            return .restore(data)
        case (_, .missing), (_, .failed):
            return .keepTarget
        }
    }
}

/// `restoreFile` 的强制重连预算：一次回滚最多强制重连 1 次（第一次写回），
/// 之后回到普通退避。避免 NAS 不可达时一次失败写入放大 4–8 条退役会话。
enum AtomicRestorePolicy {
    static let forceReconnectBudget = 1
    static func shouldForceReconnect(attempt: Int) -> Bool {
        attempt < forceReconnectBudget
    }
}

// MARK: - Serialized connection access

/// 闸门排队失败：超时（前面有个操作卡住了）或任务被取消。
enum SMBOperationGateError: LocalizedError, Equatable {
    case timedOut(waited: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let waited):
            return "等待服务器串行操作超时（已排队 \(Int(waited)) 秒），上一次操作可能卡住了，请稍后重试"
        }
    }
}

/// 串行闸门：同一个 `SMBClient` 上的读、写、连接与断开同一时刻只允许一个。
///
/// AMSMB2 4.0.3 的 `SMB2Manager` 用的是 **concurrent** dispatch queue
///（`attributes: .concurrent`），而 `SMB2Client.wait_for_reply` 直接调用
/// `smb2_service`，`withThreadSafeContext` 只锁住「发请求」那一小段，不覆盖
/// 等待/收包；两个操作同时跑会并发进入 libsmb2。这个闸门把整个操作（含等待
/// 回复）串行化，也是 `disconnectShare` 与在飞读请求之间唯一的同步点。
///
/// **排队必须能放弃（P1-3）**：旧实现是裸 `withCheckedContinuation` + 无上限等待队列，
/// NAS 半死时一个 60s 操作排在最前面，后面「打开书 / 读记录」的调用会一直挂到那个
/// 操作结束；SwiftUI 的 `.task` 被取消（用户退出阅读页）也不会把 waiter 移出队列，
/// 闸门放行后仍在视图销毁后执行 SMB 读并写 pending。现在：
/// - 等待有 deadline，超时抛 `SMBOperationGateError.timedOut`（确定性失败，不永久挂起）；
/// - 任务取消立刻从队列移除，抛 `CancellationError`，不再占位、不执行操作。
final class SMBOperationGate: @unchecked Sendable {
    /// 排队上限：SMB 单次操作本身按 60s 超时，排队已经超过这个时长说明前面那个
    /// 操作卡死了（NAS 休眠 / 半死），再等下去只是「永不返回」。
    static let defaultAdmissionTimeout: TimeInterval = 75

    private struct Waiter {
        let id: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private let admissionTimeout: TimeInterval
    private var busy = false
    private var admittedCount = 0
    private var nextWaiterID = 0
    private var waiters: [Waiter] = []

    init(admissionTimeout: TimeInterval = SMBOperationGate.defaultAdmissionTimeout) {
        self.admissionTimeout = admissionTimeout
    }

    /// 0 或 1：闸门不允许多个持有者。
    var inFlightCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return admittedCount
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    /// 仍在队列里等闸门的调用数：超时 / 取消必须真的把它们移除（不留幽灵 waiter）。
    var pendingWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// 取得闸门。`timeout` 为 nil 时用实例的 `admissionTimeout`。
    func acquire(timeout: TimeInterval? = nil) async throws {
        if acquireIfFree() {
            // 取到闸门那一刻任务已取消：把所有权交还给下一个等待者，不执行操作。
            if Task.isCancelled {
                release()
                throw CancellationError()
            }
            return
        }

        let waited = timeout ?? admissionTimeout
        let waiterID = allocateWaiterID()
        // 定时器与取消同权：谁先到谁把 waiter 从队列里摘掉并 resume(throwing:)。
        // 摘队列与 resume 都在锁内互斥，所以只有一条路径能 resume，不会重复恢复。
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(waited * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.abandonTimedOut(waiterID, waited: waited)
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(waiterID, continuation)
            }
        } onCancel: {
            self.abandon(waiterID, error: CancellationError())
        }

        // 排队期间被取消（取消晚于入队、早于放行）：已经拿到所有权，交还给下一个。
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    /// 同步方法里持锁，避免在 async 上下文直接调用 `NSLock.lock()`。
    private func acquireIfFree() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard busy == false else { return false }
        busy = true
        admittedCount = 1
        return true
    }

    private func allocateWaiterID() -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextWaiterID += 1
        return nextWaiterID
    }

    /// `acquireIfFree` 返回 false 与这里入队之间，release 可能刚好把闸门放空。
    /// 入队时重新检查一次：已放空就直接把所有权交给这个等待者，避免丢唤醒。
    /// 任务已取消时**不入队**：直接抛 `CancellationError`（否则会留下永不恢复的 waiter）。
    private func enqueue(_ id: Int, _ continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        guard busy else {
            busy = true
            admittedCount = 1
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(Waiter(id: id, continuation: continuation))
        lock.unlock()
    }

    /// 把某个 waiter 从队列里摘掉并用 `error` 结束它。返回 false 表示它已经不在队列里
    /// （已被 `release()` 放行，或已被别的路径摘掉）——此时**不能**再 resume。
    @discardableResult
    private func abandon(_ id: Int, error: any Error) -> Bool {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        let waiter = waiters.remove(at: index)
        lock.unlock()
        // 恢复 continuation 不能持锁：resume 会立刻把等待方放到别的线程继续跑。
        waiter.continuation.resume(throwing: error)
        return true
    }

    private func abandonTimedOut(_ id: Int, waited: TimeInterval) {
        guard abandon(id, error: SMBOperationGateError.timedOut(waited: waited)) else { return }
        NSLog(
            "Bookself: SMB 串行闸门排队超时（%.0f 秒），前面的操作没有返回，本次放弃执行",
            waited
        )
    }

    func release() {
        lock.lock()
        precondition(admittedCount == 1, "SMBOperationGate.release() without a holder")
        admittedCount = 0
        guard !waiters.isEmpty else {
            busy = false
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        // busy 保持 true：所有权直接交给下一个等待者。
        admittedCount = 1
        lock.unlock()
        next.continuation.resume()
    }
}

/// 连接建立/断开的可替换实现：生产路径直接走 AMSMB2；单测注入假实现来验证
/// 「disconnect 失败必须退役」「退役后换新连接」等生命周期行为。
/// 只覆盖建连/断开，文件操作仍直接走 `SMB2Manager`，不改变生产语义。
struct SMBConnectionHooks: @unchecked Sendable {
    var connectShare: @Sendable (SMB2Manager, String) async throws -> Void
    var disconnectShare: @Sendable (SMB2Manager, Bool) async throws -> Void
    /// 纯 TCP 可达性探测（只做 `connect()` + `close()`，不构造 SMB manager）。
    /// 生产走真实 socket；单测注入假实现。默认不可达：调用方只有在「饱和恢复闸」
    /// 或「自定义端口候选预检」才会调用它，未注入时按不可达走安全回退。
    var probeReachable: @Sendable (String, Int, TimeInterval) async -> Bool
        = { _, _, _ in false }
    /// 每个候选 URL 真正建连前的观测点（单测用来确认候选顺序与端口；
    /// 生产是空实现）。单测 bundle 不链接 AMSMB2，无法从 `SMB2Manager` 读 URL。
    var observeCandidate: @Sendable (URL) async -> Void = { _ in }

    static let live = SMBConnectionHooks(
        connectShare: { manager, share in
            try await manager.connectShare(name: share)
        },
        disconnectShare: { manager, gracefully in
            try await manager.disconnectShare(gracefully: gracefully)
        },
        probeReachable: { host, port, timeout in
            await SMBClient.tcpReachable(host: host, port: port, timeout: timeout)
        }
    )
}

/// 放弃一条 manager 前的唯一安全判定。所有「释放/断开」路径都必须经过这里。
///
/// AMSMB2 4.0.3 在 `disconnectShare` 失败时不会清空 `SMB2Manager.client`；
/// `SMB2Client.deinit` 看到仍连接就会再 `disconnect()`，重新 service 残留 PDU，
/// 正是崩溃日志里的 use-after-free。因此「断开失败」一律退役，不管错误类型。
/// 「建连失败」只有传输层错误才退役：认证/共享不存在等错误已经收到服务器响应，
/// PDU 已完成，可以安全释放。
enum ConnectionDisposal: Equatable {
    case retire
    case release

    static func afterFailedDisconnect(_ error: any Error) -> ConnectionDisposal {
        .retire
    }

    static func afterFailedConnect(_ error: any Error) -> ConnectionDisposal {
        SMBClient.shouldRetireConnection(after: error) ? .retire : .release
    }

    /// `listShares` 的临时 manager：**绝不是「无状态」的**。
    ///
    /// AMSMB2 4.0.3 的 `with(shareName:)`（AMSMB2.swift:1483-1497）会先调用
    /// `connect(shareName:)`（AMSMB2.swift:1434-1441），其中明确执行
    /// `self.client = client`；结束时只在 `defer` 里 `try? client.disconnect()`，
    /// 既不会把 `SMB2Manager.client` 置 nil，也吞掉 disconnect 是否成功。
    /// 只要 manager 仍报告已连接（`SMB2Client.fileDescriptor != -1`，
    /// Context.swift:177-187），释放它就会让 `SMB2Client.deinit`
    /// （Context.swift:24-32）再 `disconnect()` 一次，对可能已有残留 PDU 的
    /// context 再次 `smb2_service` —— 与崩溃日志同型的 use-after-free。
    ///
    /// 已断开（fd 已关闭）时释放是安全的：deinit 不会走 disconnect，
    /// 而 `smb2_destroy_context`（libsmb2/lib/init.c:310-380）先把 fd 置为
    /// `SMB2_INVALID_SOCKET` 再回调残留 PDU，`generic_handler` 的 fd 守卫
    /// （Context.swift:386-397，守卫在 388 行）会直接返回，不会解引用失效的
    /// `CBData`。
    ///
    /// 因此：连接状态必须由调用方从 manager 实测传入，不能按错误类型猜。
    static func afterStatelessUse(isConnected: Bool) -> ConnectionDisposal {
        isConnected ? .retire : .release
    }
}

/// 退役箱的纯策略：Bin 与 SMBClient 共用同一组上限，单测可直接断言。
enum RetiredConnectionBinPolicy {
    /// 上限 32（第二轮审查建议 32–64）：每条退役会话占 1 个 socket fd +
    /// 一个 libsmb2 context，32 条远低于 iOS 进程 fd 软上限；同时把「普通
    /// 抖动触顶」推迟到几乎不可能发生的次数（连接被拒/名解析失败等可安全
    /// 释放的错误根本不进箱，见 `ConnectionDisposal`）。
    static let limit = 32
    /// 触顶后仍允许的**自动**恢复尝试次数（每次都会先做一次不产生 manager 的
    /// TCP 探测）。用户显式操作（设置页测试/保存/浏览共享）不受此预算限制，
    /// 所以不存在「必须强杀重启」的死锁。
    static let autoRecoveryBudget = 16
    /// 自动恢复尝试的节流间隔（秒），按失败次数递增，封顶 5 分钟。
    static let autoRecoveryDelays: [TimeInterval] = [30, 60, 120, 240, 300]

    static func isSaturated(count: Int) -> Bool { count >= limit }

    static func autoRecoveryDelay(afterAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return autoRecoveryDelays[0] }
        return autoRecoveryDelays[min(attempt - 1, autoRecoveryDelays.count - 1)]
    }
}

/// 自定义端口候选的短期否决缓存（P1-1）。
///
/// 退役箱里「失败候选」与「成功候选」是同一次逻辑尝试的两半：先 `host:1445`
/// 超时退役 +1，再 `host:445` 成功——连接是通的，却每 30 秒永久泄漏 1 条会话，
/// 约 16 分钟把 32 条额度填满，之后正常用户的自动同步被探测/预算闸门限制。
///
/// 所以：一次 TCP 探测失败或被传输层错误否决的端口，在 TTL 内不再尝试，
/// **进程内共享**（每轮同步都新建 `SMBClient`，实例状态记不住）。TTL 到点后
/// 重新探测，NAS 换端口 / 修好防火墙仍能自动恢复。
final class CandidatePortVeto: @unchecked Sendable {
    static let shared = CandidatePortVeto()
    /// 否决有效期：10 分钟。只影响「自定义端口」这一个候选，445 回退始终可用。
    static let ttl: TimeInterval = 600

    private let lock = NSLock()
    private var entries: [String: Date] = [:]

    static func key(host: String, port: Int) -> String { "\(host.lowercased()):\(port)" }

    func veto(host: String, port: Int, now: Date = Date()) {
        lock.lock()
        entries[Self.key(host: host, port: port)] = now
        lock.unlock()
    }

    /// 端口恢复后清掉否决：一次真实成功的建连就是最强证据，不必再等 TTL 到点。
    func clear(host: String, port: Int) {
        lock.lock()
        entries[Self.key(host: host, port: port)] = nil
        lock.unlock()
    }

    func isVetoed(host: String, port: Int, now: Date = Date()) -> Bool {
        let key = Self.key(host: host, port: port)
        lock.lock()
        guard let recorded = entries[key] else {
            lock.unlock()
            return false
        }
        if now.timeIntervalSince(recorded) >= Self.ttl {
            // 过期即失效：下一次尝试重新探测。
            entries[key] = nil
            lock.unlock()
            return false
        }
        lock.unlock()
        return true
    }

    #if DEBUG
    func resetForTesting() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
    #endif
}

/// AMSMB2 4.0.3 的「超时即放弃」会在 libsmb2 里留下指向 Swift 栈上 `CBData`
/// 的未完成 PDU。连接一旦发生过传输层错误，就再也不能被 service（包括
/// `disconnectShare` 的 `wait_for_reply`）。这里用进程级强引用把这条 manager
/// 保活：既不复用、也不断开，连 `SMB2Manager`/`SMB2Client` 的 deinit 都不会
/// 触发 `disconnect()`。
///
/// 自愈设计（替代「上限 16 + 请重启 App」）：
/// - 退役会话本身**永远不能回收**：fd 仍打开且 context 上有失效回调，任何
///   service（包括 deinit 的 disconnect）都可能 UAF。app 层无法证明「无在飞
///   PDU」，因此不做 evict。
/// - 真正会退役的只剩「fd 仍有效」的传输错误（连接被拒/名解析失败/service
///   错误等会先把 context 销毁，fd 已无效，直接安全释放，不进箱）。
/// - 触顶后不再一律拒绝新建：先做纯 TCP 可达性探测（3 秒、不产生 SMB
///   manager、失败也不进箱）。可达才允许一次 SMB 建连；自动路径按
///   30s→60s→…→300s 节流，最多 `autoRecoveryBudget` 次；任何一次成功建连
///   立即清零，NAS 恢复后自动恢复。
/// - 预算用尽后只暂停**自动**新建，用户显式操作（设置页测试/保存/浏览共享）
///   仍可探测并重连，所以不存在「只能强杀重启」的死锁。
/// - 增长上界：首次触顶后自动路径最多再产生 `autoRecoveryBudget` 条；随后的
///   每个「成功恢复周期」才可能重新积累，增长与「真正的 NAS 半死事件」次数
///   成正比，而这类事件每次至少需要一次成功建连来复位。
private final class RetiredConnectionBin: @unchecked Sendable {
    static let shared = RetiredConnectionBin()
    /// 显式上限：达到后自动路径停止直接新建，改走 TCP 探测 + 限速恢复。
    static let limit = RetiredConnectionBinPolicy.limit

    /// 触顶后新建连接的准入判定（纯状态，单测可直接构造）。
    enum RecoveryAdmission: Equatable {
        /// 未饱和：正常新建。
        case notSaturated
        /// 饱和 + 自动恢复票（已通过 TCP 探测，计入预算）。
        case allowedAutomatic
        /// 饱和 + 用户显式操作（不计预算、不受节流）。
        case allowedUser
        /// 饱和 + 自动路径还在节流窗口内。
        case delayed
        /// 饱和 + 自动恢复预算用尽。
        case budgetExhausted
    }

    private let lock = NSLock()
    private var connections: [AnyObject] = []

    /// 触顶后的自动恢复状态（只在饱和时使用）。
    private var autoRecoveryAttempts = 0
    private var nextAutoRecoveryAt: Date?

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return connections.count
    }

    var isSaturated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return RetiredConnectionBinPolicy.isSaturated(count: connections.count)
    }

    var diagnostics: String {
        lock.lock()
        defer { lock.unlock() }
        return Self.diagnosticsText(count: connections.count)
    }

    static func diagnosticsText(count: Int) -> String {
        "SMB 隔离连接 \(count)/\(RetiredConnectionBinPolicy.limit)"
    }

    /// 记录一条已损坏的连接。**永远不能释放它**：`SMB2Client.deinit` 会再次
    /// `disconnect()` 中毒 context。即使触顶也只能「保活 + 停止自动新建」，不能 evict。
    func hold(_ connection: AnyObject, reason: String) {
        lock.lock()
        connections.append(connection)
        let total = connections.count
        lock.unlock()
        let diagnostics = Self.diagnosticsText(count: total)
        if total == RetiredConnectionBinPolicy.limit {
            NSLog(
                "Bookself: %@ —— 达到上限，自动新建连接改为 TCP 探测 + 限速恢复（用户手动操作不受限）。原因：%@",
                diagnostics, reason
            )
        } else if total > RetiredConnectionBinPolicy.limit {
            NSLog(
                "Bookself: %@ —— 超过上限：仅可能来自触顶前已建立/在途的连接。原因：%@",
                diagnostics, reason
            )
        } else if total == RetiredConnectionBinPolicy.limit / 2 {
            NSLog(
                "Bookself: %@ —— 预警线：再失败 %d 条将暂停自动新建连接。原因：%@",
                diagnostics, RetiredConnectionBinPolicy.limit - total, reason
            )
        } else {
            NSLog("Bookself: %@（新增一条隔离会话，原因：%@）", diagnostics, reason)
        }
    }

    // MARK: 饱和后的恢复闸

    func recoveryAdmission(userInitiated: Bool, now: Date = Date()) -> RecoveryAdmission {
        lock.lock()
        defer { lock.unlock() }
        guard RetiredConnectionBinPolicy.isSaturated(count: connections.count) else {
            return .notSaturated
        }
        if userInitiated { return .allowedUser }
        if autoRecoveryAttempts >= RetiredConnectionBinPolicy.autoRecoveryBudget {
            return .budgetExhausted
        }
        if let nextAutoRecoveryAt, now < nextAutoRecoveryAt {
            return .delayed
        }
        return .allowedAutomatic
    }

    /// TCP 探测失败：NAS 仍不可达。30 秒后再探测；不消耗建连预算（不产生 manager）。
    func noteProbeFailed(now: Date = Date()) {
        lock.lock()
        nextAutoRecoveryAt = now.addingTimeInterval(RetiredConnectionBinPolicy.autoRecoveryDelays[0])
        lock.unlock()
    }

    /// 真正要新建 manager 的恢复尝试：计预算并按次数延长下一次自动窗口。
    func noteRecoveryAttemptStarted(now: Date = Date()) {
        lock.lock()
        autoRecoveryAttempts += 1
        nextAutoRecoveryAt = now.addingTimeInterval(
            RetiredConnectionBinPolicy.autoRecoveryDelay(afterAttempt: autoRecoveryAttempts)
        )
        lock.unlock()
    }

    func noteRecoveryAttemptFinished(succeeded: Bool) {
        guard succeeded else { return }
        lock.lock()
        autoRecoveryAttempts = 0
        nextAutoRecoveryAt = nil
        lock.unlock()
    }

    /// 任何一次成功建连都视为周期恢复：清零恢复状态，后续自动路径回到正常节奏。
    func noteConnectionSuccess() {
        lock.lock()
        autoRecoveryAttempts = 0
        nextAutoRecoveryAt = nil
        lock.unlock()
    }

    #if DEBUG
    /// 仅测试：清空退役箱与恢复闸，避免饱和类用例污染同一进程里的其它测试。
    func resetForTesting() {
        lock.lock()
        connections.removeAll()
        autoRecoveryAttempts = 0
        nextAutoRecoveryAt = nil
        lock.unlock()
    }

    /// 仅测试：读过多少次「自动恢复尝试」预算（用户路径不得扣这个预算）。
    var autoRecoveryAttemptsSnapshot: Int {
        lock.lock()
        defer { lock.unlock() }
        return autoRecoveryAttempts
    }
    #endif
}

/// Async wrapper around AMSMB2. One connection is reused per share; every call
/// re-connects from the saved settings when the app has not connected yet.
actor SMBClient {
    static let shared = SMBClient()
    private let fixedSettings: ServerSettings?
    private let fixedPassword: String
    /// 这条 client 是否专供用户显式操作（下拉刷新书库 / 立即同步 / 设置保存）。
    /// 只影响饱和后的恢复闸：用户操作不受自动恢复预算/节流限制（P1-2）。
    private let userInitiatedByDefault: Bool
    /// 建连/断开的实际实现；生产为 `.live`，单测可注入假实现。
    private let connectionHooks: SMBConnectionHooks
    /// 传输失败退避表；单测注入更短的表来验证「窗口过后会真实重试」。
    private let retryBackoff: [TimeInterval]

    /// 用户显式操作作用域（P1-B）。
    ///
    /// 书库卡片「同步阅读记录」/ 冲突面板选择 / 设置页「立即同步阅读计划」这几条
    /// 入口复用的是协调器缓存里的**同一条** target（同一份 `SMBClient`），没法靠
    /// `userInitiatedByDefault` 区分。入口用 `withUserInitiated { }` 把这一段链路
    /// 包起来：作用域内发生的任何建连（含 `SidecarStore` 内部重试、`writeAtomically`
    /// 的 `.bak` 回写）都按 `allowedUser` 准入，用户在饱和态下点按钮不会收到
    /// 「自动同步已暂停」这种与他此刻操作无关的提示。
    @TaskLocal private static var userInitiatedScope = false

    /// 在「用户显式操作」作用域里执行 `body`；见 `userInitiatedScope`。
    /// IOS-P2-05（跨线契约留档，本线不动任何现有方法签名）：WS-D 会在自己的文件里
    /// 用 `extension SMBClient` 加流式上传/下载。新增扩展请**只新增方法**、不要重载
    /// 这里已有的名字（`list` / `removeFile` / `removeDirectory` / `exists` /
    /// `createDirectoryIfAbsent` / `withUserInitiated` / `normalizedPath`），同名不同
    /// 签名会让两侧调用点报 `ambiguous use`。
    static func withUserInitiated<T>(_ body: () async -> T) async -> T {
        await $userInitiatedScope.withValue(true) { await body() }
    }

    #if DEBUG
    /// 仅测试：让**内部创建**的 client（协调器 / LibraryStore / ShelfCollectionStore）
    /// 也走假连接。生产不读这个值（Release 里整段不存在）。
    static var testConnectionHooksOverride: SMBConnectionHooks?

    /// 仅测试：当前任务是否处在用户显式操作作用域里。
    static var isUserInitiatedScopeActive: Bool { userInitiatedScope }
    #endif

    init(
        settings: ServerSettings? = nil,
        password: String = "",
        userInitiatedByDefault: Bool = false,
        retryBackoff: [TimeInterval] = SMBClient.defaultRetryBackoff,
        connectionHooks: SMBConnectionHooks? = nil
    ) {
        fixedSettings = settings
        fixedPassword = password
        self.userInitiatedByDefault = userInitiatedByDefault
        self.retryBackoff = retryBackoff
        #if DEBUG
        self.connectionHooks = connectionHooks ?? Self.testConnectionHooksOverride ?? .live
        #else
        self.connectionHooks = connectionHooks ?? .live
        #endif
    }

    private struct ConnectionKey: Equatable {
        let host: String
        let port: Int
        let share: String
        let username: String
        let password: String
    }

    /// `dropConnection()` 的三态结果（第三轮 P1-N2 / REVIEW3 P1-R3-1）。
    ///
    /// 旧实现返回 `Bool`，`manager == nil` 也返回 `true`（「没有 manager 也算
    /// 断干净」）。但 `withManager` 在传输失败时会先把 manager 退役为 nil，
    /// 于是 SidecarStore 的「写失败 → disconnect() → 立即重试」会把这个
    /// `true` 当成新周期、清零退避并立刻建连 —— 一次断网被放大成会话风暴。
    ///
    /// 因此这里区分「真的断开了一条连接」与「根本没有可断开的连接」：
    /// - `.clean`：确实有一条 manager 被干净断开 → 调用方可以清零退避；
    /// - `.retiredNow`：disconnectShare 失败、manager 已进退役箱 → 保留退避并计数；
    /// - `.none`：没有 manager（例如已被传输失败退役为 nil）→ **不改动退避**。
    enum DropOutcome: Equatable {
        case clean
        case retiredNow
        case none
    }

    private var manager: SMB2Manager?
    private var activeKey: ConnectionKey?
    /// 最近一次尝试过的 key（即使随后退役/断开也保留），用于判断用户是否换了
    /// 服务器/共享：换了就是新周期，应绕过旧退避。
    private var lastAttemptKey: ConnectionKey?
    private var pendingConnect: (id: UUID, key: ConnectionKey, task: Task<Void, Error>)?

    /// 所有 AMSMB2 manager 访问的串行闸门（含连接建立与断开）。
    private let gate = SMBOperationGate()

    /// 诊断/测试用：被隔离保活的 AMSMB2 连接数 / 显式上限。
    static var retiredConnectionCount: Int { RetiredConnectionBin.shared.count }
    static var retiredConnectionLimit: Int { RetiredConnectionBin.limit }
    static var retiredConnectionDiagnostics: String { RetiredConnectionBin.shared.diagnostics }

    #if DEBUG
    /// 仅测试：清空退役箱与恢复闸，避免饱和用例污染同一进程里的其它测试。
    static func resetRetiredConnectionBinForTesting() {
        RetiredConnectionBin.shared.resetForTesting()
    }

    /// 仅测试：清空自定义端口否决缓存（P1-1），避免用例之间互相否决。
    static func resetCandidatePortVetoForTesting() {
        CandidatePortVeto.shared.resetForTesting()
    }

    /// 仅测试：注入 N 条假的「已退役会话」把 Bin 填到指定状态。
    static func fillRetiredConnectionBinForTesting(count: Int) {
        for index in 0..<count {
            RetiredConnectionBin.shared.hold(NSObject(), reason: "test-fill-\(index)")
        }
    }

    /// 仅测试：自动恢复预算的当前消耗（断言「用户路径不扣自动预算」）。
    static var autoRecoveryAttemptsForTesting: Int {
        RetiredConnectionBin.shared.autoRecoveryAttemptsSnapshot
    }

    /// 仅测试：把某个自定义端口打进否决缓存（模拟 10 分钟内的黑洞/握手失败）。
    static func vetoCandidatePortForTesting(host: String, port: Int) {
        CandidatePortVeto.shared.veto(host: host, port: port)
    }

    /// 仅测试：该自定义端口当前是否处于否决期。
    static func isCandidatePortVetoedForTesting(host: String, port: Int) -> Bool {
        CandidatePortVeto.shared.isVetoed(host: host, port: port)
    }
    #endif

    /// Short timeout while opening the connection so a wrong address fails fast.
    private let connectTimeout: TimeInterval = 20
    /// Longer timeout for file transfers on slow home servers.
    private let transferTimeout: TimeInterval = 60
    /// 饱和后的 TCP 可达性探测超时：只判断「端口是否接受连接」，不做 SMB 握手。
    static let recoveryProbeTimeout: TimeInterval = 3
    /// 自定义端口候选的建连前预检超时：比连接超时（20s）短得多，
    /// 端口被丢包时快速否决并回落到 445，而不是先等 20 秒再退役一条会话。
    static let candidateProbeTimeout: TimeInterval = 2

    /// 传输层失败后的短退避：NAS 不可达时避免前台循环每 30 秒反复建连，
    /// 每次都留下一条被隔离保活的半死连接（每条都占一个 SMB 会话 / socket）。
    private var transportFailureStreak = 0
    private var retryNotBefore: Date?

    /// 第 n 次连续传输失败后要等多久才允许自动重连（默认表，供纯策略断言）。
    static let defaultRetryBackoff: [TimeInterval] = [2, 5, 15, 30, 60]

    static func retryDelay(afterFailureCount count: Int) -> TimeInterval {
        retryDelay(afterFailureCount: count, schedule: defaultRetryBackoff)
    }

    static func retryDelay(afterFailureCount count: Int, schedule: [TimeInterval]) -> TimeInterval {
        guard count > 0, !schedule.isEmpty else { return 0 }
        return schedule[min(count - 1, schedule.count - 1)]
    }

    private func noteTransportFailure() {
        transportFailureStreak = min(transportFailureStreak + 1, 64)
        retryNotBefore = Date().addingTimeInterval(
            Self.retryDelay(afterFailureCount: transportFailureStreak, schedule: retryBackoff)
        )
    }

    private func noteConnectionReachable() {
        transportFailureStreak = 0
        retryNotBefore = nil
    }

    // MARK: Connection

    /// Connects (or reuses a live connection) to the configured share.
    /// 与其他 AMSMB2 访问共用同一把串行闸门：连接期间不会有读/写在飞。
    func connect(_ settings: ServerSettings, password: String) async throws {
        try await gate.acquire()
        defer { gate.release() }
        do {
            // 显式「测试/开始使用连接」是用户动作：不受上一次失败的退避限制，
            // 也不受饱和后的自动恢复预算/节流限制（只做一次 TCP 探测保护）。
            try await ensureConnection(
                settings, password: password, forceReconnect: true, userInitiated: true
            )
            // 能连上就清掉退避：随后即使操作失败，也按一次新的传输失败重新计数。
            noteConnectionReachable()
        } catch {
            if Self.isBackoffWorthy(error) { noteTransportFailure() }
            throw error
        }
    }

    /// 实际的「复用或替换」连接逻辑。**必须持有 `gate`**：这里会断开旧连接。
    /// `userInitiated` 仅影响饱和后的恢复闸（见 `RetiredConnectionBin`）。
    private func ensureConnection(
        _ settings: ServerSettings,
        password: String,
        forceReconnect: Bool = false,
        userInitiated: Bool = false
    ) async throws {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let share = settings.share.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !host.isEmpty else { throw SMBClientError.notConfigured }
        guard !share.isEmpty else {
            throw SMBClientError.connectionFailed("共享名称不能为空，请填写服务器上的共享名（如 personal_folder）")
        }
        guard !share.contains("/"), !share.contains("\\") else {
            throw SMBClientError.connectionFailed("共享名称只填共享本身，不要带文件夹路径")
        }

        let port = settings.port == 0 ? 445 : settings.port
        guard (1...65535).contains(port) else {
            throw SMBClientError.connectionFailed("端口 \(settings.port) 无效，应在 1–65535 之间")
        }

        let key = ConnectionKey(
            host: host.lowercased(), port: port, share: share,
            username: settings.username, password: password
        )
        if activeKey == key, manager != nil { return }
        // 已有同一个服务器的连接尝试：直接等它，不要自己再开一个。
        if let pending = pendingConnect, pending.key == key {
            try await pending.task.value
            return
        }

        // 用户改了服务器/共享/账号：旧退避属于另一台服务器，不应拦住新连接。
        let previousKey = activeKey ?? lastAttemptKey
        let keyChanged = previousKey != nil && previousKey != key

        // 断开的失败会 retire + 由后续 startConnection 决定退避；这里只看「换 key」。
        _ = await dropConnection()
        try await startConnection(
            key: key,
            forceReconnect: forceReconnect || keyChanged,
            userInitiated: userInitiated
        )
    }

    /// 串行化连接建立：并发调用同一个服务器时共用一个进行中的连接任务。
    /// 直接并行 `openConnection` 会各自建一个 SMB2Manager，输的那一路连接
    /// 泄漏，并且会把 `manager` 覆盖成另一条 socket。
    private func startConnection(
        key: ConnectionKey,
        forceReconnect: Bool = false,
        userInitiated: Bool = false
    ) async throws {
        if activeKey == key, manager != nil { return }
        if let pending = pendingConnect {
            if pending.key == key {
                try await pending.task.value
                return
            }
            // Wait out an in-flight connection to another server before replacing it.
            _ = try? await pending.task.value
        }

        // 触顶后不再「一律拒绝」：先做不产生 SMB manager 的 TCP 探测，可达才
        // 继续，自动路径限速；NAS 恢复后自动恢复（详见 RetiredConnectionBin）。
        // 已有 manager 上的操作不走这里，所以「复用最后健康连接」不受影响。
        let isRecoveryAttempt = try await Self.admitNewConnection(
            host: key.host, port: key.port,
            userInitiated: userInitiated,
            probe: connectionHooks.probeReachable
        )
        var didOpen = false
        defer {
            if isRecoveryAttempt {
                RetiredConnectionBin.shared.noteRecoveryAttemptFinished(succeeded: didOpen)
            }
        }
        // 退避只作用于「建连」：已有连接上的操作不受影响（withManager 入口不再检查）。
        // 显式重试（withManager 的换新连接重试、SidecarStore 的 disconnect 后重试）
        // 通过 forceReconnect 豁免。
        //
        // P0-1：这里抛的是**合成错误**（本次根本没有发起 TCP/SMB 尝试）。调用方
        // 必须用 `.attemptSuppressed` 识别它，不能再 `noteTransportFailure()` ——
        // 否则 30s 被动轮询 < 60s 退避上限，每轮都把窗口再推后 60s，自动同步
        // 会永久卡死到重启。
        if !forceReconnect, let retryNotBefore, Date() < retryNotBefore {
            throw SMBClientError.attemptSuppressed(
                "与服务器的连接刚刚中断，自动重试已暂停，请稍后重试（本次没有发起新的连接尝试）"
            )
        }

        // 过退避闸之后才真正发起建连：这才是「一次自动恢复尝试」，计入预算并按次数节流。
        if isRecoveryAttempt, !userInitiated {
            RetiredConnectionBin.shared.noteRecoveryAttemptStarted()
        }

        lastAttemptKey = key
        let id = UUID()
        let task = Task {
            try await self.openConnection(key: key, userInitiated: userInitiated)
        }
        pendingConnect = (id, key, task)
        defer {
            if pendingConnect?.id == id { pendingConnect = nil }
        }
        try await task.value
        didOpen = true
        RetiredConnectionBin.shared.noteConnectionSuccess()
    }

    /// Opens candidate URLs: `host:port` first for non-default ports, then the
    /// plain host. AMSMB2 4.x forwards the port to libsmb2, so the second
    /// attempt only matters when the server rejects the custom port.
    ///
    /// P1-1：自定义端口候选先做**纯 TCP 预检**。端口被防火墙丢包（SYN 黑洞）时
    /// `connectShare` 会一直等到超时才失败 → 该 manager 退役 +1，随后 445 成功：
    /// 连接完全正常的用户也会**每 30 秒泄漏一条**退役会话（≈16 分钟填满 32 条）。
    /// 预检不构造 manager，失败也不进退役箱；被否决的端口写进 `CandidatePortVeto`
    /// （TTL 内不再尝试），既不再泄漏也不再让每次尝试白等一个超时。
    ///
    /// `userInitiated`：用户显式操作（设置页「测试连接」/ 重新保存设置 / 立即同步）
    /// 跳过否决缓存——他自己刚修好 NAS，不该被我们 10 分钟前的缓存挡住；仍然保留
    /// 2 秒 TCP 预检，黑洞端口不会又白等 20 秒超时。
    private func openConnection(key: ConnectionKey, userInitiated: Bool) async throws {
        let candidates = Self.candidateURLs(host: key.host, port: key.port)
        guard !candidates.isEmpty else {
            throw SMBClientError.connectionFailed("服务器地址格式不对，请填 IP 或主机名（如 192.168.1.20）")
        }

        var failure: SMBClientError?
        /// 这次**真的**对自定义端口发起过建连（构造了 manager 并 connectShare）。
        /// 错误文案必须据此区分「试过但没成」与「否决期内根本没试」——旧文案
        /// 一律说「已尝试端口 X」，在被否决时是假话。
        var attemptedCustomPort = false
        for url in candidates {
            // 自定义端口预检/否决：只对「非 445 + 有回退候选」生效，默认端口不探测。
            let customPort: Int? = url.port.flatMap { $0 == 445 ? nil : $0 }
            if let candidatePort = customPort, candidates.count > 1 {
                guard await candidateSurvivesPrecheck(
                    host: key.host, port: candidatePort, userInitiated: userInitiated
                ) else {
                    continue
                }
            }
            await connectionHooks.observeCandidate(url)
            let credential = URLCredential(
                user: key.username, password: key.password, persistence: .forSession
            )
            guard let newManager = SMB2Manager(url: url, credential: credential) else {
                failure = .connectionFailed("无法创建到 \(key.host) 的 SMB 连接")
                continue
            }
            if customPort != nil { attemptedCustomPort = true }
            newManager.timeout = connectTimeout
            do {
                try await connectionHooks.connectShare(newManager, key.share)
                // 端口通了：之前那条否决记录已失效，别让它再挡下一次自动同步。
                if let candidatePort = customPort {
                    CandidatePortVeto.shared.clear(host: key.host, port: candidatePort)
                }
                newManager.timeout = transferTimeout
                manager = newManager
                activeKey = key
                return
            } catch {
                // 超时/断线会在 libsmb2 留下悬空回调；这种半死连接不能
                // `disconnectShare`，直接隔离保活。认证/配置错误已收到响应，可正常释放。
                Self.apply(
                    ConnectionDisposal.afterFailedConnect(error),
                    to: newManager, error: error, context: "connectShare"
                )
                failure = Self.mapConnection(error, share: key.share)
                // 这个自定义端口在传输层就失败：TTL 内不再尝试，避免下一次同步周期
                // 重复「先超时退役一条，再回落 445 成功」的固定泄漏。
                if let candidatePort = customPort,
                   candidates.count > 1,
                   Self.shouldRetireConnection(after: error) {
                    CandidatePortVeto.shared.veto(host: key.host, port: candidatePort)
                }
            }
        }

        if let failure {
            if key.port != 445, candidates.count > 1, case .connectionFailed(let message) = failure {
                if attemptedCustomPort {
                    throw SMBClientError.connectionFailed(
                        "\(message)（已尝试端口 \(key.port)，服务器可能只接受默认端口 445）"
                    )
                }
                // 自定义端口在否决期 / TCP 预检无响应：这次根本没对它发起建连，
                // 不能对用户说「已尝试端口 X」（那是假诊断）。
                throw SMBClientError.connectionFailed(
                    "\(message)（自定义端口 \(key.port) 暂无 TCP 响应，本次未尝试它，已改用默认端口 445；端口恢复后会自动再试）"
                )
            }
            throw failure
        }
        throw SMBClientError.connectionFailed("连不上 \(key.host)")
    }

    /// 自定义端口候选能否进入建连（P1-1）：TTL 内被否决的直接跳过（连 manager 都
    /// 不构造），否则做一次纯 TCP 探测；探测失败即否决该端口并回落到 445。
    /// 探测失败**不产生 any manager**，因此不增加退役箱计数。
    ///
    /// `userInitiated == true` 时跳过否决缓存（仍探测），让用户在修好 NAS 后能立刻
    /// 重试被否决过的自定义端口，不必等 10 分钟 TTL。
    private func candidateSurvivesPrecheck(
        host: String, port: Int, userInitiated: Bool
    ) async -> Bool {
        let vetoed = CandidatePortVeto.shared.isVetoed(host: host, port: port)
        if vetoed, !userInitiated { return false }
        if vetoed {
            NSLog(
                "Bookself: 用户显式操作，跳过自定义端口 %@ 的否决缓存，重新探测一次",
                String(port)
            )
        }
        let cleaned = Self.sanitizedHost(host)
        let reachable = await connectionHooks.probeReachable(
            cleaned, port, Self.candidateProbeTimeout
        )
        if !reachable {
            CandidatePortVeto.shared.veto(host: host, port: port)
            NSLog(
                "Bookself: 自定义端口 %@ 无 TCP 响应，本次直接尝试默认端口 445",
                String(port)
            )
        }
        return reachable
    }

    /// 断开当前连接，返回三态结果（`@discardableResult`：大多数调用方只关心
    /// 「断开动作」本身；需要区分退避语义的调用方（SidecarStore 重试前）应读取返回值）。
    ///
    /// 只有 **`.clean`（真的断干净）** 才算新周期、清零退避。
    /// `.retiredNow`（disconnectShare 失败，manager 已退役保活 +1）保留退避并计数；
    /// `.none`（manager 已因传输失败退役为 nil，没有可断开的连接）**绝不**清零退避。
    /// 旧语义「显式 disconnect 一律清零退避」已废弃：它让 SidecarStore 的
    /// 「失败 → disconnect → 立即重试」绕过退避，把一次断网放大成会话风暴。
    @discardableResult
    func disconnect() async -> DropOutcome {
        do {
            try await gate.acquire()
        } catch {
            // 排队超时 / 任务取消：这次没有进入 manager，也**没有断开任何东西**。
            // 返回 `.none`（「无可断开的连接」）最保守：它不会把退避清零，也不会把
            // 「失败 → disconnect → 立即重试」变成一次新的建连周期。
            NSLog("Bookself: 断开连接前等不到串行闸门：\\(error.localizedDescription)")
            return .none
        }
        defer { gate.release() }
        let outcome = await dropConnection()
        switch outcome {
        case .clean:
            noteConnectionReachable()
        case .retiredNow:
            noteTransportFailure()
        case .none:
            break
        }
        return outcome
    }

    // MARK: Shares

    /// Lists the shares advertised to this account. Works **without** a share name:
    /// Settings uses it to let the user browse a server before knowing the share.
    ///
    /// AMSMB2 connects to `IPC$` internally and runs `shareEnum`; no long-lived
    /// connection is kept here, so this never disturbs the share connection used
    /// for reading books.
    func listShares(settings: ServerSettings? = nil, password: String? = nil) async throws -> [RemoteShare] {
        let target: ServerSettings
        let secret: String
        if let fixedSettings {
            target = settings ?? fixedSettings
            secret = password ?? fixedPassword
        } else if let settings {
            target = settings
            secret = password ?? ""
        } else {
            let active = await MainActor.run {
                let store = ServerSettingsStore.shared
                return (store.settings, store.password)
            }
            target = active.0
            secret = active.1
        }

        let host = target.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw SMBClientError.notConfigured }
        let port = target.port == 0 ? 445 : target.port
        guard (1...65535).contains(port) else {
            throw SMBClientError.connectionFailed("端口 \(target.port) 无效，应在 1–65535 之间")
        }
        let candidates = Self.candidateURLs(host: host, port: port)
        guard !candidates.isEmpty else {
            throw SMBClientError.connectionFailed("服务器地址格式不对，请填 IP 或主机名（如 192.168.1.20）")
        }

        // 浏览共享是用户显式操作：饱和后不受自动恢复的预算/节流限制，但同样
        // 先做一次纯 TCP 探测，服务器不可达时快速失败且不产生半死会话。
        let isRecoveryAttempt = try await Self.admitNewConnection(
            host: host, port: port,
            userInitiated: true,
            probe: connectionHooks.probeReachable
        )
        var succeeded = false
        defer {
            if isRecoveryAttempt {
                RetiredConnectionBin.shared.noteRecoveryAttemptFinished(succeeded: succeeded)
            }
        }

        var failure: SMBClientError?
        for url in candidates {
            // P1-1 / P2-1：自定义端口先做纯 TCP 预检。浏览共享被取消时每次
            // 取消都退役一条会话已经够糟，不能再叠加「黑洞端口超时退役 +1」。
            // 浏览共享是用户显式操作：被否决过的端口也要重新试一次（见 openConnection）。
            if let candidatePort = url.port, candidatePort != 445, candidates.count > 1 {
                guard await candidateSurvivesPrecheck(
                    host: host, port: candidatePort, userInitiated: true
                ) else {
                    continue
                }
            }
            let credential = URLCredential(
                user: target.username, password: secret, persistence: .forSession
            )
            guard let manager = SMB2Manager(url: url, credential: credential) else {
                failure = .connectionFailed("无法创建到 \(host) 的 SMB 连接")
                continue
            }
            manager.timeout = connectTimeout
            do {
                let shares = try await manager.listShares(enumerateHidden: false)
                succeeded = true
                // AMSMB2 的 `with(shareName:)` 在 `do` 块里**先回调 completion，
                // 最后才执行 `defer { try? client.disconnect() }`（AMSMB2.swift:
                // 1483-1497），所以刚返回时 manager 往往仍显示已连接。给 defer
                // 一个短窗口：disconnect 正常完成会关闭 fd，此时释放安全；超过
                // 窗口仍连接则按「可能残留 PDU」退役保活，绝不交给 deinit。
                //
                // 取舍（REVIEW3 P2-R3-2）：250ms 是启发式窗口，不是安全边界。
                // 慢 NAS/忙碌时 defer disconnect 可能超过 250ms，这次浏览共享
                // 会保守退役一条本来健康的会话并永久占 1 条额度。这里选择
                // 「宁可退役、绝不误放」：误放会触发 SMB2Client.deinit 的二次
                // service（UAF 闪退），额度问题可用 UI 诊断/二段式回收缓解；
                // 把窗口调大只会让设置页「浏览共享」更慢，调小会增加误退役，
                // 都不能改变正确性，因此暂不调整。
                //
                // P2-1：等待改条件轮询（一旦实测断开立即结束，最多 250ms），
                // 且**取消时用不可取消等待补满剩余窗口**。旧写法
                // `try? await Task.sleep` 吞掉 CancellationError —— 用户下滑关闭
                // sheet 时等待近似 0ms，随后按「仍连接」把一条健康会话退役。
                _ = await Self.waitUntilDisconnected(
                    isConnected: { Self.managerIsConnected(manager) },
                    sleep: { try await Task.sleep(nanoseconds: $0) },
                    sleepUncancellable: { await Self.sleepUncancellable($0) }
                )
                Self.disposeStatelessManager(manager, error: nil, context: "listShares")
                return shares
                    .filter { share in
                        let name = share.name
                        return !name.isEmpty && !name.hasSuffix("$")
                            && name.caseInsensitiveCompare("IPC$") != .orderedSame
                    }
                    .map { RemoteShare(name: $0.name, comment: $0.comment) }
                    .sorted { lhs, rhs in
                        let result = lhs.name.localizedStandardCompare(rhs.name)
                        if result == .orderedSame { return lhs.comment < rhs.comment }
                        return result == .orderedAscending
                    }
            } catch {
                // 失败路径的 defer（若已安装）在 catch 之前执行完毕，连接状态
                // 已稳定：fd 仍有效一律退役；已断开才允许安全释放。
                Self.disposeStatelessManager(manager, error: error, context: "listShares")
                if Self.shouldRetireConnection(after: error) { noteTransportFailure() }
                // 自定义端口传输层失败：TTL 内不再尝试（与 openConnection 一致）。
                if let candidatePort = url.port, candidatePort != 445, candidates.count > 1,
                   Self.shouldRetireConnection(after: error) {
                    CandidatePortVeto.shared.veto(host: host, port: candidatePort)
                }
                failure = Self.mapConnection(error, share: "")
            }
        }

        if let failure {
            if port != 445, candidates.count > 1, case .connectionFailed(let message) = failure {
                throw SMBClientError.connectionFailed(
                    "\(message)（已尝试端口 \(port)，服务器可能只接受默认端口 445）"
                )
            }
            throw failure
        }
        throw SMBClientError.connectionFailed("连不上 \(host)")
    }

    /// 断开当前连接。**只能在持有 `gate` 时调用**：`disconnectShare` 与在飞
    /// 读请求并发会触发 AMSMB2 的回调上下文 use-after-free（后台→前台闪退）。
    ///
    /// 关键：AMSMB2 4.0.3 的 `disconnectShare` 失败时**不会**清空
    /// `SMB2Manager.client`，manager 释放后 `SMB2Client.deinit` 会再次
    /// `disconnect()` 并 service 残留 PDU。因此只要 disconnect 失败（无论是
    /// ETIMEDOUT、ENOTCONN 还是未知错误），一律退役保活，绝不置 nil 交给 deinit。
    ///
    /// - Returns: 三态 `DropOutcome`（见该枚举注释）：
    ///   - `.clean` = 确实断开了一条干净连接；
    ///   - `.retiredNow` = disconnectShare 失败、manager 已退役保活；
    ///   - `.none` = 没有 manager，没有可断开的连接（**不能**据此清零退避）。
    ///
    /// 仅供 `SMBClient` 内部（已持有 gate）与单测直接调用。
    func dropConnection() async -> DropOutcome {
        guard let manager else {
            activeKey = nil
            return .none
        }
        self.manager = nil
        activeKey = nil
        do {
            try await connectionHooks.disconnectShare(manager, true)
            return .clean
        } catch {
            Self.apply(
                ConnectionDisposal.afterFailedDisconnect(error),
                to: manager, error: error, context: "disconnect"
            )
            return .retiredNow
        }
    }

    /// Returns the live manager, connecting from saved settings on first use.
    private func currentManager(
        forceReconnect: Bool = false,
        userInitiated: Bool? = nil
    ) async throws -> SMB2Manager {
        let settings: ServerSettings
        let password: String
        if let fixedSettings {
            settings = fixedSettings
            password = fixedPassword
        } else {
            (settings, password) = await MainActor.run {
                let store = ServerSettingsStore.shared
                return (store.settings, store.password)
            }
        }
        guard settings.isConfigured else { throw SMBClientError.notConfigured }
        // 总是走 ensureConnection：设置里换了服务器/共享/账号时，旧连接会在这里
        // 被换掉。旧实现只要 `manager != nil` 就直接复用，用户在设置里改了服务器后
        // 仍会读到上一台服务器的内容。调用方（withManager）已持有 gate。
        //
        // 准入路径：显式实参 > client 默认值 > 当前是否处在用户点按的作用域里。
        // 第三条是 P1-B：卡片「同步阅读记录」/ 冲突选择 / 设置页「立即同步阅读计划」
        // 复用协调器缓存的自动 target，靠作用域才不会被饱和闸门当成自动同步挡住。
        try await ensureConnection(
            settings, password: password,
            forceReconnect: forceReconnect,
            userInitiated: userInitiated ?? (userInitiatedByDefault || Self.userInitiatedScope)
        )
        guard let manager else { throw SMBClientError.notConfigured }
        return manager
    }

    /// Runs an operation under the serial gate; rebuilds on a fresh connection
    /// once if the socket died.
    ///
    /// 退避不在这里拦截：已有连接上的操作必须照常执行；只有 `startConnection`
    /// 新建连接时才看 `retryNotBefore`，显式重试通过 `forceReconnect` 豁免。
    ///
    /// `userInitiated`：这次操作是否由用户显式发起（下拉刷新书库 / 立即同步 /
    /// 设置保存）。饱和后的恢复闸会让用户操作走 `allowedUser`，不受自动恢复
    /// 预算/节流限制；传 nil 用 client 自身的默认值（P1-2）。
    func withManager<T>(
        forceReconnect: Bool = false,
        userInitiated: Bool? = nil,
        _ operation: (SMB2Manager) async throws -> T
    ) async throws -> T {
        // 排队可被超时（`SMBOperationGateError.timedOut`）和任务取消（`CancellationError`）
        // 打断（P1-3）：这两种失败都发生在进入 manager 之前，不推进退避、不退役连接。
        try await gate.acquire()
        defer { gate.release() }

        let manager: SMB2Manager
        do {
            manager = try await currentManager(
                forceReconnect: forceReconnect, userInitiated: userInitiated
            )
        } catch let error as SMBClientError {
            switch error {
            case .timeout, .connectionFailed: noteTransportFailure()
            // 合成错误：本次没有真实建连，不推进退避，也不清零已有计数。
            case .attemptSuppressed: break
            default: noteConnectionReachable()
            }
            throw error
        } catch {
            let mapped = Self.mapConnection(error, share: activeKey?.share ?? "")
            switch mapped {
            case .timeout, .connectionFailed: noteTransportFailure()
            default: noteConnectionReachable()
            }
            throw mapped
        }

        do {
            let result = try await operation(manager)
            noteConnectionReachable()
            return result
        } catch {
            guard Self.shouldRetireConnection(after: error) else {
                // 服务器有响应（例如文件不存在 / 权限不足）：连接本身是好的。
                noteConnectionReachable()
                throw error
            }
            // AMSMB2 4.0.3 的读回调上下文是栈上的 `CBData`：`wait_for_reply`
            // 超时后它已经随栈销毁，但 libsmb2 仍把指针留在未完成的读 PDU 上。
            // 之后任何 `smb2_service`（最典型的就是我们原来立刻执行的
            // `dropConnection()` → `disconnectShare` 的 graceful 等待）收到迟到
            // 的读回复都会解引用这个失效指针 → 后台回前台 EXC_BAD_ACCESS。
            //
            // 因此这条连接不能断开、也不能复用：把它隔离保活，换一条全新连接
            // 重试一次。新连接是新的 libsmb2 context，不会碰到旧 PDU。
            //
            // 顺序很重要：必须在清空 `activeKey` **之前**捕获重连 key，否则
            // `guard let key = activeKey` 恒为 nil，「换新连接重试一次」变成死代码。
            let staleKey = activeKey
            Self.apply(.retire, to: manager, error: error, context: "operation")
            if self.manager === manager {
                self.manager = nil
                self.activeKey = nil
            }
            guard let key = staleKey else {
                noteTransportFailure()
                throw error
            }
            do {
                // 这是同一调用内的显式重试：不受退避窗口限制。
                // 用户显式操作的重试同样按用户路径准入，不能被自动预算挡住（P1-2）。
                try await startConnection(
                    key: key, forceReconnect: true,
                    userInitiated: userInitiated ?? userInitiatedByDefault
                )
            } catch {
                // 饱和恢复闸拒绝的不是一次真实建连失败：不能推进退避（P0-1/P1-2）。
                if Self.isBackoffWorthy(error) { noteTransportFailure() }
                throw error
            }
            guard let fresh = self.manager else {
                noteTransportFailure()
                throw SMBClientError.connectionFailed("与服务器的连接已断开，请重试")
            }
            do {
                let result = try await operation(fresh)
                noteConnectionReachable()
                return result
            } catch {
                // 新连接上的重试也可能是传输层失败：同样不能留着它等 disconnect。
                guard Self.shouldRetireConnection(after: error) else {
                    noteConnectionReachable()
                    throw error
                }
                Self.apply(.retire, to: fresh, error: error, context: "retry")
                if self.manager === fresh {
                    self.manager = nil
                    self.activeKey = nil
                }
                noteTransportFailure()
                throw error
            }
        }
    }

    // MARK: Files

    /// Lists one directory (non-recursive). `path` is relative to the share root;
    /// `"/"` is the share root. Hidden (dot-prefixed) items are skipped and
    /// folders sort before files.
    func list(_ path: String, userInitiated: Bool? = nil) async throws -> [RemoteEntry] {
        let target = Self.normalizedPath(path)
        do {
            let items = try await withManager(userInitiated: userInitiated) { manager in
                try await manager.contentsOfDirectory(atPath: target)
            }
            let entries = items.compactMap { item -> RemoteEntry? in
                guard let name = item.name, !name.isEmpty, !name.hasPrefix(".") else {
                    return nil
                }
                let itemPath = item.path ?? (target == "/" ? "/\(name)" : "\(target)/\(name)")
                return RemoteEntry(
                    path: Self.normalizedPath(itemPath),
                    name: name,
                    isDirectory: item.isDirectory,
                    size: item.fileSize ?? 0,
                    modified: item.contentModificationDate
                )
            }
            return entries.sorted(by: Self.orderEntries)
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func data(at path: String, userInitiated: Bool? = nil) async throws -> Data {
        let target = Self.normalizedPath(path)
        do {
            return try await withManager(userInitiated: userInitiated) { manager in
                try await manager.contents(atPath: target, range: 0..<UInt64.max) as Data
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 只读文件的一段：抽远端 EPUB 封面这类「读 ZIP 尾部 + 少量条目」的场景，
    /// 每本只要几十 KB，不必整本下载。
    func readRange(_ path: String, offset: Int64, length: Int) async throws -> Data {
        let target = Self.normalizedPath(path)
        guard offset >= 0, length > 0 else { return Data() }
        let start = UInt64(offset)
        let end = start &+ UInt64(length)
        do {
            return try await withManager { manager in
                try await manager.contents(atPath: target, range: start..<end) as Data
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 远端文件大小 + 最后修改时间（整记录墓碑探测用）。
    ///
    /// 单独抽 `fileAttributes` 而不是让调用方先 `fileSize` 再 `list`：墓碑判定要看
    /// 「文件不存在 / 空文件 / 完整记录」三态，一次 `attributesOfItem` 同时拿到字节数
    /// 与 mtime，既省一次 SMB 往返，也避免两次调用之间文件被另一台设备改写。
    /// 文件不存在时抛 `SMBClientError.notFound`，由调用方区分「缺失」与「墓碑」。
    func fileAttributes(_ path: String, userInitiated: Bool? = nil) async throws -> RemoteFileAttributes {
        let target = Self.normalizedPath(path)
        do {
            let attributes = try await withManager(userInitiated: userInitiated) { manager in
                try await manager.attributesOfItem(atPath: target)
            }
            return RemoteFileAttributes(
                byteCount: attributes.fileSize ?? 0,
                modifiedAt: attributes.contentModificationDate
            )
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 远端文件大小（列表里拿不到时补一次）。
    func fileSize(_ path: String) async throws -> Int64 {
        try await fileAttributes(path).byteCount
    }

    func write(_ data: Data, to path: String) async throws {
        try await write(data, to: path, forceReconnect: false)
    }

    /// `forceReconnect` 只用于数据恢复等「内部显式重试」路径：连接已因传输错误
    /// 退役时，不能被上一次失败留下的退避窗口拦住，否则回滚写不进去。
    private func write(_ data: Data, to path: String, forceReconnect: Bool) async throws {
        let target = Self.normalizedPath(path)
        do {
            try await withManager(forceReconnect: forceReconnect) { manager in
                // AMSMB2's append truncates first and requires an existing file.
                do {
                    try await manager.write(data: data, toPath: target) { _ in true }
                } catch where Self.isExisting(error) {
                    try await manager.append(data: data, toPath: target, offset: 0) { _ in true }
                }
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    /// 替换文件：优先 temp + rename（服务端一次替换，其他客户端不会读到半文件）；
    /// rename 被服务器拒绝（Samba 不允许覆盖已存在文件）时保留目标、直接覆盖写。
    ///
    /// 直接覆盖写仍可能在断线时留下半文件，所以调用方必须保证写前有一份完整可解码的
    /// `.bak`，并在写后回读确认。这里**不先删目标**：删除窗口会让 Android / 旧客户端
    /// 短暂看到「计划不存在」，比半文件更糟。
    func writeReplacing(_ data: Data, to path: String) async throws {
        let target = Self.normalizedPath(path)
        let temp = target + ".tmp-" + String(UUID().uuidString.prefix(8))
        do {
            try await write(data, to: temp)
        } catch {
            try? await removeFile(temp)
            throw error
        }
        do {
            try await moveWithRetry(temp, to: target, attempts: 2)
            return
        } catch let renameError {
            NSLog("Bookself: rename 覆盖被拒绝，改为直接覆盖写 \(target)：\(renameError.localizedDescription)")
            do {
                try await write(data, to: target)
                try? await removeFile(temp)
                return
            } catch {
                try? await removeFile(temp)
                throw error
            }
        }
    }

    /// 原子写：先写同目录临时文件，再 rename 到目标路径。
    ///
    /// AMSMB2 的 `append`/`write` 会先截断目标再写，中途断线（NAS 休眠、Wi-Fi 抖动、
    /// 切后台被踢）服务器上就只剩半份 JSON；下次任何设备读到损坏内容会当成「没有记录」，
    /// 用当前进度 + 空集合写回去，服务器上原有的书签 / 笔记永久丢失。
    /// SMB 没有真正的 CAS，这个「临时文件 + rename」是不被截断的最小保证。
    ///
    /// 写前先把旧内容留一份 `<path>.bak`（记录/首页/收藏都只有几 KB），
    /// 主文件损坏时 `SidecarStore` 能从 `.bak` 恢复。
    ///
    /// 旧内容读失败（超时/断线）时不写：服务器上有没有旧记录无法确认，
    /// 此时继续写会在 rename 失败后删掉主记录且没有 `.bak`，是最坏的静默丢数据。
    func writeAtomically(
        _ data: Data,
        to path: String,
        keepPrevious: Bool = true,
        directFallback: Bool = false
    ) async throws {
        let target = Self.normalizedPath(path)
        let temp = target + ".tmp-" + String(UUID().uuidString.prefix(8))
        var prior: AtomicWritePolicy.Prior
        var readError: (any Error)?
        do {
            prior = .content(try await self.data(at: target))
        } catch SMBClientError.notFound(_) {
            // 服务器明确回答目标不存在：首次写，没有旧内容可保留。
            prior = .missing
        } catch {
            // 读超时/断线等：无法确认旧内容是否存在。
            prior = .failed
            readError = error
        }
        if AtomicWritePolicy.shouldAbortBeforeWrite(prior) {
            // 宁可这次保存失败，也不碰服务器上的原文件。
            if let readError { throw readError }
            throw SMBClientError.ioFailed("读取旧内容失败，已保留原文件")
        }
        if keepPrevious, case let .content(previous) = prior, !previous.isEmpty {
            try? await write(previous, to: target + ".bak")
        }
        do {
            try await write(data, to: temp)
        } catch {
            try? await removeFile(temp)
            throw error
        }
        do {
            try await moveWithRetry(temp, to: target)
            return
        } catch let renameError {
            // 部分服务器（Samba / Windows）的 rename 不允许覆盖已存在文件：
            // 删旧再改名。只有确认读过旧内容才允许删，否则删了再失败就无文件可恢复。
            switch AtomicWritePolicy.fallback(for: prior, moveFailed: true) {
            case .complete:
                return
            case .abortKeepingTarget:
                try? await removeFile(temp)
                throw renameError
            case .deleteTargetThenRetry:
                break
            }

            // Samba 上 delete / 句柄释放不是瞬时的：紧接着 rename 常撞
            // STATUS_OBJECT_NAME_COLLISION（实测 reading-plan.json 被删后主文件消失）。
            // 删旧后先等一拍再改，失败再补几拍。
            try? await Task.sleep(nanoseconds: 150_000_000)
            do {
                try await removeFile(target)
            } catch {
                // 删旧报错时服务器可能已经删掉了目标；确认过旧内容就写回。
                if directFallback {
                    do {
                        try await write(data, to: target)
                        try? await removeFile(temp)
                        return
                    } catch {}
                }
                if case .restore(let previous) = AtomicWritePolicy.recovery(after: .deleteTarget, prior: prior) {
                    await restoreFile(previous, to: target)
                }
                try? await removeFile(temp)
                throw renameError
            }

            try? await Task.sleep(nanoseconds: 150_000_000)
            do {
                try await moveWithRetry(temp, to: target)
            } catch {
                // 这台 Samba 对「rename 覆盖已存在文件」始终回 OBJECT_NAME_COLLISION，
                // 删旧也会撞上删除窗口：计划文件这类小文件允许直接覆盖写（.bak 已在
                // 上面写好，主文件即使被写坏也能从 .bak 恢复），否则会永久同步失败。
                if directFallback {
                    do {
                        try await write(data, to: target)
                        try? await removeFile(temp)
                        return
                    } catch {}
                }
                // 旧内容已被删掉又改名失败：必须写回，否则记录直接从服务器上消失。
                // 直接覆盖写而不再走 temp+rename：rename 已被服务器拒绝，重试同一招只会再失败一次。
                if case .restore(let previous) = AtomicWritePolicy.recovery(after: .retryMove, prior: prior) {
                    await restoreFile(previous, to: target)
                }
                try? await removeFile(temp)
                throw renameError
            }
        }
    }

    /// rename 重试：Samba 会在另一客户端刚删/改同名文件时短暂返回
    /// `STATUS_OBJECT_NAME_COLLISION`，隔 200ms 重试即可成功，无需进入
    /// 「删旧」破坏路径。只有明确是目标已存在（覆盖不允许）才继续走 fallback。
    private func moveWithRetry(_ source: String, to target: String, attempts: Int = 3) async throws {
        var lastError: (any Error)?
        for attempt in 0..<attempts {
            do {
                try await withManager { manager in
                    try await manager.moveItem(atPath: source, toPath: target)
                }
                return
            } catch {
                lastError = error
                if attempt < attempts - 1 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
        throw lastError ?? SMBClientError.ioFailed("重命名 \(source) → \(target) 失败")
    }

    /// 写回旧内容：Samba 删除后目标名会短暂不可用，直接写也可能失败一次；
    /// 连续重试，最后再尝试用同目录 `.bak` 兜底，绝不让主文件永久消失。
    ///
    /// 强制重连有预算：只有第一次写回豁免退避（`AtomicRestorePolicy`），
    /// 后续尝试回到普通退避。否则 NAS 不可达时一次 `writeAtomically` 回滚
    /// 可新增 4–8 条退役会话（第二轮审查 P1-N3）。
    private func restoreFile(_ previous: Data, to target: String) async {
        for attempt in 0..<3 {
            do {
                try await write(
                    previous, to: target,
                    forceReconnect: AtomicRestorePolicy.shouldForceReconnect(attempt: attempt)
                )
                return
            } catch {
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
        if let backup = try? await data(at: target + ".bak"), !backup.isEmpty {
            // 回退到 .bak 时不再强制重连：读 .bak 成功说明连接可用；预算也已用完。
            try? await write(backup, to: target)
        }
        NSLog("Bookself: 原子写回滚未能恢复 \(target)（旧内容仍在 \(target).bak）")
    }

    /// Creates the folder and any missing parents, ignoring ones that exist.
    func createDirectory(_ path: String) async throws {
        let target = Self.normalizedPath(path)
        guard target != "/" else { return }

        var current = ""
        for part in target.split(separator: "/") {
            let candidate = current + "/" + String(part)
            current = candidate

            let alreadyExists: Bool
            do {
                let attributes = try await withManager { manager in
                    try await manager.attributesOfItem(atPath: candidate)
                }
                guard attributes.isDirectory else {
                    throw SMBClientError.ioFailed("\(candidate) 已存在，但不是文件夹")
                }
                alreadyExists = true
            } catch let error as SMBClientError {
                throw error
            } catch {
                if Self.isMissing(error) {
                    alreadyExists = false
                } else {
                    throw Self.mapFile(error, path: candidate)
                }
            }

            if alreadyExists { continue }

            do {
                try await withManager { manager in
                    try await manager.createDirectory(atPath: candidate)
                }
            } catch let error as SMBClientError {
                throw error
            } catch {
                if Self.isExisting(error) { continue }
                throw Self.mapFile(error, path: candidate)
            }
        }
    }

    /// 原子「独占创建目录」：已存在返回 `false`，**不像 `createDirectory` 那样当作成功**。
    ///
    /// SMB 的目录创建（CREATE + FILE_CREATE disposition）由服务器保证「存在即失败」，
    /// 是这台没有 CAS 的 Samba 上唯一可靠的跨设备互斥原语：`reading-plan.lock` 用它
    /// 把「读最新 → 合并 → 覆盖写 → 回读」串行化。
    func createDirectoryIfAbsent(_ path: String) async throws -> Bool {
        let target = Self.normalizedPath(path)
        guard target != "/" else { return false }
        do {
            try await withManager { manager in
                try await manager.createDirectory(atPath: target)
            }
            return true
        } catch let error as SMBClientError {
            throw error
        } catch {
            if Self.isAlreadyExists(error) { return false }
            throw Self.mapFile(error, path: target)
        }
    }

    /// 删除空目录（锁目录用；`recursive: false` 保证不会误删有内容的目录）。
    func removeDirectory(_ path: String) async throws {
        let target = Self.normalizedPath(path)
        guard target != "/" else {
            throw SMBClientError.ioFailed("不能删除共享根目录")
        }
        do {
            try await withManager { manager in
                try await manager.removeDirectory(atPath: target, recursive: false)
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func removeFile(_ path: String) async throws {
        let target = Self.normalizedPath(path)
        guard target != "/" else {
            throw SMBClientError.ioFailed("不能删除共享根目录")
        }
        do {
            try await withManager { manager in
                try await manager.removeFile(atPath: target)
            }
        } catch let error as SMBClientError {
            throw error
        } catch {
            throw Self.mapFile(error, path: target)
        }
    }

    func exists(_ path: String) async throws -> Bool {
        let target = Self.normalizedPath(path)
        if target == "/" { return true }
        do {
            _ = try await withManager { manager in
                try await manager.attributesOfItem(atPath: target)
            }
            return true
        } catch let error as SMBClientError {
            throw error
        } catch {
            if Self.isMissing(error) { return false }
            throw Self.mapFile(error, path: target)
        }
    }

    // MARK: Paths

    /// Collapses `.`/`..` and duplicate separators. The share root is `"/"`.
    static func normalizedPath(_ path: String) -> String {
        var value = path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.hasPrefix("/") { value = "/" + value }

        var parts: [String] = []
        for part in value.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(String(part))
        }
        return "/" + parts.joined(separator: "/")
    }

    private static func candidateURLs(host: String, port: Int) -> [URL] {
        let cleaned = sanitizedHost(host)
        guard !cleaned.isEmpty else { return [] }

        var strings: [String] = []
        if port != 445 { strings.append("smb://\(cleaned):\(port)") }
        strings.append("smb://\(cleaned)")
        return strings.compactMap { URL(string: $0) }
    }

    private static func sanitizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.lowercased().hasPrefix("smb://") { host = String(host.dropFirst(6)) }
        if let slash = host.firstIndex(where: { $0 == "/" || $0 == "\\" }) {
            host = String(host[..<slash])
        }

        // A port typed into the host field ("192.168.1.20:1445") is dropped;
        // the port comes from settings.
        let colonCount = host.filter { $0 == ":" }.count
        if colonCount == 1, let colon = host.lastIndex(of: ":") {
            let suffix = host[host.index(after: colon)...]
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber }) {
                host = String(host[..<colon])
            }
        }

        // Bare IPv6 literals need brackets inside a URL.
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        return host
    }

    private static func orderEntries(_ lhs: RemoteEntry, _ rhs: RemoteEntry) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        let result = lhs.name.localizedStandardCompare(rhs.name)
        if result == .orderedSame { return lhs.path < rhs.path }
        return result == .orderedAscending
    }

    // MARK: Error mapping

    private static func mapConnection(_ error: any Error, share: String) -> SMBClientError {
        let message = readable(error)
        let lower = message.lowercased()

        if lower.contains("logon") || lower.contains("password") || lower.contains("认证")
            || lower.contains("access_denied") || lower.contains("access denied")
            || lower.contains("permission") {
            return .authenticationFailed("用户名或密码不正确，请检查账号和密码")
        }
        if lower.contains("timed_out") || lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("超时") {
            return .timeout("服务器没有响应，请检查网络和地址")
        }
        if lower.contains("bad_network_name") || lower.contains("bad network name")
            || lower.contains("no such") || lower.contains("not found") || lower.contains("not_found") {
            let shareText = share.isEmpty ? "该共享" : "共享「\(share)」"
            return .connectionFailed("\(shareText)不存在，请检查共享名称")
        }
        return .connectionFailed(message)
    }

    private static func mapFile(_ error: any Error, path: String) -> SMBClientError {
        if isMissing(error) { return .notFound(path) }
        return .ioFailed(readable(error))
    }

    private static func readable(_ error: any Error) -> String {
        if let error = error as? SMBClientError { return error.detail }
        let message = error.localizedDescription
        return message.isEmpty ? "未知错误" : message
    }

    private static func posixCode(_ error: any Error) -> POSIXErrorCode? {
        let ns = error as NSError
        guard ns.domain == NSPOSIXErrorDomain else { return nil }
        return POSIXErrorCode(rawValue: Int32(ns.code))
    }

    private static func isMissing(_ error: any Error) -> Bool {
        guard let code = posixCode(error) else { return false }
        return code == .ENOENT || code == .ENOTDIR
    }

    private static func isExisting(_ error: any Error) -> Bool {
        posixCode(error) == .EEXIST
    }

    /// 「已存在」的两种上报方式：POSIX EEXIST（Samba 常见），以及 Foundation 的
    /// `NSFileWriteFileExistsError`（516）。锁目录判定必须两种都覆盖，否则另一台设备
    /// 已持锁时会被当成创建成功，等于没有锁。
    private static func isAlreadyExists(_ error: any Error) -> Bool {
        if isExisting(error) { return true }
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.Code.fileWriteFileExists.rawValue
    }

    /// 传输层错误会让 AMSMB2 的异步等待提前放弃，留下悬空回调上下文；
    /// 这条连接只能隔离，不能复用、也不能 `disconnectShare`。
    static func shouldRetireConnection(after error: any Error) -> Bool {
        looksDisconnected(error)
    }

    /// 是否应该计入传输失败退避（用于显式的 `connect()` / `listShares()`）。
    /// 认证 / 文件级错误不改变退避，避免「密码写错」也触发 60 秒冷却。
    private static func isBackoffWorthy(_ error: any Error) -> Bool {
        if shouldRetireConnection(after: error) { return true }
        guard let error = error as? SMBClientError else { return false }
        switch error {
        case .timeout, .connectionFailed: return true
        default: return false
        }
    }

    /// 饱和后的新建连接准入：未饱和直接放行；饱和时先做纯 TCP 探测（不产生
    /// manager），再按用户显式/自动恢复两条路径决定。返回是否是恢复尝试。
    private static func admitNewConnection(
        host: String,
        port: Int,
        userInitiated: Bool,
        probe: @Sendable (String, Int, TimeInterval) async -> Bool
    ) async throws -> Bool {
        let bin = RetiredConnectionBin.shared
        switch bin.recoveryAdmission(userInitiated: userInitiated) {
        case .notSaturated:
            return false
        case .delayed:
            throw saturationError(.delayed, userInitiated: userInitiated)
        case .budgetExhausted:
            throw saturationError(.budgetExhausted, userInitiated: userInitiated)
        case .allowedUser, .allowedAutomatic:
            // 连接被拒/名解析失败等「TCP 都不通」的情况在这里就被挡住：
            // 不构造 SMB2Manager，也就不会产生新的退役会话。
            let reachable = await probe(host, port, recoveryProbeTimeout)
            guard reachable else {
                bin.noteProbeFailed()
                throw saturationError(.unreachable, userInitiated: userInitiated)
            }
            // 预算只在**真正发起建连**时计入（见 startConnection）：被退避窗口拦住的
            // 一轮没有发起任何 TCP/SMB 尝试，若也扣预算，16 轮轮询就能把预算耗光，
            // 之后 `.budgetExhausted` 会把自动恢复重新永久挡住（P0-1 的同型自锁）。
            return true
        }
    }

    /// 饱和恢复闸的拒绝原因（只决定文案）。
    enum SaturationReason: Equatable {
        case unreachable
        case delayed
        case budgetExhausted
    }

    /// 饱和恢复闸的错误文案：**区分用户显式操作与自动路径**（P1-2）。
    /// 用户点下拉刷新书库 / 立即同步 / 保存设置时，不能收到「自动重试将在稍后
    /// 进行」这种与他此刻操作无关的提示；自动路径则必须说清是「自动同步」被暂停，
    /// 避免用户误以为手动操作也被永久拒绝。纯函数，便于单测断言两种调用方。
    static func saturationMessage(
        _ reason: SaturationReason,
        userInitiated: Bool,
        binCount: Int
    ) -> String {
        let prefix = "已隔离 \(binCount) 条连接状态损坏的 SMB 会话"
            + "（上限 \(RetiredConnectionBin.limit)）；"
        switch reason {
        case .unreachable:
            if userInitiated {
                return prefix
                    + "服务器暂时不可达（端口探测无响应）。这是你手动发起的操作，"
                    + "请检查网络 / NAS 电源或端口后重试（无需重启 App）。"
            }
            return prefix
                + "服务器暂时不可达，已暂停自动新建连接。NAS 恢复后会自动重试，"
                + "也可在设置中手动测试连接（无需重启 App）。"
        case .delayed:
            return prefix
                + "自动同步已暂停：为避免反复堆积半死会话，下一次自动重试将在稍后进行；"
                + "如需立刻重试，请在设置中手动测试连接（无需重启 App）。"
        case .budgetExhausted:
            return prefix
                + "自动同步已暂停：自动重连尝试已达上限；"
                + "请在设置中手动测试连接（无需重启 App）。"
        }
    }

    private static func saturationError(
        _ reason: SaturationReason,
        userInitiated: Bool
    ) -> SMBClientError {
        .attemptSuppressed(
            saturationMessage(
                reason, userInitiated: userInitiated,
                binCount: RetiredConnectionBin.shared.count
            )
        )
    }

    /// `listShares` 成功后的等待窗口策略（P2-1）。纯策略，单测可直接断言。
    enum StatelessManagerWait {
        /// 最长等待窗口：AMSMB2 的 defer disconnect 通常几十毫秒内完成。
        static let window: TimeInterval = 0.25
        /// 轮询切片：一旦实测断开立即结束，成功路径不必固定等满窗口。
        static let step: TimeInterval = 0.02

        static func shouldKeepWaiting(isConnected: Bool, elapsed: TimeInterval) -> Bool {
            isConnected && elapsed < window
        }
    }

    /// 等待「manager 实测已断开」最多 `StatelessManagerWait.window` 秒；返回是否断开。
    ///
    /// P2-1：旧写法 `try? await Task.sleep(0.25)` 吞掉 `CancellationError`——设置页
    /// 浏览共享被取消时等待近似 0ms，随后按「实测仍连接」把一条本来健康的会话
    /// 退役（每次取消 +1 条额度）。现在：
    /// - 正常路径：条件轮询，`!isConnected` 立即结束（多数情况 ≪ 250ms）；
    /// - 取消路径：用**不可取消**等待补满剩余窗口后再实测，绝不用 0ms 的观测下结论。
    static func waitUntilDisconnected(
        isConnected: @Sendable () -> Bool,
        sleep: @Sendable (UInt64) async throws -> Void,
        sleepUncancellable: @Sendable (UInt64) async -> Void
    ) async -> Bool {
        let window = StatelessManagerWait.window
        var elapsed: TimeInterval = 0
        while true {
            if !isConnected() { return true }
            guard StatelessManagerWait.shouldKeepWaiting(isConnected: true, elapsed: elapsed) else {
                return false
            }
            let slice = min(StatelessManagerWait.step, window - elapsed)
            let nanoseconds = UInt64(max(slice, 0) * 1_000_000_000)
            do {
                try await sleep(nanoseconds)
            } catch {
                // 被取消：剩余窗口必须真实等满，否则 0ms 的「仍连接」会把健康会话误退役。
                let remaining = UInt64(max(window - elapsed, 0) * 1_000_000_000)
                if remaining > 0 { await sleepUncancellable(remaining) }
                return !isConnected()
            }
            elapsed += slice
        }
    }

    /// 不响应 `Task` 取消的等待：只用于上面「取消后仍要等满窗口」这一条收敛路径。
    static func sleepUncancellable(_ nanoseconds: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .nanoseconds(Int(nanoseconds))
            ) {
                continuation.resume()
            }
        }
    }

    /// 从任意对象（生产中是 `SMB2Manager`）读取 customMirror 的 `isConnected`。
    /// `SMB2Manager.client` 是 fileprivate，唯一公开观测方式是它自己的
    /// `customMirror`（AMSMB2.swift:63-81，isConnected 子项在 67 行）。
    /// 取不到该子项时按「仍连接」处理：宁可退役也不误放。
    static func reflectionIsConnected(_ object: Any) -> Bool {
        for child in Mirror(reflecting: object).children where child.label == "isConnected" {
            if let value = child.value as? Bool { return value }
        }
        return true
    }

    static func managerIsConnected(_ manager: SMB2Manager) -> Bool {
        reflectionIsConnected(manager)
    }


    /// `listShares` 的临时 manager 必须实测连接状态后决定释放还是退役（见
    /// `ConnectionDisposal.afterStatelessUse(isConnected:)`）。成功与失败路径
    /// 都要调用：AMSMB2 的 defer disconnect 结果对 app 不可见。
    private static func disposeStatelessManager(
        _ manager: SMB2Manager,
        error: (any Error)?,
        context: String
    ) {
        disposeStatelessManager(
            manager,
            isConnected: managerIsConnected(manager),
            error: error,
            context: context
        )
    }

    /// 可注入连接状态的版本（单测用 `FakeConnectionState` 覆盖成功/失败两条
    /// 分支）：判定与处置的接线本身也必须有测试，不能只测纯策略函数。
    @discardableResult
    static func disposeStatelessManager(
        _ manager: AnyObject,
        isConnected: Bool,
        error: (any Error)?,
        context: String
    ) -> ConnectionDisposal {
        let disposal = ConnectionDisposal.afterStatelessUse(isConnected: isConnected)
        apply(disposal, to: manager, error: error, context: context)
        return disposal
    }

    /// 纯 TCP 可达性探测：只用 `connect()` + 立即 `close()`，不碰 libsmb2，
    /// 失败不会留下任何需要保活的 manager。用于饱和后的恢复闸。
    static func tcpReachable(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        #if canImport(Darwin)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    returning: blockingTCPReachable(host: host, port: port, timeout: timeout)
                )
            }
        }
        #else
        return false
        #endif
    }

    #if canImport(Darwin)
    private static func blockingTCPReachable(host rawHost: String, port: Int, timeout: TimeInterval) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, (1...65535).contains(port) else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else {
            return false
        }
        defer { freeaddrinfo(info) }

        let deadline = Date().addingTimeInterval(max(timeout, 0.1))
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            cursor = ai.pointee.ai_next
            let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let result = Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
            if result == 0 {
                close(fd)
                return true
            }
            guard errno == EINPROGRESS else {
                close(fd)
                continue
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                close(fd)
                return false
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&descriptor, 1, Int32(min(remaining * 1000, 60_000)))
            if polled == 1 {
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                if socketError == 0 {
                    close(fd)
                    return true
                }
            }
            close(fd)
            if Date() >= deadline { return false }
        }
        return false
    }
    #endif

    /// 放弃一条 manager 的唯一出口。所有释放/断开路径都必须调用它，
    /// 由 `ConnectionDisposal` 给出「退役保活 / 安全释放」的判定。
    private static func apply(
        _ disposal: ConnectionDisposal,
        to manager: AnyObject,
        error: (any Error)?,
        context: String
    ) {
        let reason = error?.localizedDescription ?? "已完成"
        switch disposal {
        case .retire:
            RetiredConnectionBin.shared.hold(manager, reason: "\(context): \(reason)")
        case .release:
            // 已确认这条 manager 的 client 已断开（fd 无效），deinit 不会再
            // disconnect/service；引用离开作用域即可安全释放。
            NSLog("Bookself: 释放一条未退役的 SMB 连接（%@）：%@", context, reason)
        }
    }


    private static func looksDisconnected(_ error: any Error) -> Bool {
        guard let code = posixCode(error) else { return false }
        switch code {
        case .ENOTCONN, .ECONNRESET, .EPIPE, .EBADF, .ECONNREFUSED,
             .ETIMEDOUT, .ECONNABORTED, .ENETDOWN, .ENETRESET, .EHOSTUNREACH, .ENETUNREACH, .EIO:
            return true
        default: return false
        }
    }
}
