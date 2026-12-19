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

    // MARK: - 遗留 1：isLoadingLibrary 的后台窗口

    /// 大书库冷启动：超过阈值时必须先置 `isLoadingLibrary = true`，解码完再复位。
    ///
    /// 这次不会漏掉 true：`load()` 在 `init` 里同步置位，后台读完只把 `applyLoad`
    /// 排到主线程；本用例在同一个主线程 actor 上连续执行，不让出主线程之前
    /// `applyLoad` 不可能跑，所以断言的就是「后台窗口」本身。
    func testLargeLibrarySetsAndClearsIsLoadingLibrary() async throws {
        let libraryURL = tempDirectory.appendingPathComponent("library.json", isDirectory: false)
        let books = (0..<400).map { index -> Book in
            var book = Book(title: "大书库占位用例 \\(index)", author: "作者")
            book.blurb = String(repeating: "x", count: 1600)
            return book
        }
        let data = try JSONEncoder().encode(books)
        XCTAssertGreaterThan(
            data.count, LibraryStore.asyncLoadThreshold,
            "夹具必须超过后台解码阈值，否则走的是同步解码，测不到加载窗口"
        )
        try data.write(to: libraryURL, options: .atomic)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let store = LibraryStore(isolatedFileURL: libraryURL, defaults: defaults)

        XCTAssertTrue(
            store.isLoadingLibrary,
            "大书库冷启动必须在后台解码期间置 isLoadingLibrary = true（书库页据此显示占位而不是空态）"
        )

        // 让出主线程：applyLoad 有机会跑，后台窗口关闭。
        for _ in 0..<600 where store.isLoadingLibrary {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertFalse(
            store.isLoadingLibrary,
            "后台解码结束后必须复位 isLoadingLibrary，否则占位会永远盖住真实书库"
        )
        XCTAssertEqual(store.books.count, books.count, "解码完成后大书库必须完整出现在内存里")
    }

    // MARK: - 遗留 1：空态占位判定

    /// 空书架时的占位优先级：服务器列目录 > 本机后台解码 > 真空态。
    /// 这是视图空态分支直接调用的判定函数（`LibraryShelfPlaceholder.resolve`）。
    func testEmptyShelfPlaceholderPrefersLoadingOverEmptyState() {
        XCTAssertEqual(
            LibraryShelfPlaceholder.resolve(isLoadingRemoteShelf: true, isLoadingLibrary: false),
            .remoteLoading,
            "服务器列目录时仍走原来的服务器文案"
        )
        XCTAssertEqual(
            LibraryShelfPlaceholder.resolve(isLoadingRemoteShelf: false, isLoadingLibrary: true),
            .localLoading,
            "本机大书库后台解码时必须是加载占位，不能显示「这里还没有图书」"
        )
        XCTAssertEqual(
            LibraryShelfPlaceholder.resolve(isLoadingRemoteShelf: true, isLoadingLibrary: true),
            .remoteLoading,
            "两条同时成立时保持既有服务器分支优先（不改变服务器目录读取的行为）"
        )
        XCTAssertEqual(
            LibraryShelfPlaceholder.resolve(isLoadingRemoteShelf: false, isLoadingLibrary: false),
            .empty,
            "都不在加载才是真空态"
        )
    }

    /// 形状测试：`LibraryView` 的 `body` 里确实把 `library.isLoadingLibrary` 接进了空态分支。
    ///
    /// 为什么只能查源码形状：SwiftUI 的 `body` 没有可注入的状态（`isLoadingLibrary` 是
    /// `private(set)`，只能由真后台解码置位），工程里也没有 ViewInspector 之类的
    /// 视图树断言依赖。所以这里对**接线后**的源码形态做断言：一旦把消费点从空态分支
    /// 删掉（变异），本用例必须失败。
    func testLibraryViewWiresIsLoadingLibraryIntoEmptyState() throws {
        let viewURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()                       // BookselfTests/
            .deletingLastPathComponent()                       // 仓库根
            .appendingPathComponent("Bookself/Features/Library/LibraryView.swift")
        let source = try String(contentsOf: viewURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("isLoadingLibrary: library.isLoadingLibrary"),
            "LibraryView 必须把自己的 library.isLoadingLibrary 传进空态占位判定（审计遗留：这个 @Published 没有消费者）"
        )
        XCTAssertTrue(
            source.contains("case .localLoading:"),
            "空态分支必须处理本机后台解码（localLoading），只保留服务器分支等于没接线"
        )
        XCTAssertTrue(
            source.contains("正在载入书库…"),
            "本机加载占位要有自己的文案（ProgressView + 正在载入书库…）"
        )
        XCTAssertFalse(
            source.contains("LibraryLoadingShelf()"),
            "加载占位必须带来源文案，不能回退成无参构造"
        )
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
