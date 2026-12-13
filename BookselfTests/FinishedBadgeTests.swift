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

    /// 取消之后又收到一条更晚的**真实完成事件**记录（用户后来确实读完了）：必须采纳，
    /// 且完成状态时间取记录自己的 `finishedChangedAt`（不是同步时刻 Date()）。
    /// 没有完成事件时间的 1.0 一律按陈旧处理（见后一条用例），所以真实完成必须带事件时间。
    func testNewerHundredPercentRecordUsesRecordTimestamp() throws {
        let book = serverBook("记录完成时间", progress: 0.5, pageCount: 200)
        let store = store(with: [book])
        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)

        let recordTime = Date().addingTimeInterval(120)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 200,
            recordUpdatedAt: recordTime,
            recordFinishedAt: recordTime
        )
        let afterRecord = try storedBook(store, id: book.id)
        XCTAssertTrue(afterRecord.isFinished, "比本机取消更晚的真实完成事件是重新完成")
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

    /// P0-1：真实用户形态 —— 186 本 `progress=1.0 && isFinished=false` 全部
    /// `pageCount=0`，但有 `lastOpened`（186/186 都有）。口径：100% 一律视为
    /// 已读完；只有「0 页且从未打开」才排除。首页分区与记录回写两条路径都必须
    /// 把这批书归进「已读完」，而不是继续「继续阅读 · 100%」。
    func testHundredPercentWithoutPageCountButOpenedIsNormalized() throws {
        // 与真实数据同形：pageCount=0、lastOpened 有值、isFinished=false。
        let book = serverBook("真书百分百", progress: 1.0,
                             lastOpened: Date().addingTimeInterval(-600))
        let store = store(with: [book])

        let legacy = entry(for: book, progress: 1.0,
                           lastOpened: Date().addingTimeInterval(-600),
                           updatedAt: Date(), isFinished: false)
        let index = HomeIndex(books: [legacy])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "pageCount=0 不是门槛：有 lastOpened 的 100% 就是已读完")
        XCTAssertEqual(after.progressText, "已读完")
        let sections = self.sections(for: store, index: index)
        XCTAssertEqual(sections.finished.map(\.id), [book.id])
        XCTAssertTrue(sections.continueReading.isEmpty)

        // 记录回写路径同样归一（186 本 records 也都是 100%）。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: Date()
        )
        XCTAssertTrue(try storedBook(store, id: book.id).isFinished,
                      "pageCount=0 时记录里的 100% 也要补已读完")
    }

    /// 真实书库形态的批量验证：132 EPUB + 54 PDF，全部 `pageCount=0`、
    /// `progress=1.0`、`isFinished=false`、每本都有 `lastOpened` 与 home 条目。
    /// 应用 home 记录后 186/186 必须进「已读完」，继续阅读分区清空。
    func testRealShapeOfHundredEightySixHundredPercentBooksAllFinish() throws {
        let now = Date()
        var books: [Book] = []
        var entries: [HomeIndexEntry] = []
        for index in 0..<186 {
            let format: BookFormat = index < 132 ? .epub : .pdf
            var book = Book(title: "书 \(index)", author: "")
            book.id = UUID()
            book.origin = .server
            book.remotePath = "/Books/书-\(index).\(format.rawValue)"
            book.remoteShelfIdentity = identity
            book.format = format
            book.pageCount = 0
            book.progress = 1.0
            book.isFinished = false
            book.lastOpened = now.addingTimeInterval(-Double(index + 60))
            books.append(book)
            entries.append(entry(
                for: book, progress: 1.0,
                lastOpened: now.addingTimeInterval(-Double(index + 60)),
                updatedAt: now.addingTimeInterval(-Double(index + 60)),
                isFinished: false
            ))
        }

        let store = store(with: books)
        let index = HomeIndex(books: entries)
        store.applyHomeIndex(index, identity: identity)

        XCTAssertEqual(store.books.filter(\.isFinished).count, 186,
                       "186 本真实形态的书必须全部变成已读完")
        XCTAssertEqual(store.books.filter { $0.progressText == "已读完" }.count, 186)
        let sections = self.sections(for: store, index: index)
        XCTAssertEqual(sections.finished.count, 186)
        XCTAssertTrue(sections.continueReading.isEmpty,
                      "100%/未读完的 186 本不能再留在「继续阅读」")
    }

    /// 唯一排除项：0 页且从未打开（`pageCount=0 && lastOpened=nil`）的占位 100%
    /// 没有任何打开证据，仍按 isFinished 判定，绝不归一成已读完。
    func testHundredPercentWithoutPageCountAndNeverOpenedStaysUnfinished() throws {
        let book = serverBook("占位百分百", progress: 1.0) // pageCount=0, lastOpened=nil
        let store = store(with: [book])

        let placeholder = entry(for: book, progress: 1.0, lastOpened: nil,
                                updatedAt: nil, isFinished: false)
        let index = HomeIndex(books: [placeholder])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "0 页且从未打开的 100% 是占位数据")
        XCTAssertEqual(after.progressText, "99%", "接近 100% 但未读完：显示 99%，不显示 100%")
        let sections = self.sections(for: store, index: index)
        XCTAssertTrue(sections.finished.isEmpty)
        XCTAssertEqual(sections.continueReading.map(\.id), [book.id])
    }

    // MARK: - 7. P0-2：真实打开链路（记录 → 恢复落页 → markOpened → 卡片）

    /// 取消已读完后重开：服务器还残留旧 100% 记录，走**真实打开链路**
    /// `loadReadingRecord` 的 pending 裁决 → `ReaderOpenRestore.plan` →
    /// `ReaderOpenRestore.adoptRestoredPage`（生产 `adoptRestoredPage` 的同一实现）
    /// → 下一次翻页。卡片不能回 100%，翻页也不能提前自动完成。
    func testCancelThenReopenThroughRestoreChainKeepsCanceledProgress() throws {
        let book = serverBook("取消后真实重开", progress: 0.42) // pageCount=0, 与 186 本同形
        let store = store(with: [book])

        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        store.toggleFinished(finished)

        let cancelled = try storedBook(store, id: book.id)
        XCTAssertFalse(cancelled.isFinished, "取消必须立即生效")
        XCTAssertEqual(cancelled.progress, 0.42, accuracy: 1e-9)
        let cancelTime = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))

        // 服务器旧记录：progress=1.0、末页 page、updatedAt 早于取消。
        let stale = BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: book.remotePath!),
            relativePath: book.remotePath!,
            title: book.title,
            progress: 1.0,
            locator: "ep:last",
            page: 100,
            updatedAt: cancelTime.addingTimeInterval(-3600)
        )
        // 本机取消写出的 pending（真实坐标：<1 进度、事件时间=取消时刻）。
        var pendingRecord = stale
        pendingRecord.progress = 0.42
        pendingRecord.page = nil
        pendingRecord.locator = nil
        pendingRecord.finishedChangedAt = cancelTime
        pendingRecord.updatedAt = cancelTime
        let pending = PendingEdit(
            record: pendingRecord,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelTime
        )

        // 1) loadReadingRecord 的裁决：取消 pending 的标量优先于服务器旧 1.0。
        let opened = SidecarStore.openingRecordForPending(
            pending, remote: stale, localCancelledAt: cancelTime
        )
        XCTAssertEqual(opened.progress, 0.42, accuracy: 1e-9,
                       "刚取消的本机 pending 不能被服务器旧 1.0 覆盖 (P0-2)")
        XCTAssertNil(opened.page, "旧末页页码必须丢弃")

        // 2) ReaderView.applyRecord 的恢复计划：识别 stale 旧 100%，改用取消进度。
        let plan = ReaderOpenRestore.plan(
            record: opened, localBook: cancelled, cancellationStateAt: cancelTime
        )
        XCTAssertTrue(plan.suppressRestoreWrite)
        XCTAssertEqual(plan.progress, 0.42, accuracy: 1e-9)
        XCTAssertNil(plan.pageNumber)
        XCTAssertNil(plan.locator)

        // 3) 分页完成后落页：100 页排版按 42% 落到第 41 页（下标 41），不是末页。
        let page = ReaderPageLogic.resolveRestoredPage(
            pageNumber: plan.pageNumber,
            progress: plan.progress,
            pageCount: 100,
            locatorPage: nil
        )
        XCTAssertEqual(page, 41)

        // 4) 生产 adoptRestoredPage 实现：程序化落页不写书架进度。
        ReaderOpenRestore.adoptRestoredPage(
            library: store, book: cancelled,
            index: page, pageCount: 100,
            suppressRestoreWrite: plan.suppressRestoreWrite
        )
        let afterRestore = try storedBook(store, id: book.id)
        XCTAssertFalse(afterRestore.isFinished, "重开落页绝不能把取消翻回已读完")
        XCTAssertEqual(afterRestore.progress, 0.42, accuracy: 1e-9,
                       "旧 100% 记录不能把卡片写回 100%")
        XCTAssertEqual(afterRestore.progressText, "42%")

        // 5) 重开后用户真的翻一页：保持未读完、按新页码写进度，不自动完成。
        store.markOpened(afterRestore, progress: 43.0 / 100)
        let afterTurn = try storedBook(store, id: book.id)
        XCTAssertFalse(afterTurn.isFinished)
        XCTAssertEqual(afterTurn.progress, 0.43, accuracy: 1e-9)
        XCTAssertEqual(afterTurn.progressText, "43%")
        XCTAssertFalse(
            ReaderCompletionLogic.shouldAutoFinish(progress: afterTurn.progress,
                                                   isFinished: afterTurn.isFinished),
            "第 43 页不能触发自动完成（旧实现恢复落末页后下一次翻页就回已读完）"
        )
    }

    /// P1-2：延迟推送的 1.0 记录，写入时间晚于取消（updatedAt = 取消后 10 分钟），
    /// 但真实完成事件时间早于取消（finishedChangedAt = 取消前 1 分钟）：
    /// 必须按事件时间判 stale，不能按写入时间重新补完成。
    func testDelayedHundredRecordWithOlderFinishEventDoesNotRefinish() throws {
        let book = serverBook("延迟推送", progress: 0.5)
        let store = store(with: [book])
        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)
        let cancelTime = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))

        store.applyReadingRecord(
            bookID: book.id,
            progress: 1.0,
            page: 100,
            recordUpdatedAt: cancelTime.addingTimeInterval(600), // 延迟写入时刻
            recordFinishedAt: cancelTime.addingTimeInterval(-60)  // 真实完成早于取消
        )
        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "写入时间晚于取消不代表完成事件更晚 (P1-2)")
        XCTAssertEqual(after.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(after.progressText, "50%")

        // 真实完成事件时间晚于取消：另一台设备取消后又确实读完，必须采纳。
        store.applyReadingRecord(
            bookID: book.id,
            progress: 1.0,
            page: 100,
            recordUpdatedAt: Date(),
            recordFinishedAt: cancelTime.addingTimeInterval(60)
        )
        XCTAssertTrue(try storedBook(store, id: book.id).isFinished)
    }

    // MARK: - 7b. 复审第三轮：首页口径 / 取消事实持久化 / 旧记录事件时间

    /// 复审 §5.3 新回归：`HomeShelfSections.from` 必须复用 `keepsLocalResumeState`。
    /// 真实数据 `社会的麦当劳化…pdf`：本机读到 20%（lastOpened 与 home 条目同一时刻），
    /// home 条目 progress=1.0 / isFinished=false。旧实现只按条目归一，首页会把这本书
    /// 放进「已读完」，书库卡片却仍是 20%，两处矛盾。首页分区必须仍是「继续阅读」。
    func testHomeShelfSectionsKeepLocalRereadingAgainstHundredEntry() throws {
        let opened = Date().addingTimeInterval(-600)
        var book = serverBook("社会的麦当劳化", progress: 0.20, lastOpened: opened)
        book.format = .pdf
        book.remotePath = "/Books/社会的麦当劳化.pdf"
        let store = store(with: [book])

        let openEntry = entry(
            for: book, progress: 1.0, lastOpened: opened,
            updatedAt: opened.addingTimeInterval(-7200), isFinished: false
        )
        let index = HomeIndex(books: [openEntry])
        store.applyHomeIndex(index, identity: identity)

        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "applyHomeIndex 已有的 keepsLocalResumeState 保护必须仍然生效")
        XCTAssertEqual(after.progress, 0.20, accuracy: 1e-9)

        let sections = self.sections(for: store, index: index)
        XCTAssertEqual(sections.continueReading.map(\.id), [book.id],
                       "本机正在重读 20% 时，条目 100% 不能把首页归进「已读完」")
        XCTAssertTrue(sections.finished.isEmpty,
                      "首页「已读完」分区不能出现一本书库卡片仍是 20% 的书")
        XCTAssertEqual(sections.continueReading.first?.progressText, "20%")
    }

    /// 复审阻断 A（P0）：真实 186 本取消后进度是 0（全部没有 progressBeforeFinish）。
    /// 取消必须成为阅读记录的**持久事实**：pending 带 `cancelled` 标记 + 取消事件时间，
    /// `isScalarless` 不能把它判成空记录；重启后仍在；retry 把它推到服务器而不是清掉；
    /// 迟到的旧 1.0 也不能再把它翻回已读完。
    func testCancelWithZeroProgressPersistsCancelFactAcrossRestartAndRetry() async throws {
        let opened = Date().addingTimeInterval(-900)
        var book = serverBook("麦当劳化", progress: 1.0, lastOpened: opened)
        book.format = .pdf
        book.remotePath = "/Books/社会的麦当劳化.pdf"
        let store = store(with: [book])

        // 真实形态：home 记录 100% 先把这本书归成已读完，且没有完成前进度快照。
        let normalized = entry(
            for: book, progress: 1.0, lastOpened: opened,
            updatedAt: opened.addingTimeInterval(60), isFinished: false
        )
        store.applyHomeIndex(HomeIndex(books: [normalized]), identity: identity)
        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        XCTAssertNil(finished.progressBeforeFinish, "真实 186 本没有完成前进度")

        // 取消：进度按既有口径回到 0。
        store.toggleFinished(finished)
        let cancelled = try storedBook(store, id: book.id)
        XCTAssertFalse(cancelled.isFinished)
        XCTAssertEqual(cancelled.progress, 0, accuracy: 1e-9)
        XCTAssertEqual(cancelled.progressText, "未读")
        let cancelAt = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))

        // 取消写记录（其它 profile / 直写失败的生产实现）：pending 必须带取消事实。
        let metaDirectory = tempDirectory.appendingPathComponent("cancel-fact-meta", isDirectory: true)
        try FileManager.default.createDirectory(at: metaDirectory, withIntermediateDirectories: true)
        let key = SidecarStore.bookKey(forRelativePath: book.remotePath!)
        let failingRoute = RecordRoute(
            backend: FailingRecordBackend(), key: key, origin: .server,
            usedLocalFallback: false, relativePath: book.remotePath!,
            identity: "smb://other-nas.example:445/books/Books"
        )
        let wrote = await LibraryStore.persistCanceledRecordDirectly(
            book: cancelled, route: failingRoute, progress: 0, page: nil,
            canceledAt: cancelAt, metaDirectory: metaDirectory
        )
        XCTAssertFalse(wrote, "服务器不可达时直写必须如实失败")

        let meta = FileSyncMetaStore(directory: metaDirectory)
        let pending = try XCTUnwrap(meta.readPending(key),
                                    "取消必须留下 pending，不能只留在 library.json")
        XCTAssertTrue(pending.record.isCancelFact, "pending 必须带独立的取消标记")
        XCTAssertEqual(pending.record.progress, 0, accuracy: 1e-9)
        // 侧车 / pending 的 JSON 日期是 ISO8601 无小数秒（与 Android 同线格式），
        // UserDefaults 的取消时刻带小数秒：比较按 1 秒容差，不伪造精度。
        let storedCancelAt = try XCTUnwrap(pending.record.finishedChangedAt)
        XCTAssertEqual(storedCancelAt.timeIntervalSince1970,
                       cancelAt.timeIntervalSince1970, accuracy: 1.0,
                       "取消事件时间必须落盘")
        XCTAssertFalse(BookRecordSyncer.isScalarless(pending.record),
                       "0 进度取消不能被判成空记录，否则 syncer / retry 会清掉")

        // 关机重启：新的 LibraryStore 从同一份 library.json / UserDefaults 载入。
        let restarted = LibraryStore(
            isolatedFileURL: store.fileURL,
            defaults: defaults
        )
        let restartedBook = try XCTUnwrap(restarted.books.first { $0.id == book.id })
        XCTAssertFalse(restartedBook.isFinished, "重启后仍必须是未读完")
        XCTAssertEqual(restartedBook.progress, 0, accuracy: 1e-9)
        XCTAssertEqual(restarted.finishedStateChangeDate(for: book.id), cancelAt,
                       "取消时刻必须跨启动持久")

        // 联网重试：服务器还是取消前的 1.0，pending 是取消事实 → 必须推成取消记录。
        let remote = FakeRecordRemote(
            current: oldHundredRecord(for: book, updatedAt: cancelAt.addingTimeInterval(-600))
        )
        let syncer = BookRecordSyncer(remote: remote, meta: meta)
        let outcome = await syncer.retryPending(bookKey: key)
        guard case let .synchronized(result, wroteRemote) = outcome else {
            return XCTFail("取消 pending 重试必须成功同步；实际结果：\(outcome)")
        }
        XCTAssertTrue(wroteRemote)
        XCTAssertEqual(result.progress, 0, accuracy: 1e-9)
        XCTAssertTrue(result.isCancelFact)
        XCTAssertEqual(result.finishedChangedAt, storedCancelAt)
        let serverRecord = await remote.current
        XCTAssertTrue(serverRecord?.isCancelFact ?? false, "服务器记录也必须落成取消事实")
        XCTAssertEqual(serverRecord?.progress ?? -1, 0, accuracy: 1e-9)
        XCTAssertNil(meta.readPending(key), "成功推送后 pending 清掉（事实已在服务器）")

        // 取消后迟到的旧 1.0（无事件时间、写入时间还晚于取消）：不能反弹成已读完。
        restarted.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 5,
            recordUpdatedAt: cancelAt.addingTimeInterval(600)
        )
        let afterLate = try XCTUnwrap(restarted.books.first { $0.id == book.id })
        XCTAssertFalse(afterLate.isFinished, "迟到的旧 1.0 不能把取消翻回已读完")
        XCTAssertEqual(afterLate.progress, 0, accuracy: 1e-9)
        XCTAssertEqual(afterLate.progressText, "未读")
    }

    /// 复审阻断 B（P1）：没有 `finishedChangedAt` 的旧记录 / PDF 记录，迟到的 1.0
    /// 不能凭 `updatedAt` 反杀取消。取消时刻与记录写入时间的兜底比较：取消晚于
    /// 记录写入 → 陈旧；写入时间晚于取消（延迟推送 / 队列改写）同样不能算新完成。
    func testLegacyHundredRecordWithoutFinishEventCannotRefinishAfterCancel() throws {
        let book = serverBook("旧记录反杀", progress: 0.4, pageCount: 100)
        let store = store(with: [book])
        store.markFinished(book)
        let finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)
        let cancelAt = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))

        // (1) 记录写在取消之前、迟到送达：取消时刻晚于记录写入 → 丢弃 1.0。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: cancelAt.addingTimeInterval(-600)
        )
        var after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "写在取消前的旧 1.0 不能补完成")
        XCTAssertEqual(after.progress, 0.4, accuracy: 1e-9)

        // (2) 队列 / 同步写入时间晚于取消（复审 §2.3 的「迟到 1.0」），仍无事件时间：
        // 写入时间不代表完成事件，也不能补完成。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: cancelAt.addingTimeInterval(600)
        )
        after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "写入时间晚于取消不代表完成事件更晚")
        XCTAssertEqual(after.progress, 0.4, accuracy: 1e-9)
        XCTAssertEqual(after.progressText, "40%")

        // (3) PDF 记录同样适用（PDF 侧车没有 finishedChangedAt 的旧形态）。
        var pdfBook = serverBook("旧 PDF 记录", progress: 0.3, pageCount: 0)
        pdfBook.format = .pdf
        pdfBook.remotePath = "/Books/旧 PDF 记录.pdf"
        let pdfStore = self.store(with: [pdfBook])
        pdfStore.markFinished(pdfBook)
        let pdfFinished = try storedBook(pdfStore, id: pdfBook.id)
        pdfStore.toggleFinished(pdfFinished)
        let pdfCancelAt = try XCTUnwrap(pdfStore.finishedStateChangeDate(for: pdfBook.id))
        var pdfRecord = oldHundredRecord(for: pdfBook, updatedAt: pdfCancelAt.addingTimeInterval(900))
        pdfRecord.locator = "pdf:100"
        pdfStore.applyReadingRecord(
            bookID: pdfBook.id, progress: pdfRecord.progress,
            page: pdfRecord.page, recordUpdatedAt: pdfRecord.updatedAt,
            recordFinishedAt: pdfRecord.finishedChangedAt
        )
        let afterPDF = try storedBook(pdfStore, id: pdfBook.id)
        XCTAssertFalse(afterPDF.isFinished, "PDF 旧 1.0 记录同样不能反杀取消")

        // (4) 记录带着明确且更晚的真实完成事件时间：必须采纳（旧客户端要写事件时间）。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: cancelAt.addingTimeInterval(700),
            recordFinishedAt: cancelAt.addingTimeInterval(600)
        )
        let refinish = try storedBook(store, id: book.id)
        XCTAssertTrue(refinish.isFinished, "明确的更晚完成事件是真实重新完成")
        XCTAssertEqual(refinish.progress, 1.0, accuracy: 1e-9)
    }

    /// 复审阻断 B 的打开链路：`ReaderOpenRestore.plan` 同样只认明确的完成事件时间。
    /// 旧 1.0 记录没有 `finishedChangedAt` 时，即使 `updatedAt` 晚于取消，也必须按
    /// 本机取消后的进度恢复并禁止程序化落页回写。
    func testRestorePlanTreatsLegacyHundredWithoutEventAsStale() {
        let cancelAt = Date().addingTimeInterval(-600)
        let book = serverBook("旧记录重开", progress: 0.2, lastOpened: Date())
        var legacy = oldHundredRecord(for: book, updatedAt: cancelAt.addingTimeInterval(600))
        legacy.finishedChangedAt = nil

        let plan = ReaderOpenRestore.plan(
            record: legacy, localBook: book, cancellationStateAt: cancelAt
        )
        XCTAssertTrue(plan.suppressRestoreWrite,
                      "没有完成事件时间的旧 1.0 必须按陈旧处理")
        XCTAssertEqual(plan.progress, 0.2, accuracy: 1e-9, "恢复用本机取消后的进度")
        XCTAssertNil(plan.pageNumber, "旧末页页码必须丢弃")
        XCTAssertNil(plan.locator, "旧末页 locator 必须丢弃")

        // 带明确事件时间且确实更晚：不是陈旧，按记录落页。
        legacy.finishedChangedAt = cancelAt.addingTimeInterval(300)
        let fresh = ReaderOpenRestore.plan(
            record: legacy, localBook: book, cancellationStateAt: cancelAt
        )
        XCTAssertFalse(fresh.suppressRestoreWrite, "更晚的真实完成事件不能被当陈旧")
        XCTAssertEqual(fresh.progress, 1.0, accuracy: 1e-9)
        XCTAssertEqual(fresh.pageNumber, 100)
    }

    // MARK: - 8. P1-1：取消记录的 pending 队列（非当前服务器 / 配置缺失路径）

    /// 直写失败：取消记录必须先落 pending（带取消 reason 与事件时间），返回 false，
    /// 下次启动 / 切回该服务器补写；直写成功则清掉 pending。
    func testCanceledRecordDirectWriteStagesPendingUntilSuccess() async throws {
        let temp = tempDirectory.appendingPathComponent("cancel-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        var book = serverBook("外来服务器", progress: 0.4)
        // 其它 profile 的服务器身份（不是当前激活的那台）。
        book.remoteShelfIdentity = "smb://other-nas.example:445/books/Books"
        let route = RecordRoute(
            backend: FailingRecordBackend(),
            key: SidecarStore.bookKey(forRelativePath: book.remotePath!),
            origin: .server,
            usedLocalFallback: false,
            relativePath: book.remotePath!,
            identity: book.remoteShelfIdentity
        )
        // 无小数秒：FileSyncMetaStore 的 JSON 用 ISO8601（与侧车同口径），
        // 带小数的事件时间读回会被截断，比较时统一用整秒。
        let cancelAt = Date(timeIntervalSince1970: 1_800_000_000)

        let wrote = await LibraryStore.persistCanceledRecordDirectly(
            book: book, route: route, progress: 0.4, page: nil,
            canceledAt: cancelAt, metaDirectory: temp
        )
        XCTAssertFalse(wrote, "直写失败必须如实返回 false")

        let meta = FileSyncMetaStore(directory: temp)
        let pending = meta.readPending(route.key)
        XCTAssertNotNil(pending, "失败后必须留下 pending，不能只 NSLog")
        XCTAssertEqual(pending?.reason, ReaderSyncCoordinator.cancelPendingReason)
        XCTAssertEqual(pending?.record.progress ?? -1, 0.4, accuracy: 1e-9)
        XCTAssertEqual(pending?.record.finishedChangedAt, cancelAt)

        // 直写成功：pending 必须清掉（取消已是远端持久事实）。
        let okRoute = RecordRoute(
            backend: InMemoryRecordBackend(),
            key: route.key, origin: .server, usedLocalFallback: false,
            relativePath: route.relativePath, identity: route.identity
        )
        let wroteAgain = await LibraryStore.persistCanceledRecordDirectly(
            book: book, route: okRoute, progress: 0.4, page: nil,
            canceledAt: cancelAt, metaDirectory: temp
        )
        XCTAssertTrue(wroteAgain)
        XCTAssertNil(meta.readPending(route.key), "成功直写后 pending 必须清掉")

        try? FileManager.default.removeItem(at: temp)
    }

    /// 配置缺失（本机回退）的取消 pending：启动补写成功后才清 pending；
    /// 补写失败的条目原样保留，下次启动再试。
    func testReplayLocalFallbackCancelPendingsClearsOnlyOnSuccess() async throws {
        let directory = tempDirectory.appendingPathComponent("replay-meta", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta = FileSyncMetaStore(directory: directory)
        var record = BookRecord(bookKey: "fallback-key", relativePath: "", title: "本机回退")
        record.progress = 0.3
        record.finishedChangedAt = Date()
        _ = meta.writePending("fallback-key", PendingEdit(
            record: record,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: Date()
        ))
        var normal = BookRecord(bookKey: "normal-key", relativePath: "", title: "普通翻页")
        normal.progress = 0.2
        _ = meta.writePending("normal-key", PendingEdit(
            record: normal, reason: "阅读器保存，等待同步", stagedAt: Date()
        ))

        let backend = InMemoryRecordBackend()
        let replayed = await LibraryStore.replayLocalFallbackCancelPendings(
            directory: directory, backend: backend
        )
        XCTAssertEqual(replayed, 1)
        XCTAssertNil(meta.readPending("fallback-key"), "补写成功后清掉取消 pending")
        XCTAssertNotNil(meta.readPending("normal-key"), "普通翻页 pending 不属本补写队列，不能动")
        let saved = await backend.record(for: "fallback-key")
        XCTAssertEqual(saved?.progress ?? -1, 0.3, accuracy: 1e-9)
        try? FileManager.default.removeItem(at: directory)
    }

    /// P2：只对 >=0.995 特判「99%」，其余恢复四舍五入与 Android 一致；
    /// 0 < progress < 0.005 显示「<1%」（Android 同口径，复审 P2-1）。
    func testProgressTextRoundsExceptNearHundred() {
        XCTAssertEqual(Book(title: "接近完成", author: "", progress: 0.99684).progressText, "99%")
        XCTAssertEqual(Book(title: "接近完成", author: "", progress: 0.999).progressText, "99%")
        XCTAssertEqual(Book(title: "正常", author: "", progress: 0.42).progressText, "42%")
        // 复审真实数据：0.227758007 → Android 23%（旧全局 floor 是 22%）；
        // 0.009594 旧 floor 显示「0%」，四舍五入后与 Android 一致显示 1%。
        XCTAssertEqual(Book(title: "22.7%", author: "", progress: 0.227758007).progressText, "23%")
        XCTAssertEqual(Book(title: "0.96%", author: "", progress: 0.009594).progressText, "1%")
        XCTAssertEqual(Book(title: "78.7%", author: "", progress: 0.787037037).progressText, "79%")
        // 复审 P2-1：真实书库仍有 9 本 0 < progress < 0.005 被显示成「0%」。
        // 与 Android `<1%` 对齐；0.005 四舍五入是 1%，边界不属于这里。
        XCTAssertEqual(Book(title: "0.4%", author: "", progress: 0.004).progressText, "<1%")
        XCTAssertEqual(Book(title: "0.1%", author: "", progress: 0.001).progressText, "<1%")
        XCTAssertEqual(Book(title: "0.49%", author: "", progress: 0.0049).progressText, "<1%")
        XCTAssertEqual(Book(title: "0.5%", author: "", progress: 0.005).progressText, "1%")
        XCTAssertEqual(Book(title: "零", author: "", progress: 0).progressText, "未读")
    }

    // MARK: - 复审 4 P0-2：记录拉取路径的取消事实消费者

    /// 复审 4 P0-2（核心）：跨设备取消经**记录拉取**（`RecordSyncUI.apply`，非开书
    /// 路径）到达时，卡片徽标必须立即从「已读完」翻成未读完，进度 = 取消后的真实值，
    /// 完成状态时间 = 取消事件时间（而不是同步时刻）。重启后仍保持。
    func testPulledCancelRecordClearsFinishedBadge() throws {
        let book = serverBook("跨设备取消", progress: 0.6, pageCount: 100)
        let store = store(with: [book])
        let finishAt = Date(timeIntervalSince1970: 1_700_000_000)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordFinishedAt: finishAt
        )
        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), finishAt)

        // A 设备取消：服务器出现 0 进度取消记录（真实 186 本形态）。
        let cancelAt = finishAt.addingTimeInterval(600)
        var cancelRecord = BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: book.remotePath!),
            relativePath: book.remotePath!,
            title: book.title,
            progress: 0,
            updatedAt: cancelAt
        )
        cancelRecord.cancelled = true
        cancelRecord.finishedChangedAt = cancelAt

        XCTAssertTrue(RecordSyncUI.apply(cancelRecord, bookID: book.id, library: store),
                      "拉取取消记录必须写回书架")
        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "记录拉取的取消事实必须把「已读完」翻掉")
        XCTAssertEqual(after.progress, 0, accuracy: 1e-9)
        XCTAssertEqual(after.progressText, "未读", "不能再出现「已读完」+ 0% 的自相矛盾卡片")
        XCTAssertNil(after.progressBeforeFinish, "取消后的重读快照没有意义，必须清掉")
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), cancelAt,
                       "状态时间必须是取消**事件**时间，不是同步时刻 Date()")

        // 落盘：新的 LibraryStore 从同一份 library.json / UserDefaults 载入。
        let restarted = LibraryStore(
            isolatedFileURL: store.fileURL,
            defaults: defaults
        )
        let restartedBook = try XCTUnwrap(restarted.books.first { $0.id == book.id })
        XCTAssertFalse(restartedBook.isFinished)
        XCTAssertEqual(restartedBook.progress, 0, accuracy: 1e-9)
        XCTAssertEqual(restarted.finishedStateChangeDate(for: book.id), cancelAt)
    }

    /// 复审 4 P0-2 的反面：**没有**取消事实的 0 进度记录（历史空毒记录 / 另一台的
    /// 普通翻页被队列清空）不得把「已读完」误翻成未读完。只认明确的 `cancelled`。
    func testPulledZeroProgressWithoutCancelDoesNotClearFinished() throws {
        let book = serverBook("空记录不误翻", progress: 0.3, pageCount: 100)
        let store = store(with: [book])
        let finishAt = Date(timeIntervalSince1970: 1_700_000_000)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordFinishedAt: finishAt
        )

        var emptyRecord = BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: book.remotePath!),
            relativePath: book.remotePath!,
            title: book.title,
            progress: 0,
            updatedAt: finishAt.addingTimeInterval(600)
        )
        emptyRecord.cancelled = nil
        XCTAssertTrue(RecordSyncUI.apply(emptyRecord, bookID: book.id, library: store))

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "没有取消事实的 0 进度记录不能把徽标翻成未读完")
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), finishAt,
                       "没有取消事实时不能改写完成状态时间")
    }

    /// 复审 4 P0-2 的陈旧保护：取消 → 更晚的真实重读完 → 一条**迟到**的旧取消记录
    /// 到达，不能再把重新完成翻掉，也不能把进度改回 0。
    func testStalePulledCancelDoesNotClearLaterFinish() throws {
        let book = serverBook("迟到旧取消", progress: 0.2, pageCount: 100)
        let store = store(with: [book])
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_000)
        let refinishAt = cancelAt.addingTimeInterval(900)

        func cancelRecord(at eventAt: Date) -> BookRecord {
            var record = BookRecord(
                bookKey: SidecarStore.bookKey(forRelativePath: book.remotePath!),
                relativePath: book.remotePath!,
                title: book.title,
                progress: 0,
                updatedAt: eventAt
            )
            record.cancelled = true
            record.finishedChangedAt = eventAt
            return record
        }

        // 1) 取消事实先到：翻成未读完，状态时间 = 取消事件。
        XCTAssertTrue(RecordSyncUI.apply(cancelRecord(at: cancelAt), bookID: book.id, library: store))
        var book0 = try storedBook(store, id: book.id)
        XCTAssertFalse(book0.isFinished)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), cancelAt)

        // 2) 另一台设备真的重新读完：事件时间更晚，必须采纳。
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100,
            recordUpdatedAt: refinishAt, recordFinishedAt: refinishAt
        )
        book0 = try storedBook(store, id: book.id)
        XCTAssertTrue(book0.isFinished, "明确更晚的完成事件是真实重读完")
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), refinishAt)

        // 3) 迟到的旧取消（事件时间早于重新完成）：必须按陈旧丢弃。
        XCTAssertTrue(RecordSyncUI.apply(cancelRecord(at: cancelAt), bookID: book.id, library: store))
        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "迟到的旧取消不能清掉更晚的真实完成")
        XCTAssertEqual(after.progress, 1.0, accuracy: 1e-9)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), refinishAt)
    }

    /// 取消前服务器残留的旧 100% 记录（真实 186 本形态；可能没有完成事件时间）。
    private func oldHundredRecord(for book: Book, updatedAt: Date) -> BookRecord {
        let path = book.remotePath ?? "/Books/\(book.title).epub"
        return BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: path),
            relativePath: path,
            title: book.title,
            progress: 1.0,
            locator: book.format == .pdf ? "pdf:100" : "ep:last",
            page: 100,
            updatedAt: updatedAt,
            deviceName: "other-device"
        )
    }
}

/// 取消事实持久化用例的服务器假实现：内存记录 + 可读取最终写入结果。
private actor FakeRecordRemote: SidecarRemote {
    var current: BookRecord?

    init(current: BookRecord? = nil) { self.current = current }

    func loadRecord(bookKey: String) async throws -> BookRecord? { current }

    func saveRecord(_ record: BookRecord) async throws { current = record }
}

/// P1-1 用例的假记录后端：每次保存都失败（模拟外来服务器不可达）。
private actor FailingRecordBackend: RecordBackend {
    func load(key: String) async throws -> BookRecord? { nil }

    func save(_ record: BookRecord) async throws {
        throw NSError(
            domain: "FailingRecordBackend", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "测试：服务器不可达"]
        )
    }

    func delete(key: String) async throws {}
}

/// P1-1 / 启动补写用例的内存记录后端。
private actor InMemoryRecordBackend: RecordBackend {
    private var records: [String: BookRecord] = [:]

    func load(key: String) async throws -> BookRecord? { records[key] }

    func save(_ record: BookRecord) async throws { records[record.bookKey] = record }

    func delete(key: String) async throws { records[key] = nil }

    func record(for key: String) -> BookRecord? { records[key] }
}
