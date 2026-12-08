import CryptoKit
import Foundation

/// Persistent per-book reading record. Stored inside the chosen server folder
/// (`.bookself/records/<bookKey>.json`) so any device can read and write it.
struct BookRecord: Codable, Equatable {
    var bookKey: String
    var relativePath: String
    var title: String
    var progress: Double = 0
    var locator: String? = nil
    var page: Int? = nil
    var bookmarks: [BookBookmark] = []
    var notes: [BookNote] = []
    var highlights: [BookHighlight] = []
    var updatedAt: Date = Date()
    var deviceName: String = ""
}

struct BookBookmark: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var page: Int? = nil
    var label: String = ""
    var createdAt: Date = Date()
}

struct BookNote: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var text: String
    var quote: String? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

struct BookHighlight: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var locator: String
    var text: String
    var colorHex: String = "#FFD54A"
    var note: String? = nil
    var createdAt: Date = Date()
}

/// Reads/writes records over SMB. Records live in the books folder so that
/// other devices pointing at the same folder see the same progress/notes.
///
/// 容器：<folderPath>/.bookself/records 。folderPath 是 share 内相对路径，
/// "/" 表示 share 根目录。SMBClient 会把路径规范化成以 "/" 开头。
actor SidecarStore: SidecarRemote {
    static let containerName = ".bookself"
    static let recordsFolderName = "records"

    let client: SMBClient
    let folderPath: String

    init(client: SMBClient = .shared, folderPath: String) {
        self.client = client
        self.folderPath = folderPath
    }

    /// 写进记录里的设备名，方便用户看出某条进度是从哪台设备同步来的。
    static var deviceName: String {
        ProcessInfo.processInfo.hostName
    }

    var containerPath: String {
        Self.join(folderPath, Self.containerName)
    }

    var recordsPath: String {
        Self.join(containerPath, Self.recordsFolderName)
    }

    // MARK: - Book key

    /// 跨设备稳定：只由相对路径的 SHA256 前 24 个 hex 字符决定。
    /// 不用 `Hasher`——Swift 的 Hasher 每个进程随机加盐，换设备/重启就对不上，
    /// 笔记会散落到不同的记录文件里。
    static func bookKey(forRelativePath path: String) -> String {
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Container

    /// 目录已存在就跳过；不存在才建。createDirectory 失败后再查一次：
    /// 另一台设备/另一个并发调用可能刚好抢先建好了，这种情况当作成功。
    func ensureContainer() async throws {
        try await ensureDirectory(containerPath)
        try await ensureDirectory(recordsPath)
    }

    private func ensureDirectory(_ path: String) async throws {
        if (try? await client.exists(path)) == true { return }
        do {
            try await client.createDirectory(path)
        } catch {
            if (try? await client.exists(path)) == true { return }
            throw error
        }
    }

    // MARK: - Records

    /// 读 records/<bookKey>.json。文件不存在 → nil；JSON 损坏 → nil（不抛、不崩，
    /// 大不了当作这本书还没有阅读记录，用户继续读、下次保存会覆盖坏文件）。
    /// 只有连不上服务器 / 读文件失败这类 IO 问题才会抛出去，交给调用方决定怎么提示。
    func loadRecord(bookKey: String) async throws -> BookRecord? {
        let path = recordPath(for: bookKey)
        // 不先 exists 再读（那是两次 SMB 往返，中间还可能被别的设备删掉）；
        // 直接读，文件不存在就当没有记录。
        let data: Data
        do {
            data = try await client.data(at: path)
        } catch let error as SMBClientError {
            if case .notFound = error { return nil }
            throw error
        }
        guard !data.isEmpty else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BookRecord.self, from: data)
    }

    /// 写 records/<bookKey>.json（prettyPrinted + sortedKeys，日期用 ISO8601，
    /// 方便在服务器上直接打开看/手动备份）。
    ///
    /// 冲突策略是整条记录的 last-write-wins：写之前先读一遍服务器上的版本，
    /// 如果它的 updatedAt 比这次要写的还新（另一台设备刚同步过），就保留服务器上的、
    /// 不覆盖。设备间时钟有偏差时以写入方时间为准，这里只做“明显更旧的不覆盖更新的”这一层保护。
    func saveRecord(_ record: BookRecord) async throws {
        var record = record
        if record.bookKey.isEmpty {
            record.bookKey = Self.bookKey(forRelativePath: record.relativePath)
        }
        if record.deviceName.isEmpty {
            record.deviceName = Self.deviceName
        }
        // 外部输入清洗：NaN/超范围进度、负页码都不许落盘（否则列表里会出现
        // 「Int(NaN)」崩溃或负数页码）。
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }

        try await ensureContainer()

        if let remote = try? await loadRecord(bookKey: record.bookKey),
           remote.updatedAt > record.updatedAt {
            // 服务器上是另一台设备刚写的更新版本。旧实现整条丢弃，导致本机刚加的
            // 书签 / 标注永远同步不上去；现在按字段合并：进度、位置等标量以较新的
            // 一方为准，书签 / 笔记 / 标注按 id 取并集（同 id 取时间更晚的那份）。
            record = Self.merged(local: record, remote: remote)
        }

        record.updatedAt = Date()
        record.deviceName = Self.deviceName

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        try await client.write(data, to: recordPath(for: record.bookKey))
    }

    /// 冲突合并：标量字段取服务器（较新）版本，集合字段按 id 并集。
    /// 注意：没有墓碑机制，删除书签只在「本机版本更新」时才会传播；
    /// 冲突合并时被另一台设备仍持有的旧书签会被保留（宁可多留不丢）。
    static func merged(local: BookRecord, remote: BookRecord) -> BookRecord {
        var merged = remote
        if merged.bookKey.isEmpty { merged.bookKey = local.bookKey }
        if merged.relativePath.isEmpty { merged.relativePath = local.relativePath }
        if merged.title.isEmpty { merged.title = local.title }
        merged.bookmarks = mergeByID(local.bookmarks, remote.bookmarks, newer: { $0.createdAt >= $1.createdAt })
        merged.notes = mergeByID(local.notes, remote.notes, newer: { $0.updatedAt >= $1.updatedAt })
        merged.highlights = mergeByID(local.highlights, remote.highlights, newer: { $0.createdAt >= $1.createdAt })
        return merged
    }

    private static func mergeByID<T: Identifiable & Equatable>(
        _ local: [T], _ remote: [T], newer: (T, T) -> Bool
    ) -> [T] where T.ID == UUID {
        var result = remote
        for item in local {
            if let index = result.firstIndex(where: { $0.id == item.id }) {
                if newer(item, result[index]) { result[index] = item }
            } else {
                result.append(item)
            }
        }
        return result
    }

    /// SMBClient 没有删除 API，所以这里写一个空文件当墓碑：`loadRecord` 见到空数据
    /// 就返回 nil，等价于“没有记录”。尽力而为——离线、没权限都不往外抛，
    /// 调用方不需要为删除失败兜底（下次保存会重新写回完整记录）。
    func deleteRecord(bookKey: String) async throws {
        do {
            try await client.write(Data(), to: recordPath(for: bookKey))
        } catch {
            // 尽力而为：墓碑写不上不阻塞调用方（下次保存会重新写回完整记录），
            // 但留下日志，避免「删了又回来」完全无线索。
            NSLog("Bookself: 记录墓碑写入失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Paths

    private func recordPath(for bookKey: String) -> String {
        Self.join(recordsPath, Self.fileName(forBookKey: bookKey))
    }

    /// bookKey 正常是纯 hex，但调用方/旧数据可能传来任意字符串：过滤成文件名安全字符，
    /// 一个都不剩就退回用 key 自己的哈希，避免拼出 ../ 之类的路径。
    private static func fileName(forBookKey bookKey: String) -> String {
        let trimmed = bookKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.filter { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        let base = safe.isEmpty ? Self.bookKey(forRelativePath: trimmed) : String(safe)
        return base + ".json"
    }

    /// 拼 share 内路径：" / " 与空串都当根目录，结果一定以 "/" 开头、不带尾斜杠。
    private static func join(_ base: String, _ component: String) -> String {
        var head = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while head.count > 1, head.hasSuffix("/") {
            head.removeLast()
        }
        if head == "/" { head = "" }
        return head + "/" + component
    }
}

// =====================================================================
// 阅读记录同步核心：手动同步 / 不同步 / 进行中状态 / 失败暂存 / 冲突选择
//
// 与 Android `BookRecordSyncPlanner` / `BookRecordSyncer` 同源（同一套状态与决策），
// 保证双端冲突判定与暂存语义一致。全部纯 Swift、零 UI 依赖；侧车 JSON 格式与旧
// `loadRecord` / `saveRecord` 签名保持不变，这里只新增同步入口由阅读器 / 书库接线。
// =====================================================================

/// 同步状态，UI 直接映射「手动同步 / 不同步 / 进行中 / 已同步 / 待重试 / 冲突 / 失败」。
enum SyncState: Equatable {
    case notSyncable // 不同步：本机书或服务器未配置
    case notSynced   // 尚未同步 / 需要重试（含陈旧放弃）
    case inProgress  // 进行中
    case upToDate    // 已同步
    case pending     // 失败已暂存本机，待重试
    case conflict    // 两端都改，等待用户选择
    case failed      // 硬失败
}

/// 冲突时用户选择：保留本机 / 服务器进度。集合永远取并集。
enum ConflictChoice { case keepLocal, keepRemote }

/// 冲突快照：两份完整记录，集合已并集，仅标量不同。
struct SyncConflict {
    let local: BookRecord
    let remote: BookRecord
}

/// 网络失败暂存的一条待重试记录（落本机文件，重启后仍可重放）。
struct PendingEdit: Codable {
    let record: BookRecord
    let reason: String
    let stagedAt: Date
}

/// 远端（sidecar）读写端口。SidecarStore 已实现，测试用内存假实现。
protocol SidecarRemote: Sendable {
    func loadRecord(bookKey: String) async throws -> BookRecord?
    func saveRecord(_ record: BookRecord) async throws
}

/// 本机同步元数据端口：基线 + 待重试。实现见 LocalRecordStore.swift 的 FileSyncMetaStore。
/// 全部非 throwing：损坏只当作「没有基线 / 没有暂存」，不影响正文与侧车记录。
protocol SyncMetaStore: Sendable {
    func readBaseline(_ bookKey: String) -> BookRecord?
    func writeBaseline(_ bookKey: String, _ record: BookRecord)
    func clearBaseline(_ bookKey: String)
    func readPending(_ bookKey: String) -> PendingEdit?
    func writePending(_ bookKey: String, _ edit: PendingEdit)
    func clearPending(_ bookKey: String)
}

/// 纯决策结果。
enum SyncPlan {
    case upToDate(BookRecord)
    case push(BookRecord)
    case pull(BookRecord)
    case conflict(local: BookRecord, remote: BookRecord)
}

/// 执行结果，`state` 映射 UI 状态。
enum SyncOutcome {
    case synchronized(record: BookRecord, wroteRemote: Bool)
    case conflict(local: BookRecord, remote: BookRecord)
    case pending(record: BookRecord, reason: String)
    case stale(record: BookRecord?)
    case failed(reason: String)
    case notSyncable(reason: String)

    var state: SyncState {
        switch self {
        case .synchronized: return .upToDate
        case .conflict: return .conflict
        case .pending: return .pending
        case .stale: return .notSynced
        case .failed: return .failed
        case .notSyncable: return .notSyncable
        }
    }
}

/// 纯同步决策（与 Android `BookRecordSyncPlanner` 对齐）。
enum BookRecordSyncPlanner {

    static func plan(local: BookRecord, remote: BookRecord?, base: BookRecord?) -> SyncPlan {
        guard let remote else { return .push(local) }

        guard let base else {
            let chosen = isBodyNewer(local, remote)
                ? SidecarStore.merged(local: remote, remote: local)
                : SidecarStore.merged(local: local, remote: remote)
            return sameBody(chosen, remote) ? .pull(remote) : .push(chosen)
        }

        let localChanged = bodyDiffers(local, base)
        let remoteChanged = bodyDiffers(remote, base)
        if !localChanged && !remoteChanged { return .upToDate(base) }
        if localChanged && !remoteChanged { return .push(SidecarStore.merged(local: remote, remote: local)) }
        if !localChanged && remoteChanged { return .pull(remote) }

        // 两端都改：集合并集，标量再按「是否都改且不同」判冲突。
        let union = SidecarStore.merged(local: local, remote: remote)
        let localSide = withScalars(union, scalarFrom: local)
        let remoteSide = withScalars(union, scalarFrom: remote)
        let localScalarChanged = scalarDiffers(local, base)
        let remoteScalarChanged = scalarDiffers(remote, base)
        if localScalarChanged && remoteScalarChanged && scalarDiffers(local, remote) {
            return .conflict(local: localSide, remote: remoteSide)
        }
        if localScalarChanged { return .push(localSide) }
        if remoteScalarChanged { return .push(remoteSide) }
        return .push(isBodyNewer(local, remote) ? localSide : remoteSide)
    }

    /// 保留 `base` 的内容（含并集集合），但标量取 `scalars` 的。
    static func withScalars(_ base: BookRecord, scalarFrom scalars: BookRecord) -> BookRecord {
        var record = base
        record.progress = scalars.progress
        record.page = scalars.page
        record.locator = scalars.locator
        record.updatedAt = scalars.updatedAt
        if !scalars.deviceName.isEmpty { record.deviceName = scalars.deviceName }
        return record
    }

    static func scalarDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        abs(a.progress - b.progress) > 1e-9 ||
            a.page != b.page ||
            (a.locator ?? "") != (b.locator ?? "")
    }

    static func collectionsEqual(_ a: BookRecord, _ b: BookRecord) -> Bool {
        func sorted<T: Identifiable & Equatable>(_ items: [T]) -> [T] where T.ID == UUID {
            items.sorted { $0.id.uuidString < $1.id.uuidString }
        }
        return sorted(a.bookmarks) == sorted(b.bookmarks)
            && sorted(a.notes) == sorted(b.notes)
            && sorted(a.highlights) == sorted(b.highlights)
    }

    static func bodyDiffers(_ a: BookRecord, _ b: BookRecord) -> Bool {
        scalarDiffers(a, b) || !collectionsEqual(a, b)
    }

    static func sameBody(_ a: BookRecord, _ b: BookRecord) -> Bool { !bodyDiffers(a, b) }

    static func isBodyNewer(_ candidate: BookRecord, _ reference: BookRecord) -> Bool {
        candidate.updatedAt > reference.updatedAt
    }
}

/// 可接线的同步执行器（与 Android `BookRecordSyncer` 同源）。
///
/// 接线示例：
/// ```swift
/// let syncer = BookRecordSyncer(
///     remote: SidecarStore(folderPath: settings.folderPath),
///     meta: FileSyncMetaStore.forLocalRecords()
/// )
/// let outcome = await syncer.sync(bookKey: key, local: record)
/// switch outcome {
/// case .conflict(let local, let remote): // 弹两份 progress 由用户选
/// case .pending(let record, let reason): // 弹失败提示（已暂存本机）
/// default: break
/// }
/// ```
actor BookRecordSyncer {
    private let remote: any SidecarRemote
    private let meta: any SyncMetaStore
    private let now: @Sendable () -> Date
    private let deviceName: @Sendable () -> String
    private let onState: (@Sendable (String, SyncState) -> Void)?

    private var states: [String: SyncState] = [:]
    private var conflicts: [String: SyncConflict] = [:]

    init(
        remote: any SidecarRemote,
        meta: any SyncMetaStore,
        now: @escaping @Sendable () -> Date = { Date() },
        deviceName: @escaping @Sendable () -> String = { SidecarStore.deviceName },
        onState: (@Sendable (String, SyncState) -> Void)? = nil
    ) {
        self.remote = remote
        self.meta = meta
        self.now = now
        self.deviceName = deviceName
        self.onState = onState
    }

    func status(_ bookKey: String) -> SyncState {
        states[bookKey] ?? (meta.readPending(bookKey) != nil ? .pending : .notSynced)
    }

    func conflict(_ bookKey: String) -> SyncConflict? { conflicts[bookKey] }

    /// 本机书 / 服务器未配置：明确「不同步」。
    func markNotSyncable(_ bookKey: String, reason: String) -> SyncOutcome {
        remember(bookKey, .notSyncable)
        return .notSyncable(reason: reason)
    }

    func sync(bookKey: String, local: BookRecord) async -> SyncOutcome {
        await runSync(bookKey, local, resolveChoice: nil)
    }

    func resolveConflict(bookKey: String, local: BookRecord, choice: ConflictChoice) async -> SyncOutcome {
        await runSync(bookKey, local, resolveChoice: choice)
    }

    func retryPending(bookKey: String) async -> SyncOutcome {
        guard let edit = meta.readPending(bookKey) else {
            return .failed(reason: "没有待重试的同步记录")
        }
        return await runSync(bookKey, edit.record, resolveChoice: nil)
    }

    // ---------------------------------------------------------------

    private func runSync(_ bookKey: String, _ localInput: BookRecord, resolveChoice: ConflictChoice?) async -> SyncOutcome {
        remember(bookKey, .inProgress)
        let local = mergePendingIntoLocal(bookKey, localInput)

        let remoteNow: BookRecord?
        do {
            remoteNow = try await remote.loadRecord(bookKey: bookKey)
        } catch {
            return stagePending(bookKey, local, reason: error.localizedDescription)
        }

        let plan: SyncPlan
        if let choice = resolveChoice {
            if let remoteNow {
                let union = SidecarStore.merged(local: local, remote: remoteNow)
                let chosen = choice == .keepLocal
                    ? BookRecordSyncPlanner.withScalars(union, scalarFrom: local)
                    : BookRecordSyncPlanner.withScalars(union, scalarFrom: remoteNow)
                plan = .push(chosen)
            } else if choice == .keepLocal {
                plan = .push(local)
            } else {
                return .notSyncable(reason: "服务器上没有可保留的版本")
            }
        } else {
            plan = BookRecordSyncPlanner.plan(local: local, remote: remoteNow, base: meta.readBaseline(bookKey))
        }

        return await execute(bookKey, plan, remoteNow)
    }

    private func execute(_ bookKey: String, _ plan: SyncPlan, _ remoteNow: BookRecord?) async -> SyncOutcome {
        switch plan {
        case .upToDate(let record), .pull(let record):
            return commitSynced(bookKey, record, wroteRemote: false)

        case .push(let record):
            var toWrite = Self.cleanedForWrite(record)
            toWrite.updatedAt = now()
            if toWrite.deviceName.isEmpty { toWrite.deviceName = deviceName() }
            switch await guardedSave(bookKey, toWrite, expected: remoteNow) {
            case .ok:
                return commitSynced(bookKey, toWrite, wroteRemote: true)
            case .stale(let current):
                remember(bookKey, .notSynced)
                return .stale(record: current)
            case .failure(let error):
                return stagePending(bookKey, toWrite, reason: error.localizedDescription)
            }

        case .conflict(let local, let remote):
            conflicts[bookKey] = SyncConflict(local: local, remote: remote)
            remember(bookKey, .conflict)
            return .conflict(local: local, remote: remote)
        }
    }

    private func commitSynced(_ bookKey: String, _ record: BookRecord, wroteRemote: Bool) -> SyncOutcome {
        meta.writeBaseline(bookKey, record)
        meta.clearPending(bookKey)
        conflicts[bookKey] = nil
        remember(bookKey, .upToDate)
        return .synchronized(record: record, wroteRemote: wroteRemote)
    }

    private func stagePending(_ bookKey: String, _ record: BookRecord, reason: String) -> SyncOutcome {
        var staged = Self.cleanedForWrite(record)
        staged.updatedAt = now()
        if staged.deviceName.isEmpty { staged.deviceName = deviceName() }
        meta.writePending(bookKey, PendingEdit(record: staged, reason: reason, stagedAt: now()))
        remember(bookKey, .pending)
        return .pending(record: staged, reason: reason)
    }

    /// 「结果已陈旧时不覆盖」：写前重读远端，与决策快照不一致（另一台设备刚写过，
    /// 含同秒写入）就放弃本次覆盖。SMB 无原子 CAS，这是尽力而为的 compare-before-write。
    private func guardedSave(_ bookKey: String, _ record: BookRecord, expected: BookRecord?) async -> SaveResult {
        let current: BookRecord?
        do {
            current = try await remote.loadRecord(bookKey: bookKey)
        } catch {
            return .failure(error)
        }
        if let expected {
            guard let current, current == expected else { return .stale(current) }
        } else if let current, !isEmptyBody(current) {
            return .stale(current)
        }
        do {
            try await remote.saveRecord(record)
            return .ok
        } catch {
            return .failure(error)
        }
    }

    private func mergePendingIntoLocal(_ bookKey: String, _ local: BookRecord) -> BookRecord {
        guard let pending = meta.readPending(bookKey) else { return local }
        return pending.record.updatedAt > local.updatedAt
            ? SidecarStore.merged(local: local, remote: pending.record)
            : SidecarStore.merged(local: pending.record, remote: local)
    }

    private func isEmptyBody(_ record: BookRecord) -> Bool {
        record.progress == 0 &&
            record.page == nil &&
            record.locator == nil &&
            record.bookmarks.isEmpty &&
            record.notes.isEmpty &&
            record.highlights.isEmpty
    }

    private func remember(_ bookKey: String, _ state: SyncState) {
        states[bookKey] = state
        onState?(bookKey, state)
    }

    /// 与 SidecarStore 同源的输入清洗（NaN/越界进度、负页码）。
    static func cleanedForWrite(_ record: BookRecord) -> BookRecord {
        var record = record
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }
        return record
    }

    private enum SaveResult {
        case ok
        case stale(BookRecord?)
        case failure(Error)
    }
}

