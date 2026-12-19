import XCTest
@testable import Bookself

/// IOS 侧两条审计遗留的回归测试。
///
/// 1. `LibraryStore.isLoadingLibrary` 以前没有任何界面消费者：大书库（`library.json`
///    超过 `asyncLoadThreshold`）冷启动把读盘 / 解码挪到后台，这段窗口 `books` 是空的，
///    书库页会先闪一下「这里还没有图书」。现在 `LibraryView` 把它并入空态判定，
///    显示 `ProgressView + 正在载入书库…` 占位。
/// 2. `LibraryStore.replayLocalFallbackCancelPendings` 扫 `pending/*.json` 时没排除
///    阅读计划键：P0-04 已把计划元数据搬到 `plan/`，但旧残留 / 异常路径写下的
///    `pending/reading-plan.json` 仍会被当成「待补写的取消记录」重放。
///
/// 隔离：所有落盘用例只写自己建的临时目录 + 独立 UserDefaults suite，
/// 绝不碰宿主 App 容器里的真实 `library.json` / `Records/SyncMeta`。
@MainActor
final class LibraryLoadingAndPendingTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDirectory: URL!
    private var suiteName: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("LibraryLoadingAndPending-\\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        suiteName = "BookselfTests.LibraryLoadingAndPending.\\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let tempDirectory {
            try? fileManager.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    // MARK: - 遗留 2：pending 扫描排除阅读计划键

    /// `pending/reading-plan.json` 即使内容恰好是一条「取消已读完」形状的 `PendingEdit`，
    /// 也不能被启动补写当成书重放、更不能被清掉。
    func testReplayCancelPendingsSkipsReadingPlanKey() async throws {
        let directory = tempDirectory.appendingPathComponent("sync-meta", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta = FileSyncMetaStore(directory: directory)

        // 旧版本残留 / 异常路径：pending/reading-plan.json，reason 与取消补写队列一致。
        var planRecord = BookRecord(bookKey: "reading-plan", relativePath: "", title: "阅读计划")
        planRecord.progress = 0.5
        XCTAssertTrue(
            meta.writePending("reading-plan", PendingEdit(
                record: planRecord,
                reason: ReaderSyncCoordinator.cancelPendingReason,
                stagedAt: Date()
            )),
            "夹具应写出 pending/reading-plan.json"
        )

        var realRecord = BookRecord(bookKey: "fallback-key", relativePath: "", title: "本机回退")
        realRecord.progress = 0.3
        XCTAssertTrue(meta.writePending("fallback-key", PendingEdit(
            record: realRecord,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: Date()
        )))

        let backend = RecordingBackend()
        let replayed = await LibraryStore.replayLocalFallbackCancelPendings(
            directory: directory, backend: backend
        )

        XCTAssertEqual(replayed, 1, "只补写真书；reading-plan 不是书，不能计入待补写条数")
        let savedKeys = await backend.savedKeys
        XCTAssertEqual(
            savedKeys, ["fallback-key"],
            "reading-plan 绝不能被当成取消记录写进记录后端"
        )
        XCTAssertNotNil(
            meta.readPending("reading-plan"),
            "reading-plan 残留文件不许因为「补写成功」被清掉（它不是书）"
        )
        XCTAssertNil(
            meta.readPending("fallback-key"),
            "真书补写成功后仍要清 pending"
        )
    }

    /// 计划文件在 pending 里时也不会阻断真书的补写：两条并存时真书照常重放。
    func testReplayCancelPendingsStillReplaysRealBooksAlongsideReadingPlan() async throws {
        let directory = tempDirectory.appendingPathComponent("sync-meta-mixed", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta = FileSyncMetaStore(directory: directory)
        let planRecord = BookRecord(bookKey: "reading-plan", relativePath: "", title: "阅读计划")
        _ = meta.writePending("reading-plan", PendingEdit(
            record: planRecord,
            reason: ReaderSyncCoordinator.cancelPendingReason,
            stagedAt: Date()
        ))
        var first = BookRecord(bookKey: "book-a", relativePath: "a.epub", title: "甲")
        first.progress = 0.1
        var second = BookRecord(bookKey: "book-b", relativePath: "b.epub", title: "乙")
        second.progress = 0.2
        _ = meta.writePending("book-a", PendingEdit(
            record: first, reason: ReaderSyncCoordinator.cancelPendingReason, stagedAt: Date()
        ))
        _ = meta.writePending("book-b", PendingEdit(
            record: second, reason: ReaderSyncCoordinator.cancelPendingReason, stagedAt: Date()
        ))

        let backend = RecordingBackend()
        let replayed = await LibraryStore.replayLocalFallbackCancelPendings(
            directory: directory, backend: backend
        )
        XCTAssertEqual(replayed, 2, "两本真书的取消记录都要补写")
        let savedKeys = await backend.savedKeys
        XCTAssertEqual(Set(savedKeys), ["book-a", "book-b"], "补写集合里不许出现 reading-plan")
        XCTAssertNotNil(meta.readPending("reading-plan"), "计划残留文件必须原样保留")
    }
}

// MARK: - 记录后端假实现

/// 只记下 `save` 过来的 key：用来断言「哪些 pending 被当成书重放了」。
private actor RecordingBackend: RecordBackend {
    private var saved: [String] = []

    var savedKeys: [String] { saved }

    func load(key: String) async throws -> BookRecord? { nil }

    func save(_ record: BookRecord) async throws { saved.append(record.bookKey) }

    func delete(key: String) async throws {}
}
