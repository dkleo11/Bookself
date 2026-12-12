import XCTest
@testable import Bookself

/// 「已读完」徽标回归测试。
///
/// 用户口径：标记为已读完的书必须显示「已读完」，不能显示 100%；
/// 取消已读完 / 另一台设备取消已读之后，也不能残留 100%。
/// 覆盖真实的 home.json 数据形态：服务器书条目（isFinished + progress=1）、
/// 本地书香快照、双端冲突合并、取消已读完。
@MainActor
final class FinishedBadgeTests: XCTestCase {

    private let identity = "smb://nas.local:445/books/Books"
    private let finishedStateKey = "bookself.finishedStateAt"
    private var savedFinishedState: [String: Any]?

    override func setUp() {
        super.setUp()
        // `LibraryStore` 把「已读完状态」修改时间单独存 UserDefaults；
        // 用例结束后恢复，避免污染同进程里的其它测试。
        savedFinishedState = UserDefaults.standard.dictionary(forKey: finishedStateKey)
    }

    override func tearDown() {
        if let savedFinishedState {
            UserDefaults.standard.set(savedFinishedState, forKey: finishedStateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: finishedStateKey)
        }
        super.tearDown()
    }

    // MARK: - Fixtures

    private func serverBook(
        _ title: String,
        progress: Double = 0,
        lastOpened: Date? = nil,
        isFinished: Bool = false,
        progressBeforeFinish: Double? = nil
    ) -> Book {
        var book = Book(title: title, author: "", progress: progress)
        book.id = UUID()
        book.origin = .server
        book.remotePath = "/Books/\(title).epub"
        book.remoteShelfIdentity = identity
        book.lastOpened = lastOpened
        book.isFinished = isFinished
        book.progressBeforeFinish = progressBeforeFinish
        return book
    }

    private func localBook(_ title: String, progress: Double) -> Book {
        var book = Book(title: title, author: "", progress: progress)
        book.id = UUID()
        book.origin = .local
        book.remotePath = nil
        return book
    }

    private func entry(
        for book: Book,
        progress: Double,
        lastOpened: Date?,
        updatedAt: Date?,
        isFinished: Bool
    ) -> HomeIndexEntry {
        let path = book.remotePath ?? "/Books/\(book.title).epub"
        return HomeIndexEntry(
            bookKey: SidecarStore.bookKey(forRelativePath: path),
            relativePath: path,
            title: book.title,
            lastOpened: lastOpened.map(HomeIndex.stamp) ?? "",
            progress: progress,
            updatedAt: (updatedAt ?? lastOpened).map(HomeIndex.stamp) ?? "",
            deviceName: "test-device",
            isFinished: isFinished
        )
    }

    private func store(with books: [Book]) -> LibraryStore {
        let store = LibraryStore()
        store.books = books
        return store
    }

    private func storedBook(_ store: LibraryStore, id: UUID) throws -> Book {
        try XCTUnwrap(store.books.first { $0.id == id })
    }

    private func sections(for store: LibraryStore, index: HomeIndex?) -> HomeShelfSections {
        HomeShelfSections.from(
            serverBooks: store.serverBooks(for: Self.testSettings),
            homeIndex: index,
            localBooks: store.localBooks
        )
    }

    private static var testSettings: ServerSettings {
        var settings = ServerSettings()
        settings.host = "nas.local"
        settings.share = "books"
        settings.username = "reader"
        settings.folderPath = "/Books"
        return settings
    }

    // MARK: - 1. 服务器书 + home.json 条目（isFinished=true, progress=1.0）

    /// 首页记录说这本书已读完（与 Android 写入的形状一致）：书架必须采纳
    /// isFinished，卡片显示「已读完」而不是 100%，并落在「已读完」分区。
    func testServerHomeEntryFinishedShowsBadge() throws {
        let book = serverBook("服务器已读完")
        let store = store(with: [book])

        let index = HomeIndex(books: [
            entry(for: book, progress: 1.0,
                  lastOpened: Date().addingTimeInterval(-3600),
                  updatedAt: Date().addingTimeInterval(-1800),
                  isFinished: true)
        ])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "服务器 home.json 的已读完状态必须被本机采纳")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(sections(for: store, index: index).finished.map(\.id), [book.id])
        XCTAssertTrue(sections(for: store, index: index).continueReading.isEmpty)
    }

    // MARK: - 2. 本地书标记已读完

    func testLocalMarkFinishedShowsBadge() throws {
        let book = localBook("本机书", progress: 0.35)
        let store = store(with: [book])

        store.markFinished(book)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished)
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(after.progressBeforeFinish ?? -1, 0.35, accuracy: 1e-9,
                       "完成前进度要能被取消已读完恢复")
    }

    /// 在末页自动完成（progress 已经是 1.0）再标记：不能再把 1.0 存成
    /// 「完成前进度」——它既不是可恢复的阅读位置，取消时还会残留 100%。
    func testMarkFinishedAtFullProgressDoesNotSnapshotHundredPercent() throws {
        let book = localBook("末页完成", progress: 1.0)
        let store = store(with: [book])

        store.markFinished(book)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished)
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertNil(after.progressBeforeFinish,
                     "100% 不是有效的完成前进度快照")
    }

    // MARK: - 3. 冲突合并：普通翻页不能冲掉更晚的已读完状态

    /// 本机 home 条目翻页更新了 lastOpened / progress，另一台设备更晚写下
    /// isFinished=true：合并后仍是已读完，且进「已读完」分区而不是继续阅读。
    func testMergedHomeIndexKeepsNewerFinishedState() throws {
        let book = serverBook("冲突合并", progress: 0.7, lastOpened: Date().addingTimeInterval(-120))
        let store = store(with: [book])

        let pagedHere = entry(for: book, progress: 0.7,
                              lastOpened: Date(), updatedAt: Date().addingTimeInterval(-600),
                              isFinished: false)
        let finishedThere = entry(for: book, progress: 0.95,
                                  lastOpened: Date().addingTimeInterval(-60),
                                  updatedAt: Date().addingTimeInterval(-300),
                                  isFinished: true)
        let merged = HomeIndex.merged(
            HomeIndex(books: [pagedHere]),
            HomeIndex(books: [finishedThere])
        )

        store.applyHomeIndex(merged, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "更晚的完成状态不能被普通翻页合并冲掉")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(sections(for: store, index: merged).finished.map(\.id), [book.id])
    }

    // MARK: - 4. 取消已读完：不能残留 100%

    /// 旧的已读完数据没有完成前进度快照（isFinished=true、progress=1.0）：
    /// 另一台设备更晚取消已读（进度已恢复到 <100%）后，本机必须回到真实进度，
    /// 而不是停在 100%。（UI 的 progressText 在 isFinished=false 时会把 1.0
    /// 渲染成「100%」。）
    func testNewerUnfinishedEntryDoesNotLeaveHundredPercent() throws {
        let lastOpened = Date().addingTimeInterval(-7200)
        let book = serverBook("旧数据已读完", progress: 1.0, lastOpened: lastOpened,
                              isFinished: true, progressBeforeFinish: nil)
        let store = store(with: [book])

        // 正常的跨端取消：条目进度是对方真实恢复出来的 <100%，updatedAt 更晚。
        let cancel = entry(for: book, progress: 0,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(),
                           isFinished: false)

        store.applyHomeIndex(HomeIndex(books: [cancel]), identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "更晚的取消已读要跨端生效")
        XCTAssertEqual(after.progress, 0.99, accuracy: 1e-9,
                       "没有有效完成前快照时按既有口径回到 99%，不能停在 100%")
        XCTAssertEqual(after.progressText, "99%")
        XCTAssertNil(after.progressBeforeFinish)
    }

    /// 100% + 未读完的条目在语义上是自相矛盾的旧状态：用户标记已读完后，
    /// 另一台设备只是打开/同步了这条 100% 记录（lastOpened 更新），不能把
    /// 徽标取消、让卡片回到 100%。本 App 读到 100% 会自动完成，取消则一定 <100%。
    func testNewerUnfinishedHundredPercentEntryKeepsFinishedBadge() throws {
        let book = serverBook("末页完成", progress: 1.0)
        let store = store(with: [book])
        store.markFinished(book)

        let staleHundred = entry(for: book, progress: 1.0,
                                 lastOpened: Date().addingTimeInterval(30),
                                 updatedAt: Date().addingTimeInterval(30),
                                 isFinished: false)
        store.applyHomeIndex(HomeIndex(books: [staleHundred]), identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "100% 未读完条目不能取消已读完徽标")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(sections(for: store, index: HomeIndex(books: [staleHundred])).finished.map(\.id),
                       [book.id])
        XCTAssertTrue(sections(for: store, index: HomeIndex(books: [staleHundred])).continueReading.isEmpty)
    }

    /// 本机书架还是未读完，但 home.json 条目只有 progress=1.0、没有 isFinished
    /// （旧客户端 / 旧记录形状）：采纳后必须变成「已读完」，不能显示 100%。
    func testUnfinishedHundredPercentEntryTurnsBookFinished() throws {
        let book = serverBook("旧记录百分百", progress: 0.6,
                              lastOpened: Date().addingTimeInterval(-7200))
        let store = store(with: [book])

        let legacy = entry(for: book, progress: 1.0,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(),
                           isFinished: false)
        let index = HomeIndex(books: [legacy])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "100% 的旧条目应采纳为已读完")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(sections(for: store, index: index).finished.map(\.id), [book.id])
    }

    /// `home.json` 里完全没有 `isFinished` 键（1.0.2 之前的记录）且 progress=1.0：
    /// 解码默认 false 不能把已读完的书分到「继续阅读」。分区按「100% 即读完」判。
    func testLegacyHomeJsonWithoutIsFinishedAtHundredPercentClassifiesFinished() throws {
        let book = serverBook("无字段旧记录", progress: 1.0,
                              lastOpened: Date().addingTimeInterval(-3600))
        let store = store(with: [book])

        let openedStamp = HomeIndex.stamp(Date().addingTimeInterval(-3600))
        let updatedStamp = HomeIndex.stamp(Date().addingTimeInterval(-1800))
        let path = book.remotePath!
        let json = """
        {"version":1,"books":[{"bookKey":"\(SidecarStore.bookKey(forRelativePath: path))",
        "relativePath":"\(path)","title":"\(book.title)",
        "lastOpened":"\(openedStamp)","progress":1.0,
        "updatedAt":"\(updatedStamp)","deviceName":"old"}],
        "updatedAt":"\(updatedStamp)"}
        """
        let index = try JSONDecoder().decode(HomeIndex.self, from: Data(json.utf8))
        XCTAssertFalse(index.books[0].isFinished, "旧 JSON 没有该键 → 解码默认未读完")

        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "100% 的旧条目不采纳成已读完会留下 100% 卡片")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(sections(for: store, index: index).finished.map(\.id), [book.id])
    }

    /// 另一台设备真的重新阅读（取消条目进度 <100%）时仍要取消已读完，
    /// 不能被「100% 即读完」的归一化误伤。
    func testUnfinishedEntryWithPartialProgressStillCancelsFinished() throws {
        let book = serverBook("真正取消", progress: 1.0,
                              lastOpened: Date().addingTimeInterval(-7200),
                              isFinished: true, progressBeforeFinish: 0.42)
        let store = store(with: [book])

        let cancel = entry(for: book, progress: 0.4,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(),
                           isFinished: false)
        store.applyHomeIndex(HomeIndex(books: [cancel]), identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0.42, accuracy: 1e-9,
                       "取消已读完要恢复完成前快照")
        XCTAssertEqual(after.progressText, "42%")
    }

    // MARK: - 5. 拉取阅读记录：100% 也必须显示已读完

    /// 记录拉取/回写是卡片进度的另一条来源：记录说 100% 时书架要补上已读完，
    /// 否则旧记录（没有 home isFinished）会让卡片一直停在 100%。
    func testApplyReadingRecordAtHundredPercentMarksFinished() throws {
        let book = serverBook("记录百分百", progress: 0.5)
        let store = store(with: [book])

        XCTAssertTrue(store.applyReadingRecord(bookID: book.id, progress: 1.0, page: 100))

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished)
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(after.progressBeforeFinish ?? -1, 0.5, accuracy: 1e-9)
    }

    func testApplyReadingRecordBelowHundredKeepsUnfinished() throws {
        let book = serverBook("记录未完成", progress: 0.5)
        let store = store(with: [book])

        XCTAssertTrue(store.applyReadingRecord(bookID: book.id, progress: 0.6, page: 60))

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progressText, "60%")
    }

    /// 在末页自动完成后点「标记为未读」：完成前快照是 1.0，同样不能残留 100%。
    func testCancelFinishedAfterAutoFinishDoesNotLeaveHundredPercent() throws {
        let book = serverBook("末页自动完成", progress: 1.0)
        let store = store(with: [book])

        store.markFinished(book)
        var finished = try storedBook(store, id: book.id)
        XCTAssertEqual(finished.progressText, "已读完")

        store.toggleFinished(finished)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0.99, accuracy: 1e-9,
                       "取消已读完不能把 1.0 当作可恢复进度")
        XCTAssertEqual(after.progressText, "99%")
        XCTAssertNil(after.progressBeforeFinish)
    }

    /// 有有效的完成前快照时，取消已读完必须精确回到那个进度（不能被 0.99 覆盖）。
    func testCancelFinishedRestoresValidSnapshot() throws {
        let book = serverBook("正常快照", progress: 0.42)
        let store = store(with: [book])

        store.markFinished(book)
        var finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(after.progressText, "42%")
    }
}
