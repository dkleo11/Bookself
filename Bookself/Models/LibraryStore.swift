import CryptoKit
import Foundation
import SwiftUI

/// Owns the local library. No network, no store: books come from the _bookself
/// folder (Documents/Books) and metadata lives in Documents/library.json.
@MainActor
final class LibraryStore: ObservableObject {
    @Published var books: [Book] = []
    @Published var sortOrder: SortOrder = .recentlyRead
    @Published var remoteState: RemoteLoadState = .idle

    enum RemoteLoadState: Equatable {
        case idle
        case loading
        case loaded(Int)
        case failed(String)
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case recentlyRead, title, author, dateAdded
        var id: String { rawValue }

        var label: String {
            switch self {
            case .recentlyRead: return "最近阅读"
            case .title: return "书名"
            case .author: return "作者"
            case .dateAdded: return "添加日期"
            }
        }
    }

    private let fileURL: URL
    private let defaults = UserDefaults.standard
    /// 上次成功列出的服务器文件夹路径，用来判断「0 本书」到底是新文件夹配错还是真的清空了。
    private let lastFolderPathKey = "bookself.lastRemoteFolderPath"
    private let lastEndpointKey = "bookself.lastRemoteEndpoint"

    private func remoteEndpoint(_ settings: ServerSettings) -> String {
        settings.serverURLText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func serverBooks(for settings: ServerSettings) -> [Book] {
        guard settings.isConfigured,
              defaults.string(forKey: lastFolderPathKey) == SMBClient.normalizedPath(settings.folderPath),
              defaults.string(forKey: lastEndpointKey) == remoteEndpoint(settings) else { return [] }
        return serverBooks
    }
    /// 同一时刻只允许一次远程刷新，两次 list 交叉返回会互相覆盖 books。
    private var isRefreshing = false
    private var pendingRefresh = false
    /// 封面提取任务（一次只跑一条，避免重复读同一个 EPUB）。
    private var coverTask: Task<Void, Never>?
    /// 服务器书封面提取任务 + 本次运行已试过的书（失败的不反复重试）。
    private var serverCoverTask: Task<Void, Never>?
    private var attemptedCoverIDs: Set<UUID> = []
    private var attemptedCoverIdentity = ""

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = docs.appendingPathComponent("library.json")
        load()
        let settings = ServerSettingsStore.shared.settings
        if settings.isConfigured, defaults.string(forKey: lastEndpointKey) == nil,
           defaults.string(forKey: lastFolderPathKey) == settings.folderPath {
            defaults.set(remoteEndpoint(settings), forKey: lastEndpointKey)
        }
        ensureCovers()
    }

    // MARK: Derived shelves

    /// 来源分组（只在列表组织里用，界面上不显示任何来源标签）。
    var localBooks: [Book] {
        books.filter { $0.originResolved == .local }
    }

    var serverBooks: [Book] {
        books.filter { $0.originResolved == .server }
    }

    var accessibleBooks: [Book] {
        localBooks + serverBooks(for: ServerSettingsStore.shared.settings)
    }

    var continueReading: [Book] {
        accessibleBooks.filter { $0.progress > 0 && !$0.isFinished }
            .sorted(by: Self.mostRecentlyOpenedFirst)
    }

    var wantToRead: [Book] {
        accessibleBooks.filter { $0.progress == 0 && !$0.isFinished }
    }

    var finished: [Book] {
        accessibleBooks.filter(\.isFinished)
    }

    func sorted(_ list: [Book]) -> [Book] {
        switch sortOrder {
        case .recentlyRead:
            return list.sorted(by: Self.mostRecentlyOpenedFirst)
        case .title:
            return list.sorted { lhs, rhs in
                let result = lhs.title.localizedStandardCompare(rhs.title)
                if result == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
                return result == .orderedAscending
            }
        case .author:
            return list.sorted { lhs, rhs in
                let result = lhs.author.localizedStandardCompare(rhs.author)
                if result == .orderedSame {
                    let titleResult = lhs.title.localizedStandardCompare(rhs.title)
                    if titleResult == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
                    return titleResult == .orderedAscending
                }
                return result == .orderedAscending
            }
        case .dateAdded:
            return list.sorted { lhs, rhs in
                if lhs.dateAdded != rhs.dateAdded { return lhs.dateAdded > rhs.dateAdded }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    /// 严格弱序：时间戳相同的两条用 id 兜底，否则 Swift 的 sort 不保证稳定，
    /// 同一批书在两次刷新后顺序会跳变。
    private static func mostRecentlyOpenedFirst(_ lhs: Book, _ rhs: Book) -> Bool {
        let l = lhs.lastOpened ?? .distantPast
        let r = rhs.lastOpened ?? .distantPast
        if l != r { return l > r }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    // MARK: Mutations

    func update(_ book: Book) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[idx] = book
        save()
    }

    func markOpened(_ book: Book, progress: Double? = nil) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[idx].lastOpened = Date()
        if let progress, progress.isFinite {
            books[idx].progress = min(max(progress, 0), 1)
        }
        save()
    }

    func toggleFinished(_ book: Book) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        if books[idx].isFinished {
            books[idx].isFinished = false
            // 恢复标记已读完之前的进度；老数据没有快照时退回 99%（维持旧观感）。
            if let saved = books[idx].progressBeforeFinish, saved.isFinite {
                books[idx].progress = min(max(saved, 0), 1)
            } else {
                books[idx].progress = 0.99
            }
            books[idx].progressBeforeFinish = nil
        } else {
            books[idx].progressBeforeFinish = books[idx].progress
            books[idx].isFinished = true
            books[idx].progress = 1
        }
        save()
    }

    // MARK: Remote library

    /// Connects to the configured SMB server and **merges** the EPUB/PDF files found
    /// in the chosen books folder into the shelf.
    ///
    /// 合并而不是替换：本机导入的书（`originResolved == .local`）永远保留，
    /// 只有 server 组会被这一次列出的结果替换。服务器文件夹暂时为空 / 被清空时
    /// 也不会连本机书一起清掉。
    func refreshRemoteLibrary() async {
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        guard settings.isConfigured else {
            remoteState = .idle
            return
        }
        guard !isRefreshing else {
            pendingRefresh = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if pendingRefresh {
                pendingRefresh = false
                Task { await refreshRemoteLibrary() }
            }
        }
        remoteState = .loading

        do {
            let client = SMBClient(settings: settings, password: settingsStore.password)
            let entries = try await RemoteLibrary(client: client, folderPath: settings.folderPath).listBooks()
            guard settingsStore.settings == settings else {
                remoteState = .idle
                return
            }
            let currentServerBooks = serverBooks(for: settings)
            let shelfIdentity = ReaderSyncCoordinator.identity(for: settings)
            let localBooks = books.filter { $0.originResolved == .local }
            // 同一 remotePath 理论上只会出现一次；万一出现重复，保留先来的那条，
            // 而不是让 Dictionary(uniqueKeysWithValues:) 直接 fatalError。
            let existingByPath = Dictionary(
                currentServerBooks.compactMap { book in book.remotePath.map { ($0, book) } },
                uniquingKeysWith: { first, _ in first }
            )
            let remote = entries.filter(\.isBookFile).map { entry -> Book in
                let ext = (entry.name as NSString).pathExtension.lowercased()
                var book: Book
                if let existing = existingByPath[entry.path] {
                    // Keep the same id and reading state when the shelf is refreshed,
                    // otherwise local bookmarks/highlights (keyed by book id) vanish.
                    book = existing
                } else {
                    book = Book(
                        title: (entry.name as NSString).deletingPathExtension,
                        author: "家庭服务器",
                        progress: 0
                    )
                    book.id = Self.stableRemoteID(for: shelfIdentity + "\u{0}" + entry.path)
                }
                book.origin = .server
                book.format = ext == "pdf" ? .pdf : .epub
                book.remotePath = entry.path
                book.remoteSize = entry.size
                book.remoteShelfIdentity = shelfIdentity
                book.fileName = nil
                if let modified = entry.modified, existingByPath[entry.path] == nil {
                    book.dateAdded = modified
                }
                return book
            }
            defaults.set(SMBClient.normalizedPath(settings.folderPath), forKey: lastFolderPathKey)
            defaults.set(remoteEndpoint(settings), forKey: lastEndpointKey)
            books = localBooks + remote
            remoteState = .loaded(remote.count)
            save()
            ensureCovers()
        } catch {
            remoteState = settingsStore.settings == settings ? .failed(error.localizedDescription) : .idle
        }
    }

    // MARK: Local import

    /// 从「文件」导入：按 `book.id` upsert。同一文件重导 = 更新原条目（进度 / 书签 /
    /// 读完状态都保留），条目数不变。
    func upsertImported(_ imported: Book) {
        var book = imported
        book.origin = .local
        book.remotePath = nil
        if let index = books.firstIndex(where: { $0.id == imported.id }) {
            let existing = books[index]
            book.progress = existing.progress
            book.progressBeforeFinish = existing.progressBeforeFinish
            book.isFinished = existing.isFinished
            book.lastOpened = existing.lastOpened
            book.dateAdded = existing.dateAdded
            book.collection = existing.collection
            book.pageCount = existing.pageCount
            book.currentPage = existing.currentPage
            // 封面按 book.id 命名，文件还在就继续用，不必重提。
            book.coverName = CoverStore.existingCoverName(for: existing) ?? existing.coverName
            books[index] = book
        } else {
            books.insert(book, at: 0)
        }
        save()
        extractCover(for: book)
    }

    /// 单本封面提取（导入后立刻做，不等 ensureCovers 的批量任务）。
    private func extractCover(for book: Book) {
        guard CoverStore.canExtract(for: book), CoverStore.existingCoverName(for: book) == nil else { return }
        Task { [weak self] in
            let name = await CoverStore.makeCover(for: book)
            guard let name else { return }
            guard let self else { return }
            guard let index = self.books.firstIndex(where: { $0.id == book.id }) else { return }
            self.books[index].coverName = name
            self.save()
        }
    }

    // MARK: Covers

    /// 补封面：本机书从本地文件提，服务器书按需 range 读远端 EPUB。
    func ensureCovers() {
        ensureLocalCovers()
        ensureServerCovers()
    }

    /// 给本地已有文件的图书补齐真实封面（EPUB 内嵌封面 / PDF 首页）。
    /// 后台提取、一次 save；界面通过 Book.coverName 自动换成真封面。
    private func ensureLocalCovers() {
        guard coverTask == nil else { return }
        syncCoverNames()
        let candidates = books.filter {
            CoverStore.canExtract(for: $0) && CoverStore.existingCoverName(for: $0) == nil
        }
        guard !candidates.isEmpty else { return }

        coverTask = Task { [weak self] in
            var changed = false
            for book in candidates {
                let name = await CoverStore.makeCover(for: book)
                guard let self else { return }
                guard let index = self.books.firstIndex(where: { $0.id == book.id }) else { continue }
                if let name {
                    self.books[index].coverName = name
                    changed = true
                }
            }
            self?.coverTask = nil
            if changed { self?.save() }
        }
    }

    /// 服务器书的真封面：用 SMB range 只读 EPUB 的 ZIP 结构，一本几十 KB，
    /// 不用整本下载。串行跑（AMSMB2 的连接不是并发安全的），每抽到一张立刻
    /// save —— 网格里的封面会逐张从生成封面换成真封面。
    func ensureServerCovers() {
        guard serverCoverTask == nil else { return }
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        guard settings.isConfigured else { return }

        // 换服务器 / 换文件夹后，旧的失败记录作废，新服务器上的书重新试一遍。
        let identity = ReaderSyncCoordinator.identity(for: settings)
        if identity != attemptedCoverIdentity {
            attemptedCoverIdentity = identity
            attemptedCoverIDs.removeAll()
        }

        // 本机已有缓存文件的优先（本地提取最快）。
        let candidates = books.filter {
            $0.originResolved == .server
                && CoverStore.existingCoverName(for: $0) == nil
                && !attemptedCoverIDs.contains($0.id)
        }
        guard !candidates.isEmpty else { return }

        let client = SMBClient(settings: settings, password: settingsStore.password)
        serverCoverTask = Task { [weak self] in
            for book in candidates {
                guard let self else { return }
                self.attemptedCoverIDs.insert(book.id)
                guard let name = await Self.extractServerCover(for: book, client: client) else { continue }
                guard let index = self.books.firstIndex(where: { $0.id == book.id }) else { continue }
                self.books[index].coverName = name
                self.save()
            }
            self?.serverCoverTask = nil
        }
    }

    /// 已下载到缓存的先走本地提取（快且不联网），否则 range 读远端。
    private static func extractServerCover(for book: Book, client: SMBClient) async -> String? {
        if let cached = await BookFileLocator.cachedFileURL(for: book, touch: false),
           let name = await CoverStore.makeCover(fromFileAt: cached, bookID: book.id, format: book.format) {
            return name
        }
        return await RemoteCoverExtractor.makeCover(client: client, book: book)
    }

    /// 封面文件被清掉时把 coverName 置空：界面回到生成封面，下次启动会重新提取。
    private func syncCoverNames() {
        guard books.contains(where: { $0.coverName != nil }) else { return }
        var changed = false
        for index in books.indices where books[index].coverName != nil {
            if !CoverStore.coverFileExists(books[index].coverName) {
                books[index].coverName = nil
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: Persistence

    /// Stable across shelf refreshes and devices: the same remote path always
    /// maps to the same book id, so local bookmark/highlight keys don't reset.
    private static func stableRemoteID(for path: String) -> UUID {
        let digest = SHA256.hash(data: Data(path.utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            books = try JSONDecoder().decode([Book].self, from: data)
        } catch {
            // 坏文件不静默丢：改名归档一份，便于事后找回书名/进度，
            // 同时避免每次启动都在同一个坏文件上失败。
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let broken = fileURL.deletingLastPathComponent()
                .appendingPathComponent("library.json.broken-\(stamp)")
            try? FileManager.default.moveItem(at: fileURL, to: broken)
            NSLog("Bookself: 本地书库解析失败（已归档为 \(broken.lastPathComponent)）：\(error.localizedDescription)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(books)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // 磁盘满/权限问题会让「改了却没保存」变成静默数据丢失，至少留下日志痕迹。
            NSLog("Bookself: 本地书库写入失败：\(error.localizedDescription)")
        }
    }

    static var preview: LibraryStore {
        let store = LibraryStore()
        store.books = Book.samples
        return store
    }
}
