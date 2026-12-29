import CryptoKit
import Foundation
import SwiftUI

// MARK: - Home shelf (与 Android `HomeShelfSections` 逐条一致)

/// ISO-8601 时间串解析缓存。
///
/// home.json 的同一批时间串会在每次首页派生 / 合并里被反复解析（Foundation 每解析
/// 一条要几十微秒，274 条 × 2 字段的整库派生原本约 22ms）。时间串是纯字符串，
/// 解析结果可安全复用；这里用一把锁保护共享 formatter，缓存上限 1024 条。
private enum HomeTimestampParser {
    private static let lock = NSLock()
    private static var cache: [String: Date] = [:]
    private static let limit = 1024
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func date(from string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[trimmed] { return cached }
        guard let date = formatter.date(from: trimmed) else { return nil }
        if cache.count >= limit { cache.removeAll(keepingCapacity: true) }
        cache[trimmed] = date
        return date
    }
}

/// 首页四个分区的纯数据快照。
///
/// 用户口径：首页显示的内容由「当前激活服务器」决定，服务器上的
/// `<图书文件夹>/.bookself/home.json` 是首页应有内容的记录文件。
/// 三个服务器分区只从这台服务器的 home.json（本机离线镜像 + 书架快照）派生：
/// - 继续阅读 = 进度 > 0 且未读完（按 `lastOpened` 倒序）；
/// - 待读 = 进度为 0 且未读完，包含从未打开过、以及 home.json 没有条目的书；
/// - 已读完 = home.json 标记 `isFinished`（按完成状态 `updatedAt` 倒序）。
/// 本机书永不进服务器三分区，固定落在 `local` 分区；书库页的「来源」按钮
/// 只是书库列表筛选，不影响首页（见 Android `HomeShelf.kt`）。
struct HomeShelfSections: Equatable {
    var continueReading: [Book] = []
    var wantToRead: [Book] = []
    var finished: [Book] = []
    var local: [Book] = []

    /// 服务器三个分区是否都为空（本机分区不算）。
    var serverIsEmpty: Bool {
        continueReading.isEmpty && wantToRead.isEmpty && finished.isEmpty
    }

    var isEmpty: Bool { serverIsEmpty && local.isEmpty }

    /// 首页当前展示的全部书（按分区顺序）。
    var allBooks: [Book] { continueReading + wantToRead + finished + local }

    /// 从当前激活服务器的 home.json 记录派生首页分区（与 Android
    /// `homeShelfSections` 的判据、排序逐条一致）。
    ///
    /// - Parameters:
    ///   - serverBooks: 当前激活服务器的书架（调用方已按服务器身份过滤）
    ///   - homeIndex: 这台服务器的首页记录（服务器 home.json 与本机离线镜像的合并结果）；
    ///     nil 表示记录文件尚不可用，此时按书架快照回退
    ///   - localBooks: 本机书（单独「本机」分区）
    ///   - finishedStateAt: 本机「已读完状态」的修改时间（iOS `Book` 没有该字段，
    ///     由 `LibraryStore` 单独持久化，语义与 Android `book.finishedUpdatedAt` 一致）
    static func from(
        serverBooks: [Book],
        homeIndex: HomeIndex?,
        localBooks: [Book],
        finishedStateAt: (UUID) -> Date? = { _ in nil }
    ) -> HomeShelfSections {
        #if DEBUG
        let perfStart = HomePerfCounters.enabled ? CFAbsoluteTimeGetCurrent() : 0
        var perfMark = perfStart
        defer {
            if perfStart > 0 {
                HomePerfCounters.recordSections(CFAbsoluteTimeGetCurrent() - perfStart)
            }
        }
        #endif
        // home.json 条目按归一化路径与 bookKey 双索引：旧记录可能只带其中一个。
        var byPath: [String: HomeIndexEntry] = [:]
        var byKey: [String: HomeIndexEntry] = [:]
        for entry in homeIndex?.books ?? [] {
            let key = entry.bookKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = entry.relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty && path.isEmpty { continue }
            if !path.isEmpty { byPath[SMBClient.normalizedPath(path)] = entry }
            if !key.isEmpty { byKey[key] = entry }
        }
        #if DEBUG
        if perfMark > 0 {
            NSLog("[PERF]   index build %.1fms entries=%d", (CFAbsoluteTimeGetCurrent() - perfMark) * 1000, homeIndex?.books.count ?? 0)
            perfMark = CFAbsoluteTimeGetCurrent()
        }
        #endif

        let classified = serverBooks.map { book -> Classified in
            let path = book.remotePath
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : SMBClient.normalizedPath($0) }
            let entry = path.flatMap { normalized in
                byPath[normalized] ?? byKey[SidecarStore.bookKey(forRelativePath: normalized)]
            }
            if let entry {
                let progress = entry.progress.isFinite ? min(max(entry.progress, 0), 1) : 0
                let entryOpenedAt = HomeTimestampParser.date(from: entry.lastOpened)
                // 100% 即已读完（用户口径）：真实书库 280 本里有 186 本
                // progress=1.0 / isFinished=false，186/186 的 pageCount 都是 0，
                // 且生产代码没有任何回写 pageCount 的路径——pageCount 不能当门槛。
                // 唯一排除的是「0 页且从未打开」：连 lastOpened 都没有的 100% 没有任何
                // 打开证据，仍按 isFinished 判定，绝不把占位数据归一成已读完。
                let entryFinished = Self.normalizedFinished(
                    isFinished: entry.isFinished,
                    progress: progress,
                    pageCount: book.pageCount,
                    lastOpened: entryOpenedAt
                )
                // 与 `applyHomeIndex` 的 `keepsLocalResumeState` 完全同一口径：本机
                // 正在重新阅读（未读完、0 < progress < 1，且最后一次打开不早于条目）
                // 时，远端更早的 100% 条目不能把首页分区打回「已读完」。真实数据
                // `社会的麦当劳化…pdf` 本机 20%、条目 100%，旧实现首页显示已读完
                // 而书库卡片仍是 20%，两处矛盾（复审 §5.3）。
                var effectiveEntry = entry
                effectiveEntry.isFinished = entryFinished
                let keepsLocal = LibraryStore.keepsLocalResumeState(local: book, entry: effectiveEntry)
                return Classified(
                    book: book,
                    progress: keepsLocal
                        ? (book.progress.isFinite ? min(max(book.progress, 0), 1) : progress)
                        : progress,
                    isFinished: entryFinished && !keepsLocal,
                    // 条目 lastOpened 为空（旧记录）时退回本机打开时间：与
                    // `applyHomeIndex` 的回退口径一致，否则首页排序会丢这本书。
                    openedAt: entryOpenedAt ?? book.lastOpened,
                    stateAt: HomeTimestampParser.date(from: entry.updatedAt)
                )
            }
            // 记录文件缺失（首次启动 / 离线且还没有镜像）：用书架快照回退，
            // 绝不因为记录文件缺失就假装没书。
            if homeIndex == nil {
                let progress = book.progress.isFinite ? min(max(book.progress, 0), 1) : 0
                let stateAt = finishedStateAt(book.id) ?? (book.isFinished ? book.lastOpened : nil)
                return Classified(
                    book: book,
                    progress: progress,
                    isFinished: Self.normalizedFinished(
                        isFinished: book.isFinished,
                        progress: progress,
                        pageCount: book.pageCount,
                        lastOpened: book.lastOpened
                    ),
                    openedAt: book.lastOpened,
                    stateAt: stateAt
                )
            }
            // 记录存在但这本书没有条目：从未打开过，留在「待读」。
            return Classified(book: book, progress: 0, isFinished: false, openedAt: nil, stateAt: nil)
        }

        #if DEBUG
        if perfMark > 0 {
            NSLog("[PERF]   classify %.1fms books=%d", (CFAbsoluteTimeGetCurrent() - perfMark) * 1000, serverBooks.count)
            perfMark = CFAbsoluteTimeGetCurrent()
        }
        #endif

        let continueReading = classified
            .filter { $0.progress > 0 && !$0.isFinished }
            .sorted { lhs, rhs in
                let l = LibraryStore.finiteTimestamp(lhs.openedAt)
                let r = LibraryStore.finiteTimestamp(rhs.openedAt)
                if l != r { return l > r }
                return lhs.book.id.uuidString < rhs.book.id.uuidString
            }
        let wantToRead = classified.filter { $0.progress <= 0 && !$0.isFinished }
        let finished = classified
            .filter(\.isFinished)
            .sorted { lhs, rhs in
                let l = LibraryStore.finiteTimestamp(lhs.stateAt)
                let r = LibraryStore.finiteTimestamp(rhs.stateAt)
                if l != r { return l > r }
                let lo = LibraryStore.finiteTimestamp(lhs.openedAt)
                let ro = LibraryStore.finiteTimestamp(rhs.openedAt)
                if lo != ro { return lo > ro }
                return lhs.book.id.uuidString < rhs.book.id.uuidString
            }

        return HomeShelfSections(
            continueReading: continueReading.map(\.book),
            wantToRead: wantToRead.map(\.book),
            finished: finished.map(\.book),
            local: localBooks
        )
    }

    /// 「100% 是否按已读完归类」的唯一口径。
    ///
    /// 用户要的语义就是「读到 100% = 已读完」，而且阅读器到 100% 本来就会自动完成；
    /// 真实书库 186 本 `progress=1.0 && isFinished=false` 全部 `pageCount=0`，把
    /// pageCount 当门槛等于这 186 本一本都修不到。只排除「0 页且从未打开」
    /// （`pageCount == 0 && lastOpened == nil`）的纯占位数据。
    static func normalizedFinished(
        isFinished: Bool,
        progress: Double,
        pageCount: Int,
        lastOpened: Date?
    ) -> Bool {
        if isFinished { return true }
        guard progress.isFinite, progress >= 1 else { return false }
        return pageCount > 0 || lastOpened != nil
    }

    private struct Classified {
        let book: Book
        let progress: Double
        let isFinished: Bool
        let openedAt: Date?
        let stateAt: Date?
    }
}

/// 「服务器这次一本都没列出来」的采纳策略。
///
/// SMB 在共享正在重挂、权限抖动、选到同名空目录时会**成功**返回 0 条书。一次就采纳
/// 等于把整库从书架和首页上一起抹掉（书还在记录里，但用户看到的是「书全没了」，
/// 甚至可能被吓到重新导入 / 删服务器）。这里要求连续两次空列表才采纳：第一次保留
/// 上一次的书架快照并提示，第二次说明确实没书了，照实清空。
struct RemoteShelfEmptyListingGuard: Equatable {
    /// 连续「成功但 0 本」的次数。
    private(set) var emptyStreak = 0

    mutating func reset() {
        emptyStreak = 0
    }

    /// - Parameters:
    ///   - previousCount: 这次刷新前当前服务器书架里的书数
    ///   - newCount: 这次列出来的书数
    /// - Returns: 是否采纳这次结果（false = 保留旧书架、不删书）
    mutating func shouldAdopt(previousCount: Int, newCount: Int) -> Bool {
        guard newCount == 0 else {
            emptyStreak = 0
            return true
        }
        // 书架本来就是空的：没有可保护的内容，也没有「书消失」的观感。
        guard previousCount > 0 else { return true }
        emptyStreak += 1
        return emptyStreak > 1
    }
}

/// 首页记录发布序号守卫。
///
/// `publishLocalHomeIndexChange` / `syncHomeIndex` / 离线重算都是异步的：
/// 后台合并（850ms 级）与 SMB 往返让「完成顺序」与「发起顺序」无关。没有序号时，
/// 先发起、后完成的慢任务会用旧 base 的结果覆盖掉更新的 snapshot，首页进度短暂回退。
/// 规则：任务在**开始**时领号，只有号比已发布的更大才允许落地。
struct PublishSequenceGuard {
    private(set) var issued = 0
    private(set) var accepted = 0

    /// 领一张新号（必须在异步工作开始前调用）。
    mutating func issue() -> Int {
        issued += 1
        return issued
    }

    /// 落地校验：只有「比已发布更新」的号才接受，否则丢弃这份结果。
    mutating func accept(_ ticket: Int) -> Bool {
        guard ticket > accepted else { return false }
        accepted = ticket
        return true
    }
}

/// Owns the local library. No network, no store: books come from the _bookself
/// folder (Documents/Books) and metadata lives in Documents/library.json.
@MainActor
final class LibraryStore: ObservableObject {
    /// 每次 `books` 内容变化（含外部赋值、下标改写）都会自增。
    /// 首页分区缓存用它判断「书架有没有变」，避免每次 body 都重算整库。
    private var booksRevision = 0
    @Published var books: [Book] = [] {
        willSet { booksRevision &+= 1 }
    }
    @Published var sortOrder: SortOrder = .recentlyRead
    @Published var remoteState: RemoteLoadState = .idle
    /// 当前激活服务器的首页记录（服务器 `home.json` 的离线镜像 + 本机书架快照合并）。
    /// 首页三个服务器分区只从这里派生；切换激活服务器后整组替换。
    private var homeIndexRevision = 0
    @Published private(set) var homeIndex: HomeIndex? {
        willSet { homeIndexRevision &+= 1 }
    }
    /// 首页记录是否已就绪（本地同步读取，主要供「加载中」判据，避免假空态）。
    @Published private(set) var homeIndexReady = false
    /// `homeIndex` 属于哪台服务器：切换后旧记录绝不允许串到新服务器的书架。
    private var homeIndexIdentity = ""
    /// 首页记录的发布序号守卫：异步结果按「发起顺序」接受，慢任务不能盖掉新 snapshot。
    private var homeIndexPublish = PublishSequenceGuard()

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

    private var batchUpdateDepth = 0
    private var batchSavePending = false
    let fileURL: URL
    private let defaults: UserDefaults
    /// 上次成功列出的服务器文件夹路径，用来判断「0 本书」到底是新文件夹配错还是真的清空了。
    private let lastFolderPathKey = "bookself.lastRemoteFolderPath"
    private let lastEndpointKey = "bookself.lastRemoteEndpoint"
    /// 最后一次成功列出时记录的服务端身份。旧版本没有这个 key，回退到
    /// folder/endpoint 比对；有它才能在一次刷新换成别的服务器后，仍把
    /// 无身份的 legacy 书正确归还给原来那台。
    private let lastIdentityKey = "bookself.lastRemoteIdentity"
    /// 取消已读完时把 <1 的新进度写回阅读记录。`nil` = 走真实记录后端；
    /// 单测注入假实现，避免写宿主 App 的 `Documents/Records`。
    var cancelRecordWriter: ((Book, Double, Int?) -> Void)?

    private func remoteEndpoint(_ settings: ServerSettings) -> String {
        settings.serverURLText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 这台配置是不是「最后一次成功列出服务器文件夹」的那台。
    /// 优先按持久化的 lastRemoteIdentity 判断；旧版本没有该 key 时回退到
    /// host/share + folder 比对。
    private func isRememberedListing(_ settings: ServerSettings) -> Bool {
        if let remembered = rememberedListingIdentity(),
           remembered == ReaderSyncCoordinator.identity(for: settings) {
            return true
        }
        return defaults.string(forKey: lastFolderPathKey) == SMBClient.normalizedPath(settings.folderPath)
            && defaults.string(forKey: lastEndpointKey) == remoteEndpoint(settings)
    }

    /// 上次成功列出的服务器身份。优先读新 key；老安装按 endpoint + folder
    /// 重建（`smb://host:port/share` 是记录 endpoint 的格式）。
    private func rememberedListingIdentity() -> String? {
        if let stored = defaults.string(forKey: lastIdentityKey), !stored.isEmpty {
            return stored
        }
        guard let folder = defaults.string(forKey: lastFolderPathKey),
              let endpoint = defaults.string(forKey: lastEndpointKey),
              let components = URLComponents(string: endpoint),
              let host = components.host, !host.isEmpty else { return nil }
        let share = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !share.isEmpty else { return nil }
        let port = components.port ?? 445
        return "smb://\(host.lowercased()):\(port)/\(share)\(SMBClient.normalizedPath(folder))"
    }

    func serverBooks(for settings: ServerSettings) -> [Book] {
        guard settings.isConfigured else { return [] }
        // 每台服务器（host/port/share/folder）一组：切换 profile 只换当前这组，
        // 其它服务器的书仍留在 library.json 里，离线也能立刻切回去。
        let identity = ReaderSyncCoordinator.identity(for: settings)
        let adoptsLegacy = isRememberedListing(settings)
        return books.filter { book in
            guard book.originResolved == .server else { return false }
            guard let bookIdentity = book.remoteShelfIdentity else {
                // 无身份的 legacy 书：仅当这台配置就是上次列出的那台时才算它的。
                return adoptsLegacy
            }
            return bookIdentity == identity
        }
    }

    /// 同一时刻只允许一次远程刷新，两次 list 交叉返回会互相覆盖 books。
    private var isRefreshing = false
    private var pendingRefresh = false
    /// 被挡下的那次刷新是不是用户操作（决定重跑走哪条准入路径，见 `RefreshIntent`）。
    /// 超过这个大小就把冷启动解码挪到后台（512 KB 的 library.json 约合 600 本书）。
    nonisolated static let asyncLoadThreshold = 512 * 1024
    /// 后台加载窗口：界面据此显示占位，`save()` 据此拒绝落盘。
    @Published private(set) var isLoadingLibrary = false
    private var pendingRefreshUserInitiated = false
    /// 封面提取任务（一次只跑一条，避免重复读同一个 EPUB）。
    private var coverTask: Task<Void, Never>?
    /// 导入后的封面提取串行队列：批量导入多本书时按顺序逐本提取并合并落盘，
    /// 避免并发渲染封面与反复整库 encode 在主线程与排序/菜单交互竞争。
    private var pendingImportCoverIDs: [UUID] = []
    private var importCoverTask: Task<Void, Never>?
    /// 「服务器成功返回 0 本书」的连续次数（见 `RemoteShelfEmptyListingGuard`）。
    private var emptyListingGuard = RemoteShelfEmptyListingGuard()
    /// 上面那个计数属于哪台服务器：换服务器就重新计。
    private var emptyListingGuardIdentity = ""
    /// 服务器书封面 / 作者补全任务 + 本次运行已试过的书（失败的不反复重试）。
    private var serverCoverTask: Task<Void, Never>?
    private var attemptedCoverIDs: Set<UUID> = []
    private var attemptedMetadataIDs: Set<UUID> = []
    private var attemptedCoverIdentity = ""
    /// 首页记录同步的防抖任务（阅读器每翻页都会 markOpened，不能每次都写 SMB）。
    private var homeSyncTask: Task<Void, Never>?

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = docs.appendingPathComponent("library.json")
        defaults = .standard
        load()
        let settings = ServerSettingsStore.shared.settings
        if settings.isConfigured, defaults.string(forKey: lastEndpointKey) == nil,
           defaults.string(forKey: lastFolderPathKey) == settings.folderPath {
            defaults.set(remoteEndpoint(settings), forKey: lastEndpointKey)
        }
        adoptLegacyServerIdentity()
        migrateLegacyServerAuthors()
        applyOfflineHomeIndex()
        ensureCovers()
        // 上次「服务器配置缺失」路径取消已读完写出的记录可能还留在本机 pending：
        // 启动先补写，取消才是持久事实（P1-1）。隔离 init 不触发，测试零副作用。
        Task { @MainActor in
            _ = await Self.replayLocalFallbackCancelPendings()
        }
    }

    /// 测试专用隔离初始化：书库落到独立临时文件、完成状态时间戳落到独立
    /// UserDefaults suite，并跳过启动期的服务器 / 封面副作用。测试绝不能再用
    /// `init()` 读写宿主 App 的 `Documents/library.json`（会整库覆盖成夹具）。
    init(isolatedFileURL: URL, defaults: UserDefaults) {
        self.fileURL = isolatedFileURL
        self.defaults = defaults
        load()
    }

    /// 升级到多服务器前写入的书没有 `remoteShelfIdentity`。归属只在「它确实是
    /// 上次成功列出的那组」时确定：当前配置就是那台，或上次成功列出的身份
    /// 仍可从持久化记录重建。避免把别的服务器误认成这台。
    private func adoptLegacyServerIdentity() {
        let settings = ServerSettingsStore.shared.settings
        let target: String?
        if settings.isConfigured, isRememberedListing(settings) {
            target = ReaderSyncCoordinator.identity(for: settings)
        } else {
            target = rememberedListingIdentity()
        }
        guard let target, !target.isEmpty else { return }
        var changed = false
        for index in books.indices where books[index].originResolved == .server {
            if books[index].remoteShelfIdentity == nil {
                books[index].remoteShelfIdentity = target
                changed = true
            }
        }
        if changed { save() }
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

    /// 首页四分区的唯一数据源：三个服务器分区由「当前激活服务器的 home.json」派生，
    /// 本机书固定单独一个「本机」分区；切服务器只换服务器分区。
    /// 读取 `homeIndex` / `books`（都是 @Published），任一变化都会触发界面刷新。
    ///
    /// 缓存：SwiftUI 一次 body 里会多次读取这个属性（空态判断 + 每个分区 + 每个货架），
    /// 整库派生一次约几十毫秒；书架/记录/完成状态没变时直接复用上一次结果，
    /// 让 body 的 N 次读取只付一次计算成本。
    private var cachedHomeSections: HomeShelfSections?
    private var cachedHomeSectionsKey: HomeSectionsCacheKey?

    private struct HomeSectionsCacheKey: Equatable {
        let booksRevision: Int
        let homeIndexRevision: Int
        let identity: String
        let finishedRevision: Int
    }

    var homeSections: HomeShelfSections {
        let settings = ServerSettingsStore.shared.settings
        let identity = ReaderSyncCoordinator.identity(for: settings)
        let key = HomeSectionsCacheKey(
            booksRevision: booksRevision,
            homeIndexRevision: homeIndexRevision,
            identity: identity,
            finishedRevision: finishedRevision
        )
        if let cachedHomeSections, cachedHomeSectionsKey == key {
            return cachedHomeSections
        }
        // 记录缺失 / 还没读到这一台的记录：传 nil，让派生退回书架快照，绝不假空态。
        let index = homeIndexIdentity == identity ? homeIndex : nil
        let sections = homeSections(for: settings, homeIndex: index)
        cachedHomeSections = sections
        cachedHomeSectionsKey = key
        return sections
    }

    /// 按指定服务器派生首页分区（纯计算，不读写任何存储；单测用它模拟切换服务器）。
    func homeSections(for settings: ServerSettings, homeIndex: HomeIndex?) -> HomeShelfSections {
        HomeShelfSections.from(
            serverBooks: serverBooks(for: settings),
            homeIndex: settings.isConfigured ? homeIndex : nil,
            localBooks: localBooks,
            finishedStateAt: { [weak self] id in self?.finishedStateDate(id) }
        )
    }

    /// 按 `Book.id` 去重（保留首次出现顺序），防止重复 ID 进入 `LazyVGrid` / `ForEach` 触发布局断言崩溃。
    nonisolated static func deduplicatedByID(_ list: [Book]) -> [Book] {
        guard list.count > 1 else { return list }
        var seen = Set<UUID>()
        seen.reserveCapacity(list.count)
        return list.filter { seen.insert($0.id).inserted }
    }

    /// 将可能为 `nil` 或非有限（`NaN` / `±inf`）的 `Date` 归一化为有限时间戳，
    /// 保证所有按日期排序的比较器严格满足 Strict Weak Ordering，不会因 `NaN` 违反排序前提而崩溃。
    nonisolated static func finiteTimestamp(_ date: Date?) -> Double {
        guard let date else { return -Double.greatestFiniteMagnitude }
        let value = date.timeIntervalSinceReferenceDate
        return value.isFinite ? value : -Double.greatestFiniteMagnitude
    }

    func sorted(_ list: [Book]) -> [Book] {
        let unique = Self.deduplicatedByID(list)
        switch sortOrder {
        case .recentlyRead:
            return unique.sorted(by: Self.mostRecentlyOpenedFirst)
        case .title:
            return unique.sorted { lhs, rhs in
                let result = lhs.title.localizedStandardCompare(rhs.title)
                if result == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
                return result == .orderedAscending
            }
        case .author:
            return unique.sorted { lhs, rhs in
                let result = lhs.author.localizedStandardCompare(rhs.author)
                if result == .orderedSame {
                    let titleResult = lhs.title.localizedStandardCompare(rhs.title)
                    if titleResult == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
                    return titleResult == .orderedAscending
                }
                return result == .orderedAscending
            }
        case .dateAdded:
            return unique.sorted { lhs, rhs in
                let l = Self.finiteTimestamp(lhs.dateAdded)
                let r = Self.finiteTimestamp(rhs.dateAdded)
                if l != r { return l > r }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    /// 严格弱序：时间戳归一化并去 `NaN`，相同时用 id 兜底，否则 Swift 的 sort 不保证稳定，
    /// 同一批书在两次刷新后顺序会跳变。
    private static func mostRecentlyOpenedFirst(_ lhs: Book, _ rhs: Book) -> Bool {
        let l = Self.finiteTimestamp(lhs.lastOpened)
        let r = Self.finiteTimestamp(rhs.lastOpened)
        if l != r { return l > r }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    // MARK: Mutations

    func update(_ book: Book) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[idx] = book
        save()
    }

    /// 批量写回：`update` 期间只标脏，出批后一次 encode 落盘。
    ///
    /// 全量同步 `pullRecords` 会逐本 apply（274 本 × 整库 JSON encode 12–13ms ≈
    /// 数秒主线程工作、连续掉帧）。批量后整库只 encode 一次；内存里的 `books`
    /// 仍在每本更新后立刻发布，卡片进度照旧即时可见。
    func beginBatchUpdate() {
        batchUpdateDepth += 1
    }

    /// 结束一批：只有最后一个出批者真正落盘。调用方必须成对调用（`defer`）。
    func endBatchUpdate() {
        guard batchUpdateDepth > 0 else { return }
        batchUpdateDepth -= 1
        if batchUpdateDepth == 0, batchSavePending {
            batchSavePending = false
            save()
        }
    }

    /// 打开书 / 阅读页写进度。
    ///
    /// - Parameters:
    ///   - progress: 新的阅读进度（0…1）；nil = 只刷新「最近打开」。
    ///   - resumeIfFinished: 这次写入是否来自用户真实阅读（翻页 / 拖进度条）。
    ///     为 true 且新进度 < 1 时，一本「已读完」的书会自动回到未读完：
    ///     `isFinished = false`、`progressBeforeFinish = nil`，书库 / 详情页
    ///     立即显示新百分比，home.json 也按未读完写回服务器。
    ///     程序化落页（恢复位置 / 重排）必须传 false：打开书本身不是重新阅读。
    func markOpened(_ book: Book, progress: Double? = nil, resumeIfFinished: Bool = true) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[idx].lastOpened = Date()
        var clearedFinished = false
        if let progress, progress.isFinite {
            let clamped = min(max(progress, 0), 1)
            books[idx].progress = clamped
            if resumeIfFinished, books[idx].isFinished, clamped < 1 {
                // 重新阅读已读完的书：翻页即取消已读完。完成前快照只服务于
                // 「取消已读完」按钮，这里已经用新进度接续阅读，必须清掉，
                // 否则下一次取消会跳回标记完成前的旧位置。
                books[idx].isFinished = false
                books[idx].progressBeforeFinish = nil
                // 与 toggleFinished 的取消分支同一口径：完成状态时间戳只在
                // 状态真正变化时更新，普通翻页不碰它。
                setFinishedStateDate(books[idx].id, Date())
                clearedFinished = true
            }
        }
        save()
        if books[idx].originResolved == .server {
            // 首页分区由 home.json 派生：先把本机书架快照并进记录并发布，
            // 点击「继续阅读 / 标记已读完」立刻生效，不等防抖 + SMB 往返。
            // 合并在后台队列执行（实测 850ms），主线程不阻塞。
            Task { [weak self] in await self?.publishLocalHomeIndexChange() }
            // 取消已读完要尽快写回 home.json（isFinished=false），和标记完成一样
            // 不走 3 秒翻页防抖；普通翻页仍合并成一次写入。
            scheduleHomeSync(delay: clearedFinished ? 0 : 3)
        }
    }

    /// 把一条阅读记录里的位置写回书架（进度 + 页码），卡片 / 详情页立即刷新。
    ///
    /// 典型漂移：服务器记录已到 66%，本机 `library.json` 还停在 2%——旧版本
    /// 打开书时只按（尚未就绪的）章节级 locator 落到章首，没把服务器标量回写。
    /// 打开书（`touchLastOpened = true`）与拉取记录（`false`）都走这里。
    /// 空记录（progress <= 0 且没有页码）不是权威：调用方不要拿 0 覆盖本机进度。
    ///
    /// `recordUpdatedAt` 是记录自己的写入时间，`recordFinishedAt` 是记录里的完成
    /// 状态**事件**时间（`BookRecord.finishedChangedAt`）。取消已读完会把 <1 的
    /// 新进度写回记录，并让 `finishedStateDate` 记下真实取消时间；一条写在取消之前
    /// 的 100% 记录（本机待重试旧副本 / 另一台设备还没拉到取消）晚到时不能把状态
    /// 翻回已读完，否则用户取消 → 重开 → 又变已读完。决胜用事件时间（缺失才退回
    /// `recordUpdatedAt`）：`updatedAt` 是队列写入 / 推送时刻，延迟推送的 1.0 记录
    /// 会拿到晚于取消的写入时间，用它就等于允许旧完成反杀新取消（P1-2）。
    /// 完成状态时间也不能用同步时刻 `Date()` 伪造，否则旧记录会盖掉另一台设备
    /// 更晚的取消。
    ///
    /// 返回是否真的发生改动（无改动时不落盘、不触发首页同步）。
    @discardableResult
    func applyReadingRecord(
        bookID: UUID,
        progress: Double,
        page: Int?,
        touchLastOpened: Bool = false,
        recordUpdatedAt: Date? = nil,
        recordFinishedAt: Date? = nil,
        recordCancelled: Bool = false
    ) -> Bool {
        guard let idx = books.firstIndex(where: { $0.id == bookID }),
              progress.isFinite else { return false }
        let clamped = min(max(progress, 0), 1)
        let previousProgress = books[idx].progress
        var changed = false

        // 完成状态的事件时间：记录自己的 `finishedChangedAt`（用户真正到达末页 / 取消的
        // 时刻）优先。旧记录没有该字段时**不能**把写入时间 `updatedAt` 当成完成事件：
        // `updatedAt` 是队列写入 / 推送时刻，延迟推送的旧 1.0 会拿到晚于取消的写入时间，
        // 用它等于允许「旧完成反杀新取消」（复审 P1-2 / §2.3）。缺事件时间的 1.0
        // 在本机有取消状态时一律按陈旧丢弃；旧客户端更晚的真实完成要等一条带
        // `finishedChangedAt` 的新记录才生效（已知且有意接受的取舍）。
        let knownStateAt = finishedStateDate(bookID)
        let stateEventAt = recordFinishedAt ?? recordUpdatedAt

        // ── 取消事实（复审 4 P0-2）───────────────────────────────────────────
        // 记录拉取（`RecordSyncUI.apply`）是卡片状态的独立、更频繁通道：A 设备
        // 取消 → 服务器出现 0 进度取消记录 → B 拉到后进度变 0，徽标却仍亮着，
        // 直到 home.json 的取消条目才翻。这里只认记录**明确携带**的取消事实，
        // 绝不把「没有取消标记的 0 进度记录」当成未读完（历史空毒记录不能误翻）。
        //
        // 陈旧保护：取消事件不晚于本机已知的完成状态时间 → 这条是迟到 / 旧的
        // 取消（本机或另一台设备后来真的读完了），不写进度、不改状态，避免
        // 旧取消清掉更晚的真实完成。取消事件时间缺失时无法证明更新，按陈旧处理；
        // 本机从无完成状态记录（全新设备）则直接采纳。
        if recordCancelled {
            let staleCancel: Bool
            if let knownStateAt {
                // P2-A（取消同秒必输）：侧车 / home 的时间戳只有整秒，这里原先用严格
                // `>` —— 「同一秒内先记录下完成、随后的取消」会被服务器侧的整秒时间
                // 判成「不更新」而静默输掉。取消侧按**整秒不早于即赢**：
                // 「同秒」这一侧只有取消结果（幂等，重复到达写回同一事实，不会来回
                // 翻），完成侧仍然要求严格更晚（见下方 staleHundredRecord 与
                // SidecarStore.finishBeatsCancel），所以不能简单把 `>` 改成 `>=`。
                staleCancel = stateEventAt.map {
                    !SidecarStore.cancelNotStale($0, knownStateAt: knownStateAt)
                } ?? true
            } else {
                staleCancel = false
            }
            if staleCancel {
                // 与旧 100% 同一条出路：只刷新最近打开，进度 / 完成状态一律不动。
                if touchLastOpened {
                    books[idx].lastOpened = Date()
                    changed = true
                }
                guard changed else { return false }
                save()
                if books[idx].originResolved == .server {
                    Task { [weak self] in await self?.publishLocalHomeIndexChange() }
                    scheduleHomeSync()
                }
                return true
            }
            if books[idx].isFinished {
                books[idx].isFinished = false
                changed = true
            }
            if books[idx].progressBeforeFinish != nil {
                books[idx].progressBeforeFinish = nil
                changed = true
            }
            // 取消成为持久事实：用取消**事件**时间记录状态时间，绝不用同步时刻
            // Date() 伪造，否则另一台设备更晚的取消会被这条旧记录盖掉。
            // 只在取消事件**严格更晚**（整秒）时推进：同一事件重复到达（侧车整秒
            // 时间与本机亚秒时间同秒不等）不能把状态时间往回挪，那只会削弱后面
            // 旧 100% 记录的陈旧判定。
            if let stateEventAt,
               knownStateAt.map({
                   SidecarStore.stateEventOrder(stateEventAt, versus: $0) == .later
               }) ?? true {
                setFinishedStateDate(bookID, stateEventAt)
                changed = true
            }
        }

        // 旧 100% 记录晚到：只要本机已经有一次取消/完成状态修改（甚至可能正是
        // 刚刚的取消），而这条记录不能证明完成事件更晚，就不采纳它的进度与完成状态。
        var staleHundredRecord = false
        if clamped >= 1, !recordCancelled, !books[idx].isFinished, let knownStateAt {
            if let recordFinishedAt {
                // 完成侧必须**严格更晚**（整秒）才能推翻本机更晚的取消/状态：同秒并列
                // 判陈旧，取消赢（P2-A）。这也是「不能把 `>` 全改 `>=`」的另一半——
                // 同一份 1.0 每轮拉取都重新到达，等号成立就会无限反杀取消。
                staleHundredRecord = !SidecarStore.finishBeatsCancel(
                    recordFinishedAt, cancelAt: knownStateAt
                )
            } else {
                // 老侧车 / PDF 记录没有完成事件时间：兼容兜底是比较「取消时刻」与
                // 记录写入时间——取消晚于记录写入（记录写在取消前）必定陈旧。
                // 但写入时间晚于取消也不能算新完成：同步队列 / 延迟推送会把它改写成
                // 取消之后的时刻，旧 100% 仍然会反杀（复审 §2.3）。所以一律 stale。
                staleHundredRecord = true
            }
        }
        if staleHundredRecord {
            // 打开书仍然要刷新「最近打开」，但旧 100% 的进度 / 页码一律不写。
            if touchLastOpened {
                books[idx].lastOpened = Date()
                changed = true
            }
            guard changed else { return false }
            save()
            if books[idx].originResolved == .server {
                Task { [weak self] in await self?.publishLocalHomeIndexChange() }
                scheduleHomeSync()
            }
            return true
        }

        // ── 已读完 + 非取消的 <1 记录：进度闪回（P1-7）────────────────────────
        // 本机已「已读完」时，一条 <1 的非取消记录只可能是别处写下的**旧阅读位置**
        // （另一台设备改了记录、Footnote 迁移刷新了 mtime，都会让记录晚于本机的
        // 完成事件到达）。直接写回就得到「50% + 已读完」的自相矛盾卡片，之后点
        // 「取消已读完」的恢复落点也基于这个错进度。
        // 完成状态只能由**取消事实**（recordCancelled）或 home 条目翻掉：没有
        // 取消标记的 0 / 50% 记录不得翻徽标（`testPulledZeroProgressWithoutCancel
        // DoesNotClearFinished`），所以这里既不写进度也不写页码，只允许刷新「最近打开」。
        if books[idx].isFinished, clamped < 1, !recordCancelled {
            if touchLastOpened {
                books[idx].lastOpened = Date()
                changed = true
            }
            guard changed else { return false }
            save()
            if books[idx].originResolved == .server {
                Task { [weak self] in await self?.publishLocalHomeIndexChange() }
                scheduleHomeSync()
            }
            return true
        }

        if abs(books[idx].progress - clamped) > 0.0001 {
            books[idx].progress = clamped
            changed = true
            // 侧车阅读记录是卡片进度的权威通道：若内存中的 homeIndex 仍保留着
            // 同路径旧条目（例如 99%），同步改写其 progress，避免 publishLocalHomeIndexChange
            // 在 base 含其他书时走 HomeIndex.combine 的「同时间取高进度」把 99% 复活。
            if books[idx].originResolved == .server,
               let path = books[idx].remotePath,
               homeIndexIdentity == books[idx].remoteShelfIdentity,
               var index = homeIndex {
                let key = SidecarStore.bookKey(forRelativePath: path)
                var indexChanged = false
                for i in index.books.indices where index.books[i].relativePath == path || index.books[i].bookKey == key {
                    if abs(index.books[i].progress - clamped) > 0.0001 {
                        index.books[i].progress = clamped
                        indexChanged = true
                    }
                }
                if indexChanged {
                    homeIndex = index
                }
            }
        }
        if let page, page > 0, books[idx].currentPage != page {
            books[idx].currentPage = page
            changed = true
        }
        // 记录说读到 100%：按 App 的不变量（读到末页即完成）补上已读完。
        // 拉取/合并记录是卡片进度最常见的来源；旧数据里记录的 progress=1.0
        // 没有对应的 home isFinished，卡片就会停在「100%」而不是「已读完」。
        //
        // 归一口径：progress >= 1 一律已读完（186 本真实用户书 pageCount 全是 0，
        // 不能拿 pageCount 当门槛）。与 home 条目不同，这条**记录本身**就是打开 /
        // 阅读的证据（不存在「从未打开却有书」的侧车记录），无需再要求 lastOpened。
        // 只要求一条记录事件时间：完成状态需要时间戳，也必须能和取消时间比较。
        let finishStateAt = recordFinishedAt ?? recordUpdatedAt
        if clamped >= 1, !recordCancelled, !books[idx].isFinished, let finishStateAt {
            if previousProgress.isFinite, previousProgress > 0, previousProgress < 1 {
                books[idx].progressBeforeFinish = previousProgress
            }
            books[idx].isFinished = true
            books[idx].progress = 1
            // 完成状态时间用记录自己的**事件**时间，绝不用同步时刻 Date() 伪造，
            // 也不用队列写入时间；否则另一台设备更晚的取消会被旧记录盖掉。
            setFinishedStateDate(bookID, finishStateAt)
            changed = true
        }
        if touchLastOpened {
            // 打开书必须刷新「最近打开」，否则首页/书库排序停在旧时间。
            books[idx].lastOpened = Date()
            changed = true
        }
        guard changed else { return false }
        save()
        if books[idx].originResolved == .server {
            // 与 markOpened 同一路径：先发布本机首页镜像，再按防抖写 home.json。
            Task { [weak self] in await self?.publishLocalHomeIndexChange() }
            scheduleHomeSync()
        }
        return true
    }

    /// 设置里切换当前服务器后调用：清掉上一台的加载状态、重算首页、按需补封面。
    /// 书本身不删——每台服务器的书架都留在 library.json，离线切换也能显示。
    func activeServerChanged() {
        remoteState = .idle
        // 切回「上次成功列出」的那台时，把无身份旧书补上身份，
        // 否则它们会以 legacy 状态一直隐藏。
        adoptLegacyServerIdentity()
        books = books
        applyOfflineHomeIndex()
        ensureCovers()
        scheduleHomeSync()
        Task { [weak self] in await self?.publishLocalHomeIndexChange() }
    }


    func toggleFinished(_ book: Book) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        var cancelledProgress: Double?
        if books[idx].isFinished {
            books[idx].isFinished = false
            // 恢复标记已读完之前的进度。1.0 不是有效的可恢复位置
            // （在末页自动完成时快照就是 1.0，旧数据没有快照时也常见 1.0），
            // 恢复它等于取消后仍显示 100%；按既有口径退回真实进度或从头开始。
            books[idx].progress = Self.restoredProgress(
                snapshot: books[idx].progressBeforeFinish,
                fallback: books[idx].progress
            )
            books[idx].progressBeforeFinish = nil
            cancelledProgress = books[idx].progress
            books[idx].currentPage = Self.recordPage(for: books[idx]) ?? 0
        } else {
            // 1.0 不存快照：末页自动完成时 progress 已经是 1.0，存下来既不能
            // 作为重读落点（resumeProgressAfterFinish 视 1.0 为无效），
            // 又会在取消已读完时把卡片恢复成 100%。
            books[idx].progressBeforeFinish =
                books[idx].progress.isFinite && books[idx].progress < 1
                    ? books[idx].progress : nil
            books[idx].isFinished = true
            books[idx].progress = 1
        }
        // 记录「已读完状态」的修改时间：home.json 的 updatedAt 用它，而不是
        // lastOpened。这样普通翻页不会把完成状态的时间戳顶新，另一台设备更晚
        // 的完成/取消状态不会被普通阅读冲掉。
        let stateChangeAt = Date()
        setFinishedStateDate(books[idx].id, stateChangeAt)
        let isServer = books[idx].originResolved == .server
        save()
        // 取消必须成为记录的持久事实：只改 library.json 的话，记录里残留的
        // progress=1.0 会在打开书 / 记录同步时被 applyReadingRecord 重新应用成
        // 已读完（P0-1）。写入排在本机状态落盘之后。
        if let cancelledProgress {
            persistCanceledProgressToRecord(
                books[idx], progress: cancelledProgress, canceledAt: stateChangeAt
            )
        }
        // 服务器书：用户按下按钮后立刻写 home.json（不走 3 秒翻页防抖），
        // 让另一台设备尽快看到完成状态；本机书状态仍只留本机。
        if isServer {
            // 首页「已读完 / 继续阅读」由 home.json 派生：先本地合并一次，点击即生效。
            Task { [weak self] in await self?.publishLocalHomeIndexChange() }
            scheduleHomeSync(delay: 0)
        }
    }

    /// 幂等地标记「已读完」：进度到 100% 自动完成与详情页尾程 CTA 都走这里。
    ///
    /// 已经读完时直接返回，既不会把上一次的 `progressBeforeFinish` 改成 1.0，
    /// 也不会重复写盘 / 触发首页同步。未读完时与 `toggleFinished` 的完成分支
    /// 完全一致：先记下完成前进度，再把进度记为 100% 并打完成时间戳。
    ///
    /// - Parameter previousProgress: 末页自动完成前「上一页」的真实进度。
    ///   `persistPageProgress` 会先写 1.0 再调用本方法，若不显式传入，快照会
    ///   因为当前进度已是 1.0 而丢失，取消已读完只能回到 0（重开落回第一页）。
    func markFinished(_ book: Book, previousProgress: Double? = nil) {
        guard let idx = books.firstIndex(where: { $0.id == book.id }) else { return }
        guard !books[idx].isFinished else { return }
        let snapshot = previousProgress ?? books[idx].progress
        books[idx].progressBeforeFinish =
            snapshot.isFinite && snapshot >= 0 && snapshot < 1 ? snapshot : nil
        books[idx].isFinished = true
        books[idx].progress = 1
        // 与 toggleFinished 相同：普通翻页不碰完成状态时间戳，只有这里写。
        setFinishedStateDate(books[idx].id, Date())
        let isServer = books[idx].originResolved == .server
        save()
        if isServer {
            Task { [weak self] in await self?.publishLocalHomeIndexChange() }
            scheduleHomeSync(delay: 0)
        }
    }

    /// 取消已读完时把新进度写回阅读记录（P0-1）。
    ///
    /// 记录里残留的 `progress=1.0` 是「取消被反杀」的根源：打开书
    /// （`ReaderView.applyRecordProgressToLibrary`）与记录同步（`RecordSyncUI.apply`）
    /// 都会把记录写回书架，一条旧 100% 记录会把刚取消的书重新变成已读完。
    /// 服务器书走 `ReaderSyncCoordinator` 的既有保存队列（pending + 同步 + 重试）；
    /// 本机书 / 其它 profile 走直接写入，**先落所属身份的 pending 再写**，失败后由
    /// 下次启动 / 切回该服务器补写，绝不再只 NSLog（P1-1）。页码按已知总页数
    /// 从新进度换算；locator 指向读完时的末页，必须清掉，否则重开会按它落末页。
    ///
    /// - Parameter canceledAt: 用户按下「取消已读完」的事件时刻，写进记录的
    ///   `finishedChangedAt`（不是写入时间），供跨端按事件时间决胜（P1-2）。
    private func persistCanceledProgressToRecord(
        _ book: Book, progress: Double, canceledAt: Date
    ) {
        let page = Self.recordPage(for: book)
        if let cancelRecordWriter {
            cancelRecordWriter(book, progress, page)
            return
        }
        let route = RecordRouter.route(for: book)
        guard !route.isBlocked else { return }
        if route.origin == .server, !route.usedLocalFallback, route.usesCurrentServer {
            let enqueued = ReaderSyncCoordinator.shared.enqueueReaderSave(
                book: book,
                pendingReason: ReaderSyncCoordinator.cancelPendingReason
            ) { record in
                record.progress = progress
                record.page = page
                record.locator = nil
                record.finishedChangedAt = canceledAt
                // 取消事实独立于进度标量：186 本取消后 progress=0，没有它
                // 这条 pending 会被 isScalarless / retry 当空记录清掉（复审阻断 A）。
                record.cancelled = true
            }
            if enqueued { return }
            // 排队入口拒绝（bookKey / 当前服务器目标缺失）：不能把「没排队」当成
            // 已保存，继续走直接写入 + pending 兜底（P1-1）。
        }
        Task { @MainActor in
            await Self.persistCanceledRecordDirectly(
                book: book, route: route, progress: progress,
                page: page, canceledAt: canceledAt
            )
        }
    }

    /// 「非当前服务器 / 配置缺失」路径的取消写回：先把取消后的记录写进所属身份
    /// （本机回退用本机目录）的 pending 队列，再尝试直写。
    ///
    /// - 直写成功：清掉 pending，取消已是持久事实；
    /// - 直写失败：pending 保留。其它 profile 的 pending 在切回该服务器后由
    ///   `retryPendingIfNeeded` 重放；本机回退的 pending 在下次启动由
    ///   `replayLocalFallbackCancelPendings` 补写（P1-1）。
    @discardableResult
    nonisolated static func persistCanceledRecordDirectly(
        book: Book,
        route: RecordRoute,
        progress: Double,
        page: Int?,
        canceledAt: Date,
        metaDirectory: URL? = nil
    ) async -> Bool {
        let metaIdentity: String? =
            (route.origin == .server && !route.usedLocalFallback) ? route.identity : nil
        let meta = FileSyncMetaStore(
            directory: metaDirectory ?? ReaderSyncCoordinator.metaDirectory(for: metaIdentity)
        )
        var record = (try? await route.backend.load(key: route.key))
            ?? BookRecord(
                bookKey: route.key,
                relativePath: route.relativePath,
                title: book.title
            )
        record.bookKey = route.key
        if record.relativePath.isEmpty { record.relativePath = route.relativePath }
        if record.title.isEmpty { record.title = book.title }
        record.progress = progress
        record.page = page
        record.locator = nil
        record.finishedChangedAt = canceledAt
        record.cancelled = true
        // `updatedAt` 是内容写入时间，不是完成事件时间（事件时间在 finishedChangedAt）。
        // 必须晚于服务器旧记录，直写才会被 LWW 采纳为本次取消，而不是把旧 1.0 换回来。
        record.updatedAt = Date()
        record.deviceName = SidecarStore.deviceName
        if !meta.writePending(
            route.key,
            PendingEdit(
                record: record,
                reason: ReaderSyncCoordinator.cancelPendingReason,
                stagedAt: Date()
            )
        ) {
            NSLog("Bookself: 取消已读完暂存本机失败（磁盘不可写？）：《\(book.title)》")
        }
        do {
            try await route.backend.save(record)
            meta.clearPending(route.key)
            return true
        } catch {
            NSLog("Bookself: 取消已读完写回失败，已暂存待补写（《\(book.title)》）：\(error.localizedDescription)")
            return false
        }
    }

    /// 启动补写：本机回退（服务器配置缺失）的取消记录 pending。
    ///
    /// 这些记录不属于任何服务器同步队列，只能在本机补写；读到 pending 就重放到
    /// 本机记录后端，成功才清 pending。返回补写条数。
    @discardableResult
    nonisolated static func replayLocalFallbackCancelPendings(
        directory: URL? = nil,
        backend: (any RecordBackend)? = nil
    ) async -> Int {
        let store = FileSyncMetaStore(
            directory: directory ?? FileSyncMetaStore.localDirectory
        )
        let pendingDirectory = (directory ?? FileSyncMetaStore.localDirectory)
            .appendingPathComponent("pending", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pendingDirectory.path)) ?? []
        var replayed = 0
        for name in names where name.hasSuffix(".json") {
            let key = String(name.dropLast(5))
            // 阅读计划已迁到 `plan/`（P0-04），此处双保险：旧版本残留 / 异常路径写下的
            // `pending/reading-plan.json` 不是书，不能当成「待补写的取消记录」重放。
            guard !ReaderSyncCoordinator.nonBookPendingKeys.contains(key) else { continue }
            guard let edit = store.readPending(key),
                  edit.reason == ReaderSyncCoordinator.cancelPendingReason else { continue }
            do {
                try await (backend ?? LocalRecordStore.shared).save(edit.record)
                store.clearPending(key)
                replayed += 1
            } catch {
                NSLog("Bookself: 启动补写取消记录失败（\(key)）：\(error.localizedDescription)")
            }
        }
        return replayed
    }

    /// 取消已读完时的记录页码：只有总页数已知才能从新进度换算；否则页码与
    /// locator 都是读完时的末页口径，必须一并清空（记录只留 progress）。
    nonisolated static func recordPage(for book: Book) -> Int? {
        guard book.pageCount > 0,
              book.progress.isFinite, book.progress > 0 else { return nil }
        let page = Int((book.progress * Double(book.pageCount)).rounded(.up))
        return min(max(page, 1), book.pageCount)
    }

    /// 删除一本书的阅读记录后，把书架上的阅读状态一并清空。
    ///
    /// 记录已经从服务器（墓碑）和本机（pending / baseline / 退回记录）删掉，卡片不能
    /// 继续显示删除前的进度 / 最近打开 / 已读完：否则用户看到的还是「读到 80%」，
    /// 而且下一次「已读完」切换会把旧进度当成 `progressBeforeFinish` 又写回 home.json。
    ///
    /// 只清本机展示状态，不写服务器；`deleteRecord` 确认墓碑写成功后才调用。
    func clearReadingState(for bookID: UUID) {
        guard let idx = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[idx].progress = 0
        books[idx].currentPage = 0
        books[idx].lastOpened = nil
        books[idx].isFinished = false
        books[idx].progressBeforeFinish = nil
        clearFinishedStateDate(bookID)
        save()
        if books[idx].originResolved == .server {
            Task { [weak self] in await self?.publishLocalHomeIndexChange() }
            scheduleHomeSync()
        }
    }

    // MARK: - Finished-state timestamp (per book)

    /// 每本书「已读完状态」的最后修改时间。iOS 的 `Book` 模型（不在本次改动
    /// 白名单内）没有 finishedUpdatedAt 字段，所以单独持久化一份，语义与
    /// Android `Book.finishedUpdatedAt` 完全一致：只在本机切换完成状态、或从
    /// 服务器采纳更晚状态时写入；普通翻页永不改动它。
    private let finishedStateKey = "bookself.finishedStateAt"
    /// 每次完成状态修改时间变化都自增，首页分区缓存据此失效。
    private var finishedRevision = 0
    /// 内存里的完成状态时间戳表：原实现每本书都读一遍 UserDefaults 整份字典，
    /// 300 本书 × 每次 body 就是几百次 plist 解析；这里只读一次并按写入同步更新。
    private var finishedStateStore: [String: Double]?

    private func finishedStateMap() -> [String: Double] {
        if let finishedStateStore { return finishedStateStore }
        let map = (defaults.dictionary(forKey: finishedStateKey) as? [String: Double]) ?? [:]
        finishedStateStore = map
        return map
    }

    private func finishedStateDate(_ id: UUID) -> Date? {
        guard let seconds = finishedStateMap()[id.uuidString] else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func setFinishedStateDate(_ id: UUID, _ date: Date) {
        var map = finishedStateMap()
        map[id.uuidString] = date.timeIntervalSince1970
        finishedStateStore = map
        defaults.set(map, forKey: finishedStateKey)
        finishedRevision &+= 1
    }

    /// 这本书「已读完状态」最后一次修改的时间（完成 / 取消都算）。
    ///
    /// 阅读器打开书时用它识别「刚取消」：一条 progress=1.0、事件时间不晚于它的记录
    /// 是取消前的旧副本，不能按它落末页 / markOpened(1.0)（P0-2）。
    func finishedStateChangeDate(for bookID: UUID) -> Date? {
        finishedStateDate(bookID)
    }

    /// 删除一本书的「已读完状态」时间戳（记录删除时调用）。
    private func clearFinishedStateDate(_ id: UUID) {
        var map = finishedStateMap()
        guard map.removeValue(forKey: id.uuidString) != nil else { return }
        finishedStateStore = map
        defaults.set(map, forKey: finishedStateKey)
        finishedRevision &+= 1
    }

    // MARK: Remote library

    /// 书库刷新的两种准入路径（P2-B）。
    ///
    /// 两者共用同一条刷新链路，但饱和（退役箱触顶）后的恢复闸对它们的口径完全不同：
    /// - `.userAction`：`allowedUser`，不受自动恢复预算/节流限制 —— 用户此刻正在等这份列表；
    /// - `.automatic`：走自动路径 —— 启动时的后台刷新不是用户点击，既不该显示
    ///   「这是你手动发起的操作」这种与事实相反的提示，也不该绕开自动恢复预算。
    enum RefreshIntent: Equatable {
        /// 启动 / 被动刷新：自动路径。
        case automatic
        /// 下拉刷新 / 设置保存 / 首页重试 / 立即同步：用户显式操作。
        case userAction

        var userInitiated: Bool { self == .userAction }
    }

    /// Connects to the configured SMB server and **merges** the EPUB/PDF files found
    /// in the chosen books folder into the shelf.
    ///
    /// 合并而不是替换：本机导入的书（`originResolved == .local`）永远保留，
    /// 只有 server 组会被这一次列出的结果替换。服务器文件夹暂时为空 / 被清空时
    /// 也不会连本机书一起清掉。
    func refreshRemoteLibrary(intent: RefreshIntent = .userAction) async {
        let userInitiated = intent.userInitiated
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        guard settings.isConfigured else {
            remoteState = .idle
            return
        }
        // 刷新前先补 legacy 身份（仅当这台就是上次成功列出的服务器）。
        adoptLegacyServerIdentity()
        guard !isRefreshing else {
            pendingRefresh = true
            pendingRefreshUserInitiated = pendingRefreshUserInitiated || userInitiated
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            if pendingRefresh {
                pendingRefresh = false
                let rerunUserInitiated = pendingRefreshUserInitiated
                pendingRefreshUserInitiated = false
                Task {
                    await refreshRemoteLibrary(
                        intent: rerunUserInitiated ? .userAction : .automatic
                    )
                }
            }
        }
        remoteState = .loading

        do {
            let listStart = CFAbsoluteTimeGetCurrent()
            let client = SMBClient(
                settings: settings, password: settingsStore.password,
                userInitiatedByDefault: userInitiated
            )
            let entries = try await RemoteLibrary(
                client: client, folderPath: settings.folderPath, userInitiated: userInitiated
            ).listBooks()
            #if DEBUG
            perfLog("refreshRemote list", listStart)
            #endif
            guard settingsStore.settings == settings else {
                remoteState = .idle
                return
            }
            let shelfIdentity = ReaderSyncCoordinator.identity(for: settings)
            // 当前这台服务器的书（含可归属的无身份 legacy 书）：它们的 id / 阅读
            // 状态要被复用，然后整组被这次列出的结果替换。
            let currentServerBooks = serverBooks(for: settings)
            // 「成功但 0 本书」不当真：见 `RemoteShelfEmptyListingGuard`。连续两次才采纳。
            if emptyListingGuardIdentity != shelfIdentity {
                emptyListingGuard = RemoteShelfEmptyListingGuard()
                emptyListingGuardIdentity = shelfIdentity
            }
            let bookFileCount = entries.filter(\.isBookFile).count
            let adoptEmptyListing = emptyListingGuard.shouldAdopt(
                previousCount: currentServerBooks.count, newCount: bookFileCount
            )
            let currentIDs = Set(currentServerBooks.map(\.id))
            // 只替换「当前这台服务器」的组；本机书和其它服务器的书原样保留。
            let retainedBooks = books.filter { book in
                if book.originResolved == .local { return true }
                return !currentIDs.contains(book.id)
            }
            // 同一 remotePath 理论上只会出现一次；万一出现重复，保留先来的那条，
            // 而不是让 Dictionary(uniqueKeysWithValues:) 直接 fatalError。
            let existingByPath = Dictionary(
                currentServerBooks.compactMap { book in book.remotePath.map { ($0, book) } },
                uniquingKeysWith: { first, _ in first }
            )
            let remote = entries.filter(\.isBookFile).map { entry -> Book in
                Self.remoteBook(
                    for: entry,
                    shelfIdentity: shelfIdentity,
                    existing: existingByPath[entry.path]
                )
            }
            defaults.set(SMBClient.normalizedPath(settings.folderPath), forKey: lastFolderPathKey)
            defaults.set(remoteEndpoint(settings), forKey: lastEndpointKey)
            defaults.set(shelfIdentity, forKey: lastIdentityKey)
            // 成功返回 0 本、但上次明明有书：先保留上次的书架，并明确告诉用户
            // 这次没有采纳（再刷新一次才确认是不是真的清空了）。
            if bookFileCount == 0, currentServerBooks.count > 0, !adoptEmptyListing {
                remoteState = .failed(
                    "服务器这次没有列出任何书（上次有 \(currentServerBooks.count) 本）。"
                    + "书架暂时保留上次的结果——可能是共享正在重挂或权限抖动，再刷新一次即可确认。"
                )
                return
            }
            books = Self.deduplicatedByID(retainedBooks + remote)
            remoteState = .loaded(remote.count)
            #if DEBUG
            let applyStart = CFAbsoluteTimeGetCurrent()
            #endif
            save()
            #if DEBUG
            perfLog("refreshRemote save", applyStart)
            let coversStart = CFAbsoluteTimeGetCurrent()
            #endif
            ensureCovers()
            #if DEBUG
            perfLog("refreshRemote ensureCovers", coversStart)
            let publishStart = CFAbsoluteTimeGetCurrent()
            #endif
            // 书架换了：首页记录里没有条目的新书按「从未打开」进待读，旧条目
            // 匹配不到已删除的书会被跳过；先发布一次快照，给用户即时反馈。
            await publishLocalHomeIndexChange()
            #if DEBUG
            perfLog("refreshRemote publishLocalHomeIndex", publishStart)
            #endif
            // 首页内容记录：拉取服务器上的最近阅读并按 lastOpened 合并。
            // 用户刚点完刷新时，这条 0.5s 后的子步骤也必须是用户路径，否则饱和态下
            // 它会被自动闸门挡住、静默失败（P1-2 的 home.json 子步骤）。
            scheduleHomeSync(delay: 0.5, userInitiated: userInitiated)
        } catch {
            remoteState = settingsStore.settings == settings ? .failed(error.localizedDescription) : .idle
        }
    }

    // MARK: - Home shelf record sync

    /// 最近阅读跨端同步：把「打开时间 + 当时进度」写进服务器的
    /// `<图书文件夹>/.bookself/home.json`，并在本机 `Records/Home/` 留离线镜像。
    /// 阅读器每翻一页都会 markOpened，这里用 3 秒防抖合并成一次写入。
    ///
    /// `userInitiated`：由用户显式刷新触发的补写（`refreshRemoteLibrary` 成功后的
    /// 0.5s 子步骤）走用户路径；翻页 / 本地导入这类自动行为保持 false。
    private func scheduleHomeSync(delay: TimeInterval = 3, userInitiated: Bool = false) {
        homeSyncTask?.cancel()
        let settings = ServerSettingsStore.shared.settings
        let identity = ReaderSyncCoordinator.identity(for: settings)
        guard settings.isConfigured, !identity.isEmpty else { return }
        let password = ServerSettingsStore.shared.password(for: settings)
        homeSyncTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            // 写入放到独立任务：下一次翻页只取消防抖计时，不会中断正在进行的 SMB 写。
            Task {
                _ = await self.syncHomeIndex(
                    settings: settings, identity: identity, password: password,
                    userInitiated: userInitiated
                )
            }
        }
    }

    /// 全量 / 被动同步用：取消 3 秒防抖，立即做一次 home.json 推送 + 拉取合并。
    /// 返回服务器上读到的原始 home（供「哪些书被另一台设备更新过」筛选记录候选）
    /// 以及是否完成（离线 / 配置改变时为 false）。
    @discardableResult
    func syncHomeIndexNow(userInitiated: Bool = false) async -> (server: HomeIndex?, completed: Bool) {
        homeSyncTask?.cancel()
        homeSyncTask = nil
        let settingsStore = ServerSettingsStore.shared
        let settings = settingsStore.settings
        let identity = ReaderSyncCoordinator.identity(for: settings)
        guard settings.isConfigured, !identity.isEmpty else { return (nil, false) }
        let password = settingsStore.password(for: settings)
        return await syncHomeIndex(
            settings: settings, identity: identity, password: password,
            userInitiated: userInitiated
        )
    }

    private func syncHomeIndex(
        settings: ServerSettings,
        identity: String,
        password: String,
        userInitiated: Bool = false
    ) async -> (server: HomeIndex?, completed: Bool) {
        // 发起后切换了服务器：这份结果作废，绝不写到新服务器。
        guard ReaderSyncCoordinator.identity(for: ServerSettingsStore.shared.settings) == identity else {
            return (nil, false)
        }
        let folder = SMBClient.normalizedPath(settings.folderPath)
        let remoteStore = SidecarStore(
            client: SMBClient(
                settings: settings, password: password,
                userInitiatedByDefault: userInitiated
            ),
            folderPath: folder
        )
        // 发布序号在两个阶段各自「开始前」领：慢合并的结果不能盖掉后发起的快结果。
        let localSequence = homeIndexPublish.issue()
        // 本机这一份 = 离线镜像 + 书架快照。先应用并发布：断网 / 服务器慢时
        // 首页顺序也不等网络（与 Android syncHomeIndex 的顺序一致）。
        #if DEBUG
        let localStart = CFAbsoluteTimeGetCurrent()
        #endif
        let snapshot = homeIndexFromBooks(identity: identity)
        let local = await Self.mergedHomeIndex(
            offlineURL: offlineHomeFile(identity: identity),
            snapshot: snapshot
        )
        #if DEBUG
        perfLog("syncHome local merge", localStart)
        let applyLocalStart = CFAbsoluteTimeGetCurrent()
        #endif
        applyHomeIndex(local, identity: identity)
        #if DEBUG
        perfLog("syncHome applyHomeIndex", applyLocalStart)
        let publishLocalStart = CFAbsoluteTimeGetCurrent()
        #endif
        writeOfflineHomeIndex(local, identity: identity)
        publishHomeIndex(local, identity: identity, sequence: localSequence)
        #if DEBUG
        perfLog("syncHome write+publish", publishLocalStart)
        let remoteStart = CFAbsoluteTimeGetCurrent()
        #endif
        let mergedSequence = homeIndexPublish.issue()

        let remote: HomeIndex?
        do {
            remote = try await remoteStore.loadHomeIndex()
        } catch {
            // 离线：只更新本机镜像，下次联网再合并。
            writeOfflineHomeIndex(local, identity: identity)
            return (nil, false)
        }
        #if DEBUG
        perfLog("syncHome remote load", remoteStart)
        let mergeStart = CFAbsoluteTimeGetCurrent()
        #endif
        let merged = await mergedHomeIndex(local, remote)
        #if DEBUG
        perfLog("syncHome remote merge", mergeStart)
        let applyMergedStart = CFAbsoluteTimeGetCurrent()
        #endif
        applyHomeIndex(merged, identity: identity)
        writeOfflineHomeIndex(merged, identity: identity)
        #if DEBUG
        perfLog("syncHome apply merged", applyMergedStart)
        #endif
        // 服务器 home.json 才是首页应有内容的记录文件：拉到后整组刷新首页。
        publishHomeIndex(merged, identity: identity, sequence: mergedSequence)
        guard ReaderSyncCoordinator.identity(for: ServerSettingsStore.shared.settings) == identity else {
            return (remote, false)
        }
        if remote == nil || !HomeIndex.sameEntries(remote!.books, merged.books) {
            try? await remoteStore.saveHomeIndex(merged)
        }
        return (remote, true)
    }

    /// 本机书库里的「最近阅读」快照（只取当前服务器这一组）。
    /// 进过首页的书：读过（有 `lastOpened`），或被标记过已读完 / 未读完（有状态时间）。
    /// 后者即使从没打开过也要留一条，否则「已读完」分区在 home.json 里没有依据
    /// （与 Android `homeIndexFromBooks` 一致）。
    private func homeIndexFromBooks(identity: String) -> HomeIndex {
        let entries = books.compactMap { book -> HomeIndexEntry? in
            guard book.originResolved == .server,
                  book.remoteShelfIdentity == identity,
                  let path = book.remotePath else { return nil }
            let opened = book.lastOpened
            let stateDate = finishedStateDate(book.id)
            guard opened != nil || stateDate != nil || book.isFinished else { return nil }
            let stamp = opened.map(Self.homeStamp) ?? ""
            return HomeIndexEntry(
                bookKey: SidecarStore.bookKey(forRelativePath: path),
                relativePath: path,
                title: book.title,
                lastOpened: stamp,
                progress: book.progress.isFinite ? min(max(book.progress, 0), 1) : 0,
                // 完成状态的修改时间优先；从未改过状态的旧书退回 lastOpened，和旧记录格式一致。
                // 未读完且没有状态时间的书写空串：lastOpened 只代表「打开过」，不能
                // 伪装成一次更晚的完成状态变更——否则另一台设备先标记的已读完会被
                // 普通翻页/打开（只有 lastOpened 变化）合并成未读完。
                updatedAt: stateDate.map(Self.homeStamp)
                    ?? (book.isFinished ? stamp : ""),
                deviceName: SidecarStore.deviceName,
                isFinished: book.isFinished
            )
        }
        return HomeIndex(version: 1, books: entries, updatedAt: Self.homeStamp(Date()))
    }

    /// 取消已读完时恢复的阅读进度。
    ///
    /// 完成前快照只接受 `0..<1` 的有效值：1.0 是「在末页标记完成」留下的无效快照
    /// （旧版本会把 `progressBeforeFinish` 写成 1.0），恢复它等于取消后卡片仍显示
    /// 100%。
    ///
    /// 优先采用远端取消条目自己的真实进度：另一台设备取消时已经把恢复出来的
    /// `<1` 位置写进 home.json，本机没有快照（或快照是上一次完成的 1.0）时，
    /// 它才是取消后的真实位置。快照无效时退回取消前的本机进度；都没有时回到
    /// 0（第一页）。旧版本「99%」兜底已废弃：点「标记为未读」反而比直接打开
    /// 更接近书末，再打开还会按旧 100% 记录落末页，与「重新阅读从第一页」
    /// 的产品语义相反。
    nonisolated static func restoredProgress(
        snapshot: Double?,
        fallback: Double,
        remoteProgress: Double? = nil
    ) -> Double {
        if let remoteProgress, remoteProgress.isFinite, remoteProgress >= 0, remoteProgress < 1 {
            return remoteProgress
        }
        if let snapshot, snapshot.isFinite, snapshot >= 0, snapshot < 1 {
            return snapshot
        }
        if fallback.isFinite, fallback >= 0, fallback < 1 {
            return fallback
        }
        return 0
    }

    /// 本机是否正在「重新阅读」这本书，而远端条目还停在更早的「已读完」。
    ///
    /// 判定只覆盖真实冲突：本机未读完、读到一半（0 < progress < 1），本机最后一次
    /// 打开不早于这条 home 记录，且远端这条标了已读完。满足时阅读位置 / 完成状态
    /// 都以本机新进度为准——用户刚翻开的书不能被另一台设备的旧完成状态打回 100%。
    ///
    /// 纯函数，便于单测锁定「服务器 isFinished=true 不覆盖本机重新阅读」的口径。
    nonisolated static func keepsLocalResumeState(local: Book, entry: HomeIndexEntry) -> Bool {
        guard !local.isFinished, entry.isFinished else { return false }
        guard local.progress.isFinite, local.progress > 0, local.progress < 1 else { return false }
        let localOpened = local.lastOpened ?? .distantPast
        let remoteOpened = HomeTimestampParser.date(from: entry.lastOpened) ?? .distantPast
        return localOpened >= remoteOpened
    }

    /// 把合并后的最近阅读写回当前书架。
    ///
    /// 阅读位置只接受「比本机更晚打开」的条目，本机刚读过的书不会被另一台设备的
    /// 旧记录盖回去；已读完状态独立决胜，只接受「比本机已知状态修改时间更新」的
    /// 条目，所以取消已读也能跨端生效，且普通翻页不会把远端更新的完成状态冲掉。
    /// 唯一的例外见 `keepsLocalResumeState`：本机正在重新阅读时，远端更早的
    /// 「已读完」不会把本机打回 100%。
    ///
    /// internal 而非 private：进度方向（home 镜像不倒退本机已确定进度）要能被
    /// `ReaderProgressRestoreTests` 直接锁定，避免再靠 UI 复现。
    func applyHomeIndex(_ index: HomeIndex, identity: String) {
        var changed = false
        // 按 remotePath 建一次索引：原实现对每条记录都 `firstIndex(where:)` 扫全库，
        // 274 条记录 × 279 本书 ≈ 7.6 万次字符串比较，且每条记录新建 ISO8601 解析器。
        var bookIndexByPath: [String: Int] = [:]
        for (bookIndex, book) in books.enumerated() {
            guard book.originResolved == .server,
                  book.remoteShelfIdentity == identity,
                  let path = book.remotePath,
                  bookIndexByPath[path] == nil else { continue }
            bookIndexByPath[path] = bookIndex
        }
        for entry in index.books {
            guard let bookIndex = bookIndexByPath[entry.relativePath] else { continue }
            let book = books[bookIndex]
            var updated = book

            // 已读完状态先算：位置合并也要区分「远端 100% 记录」与「远端取消 /
            // 低进度」。100% 且未读完是自相矛盾的旧状态：本 App 读到 100% 会自动
            // 完成，取消已读完也一定恢复到 <100%。所以 100% 条目按「已读完」
            // 决胜；口径与首页分区一致（`HomeShelfSections.normalizedFinished`）：
            // 186 本真实用户书 pageCount 全是 0，pageCount 不能当门槛，只有
            // 「0 页且从未打开」的占位条目才不归一。
            let entryFinished = HomeShelfSections.normalizedFinished(
                isFinished: entry.isFinished,
                progress: entry.progress,
                pageCount: book.pageCount,
                lastOpened: HomeTimestampParser.date(from: entry.lastOpened) ?? book.lastOpened
            )
            // `updatedAt` 缺失 / 为空（旧客户端、或本机对「从未改过状态」的书不再
            // 把 lastOpened 当状态时间写）时不能按 .distantPast 直接比较：那会让
            // 本机也没有 finishedState 的书永远不采纳。已读完条目退回 lastOpened
            // 解析（旧格式写出的状态时间就是它）；未读完条目没有显式状态时间时
            // 一律不采纳——没有状态变更证据就不能取消本机的已读完。
            let explicitState = HomeTimestampParser.date(from: entry.updatedAt)
            let stateStamp = explicitState
                ?? (entryFinished ? HomeTimestampParser.date(from: entry.lastOpened) : nil)
            // 旧的本地数据没有单独的 finished 时间戳：已读完的旧书按最后一次打开
            // 时间算，未读完的旧书算「无穷早」，任何真实记录都比它新。
            let knownState = finishedStateDate(book.id)
                ?? (book.isFinished ? book.lastOpened : nil)
                ?? .distantPast
            // P2-A：home.json 时间戳同样是整秒。取消（未读完条目）按「整秒不早于即赢」
            // —— 同一秒内先写下已读完、随后取消，取消不能被 `>` 判成「不更新」；
            // 已读完条目仍要求整秒**严格更晚**，否则同一份旧完成条目每轮合并都会
            // 重新反杀取消（同一事件重复到达永不尽头）。
            let entryHasNewerState = stateStamp.map { stamp in
                entryFinished
                    ? SidecarStore.stateEventOrder(stamp, versus: knownState) == .later
                    : SidecarStore.stateEventOrder(stamp, versus: knownState) != .earlier
            } ?? false

            // 1) 阅读位置：只接受比本机更晚打开的时间。
            if let opened = HomeTimestampParser.date(from: entry.lastOpened) {
                let current = book.lastOpened ?? .distantPast
                if opened > current {
                    updated.lastOpened = opened
                    if entry.progress.isFinite {
                        let incoming = min(max(entry.progress, 0), 1)
                        // 服务器记录（sidecar）才是进度的权威；home 镜像是各设备
                        // 上报的合并结果，可能带着旧进度。阅读记录已确定进度时，
                        // home 条目只能把「本机未读（0）」填上，不能倒退——否则
                        // 另一台设备刚读到的 66% 会被旧的 2% 打回，形成翻转。
                        //
                        // 例外：本机是已读完、这条是「更晚的远端取消」且带着真实
                        // <1 进度——此时必须让取消的进度落下来，否则只退回兜底值
                        // （旧实现的 99%），取消与重新阅读的语义相反。
                        let cancelsLocalFinish = updated.isFinished
                            && !entryFinished
                            && entryHasNewerState
                            && incoming < 1
                        let hasAuthority = book.progress.isFinite && book.progress > 0
                            && !cancelsLocalFinish
                        if !hasAuthority || incoming >= book.progress - 1e-9 {
                            updated.progress = incoming
                        }
                    }
                }
            }

            // 2) 已读完状态：独立按 updatedAt 决胜，与本机已知状态修改时间比较
            //    （同秒口径见上面 `entryHasNewerState`）。
            if let stateStamp, entryHasNewerState {
                var effectiveEntry = entry
                effectiveEntry.isFinished = entryFinished
                if Self.keepsLocalResumeState(local: book, entry: effectiveEntry) {
                    // 本机正在重新阅读（未读完、读到一半，且打开时间不早于这条记录）：
                    // 服务器上更早写下的「已读完」不能把本机打回 100% / 已读完。
                    // 把本机状态时间抬到这条记录之后，后续合并以本机新进度为准；
                    // 真正更晚的远端完成状态（用户后来确实读完了）仍然能覆盖。
                    setFinishedStateDate(book.id, stateStamp.addingTimeInterval(1))
                } else {
                    if updated.isFinished != entryFinished {
                        if entryFinished {
                            updated.isFinished = true
                            if updated.progress.isFinite, updated.progress < 1 {
                                updated.progressBeforeFinish = updated.progress
                            }
                        } else {
                            // 取消已读完：远端取消带来的真实 <1 进度优先；其次
                            // 有效完成前快照；再退回本机进度；都没有时从头开始
                            // （旧「99%」兜底已废弃）。
                            updated.isFinished = false
                            updated.progress = Self.restoredProgress(
                                snapshot: updated.progressBeforeFinish,
                                fallback: updated.progress,
                                remoteProgress: entry.progress.isFinite ? entry.progress : nil
                            )
                            updated.progressBeforeFinish = nil
                        }
                    }
                    setFinishedStateDate(book.id, stateStamp)
                }
            }

            if updated != book {
                books[bookIndex] = updated
                changed = true
            }
        }
        if changed { save() }
    }

    private func offlineHomeFile(identity: String) -> URL {
        CoverStore.documentsDirectory
            .appendingPathComponent("Records", isDirectory: true)
            .appendingPathComponent("Home", isDirectory: true)
            .appendingPathComponent(ReaderSyncCoordinator.directoryName(for: identity) + ".json")
    }

    private func loadOfflineHomeIndex(identity: String) -> HomeIndex? {
        Self.decodeHomeIndexFile(at: offlineHomeFile(identity: identity))
    }

    private func writeOfflineHomeIndex(_ index: HomeIndex, identity: String) {
        let url = offlineHomeFile(identity: identity)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(index)
            try data.write(to: url, options: [.atomic])
        } catch {
            NSLog("Bookself: 首页记录离线镜像写入失败：\(error.localizedDescription)")
        }
    }

    /// 首次加载 / 切换激活服务器 / 离线回退：当前服务器的首页记录 =
    /// 本机离线镜像 + 书架快照合并。没有镜像、甚至没有 home.json 时也给出
    /// 书架快照这一份，绝不因为记录文件缺失把首页显示成空态。结果同时发布给 UI。
    private func applyOfflineHomeIndex() {
        reloadHomeIndexAsync(for: ServerSettingsStore.shared.settings)
    }

    /// 异步版：离线镜像读取 + 整库合并都放到后台队列，主线程不再被 800ms 级
    /// 合并阻塞；合并完成后按当前激活服务器身份校验再发布（切服务器时旧结果作废）。
    private func reloadHomeIndexAsync(for settings: ServerSettings) {
        guard settings.isConfigured else {
            homeIndex = nil
            homeIndexIdentity = ""
            homeIndexReady = true
            return
        }
        let identity = ReaderSyncCoordinator.identity(for: settings)
        let snapshot = homeIndexFromBooks(identity: identity)
        let offlineURL = offlineHomeFile(identity: identity)
        // 序号在任务发起前领：这次后台合并慢于别的发布时不能回退首页。
        let sequence = homeIndexPublish.issue()
        Task { [weak self] in
            guard let self else { return }
            let merged = await Self.mergedHomeIndex(offlineURL: offlineURL, snapshot: snapshot)
            guard ReaderSyncCoordinator.identity(for: ServerSettingsStore.shared.settings) == identity else { return }
            self.applyHomeIndex(merged, identity: identity)
            self.publishHomeIndex(merged, identity: identity, for: settings, sequence: sequence)
        }
    }

    /// 读取指定服务器的首页记录（离线镜像 + 书架快照）并发布。
    /// 切换激活服务器后整组换；纯本地读取，不碰网络，也不担心离线。
    func reloadHomeIndex(for settings: ServerSettings) {
        guard settings.isConfigured else {
            homeIndex = nil
            homeIndexIdentity = ""
            homeIndexReady = true
            return
        }
        let identity = ReaderSyncCoordinator.identity(for: settings)
        // 切服务器是「更新的意图」：先领号，旧服务器的在途结果自动作废。
        let sequence = homeIndexPublish.issue()
        let merged = HomeIndex.merged(
            loadOfflineHomeIndex(identity: identity),
            homeIndexFromBooks(identity: identity)
        )
        applyHomeIndex(merged, identity: identity)
        publishHomeIndex(merged, identity: identity, for: settings, sequence: sequence)
    }

    /// 把「当前激活服务器的首页记录」发布给首页。
    private func publishHomeIndex(_ index: HomeIndex?, identity: String, sequence: Int) {
        publishHomeIndex(index, identity: identity, for: ServerSettingsStore.shared.settings, sequence: sequence)
    }

    /// 发起同步后用户又切换了服务器：这份结果直接丢弃，绝不写进新服务器的首页。
    ///
    /// `sequence` 在异步工作**开始前**领号：只有比已发布更新的号才落地，
    /// 后台慢合并的结果不会覆盖后发起、先完成的新 snapshot。
    private func publishHomeIndex(
        _ index: HomeIndex?,
        identity: String,
        for settings: ServerSettings,
        sequence: Int
    ) {
        guard ReaderSyncCoordinator.identity(for: settings) == identity else { return }
        guard homeIndexPublish.accept(sequence) else { return }
        guard settings.isConfigured else {
            homeIndex = nil
            homeIndexIdentity = ""
            homeIndexReady = true
            return
        }
        homeIndex = index
        homeIndexIdentity = identity
        homeIndexReady = true
    }

    /// 本机书架上的阅读状态刚变了（翻页 / 标记已读完 / 刷新书架）：
    /// 立刻并进当前服务器的首页记录并发布，首页分区点击即变，不等防抖 + SMB 往返。
    /// 真正写服务器仍由 `scheduleHomeSync` 负责。
    private func publishLocalHomeIndexChange() async {
        #if DEBUG
        let start = CFAbsoluteTimeGetCurrent()
        #endif
        let settings = ServerSettingsStore.shared.settings
        guard settings.isConfigured else { return }
        let identity = ReaderSyncCoordinator.identity(for: settings)
        // 旧服务器的记录先丢掉，避免切换瞬间把别台的条目并进来。
        let base = homeIndexIdentity == identity ? homeIndex : nil
        // 发布序号：这次的后台合并（最坏 850ms）慢于别的路径完成时，结果会被丢弃，
        // 不会用旧 base 盖掉更新的 snapshot（首页进度短暂回退）。
        let sequence = homeIndexPublish.issue()
        #if DEBUG
        let snapshotStart = CFAbsoluteTimeGetCurrent()
        #endif
        let snapshot = homeIndexFromBooks(identity: identity)
        #if DEBUG
        perfLog("  homeIndexFromBooks", snapshotStart)
        let mergeStart = CFAbsoluteTimeGetCurrent()
        #endif

        // 快路径：base 的每一条记录在 snapshot 里都有同路径的条目时，
        // 合并结果对首页没有增量信息（snapshot 就是当前书架的最新状态），
        // 直接用 snapshot，省掉一次 850ms 级后台合并，让首页更新即时生效。
        // 注意不能用 bookKey 判等：Android 写入的 bookKey 与 iOS 的哈希口径不同，
        // 但 relativePath 是两端一致的。
        let merged: HomeIndex
        if let base, !base.books.isEmpty {
            if Set(snapshot.books.map(\.relativePath)).isSuperset(of: base.books.map(\.relativePath)) {
                merged = snapshot
            } else {
                merged = await mergedHomeIndex(base, snapshot)
            }
        } else {
            // 没有 base 时 `merged(nil, snapshot)` 只是把同一批条目排序 + 截断 300 条；
            // 首页分区自己会按 lastOpened 排序，截断也不会发生（书架 ≤ 300），等价。
            merged = snapshot
        }
        #if DEBUG
        perfLog("  HomeIndex.merged(off-main)", mergeStart)
        #endif
        // 合并期间切换了服务器：这份结果作废。
        guard ReaderSyncCoordinator.identity(for: ServerSettingsStore.shared.settings) == identity else { return }
        publishHomeIndex(merged, identity: identity, sequence: sequence)
        #if DEBUG
        perfLog("publishLocalHomeIndexChange total", start)
        #endif
    }

    // MARK: Local import

    /// 从「文件」导入：按 `book.id` upsert。同一文件重导 = 更新原条目（进度 / 书签 /
    /// 读完状态都保留），条目数不变。
    ///
    /// 旧版 id 公式（`文件名 + 字节数`）时期导入过的同一份文件，重导时会算出**新 id**：
    /// 只按 id upsert 会多出一条「同名、进度 0」的副本，而进度 / 书签 / 已读完状态
    /// （记录也按旧 id 存）全留在旧条目上。所以 id 匹配不上时再按「存储文件名尾缀 +
    /// 字节数 + 内容指纹」认一次旧条目，命中就把新副本并回旧 id（见 `legacyDuplicateBook`）。
    @discardableResult
    func upsertImported(_ imported: Book) -> Book {
        var book = imported
        book.origin = .local
        book.remotePath = nil
        var finalBook = book
        if let index = books.firstIndex(where: { $0.id == imported.id }) {
            book = adoptImport(book, over: books[index])
            finalBook = book
            books[index] = book
        } else if let legacy = Self.legacyDuplicateBook(
            of: book, in: books, signature: ImportService.signature(ofStoredFile:)
        ), let index = books.firstIndex(where: { $0.id == legacy.id }) {
            var adopted = adoptImport(book, over: legacy)
            adopted.id = legacy.id
            finalBook = adopted
            books[index] = adopted
            // 新副本已在，旧文件删掉：否则同一本书在磁盘上存两份（100MB 的 PDF 很贵）。
            Self.removeStoredFile(legacy.fileName, keeping: adopted.fileName)
        } else {
            books.insert(book, at: 0)
        }
        save()
        extractCover(for: finalBook)
        return finalBook
    }

    /// 上传成功后把「本机导入条目」替换成同一路径的服务器书。
    ///
    /// - 保留本机导入时间 / 已提取封面 / 阅读状态（重导同一本时不至于清零）；
    /// - 同一 remotePath 的服务器书已存在时保留它更完整的阅读状态；
    /// - 删掉 `Documents/Books` 里的导入副本：内容已上传并进 `BookCache`，
    ///   服务器书的 `fileName` 必须为 nil，否则会留一份永远不会再读的本地文件。
    @discardableResult
    func replaceImportedWithServerBook(localBook: Book, serverBook: Book) -> Book {
        var converted = serverBook
        let local = books.first(where: { $0.id == localBook.id }) ?? localBook
        if local.progress > 0 || local.lastOpened != nil || local.isFinished {
            converted.progress = local.progress
            converted.progressBeforeFinish = local.progressBeforeFinish
            converted.isFinished = local.isFinished
            converted.lastOpened = local.lastOpened
            converted.pageCount = local.pageCount
            converted.currentPage = local.currentPage
        }
        if converted.coverName == nil { converted.coverName = local.coverName }
        converted.dateAdded = local.dateAdded

        books.removeAll { $0.id == localBook.id }
        if let index = books.firstIndex(where: { $0.id == converted.id }) {
            let existing = books[index]
            if existing.progress > converted.progress || existing.lastOpened != nil {
                converted.progress = existing.progress
                converted.progressBeforeFinish = existing.progressBeforeFinish
                converted.isFinished = existing.isFinished
                converted.lastOpened = existing.lastOpened
                converted.pageCount = existing.pageCount
                converted.currentPage = existing.currentPage
            }
            if converted.coverName == nil { converted.coverName = existing.coverName }
            converted.dateAdded = min(existing.dateAdded, converted.dateAdded)
            books[index] = converted
        } else {
            books.insert(converted, at: 0)
        }
        save()
        Self.removeStoredFile(local.fileName, keeping: nil)
        // 服务器首页记录跟上（refreshRemoteLibrary 也会做一次，这里兜底）。
        scheduleHomeSync(delay: 0.5)
        return converted
    }

    /// 导入文件 → 服务器书 的纯改写：id / 路径 / 来源 / 大小一次写全。
    ///
    /// id 与 `remoteBook` 使用同一个公式（服务器身份 + `\0` + 远端路径的 SHA-256
    /// 前 16 字节），另一台设备刷新书库时会算出同一个 id，进度与标注才会落在同一条上。
    nonisolated static func serverBook(
        forImported imported: Book,
        remotePath: String,
        remoteSize: Int64,
        shelfIdentity: String,
        coverName: String? = nil
    ) -> Book {
        var book = Book(title: imported.title, author: imported.author)
        book.id = stableRemoteID(for: shelfIdentity + "\u{0}" + remotePath)
        book.format = imported.format
        book.fileName = nil
        book.remotePath = remotePath
        book.remoteSize = remoteSize
        book.remoteShelfIdentity = shelfIdentity
        book.coverName = coverName ?? imported.coverName
        book.progress = imported.progress
        book.pageCount = imported.pageCount
        book.currentPage = imported.currentPage
        book.lastOpened = imported.lastOpened
        book.dateAdded = imported.dateAdded
        book.isFinished = imported.isFinished
        book.progressBeforeFinish = imported.progressBeforeFinish
        book.origin = .server
        return book
    }

    /// 新导入的书覆盖旧条目时保留的阅读状态（导入只换文件与元数据，不重置阅读）。
    private func adoptImport(_ imported: Book, over existing: Book) -> Book {
        var book = imported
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
        return book
    }

    /// 存储文件名里 `-` 之后的部分（`<id 前 12 位>-<原名>`，新旧命名同一格式）。
    static func storedNameSuffix(_ storedName: String) -> String {
        guard let dash = storedName.firstIndex(of: "-") else { return storedName }
        return String(storedName[storedName.index(after: dash)...])
    }

    /// 书库里已经存着同一份文件、但 id 来自旧公式的条目。
    ///
    /// 判据是「尾缀相同 + 字节数相同 + 内容指纹相同」：三者都一致才算同一份文件，
    /// 这样旧公式本来分不开的「同名同字节数的两本不同书」仍不会被误合并。读不到文件
    /// 时 `signature` 返回 nil，直接判成新书——宁可多一条，也不要把两本书并成一本。
    static func legacyDuplicateBook(
        of imported: Book,
        in books: [Book],
        signature: (String) -> ImportService.LocalBookFileSignature?
    ) -> Book? {
        guard let importedName = imported.fileName,
              let importedSignature = signature(importedName) else { return nil }
        let suffix = storedNameSuffix(importedName)
        return books.first { book in
            guard book.originResolved == .local,
                  let name = book.fileName, name != importedName,
                  storedNameSuffix(name) == suffix,
                  let stored = signature(name) else { return false }
            return stored.byteCount == importedSignature.byteCount
                && stored.fingerprint == importedSignature.fingerprint
        }
    }

    /// 删掉被替换掉的旧正文文件（同目录）。失败不影响书库：旧文件只是白占空间。
    static func removeStoredFile(_ oldName: String?, keeping newName: String?) {
        guard let oldName, !oldName.isEmpty, oldName != newName else { return }
        let url = CoverStore.booksDirectory.appendingPathComponent(oldName, isDirectory: false)
        try? FileManager.default.removeItem(at: url)
    }

    /// 单本封面提取（导入后串行排队做，避免一次导入多本书并发渲染并反复整库落盘）。
    private func extractCover(for book: Book) {
        guard CoverStore.canExtract(for: book), CoverStore.existingCoverName(for: book) == nil else { return }
        if !pendingImportCoverIDs.contains(book.id) {
            pendingImportCoverIDs.append(book.id)
        }
        guard importCoverTask == nil else { return }
        importCoverTask = Task { [weak self] in
            var needsSave = false
            defer {
                if let self {
                    self.importCoverTask = nil
                    if needsSave { self.save() }
                }
            }
            while let self, !self.pendingImportCoverIDs.isEmpty {
                let id = self.pendingImportCoverIDs.removeFirst()
                // 每次提取前重新读取当前书目：上传替换或删除后不再读已移除的本地文件。
                guard let current = self.books.first(where: { $0.id == id }),
                      CoverStore.canExtract(for: current),
                      CoverStore.existingCoverName(for: current) == nil else {
                    continue
                }
                guard let name = await CoverStore.makeCover(for: current) else { continue }
                guard let index = self.books.firstIndex(where: { $0.id == id }) else { continue }
                if self.books[index].coverName != name {
                    self.books[index].coverName = name
                    needsSave = true
                }
            }
        }
    }

    // MARK: Covers

    /// 补封面：本机书从本地文件提，服务器书按需 range 读远端 EPUB。
    func ensureCovers() {
        #if DEBUG
        let start = CFAbsoluteTimeGetCurrent()
        #endif
        ensureLocalCovers()
        #if DEBUG
        perfLog("ensureCovers local-scan", start)
        let serverStart = CFAbsoluteTimeGetCurrent()
        #endif
        ensureServerCovers()
        #if DEBUG
        perfLog("ensureCovers server-scan", serverStart)
        #endif
    }

    /// 给「正文文件已经在本机」的图书补齐真实封面（EPUB 内嵌封面 / PDF 首页）。
    /// 后台提取、一次 save；界面通过 Book.coverName 自动换成真封面。
    ///
    /// 候选只看「本机有没有这本文件」，不看来源：本机书看 `Documents/Books`，
    /// 服务器书看 `BookCache` 里已下载的离线副本。以前只按 `CoverStore.canExtract`
    /// （仅认 Documents/Books）过滤，服务器 PDF 下载到缓存后 `fileName` 仍是 nil，
    /// 于是永远停在渐变封面；而走 `ensureServerCovers` 还要求服务器已配置、书属于当前
    /// profile、且本次运行没试过（`attemptedCoverIDs`），离线 / 换 profile / 下载发生在
    /// 尝试之后都不会补。封面由正文文件决定，这些条件都不该参与。
    private func ensureLocalCovers() {
        guard coverTask == nil else { return }
        #if DEBUG
        let scanStart = CFAbsoluteTimeGetCurrent()
        #endif
        syncCoverNames()
        let candidates = books.filter { CoverStore.existingCoverName(for: $0) == nil }
        #if DEBUG
        perfLog("ensureLocalCovers scan candidates=\(candidates.count)", scanStart)
        #endif
        guard !candidates.isEmpty else { return }

        coverTask = Task { [weak self] in
            var changed = false
            for book in candidates {
                guard let self else { return }
                #if DEBUG
                let bookStart = CFAbsoluteTimeGetCurrent()
                #endif
                // 未下载的服务器书在这里拿不到文件 → 跳过（保持渐变封面，符合产品口径）。
                guard let fileURL = await BookFileLocator.fileURL(for: book) else {
                    #if DEBUG
                    perfLog("local cover \(book.format.rawValue) \(book.title.prefix(10)) noFile", bookStart)
                    #endif
                    continue
                }
                let name = await CoverStore.makeCover(
                    fromFileAt: fileURL, bookID: book.id, format: book.format
                )
                #if DEBUG
                perfLog("local cover \(book.format.rawValue) \(book.title.prefix(10))", bookStart)
                #endif
                guard let name else { continue }
                guard let index = self.books.firstIndex(where: { $0.id == book.id }) else { continue }
                if self.books[index].coverName != name {
                    self.books[index].coverName = name
                    changed = true
                }
            }
            self?.coverTask = nil
            if changed { self?.save() }
        }
    }

    /// 服务器书后台补全：真封面 + 真实作者。
    ///
    /// 封面用 SMB range 只读 EPUB 的 ZIP 结构，一本几十 KB，不用整本下载；
    /// 同一趟顺带把 author 为空（或仍是旧占位「家庭服务器」）的 EPUB 从 OPF 的
    /// `dc:creator` 补全。串行跑（AMSMB2 的连接不是并发安全的），攒够 6 处改动
    /// 落盘一次 —— 网格里的封面会逐张从生成封面换成真封面，作者栏随之更新。
    /// 补全失败静默跳过，不阻断封面与书架流程。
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
            attemptedMetadataIDs.removeAll()
        }

        // 缺封面，或缺作者（服务器书首次建书时作者为空 / 老数据占位）都要补。
        let candidates = books.filter { book in
            guard book.originResolved == .server,
                  book.remoteShelfIdentity == identity else { return false }
            let needsCover = CoverStore.existingCoverName(for: book) == nil
                && !attemptedCoverIDs.contains(book.id)
            let needsAuthor = Self.needsServerAuthorCompletion(book)
                && !attemptedMetadataIDs.contains(book.id)
            return needsCover || needsAuthor
        }
        guard !candidates.isEmpty else { return }

        let client = SMBClient(settings: settings, password: settingsStore.password)
        serverCoverTask = Task { [weak self] in
            var changedCount = 0
            for book in candidates {
                guard let self else { return }
                var changed = false

                if CoverStore.existingCoverName(for: book) == nil,
                   !self.attemptedCoverIDs.contains(book.id) {
                    self.attemptedCoverIDs.insert(book.id)
                    if let name = await Self.extractServerCover(for: book, client: client),
                       let index = self.books.firstIndex(where: { $0.id == book.id }),
                       self.books[index].coverName != name {
                        self.books[index].coverName = name
                        changed = true
                    }
                }

                if Self.needsServerAuthorCompletion(book),
                   !self.attemptedMetadataIDs.contains(book.id) {
                    self.attemptedMetadataIDs.insert(book.id)
                    if let author = await RemoteMetadataExtractor.author(client: client, book: book),
                       let index = self.books.firstIndex(where: { $0.id == book.id }),
                       self.books[index].author != author {
                        self.books[index].author = author
                        changed = true
                    }
                }

                guard changed else { continue }
                changedCount += 1
                // 每攒够 6 处再落盘一次：原来每张封面都整库 encode + 写盘（一次 2–5ms），
                // 在首页滚动时就是连续的主线程小卡顿。界面靠 @Published 已经即时更新。
                if changedCount % 6 == 0 { self.save() }
            }
            if changedCount % 6 != 0 { self?.save() }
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

    // MARK: - Home index merge (off-main)

    /// `HomeIndex.merged` 是同步重计算（300 条记录 × 每条多个 ISO8601 解析/格式化，
    /// 实测 850ms 左右）；它属于同步组件（SidecarStore），本代理不动其实现，
    /// 但绝不能让它跑在主线程上。这里用一个串行后台队列承接全部合并：
    /// 顺序与调用顺序一致，主线程只在合并完成后发布结果。
    private static let homeMergeQueue = DispatchQueue(
        label: "bookself.home-index-merge", qos: .userInitiated
    )

    /// 与 `HomeIndex.stamp` 完全同口径（UTC、无小数秒），但复用同一个 formatter。
    private static let homeStampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private static func homeStamp(_ date: Date) -> String {
        homeStampFormatter.string(from: date)
    }

    /// 离线镜像读取（JSON 解码几毫秒）也放到后台，不在主线程读盘。
    nonisolated private static func decodeHomeIndexFile(at url: URL) -> HomeIndex? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HomeIndex.self, from: data)
    }

    /// 离线镜像 + 书架快照合并（后台队列执行）。
    private static func mergedHomeIndex(offlineURL: URL?, snapshot: HomeIndex) async -> HomeIndex {
        await withCheckedContinuation { continuation in
            homeMergeQueue.async {
                let offline = offlineURL.flatMap { decodeHomeIndexFile(at: $0) }
                continuation.resume(returning: HomeIndex.merged(offline, snapshot))
            }
        }
    }

    /// 两份内存记录合并（后台队列执行）。
    private func mergedHomeIndex(_ local: HomeIndex?, _ remote: HomeIndex?) async -> HomeIndex {
        await withCheckedContinuation { continuation in
            Self.homeMergeQueue.async {
                continuation.resume(returning: HomeIndex.merged(local, remote))
            }
        }
    }

    #if DEBUG
    /// 临时性能探针：只在 BOOKSELF_PERF_PROBE=1 时打点，定位 100ms 级主线程阻塞。
    private func perfLog(_ label: String, _ start: CFAbsoluteTime) {
        guard HomePerfCounters.enabled else { return }
        NSLog("[PERF] %@ %.1fms", label, (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }
    #endif

    /// 老版本把「家庭服务器」写进了服务器书的作者字段：启动时迁移为空。
    /// 真实作者由 `ensureServerCovers` 的后台任务从远端 OPF 补全；补全失败时
    /// 作者栏只显示来源，也绝不会出现「家庭服务器-家庭服务器」。
    private func migrateLegacyServerAuthors() {
        var changed = false
        for index in books.indices where books[index].originResolved == .server {
            if books[index].author.trimmingCharacters(in: .whitespacesAndNewlines)
                == Book.legacyServerAuthorPlaceholder {
                books[index].author = ""
                changed = true
            }
        }
        if changed { save() }
    }

    /// 服务器目录项 → 书架条目。新书作者从空串起步（真实作者交给后台元数据补全，
    /// 绝不把服务器名写进作者字段）；老数据里遗留的占位作者顺手迁移为空。
    static func remoteBook(
        for entry: RemoteEntry,
        shelfIdentity: String,
        existing: Book?
    ) -> Book {
        var book: Book
        if let existing {
            // Keep the same id and reading state when the shelf is refreshed,
            // otherwise local bookmarks/highlights (keyed by book id) vanish.
            book = existing
        } else {
            book = Book(
                title: (entry.name as NSString).deletingPathExtension,
                author: "",
                progress: 0
            )
            book.id = stableRemoteID(for: shelfIdentity + "\u{0}" + entry.path)
        }
        book.origin = .server
        book.format = entry.fileExtension == "pdf" ? .pdf : .epub
        book.remotePath = entry.path
        book.remoteSize = entry.size
        book.remoteShelfIdentity = shelfIdentity
        book.fileName = nil
        if let modified = entry.modified, existing == nil {
            book.dateAdded = modified
        }
        if book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            == Book.legacyServerAuthorPlaceholder {
            book.author = ""
        }
        return book
    }

    /// 这本书的作者是否还需要从远端 EPUB 补全：服务器 EPUB，作者为空
    /// 或仍是旧占位「家庭服务器」。PDF 不整本下载，不参与补全。
    nonisolated static func needsServerAuthorCompletion(_ book: Book) -> Bool {
        guard book.originResolved == .server, book.format == .epub else { return false }
        let author = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
        return author.isEmpty || author == Book.legacyServerAuthorPlaceholder
    }

    /// Stable across shelf refreshes and devices: the same remote path always
    /// maps to the same book id, so local bookmark/highlight keys don't reset.
    nonisolated private static func stableRemoteID(for path: String) -> UUID {
        let digest = SHA256.hash(data: Data(path.utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// 逐条解码本机书库：整份 `[Book]` 解析失败时不能让整个书架消失——先用
    /// `JSONSerialization` 取出数组，再逐条单独解码，坏的条目跳过并计数（保留其余书）。
    /// 纯解码（不碰任何实例 / UI 状态），显式 `nonisolated`：后台加载路径要在
    /// 非主线程调用它，主线程同步路径也照旧可用。
    nonisolated static func decodeBooks(from data: Data) -> (books: [Book], skipped: Int) {
        let decoder = JSONDecoder()
        if let books = try? decoder.decode([Book].self, from: data) { return (books, 0) }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let raw = object as? [Any] else { return ([], 1) }
        var books: [Book] = []
        var skipped = 0
        for element in raw {
            guard let elementData = try? JSONSerialization.data(withJSONObject: element),
                  let book = try? decoder.decode(Book.self, from: elementData) else {
                skipped += 1
                continue
            }
            books.append(book)
        }
        return (books, skipped)
    }

    private var backupURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("library.json.bak")
    }

    /// 冷启动加载。
    ///
    /// 小书库（≤ `asyncLoadThreshold`）同步解码，保证第一帧就有书、行为与旧版一致；
    /// 大书库把「读盘 + 解码 + 逐条容错」整段挪到后台线程（审计 IOS-P1-12：以前
    /// `Data(contentsOf:)` + 解码 + 迁移全在 `@MainActor` 的 `init` 里，书一多就拉长
    /// 冷启动首帧，首帧空白久了 iOS 还可能直接杀掉启动）。后台期间 `books` 为空，
    /// `isLoadingLibrary == true`，界面可以据此显示占位而不是「书库空了」。
    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > Self.asyncLoadThreshold {
            isLoadingLibrary = true
            let primary = fileURL
            let backup = backupURL
            Task.detached(priority: .userInitiated) {
                let payload = Self.readPayload(primaryURL: primary, backupURL: backup)
                await MainActor.run { [weak self] in self?.applyLoad(payload) }
            }
            return
        }
        applyLoad(Self.readPayload(primaryURL: fileURL, backupURL: backupURL))
    }

    /// 后台读盘 / 解码的产物；只带 `Sendable` 数据回主线程。
    private struct LoadPayload {
        /// `nil` = 主文件不存在或读不出来。
        var books: [Book]?
        var skipped: Int = 0
        /// 上一份良好副本（`library.json.bak`）里能解出来的书；解不出来就不填。
        var backupBooks: [Book]?
    }

    /// 读盘与解码都在后台执行（`nonisolated`）。落盘 / 归档这类副作用留给主线程。
    nonisolated private static func readPayload(primaryURL: URL, backupURL: URL) -> LoadPayload {
        var payload = LoadPayload()
        if let data = try? Data(contentsOf: primaryURL) {
            let decoded = decodeBooks(from: data)
            payload.books = decoded.books
            payload.skipped = decoded.skipped
        }
        if let data = try? Data(contentsOf: backupURL), !data.isEmpty {
            let restored = decodeBooks(from: data)
            if !restored.books.isEmpty { payload.backupBooks = restored.books }
        }
        return payload
    }

    @MainActor
    private func applyLoad(_ payload: LoadPayload) {
        isLoadingLibrary = false
        guard let decoded = payload.books else { return }   // 读不出来：保持空书架（与旧行为一致）
        if payload.skipped == 0 {
            books = Self.deduplicatedByID(decoded)
            return
        }
        if !decoded.isEmpty {
            // 部分条目损坏：保留能解出来的书，原始文件另存一份便于事后找回，
            // 再把这批好条目写回主文件（否则每次启动都要重新跳一遍坏条目）。
            archiveBrokenLibrary()
            books = Self.deduplicatedByID(decoded)
            NSLog("Bookself: 本地书库有 \(payload.skipped) 条无法解析，已跳过并归档原文件")
            save()
            return
        }
        // 整份都解不出来：先试上一份良好副本，再不行才归档成空书架。
        if let restored = payload.backupBooks {
            archiveBrokenLibrary()
            books = Self.deduplicatedByID(restored)
            NSLog("Bookself: 本地书库已从 library.json.bak 恢复 \(restored.count) 本")
            save()
            return
        }
        archiveBrokenLibrary()
        NSLog("Bookself: 本地书库解析失败（已归档，书架为空）")
    }

    private func archiveBrokenLibrary() {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let broken = fileURL.deletingLastPathComponent()
            .appendingPathComponent("library.json.broken-\(stamp)")
        // 用 copy 而不是 move：主文件在「部分损坏」时还要继续用，归档只为留证。
        try? FileManager.default.copyItem(at: fileURL, to: broken)
    }

    private func save() {
        // 后台加载没结束前绝不落盘：此刻 `books` 还是空数组，写下去等于用空书架
        // 覆盖真实 library.json（用户会看到「升级后书全没了」）。
        if isLoadingLibrary {
            NSLog("Bookself: 书库仍在后台加载，跳过本次保存")
            return
        }
        // 批量写回期间只记「脏」：出批后整库只 encode / 落盘一次（见 endBatchUpdate）。
        if batchUpdateDepth > 0 {
            batchSavePending = true
            return
        }
        do {
            let data = try JSONEncoder().encode(books)
            // 保留上一份良好副本：主文件被写坏 / 手动编辑出错时还能回退。
            // 翻页会频繁 save，所以最多每 10 分钟刷新一次，避免把写盘量翻倍。
            if shouldRotateBackup(), let previous = try? Data(contentsOf: fileURL), !previous.isEmpty {
                try? previous.write(to: backupURL, options: [.atomic])
            }
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // 磁盘满/权限问题会让「改了却没保存」变成静默数据丢失，至少留下日志痕迹。
            NSLog("Bookself: 本地书库写入失败：\(error.localizedDescription)")
        }
    }

    private func shouldRotateBackup() -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: backupURL.path)
        guard let stamp = attributes?[.modificationDate] as? Date else { return true }
        return Date().timeIntervalSince(stamp) >= 600
    }

    static var preview: LibraryStore {
        let store = LibraryStore()
        store.books = Book.samples
        return store
    }
}
