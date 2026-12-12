import XCTest
@testable import Bookself

/// 「已读完的书重新阅读」回归测试。
///
/// 用户口径：标记已读完之后重新打开，翻页必须能正常记录进度，并自动取消已读完；
/// 打开时的落页用「标记完成前的进度」，不能直接落到 100% 末页；服务器上更早的
/// `isFinished=true` 不能把本机正在重新阅读的书打回 100%。
@MainActor
final class FinishedRereadTests: XCTestCase {

    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // 与 FinishedBadgeTests 同样的隔离：独立临时目录 + 独立 UserDefaults
        // suite，绝不再读写宿主 App 的 Documents/library.json。
        suiteName = "BookselfTests.FinishedReread.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinishedRereadTests-\(UUID().uuidString)", isDirectory: true)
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

    private func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - 翻页自动取消已读完

    /// markFinished → 重新打开后翻页：isFinished=false、progress 已写入、
    /// progressBeforeFinish 清空，书库 / 详情页直接显示新百分比。
    func testPageTurnAfterReopenClearsFinishedAndPersistsProgress() throws {
        let store = makeStore()
        var book = Book(title: "重新阅读", author: "作者", progress: 0.42)
        book.id = UUID()
        store.books = [book]

        store.markFinished(book)
        let finished = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertTrue(finished.isFinished)
        XCTAssertEqual(finished.progress, 1)
        XCTAssertEqual(finished.progressBeforeFinish ?? 0, 0.42, accuracy: 0.0001)

        // 重新打开书后用户翻页（progress < 1）：自动取消已读完。
        store.markOpened(finished, progress: 0.5)

        let rereading = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertFalse(rereading.isFinished, "重新阅读翻页后必须自动取消已读完")
        XCTAssertEqual(rereading.progress, 0.5, accuracy: 0.0001, "新进度必须写进书架")
        XCTAssertNil(rereading.progressBeforeFinish, "已用新进度接续阅读，完成前快照必须清空")
        XCTAssertEqual(rereading.progressText, "50%", "书库 / 详情页应显示新百分比，而不是「已读完」")

        // 落盘内容与内存一致（重启后不能又变回已读完）。读隔离 store 的临时文件。
        let url = store.fileURL
        let data = try Data(contentsOf: url)
        let persisted = try XCTUnwrap(
            try JSONDecoder().decode([Book].self, from: data).first { $0.id == book.id }
        )
        XCTAssertFalse(persisted.isFinished)
        XCTAssertEqual(persisted.progress, 0.5, accuracy: 0.0001)
    }

    /// 只是打开书（不翻页）不能取消已读完：`progress` 为 nil 时只刷新最近打开。
    func testOpeningWithoutPageTurnKeepsFinishedState() throws {
        let store = makeStore()
        var book = Book(title: "只打开", author: "", progress: 0.3)
        book.id = UUID()
        store.books = [book]
        store.markFinished(book)

        let finished = try XCTUnwrap(store.books.first { $0.id == book.id })
        store.markOpened(finished)

        let after = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertTrue(after.isFinished)
        XCTAssertEqual(after.progress, 1)
        XCTAssertEqual(after.progressBeforeFinish ?? 0, 0.3, accuracy: 0.0001)
    }

    /// 程序化落页（恢复位置 / 重排）即使带 progress 也不能取消已读完。
    func testProgrammaticRestoreDoesNotCancelFinished() throws {
        let store = makeStore()
        var book = Book(title: "恢复落页", author: "", progress: 0.25)
        book.id = UUID()
        store.books = [book]
        store.markFinished(book)

        let finished = try XCTUnwrap(store.books.first { $0.id == book.id })
        store.markOpened(finished, progress: 0.25, resumeIfFinished: false)

        let after = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertTrue(after.isFinished, "恢复落页不是用户重新阅读，不能取消已读完")
        XCTAssertEqual(after.progress, 0.25, accuracy: 0.0001)
        XCTAssertEqual(after.progressBeforeFinish ?? 0, 0.25, accuracy: 0.0001)
    }

    // MARK: - 重开落页

    /// 重开落页优先 progressBeforeFinish，不按记录里的末页 / 100% 落页。
    func testFinishedResumeUsesProgressBeforeFinish() {
        let resume = ReaderPageLogic.resumeProgressAfterFinish(progressBeforeFinish: 0.42)
        XCTAssertEqual(resume, 0.42, accuracy: 0.0001)

        // 记录页号 500 越界、locator 为 nil：按 42% 换算到 100 页的第 42 页（下标 41），
        // 绝不能因为记录 progress=1 / 页号在末页而落到 100%。
        let page = ReaderPageLogic.resolveRestoredPage(
            pageNumber: 500,
            progress: resume,
            pageCount: 100,
            locatorPage: nil
        )
        XCTAssertEqual(page, 41)
    }

    /// 没有完成前快照（旧数据 / 在末页直接标记）：回到第一页。
    func testFinishedResumeWithoutSnapshotStartsAtFirstPage() {
        let resume = ReaderPageLogic.resumeProgressAfterFinish(progressBeforeFinish: nil)
        XCTAssertEqual(resume, 0)

        let page = ReaderPageLogic.resolveRestoredPage(
            pageNumber: 500,
            progress: resume,
            pageCount: 100,
            locatorPage: nil
        )
        XCTAssertEqual(page, 0, "没有完成前进度时必须从第一页开始，不能落末页")
    }

    /// 快照本身就是 100%（在末页自动完成）不是有效的重读落点。
    func testFinishedResumeTreatsFullProgressSnapshotAsFirstPage() {
        XCTAssertEqual(
            ReaderPageLogic.resumeProgressAfterFinish(progressBeforeFinish: 1),
            0
        )
    }

    // MARK: - 服务端兼容

    /// 服务器 home.json 里更早的 isFinished=true：本机正在重新阅读（未读完、
    /// 读到一半、最近打开不早于那条记录）时不能把本机打回已读完 / 100%。
    func testServerFinishedEntryDoesNotOverrideLocalRereading() throws {
        let store = makeStore()
        let identity = "smb://nas.local:445/books/Books"
        var book = Book(title: "服务器重读", author: "", progress: 0.4)
        book.id = UUID()
        book.origin = .server
        book.remotePath = "/Books/重读.epub"
        book.remoteShelfIdentity = identity
        book.lastOpened = Date()
        store.books = [book]

        let entry = HomeIndexEntry(
            bookKey: "key",
            relativePath: "/Books/重读.epub",
            title: "服务器重读",
            lastOpened: stamp(Date().addingTimeInterval(-3600)),
            progress: 1,
            updatedAt: stamp(Date()),
            deviceName: "另一台设备",
            isFinished: true
        )
        store.applyHomeIndex(
            HomeIndex(version: 1, books: [entry], updatedAt: stamp(Date())),
            identity: identity
        )

        let after = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertFalse(after.isFinished, "服务器更早的已读完不能覆盖本机重新阅读")
        XCTAssertEqual(after.progress, 0.4, accuracy: 0.0001)
    }

    /// 本机还没开始重读（progress=0）时，服务器的新完成状态仍然要采纳，
    /// 保证 `keepsLocalResumeState` 只拦「本机正在读」的真实冲突。
    func testServerFinishedEntryAppliesWhenLocalHasNotStartedRereading() throws {
        let store = makeStore()
        let identity = "smb://nas.local:445/books/Books"
        var book = Book(title: "服务器已读完", author: "", progress: 0)
        book.id = UUID()
        book.origin = .server
        book.remotePath = "/Books/已读完.epub"
        book.remoteShelfIdentity = identity
        book.lastOpened = Date().addingTimeInterval(-7200)
        store.books = [book]

        let entry = HomeIndexEntry(
            bookKey: "key2",
            relativePath: "/Books/已读完.epub",
            title: "服务器已读完",
            lastOpened: stamp(Date().addingTimeInterval(-60)),
            progress: 1,
            updatedAt: stamp(Date()),
            deviceName: "另一台设备",
            isFinished: true
        )
        store.applyHomeIndex(
            HomeIndex(version: 1, books: [entry], updatedAt: stamp(Date())),
            identity: identity
        )

        let after = try XCTUnwrap(store.books.first { $0.id == book.id })
        XCTAssertTrue(after.isFinished)
    }

    /// 纯判定：本机读到一半且打开时间不早于远端条目时，才保留本机状态。
    func testKeepsLocalResumeStateOnlyForActiveReading() {
        let local = Book(title: "本机", author: "", progress: 0.5,
                         lastOpened: Date())
        let entry = HomeIndexEntry(
            bookKey: "k", relativePath: "/书.epub", title: "书",
            lastOpened: stamp(Date().addingTimeInterval(-3600)),
            progress: 1, updatedAt: stamp(Date()),
            deviceName: "远端", isFinished: true
        )
        XCTAssertTrue(LibraryStore.keepsLocalResumeState(local: local, entry: entry))

        var unread = local
        unread.progress = 0
        XCTAssertFalse(LibraryStore.keepsLocalResumeState(local: unread, entry: entry))

        var alreadyFinished = local
        alreadyFinished.isFinished = true
        XCTAssertFalse(LibraryStore.keepsLocalResumeState(local: alreadyFinished, entry: entry))
    }
}
