//
//  ReaderSyncCoordinator.swift
//
//  阅读记录同步的接线层。纯决策在 SidecarStore.swift 的
//  `BookRecordSyncPlanner` / `BookRecordSyncer`（与 Android 同源），本文件只负责：
//
//  1. 把阅读器日常保存（翻页 / 书签 / 标注 / 退出）送进**长期串行队列**：
//     队列挂在单例上、按 bookKey 串行，退出阅读页后仍然跑完；断网失败由 syncer
//     落成本机待重试文件（`SyncMeta/pending`），重启后仍可重放。
//  2. 书库卡片的手动同步、未同步 / 同步中图标、失败系统 alert、冲突面板。
//  3. 配置切换保护：每次同步都绑定**发起时**的服务器身份（host/port/share/folder），
//     写入用这条配置自己的 `SMBClient`；同步期间用户在设置里换了服务器，结果
//     一律作废，绝不会写到新服务器上。基线 / 待重试目录也按服务器身份分区，
//     旧服务器的待重试记录不会被重放进新服务器。
//
//  侧车 JSON 格式、`loadRecord` / `saveRecord` 签名、合并策略都没有改动；
//  本文件只新增本机同步元数据（baseline / pending）的存放位置与 UI 状态。
//

import CryptoKit
import Foundation
import SwiftUI

// MARK: - 提示与状态模型

/// 系统 alert 内容（失败 / 不可同步）。
struct SyncAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// 冲突面板内容：两份记录都已取「集合并集」，只有进度 / 页码不同。
struct SyncConflictPrompt: Identifiable {
    let id = UUID()
    let bookID: UUID
    let title: String
    let bookKey: String
    /// 发起冲突判定时的服务器身份；解析时用它挡掉「已经换了服务器」的旧面板。
    let identity: String
    let local: BookRecord
    let remote: BookRecord
}

/// 阅读计划同步结果。手动同步与前台自动同步都用它把「成功 / 失败原因」
/// 带回给设置页，而不是只留一行 NSLog。
struct ReadingPlanSyncResult: Equatable {
    var success: Bool
    var message: String
    var wroteRemote: Bool = false
    var merged: ReadingPlanRecord?
}

/// 「立即同步」/「从服务器刷新书库」共用的全量结果。
///
/// 一次全量 = 服务器书库列表刷新 + 阅读记录（先推待重试，再拉服务器）
/// + 阅读计划 + 首页记录 home.json + 收藏夹。任何一步失败都写进 summary，
/// 其余步骤继续跑（离线时书库列表失败会直接收工，避免 274 本逐条超时）。
struct FullSyncReport: Equatable {
    var startedAt: Date = Date()
    var finishedAt: Date = Date()
    var libraryCount: Int?
    var libraryError: String?
    var recordsPushed: Int = 0
    var recordsPulled: Int = 0
    /// 读到了服务器记录但本机没有真的采用（进度未变 / 被守卫拒绝 / 为保留领先本机进度而跳过）。
    var recordsSkipped: Int = 0
    var recordFailures: Int = 0
    var recordConflicts: Int = 0
    var recordsRemainingPending: Int = 0
    var planSynced: Bool = false
    var planMessage: String = ""
    var homeSynced: Bool = false
    var collectionsCount: Int?
    var collectionsError: String?

    var succeeded: Bool {
        libraryError == nil && planSynced && homeSynced
            && recordFailures == 0 && collectionsError == nil
            && recordsRemainingPending == 0 && recordConflicts == 0
    }

    /// 请求被另一条全量同步挡下（不是失败，只是还在跑）。
    var isBusy: Bool {
        libraryError == "正在同步，请稍候"
    }

    /// 失败项逐条列出，供设置页「未完成」文案——只看 `libraryError` 会把
    /// 计划 / 首页 / 记录失败都写成「全量同步完成」。
    var failureSummary: String {
        var parts: [String] = []
        if let libraryError { parts.append("书库：\(libraryError)") }
        if !planSynced {
            parts.append(planMessage.isEmpty ? "阅读计划未同步" : "阅读计划：\(planMessage)")
        }
        if !homeSynced { parts.append("首页记录未同步") }
        if recordFailures > 0 { parts.append("记录读取失败 \(recordFailures) 本") }
        if let collectionsError { parts.append("收藏夹：\(collectionsError)") }
        if recordsRemainingPending > 0 { parts.append("仍待重试 \(recordsRemainingPending) 本") }
        if recordConflicts > 0 {
            parts.append("有 \(recordConflicts) 本进度冲突待处理（点书库卡片选择）")
        }
        return parts.joined(separator: "；")
    }

    var summary: String {
        var parts: [String] = []
        if let libraryCount {
            parts.append("书库 \(libraryCount) 本")
        } else if let libraryError {
            parts.append("书库刷新失败：\(libraryError)")
        }
        parts.append("记录推送 \(recordsPushed)")
        parts.append("拉取 \(recordsPulled)")
        if recordsSkipped > 0 { parts.append("跳过 \(recordsSkipped)") }
        parts.append(planSynced ? "阅读计划已同步" : "阅读计划未同步")
        if let collectionsCount {
            parts.append("收藏夹 \(collectionsCount) 个")
        } else if let collectionsError {
            parts.append("收藏夹读取失败：\(collectionsError)")
        }
        if recordFailures > 0 { parts.append("记录失败 \(recordFailures)") }
        if recordConflicts > 0 { parts.append("冲突 \(recordConflicts)（点书库卡片处理）") }
        if recordsRemainingPending > 0 { parts.append("待重试 \(recordsRemainingPending)") }
        if !planSynced, !planMessage.isEmpty { parts.append(planMessage) }
        return parts.joined(separator: " · ")
    }
}

/// 阅读计划「同步窗口内的本地目标编辑」守卫（纯逻辑，便于单测）。
///
/// `syncReadingPlanNow` 要先读服务器、再合并、最后 `ReadingPlanLocal.apply`。
/// 这段窗口里用户可能还在 Stepper 上改目标：如果直接 apply 合并结果，用户刚设的
/// 值会被同步前读到（或服务器上）的旧值盖回去，随后 0.8s 防抖任务上传的也是
/// 被回退的值。
struct ReadingPlanGoalGuard: Equatable {
    /// 发起同步时本机目标的快照。
    let goalAtStart: Int
    /// 即将 apply 时本机目标的当前值。
    let goalNow: Int

    /// 同步期间用户改过目标。
    var goalEditedDuringSync: Bool {
        ReadingPlanRecord.normalizedGoal(goalNow) != ReadingPlanRecord.normalizedGoal(goalAtStart)
    }

    /// `apply` 时要保留的目标：改过就保留用户当前值，没改传 nil（用合并结果）。
    var goalOverride: Int? {
        goalEditedDuringSync ? ReadingPlanRecord.normalizedGoal(goalNow) : nil
    }
}

/// 一次同步绑定的服务器配置快照。`store` 用独立 `SMBClient(settings:password:)`
/// 构造，不依赖 `SMBClient.shared` 的「当前设置」，因此中途换配置不会写错服务器。
struct RecordSyncTarget {
    let identity: String
    let settings: ServerSettings
    let password: String
    let folderPath: String
    let store: SidecarStore
    let directoryName: String
    /// 这条 target 服务的是**用户显式操作**的整条链路（立即同步）还是自动路径。
    /// 它由 target 里那个 `SMBClient(userInitiatedByDefault:)` 承载：SidecarStore 的
    /// 每一次读写（含 `write` / `writeAtomically` 的内部重试）都继承这个默认值，
    /// 所以饱和后的恢复闸不会只放过第一步、把后面几步挡成「自动同步已暂停」。
    let userInitiated: Bool
}

/// 一轮拉取里已应用、等待批量写 baseline 的一条记录（含当次枚举到的服务器指纹）。
struct AppliedPullRecord {
    var key: String
    var record: BookRecord
    var stamp: RemoteFileStamp?
}

private enum SyncTrigger {
    case reader   // 阅读器日常保存（不打断阅读，失败不弹 alert）
    case manual   // 书库卡片手动同步（失败弹 alert，冲突弹面板）
    case retry    // 自动重放待重试（同样不打断）
}

// MARK: - 协调器

/// 前台被动同步循环的生命周期状态机（纯逻辑，单测直接跑）。
///
/// 修的是两个真实缺陷：
/// 1. 旧实现用 `passiveLoop == nil` 防重入，但循环因 `attachedLibrary == nil` /
///    取消自然退出时没有把它置回 nil —— 之后 `attach` / 回前台 / 换服务器都
///    被当成「已经在跑」，被动同步永久停摆。
/// 2. `configurationChanged` 在已有循环时只会在下一轮（一个被动间隔后）生效，
///    换服务器后的 immediate 语义丢失。
struct PassiveLoopState: Equatable {
    enum StartDecision: Equatable {
        /// 需要新建循环，且第一轮立刻拉。
        case startImmediate
        /// 需要新建循环，第一轮等满间隔。
        case startDelayed
        /// 已有循环：不新建，只把「立刻补一次」记下来由它消费。
        case reuse
        /// 现在不能跑（后台 / 未配置 / 没有挂书库）。
        case none
    }

    private(set) var isRunning = false
    /// 每启动一次 +1；退出时用它校验「清的是不是自己这一代」。
    private(set) var generation = 0
    /// 循环正在 sleep 时被要求立刻补一次。
    private(set) var wakeRequested = false

    mutating func requestStart(immediate: Bool, canRun: Bool) -> StartDecision {
        guard canRun else { return .none }
        if isRunning {
            if immediate { wakeRequested = true }
            return .reuse
        }
        isRunning = true
        generation += 1
        wakeRequested = false
        return immediate ? .startImmediate : .startDelayed
    }

    /// 循环退出时调用。返回 true = 这次退出属于当前这一代，调用方应把句柄置 nil。
    mutating func loopExited(generation: Int) -> Bool {
        guard isRunning, generation == self.generation else { return false }
        isRunning = false
        wakeRequested = false
        return true
    }

    /// 主动停止（进后台 / 换服务器 / 未配置）：让在途循环的退出回调失效。
    mutating func stop() {
        isRunning = false
        generation += 1
        wakeRequested = false
    }

    /// 循环在等待检查点消费「立刻补一次」。
    mutating func consumeWakeRequest() -> Bool {
        guard wakeRequested else { return false }
        wakeRequested = false
        return true
    }
}

/// 「本机保存后立刻补一次被动拉取」的节流（纯逻辑，单测直接跑）。
///
/// 连续翻页时每翻一页都会保存一次，若每次都唤醒被动循环 = 每页都去 list
/// 一遍服务器记录目录。窗口内只放行**第一次**触发，后面的直接丢弃；
/// 窗口从放行时刻起算，因此活跃阅读时最多每 `interval` 秒补一轮增量拉取。
struct PassiveWakeThrottle: Equatable {
    let interval: TimeInterval
    private(set) var lastRequestedAt: Date?

    init(interval: TimeInterval = 15) {
        self.interval = interval
    }

    /// 这次触发能不能唤醒循环。返回 true 时已记下本轮窗口起点。
    mutating func shouldRequest(now: Date) -> Bool {
        if let last = lastRequestedAt, now.timeIntervalSince(last) < interval {
            return false
        }
        lastRequestedAt = now
        return true
    }
}

/// 给异步等待一个硬上界（P0-1 转圈修复）。
///
/// 后台 SMB 调用即使自身有 60s 传输超时，串行链前面卡住 / 多步叠加也会让
/// 「立即同步」「同步阅读记录」的无界 `await` 一直转圈。这里用非结构化任务赛跑：
/// 超时立刻返回 `.timedOut` 并取消孤儿任务，调用方据此复位运行状态并给出可见错误；
/// 孤儿任务之后返回的结果被丢弃，不会再改 UI 状态。
@MainActor
enum MainActorTimeout {
    enum Result<T> {
        case finished(T)
        case timedOut
    }

    static func race<T>(
        seconds: TimeInterval,
        operation: @escaping @MainActor () async -> T
    ) async -> Result<T> {
        let state = RaceState<T>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<T>, Never>) in
            state.continuation = continuation
            let work = Task { @MainActor in
                let value = await operation()
                state.finish(.finished(value))
            }
            state.work = work
            let clamped = seconds.isFinite ? max(seconds, 0) : (seconds > 0 ? 1e12 : 0)
            let nanos = UInt64(min(clamped * 1_000_000_000, 1e18))
            let timer = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                state.finish(.timedOut)
            }
            state.timer = timer
        }
    }
}

@MainActor
private final class RaceState<T> {
    var continuation: CheckedContinuation<MainActorTimeout.Result<T>, Never>?
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?
    private var finished = false

    func finish(_ result: MainActorTimeout.Result<T>) {
        guard !finished else { return }
        finished = true
        if case .timedOut = result { work?.cancel() }
        timer?.cancel()
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// 单次手动同步的尝试令牌（P1-3）：超时后只把令牌标成 abandoned，
/// 串行链里的孤儿闭包晚到返回时据此拒绝再改 `states` / `alert`。
@MainActor
final class SyncAttemptToken {
    private(set) var abandoned = false
    func abandon() { abandoned = true }
}

@MainActor
final class ReaderSyncCoordinator: ObservableObject {
    static let shared = ReaderSyncCoordinator()

    /// 全量同步（「立即同步」/「刷新书库」）总等待上限：超时给出可见错误并复位状态，
    /// 不再等底层 SMB 逐个 60s 超时叠加。
    ///
    /// P1-5 依据：仓库实测文档记录首轮无 baseline 逐本读 274 份记录需 2–3 分钟
    ///（docs/AGENT-IOS-SYNC-P1-REPORT.md:118 等），后续增量约 18s。45s 会把正常首轮
    /// 稳定判死，故放宽到 300s 覆盖真实首轮；`waitForPassivePull`（最多 30s）不计入
    /// 该硬预算（见 `runFullSyncWithDeadline(waitForPassive:)`）。
    /// IOS-P2-01：`init` 的默认参数在 nonisolated 上下文求值，MainActor 隔离的
    /// static 属性会报 Swift 6 错误，故显式 `nonisolated`（纯常量，无状态）。
    nonisolated static let defaultFullSyncTimeout: TimeInterval = 300
    /// 单本「同步阅读记录」等待上限（含串行链排队）。
    nonisolated static let defaultManualSyncTimeout: TimeInterval = 30

    /// bookKey → 当前状态。未登记 / 从未同步过的服务器书默认 `.notSynced`。
    /// 冷启动会先从 `SyncStateLedger` hydrate 上次拉取结果，见 `refreshConfiguration`。
    @Published private(set) var states: [String: SyncState] = [:]
    /// 当前服务器身份下有待重试记录的 bookKey（重启后从磁盘扫描重建）。
    @Published private(set) var pendingKeys: Set<String> = []
    /// 当前身份下已有成功同步基线的 bookKey（冷启动判断「同步过」的持久证据）。
    private var baselineKeys: Set<String> = []
    /// 同步状态快照的防抖写盘任务（阅读器连续翻页时合并成一次写）。
    private var statePersistTask: Task<Void, Never>?
    @Published var alert: SyncAlert?
    @Published var conflict: SyncConflictPrompt?

    // MARK: 全量同步状态（设置页「立即同步」显示上次时间与结果）

    /// 上次手动全量同步结束时间（持久化，重启后仍然显示）。
    @Published private(set) var lastFullSyncAt: Date?
    /// 上次手动全量同步的结果摘要（持久化）。
    @Published private(set) var lastFullSyncSummary: String = ""
    /// 全量同步进行中（设置页两个入口共用同一状态，避免重复点击）。
    @Published private(set) var isFullSyncRunning = false
    /// 最近一次前台被动拉取完成时间（只用于诊断，不做主界面文案）。
    @Published private(set) var lastPassivePullAt: Date?

    private static let lastFullSyncAtKey = "bookself.sync.lastFullSyncAt"
    private static let lastFullSyncSummaryKey = "bookself.sync.lastFullSyncSummary"
    /// 前台被动拉取间隔：30 秒一轮（拉取本身是增量的：一次 list 只读变化的书）。
    /// 本机保存推送成功后还会立刻补一轮，见 `requestPassiveWake`。
    /// 非 private：测试直接断言这个常量，防止以后被悄悄改回分钟级。
    static let passivePullInterval: TimeInterval = 30
    /// 被动拉取一次最多读多少本记录：274 本全量读会让后台 SMB 一直忙，
    /// 只按 home.json 里「另一台设备刚更新过」的书做增量拉取，剩下的下一轮补。
    private let passivePullLimit = 10
    /// 挂在当前 App 上的书库（由 RootView 注册），被动拉取用它刷新书架 / 首页。
    private weak var attachedLibrary: LibraryStore?
    private var passiveLoop: Task<Void, Never>?
    /// 被动循环生命周期（防重入 / 自然退出后重启 / immediate 唤醒）。见 `PassiveLoopState`。
    private var passiveState = PassiveLoopState()
    /// 阅读器保存推送成功 → 立刻补一轮被动拉取；连续翻页由 15s 窗口压成一轮。
    private var passiveWakeThrottle = PassiveWakeThrottle(interval: 15)
    private var passiveRunning = false
    private var foregroundActive = true

    private var currentIdentity = ""
    /// 当前配置对应的同步目标（含独立的 SMBClient，连接可复用）——**自动路径**专用
    /// （30 秒被动循环 / 阅读器保存 / 待重试重放）。饱和后的恢复闸会按自动预算限流。
    private var cachedTarget: RecordSyncTarget?
    /// 同一配置下的**用户显式路径**目标（「立即同步」整条链路）。单独缓存，绝不与
    /// 自动目标串用：它的 client 是 `userInitiatedByDefault == true`，被自动路径复用
    /// 就等于把自动同步也放进了用户豁免（P2-B 的反向越权）。
    private var cachedUserTarget: RecordSyncTarget?
    /// 按 bookKey 的串行任务链：阅读器保存、手动同步、重试、打开书读记录共用一条队列，
    /// 永远不会出现两次 load→merge→save 交错把对方字段盖掉。
    /// 定义在 SidecarStore.swift（`SerialTaskChain`），纯逻辑可单测。
    private let chains = SerialTaskChain()
    /// 按「服务器身份 + 准入路径」缓存：syncer 持有 remote（SidecarStore → SMBClient），
    /// 自动与用户两条 target 的 client 默认值不同，不能共用一个 syncer。
    private var syncers: [String: BookRecordSyncer] = [:]
    private var lastRetryAt: Date = .distantPast
    /// 自动重试的最小间隔：切回前台很频繁，不能每次都去敲服务器。
    private let retryInterval: TimeInterval = 60

    /// 阅读计划（每日目标 + 阅读时长）也走同一条服务器侧车：
    /// 与书籍记录共用串行链、服务器身份与待重试语义，但文件是独立的
    /// `.bookself/reading-plan.json`，不碰 bookKey / locator / deletions 契约。
    private var lastReadingPlanSyncAt: Date = .distantPast
    /// 计划同步的最小间隔：和记录重试一样，避免切前台就敲服务器。
    private let readingPlanSyncInterval: TimeInterval = 60
    private static let readingPlanChainKey = "$reading-plan"

    private var fullSyncTimeout: TimeInterval
    private var manualSyncTimeout: TimeInterval
    /// 当前全量同步的运行令牌；超时后令牌仍留在 `activeFullSyncToken` 表示孤儿任务未收尾。
    private var activeFullSyncToken: UUID?
    /// 超时留下的孤儿 `performFullSync` 仍在跑：阻止新的 fullSync / 被动拉取并发写 home.json（P1-4）。
    private var fullSyncOrphanActive = false
    /// 手动同步尝试令牌（按 bookKey）：超时后晚到的 `.notSynced` / alert 不得覆盖 `.failed`（P1-3）。
    private var manualSyncAttempts: [String: SyncAttemptToken] = [:]

    /// 供单测断言：超时孤儿尚未结束时为 true。
    var hasOrphanedFullSync: Bool { fullSyncOrphanActive }

    init(
        fullSyncTimeout: TimeInterval = ReaderSyncCoordinator.defaultFullSyncTimeout,
        manualSyncTimeout: TimeInterval = ReaderSyncCoordinator.defaultManualSyncTimeout
    ) {
        self.fullSyncTimeout = fullSyncTimeout
        self.manualSyncTimeout = manualSyncTimeout
        let defaults = UserDefaults.standard
        if let stamp = defaults.object(forKey: Self.lastFullSyncAtKey) as? Double, stamp > 0 {
            lastFullSyncAt = Date(timeIntervalSince1970: stamp)
        }
        lastFullSyncSummary = defaults.string(forKey: Self.lastFullSyncSummaryKey) ?? ""
        refreshConfiguration()
    }

    // MARK: - 阅读计划同步

    /// 把本机阅读目标与阅读时长并入服务器侧车：读远端 → 合并 → 写回 → 更新本机。
    /// 断网 / 读失败时把本次快照落成待重试（`SyncMeta/<服务器>/plan/pending.json`），
    /// 下次 `retryPendingIfNeeded` / 前台被动拉取会重放；全程绑定发起时的服务器身份。
    ///
    /// 非 await 版本供阅读器退出、切后台这类「不等结果」的路径使用。
    func syncReadingPlan(force: Bool = false) {
        Task { @MainActor in
            _ = await self.syncReadingPlanNow(force: force)
        }
    }

    /// await 版本：设置页「立即同步」/「同步阅读计划」要拿到成功或失败原因。
    @discardableResult
    func syncReadingPlanNow(
        force: Bool = false,
        target injected: RecordSyncTarget? = nil
    ) async -> ReadingPlanSyncResult {
        if !force, Date().timeIntervalSince(lastReadingPlanSyncAt) < readingPlanSyncInterval {
            return ReadingPlanSyncResult(success: true, message: "刚刚同步过")
        }
        guard let target = injected ?? makeTarget() else {
            return ReadingPlanSyncResult(success: false, message: "还没有配置服务器")
        }
        lastReadingPlanSyncAt = Date()
        // 同步窗口从这里开始：读服务器 + saveReadingPlan 的 SMB 往返里用户可能还在
        // 改目标，apply 前要和这个快照比一次。
        let goalAtStart = ReadingPlanLocal.goalMinutes()
        return await serializedPlan {
            guard self.matchesCurrentConfiguration(target.identity) else {
                return ReadingPlanSyncResult(success: false, message: "服务器配置已改变，本次计划同步作废")
            }
            let meta = self.metaStore(for: target)
            let deviceID = ReadingPlanLocal.deviceID()

            // 基线用于判断「用户是否在本机改过目标」：与基线一致说明没改，
            // 沿用基线里的修改时间；改过 → 本次同步时刻；从未同步过 → 空串，
            // 让服务器上已有的目标优先。
            var local = ReadingPlanRecord.makeLocal(
                goalMinutes: ReadingPlanLocal.goalMinutes(),
                ownDays: ReadingPlanLocal.ownDays(),
                deviceID: deviceID,
                baseline: meta.readReadingPlanBaseline(),
                now: Date()
            )
            if let pending = meta.readReadingPlanPending() {
                local = ReadingPlanRecord.merged(local: local, remote: pending)
            }

            // 先落本机待重试副本：SMB 写入途中 App 被挂起 / 杀掉，这份快照还在。
            if !meta.writeReadingPlanPending(local) {
                NSLog("Bookself: 阅读计划待重试副本写入失败（磁盘不可写？），本次同步可能无法续接")
            }

            do {
                // 吸收旧版阅读时长快照（混合版本期间旧客户端只写这个目录）。
                // 尽力而为：旧目录不存在 / 单个文件损坏都不能让整次计划同步失败，
                // 否则新版本会把「计划永远同步不上去」变成常态。
                let legacy = (try? await target.store.loadLegacyReadingTimeSegments()) ?? [:]
                if !legacy.isEmpty {
                    var legacyPlan = ReadingPlanRecord()
                    legacyPlan.days = ReadingPlanRecord.daysFromDeviceSegments(legacy)
                    local = ReadingPlanRecord.merged(local: local, remote: legacyPlan)
                    if !meta.writeReadingPlanPending(local) {
                        NSLog("Bookself: 吸收旧版阅读时长后待重试副本写入失败")
                    }
                }
                let remoteSnapshot = try await target.store.loadReadingPlanSnapshot()
                let remote = remoteSnapshot.record
                // 服务器还没有计划文件时以本机为准，不能拿默认值参与合并
                // （否则用户设的 10 分钟目标会被默认 30 分钟盖掉）。
                let merged = remote.map { ReadingPlanRecord.merged(local: local, remote: $0) } ?? local
                let final: ReadingPlanRecord
                var wroteRemote = false
                // 读自 `.bak` / 主文件损坏时，即使内容看起来已经一致也必须写一次：
                // 要把有效内容重新落回主文件，否则 Android / 旧客户端会一直读到坏文件。
                if let remote, remoteSnapshot.source == .main,
                   ReadingPlanRecord.sameContent(remote, merged) {
                    // 服务器已包含本机全部改动：不写，服务器那份就是最新基线。
                    final = remote
                } else {
                    // saveReadingPlan 会拿跨设备锁、再读一次服务器最新副本并合并，
                    // 返回的是**回读确认过**的最终内容。本机 apply / 基线必须用它，
                    // 不能用上面的 `merged`：另一台设备在窗口里写进来的秒数或目标
                    // 只在最终内容里，用旧 merged 会让本机基线落后于服务器。
                    final = try await target.store.saveReadingPlan(merged)
                    wroteRemote = true
                }
                guard self.matchesCurrentConfiguration(target.identity) else {
                    return ReadingPlanSyncResult(
                        success: false,
                        message: "服务器配置已改变，本次计划同步作废",
                        wroteRemote: wroteRemote,
                        merged: final
                    )
                }
                // 用户在本次读服务器 / 写服务器期间改了目标：合并结果里的目标作废，
                // 保留用户当前值（否则目标被回退，随后防抖上传的也是回退值）。
                // 下一次同步（0.8s 防抖或前台被动）用新目标重新 LWW 上传。
                let goalGuard = ReadingPlanGoalGuard(
                    goalAtStart: goalAtStart,
                    goalNow: ReadingPlanLocal.goalMinutes()
                )
                ReadingPlanLocal.apply(
                    final,
                    settings: target.settings,
                    goalOverride: goalGuard.goalOverride
                )
                // IOS-P1-11：基线落盘失败不能再无条件清掉待重试副本 —— 否则下一轮
                // 读到「从没同步过」，会把服务器上的目标当默认值压过来、并且丢掉本机
                // 这次没来得及落盘的时长。写成功才清；失败就留着让下一轮重放。
                if meta.writeReadingPlanBaseline(final) {
                    meta.clearReadingPlanPending()
                } else {
                    NSLog("Bookself: 阅读计划基线写入失败，保留待重试副本等下一轮重放")
                }
                // 把本机时长写回旧目录，旧客户端也能看到这台设备的进度（尽力而为）。
                try? await target.store.writeLegacyReadingTimeSnapshot(
                    deviceID: deviceID,
                    days: ReadingPlanRecord.ownDays(final, deviceID: deviceID)
                )
                var message = wroteRemote ? "阅读计划已上传并合并" : "阅读计划已是最新"
                if let preserved = goalGuard.goalOverride {
                    message += "（同步期间改的目标 \(preserved) 分钟已保留，稍后上传）"
                }
                return ReadingPlanSyncResult(
                    success: true,
                    message: message,
                    wroteRemote: wroteRemote,
                    merged: final
                )
            } catch {
                // 网络 / IO 失败：本机值不动，pending 留在磁盘，下次重试再推。
                NSLog("Bookself: 阅读计划同步失败（已暂存本机）：\(error.localizedDescription)")
                return ReadingPlanSyncResult(
                    success: false,
                    message: "阅读计划同步失败：\(error.localizedDescription)"
                )
            }
        }
    }

    /// 阅读计划专用串行链；和书籍记录共用 `chains`，key 不会与 bookKey（纯 hex）冲突。
    private func serializedPlan<T>(_ work: @escaping @MainActor () async -> T) async -> T {
        await chains.enqueue(key: Self.readingPlanChainKey, work: work).value
    }

    // MARK: - 身份与元数据目录

    /// 与 `BookCache` 同一套「服务端身份」口径：host:port/share/folder，
    /// 不含用户名与密码（换账号不该把同一批记录当成另一个服务器）。
    nonisolated static func identity(for settings: ServerSettings) -> String {
        guard settings.isConfigured else { return "" }
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let share = settings.share.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = settings.port == 0 ? 445 : settings.port
        let folder = SMBClient.normalizedPath(settings.folderPath)
        return "smb://\(host):\(port)/\(share)\(folder)"
    }

    /// 元数据子目录名。用 SHA-256 前 16 个 hex 字符，避免路径里的字符问题。
    nonisolated static func directoryName(for identity: String) -> String {
        let digest = SHA256.hash(data: Data(identity.utf8))
        return "server-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 取消已读完写出的 pending 的 reason 标记。打开书时据此（结合 LibraryStore 的
    /// 完成状态时间）识别「刚取消」的待重试记录，普通翻页 pending 不受影响。
    nonisolated static let cancelPendingReason = "取消已读完，等待同步"

    /// 打开书时裁定「本机 pending 的内容时间不早于服务器」而保留本机进度时写的 reason
    /// （P0-3）。与取消标记区分：取消 pending 仍用 `cancelPendingReason`，两者的消费方
    /// （`LibraryStore.presentingCanceledPendings`）只认取消标记。
    nonisolated static let localPendingReason = "本机进度更新更晚，等待同步"

    /// 指定服务器身份（nil / 空 = 本机回退记录）的同步元数据目录。
    /// 与 `metaStore(for target)` 同一布局，供「非当前服务器 / 配置缺失」的直接写入路径
    /// 把取消记录暂存到正确身份的 pending 队列（P1-1）。
    nonisolated static func metaDirectory(for identity: String?) -> URL {
        guard let identity, !identity.isEmpty else { return metaRoot }
        return metaRoot.appendingPathComponent(directoryName(for: identity), isDirectory: true)
    }

    nonisolated private static var metaRoot: URL {
        CoverStore.documentsDirectory
            .appendingPathComponent("Records", isDirectory: true)
            .appendingPathComponent("SyncMeta", isDirectory: true)
    }

    private func metaStore(for target: RecordSyncTarget) -> FileSyncMetaStore {
        FileSyncMetaStore(
            directory: Self.metaRoot.appendingPathComponent(target.directoryName, isDirectory: true)
        )
    }

    /// 扫一遍当前身份的 baseline 目录，重建「同步过」的持久证据。
    private static func scanBaselines(identity: String) -> Set<String> {
        guard !identity.isEmpty else { return [] }
        let directory = metaRoot
            .appendingPathComponent(directoryName(for: identity), isDirectory: true)
            .appendingPathComponent("base", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return String(name.dropLast(5))
        })
    }

    private static func ledger(identity: String) -> SyncStateLedger? {
        guard !identity.isEmpty else { return nil }
        return SyncStateLedger(
            directory: metaRoot.appendingPathComponent(directoryName(for: identity), isDirectory: true)
        )
    }

    /// 冷启动时恢复上次拉取写入的状态快照。
    private static func loadStates(identity: String) -> [String: SyncState] {
        ledger(identity: identity)?.load() ?? [:]
    }

    /// 把当前状态快照落盘（失败只影响冷启动显示，不影响同步本身）。
    private func persistStates(identity: String? = nil) {
        let identity = identity ?? currentIdentity
        guard !identity.isEmpty, identity == currentIdentity else { return }
        Self.ledger(identity: identity)?.save(states)
    }

    /// 防抖写盘：阅读器每翻一页都会更新状态，合并到最后一次改动后 0.8s。
    private func scheduleStatePersist(identity: String? = nil) {
        let identity = identity ?? currentIdentity
        guard !identity.isEmpty else { return }
        statePersistTask?.cancel()
        statePersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self, self.currentIdentity == identity else { return }
            self.persistStates(identity: identity)
        }
    }

    /// 扫一遍当前身份的 pending 目录，重建内存里的待重试集合。
    private static func scanPending(identity: String) -> Set<String> {
        guard !identity.isEmpty else { return [] }
        let serverDirectory = metaRoot
            .appendingPathComponent(directoryName(for: identity), isDirectory: true)
        // 先迁移旧布局：`base/reading-plan.json`、`pending/reading-plan.json` 必须搬进
        // `plan/`（P0-04），否则下面的列举会把计划当成书，留下永远删不掉的待重试。
        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)
        return bookKeys(
            fromPendingNames: pendingFileNames(
                in: serverDirectory.appendingPathComponent("pending", isDirectory: true)
            )
        )
    }

    /// 阅读计划的元数据不是书：旧布局曾把它写进书籍 `pending/`，被 scanPending 当书，
    /// 于是全量同步永久多一条「仍待重试 1 本」，`retryPending("reading-plan")` 又用
    /// 书籍记录格式解码（必然失败），文件永远删不掉（P0-04）。新布局已挪走，这里保留
    /// 过滤以兼容老版本残留文件。
    nonisolated static let nonBookPendingKeys: Set<String> = ["reading-plan"]

    /// `pending/` 目录里的文件名（测试可注入临时目录）。
    nonisolated static func pendingFileNames(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    /// 文件名 → 书籍 key 集合；排除阅读计划等非书籍键（P0-04）。
    nonisolated static func bookKeys(fromPendingNames names: [String]) -> Set<String> {
        Set(names.compactMap { name -> String? in
            guard name.hasSuffix(".json") else { return nil }
            let key = String(name.dropLast(5))
            return nonBookPendingKeys.contains(key) ? nil : key
        })
    }

    /// 设置页换服务器 / 换文件夹后调用：只清掉「真的换了服务器身份」时的界面状态与串行链。
    ///
    /// 旧实现无条件 `chains = [:]`：在设置页把缓存上限从 300MB 改成 50MB、改服务器显示名
    /// 这类与本服务器身份无关的字段，也会把正在等待的按 bookKey 串行链清空。旧任务继续
    /// 跑，新任务不再 await 旧任务，两次 `loadRecord → save` 交错（直写路径没有
    /// `guardedSave` 兜底），本来一次能成的写入变成 stale 或互相覆盖。
    func configurationChanged() {
        let newIdentity = Self.identity(for: ServerSettingsStore.shared.settings)
        configurationChanged(newIdentity: newIdentity)
    }

    /// 只比服务器身份（host:port/share/folder）。同一身份下任何设置变化都不打断串行链。
    func configurationChanged(newIdentity: String) {
        alert = nil
        conflict = nil
        cachedTarget = nil
        cachedUserTarget = nil
        if Self.shouldResetChains(currentIdentity: currentIdentity, newIdentity: newIdentity) {
            // 身份变了：旧链写的是另一台服务器 / 另一个目录，留着只会与新链并行。
            // 旧任务自身的身份守卫（`matchesCurrentConfiguration`）会作废它的 UI 结果。
            chains.reset()
        }
        refreshConfiguration(identity: newIdentity)
        if ServerSettingsStore.shared.settings.isConfigured {
            startPassiveLoop(immediate: true)
        } else {
            stopPassiveLoop()
        }
    }

    /// 串行链只在服务器身份变化时清空：改缓存上限、改服务器显示名、改字号这类设置
    /// 不影响「每本书串行」，清了会让新旧任务并行做 load→save。
    static func shouldResetChains(currentIdentity: String, newIdentity: String) -> Bool {
        currentIdentity != newIdentity
    }

    private func refreshConfiguration(identity: String? = nil) {
        let identity = identity ?? Self.identity(for: ServerSettingsStore.shared.settings)
        if identity != currentIdentity {
            currentIdentity = identity
            // 冷启动 / 换服务器：先恢复上次拉取写入的状态快照，而不是清空回到
            // 全部 `.notSynced`。下一次拉取会按实际内容修正过期的条目。
            states = Self.loadStates(identity: identity)
            syncers = [:]
            cachedTarget = nil
            cachedUserTarget = nil
            baselineKeys = Self.scanBaselines(identity: identity)
        }
        pendingKeys = Self.scanPending(identity: identity)
    }

    private func matchesCurrentConfiguration(_ identity: String) -> Bool {
        Self.identity(for: ServerSettingsStore.shared.settings) == identity
    }

    /// 发起一次同步用的配置快照；未配置服务器时返回 nil。
    ///
    /// 同一个配置复用同一个 target（也就复用同一条 SMB 连接）：每次退出阅读页
    /// 都新建 `SMBClient` 会重握手一次，退书/进后台都会卡一下。
    ///
    /// `userInitiated`：见 `RecordSyncTarget.userInitiated`。真/假两条 target 各自
    /// 缓存（各自的 client），互不串用；默认 false = 自动路径。
    private func makeTarget(userInitiated: Bool = false) -> RecordSyncTarget? {
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        let password = settingsStore.password
        guard settings.isConfigured else {
            cachedTarget = nil
            cachedUserTarget = nil
            return nil
        }
        let identity = Self.identity(for: settings)
        guard !identity.isEmpty else { return nil }

        let cached = userInitiated ? cachedUserTarget : cachedTarget
        if let cached,
           cached.identity == identity,
           cached.settings == settings,
           cached.password == password {
            return cached
        }

        let folder = SMBClient.normalizedPath(settings.folderPath)
        // 准入路径绑定在 client 上：SidecarStore（以及它内部的每一次读写与重试）
        // 都靠 `userInitiatedByDefault` 决定饱和后走 allowedUser 还是自动预算。
        let client = SMBClient(
            settings: settings, password: password, userInitiatedByDefault: userInitiated
        )
        let target = RecordSyncTarget(
            identity: identity,
            settings: settings,
            password: password,
            folderPath: folder,
            store: SidecarStore(client: client, folderPath: folder, serverIdentity: identity),
            directoryName: Self.directoryName(for: identity),
            userInitiated: userInitiated
        )
        if userInitiated {
            cachedUserTarget = target
        } else {
            cachedTarget = target
        }
        return target
    }

    /// syncer 的缓存键：必须带上准入路径。syncer 持有 `remote`（SidecarStore → client），
    /// 复用自动那条会让「立即同步」的后几步又落回自动闸门（P1-2）。
    private static func syncerKey(for target: RecordSyncTarget) -> String {
        target.identity + (target.userInitiated ? "|user" : "|auto")
    }

    private func syncer(for target: RecordSyncTarget) -> BookRecordSyncer {
        let key = Self.syncerKey(for: target)
        if let existing = syncers[key] { return existing }
        // 不传 onState：状态机走下面的 handle()，避免 actor 回调与主线程写入
        // 交叉后出现「刚显示的冲突又被 inProgress 覆盖」这类乱序。
        let syncer = BookRecordSyncer(remote: target.store, meta: metaStore(for: target))
        syncers[key] = syncer
        return syncer
    }

    // MARK: - 书 / bookKey / 状态

    /// 服务器书且服务器已配置才有 bookKey；本机书（含未配置回退）不参与同步。
    func bookKey(for book: Book) -> String? {
        let settings = ServerSettingsStore.shared.settings
        guard book.originResolved == .server,
              settings.isConfigured,
              book.remoteShelfIdentity == nil || book.remoteShelfIdentity == Self.identity(for: settings),
              let path = book.remotePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return SidecarStore.bookKey(forRelativePath: path)
    }

    func state(for book: Book) -> SyncState {
        guard let key = bookKey(for: book) else { return .notSyncable }
        // 冲突 / 正在同步是用户眼前正在发生的事，优先于磁盘上的 pending。
        if let state = states[key], state == .conflict || state == .inProgress {
            return state
        }
        // 磁盘上的 pending 比内存里的旧快照可信：阅读器刚写入未推送的改动，
        // 不能被冷启动 hydrate 的 `.upToDate` 盖成「已同步」。
        if pendingKeys.contains(key) { return .pending }
        if let state = states[key] { return state }
        // 有成功基线的书 = 至少同步成功过一次；冷启动没有状态快照时用它兜底，
        // 不再把整库显示成「未同步」。
        if baselineKeys.contains(key) { return .upToDate }
        return .notSynced
    }

    func canSyncManually(_ book: Book) -> Bool {
        bookKey(for: book) != nil
    }

    /// 阅读器「上次记录没写上去」的标记 key（与 ReaderView 共用同一口径）。
    static func failureFlagKey(bookID: UUID) -> String {
        "bookself.reader.syncFailed.\(bookID.uuidString)"
    }

    // MARK: - 串行队列

    /// 把任务接到这本书的串行链尾，并在返回前**同步**登记链尾。
    ///
    /// `enqueueReaderSave` 必须立刻占住链尾：旧实现把 `serialized` 包在外层
    /// `Task` 里，链尾要等那个 Task 真正开跑才登记。退出阅读页的保存与紧接着的
    /// 「同步阅读记录」是两个独立 Task，后者可能先跑，读不到刚排进来的退出保存，
    /// 于是拿着旧服务器记录报「已同步」，随后还可能清掉 pending——旧进度就是这样复活的。
    @discardableResult
    private func enqueueSerialized(
        _ key: String,
        _ work: @escaping @MainActor () async -> SyncOutcome?
    ) -> Task<SyncOutcome?, Never> {
        chains.enqueue(key: key, work: work)
    }

    private func serialized(
        _ key: String,
        _ work: @escaping @MainActor () async -> SyncOutcome?
    ) async -> SyncOutcome? {
        await chains.enqueue(key: key, work: work).value
    }

    // MARK: - 阅读器日常保存

    /// 阅读器保存（翻页 / 书签 / 标注 / 退出）的入口。
    /// 立即返回；真正的工作在长期队列里跑完，阅读页已经消失也不会被取消。
    ///
    /// `base` 只给「打开书时迁移旧标注坐标」用：那条写回不是用户翻页产生的，
    /// 必须以刚读到的服务器权威记录为底稿，不能拿本机旧基线里的页号去覆盖服务器。
    ///
    /// - Returns: 是否成功排进队列。`bookKey` / 当前服务器目标缺失时返回 false，
    ///   调用方（取消已读完）必须自己兜底落 pending，不能把「没排队」当成已保存（P1-1）。
    @discardableResult
    func enqueueReaderSave(
        book: Book,
        base: BookRecord? = nil,
        pendingReason: String = "阅读器保存，等待同步",
        mutate: @escaping (inout BookRecord) -> Void
    ) -> Bool {
        guard let key = bookKey(for: book), let target = makeTarget() else { return false }
        let relativePath = book.remotePath ?? ""
        let title = book.title
        let bookID = book.id

        // 这里的 `enqueueSerialized` 会**同步**把链尾登记到 `chains[key]`：
        // 紧随其后的手动同步一定能等到这次保存跑完，不会拿着旧服务器记录先报成功。
        enqueueSerialized(key) {
            // 排队期间切换了服务器也照常写 `target`（发起时的那台 / 那个目录）：
            // 直接 `return nil` 会让刚刚在书里加的书签、写的笔记永久丢失，
            // 而写回旧服务器本身是安全的（target 自带连接与密码快照）。
            // 界面结果是否发布由 `handle()` 的身份守卫决定。
            let meta = self.metaStore(for: target)
            let outcome = await Self.performReaderSave(
                key: key,
                relativePath: relativePath,
                title: title,
                meta: meta,
                base: base,
                pendingReason: pendingReason,
                mutate: mutate,
                loadRemote: { try await target.store.loadRecord(bookKey: key) },
                onPendingStaged: {
                    // 只有仍然属于当前配置才登记到内存里的待重试集合 / 状态：
                    // 旧配置的 pending 文件在它自己的身份目录下，由那台服务器重扫时发现。
                    guard self.matchesCurrentConfiguration(target.identity) else { return }
                    self.pendingKeys.insert(key)
                    self.states[key] = .inProgress
                },
                sync: { await self.syncer(for: target).sync(bookKey: key, local: $0) }
            )
            self.handle(outcome, bookID: bookID, key: key, trigger: .reader, target: target)
            // 推送完成：本机刚写进服务器的进度，另一台设备按 30s 被动间隔就能看到；
            // 本机也顺带立刻拉一轮，看到对方在上一次间隔里写进来的更新。
            // 只对真正同步成功的保存补拉（离线 / 冲突时拉也拉不到，别白敲服务器）。
            if case .synchronized = outcome {
                self.requestPassiveWake()
            }
            return outcome
        }
        return true
    }

    /// 阅读器保存的两阶段落盘（纯逻辑，可单测顺序契约）。
    ///
    /// 一阶段：用 `pending ?? baseline` 当底稿，`mutate` 之后**立刻**原子写 pending ——
    /// 这时还没有碰网络。旧实现先 `await loadRecord` 再写 pending，App 在 SMB 读等待
    /// 期间被挂起 / 上滑杀掉时，这次翻页 / 标注从未落盘，下次打开回到上一页。
    /// 二阶段：读远端做正式合并（读失败就保留已落盘的 pending，由 syncer 重试）；
    /// 合并后保留本地标量（本次写入方胜出），再 mutate 一次补齐远端集合上的删除意图。
    ///
    /// `base` 仅用于打开时的迁移写回：此时「本次写入方」不是用户，标量必须来自
    /// 刚读到的服务器权威记录，不能拿 `baseline` 里的旧页号去推远端。
    @discardableResult
    static func performReaderSave(
        key: String,
        relativePath: String,
        title: String,
        meta: any SyncMetaStore,
        base: BookRecord? = nil,
        pendingReason: String = "阅读器保存，等待同步",
        mutate: (inout BookRecord) -> Void,
        loadRemote: () async throws -> BookRecord?,
        onPendingStaged: () -> Void,
        sync: (BookRecord) async -> SyncOutcome
    ) async -> SyncOutcome {
        var local = base ?? meta.readPending(key)?.record
            ?? meta.readBaseline(key)
            ?? BookRecord(bookKey: key, relativePath: relativePath, title: title)
        local.bookKey = key
        if local.relativePath.isEmpty { local.relativePath = relativePath }
        if local.title.isEmpty { local.title = title }

        // 一阶段：改动先落本机。
        mutate(&local)
        local.updatedAt = Date()
        local.deviceName = SidecarStore.deviceName
        let staged = meta.writePending(
            key,
            PendingEdit(record: local, reason: pendingReason, stagedAt: Date())
        )
        if staged {
            onPendingStaged()
        } else {
            // 磁盘写失败时不能回调「已暂存在本机」：UI 会谎报这次改动保住了（P2-5'）。
            NSLog("Bookself: 阅读器保存暂存本机失败（磁盘不可写？）：《\(title)》")
        }

        // 二阶段：读远端合并（失败不影响已落盘的 pending）。
        if let remote = try? await loadRemote(), remote != local {
            let scalars = local
            local = SidecarStore.merged(local: local, remote: remote)
            local = BookRecordSyncPlanner.withScalars(local, scalarFrom: scalars)
            local.bookKey = key
            if local.relativePath.isEmpty { local.relativePath = relativePath }
            if local.title.isEmpty { local.title = title }
            // 再执行一次 mutate：删除墓碑 / 书签快照要作用在「含远端集合」的那份上，
            // 否则远端那条本机这次没加载到的条目会被并集合并复活。
            mutate(&local)
            if local.updatedAt < scalars.updatedAt { local.updatedAt = scalars.updatedAt }
            let restaged = meta.writePending(
                key,
                PendingEdit(record: local, reason: pendingReason, stagedAt: Date())
            )
            if restaged {
                onPendingStaged()
            } else {
                // 合并后的那份没落盘：一阶段已成功落盘的那份 pending 仍在（若有），
                // 但不能因为这次失败就谎报一次新的暂存成功（P2-5'）。
                NSLog("Bookself: 阅读器保存合并后暂存本机失败（磁盘不可写？）：《\(title)》")
            }
        }

        // 写远端之前 pending 已在磁盘上：App 在读 / 写途中被杀也能重放。
        return await sync(local)
    }

    /// 打开书时读记录：服务器书读侧车，并把本机待重试的进度合并回来
    /// （否则断网期间读到的页号会退回上一次成功同步的位置）。
    ///
    /// - Parameter localCancelledAt: 本机 `LibraryStore` 记录的「已读完状态」最后修改时间。
    ///   非 nil 且 pending 是取消写出的 <1 进度时，打开书的标量用 pending，而不是服务器
    ///   还残留的旧 1.0（P0-2：取消后重开会被服务器旧记录反杀）。
    ///   普通 pending 的裁决已按内容时间统一（P0-3）：服务器不比本机新时保留本机进度，
    ///   服务器更新才采纳服务器——**不再**无条件「服务器优先」。
    func loadReadingRecord(
        for book: Book,
        localCancelledAt: Date? = nil
    ) async throws -> BookRecord? {
        guard let key = bookKey(for: book), let target = makeTarget() else {
            let route = RecordRouter.route(for: book)
            // 所属服务器已被删除：不读本机/当前服务器的同名路径，交给界面提示。
            if route.isBlocked { return nil }
            guard let loaded = try await route.backend.load(key: route.key) else { return nil }
            guard let context = await footnoteMigration(for: loaded, book: book) else { return loaded }
            let migrated = context.apply(loaded)
            guard migrated != loaded else { return loaded }
            do {
                try await route.backend.save(migrated)
            } catch {
                NSLog("Bookself: 本机记录迁移写回失败：《\(book.title)》\(error.localizedDescription)")
            }
            return migrated
        }

        let meta = metaStore(for: target)
        // P1-1：读服务器 + 合并 + 写 pending/baseline 必须和阅读器保存 / 手动同步 /
        // 自动重试排在**同一条 per-key 串行链**上。旧实现不在链上：用户点「同步阅读
        // 记录」后立刻打开同一本书，打开流程可能读到同步前的旧服务器记录，并在链上的
        // `commitSynced` 之后把旧值写回 pending/baseline；本次会话再加一条标注时，
        // `performReaderSave` 就以旧值为底稿，把服务器刚同步的新进度顶回去。
        //
        // 链内只允许直接读 target.store：不能再调 syncNow / serialized(key)，
        // 那会自己等自己而死锁。
        let task = chains.enqueueThrowing(key: key) { () async throws -> BookRecord? in
            let remote: BookRecord?
            do {
                remote = try await target.store.loadRecord(bookKey: key)
            } catch {
                // 断网打开书：读不到侧车，但本机还有待重试的那一份，先按它恢复页码，
                // 否则用户会看到进度退回到上一次成功同步的位置。
                if let pending = meta.readPending(key) {
                    return pending.record
                }
                throw error
            }

            guard let existing = remote else {
                // 服务器上没有这本书记录：可能是从未同步过（本机 pending 是唯一副本，
                // 可以直接用），也可能是 deleteRecord 写下的空文件墓碑。
                //
                // 墓碑绝不能直接返回本机 pending：阅读器会拿删除前的旧进度显示，下一次
                // 保存 / 自动重放再把它推回服务器，等于复活一条已删除的记录。
                // 探测报错时按「拿不到证据」保守处理（不复活删除），pending 保留在本机。
                let probe: RecordTombstoneProbe?
                do {
                    probe = try await target.store.recordTombstone(bookKey: key)
                } catch {
                    NSLog("Bookself: 打开书时墓碑探测失败，保守不恢复本机副本：《\(book.title)》\(error.localizedDescription)")
                    probe = nil
                }
                let opened = Self.openRecordWhenRemoteMissing(
                    pending: meta.readPending(key)?.record,
                    tombstone: probe
                )
                if opened == nil, case .tombstone? = probe {
                    // 墓碑压制：本机 pending / baseline 是删除前的旧副本。iOS 的
                    // `performReaderSave` 会把 pending 当底稿并把 updatedAt 盖成 now，
                    // 下一次保存 / 标注就会把旧进度推回服务器、顶掉墓碑。删除即删除：
                    // 旧副本直接清掉，之后用户重新阅读产生的新进度从空记录开始重建。
                    meta.clearPending(key)
                    meta.clearBaseline(key)
                    meta.clearServerStamp(key)
                    NSLog("Bookself: 打开书发现服务器记录已删除（墓碑），已清本机旧副本：《\(book.title)》")
                }
                return opened
            }

            if let pending = meta.readPending(key) {
                // 服务器有这本书的记录：本机 pending 与服务器标量按**内容时间**裁决
                // （P0-3）。旧规则是「服务器无条件优先，pending 可能只是上次没同步出去
                // 的旧位置」——它把「本机已读到 80%、服务器还是 20%」当成旧位置丢掉，
                // 一份副本都不留。现在：本机 pending 不早于服务器（`updatedAt >=`）就
                // 保留本机；服务器更新才采纳服务器。
                // 取消事实仍优先（P0-2）：服务器旧 1.0 不能反杀刚取消的 pending；
                // 只有服务器带着更晚的真实完成事件时间时才让服务器赢（P1-2）。
                // 集合仍按并集合并：本机新增的书签 / 笔记 / 标注一条都不丢。
                let verdict = SidecarStore.openingPendingVerdict(
                    pending, remote: existing, localCancelledAt: localCancelledAt
                )
                let opened = SidecarStore.openingRecordForPending(
                    pending, remote: existing, localCancelledAt: localCancelledAt
                )
                // 每次打开都把 pending 的标量改写成裁决结果（服务器赢时就是服务器值），
                // 否则用户只是「打开→退出」或加一条标注时，performReaderSave 以 pending
                // 当底稿，会把输掉的那份本机旧页号又推回服务器（P0-3 / 旧报告的现场）。
                let reason: String
                switch verdict {
                case .keepCanceledPending:
                    reason = Self.cancelPendingReason
                case .keepLocalPending:
                    reason = Self.localPendingReason
                case .serverWins:
                    reason = "打开时以服务器进度为准，标注待合并"
                }
                let saved = meta.writePending(
                    key,
                    PendingEdit(
                        record: opened,
                        reason: reason,
                        stagedAt: pending.stagedAt
                    )
                )
                guard saved else {
                    // 磁盘没落下这份裁决后的 pending：返回本机那份，保证界面与磁盘一致，
                    // 下次保存不会拿只存在内存里的标量当真值（P2-5）。
                    NSLog("Bookself: 打开书时更新 pending 失败（磁盘不可写？）：《\(book.title)》")
                    return pending.record
                }
                return opened
            }

            if BookRecordSyncer.isScalarless(existing) {
                // 服务器上有文件但没有任何可信阅读位置（历史版本在无本机快照时 push 过
                // progress 0 / page nil 的空记录）。不能把它写进 baseline，也不能拿空标量
                // 当权威：否则 performReaderSave 的底稿标量是空的，本机有效进度会在下一次
                // 保存后消失。但**不能连集合一起丢掉**：服务器记录若带书签 / 笔记 / 标注，
                // 必须返回给界面，否则重开书书签列表为空、标注不恢复，直到下一次写页号
                //（P2-新）。只有「无标量且无集合」才按「服务器没有记录」处理。
                return SidecarStore.openingRecordForScalarlessServer(
                    existing,
                    baseline: meta.readBaseline(key)
                )
            }

            // 没有待重试副本：把刚读到的服务器记录记为「上次成功同步的基线」。
            // 之后用户加标注 / 退出触发 performReaderSave 时，底稿的标量就是
            // 服务器值，不会拿更旧的 baseline 页号把服务器进度顶回去。
            if !meta.writeBaseline(key, existing) {
                NSLog("Bookself: 打开书时写 baseline 失败（磁盘不可写？）：《\(book.title)》")
            }
            return existing
        }
        let record = try await task.value
        guard let record else { return nil }
        return await migratedOnLoad(record, book: book, key: key)
    }

    /// 打开书时服务器上没有记录：区分「从未同步过」与「删除墓碑」，决定要不要把
    /// 本机 pending 交给阅读器。
    ///
    /// - 文件缺失（`.absent`）：本机是唯一副本，沿用本机记录（首次推送由同步层做）。
    /// - 墓碑（`.tombstone`）：默认**不返回**本机旧副本。阅读器一旦拿旧进度恢复页码，
    ///   下一次退出 / 标注保存就会把已删除的记录推回服务器，等于复活。只有本机内容的
    ///   `updatedAt` 明显晚于墓碑 mtime（删除后重新阅读）才允许交给阅读器；后续保存
    ///   由推送闸门按同一个 ±2s 窗口放行重建。
    /// - 探测失败（nil）：拿不到证据，按墓碑保守处理；pending 原样留在磁盘，
    ///   下次探测成功且本机确有更新时再放行。
    /// - 文件存在但读不出（`.alive` + `loadRecord` nil）：损坏记录不是删除，维持旧行为。
    nonisolated static func openRecordWhenRemoteMissing(
        pending: BookRecord?,
        tombstone: RecordTombstoneProbe?
    ) -> BookRecord? {
        switch tombstone {
        case .none:
            return nil
        case .some(.absent), .some(.alive):
            return pending
        case .some(.tombstone(let modifiedAt)):
            guard let pending, let modifiedAt else { return nil }
            return BookRecordSyncer.allowsTombstoneRebuild(pending, tombstoneAt: modifiedAt)
                ? pending
                : nil
        }
    }

    // MARK: - 删除整条阅读记录

    /// 删除这本书的阅读记录：先写服务器墓碑，**确认成功后才清本机副本**。
    ///
    /// 本机要清四份东西，缺一份都会让删除在下一轮同步里被复活：
    /// - `pending` / `baseline`（`RecordDeletionCore`）：还没上传的旧进度与上次同步快照；
    /// - 拉取指纹：否则下一轮会把刚写的墓碑当「服务器又变了」再拉一次；
    /// - 服务器不可达时退回本机暂存的记录（`LocalRecordStore`，按 `book.id` 存）。
    ///
    /// 墓碑写失败时本机副本必须原样保留——否则既没有删除标记，也丢了唯一一份进度。
    /// 此时返回 `false`，状态回到「未同步」，用户联网后可以重试。
    @discardableResult
    func deleteRecord(book: Book, library: LibraryStore? = nil) async -> Bool {
        guard let key = bookKey(for: book), let target = makeTarget() else { return false }
        states[key] = .inProgress
        let deleted = await serializedValue(key) {
            guard self.matchesCurrentConfiguration(target.identity) else { return false }
            let meta = self.metaStore(for: target)
            let wroteTombstone = await RecordDeletionCore.delete(
                bookKey: key, remote: target.store, meta: meta
            )
            guard wroteTombstone else { return false }
            meta.clearServerStamp(key)
            // 退回本机暂存的那份（按 book.id）：留着就是删除前的旧进度，下次服务器
            // 可达时会被阅读器当作本机记录再推上去。
            try? await LocalRecordStore.shared.delete(key: book.id.uuidString)
            return true
        }
        if deleted {
            pendingKeys.remove(key)
            UserDefaults.standard.set(false, forKey: Self.failureFlagKey(bookID: book.id))
            states[key] = .notSynced
            // 记录已经删掉，书架卡片不能继续显示删除前的进度 / 已读完状态。
            library?.clearReadingState(for: book.id)
        } else if matchesCurrentConfiguration(target.identity) {
            states[key] = .notSynced
        }
        return deleted
    }

    // MARK: - 旧标注偏移迁移（U+FFFC 图标占位符）

    /// 迁移上下文：把任意一份**同一版正文**的记录换算成当前坐标的纯函数。
    /// 可以重复调用（幂等），所以「读到的记录」和「待重试副本」都能各自换算一次。
    struct FootnoteMigrationContext {
        let recordKey: String
        let apply: (BookRecord) -> BookRecord
    }

    private static let footnoteLedger = FootnoteMigrationLedgerStore.forLocalRecords()
    /// 每本书迁移结果只打一次日志，避免每次打开书都刷屏。
    private static var footnoteLoggedKeys: Set<String> = []

    /// 正文指纹：换文件 / 换版本才重跑迁移；文件名与大小足以区分（记录本来就是按书存的）。
    static func footnoteFingerprint(for book: Book) -> String {
        let path = book.remotePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = book.fileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let size = book.remoteSize.map(String.init) ?? "-"
        return "\(book.format.rawValue)|\(path)|\(name)|\(size)"
    }

    /// 需要迁移才返回上下文；不需要（已迁移 / 本机已记过这一版 / 没有 `ep:` 坐标）返回 nil。
    /// 章文本取不到时返回 nil 并留日志——不落「已迁移」标记，下次文件可用再试。
    func footnoteMigration(for record: BookRecord, book: Book) async -> FootnoteMigrationContext? {
        guard !FootnoteOffsetMigration.isMigrated(record) else { return nil }
        let recordKey = bookKey(for: book) ?? book.id.uuidString
        let fingerprint = Self.footnoteFingerprint(for: book)
        if let ledger = Self.footnoteLedger.read(recordKey),
           Self.footnoteLedger.isFresh(ledger, bookKey: recordKey, fingerprint: fingerprint) {
            return nil
        }
        guard FootnoteOffsetMigration.needsChapterIndex(record) else {
            // 全是 `page:` 坐标：没有章内偏移要修，记一笔完成，之后不再解析这本书。
            writeFootnoteLedger(
                recordKey: recordKey, fingerprint: fingerprint,
                migrated: 0, unresolved: 0, deferred: 0
            )
            return nil
        }
        guard let indexer = await footnoteChapterIndexer(for: book) else {
            Self.logFootnoteMigration(book: book, key: recordKey, text: "推迟：正文文件还不可用")
            return nil
        }

        let probe = FootnoteOffsetMigration.migrate(record, chapterIndex: indexer)
        if probe.complete {
            writeFootnoteLedger(
                recordKey: recordKey, fingerprint: fingerprint,
                migrated: probe.migrated.count,
                unresolved: probe.unresolved.count,
                deferred: probe.deferred.count
            )
        }
        Self.logFootnoteMigration(
            book: book, key: recordKey,
            text: "本轮修正 \(probe.migrated.count) 条，无法判定 \(probe.unresolved.count) 条，待重试 \(probe.deferred.count) 条"
                + (probe.unresolved.isEmpty ? "" : "；未动：\(probe.unresolved.prefix(3).joined(separator: "、"))")
        )
        return FootnoteMigrationContext(recordKey: recordKey) { record in
            FootnoteOffsetMigration.migrate(record, chapterIndex: indexer).record
        }
    }

    /// 服务器书：迁移后立即走同一条串行队列落盘（load→merge→save 由 syncer 保证）。
    private func migratedOnLoad(_ record: BookRecord, book: Book, key: String) async -> BookRecord {
        guard let context = await footnoteMigration(for: record, book: book) else { return record }
        let migrated = context.apply(record)
        guard migrated != record else { return record }
        // 队列里再跑一遍同一套换算：读到的是服务器上的旧副本也不会把没迁移的坐标推回去。
        // `base: record` 钉住刚读到的权威标量（在线时来自服务器；离线时来自 pending），
        // 迁移只改标注坐标，不拿本机旧基线的页号去覆盖。
        enqueueReaderSave(book: book, base: record) { local in local = context.apply(local) }
        return migrated
    }

    private func writeFootnoteLedger(
        recordKey: String, fingerprint: String,
        migrated: Int, unresolved: Int, deferred: Int
    ) {
        Self.footnoteLedger.write(FootnoteMigrationLedger(
            version: FootnoteOffsetMigration.version,
            bookKey: recordKey,
            fileFingerprint: fingerprint,
            completedAt: ISO8601DateFormatter().string(from: Date()),
            migrated: migrated,
            unresolved: unresolved,
            deferred: deferred
        ))
    }

    private static func logFootnoteMigration(book: Book, key: String, text: String) {
        guard !footnoteLoggedKeys.contains("\(key)|\(text)") else { return }
        footnoteLoggedKeys.insert("\(key)|\(text)")
        NSLog("Bookself: 《\(book.title)》旧标注偏移迁移 \(text)")
    }

    /// 章索引来源：优先用阅读器已经解析好的那份（零成本），否则解析一次正文文件并
    /// 存进 `ReaderPageCache`，阅读页随后直接复用，不会重复解析。
    private func footnoteChapterIndexer(for book: Book) async -> ((String) -> FootnoteChapterIndex?)? {
        if let parsed = await ReaderPageCache.shared.parsedBook(for: book.id) {
            return Self.footnoteIndexer(from: parsed)
        }
        guard let url = await BookFileLocator.fileURL(for: book) else { return nil }
        let format = book.format
        let parsed = await Task.detached(priority: .utility) {
            BookFileParser.parseBook(at: url, format: format)
        }.value
        guard let parsed, !parsed.chapters.isEmpty else { return nil }
        await ReaderPageCache.shared.store(parsed, for: book.id)
        return Self.footnoteIndexer(from: parsed)
    }

    /// 章 key → 索引；索引按 LRU 只留 2 章，整本书的解析结果由 `ReaderPageCache` 管，
    /// 迁移本身不额外常驻任何整本数据。
    private static func footnoteIndexer(from parsed: ParsedBook) -> ((String) -> FootnoteChapterIndex?)? {
        var chapters: [String: ParsedChapter] = [:]
        for chapter in parsed.chapters where chapters[chapter.key] == nil {
            chapters[chapter.key] = chapter
        }
        guard !chapters.isEmpty else { return nil }
        let cache = FootnoteChapterIndexCache(limit: 2)
        return { key in
            guard let chapter = chapters[key] else { return nil }
            return cache.index(for: key) { _ in FootnoteChapterIndex(chapter: chapter) }
        }
    }


    // MARK: - 全量同步 / 前台被动拉取

    /// RootView 在 App 启动时注册书库：被动拉取需要它来刷新首页 / 书架 / 卡片进度。
    func attach(library: LibraryStore) {
        attachedLibrary = library
        startPassiveLoop(immediate: true)
    }

    /// 前台 / 后台切换。回到前台立即补一次，后台停止计时（系统会挂起 App）。
    func setForegroundActive(_ active: Bool) {
        foregroundActive = active
        if active {
            startPassiveLoop(immediate: true)
        } else {
            stopPassiveLoop()
        }
    }

    /// 本机阅读记录推送成功后调用：让正在等待的被动循环立刻补一轮增量拉取。
    ///
    /// 复用 `PassiveLoopState` 已有的 wake 机制：循环正在 sleep 时置 `wakeRequested`，
    /// `passiveWait` 的分段检查点在 0.5s 内消费并立刻跑一轮；循环没在跑（刚回前台 /
    /// 刚 attach）时按 immediate 新建。连续翻页每页都会保存，靠 `passiveWakeThrottle`
    /// 的 15s 窗口压成「最多每 15s 一轮」，不会每页都 list 服务器目录。
    /// 仅前台 + 已挂书库时才有意义：后台循环已停，回前台本来就会 immediate 补一次。
    private func requestPassiveWake() {
        guard foregroundActive, attachedLibrary != nil else { return }
        guard passiveWakeThrottle.shouldRequest(now: Date()) else { return }
        startPassiveLoop(immediate: true)
    }

    private func startPassiveLoop(immediate: Bool) {
        let canRun = foregroundActive
            && attachedLibrary != nil
            && ServerSettingsStore.shared.settings.isConfigured
        switch passiveState.requestStart(immediate: immediate, canRun: canRun) {
        case .none, .reuse:
            // .reuse：已有循环在跑（可能正在 pull 或 sleep）。immediate 已记成
            // wakeRequested，由它自己在下一个检查点消费，不会另起一条并行循环。
            return
        case .startImmediate, .startDelayed:
            break
        }
        let generation = passiveState.generation
        let startImmediately = immediate
        passiveLoop = Task { @MainActor [weak self] in
            // 自然退出 / 被取消都必须归还「正在跑」的状态，否则后续 attach /
            // 回前台 / 换服务器都会以为还有循环，永远不再重启。
            defer { self?.passiveLoopDidExit(generation: generation) }
            if startImmediately {
                // 启动时 `BookselfApp` 已经发起一次书库列表刷新：先让那条 SMB
                // 连接跑完，避免两条会话同时敲 NAS，把首页首帧拖慢。
                guard let self, await self.passiveWait(1.5) else { return }
                // 等待期间可能又收到「立刻补一次」；这一轮本来就刚拉过，不再重复。
                _ = self.passiveState.consumeWakeRequest()
            }
            while !Task.isCancelled {
                guard let self, let library = self.attachedLibrary else { break }
                await self.runPassivePull(library: library)
                guard !Task.isCancelled else { break }
                // 循环里书库被卸下（attach 还没来）：退出，让下一次 attach 重启。
                guard self.attachedLibrary != nil else { break }
                guard await self.passiveWait(Self.passivePullInterval) else { break }
            }
        }
    }

    /// 分段等待：每 0.5s 检查取消与「立刻补一次」请求（换服务器 / 回前台要 immediate
    /// 语义，不能干等满一个间隔）。返回 false = 已取消 / 循环应退出。
    private func passiveWait(_ seconds: TimeInterval) async -> Bool {
        var remaining = seconds
        while remaining > 0 {
            if Task.isCancelled { return false }
            if passiveState.consumeWakeRequest() { return true }
            do { try await Task.sleep(nanoseconds: UInt64(min(remaining, 0.5) * 1_000_000_000)) }
            catch { return false }
            remaining -= 0.5
        }
        return !Task.isCancelled
    }

    private func passiveLoopDidExit(generation: Int) {
        guard passiveState.loopExited(generation: generation) else { return }
        passiveLoop = nil
    }

    private func stopPassiveLoop() {
        passiveState.stop()
        passiveLoop?.cancel()
        passiveLoop = nil
    }

    /// 前台每 30s 一次（阅读器保存推送成功后还会立刻补一轮）：先推本机待重试，
    /// 再拉阅读计划 / home.json / 记录。
    /// 自动路径绝不弹冲突面板：失败落 pending，卡片状态图标提示（下一轮再试）。
    private func runPassivePull(library: LibraryStore) async {
        guard !passiveRunning, !isFullSyncRunning, !fullSyncOrphanActive else { return }
        // 自动路径：整轮共用一个自动 target（饱和后按自动预算限流，绝不借用用户豁免）。
        guard let target = makeTarget() else { return }
        passiveRunning = true
        defer {
            passiveRunning = false
            lastPassivePullAt = Date()
        }

        // 顺序是硬要求：先推本机未同步改动，再拉服务器，避免「本机刚读的一页
        // 被服务器旧副本覆盖」。push 用 retry 触发（不打断阅读、不弹面板）。
        let booksBefore = library.accessibleBooks
        let push = await pushPending(books: booksBefore, target: target)
        let plan = await syncReadingPlanNow(force: true, target: target)
        // home.json 的合并本身也是「先写本机镜像，再读服务器合并」。
        let home = await library.syncHomeIndexNow()
        // 候选必须用「home 应用之前」的书快照比较，否则 lastOpened 已被服务器值覆盖。
        let candidates = Self.passiveCandidates(
            books: booksBefore,
            serverHome: home.server,
            limit: passivePullLimit
        )
        let pull = await pullRecords(books: candidates, library: library, target: target)
        NSLog(
            "Bookself: 前台自动同步完成 push=%d pull=%d plan=%@ home=%@",
            push.pushed, pull.pulled, plan.success ? "ok" : "fail", home.completed ? "ok" : "fail"
        )
    }

    /// 「立即同步」/「从服务器刷新书库」共用的全量链路。
    ///
    /// 顺序：刷新服务器书库列表 → 推送本机待重试记录 → 阅读计划 → home.json
    /// → 拉取服务器记录（全量）→ 读取收藏夹。任何一步失败都不阻断后面的步骤，
    /// 结果统一写进 `lastFullSyncSummary` 供设置页显示。
    ///
    /// `userInitiated`：**整条链路**的准入路径由调用方给出（设置页两个同步入口都是
    /// 用户点击，传 true）。它一路决定：本次刷新的 SMBClient、本次 target（后面五步
    /// 的 SidecarStore 全部读写）、home.json 子步骤、收藏夹读取。饱和时只有这样才能
    /// 避免「列表刷新成功、后面四步全被自动闸门挡住并报『自动同步已暂停』」（P1-2）。
    @discardableResult
    func fullSync(library: LibraryStore, userInitiated: Bool = false) async -> FullSyncReport {
        var report = FullSyncReport()
        report.startedAt = Date()

        guard !isFullSyncRunning else {
            report.libraryError = "正在同步，请稍候"
            report.finishedAt = Date()
            return report
        }
        let settings = ServerSettingsStore.shared.settings
        guard settings.isConfigured else {
            report.libraryError = "还没有配置服务器"
            report.planMessage = "还没有配置服务器"
            report.finishedAt = Date()
            finish(report)
            return report
        }

        return await runFullSyncWithDeadline(timeout: fullSyncTimeout, waitForPassive: true) {
            await self.performFullSync(
                library: library, userInitiated: userInitiated, settings: settings
            )
        }
    }

    /// 全量同步的有界执行器：维护 `isFullSyncRunning`，超时给出可见错误并保证复位。
    /// 抽成独立方法供单测注入挂死操作，防止以后又退回无界 `await`。
    ///
    /// P1-3/P1-4：超时只取消工作任务的协作标志，底层 SMB 调用可能晚到收尾；此时用
    /// `activeFullSyncToken` 记录孤儿任务，`fullSyncOrphanActive` 阻止新的 fullSync /
    /// 被动拉取并发写状态，直到孤儿真正返回才清除。
    /// P1-5：`waitForPassive` 在超时计时开始之前完成，不占用这次硬预算。
    func runFullSyncWithDeadline(
        timeout: TimeInterval,
        waitForPassive: Bool = false,
        operation: @escaping @MainActor () async -> FullSyncReport
    ) async -> FullSyncReport {
        guard !isFullSyncRunning, !fullSyncOrphanActive else {
            var busy = FullSyncReport()
            busy.libraryError = fullSyncOrphanActive ? "上一次同步仍在收尾，请稍候" : "正在同步，请稍候"
            busy.finishedAt = Date()
            return busy
        }
        isFullSyncRunning = true
        let token = UUID()
        activeFullSyncToken = token
        var timedOut = false
        defer {
            isFullSyncRunning = false
            if !timedOut, activeFullSyncToken == token {
                activeFullSyncToken = nil
            }
        }

        if waitForPassive {
            await waitForPassivePull()
            if Task.isCancelled {
                var cancelled = FullSyncReport()
                cancelled.startedAt = Date()
                cancelled.finishedAt = Date()
                cancelled.libraryError = "同步已取消"
                finish(cancelled)
                return cancelled
            }
        }

        let startedAt = Date()
        let raced = await MainActorTimeout.race(seconds: timeout) {
            let report = await operation()
            self.fullSyncOperationDidReturn(token: token)
            return report
        }
        let finishedReport: FullSyncReport
        switch raced {
        case .finished(let value):
            finishedReport = value
        case .timedOut:
            timedOut = true
            if activeFullSyncToken == token { fullSyncOrphanActive = true }
            var timeoutReport = FullSyncReport()
            timeoutReport.startedAt = startedAt
            timeoutReport.libraryError =
                "同步超时：超过 \(Int(timeout.rounded(.up))) 秒仍未完成，已停止等待；后台任务可能仍在收尾，请检查网络后重试。"
            timeoutReport.finishedAt = Date()
            finishedReport = timeoutReport
        }
        finish(finishedReport)
        objectWillChange.send()
        if finishedReport.libraryError == nil { LibrarySyncChange.post() }
        return finishedReport
    }

    /// 孤儿 `performFullSync` 真正返回后清掉令牌，放开下一次全量 / 被动同步。
    private func fullSyncOperationDidReturn(token: UUID) {
        if activeFullSyncToken == token {
            activeFullSyncToken = nil
            fullSyncOrphanActive = false
        }
    }

    /// 全量链路主体（不自行 finish / 不自行复位 isFullSyncRunning）。
    /// 外层 `fullSync` 用 `MainActorTimeout` 包住它，保证任何等待都有上界。
    private func performFullSync(
        library: LibraryStore,
        userInitiated: Bool,
        settings: ServerSettings
    ) async -> FullSyncReport {
        var report = FullSyncReport()
        report.startedAt = Date()
        // 自动拉取正在读同一台服务器：等它收工再跑全量，避免两条 home.json
        // 「读 → 合并 → 写」交错（SMB 没有 CAS）。
        // P1-5：这段等待已移到 `runFullSyncWithDeadline` 计时之前，不计入硬超时预算。

        // 整条链路共用一条 target：`userInitiated` 一旦为真，后面五步的记录读写
        // （含 SidecarStore 内部的 write/回滚重试）都会继承用户准入路径。
        let target = makeTarget(userInitiated: userInitiated)

        await library.refreshRemoteLibrary(
            intent: userInitiated ? .userAction : .automatic
        )
        if Task.isCancelled { return report }
        await waitForRemoteRefresh(library)
        if Task.isCancelled { return report }
        switch library.remoteState {
        case .loaded(let count):
            report.libraryCount = count
        case .failed(let message):
            // 离线：书库列表都读不到，不要再去逐本读 274 份记录（每份都要等超时）。
            report.libraryError = message
            report.planMessage = "离线，未同步"
            report.finishedAt = Date()
            return report
        case .idle, .loading:
            report.libraryError = "服务器书库没有完成刷新"
            report.finishedAt = Date()
            return report
        }

        let books = library.accessibleBooks

        // 1) 本机待重试先推：失败保留 pending，自动路径不弹面板。
        let push = await pushPending(books: books, target: target)
        report.recordsPushed = push.pushed
        report.recordConflicts = push.conflicts
        report.recordsRemainingPending = push.remaining
        if Task.isCancelled { return report }

        // 2) 阅读计划：目标 LWW + 每天每设备 max，失败落 plan/pending。
        let plan = await syncReadingPlanNow(force: true, target: target)
        report.planSynced = plan.success
        report.planMessage = plan.message
        if Task.isCancelled { return report }

        // 3) home.json：本机快照先写离线镜像，再读服务器合并。
        let home = await library.syncHomeIndexNow(userInitiated: userInitiated)
        report.homeSynced = home.completed
        if Task.isCancelled { return report }

        // 4) 阅读记录：全量读服务器（本机有 pending 的书跳过，避免覆盖本机改动）。
        // P2-2：step 3 的 home 合并可能已经把书库进度抬高，必须重新取快照，
        // 不能用 home 同步前的 `books` 做漂移判定。
        let pullBooks = library.accessibleBooks
        let pull = await pullRecords(books: pullBooks, library: library, target: target)
        report.recordsPulled = pull.pulled
        report.recordsSkipped = pull.skipped
        report.recordFailures += pull.failed
        if Task.isCancelled { return report }

        // 5) 收藏夹：整份读取服务器最新列表，失败只影响这一项。
        do {
            let collections = try await ShelfCollectionStore(
                settings: settings,
                password: ServerSettingsStore.shared.password(for: settings),
                userInitiated: userInitiated
            ).load()
            report.collectionsCount = collections.count
        } catch {
            report.collectionsError = error.localizedDescription
        }

        report.finishedAt = Date()
        return report
    }

    /// 刷新请求可能被前一次刷新挡住（`pendingRefresh` 会在结束后再跑一次），
    /// 这里等到真正有结果再读 `remoteState`，避免把「正在刷新」当成失败。
    private func waitForRemoteRefresh(_ library: LibraryStore) async {
        for _ in 0..<100 where library.remoteState == .loading {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func waitForPassivePull() async {
        for _ in 0..<300 where passiveRunning {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return }
        }
    }

    /// 推送当前身份下所有待重试记录。返回推送成功数 / 冲突数 / 剩余数。
    ///
    /// `target`：整条链路（立即同步）注入的准入路径；自动路径传自动 target 或 nil
    /// （nil = 从缓存取自动那条，保持被动循环 / 阅读器保存的老语义）。
    private func pushPending(
        books: [Book],
        target injected: RecordSyncTarget? = nil
    ) async -> (pushed: Int, conflicts: Int, remaining: Int) {
        guard let target = injected ?? makeTarget() else {
            return (0, 0, pendingKeys.count)
        }
        let keys = pendingKeys
        var pushed = 0
        var conflicts = 0
        for key in keys {
            if Task.isCancelled { break }
            guard matchesCurrentConfiguration(target.identity),
                  pendingKeys.contains(key) else { continue }
            let previousState = states[key] ?? .notSynced
            states[key] = .inProgress
            let outcome = await serialized(key) {
                guard self.matchesCurrentConfiguration(target.identity) else { return nil }
                return await self.syncer(for: target).retryPending(bookKey: key)
            }
            // P1-3：超时取消后孤儿不得再改 UI 状态。
            if Task.isCancelled {
                if states[key] == .inProgress { states[key] = previousState }
                break
            }
            guard let outcome else { continue }
            let bookID = books.first { self.bookKey(for: $0) == key }?.id
            handle(outcome, bookID: bookID, key: key, trigger: .retry, target: target)
            switch outcome {
            case .synchronized:
                pushed += 1
            case .conflict:
                conflicts += 1
            default:
                break
            }
        }
        pendingKeys = Self.scanPending(identity: target.identity)
        return (pushed, conflicts, pendingKeys.count)
    }

    /// 拉服务器记录并写回书架进度，并为**本次扫描到的每本书**判定同步状态。
    ///
    /// 只更新进度，不动首页 `lastOpened`（首页由 home.json 管）；本机有 pending
    /// 的书直接跳过——那是尚未上传的改动，拉了会用服务器旧副本把它盖回去。
    /// 走同一 per-bookKey 串行链：与阅读器保存不会出现「写基线时记录正在改」的交错。
    ///
    /// 状态判定不跟「有没有真的读到」绑定：指纹未变被增量跳过的书、服务器上没有
    /// 记录的书也要按实际内容写成 `.upToDate` / `.pending` / `.failed`，不能因为
    /// 没逐本读就保留默认 `.notSynced`（否则「全量同步完成」后图标仍是「未同步」）。
    /// 所有状态在出循环后一次性发布 + 落盘，只触发一次 UI 刷新。
    private func pullRecords(
        books: [Book],
        library: LibraryStore,
        target injected: RecordSyncTarget? = nil
    ) async -> (pulled: Int, failed: Int, skipped: Int) {
        guard let target = injected ?? makeTarget() else { return (0, 0, 0) }
        // 一次列目录拿到服务器上每份记录的指纹（mtime + 字节数）：与**上次成功拉取
        // 时记下的同一来源指纹**一致的书直接跳过，不逐本读（274 本逐读实测 2–3 分钟，
        // 用户点「立即同步」会以为卡死）。列表失败 → 空表 → 每本都保守拉取。
        let stamps = (try? await target.store.recordStamps()) ?? [:]
        let meta = metaStore(for: target)
        var pulled = 0
        var failed = 0
        var skipped = 0
        /// 应用成功、等批量落盘后再写基线的书。
        var applied: [AppliedPullRecord] = []
        /// 本次扫描的每本书的状态。最后一次性并入 `states`，只发一次 UI 刷新。
        var scanStates: [String: SyncState] = [:]
        // 逐本 `update` → `save()` 会对整库 JSON 重新 encode（12–13ms/本）：274 本
        // 全是数秒主线程工作，分布在 await 之间 = 连续掉帧。这里只标脏，出循环后
        // 一次 encode；内存里的 `books` 仍然每本即时更新，卡片进度照旧立刻变。
        if Task.isCancelled { return (pulled, failed, skipped) }
        library.beginBatchUpdate()
        var batchOpen = true
        defer { if batchOpen { library.endBatchUpdate() } }
        for book in books {
            // P1-3：超时取消的孤儿任务不得继续逐本拉取 / 写书库 / 写 baseline。
            if Task.isCancelled { break }
            guard let key = bookKey(for: book) else { continue }
            // P2-2：home 同步可能已在循环前抬高书库进度；始终以书库当前值为准，
            // 防止用旧快照做漂移 / 领先判定。
            let liveBook = Self.liveBookForPull(book, library: library)

            // 本机有未推送改动：不拉（会盖掉本机），但状态必须是 pending，
            // 不能因为这里的 `continue` 让卡片一直显示默认的「未同步」。
            if let pending = meta.readPending(key) {
                scanStates[key] = RecordSyncStateResolver.state(local: pending.record, remote: nil)
                continue
            }

            let serverStamp = stamps[key]
            // 只比服务器文件指纹，绝不拿记录内部的 `updatedAt`（写入设备的本地时钟）
            // 和 NAS mtime 比较：跨时钟会把「时钟略慢的那台设备刚写的记录」永久判旧。
            let needsPull = RecordPullGate.needsPull(
                server: serverStamp,
                baseline: meta.readServerStamp(key)
            )
            if !needsPull {
                // 指纹与上次成功拉取一致 = 服务器这份就是上次接受的 baseline。
                // 增量跳过的书同样要对齐状态：服务器有记录 → 已同步。
                scanStates[key] = .upToDate
                // 但指纹没变也不能直接跳过：本机书库进度可能已漂移（旧版本打开书
                // 只按章节级 locator 落到章首，把 2% 写回 library.json，服务器记录
                // 却早已是 66%）。用 baseline（上次接受的服务器记录，内容等于当前
                // 服务器文件）纠正卡片，不逐本读侧车；pending 已在上面跳过，不会
                // 覆盖未上传的改动。
                //
                if let baseline = meta.readBaseline(key),
                   RecordPullGate.driftedProgress(baseline: baseline, local: liveBook.progress, pageCount: liveBook.pageCount) != nil,
                   case .changed = RecordSyncUI.applyReporting(baseline, bookID: book.id, library: library) {
                    pulled += 1
                }
                continue
            }

            let baseline = meta.readBaseline(key)
            struct PullResult {
                var record: BookRecord?
                var applied: Bool
                var failed: Bool
                /// 排队等待期间阅读器写入了新的 pending：本轮没拉，但不是失败。
                var pendingAppeared: Bool
            }
            let result: PullResult = await serializedValue(key) {
                guard self.matchesCurrentConfiguration(target.identity) else {
                    return PullResult(record: nil, applied: false, failed: true, pendingAppeared: false)
                }
                let meta = self.metaStore(for: target)
                // 排队等待期间阅读器又写入了未同步改动：这一轮不能拉。
                if meta.readPending(key) != nil {
                    return PullResult(record: nil, applied: false, failed: false, pendingAppeared: true)
                }
                do {
                    guard let remote = try await target.store.loadRecord(bookKey: key) else {
                        // 服务器上没有记录：可能是 deleteRecord 写下的墓碑（空文件），
                        // 也可能是文件缺失。两者都不能应用回书架（把墓碑应用回本机
                        // 等于把删除又复活）。顺手清掉拉取指纹，否则
                        // `needsPull(server:baseline:)` 对「无记录」每轮都为 true，
                        // 每轮白读一次（P2-2）。明确是墓碑（字节数 0）时本机 baseline
                        // 也失去意义，一并清掉，避免它在下一次同步里当旧改动底稿。
                        meta.clearServerStamp(key)
                        if RecordPullGate.isTombstone(serverStamp) {
                            meta.clearBaseline(key)
                        }
                        return PullResult(record: nil, applied: false, failed: false, pendingAppeared: false)
                    }
                    // 不再用 `remote.updatedAt < baseline.updatedAt` 挡：文件指纹已经
                    // 证明服务器这份在「我们上次接受的那份」之后被改过；再比内部
                    // 时间只会在设备时钟不一致时把真实更新挡掉（永久漏拉）。
                    return PullResult(record: remote, applied: true, failed: false, pendingAppeared: false)
                } catch {
                    NSLog("Bookself: 拉取阅读记录失败（\(key)）：\(error.localizedDescription)")
                    return PullResult(record: nil, applied: false, failed: true, pendingAppeared: false)
                }
            }

            // 等链期间换了服务器或整轮已超时取消：后面的结果都作废，不再写状态 / 计数。
            if Task.isCancelled { break }
            guard matchesCurrentConfiguration(target.identity) else {
                batchOpen = false
                library.endBatchUpdate()
                return (pulled, failed, skipped)
            }
            if result.failed {
                failed += 1
                scanStates[key] = .failed
                continue
            }
            if result.pendingAppeared {
                scanStates[key] = .pending
                continue
            }
            guard let record = result.record, result.applied else {
                // 服务器上没有这本书记录：本机也没有 → 无记录（隐藏）；本机有
                // baseline → 这份记录还没推上去（pending）。
                scanStates[key] = RecordSyncStateResolver.state(local: baseline, remote: nil)
                continue
            }
            // 先写回书架（书不在当前书库就不推进基线，下一轮同一份服务器内容还会被
            // 拉一次，不会永久漏）。P1-3：远端只改集合、标量仍等于 baseline 且本机
            // 未读完进度领先时保留本机进度（只推进 baseline / 指纹）；P2-6：只有
            // 书库真的发生变化才计入 pulled，未变 / 被守卫拒绝 / 保留本机计入 skipped。
            let pullResult = RecordSyncUI.applyPulled(
                record, baseline: baseline, book: book, library: library
            )
            // P2-1：非有限 progress（.invalid）与书不在库（.missingBook）都不能确认
            // 这份记录，不得推进 baseline / 文件指纹，下一轮还要重试。
            guard pullResult.confirmsPulledRecord else {
                scanStates[key] = RecordSyncStateResolver.state(local: baseline, remote: record)
                continue
            }
            switch pullResult {
            case .preservedLocal, .unchanged:
                scanStates[key] = .upToDate
                skipped += 1
            case .changed:
                scanStates[key] = .upToDate
                pulled += 1
            case .missingBook, .invalid:
                break // 上面 guard 已拦截
            }
            applied.append(AppliedPullRecord(key: key, record: record, stamp: serverStamp))
        }

        // 先一次落盘，再推进基线：基线一旦写早（落盘前崩溃），下一轮会因指纹相同
        // 跳过这本书，书架上的新进度就永久丢了。顺序反过来才安全。
        library.endBatchUpdate()
        batchOpen = false
        // 取消后的孤儿不再推进 baseline / 指纹、也不发布 states（P1-3）。
        if Task.isCancelled { return (pulled, failed, skipped) }
        baselineKeys.formUnion(Self.persistPulledBaselines(applied, meta: meta))

        // 一次性发布：`states` 是 @Published，书库卡片（RecordSyncStatusIcon）随之刷新。
        // 冲突 / 本次正在手动同步中的书不能被扫描结果盖掉。
        var merged = states
        for (key, state) in scanStates {
            if merged[key] == .conflict || merged[key] == .inProgress { continue }
            merged[key] = state
        }
        if merged != states {
            states = merged
            persistStates(identity: target.identity)
        }
        return (pulled, failed, skipped)
    }

    /// P2-2：拉取循环取书库当前状态（home 同步 / 并发应用后），同名书以书库为准。
    static func liveBookForPull(_ snapshot: Book, library: LibraryStore) -> Book {
        library.books.first { $0.id == snapshot.id } ?? snapshot
    }

    /// 把本轮确认过的服务器记录落成 baseline + 文件指纹（P1-2 含 `.preservedLocal`
    /// 也要推进，否则同一份指纹下一轮还会逐本重读）。抽成静态方法便于单测验证落盘。
    @discardableResult
    static func persistPulledBaselines(
        _ items: [AppliedPullRecord],
        meta: FileSyncMetaStore
    ) -> Set<String> {
        var written: Set<String> = []
        for item in items {
            if !meta.writeBaseline(item.key, item.record) {
                NSLog("Bookself: 拉取记录后写 baseline 失败（磁盘不可写？）：\(item.key)")
            } else {
                written.insert(item.key)
            }
            // 基线指纹必须是**本次枚举**看到的那个值：回读后再 stat 会把枚举之后
            // 别的设备新写的内容记成「已看过」，下一轮就漏掉。
            if let stamp = item.stamp {
                meta.writeServerStamp(item.key, stamp)
            } else {
                meta.clearServerStamp(item.key)
            }
        }
        return written
    }

    /// 按 home.json 找「另一台设备刚读过」的书，作为被动拉取候选。
    /// 纯函数，便于单测：挑出服务器 lastOpened 比本机新、或服务器进度已变的条目，
    /// 按最近打开倒序，最多 `limit` 本（一轮读太多会让 SMB 一直忙）。
    static func passiveCandidates(books: [Book], serverHome: HomeIndex?, limit: Int) -> [Book] {
        guard let serverHome, limit > 0 else { return [] }
        var byPath: [String: HomeIndexEntry] = [:]
        for entry in serverHome.books where !entry.relativePath.isEmpty {
            byPath[SMBClient.normalizedPath(entry.relativePath)] = entry
        }
        var candidates: [(book: Book, opened: Date)] = []
        for book in books {
            guard book.originResolved == .server,
                  let path = book.remotePath,
                  let entry = byPath[SMBClient.normalizedPath(path)],
                  entry.progress.isFinite else { continue }
            let opened = HomeIndex.date(entry.lastOpened)
            let localOpened = book.lastOpened ?? .distantPast
            let progressDiffers = abs(entry.progress - book.progress) > 0.0005
            guard opened > localOpened || (progressDiffers && opened > .distantPast) else { continue }
            candidates.append((book, opened))
        }
        candidates.sort { $0.opened > $1.opened }
        return candidates.prefix(limit).map(\.book)
    }

    /// 与 `serialized` 同一条 per-key 链，但返回泛型结果（拉取记录要用）。
    private func serializedValue<T>(_ key: String, _ work: @escaping @MainActor () async -> T) async -> T {
        await chains.enqueue(key: key, work: work).value
    }

    private func finish(_ report: FullSyncReport) {
        lastFullSyncAt = report.finishedAt
        // 「上次同步」那一行也要如实反映结果：只有全部步骤成功才写「完成」。
        let summary: String
        if report.isBusy {
            summary = report.summary
        } else if report.succeeded {
            summary = "完成：\(report.summary)"
        } else {
            summary = "未完成：\(report.failureSummary)"
        }
        lastFullSyncSummary = summary
        let defaults = UserDefaults.standard
        defaults.set(report.finishedAt.timeIntervalSince1970, forKey: Self.lastFullSyncAtKey)
        defaults.set(summary, forKey: Self.lastFullSyncSummaryKey)
    }

    // MARK: - 手动同步

    /// 书库卡片「同步阅读记录」。返回 outcome 供调用方把拉取到的进度写回卡片。
    @discardableResult
    func syncNow(book: Book) async -> SyncOutcome? {
        guard let key = bookKey(for: book) else {
            alert = SyncAlert(
                title: "这本不需要同步",
                message: "本机图书的阅读记录只保存在本机；服务器书需要先在「设置」里配置服务器。"
            )
            return nil
        }
        guard let target = makeTarget() else {
            alert = SyncAlert(
                title: "还没有配置服务器",
                message: "阅读记录会先暂存在本机。到「设置」里配置服务器后再点同步。"
            )
            return nil
        }

        let attempt = SyncAttemptToken()
        let outcome = await awaitManualSyncWait(
            key: key, timeout: manualSyncTimeout, token: attempt
        ) {
            await self.serialized(key) {
            guard self.matchesCurrentConfiguration(target.identity) else { return nil }
            if !self.manualSyncAttemptIsLive(attempt, key: key) { return nil }
            let syncer = self.syncer(for: target)
            let meta = self.metaStore(for: target)

            // 手动同步的底稿必须先是本机快照：pending（刚读到但还没同步出去的那份）
            // → 上次成功同步的基线 → 最后才读服务器。
            //
            // 旧实现先读服务器当 `local`：只要 pending 的 updatedAt 没压过服务器
            // （服务器的 updatedAt 是「写入时刻」，可能比本次阅读的内容时间更晚），
            // planner 就会判 `local == remote` → `.upToDate`，随后 commitSynced 把
            // pending 清掉。用户看到「同步完成」，服务器却还是旧进度，重开书自然回旧页。
            var local: BookRecord
            if let snapshot = BookRecordSyncPlanner.manualSyncLocal(
                pending: meta.readPending(key)?.record,
                baseline: meta.readBaseline(key),
                libraryProgress: book.progress,
                libraryIsFinished: book.isFinished,
                libraryPage: book.currentPage > 0 ? book.currentPage : nil,
                libraryLocator: nil,
                libraryLastOpened: book.lastOpened
            ) {
                local = snapshot
            } else {
                // 本机完全没有快照：这时才读服务器。没有记录 / 只有空毒记录时
                // **不能**凭空构造空记录 push（P2-6）：那会在服务器上留下
                // progress 0 / page nil 的记录，其它设备打开这本书会把它当权威，
                // 清掉本机有效进度（P1-2 的源头）。
                let remote: BookRecord?
                do {
                    remote = try await target.store.loadRecord(bookKey: key)
                } catch {
                    self.applyManualSyncFailure(
                        key: key,
                        token: attempt,
                        state: .notSynced,
                        alert: SyncAlert(
                            title: "无法读取服务器上的阅读记录",
                            message: "本次没有同步。请联网后重试。\n\(error.localizedDescription)"
                        )
                    )
                    return nil
                }
                guard let anchor = BookRecordSyncPlanner.manualSyncRemoteSeed(remote) else {
                    // 本机没有快照，服务器上也只有 nil / 「无标量且无集合」的空记录：
                    // 这时才提示。服务器有书签 / 标注的记录同样能建 baseline（P2-2'）。
                    self.applyManualSyncFailure(
                        key: key,
                        token: attempt,
                        state: .notSynced,
                        alert: SyncAlert(
                            title: "没有可同步的阅读记录",
                            message: "本机没有待同步的记录，服务器上这本书也还没有有效记录。先打开书读一段，退出后再同步。"
                        )
                    )
                    return nil
                }
                // 服务器记录有效：拿它当底稿。planner 会判 `.upToDate` / `.pull` →
                // `commitSynced(wroteRemote: false)`，顺带把本机 baseline 建起来（旧实现
                // 就是这个结果）。没有本机改动要推，不会写服务器。
                // P0-1：本机书库进度若已领先这条服务器记录（未读完），仍要让它成为
                // 本机改动被推送上去，不能被旧服务器记录覆盖。
                local = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
                    anchor,
                    libraryProgress: book.progress,
                    libraryIsFinished: book.isFinished,
                    libraryPage: book.currentPage > 0 ? book.currentPage : nil,
                    libraryLocator: nil,
                    libraryLastOpened: book.lastOpened
                )
            }
            if local.relativePath.isEmpty { local.relativePath = book.remotePath ?? "" }
            if local.title.isEmpty { local.title = book.title }
            // 手动同步也可能是这本书升级后第一次碰记录：先把旧偏移换算到当前坐标，
            // 否则会把没迁移的坐标推回服务器。
            if let context = await self.footnoteMigration(for: local, book: book) {
                local = context.apply(local)
            }
            // P1-3：已超时放弃的尝试不再写服务器 / baseline；晚到的结果由 token 丢弃。
            if !self.manualSyncAttemptIsLive(attempt, key: key) { return nil }

            // 上一轮写入时被别的设备抢先（stale）就再来一次：第二轮会带着新的
            // 远端快照重新决策，要么合并推送，要么给出冲突面板。
            var result = await syncer.sync(bookKey: key, local: local)
            if case .stale = result {
                if !self.manualSyncAttemptIsLive(attempt, key: key) { return nil }
                result = await syncer.sync(bookKey: key, local: local)
            }
            return result
            }
        }

        guard let outcome else { return nil }
        handle(outcome, bookID: book.id, key: key, trigger: .manual, target: target)
        return outcome
    }

    /// 手动同步的等待上界 + 状态复位（P0-1 转圈）。
    ///
    /// 串行链前面若有挂死任务，`serialized(key).value` 会永久等待；这里给整段等待
    /// 一个硬超时，超时后把状态置为 `.failed` 并弹可见错误，任何退出路径都不会把
    /// `states[key]` 留在 `.inProgress`。
    ///
    /// P1-3：串行链里的孤儿闭包并不随外层 `cancel()` 停止；超时同时把本次
    /// `SyncAttemptToken` 标成 abandoned，晚到的 `.notSynced` / alert 必须被
    /// `applyManualSyncFailure` 拒绝，不能覆盖刚设置的 `.failed` / 超时提示。
    func awaitManualSyncWait(
        key: String,
        timeout: TimeInterval,
        operation: @escaping @MainActor () async -> SyncOutcome?
    ) async -> SyncOutcome? {
        await awaitManualSyncWait(
            key: key, timeout: timeout, token: SyncAttemptToken(), operation: operation
        )
    }

    func awaitManualSyncWait(
        key: String,
        timeout: TimeInterval,
        token: SyncAttemptToken,
        operation: @escaping @MainActor () async -> SyncOutcome?
    ) async -> SyncOutcome? {
        manualSyncAttempts[key] = token
        states[key] = .inProgress
        switch await MainActorTimeout.race(seconds: timeout, operation: operation) {
        case .timedOut:
            token.abandon()
            states[key] = .failed
            alert = SyncAlert(
                title: "同步超时",
                message: "超过 \(Int(timeout.rounded(.up))) 秒仍未完成，已停止等待；后台可能仍在完成当前写入，请稍后核对服务器记录后重试。"
            )
            return nil
        case .finished(let outcome):
            let live = manualSyncAttemptIsLive(token, key: key)
            if manualSyncAttempts[key] === token { manualSyncAttempts[key] = nil }
            guard let outcome else {
                if live { states[key] = .notSynced }
                return nil
            }
            return outcome
        }
    }

    /// 该次手动同步尝试是否仍是当前、且未被超时放弃（P1-3）。
    func manualSyncAttemptIsLive(_ token: SyncAttemptToken, key: String) -> Bool {
        !token.abandoned && manualSyncAttempts[key] === token
    }

    /// 手动同步失败 / 无记录的落状态与弹窗：过期尝试（已超时）一律丢弃，
    /// 不得覆盖超时后的 `.failed` 与超时 alert（P1-3）。
    func applyManualSyncFailure(
        key: String,
        token: SyncAttemptToken,
        state: SyncState,
        alert: SyncAlert
    ) {
        guard manualSyncAttemptIsLive(token, key: key) else { return }
        states[key] = state
        self.alert = alert
    }

    // MARK: - 冲突选择

    @discardableResult
    func resolve(_ prompt: SyncConflictPrompt, choice: ConflictChoice) async -> SyncOutcome? {
        conflict = nil
        guard matchesCurrentConfiguration(prompt.identity), let target = makeTarget() else {
            alert = SyncAlert(
                title: "服务器配置已改变",
                message: "这次冲突来自另一台服务器，已作废。请针对当前书库重新同步。"
            )
            states[prompt.bookKey] = .notSynced
            return nil
        }

        states[prompt.bookKey] = .inProgress
        let outcome = await serialized(prompt.bookKey) {
            guard self.matchesCurrentConfiguration(target.identity) else { return nil }
            return await self.syncer(for: target).resolveConflict(
                bookKey: prompt.bookKey, local: prompt.local, choice: choice
            )
        }
        guard let outcome else {
            states[prompt.bookKey] = .notSynced
            return nil
        }
        handle(outcome, bookID: prompt.bookID, key: prompt.bookKey, trigger: .manual, target: target)
        return outcome
    }

    // MARK: - 待重试重放

    /// 切回前台 / 进书库时调用。默认 60 秒内只试一次，避免反复敲服务器。
    func retryPendingIfNeeded(books: [Book], force: Bool = false) {
        // 阅读计划与书籍记录同一触发点：网络恢复 / 回到前台时把目标与时长并进侧车。
        syncReadingPlan()
        guard !pendingKeys.isEmpty else { return }
        if !force, Date().timeIntervalSince(lastRetryAt) < retryInterval { return }
        guard let target = makeTarget() else { return }
        lastRetryAt = Date()

        let keys = pendingKeys
        Task { @MainActor in
            for key in keys {
                guard self.matchesCurrentConfiguration(target.identity),
                      self.pendingKeys.contains(key) else { continue }
                self.states[key] = .inProgress
                let outcome = await self.serialized(key) {
                    guard self.matchesCurrentConfiguration(target.identity) else { return nil }
                    return await self.syncer(for: target).retryPending(bookKey: key)
                }
                guard let outcome else { continue }
                let bookID = books.first { self.bookKey(for: $0) == key }?.id
                self.handle(outcome, bookID: bookID, key: key, trigger: .retry, target: target)
            }
        }
    }

    // MARK: - 结果处理

    private func handle(
        _ outcome: SyncOutcome,
        bookID: UUID?,
        key: String,
        trigger: SyncTrigger,
        target: RecordSyncTarget
    ) {
        // 结果属于旧配置：不更新图标、不弹面板、不把暂存记到新服务器账上。
        guard matchesCurrentConfiguration(target.identity) else {
            states[key] = .notSynced
            return
        }

        switch outcome {
        case .synchronized:
            states[key] = .upToDate
            baselineKeys.insert(key)
            if let bookID {
                UserDefaults.standard.set(false, forKey: Self.failureFlagKey(bookID: bookID))
            }
            pendingKeys = Self.scanPending(identity: target.identity)

        case .conflict(let local, let remote):
            states[key] = .conflict
            if trigger == .manual {
                conflict = SyncConflictPrompt(
                    bookID: bookID ?? UUID(),
                    title: local.title.isEmpty ? remote.title : local.title,
                    bookKey: key,
                    identity: target.identity,
                    local: local,
                    remote: remote
                )
            } else {
                // 阅读器 / 自动重试不打断：把本机这一份落成待重试，书库图标变「冲突」，
                // 用户下次点「同步阅读记录」就会看到两份，选一份即可。
                var staged = local
                staged.updatedAt = Date()
                metaStore(for: target).writePending(
                    key,
                    PendingEdit(record: staged, reason: "两端进度冲突，等待选择", stagedAt: Date())
                )
                pendingKeys.insert(key)
            }

        case .pending(_, let reason):
            states[key] = .pending
            pendingKeys.insert(key)
            if let bookID {
                UserDefaults.standard.set(true, forKey: Self.failureFlagKey(bookID: bookID))
            }
            if trigger == .manual {
                alert = SyncAlert(
                    title: "没有同步到服务器",
                    message: "\(reason)\n\n阅读记录已暂存在本机，联网后可在书库里点「同步阅读记录」重试。"
                )
            }

        case .stale(let record):
            states[key] = .notSynced
            if trigger == .manual {
                let hint = record.map { "服务器上现在是第 \($0.page ?? 0) 页的版本。" } ?? ""
                alert = SyncAlert(
                    title: "稍后再同步",
                    message: "服务器上的记录刚被另一台设备更新，本次为免覆盖已放弃。\(hint)\n请再点一次同步。"
                )
            }

        case .failed(let reason):
            states[key] = .failed
            if trigger == .manual {
                alert = SyncAlert(title: "同步失败", message: reason)
            }

        case .notSyncable(let reason):
            states[key] = .notSyncable
            if trigger == .manual {
                alert = SyncAlert(title: "无法同步", message: reason)
            }
        }
        // 稳定状态（已同步 / 失败 / 冲突由用户处理）落盘，冷启动图标不回退。
        // 防抖合并：阅读器连续翻页不会每页写一次 JSON。
        scheduleStatePersist(identity: target.identity)
    }
}

// MARK: - UI 辅助（书库卡片使用）

/// `RecordSyncUI.apply` 的细分结果（P2-6）：区分「书不在库」「真的改动」「确认但无变化 /
/// 被守卫拒绝（不再计入 pulled）」，同时保留原有 `apply` 的 Bool 兼容语义。
enum RecordApplyResult: Equatable {
    case missingBook
    /// 记录 progress 非有限（NaN / infinity）：不能应用，也不能确认 baseline（P2-1）。
    case invalid
    case changed
    case unchanged
    /// 远端只改集合、标量未变，本机未读完进度领先：保留本机进度（P1-3）。
    case preservedLocal

    /// 这份拉取结果是否已确认服务器记录，允许推进 baseline / 文件指纹。
    /// 书不在库与非有限记录都不能确认，下一轮必须重试。
    var confirmsPulledRecord: Bool {
        switch self {
        case .changed, .unchanged, .preservedLocal: return true
        case .missingBook, .invalid: return false
        }
    }
}

@MainActor
enum RecordSyncUI {
    /// 同步把钱写进记录后，卡片上的进度要跟着变（拉取时尤其明显）。
    static func applySynced(_ outcome: SyncOutcome, book: Book, library: LibraryStore) {
        guard case .synchronized(let record, _) = outcome else { return }
        apply(record, bookID: book.id, library: library)
    }

    /// 把服务器记录写回书架进度（含页码）。返回 `false` = 这本书不在当前书库
    /// 或记录 progress 非有限（不能确认 / 不能推进同步基线，下一轮要再试）。
    /// 进度相同时返回 `true`：记录本身已确认，基线应当推进。
    @discardableResult
    static func apply(_ record: BookRecord, bookID: UUID, library: LibraryStore) -> Bool {
        applyReporting(record, bookID: bookID, library: library).confirmsPulledRecord
    }

    /// P2-6：返回 `applyReadingRecord` 的真实结果。`unchanged` 表示记录已被确认
    /// （基线仍应推进），但书库没有发生实际变化（进度相同或守卫拒绝）。
    /// P2-1：非有限 progress 返回 `.invalid`（不是 `.unchanged`），`apply` 仍为 false，
    /// 且 pullRecords 不为其推进 baseline。
    @discardableResult
    static func applyReporting(
        _ record: BookRecord,
        bookID: UUID,
        library: LibraryStore
    ) -> RecordApplyResult {
        guard library.books.contains(where: { $0.id == bookID }) else { return .missingBook }
        guard record.progress.isFinite else { return .invalid }
        let changed = library.applyReadingRecord(
            bookID: bookID,
            progress: record.progress,
            page: record.page,
            recordUpdatedAt: record.updatedAt,
            recordFinishedAt: record.finishedChangedAt,
            // 记录拉取是跨设备取消到达的一条独立（更频繁）通道：服务器上的取消
            // 记录（progress 0 + cancelled=true）必须同时把卡片的「已读完」翻掉，
            // 不能等 home.json 的取消条目（复审 4 P0-2）。
            recordCancelled: record.cancelled == true
        )
        return changed ? .changed : .unchanged
    }

    /// 拉取记录时的统一入口：先做 P1-3 方向保护（远端只改集合、标量未变且本机
    /// 未读完进度领先 → 保留本机进度），再按真实结果应用。生产 `pullRecords`
    /// 与单测共用这一条路径。
    static func applyPulled(
        _ record: BookRecord,
        baseline: BookRecord?,
        book: Book,
        library: LibraryStore
    ) -> RecordApplyResult {
        guard let live = library.books.first(where: { $0.id == book.id }) else {
            return .missingBook
        }
        if RecordPullGate.preservesLeadingLocalProgress(
            remote: record,
            baseline: baseline,
            localProgress: live.progress,
            isFinished: live.isFinished,
            localLastOpened: live.lastOpened
        ) {
            return .preservedLocal
        }
        return applyReporting(record, bookID: book.id, library: library)
    }
}

// MARK: - 卡片同步图标

/// 已同步 / 本机书 → 不占位（成功即隐藏）；未同步 / 进行中 / 待重试 / 冲突 → 小图标。
struct RecordSyncStatusIcon: View {
    let state: SyncState

    var body: some View {
        switch state {
        case .inProgress:
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
                .accessibilityLabel("正在同步阅读记录")
        case .notSynced:
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
                .accessibilityLabel("阅读记录尚未同步")
        case .pending:
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 14, height: 14)
                .accessibilityLabel("阅读记录待重试")
        case .conflict, .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 14, height: 14)
                .accessibilityLabel(state == .conflict ? "阅读记录有冲突" : "阅读记录同步失败")
        case .upToDate, .notSyncable:
            EmptyView()
        }
    }
}

// MARK: - 冲突面板

/// 两份记录的进度 / 来源 / 时间并排展示，选一份后另一份的书签、笔记、
/// 重点标示全部保留（集合取并集，由 `BookRecordSyncPlanner` 保证）。
struct RecordSyncConflictSheet: View {
    let prompt: SyncConflictPrompt
    var onResolve: (ConflictChoice) -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("两端都有新的阅读进度")
                            .font(.system(size: 20, weight: .bold))
                        Text("《\(prompt.title)》在两台设备上各读过一段。请选择保留哪一份进度；没被选中的那份，它的书签、笔记和重点标示会一起并过来。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 10) {
                        conflictCard(title: "本机", record: prompt.local)
                        conflictCard(title: "服务器", record: prompt.remote)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .frame(maxWidth: .infinity)

            VStack(spacing: 10) {
                Button {
                    onResolve(.keepLocal)
                } label: {
                    Text("保留本机的进度")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(BooksTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    onResolve(.keepRemote)
                } label: {
                    Text("保留服务器的进度")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.quaternary, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    onCancel()
                } label: {
                    Text("稍后再说")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
    }

    private func conflictCard(title: String, record: BookRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(RecordSyncFormat.position(record))
                    .font(.system(size: 17, weight: .semibold))
                    .monospacedDigit()
            }
            Text("来源：\(RecordSyncFormat.source(record))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(RecordSyncFormat.collectionSummary(record))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BooksTheme.circleButtonFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 全量同步完成后发一次：书库页据此重读收藏夹（整份 collections-v1.json 可能在
/// 设置页的「立即同步」里已经换成服务器最新版本）。只发通知，不共享可变状态。
enum LibrarySyncChange {
    static let notification = Notification.Name("bookself.libraryDidSync")

    static func post() {
        NotificationCenter.default.post(name: notification, object: nil)
    }
}

enum RecordSyncFormat {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    /// 「第 12 页 · 进度 42%」；没有页码时只说进度。
    static func position(_ record: BookRecord) -> String {
        let percent = Int((min(max(record.progress, 0), 1) * 100).rounded())
        if let page = record.page, page > 0 {
            return "第 \(page) 页 · \(percent)%"
        }
        return "进度 \(percent)%"
    }

    /// 来源设备 + 更新时间。同一台设备的 hostName 显示成「本机」。
    static func source(_ record: BookRecord) -> String {
        let device = record.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (device.isEmpty || device == SidecarStore.deviceName) ? "本机" : device
        return "\(name) · \(formatter.string(from: record.updatedAt))"
    }

    static func collectionSummary(_ record: BookRecord) -> String {
        var parts: [String] = []
        if !record.bookmarks.isEmpty { parts.append("\(record.bookmarks.count) 个书签") }
        if !record.notes.isEmpty { parts.append("\(record.notes.count) 条笔记") }
        if !record.highlights.isEmpty { parts.append("\(record.highlights.count) 处标注") }
        if let marks = record.pdfMarks, !marks.isEmpty { parts.append("\(marks.count) 处 PDF 划线") }
        return parts.isEmpty ? "没有书签或笔记" : parts.joined(separator: " · ")
    }
}
