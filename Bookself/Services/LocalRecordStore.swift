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
struct ServerRecordStore: RecordBackend {
    let folderPath: String

    func load(key: String) async throws -> BookRecord? {
        try await SidecarStore(folderPath: folderPath).loadRecord(bookKey: key)
    }

    func save(_ record: BookRecord) async throws {
        try await SidecarStore(folderPath: folderPath).saveRecord(record)
    }

    func delete(key: String) async throws {
        try await SidecarStore(folderPath: folderPath).deleteRecord(bookKey: key)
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
}

enum RecordRouter {
    /// 选后端：
    /// - local（含历史样书）→ LocalRecordStore，绝不发 SMB 请求；
    /// - server + 已配置 + 有 remotePath → ServerRecordStore；
    /// - server 但服务器未配置 / 没有 remotePath → 退回 LocalRecordStore 并标记。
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
            let settings = ServerSettingsStore.shared.settings
            let path = book.remotePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if settings.isConfigured, !path.isEmpty {
                return RecordRoute(
                    backend: ServerRecordStore(folderPath: settings.folderPath),
                    key: SidecarStore.bookKey(forRelativePath: path),
                    origin: .server,
                    usedLocalFallback: false,
                    relativePath: path
                )
            }
            return RecordRoute(
                backend: LocalRecordStore.shared,
                key: book.id.uuidString,
                origin: .server,
                usedLocalFallback: true,
                relativePath: path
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

    /// 与 LocalRecordStore 相同的本机目录布局（`Documents/Records/SyncMeta`）。
    static func forLocalRecords() -> FileSyncMetaStore {
        let records = CoverStore.documentsDirectory.appendingPathComponent("Records", isDirectory: true)
        return FileSyncMetaStore(directory: records.appendingPathComponent("SyncMeta", isDirectory: true))
    }

    func readBaseline(_ bookKey: String) -> BookRecord? {
        decode(BookRecord.self, at: url("base", bookKey))
    }

    func writeBaseline(_ bookKey: String, _ record: BookRecord) {
        encode(record, to: url("base", bookKey))
    }

    func clearBaseline(_ bookKey: String) {
        try? fileManager.removeItem(at: url("base", bookKey))
    }

    func readPending(_ bookKey: String) -> PendingEdit? {
        decode(PendingEdit.self, at: url("pending", bookKey))
    }

    func writePending(_ bookKey: String, _ edit: PendingEdit) {
        encode(edit, to: url("pending", bookKey))
    }

    func clearPending(_ bookKey: String) {
        try? fileManager.removeItem(at: url("pending", bookKey))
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

    private func encode<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? encoder.encode(value) else { return }
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
        } catch {
            NSLog("Bookself: 同步元数据写入失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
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
