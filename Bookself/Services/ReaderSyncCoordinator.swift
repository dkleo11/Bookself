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

/// 一次同步绑定的服务器配置快照。`store` 用独立 `SMBClient(settings:password:)`
/// 构造，不依赖 `SMBClient.shared` 的「当前设置」，因此中途换配置不会写错服务器。
struct RecordSyncTarget {
    let identity: String
    let settings: ServerSettings
    let password: String
    let folderPath: String
    let store: SidecarStore
    let directoryName: String
}

private enum SyncTrigger {
    case reader   // 阅读器日常保存（不打断阅读，失败不弹 alert）
    case manual   // 书库卡片手动同步（失败弹 alert，冲突弹面板）
    case retry    // 自动重放待重试（同样不打断）
}

// MARK: - 协调器

@MainActor
final class ReaderSyncCoordinator: ObservableObject {
    static let shared = ReaderSyncCoordinator()

    /// bookKey → 当前状态。未登记的服务器书默认 `.notSynced`（还没同步过）。
    @Published private(set) var states: [String: SyncState] = [:]
    /// 当前服务器身份下有待重试记录的 bookKey（重启后从磁盘扫描重建）。
    @Published private(set) var pendingKeys: Set<String> = []
    @Published var alert: SyncAlert?
    @Published var conflict: SyncConflictPrompt?

    private var currentIdentity = ""
    /// 当前配置对应的同步目标（含独立的 SMBClient，连接可复用）。
    private var cachedTarget: RecordSyncTarget?
    /// 按 bookKey 的串行任务链：阅读器保存、手动同步、重试共用一条队列，
    /// 永远不会出现两次 load→merge→save 交错把对方字段盖掉。
    private var chains: [String: Task<Void, Never>] = [:]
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

    init() {
        refreshConfiguration()
    }

    // MARK: - 阅读计划同步

    /// 把本机阅读目标与阅读时长并入服务器侧车：读远端 → 合并 → 写回 → 更新本机。
    /// 断网 / 读失败时把本次快照落成待重试（`SyncMeta/<服务器>/plan/pending.json`），
    /// 下次 `retryPendingIfNeeded` 会重放；全程绑定发起时的服务器身份。
    func syncReadingPlan(force: Bool = false) {
        if !force, Date().timeIntervalSince(lastReadingPlanSyncAt) < readingPlanSyncInterval { return }
        guard let target = makeTarget() else { return }
        lastReadingPlanSyncAt = Date()

        Task { @MainActor in
            await self.serializedPlan {
                guard self.matchesCurrentConfiguration(target.identity) else { return }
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
                meta.writeReadingPlanPending(local)

                do {
                    // 吸收旧版阅读时长快照（混合版本期间旧客户端只写这个目录）。
                    let legacy = try await target.store.loadLegacyReadingTimeSegments()
                    if !legacy.isEmpty {
                        var legacyPlan = ReadingPlanRecord()
                        legacyPlan.days = ReadingPlanRecord.daysFromDeviceSegments(legacy)
                        local = ReadingPlanRecord.merged(local: local, remote: legacyPlan)
                        meta.writeReadingPlanPending(local)
                    }
                    let remote = try await target.store.loadReadingPlan()
                    // 服务器还没有计划文件时以本机为准，不能拿默认值参与合并
                    // （否则用户设的 10 分钟目标会被默认 30 分钟盖掉）。
                    let merged = remote.map { ReadingPlanRecord.merged(local: local, remote: $0) } ?? local
                    if !(remote.map { ReadingPlanRecord.sameContent($0, merged) } ?? false) {
                        try await target.store.saveReadingPlan(merged)
                    }
                    guard self.matchesCurrentConfiguration(target.identity) else { return }
                    ReadingPlanLocal.apply(merged, settings: target.settings)
                    meta.writeReadingPlanBaseline(merged)
                    meta.clearReadingPlanPending()
                    // 把本机时长写回旧目录，旧客户端也能看到这台设备的进度（尽力而为）。
                    try? await target.store.writeLegacyReadingTimeSnapshot(
                        deviceID: deviceID,
                        days: ReadingPlanRecord.ownDays(merged, deviceID: deviceID)
                    )
                } catch {
                    // 网络 / IO 失败：本机值不动，pending 留在磁盘，下次重试再推。
                    NSLog("Bookself: 阅读计划同步失败（已暂存本机）：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 阅读计划专用串行链；和书籍记录共用 `chains`，key 不会与 bookKey（纯 hex）冲突。
    private func serializedPlan(_ work: @escaping @MainActor () async -> Void) async {
        let previous = chains[Self.readingPlanChainKey]
        let task = Task { @MainActor in
            _ = await previous?.value
            await work()
        }
        chains[Self.readingPlanChainKey] = Task { @MainActor in _ = await task.value }
        await task.value
    }

    // MARK: - 身份与元数据目录

    /// 与 `BookCache` 同一套「服务端身份」口径：host:port/share/folder，
    /// 不含用户名与密码（换账号不该把同一批记录当成另一个服务器）。
    static func identity(for settings: ServerSettings) -> String {
        guard settings.isConfigured else { return "" }
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let share = settings.share.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = settings.port == 0 ? 445 : settings.port
        let folder = SMBClient.normalizedPath(settings.folderPath)
        return "smb://\(host):\(port)/\(share)\(folder)"
    }

    /// 元数据子目录名。用 SHA-256 前 16 个 hex 字符，避免路径里的字符问题。
    static func directoryName(for identity: String) -> String {
        let digest = SHA256.hash(data: Data(identity.utf8))
        return "server-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static var metaRoot: URL {
        CoverStore.documentsDirectory
            .appendingPathComponent("Records", isDirectory: true)
            .appendingPathComponent("SyncMeta", isDirectory: true)
    }

    private func metaStore(for target: RecordSyncTarget) -> FileSyncMetaStore {
        FileSyncMetaStore(
            directory: Self.metaRoot.appendingPathComponent(target.directoryName, isDirectory: true)
        )
    }

    /// 扫一遍当前身份的 pending 目录，重建内存里的待重试集合。
    private static func scanPending(identity: String) -> Set<String> {
        guard !identity.isEmpty else { return [] }
        let directory = metaRoot
            .appendingPathComponent(directoryName(for: identity), isDirectory: true)
            .appendingPathComponent("pending", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return String(name.dropLast(5))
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
        if Self.shouldResetChains(currentIdentity: currentIdentity, newIdentity: newIdentity) {
            // 身份变了：旧链写的是另一台服务器 / 另一个目录，留着只会与新链并行。
            // 旧任务自身的身份守卫（`matchesCurrentConfiguration`）会作废它的 UI 结果。
            chains = [:]
        }
        refreshConfiguration(identity: newIdentity)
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
            states = [:]
            syncers = [:]
            cachedTarget = nil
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
    private func makeTarget() -> RecordSyncTarget? {
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        let password = settingsStore.password
        guard settings.isConfigured else {
            cachedTarget = nil
            return nil
        }
        let identity = Self.identity(for: settings)
        guard !identity.isEmpty else { return nil }

        if let cachedTarget,
           cachedTarget.identity == identity,
           cachedTarget.settings == settings,
           cachedTarget.password == password {
            return cachedTarget
        }

        let folder = SMBClient.normalizedPath(settings.folderPath)
        let client = SMBClient(settings: settings, password: password)
        let target = RecordSyncTarget(
            identity: identity,
            settings: settings,
            password: password,
            folderPath: folder,
            store: SidecarStore(client: client, folderPath: folder),
            directoryName: Self.directoryName(for: identity)
        )
        cachedTarget = target
        return target
    }

    private func syncer(for target: RecordSyncTarget) -> BookRecordSyncer {
        if let existing = syncers[target.identity] { return existing }
        // 不传 onState：状态机走下面的 handle()，避免 actor 回调与主线程写入
        // 交叉后出现「刚显示的冲突又被 inProgress 覆盖」这类乱序。
        let syncer = BookRecordSyncer(remote: target.store, meta: metaStore(for: target))
        syncers[target.identity] = syncer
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
        if let state = states[key] { return state }
        return pendingKeys.contains(key) ? .pending : .notSynced
    }

    func canSyncManually(_ book: Book) -> Bool {
        bookKey(for: book) != nil
    }

    /// 阅读器「上次记录没写上去」的标记 key（与 ReaderView 共用同一口径）。
    static func failureFlagKey(bookID: UUID) -> String {
        "bookself.reader.syncFailed.\(bookID.uuidString)"
    }

    // MARK: - 串行队列

    private func serialized(
        _ key: String,
        _ work: @escaping @MainActor () async -> SyncOutcome?
    ) async -> SyncOutcome? {
        let previous = chains[key]
        let task = Task { @MainActor () -> SyncOutcome? in
            _ = await previous?.value
            return await work()
        }
        // 链尾只记录「上一个任务什么时候彻底结束」，下一个调用 await 它即可。
        chains[key] = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    // MARK: - 阅读器日常保存

    /// 阅读器保存（翻页 / 书签 / 标注 / 退出）的入口。
    /// 立即返回；真正的工作在长期队列里跑完，阅读页已经消失也不会被取消。
    func enqueueReaderSave(book: Book, mutate: @escaping (inout BookRecord) -> Void) {
        guard let key = bookKey(for: book), let target = makeTarget() else { return }
        let relativePath = book.remotePath ?? ""
        let title = book.title
        let bookID = book.id

        Task { @MainActor in
            _ = await self.serialized(key) {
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
                return outcome
            }
        }
    }

    /// 阅读器保存的两阶段落盘（纯逻辑，可单测顺序契约）。
    ///
    /// 一阶段：用 `pending ?? baseline` 当底稿，`mutate` 之后**立刻**原子写 pending ——
    /// 这时还没有碰网络。旧实现先 `await loadRecord` 再写 pending，App 在 SMB 读等待
    /// 期间被挂起 / 上滑杀掉时，这次翻页 / 标注从未落盘，下次打开回到上一页。
    /// 二阶段：读远端做正式合并（读失败就保留已落盘的 pending，由 syncer 重试）；
    /// 合并后保留本地标量（本次写入方胜出），再 mutate 一次补齐远端集合上的删除意图。
    @discardableResult
    static func performReaderSave(
        key: String,
        relativePath: String,
        title: String,
        meta: any SyncMetaStore,
        mutate: (inout BookRecord) -> Void,
        loadRemote: () async throws -> BookRecord?,
        onPendingStaged: () -> Void,
        sync: (BookRecord) async -> SyncOutcome
    ) async -> SyncOutcome {
        var local = meta.readPending(key)?.record
            ?? meta.readBaseline(key)
            ?? BookRecord(bookKey: key, relativePath: relativePath, title: title)
        local.bookKey = key
        if local.relativePath.isEmpty { local.relativePath = relativePath }
        if local.title.isEmpty { local.title = title }

        // 一阶段：改动先落本机。
        mutate(&local)
        local.updatedAt = Date()
        local.deviceName = SidecarStore.deviceName
        meta.writePending(
            key,
            PendingEdit(record: local, reason: "阅读器保存，等待同步", stagedAt: Date())
        )
        onPendingStaged()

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
            meta.writePending(
                key,
                PendingEdit(record: local, reason: "阅读器保存，等待同步", stagedAt: Date())
            )
        }

        // 写远端之前 pending 已在磁盘上：App 在读 / 写途中被杀也能重放。
        return await sync(local)
    }

    /// 打开书时读记录：服务器书读侧车，并把本机待重试的进度合并回来
    /// （否则断网期间读到的页号会退回上一次成功同步的位置）。
    func loadReadingRecord(for book: Book) async throws -> BookRecord? {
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

        var record: BookRecord?
        do {
            record = try await target.store.loadRecord(bookKey: key)
        } catch {
            // 断网打开书：读不到侧车，但本机还有待重试的那一份，先按它恢复页码，
            // 否则用户会看到进度退回到上一次成功同步的位置。
            if let pending = metaStore(for: target).readPending(key) {
                return await migratedOnLoad(pending.record, book: book, key: key)
            }
            throw error
        }
        if let pending = metaStore(for: target).readPending(key) {
            if let existing = record {
                record = pending.record.updatedAt > existing.updatedAt
                    ? SidecarStore.merged(local: existing, remote: pending.record)
                    : SidecarStore.merged(local: pending.record, remote: existing)
            } else {
                record = pending.record
            }
        }
        guard let record else { return nil }
        return await migratedOnLoad(record, book: book, key: key)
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
        enqueueReaderSave(book: book) { local in local = context.apply(local) }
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

        states[key] = .inProgress
        let outcome = await serialized(key) {
            guard self.matchesCurrentConfiguration(target.identity) else { return nil }
            let syncer = self.syncer(for: target)
            var local: BookRecord
            do {
                local = try await target.store.loadRecord(bookKey: key)
                    ?? BookRecord(bookKey: key, relativePath: book.remotePath ?? "", title: book.title)
            } catch {
                // 读不到远端：用上次的待重试副本、其次「上次成功同步的基线」当底稿。
                // 两者都没有时不要伪造一条空记录：它会被盖上 now 的时间戳，联网后
                // 自动重试会把服务器上的进度覆盖成 0（读到 80% 的书回到第 1 页）。
                // 这次同步直接失败并说明原因，服务器上的进度保持不动。
                if let pending = self.metaStore(for: target).readPending(key)?.record {
                    local = pending
                } else if let baseline = self.metaStore(for: target).readBaseline(key) {
                    local = baseline
                } else {
                    self.states[key] = .notSynced
                    self.alert = SyncAlert(
                        title: "无法读取服务器上的阅读记录",
                        message: "本次没有同步，也没有改动服务器上的进度。请联网后重试。\n\(error.localizedDescription)"
                    )
                    return nil
                }
            }
            if local.relativePath.isEmpty { local.relativePath = book.remotePath ?? "" }
            if local.title.isEmpty { local.title = book.title }
            // 手动同步也可能是这本书升级后第一次碰记录：先把旧偏移换算到当前坐标，
            // 否则会把没迁移的坐标推回服务器。
            if let context = await self.footnoteMigration(for: local, book: book) {
                local = context.apply(local)
            }

            // 上一轮写入时被别的设备抢先（stale）就再来一次：第二轮会带着新的
            // 远端快照重新决策，要么合并推送，要么给出冲突面板。
            var result = await syncer.sync(bookKey: key, local: local)
            if case .stale = result {
                result = await syncer.sync(bookKey: key, local: local)
            }
            return result
        }

        guard let outcome else {
            states[key] = .notSynced
            return nil
        }
        handle(outcome, bookID: book.id, key: key, trigger: .manual, target: target)
        return outcome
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
    }
}

// MARK: - UI 辅助（书库卡片使用）

@MainActor
enum RecordSyncUI {
    /// 同步把钱写进记录后，卡片上的进度要跟着变（拉取时尤其明显）。
    static func applySynced(_ outcome: SyncOutcome, book: Book, library: LibraryStore) {
        guard case .synchronized(let record, _) = outcome else { return }
        apply(record, bookID: book.id, library: library)
    }

    static func apply(_ record: BookRecord, bookID: UUID, library: LibraryStore) {
        guard let index = library.books.firstIndex(where: { $0.id == bookID }) else { return }
        guard record.progress.isFinite else { return }
        var updated = library.books[index]
        let progress = min(max(record.progress, 0), 1)
        guard abs(updated.progress - progress) > 0.0001 else { return }
        updated.progress = progress
        library.update(updated)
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
        return parts.isEmpty ? "没有书签或笔记" : parts.joined(separator: " · ")
    }
}
