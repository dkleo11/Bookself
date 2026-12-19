import CryptoKit
import Foundation

// MARK: - 记录后端

/// 阅读记录（进度 / 书签 / 笔记 / 高亮）的写入目标。Reader 只认「这本书该写哪里」，
/// 不关心是本机文件还是 SMB 上的 sidecar。
protocol RecordBackend: Sendable {
    func load(key: String) async throws -> BookRecord?
    func save(_ record: BookRecord) async throws
    func delete(key: String) async throws
}

/// 本机书的记录：`Documents/Records/<bookID>.json`，schema 与服务器 sidecar 完全一致
/// （`BookRecord`），所以「文件」App / 备份能看到，导出后也能直接给服务器端复用。
///
/// 纯本机文件 IO：不发任何 SMB 请求，断网可读可写。
actor LocalRecordStore: RecordBackend {
    static let shared = LocalRecordStore()

    private let fileManager = FileManager.default

    var recordsDirectory: URL {
        CoverStore.documentsDirectory.appendingPathComponent("Records", isDirectory: true)
    }

    /// key 正常情况下是 UUID 字符串；过滤成文件名安全字符，防止拼出 `../`。
    private func fileURL(for key: String) -> URL {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.filter { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        let base = safe.isEmpty ? SidecarStore.bookKey(forRelativePath: trimmed) : String(safe)
        return recordsDirectory.appendingPathComponent(base + ".json", isDirectory: false)
    }

    private func ensureDirectory() throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: recordsDirectory.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return
        }
        do {
            try fileManager.createDirectory(at: recordsDirectory, withIntermediateDirectories: true)
        } catch {
            throw LocalRecordError.writeFailed(error.localizedDescription)
        }
    }

    func load(key: String) async throws -> BookRecord? {
        let url = fileURL(for: key)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LocalRecordError.readFailed(error.localizedDescription)
        }
        guard !data.isEmpty else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(BookRecord.self, from: data)
        } catch {
            // 坏记录不静默丢：归档一份（便于人工找回书签），本次当作「还没有记录」。
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let broken = url.deletingLastPathComponent()
                .appendingPathComponent(url.lastPathComponent + ".broken-" + stamp)
            try? fileManager.moveItem(at: url, to: broken)
            NSLog("Bookself: 本机阅读记录解析失败（已归档为 \(broken.lastPathComponent)）：\(error.localizedDescription)")
            return nil
        }
    }

    func save(_ record: BookRecord) async throws {
        var record = record
        // 与 SidecarStore 同一套外部输入清洗：NaN / 越界进度、负页码都不落盘。
        record.progress = record.progress.isFinite ? min(max(record.progress, 0), 1) : 0
        if let page = record.page, page < 0 { record.page = 0 }
        if record.deviceName.isEmpty { record.deviceName = SidecarStore.deviceName }

        // 本机文件同样是「另一份副本更新就合并」：从备份恢复 / 从服务器拷回来的记录里
        // 可能有本机还不知道的书签，直接整条覆盖会丢。合并规则与 sidecar 完全一致。
        if let existing = try? await load(key: record.bookKey),
           existing.updatedAt > record.updatedAt {
            record = SidecarStore.merged(local: record, remote: existing)
        }

        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        do {
            try data.write(to: fileURL(for: record.bookKey), options: [.atomic])
        } catch {
            throw LocalRecordError.writeFailed(error.localizedDescription)
        }
    }

    func delete(key: String) async throws {
        let url = fileURL(for: key)
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            throw LocalRecordError.writeFailed(error.localizedDescription)
        }
    }
}

enum LocalRecordError: LocalizedError {
    case readFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .readFailed(let message): return "读取本机阅读记录失败：\(message)"
        case .writeFailed(let message): return "写入本机阅读记录失败：\(message)"
        }
    }
}

/// 服务器书的记录：仍然写 `<图书文件夹>/.bookself/records/<bookKey>.json`。
/// 即使书已经「下载到本机」也只是离线副本，记录依旧写服务器（跨设备共享）。
///
/// 带 `settings` 时使用这条 profile 自己的 SMBClient（而不是 `SMBClient.shared`
/// 的当前连接）：多服务器下，A 服务器的书即使当前激活的是 B，也必须写回 A。
struct ServerRecordStore: RecordBackend {
    let folderPath: String
    let settings: ServerSettings?
    let password: String

    init(folderPath: String) {
        self.folderPath = folderPath
        self.settings = nil
        self.password = ""
    }

    init(settings: ServerSettings, password: String) {
        self.folderPath = SMBClient.normalizedPath(settings.folderPath)
        self.settings = settings
        self.password = password
    }

    private var store: SidecarStore {
        if let settings {
            return SidecarStore(
                client: SMBClient(settings: settings, password: password),
                folderPath: folderPath,
                // 阅读计划锁的观察时长按服务器分区（IOS-P0-03），否则换服务器会串键。
                serverIdentity: ReaderSyncCoordinator.identity(for: settings)
            )
        }
        return SidecarStore(folderPath: folderPath)
    }

    func load(key: String) async throws -> BookRecord? {
        try await store.loadRecord(bookKey: key)
    }

    func save(_ record: BookRecord) async throws {
        try await store.saveRecord(record)
    }

    func delete(key: String) async throws {
        // SMB 没有删除 API，写零字节墓碑即「已删除」；返回值仅供协调器确认是否落盘，
        // 这个通用后端删除入口没有调用方需要结果，吞掉即可。
        _ = await store.deleteRecord(bookKey: key)
    }
}

// MARK: - 路由

/// 一本书该写到哪里：后端 + 记录 key。
struct RecordRoute: Sendable {
    let backend: any RecordBackend
    let key: String
    /// 书本身的来源（决定正文从哪儿读、书库分组）。
    let origin: BookOrigin
    /// server 书但服务器未配置时退回本机存储，界面需要提示「进度暂存本机」。
    let usedLocalFallback: Bool
    /// 服务器记录的 relativePath（本机书为空串）。
    let relativePath: String
    /// 书所属的服务器身份；本机 / 无法归属时为 nil。
    var identity: String? = nil
    /// 是否属于**当前激活** profile：只有它才能走 ReaderSyncCoordinator 的
    /// 长期串行队列与待重试重放（队列按当前身份分区）。
    var usesCurrentServer: Bool = true
    /// 所属服务器已找不到（profile 被删）：禁止写入，调用方必须提示。
    var isBlocked: Bool = false
    /// 书所属服务器的显示名（跨 profile 路由时用于提示）。
    var serverName: String? = nil
}

/// 纯路由选择：给定书身份、当前配置和全部 profile，决定去哪个服务器。
/// 从 `RecordRouter.route` 抽出来，便于不依赖 SMB / Keychain 的定向测试。
struct ServerRouteSelection: Equatable {
    let profile: ServerSettings?
    let usesCurrentServer: Bool
    let isBlocked: Bool
}

enum ServerRoutePlanner {
    @MainActor
    static func select(
        bookIdentity: String?,
        active: ServerSettings,
        profiles: [ServerSettings]
    ) -> ServerRouteSelection {
        let activeIdentity = ReaderSyncCoordinator.identity(for: active)
        let identity = bookIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !identity.isEmpty, identity != activeIdentity else {
            return ServerRouteSelection(profile: active, usesCurrentServer: true, isBlocked: false)
        }
        if let profile = profiles.first(where: {
            ReaderSyncCoordinator.identity(for: $0) == identity
        }) {
            return ServerRouteSelection(profile: profile, usesCurrentServer: false, isBlocked: false)
        }
        return ServerRouteSelection(profile: nil, usesCurrentServer: false, isBlocked: true)
    }
}

enum RecordRouter {
    /// 选后端：
    /// - local（含历史样书）→ LocalRecordStore，绝不发 SMB 请求；
    /// - server + 已配置 + 有 remotePath → ServerRecordStore；
    /// - server 但服务器未配置 / 没有 remotePath → 退回 LocalRecordStore 并标记。
    ///
    /// 多 profile：**先按书自己的 `remoteShelfIdentity` 路由**。归属另一台
    /// 仍存在 profile 的书用自己的 server settings/password 读写，绝不落到
    /// 当前服务器的同名路径上；归属 profile 已被删除时标记 `isBlocked`，
    /// 调用方必须阻止写入并提示。
    @MainActor
    static func route(for book: Book) -> RecordRoute {
        switch book.originResolved {
        case .local:
            return RecordRoute(
                backend: LocalRecordStore.shared,
                key: book.id.uuidString,
                origin: .local,
                usedLocalFallback: false,
                relativePath: ""
            )
        case .server:
            let settingsStore = ServerSettingsStore.shared
            let settings = settingsStore.settings
            let path = book.remotePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let bookIdentity = book.remoteShelfIdentity?.trimmingCharacters(in: .whitespacesAndNewlines)
            let selection = ServerRoutePlanner.select(
                bookIdentity: bookIdentity,
                active: settings,
                profiles: settingsStore.profiles
            )

            // 1) 所属 profile 已被删除：拒绝读写，避免把 A 的记录写到 B。
            if selection.isBlocked {
                return RecordRoute(
                    backend: LocalRecordStore.shared,
                    key: book.id.uuidString,
                    origin: .server,
                    usedLocalFallback: false,
                    relativePath: path,
                    identity: bookIdentity,
                    usesCurrentServer: false,
                    isBlocked: true
                )
            }

            // 2) 归属另一台仍存在的 profile：用那条配置自己的连接写回。
            if let profile = selection.profile, !selection.usesCurrentServer {
                return RecordRoute(
                    backend: ServerRecordStore(
                        settings: profile,
                        password: settingsStore.password(for: profile)
                    ),
                    key: SidecarStore.bookKey(forRelativePath: path),
                    origin: .server,
                    usedLocalFallback: false,
                    relativePath: path,
                    identity: ReaderSyncCoordinator.identity(for: profile),
                    usesCurrentServer: false,
                    isBlocked: false,
                    serverName: profile.displayName
                )
            }

            // 3) 无身份（legacy）或身份就是当前 profile：走当前服务器。
            if settings.isConfigured, !path.isEmpty {
                return RecordRoute(
                    backend: ServerRecordStore(
                        settings: settings,
                        password: settingsStore.password(for: settings)
                    ),
                    key: SidecarStore.bookKey(forRelativePath: path),
                    origin: .server,
                    usedLocalFallback: false,
                    relativePath: path,
                    identity: ReaderSyncCoordinator.identity(for: settings)
                )
            }
            // 4) 服务器未配置 / 没有 remotePath：退回本机暂存并提示。
            return RecordRoute(
                backend: LocalRecordStore.shared,
                key: book.id.uuidString,
                origin: .server,
                usedLocalFallback: true,
                relativePath: path,
                identity: bookIdentity
            )
        }
    }
}

// MARK: - 旧数据迁移

/// 升级到「记录文件」之前，页码与书签只存在 UserDefaults 里
/// （`bookself.reader.page.<id>` / `bookself.bookmarks.<id>`）。
/// 本机书第一次打开、且记录文件还不存在时用它种子化一次；之后以文件为准。
enum LegacyRecordSeed {
    static func pageDefaultsKey(bookID: UUID) -> String {
        "bookself.reader.page.\(bookID.uuidString)"
    }

    static func bookmarksDefaultsKey(bookID: UUID) -> String {
        "bookself.bookmarks.\(bookID.uuidString)"
    }

    static func highlightsDefaultsKey(bookID: UUID) -> String {
        "bookself.reader.highlights.\(bookID.uuidString)"
    }

    static func notesDefaultsKey(bookID: UUID) -> String {
        "bookself.reader.notes.\(bookID.uuidString)"
    }

    /// 0 基的页索引（旧 key 的口径），没有记录时返回 nil。
    static func legacyPageIndex(bookID: UUID) -> Int? {
        let key = pageDefaultsKey(bookID: bookID)
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        let value = UserDefaults.standard.integer(forKey: key)
        return value >= 0 ? value : nil
    }

    static func legacyBookmarks(bookID: UUID) -> [BookBookmark] {
        guard let data = UserDefaults.standard.data(forKey: bookmarksDefaultsKey(bookID: bookID)) else { return [] }
        return (try? JSONDecoder().decode([BookBookmark].self, from: data)) ?? []
    }

    static func legacyAnnotations(bookID: UUID) -> (highlights: [BookHighlight], notes: [BookNote]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var highlights: [BookHighlight] = []
        var notes: [BookNote] = []
        if let data = UserDefaults.standard.data(forKey: highlightsDefaultsKey(bookID: bookID)),
           let decoded = try? decoder.decode([BookHighlight].self, from: data) {
            highlights = decoded
        }
        if let data = UserDefaults.standard.data(forKey: notesDefaultsKey(bookID: bookID)),
           let decoded = try? decoder.decode([BookNote].self, from: data) {
            notes = decoded
        }
        return (highlights, notes)
    }

    /// 把旧 UserDefaults 里的页码 / 书签 / 标注组一条记录。
    static func makeRecord(book: Book, key: String) -> BookRecord? {
        let legacyPage = legacyPageIndex(bookID: book.id)
        let bookmarks = legacyBookmarks(bookID: book.id)
        let annotations = legacyAnnotations(bookID: book.id)
        guard legacyPage != nil || !bookmarks.isEmpty
                || !annotations.highlights.isEmpty || !annotations.notes.isEmpty else { return nil }

        var record = BookRecord(
            bookKey: key,
            relativePath: book.remotePath ?? "",
            title: book.title
        )
        if let legacyPage {
            record.page = legacyPage + 1
            record.locator = "page:\(legacyPage + 1)"
        }
        record.bookmarks = bookmarks
        record.highlights = annotations.highlights
        record.notes = annotations.notes
        return record
    }
}

// MARK: - 旧坐标重新锚定（reanchor-1）
//
// 背景：章文本会随解析器演进变化（图片占位符与它前后的换行、图注并进图片 attachment、
// 图标型脚注标记等），修复前写下的 `ep:` 章内偏移会整体漂移。实测《猫的多元宇宙》
// 第 1 章 +13、第 2 章 +10：漂移量取决于「该位置之前被插入了多少字符」，既不是固定值，
// 也推不出来（图标型 noteref 在两端都不补占位符，它根本不是漂移来源）。
//
// 规则（与 Android `FootnoteOffsetMigration` 逐条一致）：
//  1. 只碰 `ep:` locator；`page:` 是某套排版的页号，不是章内坐标，迁移不了也不该碰。
//  2. 不猜漂移量：用 locator 自带的校验片段在**当前**章文本里重新定位
//     （`ReaderLocator.resolveOffset`：折叠空白后精确匹配，取离旧偏移最近的一处）。
//  3. 命中位置 == 旧偏移 → 这条本来就是当前坐标，一条都不动（幂等的硬保证）。
//  4. 命中位置 != 旧偏移 → 偏移改成命中位置，长度保留并夹到章末；校验片段重写成当前
//     文本在**新偏移**处的片段，这样渲染/跳页用的 `ReaderLocator.resolveOffset` 才能
//     精确命中。
//  5. 片段缺失或过短、当前正文里找不到、章文本取不到 → 保守不动并记日志，绝不靠猜。
//
// 幂等性由两条独立机制保证：书级持久化标记（记录内 `footnoteOffsetVersion` + 本机
// `Records/Migrations/<bookKey>.json`）+ 规则 3 的坐标判据。标记只用来省掉重复解析，
// 坐标判据才是「不重复修正」的硬保证：iOS 写的记录被 Android 重写（会丢掉它不认识的
// 字段）之后也不会被二次修正。

/// 迁移用的一章只读索引：当前章文本（UTF-16 单元只算一次，迁移结束即释放）。
final class FootnoteChapterIndex {
    let text: String
    /// 诊断用：当前文本里 1 个单元长的 U+FFFC 链接位置。**不参与偏移换算**。
    let iconOffsets: [Int]
    private var cachedUnits: [UInt16]?
    private var cachedFolded: (units: [UInt16], origins: [Int])?

    init(text: String, iconOffsets: [Int] = []) {
        self.text = text
        self.iconOffsets = iconOffsets.sorted()
    }

    var units: [UInt16] {
        if let cachedUnits { return cachedUnits }
        let built = Array(text.utf16)
        cachedUnits = built
        return built
    }

    /// 折叠索引：去掉所有 U+FFFC 占位符（图标标记与图片占位符）、空白折成单个空格，
    /// 并记下「折叠下标 → 当前文本下标」。旧记录是按「没有这些占位符」的正文写的，
    /// 片段跨过插入点时只有在这份折叠文本里才可能连续命中。
    var folded: (units: [UInt16], origins: [Int]) {
        if let cachedFolded { return cachedFolded }
        let source = units
        var out: [UInt16] = []
        var origins: [Int] = []
        out.reserveCapacity(source.count)
        origins.reserveCapacity(source.count)
        var pendingSpace: Int?
        for index in source.indices {
            let unit = source[index]
            if unit == 0xFFFC { continue }
            if ReaderLocator.isWhitespace(unit) {
                if pendingSpace == nil { pendingSpace = index }
            } else {
                if let space = pendingSpace, !out.isEmpty {
                    out.append(0x20)
                    origins.append(space)
                }
                pendingSpace = nil
                out.append(unit)
                origins.append(index)
            }
        }
        let built = (out, origins)
        cachedFolded = built
        return built
    }

    convenience init(chapter: ParsedChapter) {
        let ns = chapter.text as NSString
        var icons: [Int] = []
        for link in chapter.links {
            let start = link.range.location
            guard link.range.length == 1, start >= 0, start < ns.length else { continue }
            if ns.character(at: start) == 0xFFFC { icons.append(start) }
        }
        self.init(text: chapter.text, iconOffsets: icons)
    }
}

/// 按需取章索引，最多留 2 章（迁移是一次性顺序扫描，多留无益）。
final class FootnoteChapterIndexCache {
    private var entries: [String: FootnoteChapterIndex?] = [:]
    private var misses = Set<String>()
    private var order: [String] = []
    private let limit: Int

    init(limit: Int = 2) { self.limit = max(limit, 1) }

    func index(for key: String, loading: (String) -> FootnoteChapterIndex?) -> FootnoteChapterIndex? {
        if let cached = entries[key] { return cached }
        if misses.contains(key) { return nil }
        guard let built = loading(key) else {
            misses.insert(key)
            entries[key] = FootnoteChapterIndex?.none
            return nil
        }
        entries[key] = built
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            entries[oldest] = nil
        }
        return built
    }
}

/// 纯迁移核心：输入记录 + 章索引，输出记录（不做任何 IO）。
enum FootnoteOffsetMigration {
    /// 已迁移标记值。改规则必须换版本号，否则旧标记会让新规则不再执行。
    static let version = "reanchor-2"
    /// 重新定位时允许的最大漂移；超过就认为「不是同一处文字」，保守不动。
    static let maxDrift = 4096
    /// 校验片段短于这个长度就不足以唯一定位，保守不动。
    static let minimumQuoteUnits = 8

    struct Outcome {
        var record: BookRecord
        /// 有 locator 被改写。
        var changed: Bool = false
        /// 所有需要的章节都能取到（可以落「已迁移」标记）。
        var complete: Bool = true
        var migrated: [String] = []
        /// 位置对不上、按保守策略原样不动的条目（`kind:id`）。
        var unresolved: [String] = []
        /// 章文本取不到、只能留到下次的条目。
        var deferred: [String] = []
    }

    static func isMigrated(_ record: BookRecord) -> Bool {
        record.footnoteOffsetVersion == version
    }

    /// 记录里是否存在需要按章节文本判断的 `ep:` 坐标。
    static func needsChapterIndex(_ record: BookRecord) -> Bool {
        if let raw = record.locator, isChapterLocator(raw) { return true }
        return record.bookmarks.contains { isChapterLocator($0.locator) }
            || record.notes.contains { isChapterLocator($0.locator) }
            || record.highlights.contains { isChapterLocator($0.locator) }
    }

    static func isChapterLocator(_ raw: String) -> Bool {
        if case .chapter? = ReaderLocator.parse(raw) { return true }
        return false
    }

    static func migrate(
        _ record: BookRecord,
        chapterIndex: (String) -> FootnoteChapterIndex?,
        now: Date = Date()
    ) -> Outcome {
        var outcome = Outcome(record: record)
        if isMigrated(record) { return outcome }
        guard needsChapterIndex(record) else { return outcome }

        var result = record
        if let raw = record.locator,
           let migrated = migratedLocator(raw, id: "record", chapterIndex: chapterIndex, outcome: &outcome) {
            result.locator = migrated
        }
        result.bookmarks = migrateList(
            result.bookmarks, kind: "bookmark",
            locator: \.locator, id: { $0.id.uuidString },
            chapterIndex: chapterIndex, outcome: &outcome
        )
        result.notes = migrateList(
            result.notes, kind: "note",
            locator: \.locator, id: { $0.id.uuidString },
            chapterIndex: chapterIndex, outcome: &outcome
        )
        result.highlights = migrateList(
            result.highlights, kind: "highlight",
            locator: \.locator, id: { $0.id.uuidString },
            chapterIndex: chapterIndex, outcome: &outcome
        )

        if outcome.complete {
            // 只改坐标、不碰时间以外的字段；集合顺序、id、墓碑全部原样保留。
            result.footnoteOffsetVersion = version
            if outcome.changed { result.updatedAt = now }
        }
        outcome.record = result
        return outcome
    }

    // MARK: - 单条 locator

    private static func migratedLocator(
        _ raw: String,
        id: String,
        chapterIndex: (String) -> FootnoteChapterIndex?,
        outcome: inout Outcome
    ) -> String? {
        guard case let .chapter(key, offset, length, quote)? = ReaderLocator.parse(raw) else { return nil }
        guard let chapter = chapterIndex(key) else {
            outcome.complete = false
            outcome.deferred.append("\(id)@\(key)")
            return nil
        }

        let needle = Array(ReaderLocator.normalizeSnippet(quote).utf16)
        guard needle.count >= minimumQuoteUnits else {
            // 片段缺失或过短：无法证明这条写于哪一版正文，保守不动。
            outcome.unresolved.append("\(id)：校验片段缺失或过短")
            return nil
        }

        // 先在「去掉占位符」的折叠文本里找：旧片段跨过图标/图片占位符时只有这样才连续。
        let folded = chapter.folded
        var resolved: Int?
        if needle.count <= folded.units.count {
            var bestDistance = Int.max
            var start = 0
            while start <= folded.units.count - needle.count {
                var matched = true
                var k = 0
                while k < needle.count {
                    if folded.units[start + k] != needle[k] { matched = false; break }
                    k += 1
                }
                if matched {
                    let origin = folded.origins[start]
                    let distance = abs(origin - offset)
                    if distance < bestDistance { bestDistance = distance; resolved = origin }
                }
                start += 1
            }
            if bestDistance > maxDrift { resolved = nil }
        }
        // 回退：占位符之外的正文变化（换行、图注并入 attachment 等）用通用解析器再找一次。
        if resolved == nil {
            resolved = ReaderLocator.resolveOffset(
                chapterText: chapter.text, recordedOffset: offset, quote: quote, maxDrift: maxDrift
            )
        }
        guard let resolved else {
            outcome.unresolved.append("\(id)@\(key)：片段在当前正文里找不到")
            return nil
        }
        if resolved == offset { return nil }  // 已经是当前坐标：绝不二次修正

        let total = chapter.units.count
        let newLength = max(0, min(length, total - resolved))
        let quoteLimit = min(max(needle.count, 32), 128)
        let freshQuote = ReaderLocator.snippet(of: chapter.text, at: resolved, limit: quoteLimit)
        outcome.changed = true
        outcome.migrated.append("\(id)@\(key):\(offset)→\(resolved)")
        return ReaderLocator.encode(
            chapterKey: key, offset: resolved, length: newLength, quote: freshQuote
        )
    }

    private static func migrateList<T>(
        _ items: [T],
        kind: String,
        locator: WritableKeyPath<T, String>,
        id: (T) -> String,
        chapterIndex: (String) -> FootnoteChapterIndex?,
        outcome: inout Outcome
    ) -> [T] {
        var result = items
        for index in result.indices {
            if let migrated = migratedLocator(
                result[index][keyPath: locator], id: "\(kind):\(id(result[index]))",
                chapterIndex: chapterIndex, outcome: &outcome
            ) {
                result[index][keyPath: locator] = migrated
            }
        }
        return result
    }
}

// MARK: - 迁移完成记录（本机持久化标记）

/// `Documents/Records/Migrations/<bookKey>.json`：每台设备记一份「这本书这一版正文
/// 已经迁移过」，避免每次打开书都重新解析整本；换正文（文件指纹变了）才会重跑。
struct FootnoteMigrationLedger: Codable, Equatable {
    var version: String
    var bookKey: String
    var fileFingerprint: String
    var completedAt: String
    var migrated: Int
    var unresolved: Int
    var deferred: Int
}

final class FootnoteMigrationLedgerStore: @unchecked Sendable {
    private let root: URL
    private let fileManager = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directory: URL) {
        root = directory
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        decoder = JSONDecoder()
    }

    static func forLocalRecords() -> FootnoteMigrationLedgerStore {
        let records = CoverStore.documentsDirectory.appendingPathComponent("Records", isDirectory: true)
        return FootnoteMigrationLedgerStore(directory: records.appendingPathComponent("Migrations", isDirectory: true))
    }

    func read(_ bookKey: String) -> FootnoteMigrationLedger? {
        guard let data = try? Data(contentsOf: url(bookKey)), !data.isEmpty else { return nil }
        return try? decoder.decode(FootnoteMigrationLedger.self, from: data)
    }

    /// 写完即读回校验不必要；失败只影响下次多解析一次，静默即可（但要留日志）。
    func write(_ ledger: FootnoteMigrationLedger) {
        guard let data = try? encoder.encode(ledger) else { return }
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try data.write(to: url(ledger.bookKey), options: [.atomic])
        } catch {
            NSLog("Bookself: 迁移记录写入失败（\(ledger.bookKey)）：\(error.localizedDescription)")
        }
    }

    func isFresh(_ ledger: FootnoteMigrationLedger, bookKey: String, fingerprint: String) -> Bool {
        ledger.version == FootnoteOffsetMigration.version
            && ledger.bookKey == bookKey
            && ledger.fileFingerprint == fingerprint
    }

    private func url(_ bookKey: String) -> URL {
        let trimmed = bookKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.filter { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        let base = safe.isEmpty ? SidecarStore.bookKey(forRelativePath: trimmed) : String(safe)
        return root.appendingPathComponent(base + ".json", isDirectory: false)
    }
}

// MARK: - 同步元数据（基线 / 待重试）

/// 本机同步元数据：每个 bookKey 一份「上次成功同步的基线」和一份「待重试暂存」。
/// 落在 `Documents/Records/SyncMeta/{base,pending}/<key>.json`，纯本机、不进侧车格式，
/// 服务器与其他设备看不到；断网时暂存、恢复后由 `BookRecordSyncer.retryPending` 重放。
///
/// 读取失败 / 损坏一律当作「没有」：只影响下次是否误判冲突，不影响正文与侧车记录，
/// 下次同步会重新写基线自愈。写入失败静默（尽力而为）。
final class FileSyncMetaStore: SyncMetaStore, @unchecked Sendable {
    private let root: URL
    private let fileManager = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directory: URL) {
        root = directory
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    /// 进程内只跑一次旧布局迁移（P0-04）；并发下重复跑也只是幂等的存在性检查。
    private var didMigrateReadingPlanFiles = false

    /// 与 LocalRecordStore 相同的本机目录布局（`Documents/Records/SyncMeta`）。
    static var localDirectory: URL {
        CoverStore.documentsDirectory
            .appendingPathComponent("Records", isDirectory: true)
            .appendingPathComponent("SyncMeta", isDirectory: true)
    }

    static func forLocalRecords() -> FileSyncMetaStore {
        FileSyncMetaStore(directory: localDirectory)
    }

    func readBaseline(_ bookKey: String) -> BookRecord? {
        decode(BookRecord.self, at: url("base", bookKey))
    }

    func writeBaseline(_ bookKey: String, _ record: BookRecord) -> Bool {
        encode(record, to: url("base", bookKey))
    }

    func clearBaseline(_ bookKey: String) {
        try? fileManager.removeItem(at: url("base", bookKey))
    }

    func readPending(_ bookKey: String) -> PendingEdit? {
        decode(PendingEdit.self, at: url("pending", bookKey))
    }

    @discardableResult
    func writePending(_ bookKey: String, _ edit: PendingEdit) -> Bool {
        encode(edit, to: url("pending", bookKey))
    }

    func clearPending(_ bookKey: String) {
        try? fileManager.removeItem(at: url("pending", bookKey))
    }

    // MARK: - 记录拉取指纹（服务器 mtime + 字节数）

    /// 上次成功拉取时、从**同一份服务器目录枚举**里记下的文件指纹。
    ///
    /// 单独存 `stamp/`，不改 `BookRecord` 侧车契约（基线 JSON 仍与 Android 同源）。
    /// 老版本升级上来没有这个文件：第一次按「无指纹」保守拉取，成功后补写。
    func readServerStamp(_ bookKey: String) -> RemoteFileStamp? {
        decode(RemoteFileStamp.self, at: url("stamp", bookKey))
    }

    @discardableResult
    func writeServerStamp(_ bookKey: String, _ stamp: RemoteFileStamp) -> Bool {
        encode(stamp, to: url("stamp", bookKey))
    }

    func clearServerStamp(_ bookKey: String) {
        try? fileManager.removeItem(at: url("stamp", bookKey))
    }

    // MARK: - Reading plan sync meta

    /// 阅读计划的基线 / 待重试与书籍记录同布局，但固定文件名（全书库只有一份计划）。
    /// 与服务器身份分区（`SyncMeta/<server-xxx>/plan/`），换服务器不会串目标 / 串待重试。
    private static let readingPlanFileName = "reading-plan"

    /// 阅读计划专用的元数据子目录名（P0-04）。
    ///
    /// 旧实现把计划文件写进书籍共用的 `base/`、`pending/`（`pending/reading-plan.json`），
    /// `ReaderSyncCoordinator.scanPending` 把 `pending/*.json` 一律当书，于是计划同步失败
    /// 一次就永久多出「仍待重试 1 本」，而 `retryPending("reading-plan")` 用书籍记录格式
    /// 解码计划文件必然失败、文件永远删不掉。现在固定 `<server>/plan/{base,pending}.json`。
    private static let readingPlanDirectoryName = "plan"

    /// 旧布局迁移：`<server>/base/reading-plan.json` 与 `<server>/pending/reading-plan.json`
    /// 搬到 `<server>/plan/base.json` / `plan/pending.json`，并删掉遗留文件。
    ///
    /// - 新文件已存在 → 旧文件只删不留（新布局是唯一事实源，避免旧快照回灌）；
    /// - 新文件不存在 → 先 `moveItem`，跨卷 / 权限失败再退化成「复制 + 删」；
    /// - 全都失败 → 保留原文件，下一轮再试（不会静默丢用户待重试的计划）。
    static func migrateLegacyReadingPlanFiles(in serverDirectory: URL) {
        let fileManager = FileManager.default
        let planDirectory = serverDirectory.appendingPathComponent(
            readingPlanDirectoryName, isDirectory: true
        )
        for kind in ["base", "pending"] {
            let legacy = serverDirectory
                .appendingPathComponent(kind, isDirectory: true)
                .appendingPathComponent(readingPlanFileName + ".json", isDirectory: false)
            guard fileManager.fileExists(atPath: legacy.path) else { continue }
            let destination = planDirectory.appendingPathComponent(kind + ".json", isDirectory: false)
            do {
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: legacy)
                } else {
                    try fileManager.createDirectory(
                        at: planDirectory, withIntermediateDirectories: true
                    )
                    do {
                        try fileManager.moveItem(at: legacy, to: destination)
                    } catch {
                        let data = try Data(contentsOf: legacy)
                        try data.write(to: destination, options: [.atomic])
                        try fileManager.removeItem(at: legacy)
                    }
                }
            } catch {
                NSLog(
                    "Bookself: 阅读计划同步元数据迁移失败（\(legacy.lastPathComponent)）：\(error.localizedDescription)"
                )
            }
        }
    }

    /// 迁移只做一次：进程内第一次读到计划元数据时执行（幂等、只是两次存在性检查）。
    private func migrateLegacyReadingPlanFilesIfNeeded() {
        guard !didMigrateReadingPlanFiles else { return }
        didMigrateReadingPlanFiles = true
        Self.migrateLegacyReadingPlanFiles(in: root)
    }

    func readReadingPlanBaseline() -> ReadingPlanRecord? {
        migrateLegacyReadingPlanFilesIfNeeded()
        return decode(ReadingPlanRecord.self, at: planURL("base"))
    }

    /// 返回是否真的落盘（P1-11）：基线写失败会让下一轮误判「从未同步过」，
    /// 调用方必须能看到这个 Bool，不能静默当成功。
    @discardableResult
    func writeReadingPlanBaseline(_ record: ReadingPlanRecord) -> Bool {
        migrateLegacyReadingPlanFilesIfNeeded()
        return encode(record, to: planURL("base"))
    }

    func clearReadingPlanBaseline() {
        try? fileManager.removeItem(at: planURL("base"))
    }

    func readReadingPlanPending() -> ReadingPlanRecord? {
        migrateLegacyReadingPlanFilesIfNeeded()
        return decode(ReadingPlanRecord.self, at: planURL("pending"))
    }

    @discardableResult
    func writeReadingPlanPending(_ record: ReadingPlanRecord) -> Bool {
        migrateLegacyReadingPlanFilesIfNeeded()
        return encode(record, to: planURL("pending"))
    }

    func clearReadingPlanPending() {
        try? fileManager.removeItem(at: planURL("pending"))
    }

    /// 阅读计划元数据路径（P0-04）：`<server>/plan/base.json` 与 `<server>/plan/pending.json`，
    /// 与书籍的 `base/<bookKey>.json` / `pending/<bookKey>.json` 彻底隔离。
    private func planURL(_ kind: String) -> URL {
        root.appendingPathComponent(Self.readingPlanDirectoryName, isDirectory: true)
            .appendingPathComponent(kind + ".json", isDirectory: false)
    }

    // MARK: - Files

    private func url(_ kind: String, _ bookKey: String) -> URL {
        root.appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent(Self.fileName(bookKey) + ".json", isDirectory: false)
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func encode<T: Encodable>(_ value: T, to url: URL) -> Bool {
        guard let data = try? encoder.encode(value) else { return false }
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            NSLog("Bookself: 同步元数据写入失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
            return false
        }
    }

    /// bookKey 正常是纯 hex；异常输入过滤成文件名安全字符，一个都不剩就用 key 的哈希。
    private static func fileName(_ bookKey: String) -> String {
        let trimmed = bookKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed.filter { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        return safe.isEmpty ? SidecarStore.bookKey(forRelativePath: trimmed) : String(safe)
    }
}

// MARK: - 同步状态快照（书库图标冷启动用）

/// `bookKey → SyncState` 的轻量持久化，放在该服务器身份的元数据目录下
/// （`SyncMeta/<server>/sync-states.json`）。
///
/// 为什么需要它：`ReaderSyncCoordinator.states` 只在内存里，冷启动是空字典，
/// 274 本书会全部回落到默认 `.notSynced` —— 用户上次明明「全量同步完成」，
/// 图标却一夜回到「未同步」。把拉取后的判定落盘，启动时先 hydrate，
/// 下一次拉取再按实际内容修正。
///
/// 只落**稳定**状态：`.pending` 由 `pending/` 目录重建、`.conflict` 需要用户处理，
/// `.inProgress` 是瞬时状态，都不持久化，避免杀掉 App 后留下假的「待重试 / 冲突」。
struct SyncStateLedger {
    private let fileURL: URL

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("sync-states.json", isDirectory: false)
    }

    func load() -> [String: SyncState] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty,
              let stored = try? JSONDecoder().decode([String: SyncState].self, from: data) else {
            return [:]
        }
        return stored.filter { _, state in Self.isPersistable(state) }
    }

    func save(_ states: [String: SyncState]) {
        let store = states.filter { _, state in Self.isPersistable(state) }
        guard let data = try? JSONEncoder().encode(store) else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Bookself: 同步状态快照写入失败：\(error.localizedDescription)")
        }
    }

    private static func isPersistable(_ state: SyncState) -> Bool {
        switch state {
        case .inProgress, .pending, .conflict: return false
        case .notSyncable, .notSynced, .upToDate, .failed: return true
        }
    }
}
