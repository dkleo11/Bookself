import Foundation
import AMSMB2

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
    case notFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message): return "连接失败：\(message)"
        case .authenticationFailed(let message): return "登录失败：\(message)"
        case .timeout(let message): return "连接超时：\(message)"
        case .notFound(let path): return "找不到 \(path)"
        case .ioFailed(let message): return "读写失败：\(message)"
        }
    }

    /// Message without the Chinese prefix, for composing longer hints.
    var detail: String {
        switch self {
        case .notConfigured: return "还没有配置服务器"
        case .connectionFailed(let message), .authenticationFailed(let message),
             .timeout(let message), .ioFailed(let message):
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

// MARK: - Serialized connection access

/// 串行闸门：同一个 `SMBClient` 上的读、写、连接与断开同一时刻只允许一个。
///
/// AMSMB2 4.0.3 的 `SMB2Manager` 用的是 **concurrent** dispatch queue
///（`attributes: .concurrent`），而 `SMB2Client.wait_for_reply` 直接调用
/// `smb2_service`，`withThreadSafeContext` 只锁住「发请求」那一小段，不覆盖
/// 等待/收包；两个操作同时跑会并发进入 libsmb2。这个闸门把整个操作（含等待
/// 回复）串行化，也是 `disconnectShare` 与在飞读请求之间唯一的同步点。
final class SMBOperationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var admittedCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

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

    func acquire() async {
        if acquireIfFree() { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            appendWaiter(continuation)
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

    /// `acquireIfFree` 返回 false 与这里入队之间，release 可能刚好把闸门放空。
    /// 入队时重新检查一次：已放空就直接把所有权交给这个等待者，避免丢唤醒。
    private func appendWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        guard busy else {
            busy = true
            admittedCount = 1
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(continuation)
        lock.unlock()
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
        next.resume()
    }
}

/// 连接建立/断开的可替换实现：生产路径直接走 AMSMB2；单测注入假实现来验证
/// 「disconnect 失败必须退役」「退役后换新连接」等生命周期行为。
/// 只覆盖建连/断开，文件操作仍直接走 `SMB2Manager`，不改变生产语义。
struct SMBConnectionHooks: @unchecked Sendable {
    var connectShare: @Sendable (SMB2Manager, String) async throws -> Void
    var disconnectShare: @Sendable (SMB2Manager, Bool) async throws -> Void

    static let live = SMBConnectionHooks(
        connectShare: { manager, share in
            try await manager.connectShare(name: share)
        },
        disconnectShare: { manager, gracefully in
            try await manager.disconnectShare(gracefully: gracefully)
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

    /// `listShares` 用 AMSMB2 `with(shareName:)` 内部的局部 `SMB2Client`，
    /// `SMB2Manager.client` 始终为 nil（成功/失败都在 `defer` 里 disconnect），
    /// 释放这个临时 manager 不会触发 `SMB2Client.deinit` 的二次 disconnect。
    static func forStatelessManager() -> ConnectionDisposal {
        .release
    }
}

/// 退役箱的纯策略：Bin 与 SMBClient 共用同一个上限，单测可直接断言触顶阈值。
enum RetiredConnectionBinPolicy {
    static let limit = 16
    static func isSaturated(count: Int) -> Bool { count >= limit }
}

/// AMSMB2 4.0.3 的「超时即放弃」会在 libsmb2 里留下指向 Swift 栈上 `CBData`
/// 的未完成 PDU。连接一旦发生过传输层错误，就再也不能被 service（包括
/// `disconnectShare` 的 `wait_for_reply`）。这里用进程级强引用把这条 manager
/// 保活：既不复用、也不断开，连 `SMB2Manager`/`SMB2Client` 的 deinit 都不会
/// 触发 `disconnect()`。
///
/// 增长上界（泄漏论证）：
/// - `SMBClient.startConnection` 在 `isSaturated`（count ≥ limit）时拒绝任何
///   新建连接，触顶后不再产生新的 manager；
/// - 触顶瞬间已经建立的连接如果随后失败，仍必须被保活，所以计数上界是
///   `limit + 触顶时仍存活的 SMBClient 连接数`。应用内连接的客户数是固定的
///   少量（共享 client + 每个 store/同步目标一条），不随失败次数增长；
/// - 因此反复刷新/重试只会得到明确的「请重启」错误，不会像无上限 Bin 那样
///   随 NAS 抖动无限累积 fd / SMB 会话。
private final class RetiredConnectionBin: @unchecked Sendable {
    static let shared = RetiredConnectionBin()
    /// 显式上限：达到后停止新建连接，宁可报错也不继续堆积半死会话。
    static let limit = RetiredConnectionBinPolicy.limit

    private let lock = NSLock()
    private var connections: [AnyObject] = []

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

    /// 记录一条已损坏的连接。**永远不能释放它**：`SMB2Client.deinit` 会再次
    /// `disconnect()` 中毒 context。即使触顶也只能「保活 + 停止新建」，不能 evict。
    func hold(_ connection: AnyObject, reason: String) {
        lock.lock()
        connections.append(connection)
        let total = connections.count
        lock.unlock()
        if total == Self.limit {
            NSLog(
                "Bookself: 隔离的 SMB 会话达到上限（%d/%d），已停止新建连接，请重启 App。原因：%@",
                total, Self.limit, reason
            )
        } else if total > Self.limit {
            NSLog(
                "Bookself: 隔离的 SMB 会话超过上限（%d/%d）：仅可能来自触顶前已建立的连接，不再新建。原因：%@",
                total, Self.limit, reason
            )
        } else {
            NSLog(
                "Bookself: 隔离一条连接状态已损坏的 SMB 会话（累计 %d/%d，原因：%@）",
                total, Self.limit, reason
            )
        }
    }
}

/// Async wrapper around AMSMB2. One connection is reused per share; every call
/// re-connects from the saved settings when the app has not connected yet.
actor SMBClient {
    static let shared = SMBClient()
    private let fixedSettings: ServerSettings?
    private let fixedPassword: String
    /// 建连/断开的实际实现；生产为 `.live`，单测可注入假实现。
    private let connectionHooks: SMBConnectionHooks

    init(
        settings: ServerSettings? = nil,
        password: String = "",
        connectionHooks: SMBConnectionHooks = .live
    ) {
        fixedSettings = settings
        fixedPassword = password
        self.connectionHooks = connectionHooks
    }

    private struct ConnectionKey: Equatable {
        let host: String
        let port: Int
        let share: String
        let username: String
        let password: String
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
    static var retiredConnectionDiagnostics: String {
        "SMB 隔离连接 \(RetiredConnectionBin.shared.count)/\(RetiredConnectionBin.limit)"
    }

    /// Short timeout while opening the connection so a wrong address fails fast.
    private let connectTimeout: TimeInterval = 20
    /// Longer timeout for file transfers on slow home servers.
    private let transferTimeout: TimeInterval = 60

    /// 传输层失败后的短退避：NAS 不可达时避免前台循环每 30 秒反复建连，
    /// 每次都留下一条被隔离保活的半死连接（每条都占一个 SMB 会话 / socket）。
    private var transportFailureStreak = 0
    private var retryNotBefore: Date?

    /// 第 n 次连续传输失败后要等多久才允许自动重连。
    static func retryDelay(afterFailureCount count: Int) -> TimeInterval {
        let backoff: [TimeInterval] = [2, 5, 15, 30, 60]
        guard count > 0 else { return 0 }
        return backoff[min(count - 1, backoff.count - 1)]
    }

    private func noteTransportFailure() {
        transportFailureStreak = min(transportFailureStreak + 1, 64)
        retryNotBefore = Date().addingTimeInterval(
            Self.retryDelay(afterFailureCount: transportFailureStreak)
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
        await gate.acquire()
        defer { gate.release() }
        do {
            // 显式「测试/开始使用连接」是用户动作：不受上一次失败的退避限制。
            try await ensureConnection(settings, password: password, forceReconnect: true)
            // 能连上就清掉退避：随后即使操作失败，也按一次新的传输失败重新计数。
            noteConnectionReachable()
        } catch {
            if Self.isBackoffWorthy(error) { noteTransportFailure() }
            throw error
        }
    }

    /// 实际的「复用或替换」连接逻辑。**必须持有 `gate`**：这里会断开旧连接。
    private func ensureConnection(
        _ settings: ServerSettings,
        password: String,
        forceReconnect: Bool = false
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

        await dropConnection()
        try await startConnection(key: key, forceReconnect: forceReconnect || keyChanged)
    }

    /// 串行化连接建立：并发调用同一个服务器时共用一个进行中的连接任务。
    /// 直接并行 `openConnection` 会各自建一个 SMB2Manager，输的那一路连接
    /// 泄漏，并且会把 `manager` 覆盖成另一条 socket。
    private func startConnection(key: ConnectionKey, forceReconnect: Bool = false) async throws {
        if activeKey == key, manager != nil { return }
        if let pending = pendingConnect {
            if pending.key == key {
                try await pending.task.value
                return
            }
            // Wait out an in-flight connection to another server before replacing it.
            _ = try? await pending.task.value
        }

        // 触顶后不再新建任何连接：继续建只会增加无法释放的半死会话。
        if RetiredConnectionBin.shared.isSaturated {
            throw Self.saturationError()
        }
        // 退避只作用于「建连」：已有连接上的操作不受影响（withManager 入口不再检查）。
        // 显式重试（withManager 的换新连接重试、SidecarStore 的 disconnect 后重试）
        // 通过 forceReconnect 豁免。
        if !forceReconnect, let retryNotBefore, Date() < retryNotBefore {
            throw SMBClientError.timeout("与服务器的连接刚刚中断，请稍后重试")
        }

        lastAttemptKey = key
        let id = UUID()
        let task = Task { try await self.openConnection(key: key) }
        pendingConnect = (id, key, task)
        defer {
            if pendingConnect?.id == id { pendingConnect = nil }
        }
        try await task.value
    }

    /// Opens candidate URLs: `host:port` first for non-default ports, then the
    /// plain host. AMSMB2 4.x forwards the port to libsmb2, so the second
    /// attempt only matters when the server rejects the custom port.
    private func openConnection(key: ConnectionKey) async throws {
        let candidates = Self.candidateURLs(host: key.host, port: key.port)
        guard !candidates.isEmpty else {
            throw SMBClientError.connectionFailed("服务器地址格式不对，请填 IP 或主机名（如 192.168.1.20）")
        }

        var failure: SMBClientError?
        for url in candidates {
            let credential = URLCredential(
                user: key.username, password: key.password, persistence: .forSession
            )
            guard let newManager = SMB2Manager(url: url, credential: credential) else {
                failure = .connectionFailed("无法创建到 \(key.host) 的 SMB 连接")
                continue
            }
            newManager.timeout = connectTimeout
            do {
                try await connectionHooks.connectShare(newManager, key.share)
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
            }
        }

        if let failure {
            if key.port != 445, candidates.count > 1, case .connectionFailed(let message) = failure {
                throw SMBClientError.connectionFailed(
                    "\(message)（已尝试端口 \(key.port)，服务器可能只接受默认端口 445）"
                )
            }
            throw failure
        }
        throw SMBClientError.connectionFailed("连不上 \(key.host)")
    }

    func disconnect() async {
        await gate.acquire()
        defer { gate.release() }
        await dropConnection()
        // 显式断开视为新的连接周期：清空退避，`SidecarStore` 的
        // 「失败 → disconnect() → 立即重试」才能真的重新建连，而不是被
        // 2 秒退避窗口直接打回。
        noteConnectionReachable()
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
        if RetiredConnectionBin.shared.isSaturated {
            throw Self.saturationError()
        }
        let candidates = Self.candidateURLs(host: host, port: port)
        guard !candidates.isEmpty else {
            throw SMBClientError.connectionFailed("服务器地址格式不对，请填 IP 或主机名（如 192.168.1.20）")
        }

        var failure: SMBClientError?
        for url in candidates {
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
                // `listShares` 的临时 manager 不持有 `SMB2Manager.client`（AMSMB2
                // 在 `with(shareName:)` 内用局部 SMB2Client 并 defer disconnect），
                // 任何失败下释放它都不会走到 `SMB2Client.deinit` 的 disconnect。
                Self.apply(
                    ConnectionDisposal.forStatelessManager(),
                    to: manager, error: error, context: "listShares"
                )
                if Self.shouldRetireConnection(after: error) { noteTransportFailure() }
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
    func dropConnection() async {
        guard let manager else {
            activeKey = nil
            return
        }
        self.manager = nil
        activeKey = nil
        do {
            try await connectionHooks.disconnectShare(manager, true)
        } catch {
            Self.apply(
                ConnectionDisposal.afterFailedDisconnect(error),
                to: manager, error: error, context: "disconnect"
            )
        }
    }

    /// Returns the live manager, connecting from saved settings on first use.
    private func currentManager(forceReconnect: Bool = false) async throws -> SMB2Manager {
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
        try await ensureConnection(settings, password: password, forceReconnect: forceReconnect)
        guard let manager else { throw SMBClientError.notConfigured }
        return manager
    }

    /// Runs an operation under the serial gate; rebuilds on a fresh connection
    /// once if the socket died.
    ///
    /// 退避不在这里拦截：已有连接上的操作必须照常执行；只有 `startConnection`
    /// 新建连接时才看 `retryNotBefore`，显式重试通过 `forceReconnect` 豁免。
    func withManager<T>(
        forceReconnect: Bool = false,
        _ operation: (SMB2Manager) async throws -> T
    ) async throws -> T {
        await gate.acquire()
        defer { gate.release() }

        let manager: SMB2Manager
        do {
            manager = try await currentManager(forceReconnect: forceReconnect)
        } catch let error as SMBClientError {
            switch error {
            case .timeout, .connectionFailed: noteTransportFailure()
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
                try await startConnection(key: key, forceReconnect: true)
            } catch {
                noteTransportFailure()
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
    func list(_ path: String) async throws -> [RemoteEntry] {
        let target = Self.normalizedPath(path)
        do {
            let items = try await withManager { manager in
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

    func data(at path: String) async throws -> Data {
        let target = Self.normalizedPath(path)
        do {
            return try await withManager { manager in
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
    func fileAttributes(_ path: String) async throws -> RemoteFileAttributes {
        let target = Self.normalizedPath(path)
        do {
            let attributes = try await withManager { manager in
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
    private func restoreFile(_ previous: Data, to target: String) async {
        for attempt in 0..<3 {
            do {
                // 数据恢复是内部显式重试：不能被传输失败后的退避窗口拦住。
                try await write(previous, to: target, forceReconnect: true)
                return
            } catch {
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
        if let backup = try? await data(at: target + ".bak"), !backup.isEmpty {
            try? await write(backup, to: target, forceReconnect: true)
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

    /// 放弃一条 manager 的唯一出口。所有释放/断开路径都必须调用它，
    /// 由 `ConnectionDisposal` 给出「退役保活 / 安全释放」的判定。
    private static func apply(
        _ disposal: ConnectionDisposal,
        to manager: SMB2Manager,
        error: any Error,
        context: String
    ) {
        switch disposal {
        case .retire:
            RetiredConnectionBin.shared.hold(
                manager, reason: "\(context): \(error.localizedDescription)"
            )
        case .release:
            // 已确认这条 manager 没有可被 deinit service 的 client；引用离开
            // 作用域即可安全释放。保留日志便于现场核对没有漏掉的退役。
            NSLog("Bookself: 释放一条未退役的 SMB 连接（%@）：%@", context, error.localizedDescription)
        }
    }

    private static func saturationError() -> SMBClientError {
        .connectionFailed(
            "已隔离 \(RetiredConnectionBin.shared.count) 条连接状态损坏的 SMB 会话"
            + "（上限 \(RetiredConnectionBin.limit)），为避免闪退已暂停新建连接，请重启 App"
        )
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
