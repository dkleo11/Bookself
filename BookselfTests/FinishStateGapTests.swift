import XCTest
@testable import Bookself

/// 「已读完状态」时间口径的收尾回归（P2-A / 新-N1 / P1-7）。
///
/// 三条都围绕同一件事：**取消事实与完成事实谁赢**，以及「已读完」的卡片不能被
/// 一条旧阅读位置改写。侧车记录与 home.json 的时间戳都是 ISO8601 **整秒**（无小数
/// 秒），本机的 `finishedStateDate` 却是带亚秒的 `Date()`——跨设备比较必须先压到
/// 同一精度，否则同一秒内发生的取消会被判成「不更新」而静默输掉（P2-A）。
@MainActor
final class FinishStateGapTests: XCTestCase {

    private let identity = "smb://nas.local:445/books/Books"
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // 隔离：独立临时目录 + 独立 UserDefaults suite（绝不碰宿主 App 的 library.json）。
        suiteName = "BookselfTests.FinishStateGap.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinishStateGapTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    // MARK: - Fixtures

    private func serverBook(_ title: String, progress: Double, pageCount: Int = 100) -> Book {
        var book = Book(title: title, author: "", progress: progress)
        book.id = UUID()
        book.origin = .server
        book.remotePath = "/Books/\(title).epub"
        book.remoteShelfIdentity = identity
        book.pageCount = pageCount
        return book
    }

    private func makeStore(with books: [Book]) -> LibraryStore {
        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        // 假记录写入器：测试绝不写宿主 App 的 Documents/Records。
        store.cancelRecordWriter = { _, _, _ in }
        store.books = books
        return store
    }

    private func storedBook(_ store: LibraryStore, id: UUID) throws -> Book {
        try XCTUnwrap(store.books.first { $0.id == id })
    }

    private func record(
        for book: Book,
        progress: Double,
        page: Int?,
        updatedAt: Date
    ) -> BookRecord {
        let path = book.remotePath ?? "/Books/\(book.title).epub"
        return BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: path),
            relativePath: path,
            title: book.title,
            progress: progress,
            page: page,
            updatedAt: updatedAt
        )
    }

    // MARK: - P2-A：取消同秒必输

    /// P2-A：取消与完成落在**同一秒**时取消必须赢，且「同一事件重复到达」不能
    /// 无限翻回已完成（不能简单把 `>` 全改成 `>=`）。
    ///
    /// 现场：本机在 `12:00:00.750` 到达 100%，同一秒内按下「取消已读完」；取消事件
    /// 经侧车 JSON 往返后只剩整秒 `12:00:00.000`。旧实现用严格 `>` 判「取消是否
    /// 更新」，`.000 > .750` 为假 → 取消被判成陈旧 → 徽标亮着、取消静默丢失。
    func testCancelInSameSecondAsFinishStillWins() throws {
        let book = serverBook("同秒取消", progress: 0.6)
        let store = makeStore(with: [book])

        // 本机完成：事件时间带亚秒（`finishedStateDate` 就是这种形态）。
        let second = Date(timeIntervalSince1970: 1_700_000_000)
        let finishAt = second.addingTimeInterval(0.75)
        store.applyReadingRecord(
            bookID: book.id, progress: 1.0, page: 100, recordFinishedAt: finishAt
        )
        XCTAssertTrue(try storedBook(store, id: book.id).isFinished)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), finishAt)

        // A 设备在**同一秒**里取消（真实事件 .900）。
        let cancelAt = second.addingTimeInterval(0.9)
        var cancelRecord = record(for: book, progress: 0.42, page: 42, updatedAt: cancelAt)
        cancelRecord.cancelled = true
        cancelRecord.finishedChangedAt = cancelAt

        // 走一次真实的侧车往返（编码 → 解码）：小数秒在这里被丢掉，取消事件变成
        // 整秒 `.000` —— 与线上到达消费者手里的形态一致。
        let roundTripped = try XCTUnwrap(SidecarStore.decodeRecord(SidecarStore.encodeRecord(cancelRecord)))
        XCTAssertEqual(roundTripped.finishedChangedAt, second, "侧车 ISO8601 只有整秒")

        XCTAssertTrue(RecordSyncUI.apply(roundTripped, bookID: book.id, library: store))
        var after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "同一秒内的取消必须赢，不能被判成「不更新」")
        XCTAssertEqual(after.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(after.progressText, "42%", "不能残留「已读完」+ 42% 的矛盾卡片")
        XCTAssertNil(after.progressBeforeFinish, "取消后的重读快照没有意义")

        // 同一事件重复到达：结果不变，状态时间也不许往回挪（否则陈旧护栏被削弱）。
        XCTAssertTrue(RecordSyncUI.apply(roundTripped, bookID: book.id, library: store))
        after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished)
        XCTAssertEqual(after.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), finishAt,
                       "同一取消事件重复到达不得推进/回退状态时间")

        // 反向：取消前那条 1.0（同秒、整秒事件、写入时间还很晚）重复到达，
        // 不能把取消反杀回「已读完」。这就是「不能把 `>` 全改 `>=`」的那一半。
        var staleHundred = record(
            for: book, progress: 1.0, page: 100,
            updatedAt: cancelAt.addingTimeInterval(600)
        )
        staleHundred.finishedChangedAt = second
        XCTAssertTrue(RecordSyncUI.apply(staleHundred, bookID: book.id, library: store))
        after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "同一秒的旧 1.0 不能反杀取消")
        XCTAssertEqual(after.progress, 0.42, accuracy: 1e-9)

        // home.json 通道同一口径：同秒的取消条目（isFinished=false）必须把本机
        // 「已读完」翻掉，而不是被 `stateStamp > knownState` 判成「不更新」。
        let homeBook = serverBook("同秒取消-home", progress: 0.6)
        let homeStore = makeStore(with: [homeBook])
        homeStore.applyReadingRecord(
            bookID: homeBook.id, progress: 1.0, page: 100, recordFinishedAt: finishAt
        )
        XCTAssertTrue(try storedBook(homeStore, id: homeBook.id).isFinished)
        let path = try XCTUnwrap(homeBook.remotePath)
        let cancelEntry = HomeIndexEntry(
            bookKey: SidecarStore.bookKey(forRelativePath: path),
            relativePath: path,
            title: homeBook.title,
            lastOpened: HomeIndex.stamp(cancelAt),
            progress: 0.42,
            updatedAt: HomeIndex.stamp(cancelAt),
            deviceName: "other-device",
            isFinished: false
        )
        homeStore.applyHomeIndex(HomeIndex(books: [cancelEntry]), identity: identity)
        let homeAfter = try storedBook(homeStore, id: homeBook.id)
        XCTAssertFalse(homeAfter.isFinished, "同秒的 home 取消条目同样必须赢")
        XCTAssertEqual(homeAfter.progress, 0.42, accuracy: 1e-9)
    }

    // MARK: - 新-N1：服务器 <1 的普通记录不许抹掉本机取消事实

    /// 新-N1：本机 pending 是一次「取消已读完」（还没推出去），服务器上恰好是一条
    /// **更晚写下的普通 <1 记录**（另一台设备还没拉到取消）。打开书时旧实现要求
    /// 服务器 `progress >= 1` 才走取消口径，于是裁决成「服务器赢」，`withScalars`
    /// 把 `cancelled` / `finishedChangedAt` 从 pending 里改写没了 —— 之后重试 /
    /// 推送出去的是非取消记录，记录层的取消闭环断掉。
    /// 口径与 `openingPendingVerdict` 对齐：`remote.progress >= 1` 只约束「普通
    /// pending + 本机记录过取消状态」那条旧范围，显式取消事实不受这个门槛限制。
    func testOpeningKeepsCanceledPendingWhenServerProgressBelowHundred() throws {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_000)
        var local = BookRecord(
            bookKey: "Books-cancel.epub",
            relativePath: "/Books/cancel.epub",
            title: "取消待推送",
            progress: 0.42,
            page: 42,
            updatedAt: cancelAt
        )
        local.cancelled = true
        local.finishedChangedAt = cancelAt
        let pending = PendingEdit(
            record: local,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: cancelAt
        )

        // 服务器：另一台设备更晚写下的普通 0.5 记录（没有取消标记、没有完成事件）。
        var remote = BookRecord(
            bookKey: local.bookKey,
            relativePath: local.relativePath,
            title: local.title,
            progress: 0.5,
            page: 50,
            updatedAt: cancelAt.addingTimeInterval(600)
        )
        remote.deviceName = "other-device"

        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(pending, remote: remote, localCancelledAt: nil),
            .keepCanceledPending,
            "取消事实必须赢过服务器的普通 <1 记录"
        )
        let opened = SidecarStore.openingRecordForPending(
            pending, remote: remote, localCancelledAt: nil
        )
        XCTAssertEqual(opened.cancelled, true, "打开书不能把取消标记从 pending 里抹掉")
        XCTAssertEqual(opened.finishedChangedAt, cancelAt, "取消事件时间必须保留")
        XCTAssertEqual(opened.progress, 0.42, accuracy: 1e-9)
        XCTAssertEqual(opened.page, 42)

        // 不能过度修正：服务器带着**更晚的真实完成事件**（另一台设备取消后又确实
        // 读完了）时，仍然让服务器赢。
        var refinish = remote
        refinish.progress = 1.0
        refinish.page = 50
        refinish.finishedChangedAt = cancelAt.addingTimeInterval(900)
        XCTAssertEqual(
            SidecarStore.openingPendingVerdict(pending, remote: refinish, localCancelledAt: nil),
            .serverWins,
            "更晚的真实完成事件仍要能覆盖取消 pending"
        )
    }

    // MARK: - P1-7：已读完 + 记录 <1 的进度闪回

    /// P1-7：详情页手动「标记已读完」后，记录里还停在 0.5（另一台设备改过记录 /
    /// Footnote 迁移刷新了 mtime，都会让这条旧阅读位置更晚到达）。旧实现无条件写
    /// `books[idx].progress = clamped`，卡片变成「50% · 已读完」，随后点「取消已
    /// 读完」的恢复落点也基于这个错进度。
    /// 完成状态只能由**取消事实**或 home 条目翻掉，所以这里既不写进度也不写页码。
    func testFinishedBookRejectsPulledBelowHundredProgress() throws {
        let book = serverBook("已读完不闪回", progress: 0.5)
        let store = makeStore(with: [book])
        store.markFinished(book)

        let finished = try storedBook(store, id: book.id)
        XCTAssertTrue(finished.isFinished)
        XCTAssertEqual(finished.progress, 1.0, accuracy: 1e-9)
        XCTAssertEqual(finished.progressText, "已读完")
        let pageBefore = finished.currentPage

        // 记录仍是 0.5，写入时间还很晚（延迟推送 / 迁移刷新 mtime 的形态）。
        let staleProgress = record(
            for: book, progress: 0.5, page: 50,
            updatedAt: Date().addingTimeInterval(600)
        )
        XCTAssertTrue(RecordSyncUI.apply(staleProgress, bookID: book.id, library: store))

        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished, "没有取消事实的 <1 记录不能翻掉徽标")
        XCTAssertEqual(after.progress, 1.0, accuracy: 1e-9,
                       "已读完的卡片不能被 <1 进度闪回成「50% · 已读完」")
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(after.currentPage, pageBefore, "旧阅读位置也不采纳")

        // 取消事实照旧有效（这条护栏不能把取消也挡掉）。
        var cancelRecord = record(
            for: book, progress: 0.5, page: 50,
            updatedAt: Date().addingTimeInterval(900)
        )
        cancelRecord.cancelled = true
        cancelRecord.finishedChangedAt = Date().addingTimeInterval(900)
        XCTAssertTrue(RecordSyncUI.apply(cancelRecord, bookID: book.id, library: store))

        let cancelled = try storedBook(store, id: book.id)
        XCTAssertFalse(cancelled.isFinished, "取消事实必须能翻掉「已读完」")
        XCTAssertEqual(cancelled.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(cancelled.progressText, "50%")
    }
}