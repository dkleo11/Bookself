import XCTest
@testable import Bookself

/// 首页分区跟随「当前激活服务器的 home.json」的契约（与 Android `HomeShelf.kt`
/// 的判据、排序逐条对应）：
///
/// - 记录缺失时退回书架快照，绝不因为 home.json 不存在就显示假空态；
/// - 有记录（离线镜像 / 服务器 home.json）时以记录为准，即使和本机 Book 字段不一致；
/// - 切换服务器三个服务器分区整组替换，本机分区不变；
/// - home.json 存在但没有某本书的条目 → 视为「从未打开」，进待读；
/// - home.json 里残留的已删除书条目直接忽略（点不开的书不能出现在首页）。
@MainActor
final class HomeShelfSectionsTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // 隔离：独立临时目录 + 独立 UserDefaults suite。本套件也会构造
        // LibraryStore 并触发写盘，绝不能再落到宿主 App 的 library.json。
        suiteName = "BookselfTests.HomeShelfSections.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomeShelfSectionsTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    private func makeStore() -> LibraryStore {
        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        store.cancelRecordWriter = { _, _, _ in }
        return store
    }

    // MARK: - Fixtures

    private func settings(_ id: String, host: String, share: String, folder: String = "/books") -> ServerSettings {
        var settings = ServerSettings()
        settings.profileID = id
        settings.name = id
        settings.host = host
        settings.share = share
        settings.username = "reader"
        settings.folderPath = folder
        return settings
    }

    private func serverBook(
        _ title: String,
        path: String,
        identity: String,
        progress: Double = 0,
        lastOpened: Date? = nil,
        isFinished: Bool = false
    ) -> Book {
        var book = Book(title: title, author: "作者", progress: progress)
        book.origin = .server
        book.remotePath = path
        book.remoteShelfIdentity = identity
        book.lastOpened = lastOpened
        book.isFinished = isFinished
        return book
    }

    private func entry(
        path: String,
        progress: Double,
        lastOpened: Date? = nil,
        updatedAt: Date? = nil,
        isFinished: Bool = false
    ) -> HomeIndexEntry {
        HomeIndexEntry(
            bookKey: SidecarStore.bookKey(forRelativePath: path),
            relativePath: path,
            title: "书",
            lastOpened: lastOpened.map(HomeIndex.stamp) ?? "",
            progress: progress,
            updatedAt: (updatedAt ?? lastOpened).map(HomeIndex.stamp) ?? "",
            deviceName: "test-device",
            isFinished: isFinished
        )
    }

    // MARK: - 1. home.json 缺失：回退书架快照

    func testMissingHomeIndexFallsBackToShelfSnapshot() {
        let continuing = serverBook("在读", path: "/在读.epub", identity: "id",
                                    progress: 0.42, lastOpened: t0)
        let unread = serverBook("未读", path: "/未读.epub", identity: "id")
        let done = serverBook("读完", path: "/读完.epub", identity: "id",
                              progress: 1, lastOpened: t0.addingTimeInterval(-600), isFinished: true)

        let sections = HomeShelfSections.from(
            serverBooks: [continuing, unread, done],
            homeIndex: nil,
            localBooks: []
        )

        XCTAssertEqual(sections.continueReading.map(\.id), [continuing.id],
                       "没有 home.json 时按书架快照的进度进继续阅读，不能全部当成待读")
        XCTAssertEqual(sections.wantToRead.map(\.id), [unread.id])
        XCTAssertEqual(sections.finished.map(\.id), [done.id],
                       "没有 home.json 时按书架快照的 isFinished 进已读完")
    }

    /// 记录文件存在但内容为空（服务器返回空目录）时，书架上还有书就不能显示空态。
    func testEmptyHomeIndexDoesNotHideShelfBooks() {
        let book = serverBook("书架上的书", path: "/书.epub", identity: "id")

        let sections = HomeShelfSections.from(
            serverBooks: [book],
            homeIndex: HomeIndex(books: []),
            localBooks: []
        )

        XCTAssertFalse(sections.isEmpty)
        XCTAssertEqual(sections.wantToRead.map(\.id), [book.id])
    }

    // MARK: - 2. 记录优先于书架快照（离线镜像 / 服务器 home.json）

    func testHomeRecordWinsOverShelfSnapshot() {
        // 本机 Book 还留着旧的 66%，但服务器记录说这本书进度是 0（从未打开）。
        let book = serverBook("本机显示在读", path: "/书.epub", identity: "id",
                              progress: 0.66, lastOpened: t0)
        let record = HomeIndex(books: [entry(path: "/书.epub", progress: 0)])

        let sections = HomeShelfSections.from(
            serverBooks: [book],
            homeIndex: record,
            localBooks: []
        )

        XCTAssertTrue(sections.continueReading.isEmpty,
                      "记录说没读过（进度 0）时，不能被本机书架快照的 66% 盖回去")
        XCTAssertEqual(sections.wantToRead.map(\.id), [book.id])
    }

    func testHomeRecordFinishedStateWinsOverBookField() {
        // 本机最后一次打开是 t0，远端完成状态写于 t0+120（之后本机没有再打开）：
        // 本机书架快照的 isFinished=false 是旧值，首页 / 书库以记录为准。
        // （本机仍在重读 0<progress<1 且最后打开不早于条目的冲突见 FinishedBadgeTests 的
        // `testHomeShelfSectionsKeepLocalRereadingAgainstHundredEntry`。）
        let book = serverBook("本机未标完成", path: "/书.epub", identity: "id",
                              progress: 0.5, lastOpened: t0)
        let record = HomeIndex(books: [
            entry(path: "/书.epub", progress: 1, lastOpened: t0.addingTimeInterval(120),
                  updatedAt: t0.addingTimeInterval(120), isFinished: true)
        ])

        let sections = HomeShelfSections.from(
            serverBooks: [book],
            homeIndex: record,
            localBooks: []
        )

        XCTAssertEqual(sections.finished.map(\.id), [book.id],
                       "home.json 标记已读完时，本机 Book.isFinished=false 不能覆盖记录")
        XCTAssertTrue(sections.continueReading.isEmpty)
    }

    // MARK: - 3. 切换激活服务器：服务器分区整组变化，本机分区不变

    @MainActor
    func testSwitchingServerSwapsServerSectionsAndKeepsLocalSection() {
        let serverA = settings("A", host: "nas-a.example", share: "booksA")
        let serverB = settings("B", host: "nas-b.example", share: "booksB")
        let identityA = ReaderSyncCoordinator.identity(for: serverA)
        let identityB = ReaderSyncCoordinator.identity(for: serverB)

        let aContinue = serverBook("A 在读", path: "/a-在读.epub", identity: identityA,
                                   progress: 0.4, lastOpened: t0)
        let aUnread = serverBook("A 待读", path: "/a-待读.epub", identity: identityA)
        let bFinished = serverBook("B 读完", path: "/b-读完.epub", identity: identityB,
                                   progress: 1, lastOpened: t0, isFinished: true)
        let bUnread = serverBook("B 待读", path: "/b-待读.epub", identity: identityB)
        var local = Book(title: "本机书", author: "")
        local.origin = .local
        local.progress = 0.3
        local.lastOpened = t0

        let store = makeStore()
        store.books = [aContinue, aUnread, bFinished, bUnread, local]

        // 与 activeServerChanged() 相同的链路：读这台服务器的离线镜像 + 书架快照并发布。
        store.reloadHomeIndex(for: serverA)
        XCTAssertTrue(store.homeIndexReady)
        let sectionsA = store.homeSections(for: serverA, homeIndex: store.homeIndex)

        XCTAssertEqual(sectionsA.continueReading.map(\.id), [aContinue.id])
        XCTAssertEqual(sectionsA.wantToRead.map(\.id), [aUnread.id])
        XCTAssertTrue(sectionsA.finished.isEmpty, "A 服务器自己的已读完分区为空")
        XCTAssertEqual(sectionsA.local.map(\.id), [local.id], "本机分区固定，不随服务器变化")

        store.reloadHomeIndex(for: serverB)
        let sectionsB = store.homeSections(for: serverB, homeIndex: store.homeIndex)

        XCTAssertTrue(sectionsB.continueReading.isEmpty, "切到 B 后 A 的继续阅读必须整组消失")
        XCTAssertEqual(sectionsB.wantToRead.map(\.id), [bUnread.id])
        XCTAssertEqual(sectionsB.finished.map(\.id), [bFinished.id])
        XCTAssertEqual(sectionsB.local.map(\.id), [local.id], "本机分区固定，不随服务器变化")

        // 两台服务器的分区完全不重叠：切换是整组替换，不是把两台的书混在一起。
        let idsA = Set((sectionsA.continueReading + sectionsA.wantToRead + sectionsA.finished).map(\.id))
        let idsB = Set((sectionsB.continueReading + sectionsB.wantToRead + sectionsB.finished).map(\.id))
        XCTAssertTrue(idsA.isDisjoint(with: idsB))
    }

    // MARK: - 4. home.json 里没有条目 = 从未打开（待读）

    func testBookWithoutEntryIsTreatedAsUnread() {
        // 本机 Book 有 80% 进度，但当前服务器的 home.json 里根本没有它的条目。
        let book = serverBook("书架上有进度", path: "/书.epub", identity: "id",
                              progress: 0.8, lastOpened: t0)
        let other = entry(path: "/别的.epub", progress: 0.5, lastOpened: t0)
        let record = HomeIndex(books: [other])

        let sections = HomeShelfSections.from(
            serverBooks: [book],
            homeIndex: record,
            localBooks: []
        )

        XCTAssertTrue(sections.continueReading.isEmpty,
                      "home.json 存在但没有这本书的条目 = 从未打开，不能按 Book.progress 算继续阅读")
        XCTAssertEqual(sections.wantToRead.map(\.id), [book.id])
    }

    // MARK: - 5. 已删除书的残留条目忽略

    func testResidualEntryForDeletedBookIsIgnored() {
        let kept = serverBook("还在", path: "/还在.epub", identity: "id",
                              progress: 0.5, lastOpened: t0)
        let record = HomeIndex(books: [
            entry(path: "/还在.epub", progress: 0.5, lastOpened: t0),
            // 书已经从服务器书架删掉，但 home.json 还留着它的记录。
            entry(path: "/已删除.epub", progress: 0.9, lastOpened: t0.addingTimeInterval(999)),
        ])

        let sections = HomeShelfSections.from(
            serverBooks: [kept],
            homeIndex: record,
            localBooks: []
        )

        XCTAssertEqual(sections.allBooks.map(\.id), [kept.id],
                       "不在当前服务器书架上的条目无法打开，必须跳过")
        XCTAssertFalse(sections.allBooks.contains { $0.remotePath == "/已删除.epub" })
    }

    // MARK: - 排序

    func testContinueReadingSortedByLastOpenedDescending() {
        let older = serverBook("旧", path: "/旧.epub", identity: "id",
                               progress: 0.2, lastOpened: t0.addingTimeInterval(-3600))
        let newer = serverBook("新", path: "/新.epub", identity: "id",
                               progress: 0.6, lastOpened: t0)
        let record = HomeIndex(books: [
            entry(path: "/旧.epub", progress: 0.2, lastOpened: t0.addingTimeInterval(-3600)),
            entry(path: "/新.epub", progress: 0.6, lastOpened: t0),
        ])

        let sections = HomeShelfSections.from(serverBooks: [older, newer], homeIndex: record, localBooks: [])

        XCTAssertEqual(sections.continueReading.map(\.id), [newer.id, older.id])
    }

    func testFinishedSortedByStateUpdatedAtDescending() {
        let finishedEarlier = serverBook("早读完", path: "/早.epub", identity: "id",
                                         progress: 1, lastOpened: t0,
                                         isFinished: true)
        let finishedLater = serverBook("晚读完", path: "/晚.epub", identity: "id",
                                       progress: 1, lastOpened: t0.addingTimeInterval(-999),
                                       isFinished: true)
        let record = HomeIndex(books: [
            entry(path: "/早.epub", progress: 1, lastOpened: t0,
                  updatedAt: t0.addingTimeInterval(60), isFinished: true),
            entry(path: "/晚.epub", progress: 1, lastOpened: t0.addingTimeInterval(-999),
                  updatedAt: t0.addingTimeInterval(600), isFinished: true),
        ])

        let sections = HomeShelfSections.from(
            serverBooks: [finishedEarlier, finishedLater],
            homeIndex: record,
            localBooks: []
        )

        XCTAssertEqual(sections.finished.map(\.id), [finishedLater.id, finishedEarlier.id],
                       "已读完按完成状态 updatedAt 倒序，不看 lastOpened")
    }

    // MARK: - 离线镜像读取（LibraryStore 链路）

    @MainActor
    func testReloadReadsOfflineMirrorFileForActiveServer() throws {
        let server = settings("Mirror", host: "mirror.example", share: "books")
        let identity = ReaderSyncCoordinator.identity(for: server)
        let mirror = HomeIndex(books: [
            entry(path: "/镜像.epub", progress: 0.75, lastOpened: t0)
        ])
        let url = CoverStore.documentsDirectory
            .appendingPathComponent("Records", isDirectory: true)
            .appendingPathComponent("Home", isDirectory: true)
            .appendingPathComponent(ReaderSyncCoordinator.directoryName(for: identity) + ".json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(mirror).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        let store = makeStore()
        // 不塞书架书：用镜像单独验证「读的是这台的离线镜像」这条链路，
        // 也避免派生落库回写真实 library.json。
        store.books = []
        store.reloadHomeIndex(for: server)

        XCTAssertTrue(store.homeIndexReady)
        XCTAssertEqual(store.homeIndex?.books.map(\.bookKey), mirror.books.map(\.bookKey),
                       "切换 / 启动时必须优先读这台服务器的离线镜像")
        XCTAssertEqual(store.homeIndex?.books.first?.progress ?? -1, 0.75, accuracy: 0.0001)
    }

    // MARK: - 服务器「成功列出 0 本书」

    /// 共享重挂 / 权限抖动会成功返回 0 条：第一次空列表必须保留上次的书架
    /// （一次就清空等于整库消失），连续第二次才采纳。
    func testFirstEmptyListingKeepsShelfAndSecondAdopts() {
        var guardState = RemoteShelfEmptyListingGuard()
        XCTAssertFalse(guardState.shouldAdopt(previousCount: 5, newCount: 0),
                       "第一次成功返回 0 本不能清空书架")
        XCTAssertTrue(guardState.shouldAdopt(previousCount: 5, newCount: 0),
                      "连续第二次仍为 0 本才确认真的清空了")
    }

    /// 中途只要有一次列出书，连续计数就归零：/tmp 抖动不该累积成「确认清空」。
    func testNonEmptyListingResetsEmptyStreak() {
        var guardState = RemoteShelfEmptyListingGuard()
        XCTAssertFalse(guardState.shouldAdopt(previousCount: 3, newCount: 0))
        XCTAssertTrue(guardState.shouldAdopt(previousCount: 3, newCount: 4))
        XCTAssertFalse(guardState.shouldAdopt(previousCount: 4, newCount: 0))
    }

    /// 书架本来就是空的：没有可保护的内容，也没有「书消失」的观感，直接采纳。
    func testEmptyListingOnEmptyShelfIsAdoptedImmediately() {
        var guardState = RemoteShelfEmptyListingGuard()
        XCTAssertTrue(guardState.shouldAdopt(previousCount: 0, newCount: 0))
    }

    /// 新文件夹 / 换服务器：previousCount 为 0 时不该拦（用户就是来看新目录的）。
    func testNewFolderEmptyListingDoesNotWarn() {
        var guardState = RemoteShelfEmptyListingGuard()
        XCTAssertTrue(guardState.shouldAdopt(previousCount: 0, newCount: 0))
        XCTAssertTrue(guardState.shouldAdopt(previousCount: 0, newCount: 2))
    }
}
