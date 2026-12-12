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
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // 隔离：独立临时目录 + 独立 UserDefaults suite。绝不再用 `LibraryStore()`
        // 读写宿主 App 的 Documents/library.json（审查实测会被整库覆盖成夹具，
        // 280 本 → 1 本）。
        suiteName = "BookselfTests.FinishedBadge.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinishedBadgeTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    // MARK: - Fixtures

    private func serverBook(
        _ title: String,
        progress: Double = 0,
        pageCount: Int = 0,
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
        book.pageCount = pageCount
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
        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        // 默认假记录写入器：测试绝不写宿主 App 的 Documents/Records。
        // 需要断言「取消把 <1 写回记录」的用例自己替换。
        store.cancelRecordWriter = { _, _, _ in }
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
    /// 另一台设备更晚取消已读（条目带着恢复出来的真实 40%）后，本机必须回到
    /// 40%，而不是停在 100%，也不是旧实现固定的 99%。
    ///
    /// 旧语义（无快照 → 0.99）已废弃：审查判定它让「取消已读完」比直接重开
    /// 更靠近书末，且与「重新阅读从第一页」的产品语义相反；远端条目自己的
    /// <1 进度才是取消方的真实位置。
    func testNewerUnfinishedEntryDoesNotLeaveHundredPercent() throws {
        let lastOpened = Date().addingTimeInterval(-7200)
        let book = serverBook("旧数据已读完", progress: 1.0, lastOpened: lastOpened,
                              isFinished: true, progressBeforeFinish: nil)
        let store = store(with: [book])

        // 正常的跨端取消：条目进度是对方真实恢复出来的 <100%，updatedAt 更晚。
        let cancel = entry(for: book, progress: 0.4,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(),
                           isFinished: false)

        store.applyHomeIndex(HomeIndex(books: [cancel]), identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "更晚的取消已读要跨端生效")
        XCTAssertEqual(after.progress, 0.4, accuracy: 1e-9,
                       "远端取消带来的真实 <100% 进度必须生效，不能被 hasAuthority 丢弃")
        XCTAssertEqual(after.progressText, "40%")
        XCTAssertNil(after.progressBeforeFinish)
    }

    /// 100% + 未读完的条目在语义上是自相矛盾的旧状态：用户标记已读完后，
    /// 另一台设备只是打开/同步了这条 100% 记录（lastOpened 更新），不能把
    /// 徽标取消、让卡片回到 100%。本 App 读到 100% 会自动完成，取消则一定 <100%。
    /// 归一化要求总页数已知（本用例 pageCount=200）；pageCount=0 的伪 100% 由
    /// P1-3 用例锁定为不归一化。
    func testNewerUnfinishedHundredPercentEntryKeepsFinishedBadge() throws {
        let book = serverBook("末页完成", progress: 1.0, pageCount: 200)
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
    /// （旧客户端 / 旧记录形状），且总页数已知：采纳后必须变成「已读完」，
    /// 不能显示 100%。pageCount=0 的护栏见下方 P1-3 用例。
    func testUnfinishedHundredPercentEntryTurnsBookFinished() throws {
        let book = serverBook("旧记录百分百", progress: 0.6, pageCount: 200,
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

    /// `home.json` 里完全没有 `isFinished` 键（1.0.2 之前的记录）且 progress=1.0、
    /// 总页数已知：解码默认 false 不能把已读完的书分到「继续阅读」。
    /// 分区按「100% 即读完」判（pageCount=0 时按 isFinished 判）。
    func testLegacyHomeJsonWithoutIsFinishedAtHundredPercentClassifiesFinished() throws {
        let book = serverBook("无字段旧记录", progress: 1.0, pageCount: 200,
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
    /// 不能被「100% 即读完」的归一化误伤。恢复位置采用取消条目自己的真实
    /// 进度（0.4），而不是本机更旧的完成前快照（0.42）。
    func testUnfinishedEntryWithPartialProgressStillCancelsFinished() throws {
        let book = serverBook("真正取消", progress: 1.0, pageCount: 200,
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
        XCTAssertEqual(after.progress, 0.4, accuracy: 1e-9,
                       "跨端取消优先采用条目自己的真实进度")
        XCTAssertEqual(after.progressText, "40%")
    }

    // MARK: - 5. 拉取阅读记录：100% 也必须显示已读完

    /// 记录拉取/回写是卡片进度的另一条来源：记录说 100% 时书架要补上已读完，
    /// 否则旧记录（没有 home isFinished）会让卡片一直停在 100%。
    func testApplyReadingRecordAtHundredPercentMarksFinished() throws {
        let book = serverBook("记录百分百", progress: 0.5, pageCount: 200)
        let store = store(with: [book])

        XCTAssertTrue(store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 200,
            recordUpdatedAt: Date()
        ))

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

    /// 在末页自动完成后点「标记为未读」：完成前快照是 1.0（无效），并且没有任何
    /// 可恢复位置。旧实现的 99% 已废弃——没有任何真实位置时回到第一页，
    /// 绝不能停在 100% 或 99% 再打开落末页。
    func testCancelFinishedAfterAutoFinishDoesNotLeaveHundredPercent() throws {
        let book = serverBook("末页自动完成", progress: 1.0)
        let store = store(with: [book])

        store.markFinished(book)
        var finished = try storedBook(store, id: book.id)
        XCTAssertEqual(finished.progressText, "已读完")

        store.toggleFinished(finished)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0, accuracy: 1e-9,
                       "没有有效可恢复位置时从头开始，不能退回 99%")
        XCTAssertEqual(after.progressText, "未读")
        XCTAssertNil(after.progressBeforeFinish)
    }

    /// 末页自动完成：`persistPageProgress` 先写 1.0 再 markFinished。传入上一页
    /// 真实进度的快照必须能恢复，不能因为当前进度已是 1.0 而丢掉。
    func testMarkFinishedCapturesPreviousProgressFromReader() throws {
        let book = serverBook("末页前一页", progress: 0.995, pageCount: 200)
        let store = store(with: [book])

        // ReaderView: markOpened(progress: 1.0) → markFinished(previousProgress: 0.995)
        store.markOpened(book, progress: 1.0)
        store.markFinished(book, previousProgress: 0.995)

        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        XCTAssertEqual(finished.progressBeforeFinish ?? -1, 0.995, accuracy: 1e-9)

        store.toggleFinished(finished)
        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0.995, accuracy: 1e-9,
                       "取消已读完必须回到自动完成前的最后阅读位置")
        XCTAssertEqual(after.progressText, "99%")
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

    // MARK: - 6. P0：取消必须写回记录，重开不能反杀

    /// P0-1 回归：标记已读完 → 取消 → 重开。
    ///
    /// - 取消必须把 <1 的新进度（含页码）写回阅读记录，取消才是持久事实；
    /// - 一条写在取消之前的 100% 记录（本机待重试旧副本 / 另一台设备还没拉
    ///   到取消）重放时不能再把书变回已读完，也不能把进度改回 100%；
    /// - 重开书停在取消后的进度，不显示已读完。
    func testCancelFinishedThenReopenKeepsCancelledProgress() throws {
        let book = serverBook("取消后重开", progress: 0.42, pageCount: 100)
        let store = store(with: [book])
        var cancelledWrite: (progress: Double, page: Int?)?
        store.cancelRecordWriter = { _, progress, page in
            cancelledWrite = (progress, page)
        }

        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        XCTAssertEqual(finished.progressBeforeFinish ?? -1, 0.42, accuracy: 1e-9)

        store.toggleFinished(finished)
        let cancelled = try storedBook(store, id: book.id)
        XCTAssertFalse(cancelled.isFinished, "取消必须立即生效")
        XCTAssertEqual(cancelled.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(cancelled.progressText, "42%")
        XCTAssertNil(cancelled.progressBeforeFinish)

        let write = try XCTUnwrap(cancelledWrite, "取消必须把新进度写回阅读记录")
        XCTAssertEqual(write.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(write.page, 42, "页码要按取消后的进度换算，不能留末页")

        // 重开：记录同步先读到的仍是取消前那条 progress=1.0（updatedAt 早于取消）。
        let staleStamp = Date().addingTimeInterval(-3600)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            touchLastOpened: true, recordUpdatedAt: staleStamp
        )
        let reopened = try storedBook(store, id: book.id)
        XCTAssertFalse(reopened.isFinished, "取消后重开仍不能显示已读完")
        XCTAssertEqual(reopened.progress, 0.42, accuracy: 1e-9, "仍停在取消后的进度")
        XCTAssertEqual(reopened.progressText, "42%")
        XCTAssertNotNil(reopened.lastOpened, "打开书仍要刷新最近打开")

        // 取消写回的那条 <1 记录重放：保持取消状态与同一进度。
        store.applyReadingRecord(
            bookID: book.id, progress: 0.42, page: 42,
            recordUpdatedAt: Date()
        )
        let replayed = try storedBook(store, id: book.id)
        XCTAssertFalse(replayed.isFinished)
        XCTAssertEqual(replayed.progress, 0.42, accuracy: 1e-9)
    }

    /// 取消之后又收到一条更晚的真实 100% 记录（用户后来确实读完了）：必须采纳，
    /// 且完成状态时间取记录自己的 updatedAt。若仍用同步时刻 Date() 伪造，随后
    /// 一条「比记录更早、但比取消更晚」的远端取消就会把这份真实完成错误覆盖。
    func testNewerHundredPercentRecordUsesRecordTimestamp() throws {
        let book = serverBook("记录完成时间", progress: 0.5, pageCount: 200)
        let store = store(with: [book])
        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)

        let recordTime = Date().addingTimeInterval(120)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 200,
            recordUpdatedAt: recordTime
        )
        let afterRecord = try storedBook(store, id: book.id)
        XCTAssertTrue(afterRecord.isFinished, "比本机取消更晚的 100% 记录是真实的重新完成")
        XCTAssertEqual(afterRecord.progress, 1.0, accuracy: 1e-9)

        // 一条比 recordTime 更早（但比取消更晚）的远端取消：不能覆盖这份完成。
        let earlierCancelAt = Date().addingTimeInterval(60)
        let earlierCancel = entry(for: book, progress: 0.3,
                                  lastOpened: earlierCancelAt,
                                  updatedAt: earlierCancelAt, isFinished: false)
        store.applyHomeIndex(HomeIndex(books: [earlierCancel]), identity: identity)

        let final = try storedBook(store, id: book.id)
        XCTAssertTrue(final.isFinished, "更早的远端取消不能覆盖记录里更晚的完成时间")
        XCTAssertEqual(final.progress, 1.0, accuracy: 1e-9)
    }

    /// P1-3：总页数未知（pageCount=0）时 100% 可能只是 0 页 / 占位页算出来的
    /// 伪值，不能归一化成已读完；首页分区与记录回写两条路径都仍按 isFinished
    /// 判定。影响面：审查实测 186 本（132 EPUB + 54 PDF）升级后保持
    /// 「继续阅读 · 100%」，直到有真实页数证据。
    func testHundredPercentWithoutKnownPageCountIsNotNormalized() throws {
        let book = serverBook("伪百分百", progress: 0.6) // pageCount = 0
        let store = store(with: [book])

        let legacy = entry(for: book, progress: 1.0,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(), isFinished: false)
        let index = HomeIndex(books: [legacy])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "pageCount=0 的 100% 不能证明读到末页")
        XCTAssertEqual(after.progressText, "100%")
        let sections = self.sections(for: store, index: index)
        XCTAssertTrue(sections.finished.isEmpty, "伪 100% 不能进已读完分区")
        XCTAssertEqual(sections.continueReading.map(\.id), [book.id])

        // 记录回写路径同样不能归一化。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: Date()
        )
        XCTAssertFalse(try storedBook(store, id: book.id).isFinished,
                       "pageCount=0 时记录里的 100% 也不能补已读完")
    }

    /// P2：0.995–0.999 还没进「已读完」区，显示 100% 会让用户看到
    /// 「100% 却不算读完」的矛盾；百分比改为向下取整。
    func testNearHundredProgressTextTruncatesTo99Percent() {
        XCTAssertEqual(Book(title: "接近完成", author: "", progress: 0.99684).progressText, "99%")
        XCTAssertEqual(Book(title: "接近完成", author: "", progress: 0.999).progressText, "99%")
        XCTAssertEqual(Book(title: "正常", author: "", progress: 0.42).progressText, "42%")
    }
}
