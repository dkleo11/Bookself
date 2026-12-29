import XCTest
@testable import Bookself

/// 同步进度回退（P0-1 / P1-3）与同步转圈无界等待（fullSync / syncNow 超时）回归。
@MainActor
final class SyncHangFixTests: XCTestCase {

    private let identity = "smb://nas.local:445/books/Books"
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "BookselfTests.SyncHangFix.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncHangFixTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    // MARK: - Fakes

    private actor FakeRemote: SidecarRemote {
        var current: BookRecord?
        var saveCount = 0

        init(current: BookRecord? = nil) { self.current = current }

        func loadRecord(bookKey: String) async throws -> BookRecord? { current }

        func saveRecord(_ record: BookRecord) async throws {
            saveCount += 1
            current = record
        }

        func saveRecordPreferScalars(_ record: BookRecord) async throws {
            saveCount += 1
            current = record
        }

        func snapshot() -> BookRecord? { current }
    }

    private final class MemMeta: SyncMetaStore, @unchecked Sendable {
        var bases: [String: BookRecord] = [:]
        var pendings: [String: PendingEdit] = [:]
        func readBaseline(_ bookKey: String) -> BookRecord? { bases[bookKey] }
        func writeBaseline(_ bookKey: String, _ record: BookRecord) -> Bool {
            bases[bookKey] = record
            return true
        }
        func clearBaseline(_ bookKey: String) { bases[bookKey] = nil }
        func readPending(_ bookKey: String) -> PendingEdit? { pendings[bookKey] }
        func writePending(_ bookKey: String, _ edit: PendingEdit) -> Bool {
            pendings[bookKey] = edit
            return true
        }
        func clearPending(_ bookKey: String) { pendings[bookKey] = nil }
    }

    // MARK: - Fixtures

    private func serverBook(_ title: String, progress: Double) -> Book {
        var book = Book(title: title, author: "", progress: progress)
        book.id = UUID()
        book.origin = .server
        book.remotePath = "/Books/\(title).epub"
        book.remoteShelfIdentity = identity
        return book
    }

    private func record(
        progress: Double,
        page: Int? = 154,
        bookmarks: [BookBookmark] = [],
        updatedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> BookRecord {
        var record = BookRecord(bookKey: "key", relativePath: "/Books/伦敦蒙难记.epub", title: "伦敦蒙难记")
        record.progress = progress
        record.page = page
        record.bookmarks = bookmarks
        record.updatedAt = updatedAt
        record.deviceName = "test-device"
        return record
    }

    private func makeLibrary(_ books: [Book]) -> LibraryStore {
        let store = LibraryStore(
            isolatedFileURL: tempDirectory.appendingPathComponent("library.json"),
            defaults: defaults
        )
        store.cancelRecordWriter = { _, _, _ in }
        store.books = books
        return store
    }

    private func bookmark(_ id: UUID, page: Int) -> BookBookmark {
        BookBookmark(
            id: id, locator: "page:\(page)", page: page,
            label: "bm", createdAt: Date(timeIntervalSince1970: 500)
        )
    }

    private func coordinator(full: TimeInterval = 0.15, manual: TimeInterval = 0.15) -> ReaderSyncCoordinator {
        ReaderSyncCoordinator(fullSyncTimeout: full, manualSyncTimeout: manual)
    }

    // MARK: - P0-1 手动同步不得用旧 baseline 覆盖领先的本机进度

    func testManualSyncPushesLeadingLibraryProgressInsteadOfRollingBackToBaseline() async {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554)
        let remote = FakeRemote(current: baseline)
        let meta = MemMeta()
        meta.bases["key"] = baseline

        let local = BookRecordSyncPlanner.manualSyncLocal(
            pending: nil,
            baseline: baseline,
            libraryProgress: book.progress,
            libraryIsFinished: book.isFinished
        )
        XCTAssertEqual(local?.progress ?? -1, 0.7149, accuracy: 1e-9,
                       "手动同步底稿必须并入领先的书库进度，不能原样拿旧 baseline 0.6554 当底稿")

        guard let local else { return XCTFail("有 baseline 时必须能构造手动同步底稿") }
        switch BookRecordSyncPlanner.plan(local: local, remote: baseline, base: baseline) {
        case .push(let toPush):
            XCTAssertEqual(toPush.progress, 0.7149, accuracy: 1e-9,
                           "领先的本机进度必须成为 push 内容")
        case .upToDate:
            XCTFail("服务器未变时不能判 .upToDate(baseline)，否则后续 applySynced 会把 71% 改回 66%")
        default:
            XCTFail("预期 .push，实际 planner 走了其他分支")
        }

        let syncer = BookRecordSyncer(
            remote: remote,
            meta: meta,
            now: { Date(timeIntervalSince1970: 2_000) },
            deviceName: { "test-device" }
        )
        let outcome = await syncer.sync(bookKey: "key", local: local)
        guard case .synchronized(let synced, let wroteRemote) = outcome else {
            return XCTFail("预期同步成功，实际：\(outcome)")
        }
        XCTAssertTrue(wroteRemote, "领先的本机进度必须真正推到服务器，不能只是丢弃不推")
        XCTAssertEqual(synced.progress, 0.7149, accuracy: 1e-9)
        let remoteProgress = await remote.snapshot()?.progress ?? -1
        XCTAssertEqual(remoteProgress, 0.7149, accuracy: 1e-9,
                       "服务器记录必须更新为领先的本机进度 0.7149，而不是停在 0.6554")

        RecordSyncUI.applySynced(outcome, book: book, library: library)
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9,
                       "手动同步后卡片进度不得被旧 baseline 0.6554 改回去")
    }

    /// P1-1：无 pending / 无 baseline 的 seed 分支，服务器记录被抬成书库领先进度后
    /// planner 不能再按相同 updatedAt 判远端新而回退。
    func testManualSyncSeedWithoutBaselinePushesLeadingLibraryProgressAndPage() async {
        var book = serverBook("伦敦蒙难记", progress: 0.7149)
        book.currentPage = 200
        let library = makeLibrary([book])
        var remoteRecord = record(progress: 0.6554, page: 154)
        remoteRecord.locator = "ep:old:10:5:old"
        let remote = FakeRemote(current: remoteRecord)
        let meta = MemMeta() // 既没有 baseline 也没有 pending

        guard let anchor = BookRecordSyncPlanner.manualSyncRemoteSeed(remoteRecord) else {
            return XCTFail("服务器有有效记录时必须能作为 seed")
        }
        let local = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
            anchor,
            libraryProgress: book.progress,
            libraryIsFinished: book.isFinished,
            libraryPage: book.currentPage
        )
        XCTAssertEqual(local.progress, 0.7149, accuracy: 1e-9,
                       "seed 必须并入领先的书库进度")
        XCTAssertGreaterThan(local.updatedAt, remoteRecord.updatedAt,
                             "抬 progress 必须同步抬 updatedAt，否则 base==nil 时 isBodyNewer 仍判远端新（P1-1）")
        XCTAssertEqual(local.page, 200, "页码必须随进度一起晋升，不能保留旧第 154 页")
        XCTAssertNil(local.locator, "旧 locator 指向被抬升前的旧位置，抬进度后必须清掉")

        switch BookRecordSyncPlanner.plan(local: local, remote: remoteRecord, base: nil) {
        case .push(let toPush):
            XCTAssertEqual(toPush.progress, 0.7149, accuracy: 1e-9)
            XCTAssertEqual(toPush.page, 200)
            XCTAssertNil(toPush.locator)
        case .pull(let pulled):
            XCTFail("无 baseline seed 分支不能判 .pull(remote \(pulled.progress))，否则会把 0.7149 回退成 0.6554")
        default:
            XCTFail("无 baseline 且本机领先时必须 .push，实际 \(BookRecordSyncPlanner.plan(local: local, remote: remoteRecord, base: nil))")
        }

        let syncer = BookRecordSyncer(
            remote: remote,
            meta: meta,
            now: { Date(timeIntervalSince1970: 2_000) },
            deviceName: { "test-device" }
        )
        let outcome = await syncer.sync(bookKey: "key", local: local)
        guard case .synchronized(let synced, let wroteRemote) = outcome else {
            return XCTFail("预期同步成功，实际：\(outcome)")
        }
        XCTAssertTrue(wroteRemote, "无 baseline 的领先本机进度必须推到服务器")
        XCTAssertEqual(synced.progress, 0.7149, accuracy: 1e-9)
        let remoteProgress = await remote.snapshot()?.progress ?? -1
        XCTAssertEqual(remoteProgress, 0.7149, accuracy: 1e-9,
                       "服务器记录必须更新为 0.7149，不能被 seed 分支回退")
        RecordSyncUI.applySynced(outcome, book: book, library: library)
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9,
                       "手动同步后卡片进度必须保持 0.7149")
    }

    func testManualSyncDoesNotOverrideCancelPendingOrFinishedWithLibraryProgress() {
        var cancelled = record(progress: 0, page: nil)
        cancelled.cancelled = true
        let kept = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
            cancelled, libraryProgress: 0.8, libraryIsFinished: false
        )
        XCTAssertEqual(kept.progress, 0, "取消 pending 的 0 进度不能被旧书库进度覆盖")
        XCTAssertTrue(kept.cancelled == true)

        var baseline = record(progress: 0.4)
        let finished = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
            baseline, libraryProgress: 0.9, libraryIsFinished: true
        )
        XCTAssertEqual(finished.progress, 0.4, "已读完书不走手动进度抬升，完成状态由完成通道处理")

        baseline.progress = 0.8
        let lower = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
            baseline, libraryProgress: 0.2, libraryIsFinished: false
        )
        XCTAssertEqual(lower.progress, 0.8, "书库进度落后时不能把底稿改低")
    }

    // MARK: - P1-3 全量拉取：远端只改集合时保留领先本机进度

    func testPullWithCollectionOnlyChangePreservesLeadingLocalProgress() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let first = bookmark(UUID(), page: 10)
        let second = bookmark(UUID(), page: 100)
        let baseline = record(progress: 0.6554, bookmarks: [first])
        var remote = baseline
        remote.bookmarks = [first, second]
        remote.updatedAt = Date(timeIntervalSince1970: 2_000)

        XCTAssertTrue(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: remote, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "远端只加书签、标量仍等于 baseline 且本机 71% 领先 → 必须保留本机进度"
        )
        let result = RecordSyncUI.applyPulled(remote, baseline: baseline, book: book, library: library)
        XCTAssertEqual(result, .preservedLocal,
                       "纯集合更新不得把领先的 71% 写回旧 baseline 66%（P1-3）")
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9,
                       "全量拉取后书库进度必须保持 0.7149")

        // 远端标量真的变了：照常应用（不能把正常跨设备进度挡住）。
        var advanced = remote
        advanced.progress = 0.82
        let secondPass = RecordSyncUI.applyPulled(
            advanced, baseline: baseline, book: book, library: library
        )
        XCTAssertEqual(secondPass, .changed, "远端进度真的更新到 82% 时必须应用")
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.82, accuracy: 1e-9)
    }

    func testPullStillCorrectsWhenLocalIsBehindBaseline() {
        let book = serverBook("伦敦蒙难记", progress: 0.02)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554, bookmarks: [bookmark(UUID(), page: 10)])
        var remote = baseline
        remote.bookmarks.append(bookmark(UUID(), page: 100))

        XCTAssertFalse(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: remote, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "本机落后时不能触发领先保护"
        )
        let result = RecordSyncUI.applyPulled(remote, baseline: baseline, book: book, library: library)
        XCTAssertEqual(result, .changed, "本机 2% 落后 baseline 66% 时仍要纠正")
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.6554, accuracy: 1e-9)
    }

    /// P1-2：baseline 为空 / 远端只改 page-locator / 远端小幅前进仍低于本机，
    /// 三种情况都必须保留领先的本地进度，不能写回远端旧值。
    func testPullPreservesLeadingProgressWithoutBaselineAndForPageOnlyOrSmallAdvance() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554, page: 154)

        // 1) baseline 为空（升级后首次全量拉取）。
        XCTAssertTrue(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: baseline, baseline: nil,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "baseline 为空时本机 71% 仍领先远端 66%，必须保留本机进度"
        )
        XCTAssertEqual(
            RecordSyncUI.applyPulled(baseline, baseline: nil, book: book, library: library),
            .preservedLocal,
            "首次全量拉取（无 baseline）不得把 0.7149 回退成 0.6554"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9)

        // 2) 远端只改 page / locator（progress 仍等于 baseline）。
        var pageOnly = baseline
        pageOnly.page = 170
        pageOnly.locator = "ep:chapter5:120:10:quote"
        pageOnly.updatedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertTrue(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: pageOnly, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "远端只改 page/locator、progress 未变且仍低于本机，必须保留本机进度"
        )
        XCTAssertEqual(
            RecordSyncUI.applyPulled(pageOnly, baseline: baseline, book: book, library: library),
            .preservedLocal,
            "远端只改页码/locator 不得把领先进度写回旧 baseline"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9)

        // 3) 远端进度小幅前进（66% → 70%）但仍低于本机 71.49%。
        var smallAdvance = baseline
        smallAdvance.progress = 0.70
        smallAdvance.updatedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertTrue(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: smallAdvance, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "远端只到 70%、本机 71.49% 领先，不能把卡片进度往回拉"
        )
        XCTAssertEqual(
            RecordSyncUI.applyPulled(smallAdvance, baseline: baseline, book: book, library: library),
            .preservedLocal,
            "远端小幅前进但仍低于本机时必须保留本机进度"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9)
    }

    /// P1-2：远端取消是完成状态事实，不能被领先保护挡住。
    func testPullAppliesRemoteCancelInsteadOfPreservingLeadingProgress() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554)
        var cancelled = record(progress: 0, page: nil, updatedAt: Date(timeIntervalSince1970: 3_000))
        cancelled.cancelled = true
        cancelled.finishedChangedAt = Date(timeIntervalSince1970: 3_000)

        XCTAssertFalse(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: cancelled, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "远端取消是完成状态事件，必须走正常应用"
        )
        XCTAssertEqual(
            RecordSyncUI.applyPulled(cancelled, baseline: baseline, book: book, library: library),
            .changed,
            "远端取消记录必须应用，不能被领先进度保护吞掉"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 0, accuracy: 1e-9,
                       "远端取消后卡片进度必须落到 0")
    }

    /// P1-2：远端读到 100% 是完成事件，不能被领先保护挡住。
    func testPullAppliesRemoteHundredPercentInsteadOfPreservingLeadingProgress() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554)
        var finished = record(progress: 1.0, page: 300, updatedAt: Date(timeIntervalSince1970: 3_000))
        finished.finishedChangedAt = Date(timeIntervalSince1970: 3_000)

        XCTAssertFalse(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: finished, baseline: baseline,
                localProgress: book.progress, isFinished: book.isFinished
            ),
            "远端 100% 是完成事件，必须正常应用"
        )
        XCTAssertEqual(
            RecordSyncUI.applyPulled(finished, baseline: baseline, book: book, library: library),
            .changed,
            "远端 100% 记录必须应用，不能被领先进度保护挡住"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 1, accuracy: 1e-9)
        XCTAssertTrue(library.books.first?.isFinished == true, "远端 100% 必须归一成已读完")
    }

    /// P1-2：`.preservedLocal` 也必须推进 baseline / 指纹，下一轮同指纹不再逐本重读。
    func testPreservedLocalPullPersistsBaselineAndServerStamp() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let first = bookmark(UUID(), page: 10)
        let baseline = record(progress: 0.6554, bookmarks: [first])
        var remote = baseline
        remote.bookmarks = [first, bookmark(UUID(), page: 100)]
        remote.updatedAt = Date(timeIntervalSince1970: 2_000)

        let result = RecordSyncUI.applyPulled(
            remote, baseline: baseline, book: book, library: library
        )
        XCTAssertEqual(result, .preservedLocal)
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9)

        let meta = FileSyncMetaStore(directory: tempDirectory.appendingPathComponent("pull-meta", isDirectory: true))
        let stamp = RemoteFileStamp(modifiedAt: Date(timeIntervalSince1970: 2_000), byteCount: 321)
        let written = ReaderSyncCoordinator.persistPulledBaselines(
            [AppliedPullRecord(key: "key", record: remote, stamp: stamp)],
            meta: meta
        )
        XCTAssertEqual(written, ["key"], "preservedLocal 确认过的记录必须落 baseline")
        let stored = meta.readBaseline("key")
        XCTAssertEqual(stored?.progress ?? -1, 0.6554, accuracy: 1e-9)
        XCTAssertEqual(stored?.bookmarks.count, 2, "baseline 必须包含远端新集合")
        XCTAssertEqual(meta.readServerStamp("key"), stamp,
                       "preservedLocal 后必须同时推进服务器文件指纹")
    }

    // MARK: - P2-6 applyReporting 不把无变化 / 被拒绝记录算作已拉取

    func testApplyReportingDistinguishesChangedGuardedAndMissingBook() {
        var book = serverBook("已读完", progress: 1.0)
        book.isFinished = true
        let library = makeLibrary([book])
        let stale = record(progress: 0.5, updatedAt: Date(timeIntervalSince1970: 1_500))

        XCTAssertTrue(
            RecordSyncUI.apply(stale, bookID: book.id, library: library),
            "兼容语义：书仍在库即返回 true（基线可以推进）"
        )
        XCTAssertEqual(
            RecordSyncUI.applyReporting(stale, bookID: book.id, library: library),
            .unchanged,
            "已读完书的 <1 记录被守卫拒绝，没有真实变化，不能计入 pulled（P2-6）"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 1.0)
        XCTAssertEqual(
            RecordSyncUI.applyReporting(stale, bookID: UUID(), library: library),
            .missingBook,
            "书不在库必须与无变化 / 被拒绝区分"
        )
    }

    /// P2-1：非有限 progress 记录不能应用、不能确认 baseline；旧实现返回 .unchanged
    /// 让 apply 从 false 变 true 且 pullRecords 还会推进 baseline。
    func testNonFinitePullRecordDoesNotConfirmOrAdvanceBaseline() {
        let book = serverBook("伦敦蒙难记", progress: 0.7149)
        let library = makeLibrary([book])
        let baseline = record(progress: 0.6554)
        var nanRecord = record(progress: .nan)
        nanRecord.updatedAt = Date(timeIntervalSince1970: 2_000)

        XCTAssertFalse(
            RecordSyncUI.apply(nanRecord, bookID: book.id, library: library),
            "NaN progress 的 apply 必须保持旧语义返回 false（不能因为重构变成 true）"
        )
        let reported = RecordSyncUI.applyReporting(nanRecord, bookID: book.id, library: library)
        XCTAssertEqual(reported, .invalid,
                       "非有限 progress 必须与 .unchanged 区分，不能伪装成已确认")
        XCTAssertFalse(reported.confirmsPulledRecord,
                       "非有限记录不得推进 baseline / 文件指纹")
        XCTAssertEqual(
            RecordSyncUI.applyPulled(nanRecord, baseline: baseline, book: book, library: library),
            .invalid,
            "拉取入口对非有限记录也必须返回不可确认"
        )
        XCTAssertEqual(library.books.first?.progress ?? -1, 0.7149, accuracy: 1e-9,
                       "非有限记录不得改动书库进度")
    }

    // MARK: - P2-2 拉取循环使用书库当前进度而非 home 同步前快照

    func testLiveBookForPullUsesCurrentLibraryProgress() {
        let book = serverBook("伦敦蒙难记", progress: 0.2)
        let library = makeLibrary([book])
        let staleSnapshot = library.books
        library.applyReadingRecord(bookID: book.id, progress: 0.6, page: nil)
        XCTAssertEqual(staleSnapshot.first?.progress ?? -1, 0.2, accuracy: 1e-9,
                       "前提：旧快照仍停在 0.2")
        XCTAssertEqual(
            ReaderSyncCoordinator.liveBookForPull(staleSnapshot[0], library: library).progress,
            0.6,
            accuracy: 1e-9,
            "拉取循环必须读取 home 同步后的书库当前进度 0.6，不能用旧快照 0.2 做漂移判定"
        )
    }

    // MARK: - 转圈：fullSync / syncNow 等待有明确上界且退出路径复位状态

    func testFullSyncDeadlineShowsErrorAndResetsRunningState() async {
        let defaults = UserDefaults.standard
        let oldAt = defaults.object(forKey: "bookself.sync.lastFullSyncAt")
        let oldSummary = defaults.string(forKey: "bookself.sync.lastFullSyncSummary")
        defer {
            if let oldAt { defaults.set(oldAt, forKey: "bookself.sync.lastFullSyncAt") }
            else { defaults.removeObject(forKey: "bookself.sync.lastFullSyncAt") }
            if let oldSummary { defaults.set(oldSummary, forKey: "bookself.sync.lastFullSyncSummary") }
            else { defaults.removeObject(forKey: "bookself.sync.lastFullSyncSummary") }
        }

        let coordinator = coordinator()
        // 不可被 Task cancellation 打断的「底层 SMB 孤儿」：模拟超时后底层调用晚返回。
        var resumeOrphan: CheckedContinuation<Void, Never>?
        let started = Date()
        let report = await coordinator.runFullSyncWithDeadline(timeout: 0.15) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                resumeOrphan = continuation
            }
            var report = FullSyncReport()
            report.planSynced = true
            report.homeSynced = true
            return report
        }
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 2.0,
                          "挂死的 fullSync 操作必须在超时后立刻返回，不能一直转圈")
        XCTAssertFalse(coordinator.isFullSyncRunning,
                       "超时退出后必须复位 isFullSyncRunning")
        XCTAssertTrue(report.libraryError?.contains("同步超时") == true,
                      "超时必须有可见错误，不能只藏 spinner：\(report.libraryError ?? "nil")")
        XCTAssertTrue(report.libraryError?.contains("后台任务可能仍在收尾") == true,
                      "超时文案必须如实说明后台任务可能仍在收尾，不能假装已取消：\(report.libraryError ?? "nil")")
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(coordinator.lastFullSyncSummary.contains("未完成"),
                      "上次同步摘要必须如实显示未完成：\(coordinator.lastFullSyncSummary)")
        XCTAssertTrue(coordinator.lastFullSyncSummary.contains("超时"),
                      "上次同步摘要必须写明超时：\(coordinator.lastFullSyncSummary)")
        XCTAssertNotNil(resumeOrphan, "前提：孤儿操作已开始并卡住")
        XCTAssertTrue(coordinator.hasOrphanedFullSync,
                      "超时后孤儿尚未结束必须保持标记（P1-4）")

        // P1-4：孤儿未结束前，不允许第二条 fullSync 并发写 home.json / states。
        let blocked = await coordinator.runFullSyncWithDeadline(timeout: 1.0) {
            var report = FullSyncReport()
            report.libraryCount = 999
            report.planSynced = true
            report.homeSynced = true
            return report
        }
        XCTAssertTrue(blocked.libraryError?.contains("收尾") == true,
                      "孤儿未结束时新的全量同步必须被拒绝：\(blocked.libraryError ?? "nil")")
        XCTAssertNil(blocked.libraryCount, "被拒绝的第二条全量同步不能真正执行")
        XCTAssertFalse(coordinator.isFullSyncRunning)

        // 孤儿返回后令牌清除，下一次全量同步可以正常开始。
        resumeOrphan?.resume()
        let waitDeadline = Date().addingTimeInterval(2)
        while coordinator.hasOrphanedFullSync && Date() < waitDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(coordinator.hasOrphanedFullSync, "孤儿返回后必须清除运行令牌")

        let next = await coordinator.runFullSyncWithDeadline(timeout: 1.0) {
            var report = FullSyncReport()
            report.libraryCount = 1
            report.planSynced = true
            report.homeSynced = true
            return report
        }
        XCTAssertNil(next.libraryError, "超时孤儿收尾后必须能正常开始下一次全量同步")
        XCTAssertFalse(coordinator.isFullSyncRunning)
        XCTAssertFalse(coordinator.hasOrphanedFullSync)
    }

    func testManualSyncWaitTimeoutResetsStateAndShowsAlert() async {
        let coordinator = coordinator()
        let started = Date()
        let outcome = await coordinator.awaitManualSyncWait(key: "key", timeout: 0.15) {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return .synchronized(record: BookRecord(bookKey: "key", relativePath: "", title: ""), wroteRemote: false)
        }
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 2.0,
                          "串行链挂死时手动同步必须在超时后返回，不能永远停在 inProgress")
        XCTAssertNil(outcome)
        XCTAssertEqual(coordinator.states["key"], .failed,
                       "超时后 states[key] 必须复位为 .failed，不能留在 .inProgress")
        XCTAssertEqual(coordinator.alert?.title, "同步超时",
                       "超时必须给出用户可见错误，不能只藏 spinner")
        XCTAssertTrue(coordinator.alert?.message.contains("秒") == true,
                      "错误文案应说明等待了多久：\(coordinator.alert?.message ?? "nil")")
        XCTAssertFalse(coordinator.alert?.message.contains("没有改动服务器") == true,
                       "超时只是放弃等待，不能声称没有改动服务器上的记录：\(coordinator.alert?.message ?? "nil")")
        XCTAssertTrue(coordinator.alert?.message.contains("后台可能仍在完成") == true,
                      "超时文案必须说明后台写入可能继续：\(coordinator.alert?.message ?? "nil")")
    }

    /// P1-3：超时后孤儿闭包晚到的 `.notSynced` / alert 不得覆盖 `.failed` / 超时提示。
    func testLateManualSyncFailureAfterTimeoutDoesNotOverwriteFailedState() async {
        let coordinator = coordinator()
        let token = SyncAttemptToken()
        var resumeLate: CheckedContinuation<Void, Never>?
        let outcome = await coordinator.awaitManualSyncWait(key: "late", timeout: 0.1, token: token) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                resumeLate = continuation
            }
            coordinator.applyManualSyncFailure(
                key: "late",
                token: token,
                state: .notSynced,
                alert: SyncAlert(title: "无法读取服务器上的阅读记录", message: "晚到失败")
            )
            return nil
        }
        XCTAssertNil(outcome)
        XCTAssertEqual(coordinator.states["late"], .failed)
        XCTAssertEqual(coordinator.alert?.title, "同步超时")
        XCTAssertTrue(token.abandoned, "超时后本次尝试令牌必须标成 abandoned")
        XCTAssertNotNil(resumeLate, "前提：孤儿闭包已开始并卡住")

        resumeLate?.resume()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(coordinator.states["late"], .failed,
                       "超时后晚到的 .notSynced 不得覆盖 .failed（P1-3）")
        XCTAssertEqual(coordinator.alert?.title, "同步超时",
                       "超时后晚到的 alert 不得覆盖超时提示（P1-3）")
    }

    /// P1-5：默认全量超时必须覆盖实测首轮 2–3 分钟的 280 本同步。
    func testFullSyncDefaultTimeoutCoversLargeFirstRound() {
        XCTAssertGreaterThanOrEqual(
            ReaderSyncCoordinator.defaultFullSyncTimeout, 240,
            "首轮 274 本实测 2–3 分钟；45s 会把正常首轮稳定判成超时失败（P1-5）"
        )
        XCTAssertGreaterThan(
            ReaderSyncCoordinator.defaultFullSyncTimeout,
            ReaderSyncCoordinator.passivePullInterval + 60,
            "全量预算必须明显大于增量路径加被动等待，不能把 waitForPassivePull 算进同一硬预算"
        )
    }

    func testManualSyncWaitClearsInProgressWhenOperationReturnsNil() async {
        let coordinator = coordinator()
        let outcome = await coordinator.awaitManualSyncWait(key: "key2", timeout: 1.0) {
            return nil
        }
        XCTAssertNil(outcome)
        XCTAssertEqual(coordinator.states["key2"], .notSynced,
                       "排队期间配置变化 / 无结果时也必须把 inProgress 复位为 notSynced")
        XCTAssertNil(coordinator.alert)
    }

    /// 纯计时器契约：超时返回 timedOut，正常完成返回 finished。
    func testMainActorTimeoutReturnsTimedOutAndFinished() async {
        let timed = await MainActorTimeout.race(seconds: 0.05) { () -> Int in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return 1
        }
        if case .finished = timed {
            XCTFail("挂死操作必须返回 timedOut")
        }

        let fast = await MainActorTimeout.race(seconds: 1.0) { () -> Int in
            return 7
        }
        switch fast {
        case .finished(let value):
            XCTAssertEqual(value, 7)
        case .timedOut:
            XCTFail("未超时的操作必须返回 finished")
        }
    }

    // MARK: - 99% → 13% 回退同步回归（20261229-ios-sync99-fix）

    /// 有基线 99%、本机 99%、远端明确回退到 13%（未读完且未取消）：
    /// 拉取门控不得当成“本机领先”挡掉，必须应用 13% 到书库。
    @MainActor
    func testPullAppliesRemoteRegressionFromNinetyNineToThirteenWithBaseline() {
        let now = Date(timeIntervalSince1970: 2_000)
        var book = Book(title: "酒徒", author: "刘以鬯")
        book.origin = .server
        book.remotePath = "酒徒.epub"
        book.progress = 0.99
        book.isFinished = false
        book.lastOpened = now

        let library = LibraryStore()
        library.books = [book]

        let baseline = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.99,
            page: 99,
            updatedAt: now.addingTimeInterval(-60)
        )
        let remote = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.13,
            page: 13,
            updatedAt: now.addingTimeInterval(60)
        )

        XCTAssertFalse(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: remote,
                baseline: baseline,
                localProgress: 0.99,
                isFinished: false,
                localLastOpened: book.lastOpened
            ),
            "远端相对 baseline 明确回退（0.99 → 0.13）时不能触发领先保护"
        )

        let result = RecordSyncUI.applyPulled(remote, baseline: baseline, book: book, library: library)
        XCTAssertEqual(result, .changed)
        XCTAssertEqual(library.books[0].progress, 0.13, accuracy: 0.0001)
        XCTAssertEqual(library.books[0].currentPage, 13)
        XCTAssertFalse(library.books[0].isFinished)
    }

    /// 无基线、本机 99%（lastOpened 较旧）、远端 13%（updatedAt 严格更晚）：
    /// 拉取门控不得挡掉更晚的远端 13%。
    @MainActor
    func testPullAppliesRemoteRegressionFromNinetyNineToThirteenWithoutBaselineWhenRemoteIsNewer() {
        let oldOpen = Date(timeIntervalSince1970: 1_000)
        let newerRemote = Date(timeIntervalSince1970: 2_000)
        var book = Book(title: "酒徒", author: "刘以鬯")
        book.origin = .server
        book.remotePath = "酒徒.epub"
        book.progress = 0.99
        book.isFinished = false
        book.lastOpened = oldOpen

        let library = LibraryStore()
        library.books = [book]

        let remote = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.13,
            page: 13,
            updatedAt: newerRemote
        )

        XCTAssertFalse(
            RecordPullGate.preservesLeadingLocalProgress(
                remote: remote,
                baseline: nil,
                localProgress: 0.99,
                isFinished: false,
                localLastOpened: oldOpen
            ),
            "无基线但远端 updatedAt 严格晚于本机 lastOpened 时必须采纳远端 13%"
        )

        let result = RecordSyncUI.applyPulled(remote, baseline: nil, book: book, library: library)
        XCTAssertEqual(result, .changed)
        XCTAssertEqual(library.books[0].progress, 0.13, accuracy: 0.0001)
        XCTAssertEqual(library.books[0].currentPage, 13)
        XCTAssertFalse(library.books[0].isFinished)
    }

    /// 手动 syncNow seed 分支与 manualSyncLocal：当本机 lastOpened 早于远端/基线 updatedAt，
    /// 陈旧的本机 99% 不得被当成“领先改动”覆盖回服务器 13%。
    func testManualSyncDoesNotOverwriteNewerThirteenPercentWithStaleNinetyNinePercent() {
        let oldOpen = Date(timeIntervalSince1970: 1_000)
        let newerRemote = Date(timeIntervalSince1970: 2_000)
        let anchor = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.13,
            locator: "cfi(/13)",
            page: 13,
            updatedAt: newerRemote
        )

        let seeded = BookRecordSyncPlanner.adoptingLeadingLibraryProgress(
            anchor,
            libraryProgress: 0.99,
            libraryIsFinished: false,
            libraryPage: 99,
            libraryLocator: nil,
            libraryLastOpened: oldOpen,
            now: newerRemote.addingTimeInterval(30)
        )
        XCTAssertEqual(seeded.progress, 0.13, accuracy: 0.0001, "陈旧本机 99% 不得覆盖更新的远端 13%")
        XCTAssertEqual(seeded.page, 13)
        XCTAssertEqual(seeded.locator, "cfi(/13)")
        XCTAssertEqual(seeded.updatedAt, newerRemote)

        let manual = BookRecordSyncPlanner.manualSyncLocal(
            pending: nil,
            baseline: anchor,
            libraryProgress: 0.99,
            libraryIsFinished: false,
            libraryPage: 99,
            libraryLocator: nil,
            libraryLastOpened: oldOpen,
            now: newerRemote.addingTimeInterval(30)
        )
        XCTAssertEqual(manual?.progress ?? -1, 0.13, accuracy: 0.0001, "manualSyncLocal 也不得用陈旧 99% 覆盖新基线 13%")
        XCTAssertEqual(manual?.page, 13)
    }

    /// manualSyncLocal 在有 baseline=0.99、本机 0.99、远端 0.13 时，plan 应返回 .pull(remote)。
    func testManualSyncPlanPullsThirteenPercentWhenBaselineAndLocalAreNinetyNine() {
        let baseTime = Date(timeIntervalSince1970: 1_000)
        let remoteTime = Date(timeIntervalSince1970: 2_000)
        let baseline = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.99,
            page: 99,
            updatedAt: baseTime
        )
        let remote = BookRecord(
            bookKey: "jiutu",
            relativePath: "酒徒.epub",
            title: "酒徒",
            progress: 0.13,
            page: 13,
            updatedAt: remoteTime
        )
        let local = BookRecordSyncPlanner.manualSyncLocal(
            pending: nil,
            baseline: baseline,
            libraryProgress: 0.99,
            libraryIsFinished: false,
            libraryPage: 99,
            libraryLocator: nil,
            libraryLastOpened: baseTime
        )!

        let plan = BookRecordSyncPlanner.plan(local: local, remote: remote, base: baseline)
        if case .pull(let pulled) = plan {
            XCTAssertEqual(pulled.progress, 0.13, accuracy: 0.0001)
            XCTAssertEqual(pulled.page, 13)
        } else {
            XCTFail("期望 .pull(0.13)，实际为 \(plan)")
        }
    }
}
