import XCTest
@testable import Bookself

/// PDF 完成态回归（P1-6 半条 + P2-B 一起修后的语义锁定）。
///
/// 语义（见 `PDFFinishLogic`）：
/// 1. 真实首次到达末页 → 自动「已读完」，记录里写一次完成事件时间；
/// 2. 已在末页的后续落盘 / 批注 / 滚动 → 事件时间不变、不重复 markFinished；
/// 3. 取消事实优先：取消之后在末页的任何操作都不会把徽标翻回去；
/// 4. 本机永远写不出比记录里（另一台设备更晚取消）更晚的完成事件。
@MainActor
final class PDFFinishTests: XCTestCase {

    private let identity = "smb://nas.local:445/books/Books"
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "BookselfTests.PDFFinish.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDFFinishTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    // MARK: - Fixtures

    private func pdfBook(
        _ title: String, progress: Double = 0, pageCount: Int = 10, isFinished: Bool = false
    ) -> Book {
        var book = Book(title: title, author: "", progress: progress)
        book.id = UUID()
        book.origin = .server
        book.format = .pdf
        book.remotePath = "/Books/\(title).pdf"
        book.remoteShelfIdentity = identity
        book.pageCount = pageCount
        book.isFinished = isFinished
        return book
    }

    private func store(with books: [Book]) -> LibraryStore {
        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        // 测试绝不写宿主 App 的 Documents/Records。
        store.cancelRecordWriter = { _, _, _ in }
        store.books = books
        return store
    }

    private func storedBook(_ store: LibraryStore, id: UUID) throws -> Book {
        try XCTUnwrap(store.books.first { $0.id == id })
    }

    private func record(for book: Book) -> BookRecord {
        BookRecord(
            bookKey: SidecarStore.bookKey(forRelativePath: book.remotePath!),
            relativePath: book.remotePath!,
            title: book.title,
            progress: 1.0,
            locator: "pdf:\(max(book.pageCount, 1))",
            page: max(book.pageCount, 1),
            updatedAt: Date(),
            deviceName: "test-device"
        )
    }

    // MARK: - 1. 纯判定：什么时候「已读完」、什么时候写事件

    func testShouldMarkFinishedOnlyOnGenuineArrivalWithoutCancel() {
        // 没到末页：不完成。
        XCTAssertFalse(PDFFinishLogic.shouldMarkFinished(
            atLastPage: false, isFinished: false, hasExternalCancel: false
        ))
        // 真实首次到达末页：完成。
        XCTAssertTrue(PDFFinishLogic.shouldMarkFinished(
            atLastPage: true, isFinished: false, hasExternalCancel: false
        ))
        // 已读完：不重复（markFinished 之外的第二次判定必须为空）。
        XCTAssertFalse(PDFFinishLogic.shouldMarkFinished(
            atLastPage: true, isFinished: true, hasExternalCancel: false
        ))
        // 外部取消事实：末页也不完成（尊重取消）。
        XCTAssertFalse(PDFFinishLogic.shouldMarkFinished(
            atLastPage: true, isFinished: false, hasExternalCancel: true
        ))
    }

    func testShouldStampEventOnlyOnceAndOnlyAtFullProgress() {
        XCTAssertTrue(PDFFinishLogic.shouldStampEvent(existingRecordEvent: nil, progress: 1.0))
        // 记录里已有事件（完成 / 取消）：一律不写，本机不可能写出更晚的事件。
        let existing = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(PDFFinishLogic.shouldStampEvent(
            existingRecordEvent: existing, progress: 1.0
        ))
        // 不到 100%：不是完成事件。
        XCTAssertFalse(PDFFinishLogic.shouldStampEvent(existingRecordEvent: nil, progress: 0.99))
        XCTAssertFalse(PDFFinishLogic.shouldStampEvent(
            existingRecordEvent: nil, progress: .nan
        ))
    }

    // MARK: - 2. 控制器：真实到达末页才问、翻页取消但滚回末页仍可完成

    func testControllerAsksOnlyAtLastPage() {
        let controller = PDFReaderController(book: pdfBook("末页判定"))
        XCTAssertFalse(controller.noteFinishArrival(
            pageIndex: 3, pageCount: 5, isFinished: false, stateDate: nil
        ), "中间页不能算完成")
        XCTAssertTrue(controller.noteFinishArrival(
            pageIndex: 4, pageCount: 5, isFinished: false, stateDate: nil
        ), "真实停在末页且未读完 → 完成")
    }

    func testPagingBackOwnUnfinishDoesNotBlockReturnToLastPage() {
        let controller = PDFReaderController(book: pdfBook("滚回末页"))
        // 外部取消（另一台设备）：书架状态时刻存在、且不是本机翻页造成的 → 末页不自动完成。
        XCTAssertFalse(controller.noteFinishArrival(
            pageIndex: 4, pageCount: 5, isFinished: false,
            stateDate: Date(timeIntervalSince1970: 1_700_000_100)
        ), "外部取消事实存在时不能在末页完成")

        // 同一时刻 = 本机自己翻页造成的取消：滚回末页仍要能完成（需求①）。
        let selfCaused = Date(timeIntervalSince1970: 1_700_000_200)
        controller.noteLibraryUnfinishByPaging(at: selfCaused)
        XCTAssertTrue(controller.noteFinishArrival(
            pageIndex: 4, pageCount: 5, isFinished: false, stateDate: selfCaused
        ))

        // 之后另一台设备取消（状态时刻更新成别的时间）→ 再也不能自动完成。
        let remoteCancel = Date(timeIntervalSince1970: 1_700_000_300)
        XCTAssertFalse(controller.noteFinishArrival(
            pageIndex: 4, pageCount: 5, isFinished: false, stateDate: remoteCancel
        ), "更晚的外部取消必须挡住末页自动完成")
    }

    // MARK: - 3. 记录写入：事件时间只写一次，后续落盘不刷新（P2-B 主回归）

    /// 首次完成写事件；之后在末页再落盘 3 次（批注 / 划线 / 退出都走同一条 mutate）
    /// 事件时间必须一模一样，不能被 `max(now, 旧 + 1ms)` 推后。
    func testRepeatedLastPageSavesKeepFinishEventUnchanged() {
        let finishAt = Date(timeIntervalSince1970: 1_700_000_000)
        var record = record(for: pdfBook("末页落盘"))
        let key = record.bookKey
        record.bookKey = key
        record.progress = 1.0
        record.finishedChangedAt = nil

        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: finishAt)
        XCTAssertEqual(record.finishedChangedAt, finishAt, "首次到达末页才写事件")

        for round in 0..<3 {
            PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: finishAt)
            XCTAssertEqual(record.finishedChangedAt, finishAt,
                           "第 \(round + 1) 次末页落盘不能刷新完成事件时间")
        }
    }

    /// 停在末页只加批注（没有新的到达）时控制器根本没提交事件 → 完全不碰记录字段。
    func testSavesWithoutFinishEventLeaveRecordEventAlone() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_500)
        var record = record(for: pdfBook("批注不碰事件"))
        record.finishedChangedAt = cancelAt

        for _ in 0..<3 {
            PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: nil)
            XCTAssertEqual(record.finishedChangedAt, cancelAt, "没有提交事件时必须原样保留")
        }
    }

    /// 另一台设备的更晚取消已经在记录里：本机在末页落盘带到自己的旧事件，也不能顶回去。
    func testEndPageWriteNeverOverwritesNewerRemoteCancelEvent() {
        let cancelAt = Date(timeIntervalSince1970: 1_700_000_900)
        let localFinishAt = cancelAt.addingTimeInterval(-600)
        var record = record(for: pdfBook("更晚取消"))
        record.finishedChangedAt = cancelAt

        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: localFinishAt)
        XCTAssertEqual(record.finishedChangedAt, cancelAt,
                       "本机旧事件不能覆盖另一台设备更晚的取消事件")
    }

    // MARK: - 4. 真实链路：书架 + 记录消费者（徽标当场翻 / 取消不被反杀）

    /// 首次到达末页：书架当场「已读完」，记录里写出的是书架那次状态变更时刻
    /// （不是落盘时刻）；另一台设备拉到这条记录也归成已读完。
    func testFirstArrivalAtLastPageMarksFinishedAndStampsEventOnce() throws {
        let book = pdfBook("首次到末页", progress: 0.85, pageCount: 10)
        let store = store(with: [book])
        let controller = PDFReaderController(book: book)

        // 用户翻到第 10 页（视图回调的等价顺序：先 markOpened，再判定完成）。
        let previousProgress = try storedBook(store, id: book.id).progress
        store.markOpened(book, progress: 1.0)
        let marked = controller.noteFinishArrival(
            pageIndex: 9, pageCount: 10, isFinished: false, stateDate: nil
        )
        XCTAssertTrue(marked, "PDF 读到末页必须当场自动完成（P1-6 半条）")

        store.markFinished(book, previousProgress: previousProgress)
        let after = try storedBook(store, id: book.id)
        XCTAssertTrue(after.isFinished)
        XCTAssertEqual(after.progressText, "已读完")
        XCTAssertEqual(after.progressBeforeFinish ?? -1, 0.85, accuracy: 1e-9,
                       "取消已读完要能回到末页之前的真实进度")

        let eventAt = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))
        controller.commitFinishEvent(eventAt)

        var record = record(for: book)
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: eventAt)
        XCTAssertEqual(record.finishedChangedAt, eventAt)

        // 另一台设备（书架里这本书还没读过）拉到这条记录 → 归成已读完。
        let otherBook = pdfBook("首次到末页", progress: 0, pageCount: 10)
        let otherStore = self.store(with: [otherBook])
        XCTAssertTrue(RecordSyncUI.apply(record, bookID: otherBook.id, library: otherStore))
        XCTAssertTrue(try storedBook(otherStore, id: otherBook.id).isFinished)

        // 末页再加 3 次批注 / 落盘：事件时间不变，书架状态不变。
        for _ in 0..<3 {
            PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: eventAt)
            XCTAssertEqual(record.finishedChangedAt, eventAt)
            XCTAssertTrue(RecordSyncUI.apply(record, bookID: otherBook.id, library: otherStore))
            XCTAssertEqual(otherStore.finishedStateChangeDate(for: otherBook.id), eventAt,
                           "重复落盘不能改写完成状态时间")
        }
    }

    /// 取消之后停在末页加批注 / 再落盘：不完成、不写事件，记录落到另一台设备仍是取消。
    func testEndPageSaveAfterCancelKeepsBookCanceled() throws {
        let book = pdfBook("取消后末页", progress: 1.0, pageCount: 10, isFinished: true)
        let store = store(with: [book])
        let finished = try storedBook(store, id: book.id)
        store.toggleFinished(finished)  // 用户取消已读完
        let cancelled = try storedBook(store, id: book.id)
        XCTAssertFalse(cancelled.isFinished)
        let cancelAt = try XCTUnwrap(store.finishedStateChangeDate(for: book.id))
        let cancelledProgress = cancelled.progress

        let controller = PDFReaderController(book: book)
        XCTAssertFalse(controller.noteFinishArrival(
            pageIndex: 9, pageCount: 10, isFinished: false, stateDate: cancelAt
        ), "取消事实优先：末页不能再自动完成")

        // 停在末页画一条线：记录里带着取消事件（打开时读到的就是它）。
        var record = record(for: book)
        record.progress = 1.0
        record.finishedChangedAt = cancelAt
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: nil)
        XCTAssertEqual(record.finishedChangedAt, cancelAt, "落盘不得刷新取消事件时间")

        // 另一台设备拉到这条 100% 记录：仍按陈旧丢弃，徽标不翻回已读完。
        XCTAssertTrue(RecordSyncUI.apply(record, bookID: book.id, library: store))
        let after = try storedBook(store, id: book.id)
        XCTAssertFalse(after.isFinished, "取消后停在末页落盘不能把徽标翻回已读完")
        XCTAssertEqual(after.progress, cancelledProgress, accuracy: 1e-9)
        XCTAssertEqual(store.finishedStateChangeDate(for: book.id), cancelAt)
    }

    /// P2-B 的真实组合：iPad 停了末页（事件 = 本机完成时刻），iPhone 更晚取消；
    /// iPad 的末页落盘不能把事件推后，iPhone 的取消必须在两边都站得住。
    func testLaterRemoteCancelSurvivesEndPageSave() throws {
        let finishAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cancelAt = finishAt.addingTimeInterval(120)

        // 另一台设备（iPhone）：已读完过、随后取消，状态时间 = 更晚的取消事件。
        let phoneBook = pdfBook("iPad 停末页", progress: 0.4, pageCount: 10)
        let phoneStore = store(with: [phoneBook])
        var cancelRecord = record(for: phoneBook)
        cancelRecord.progress = 0.4
        cancelRecord.page = 4
        cancelRecord.cancelled = true
        cancelRecord.finishedChangedAt = cancelAt
        XCTAssertTrue(RecordSyncUI.apply(cancelRecord, bookID: phoneBook.id, library: phoneStore))
        XCTAssertFalse(try storedBook(phoneStore, id: phoneBook.id).isFinished)
        XCTAssertEqual(phoneStore.finishedStateChangeDate(for: phoneBook.id), cancelAt)

        // iPad：本机完成事件是 finishAt（取消之前），停在末页又落盘（批注 / 退出）。
        var record = record(for: phoneBook)
        record.progress = 1.0
        record.finishedChangedAt = cancelAt   // 已拉到对方取消后的记录（合并结果）
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: finishAt)
        XCTAssertEqual(record.finishedChangedAt, cancelAt,
                       "末页落盘不能把事件续写到取消之后（P2-B）")

        // iPhone 再拉到 iPad 的这条记录：取消仍然成立。
        XCTAssertTrue(RecordSyncUI.apply(record, bookID: phoneBook.id, library: phoneStore))
        let after = try storedBook(phoneStore, id: phoneBook.id)
        XCTAssertFalse(after.isFinished, "更晚的取消不能被另一台设备的末页落盘反杀")
        XCTAssertEqual(phoneStore.finishedStateChangeDate(for: phoneBook.id), cancelAt)
    }
}
