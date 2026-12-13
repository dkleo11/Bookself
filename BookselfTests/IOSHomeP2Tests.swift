import XCTest
import UIKit
@testable import Bookself

/// 第一/二波审查 P2 集合的回归测试（docs/REVIEW-IOS-WAVE1-2.md P2-1~P2-7）。
///
/// 覆盖：首页发布序号、封面缓存失效/取消、批量落盘、全量同步文案、
/// 阅读计划目标编辑守卫、被动同步循环生命周期。
@MainActor
final class IOSHomeP2Tests: XCTestCase {

    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // 隔离：本套件的 LibraryStore 用例（尤其批量落盘）绝不能再写宿主 App
        // 的 Documents/library.json。独立临时文件 + 独立 UserDefaults suite。
        suiteName = "BookselfTests.IOSHomeP2.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSHomeP2Tests-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - P2-3 首页发布乱序

    /// 先发起、后完成的慢任务不能用旧 snapshot 盖掉后发起、先完成的新结果。
    func testPublishSequenceRejectsStaleResults() {
        var guardState = PublishSequenceGuard()
        let slow = guardState.issue()
        let fast = guardState.issue()

        XCTAssertTrue(guardState.accept(fast), "后发起的结果先完成：接受")
        XCTAssertFalse(guardState.accept(slow), "先发起的慢结果晚完成：必须丢弃")
        XCTAssertEqual(guardState.accepted, fast)
        XCTAssertFalse(guardState.accept(fast), "同一序号不能重复发布")
    }

    /// 慢任务先完成、新任务后完成：两个都按发起顺序接受，最终是新结果。
    func testPublishSequenceAcceptsNewerTicketAfterOlderLanded() {
        var guardState = PublishSequenceGuard()
        let first = guardState.issue()
        XCTAssertTrue(guardState.accept(first))
        let second = guardState.issue()
        XCTAssertTrue(guardState.accept(second))
        XCTAssertEqual(guardState.accepted, second)
    }

    // MARK: - P2-7 被动循环生命周期

    func testPassiveLoopStartsAndDeduplicatesAttach() {
        var state = PassiveLoopState()
        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .startImmediate)
        XCTAssertTrue(state.isRunning)
        let generation = state.generation

        // 重复 attach / 回前台：不新建循环，序号不变。
        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .reuse)
        XCTAssertEqual(state.generation, generation)
        XCTAssertTrue(state.wakeRequested)
        XCTAssertTrue(state.consumeWakeRequest())
        XCTAssertFalse(state.consumeWakeRequest())
    }

    /// 自然退出（attachedLibrary 变 nil / 取消）之后，下一次 attach 必须能重启。
    func testPassiveLoopRestartsAfterNaturalExit() {
        var state = PassiveLoopState()
        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .startImmediate)
        let firstGeneration = state.generation

        XCTAssertTrue(state.loopExited(generation: firstGeneration))
        XCTAssertFalse(state.isRunning)

        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .startImmediate)
        XCTAssertGreaterThan(state.generation, firstGeneration)
        XCTAssertTrue(state.isRunning)
    }

    /// 主动 stop 之后，旧循环的退出回调不能清掉新循环。
    func testPassiveStopInvalidatesOldGeneration() {
        var state = PassiveLoopState()
        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .startImmediate)
        let oldGeneration = state.generation
        state.stop()
        XCTAssertFalse(state.isRunning)

        XCTAssertEqual(state.requestStart(immediate: false, canRun: true), .startDelayed)
        XCTAssertFalse(
            state.loopExited(generation: oldGeneration),
            "旧一代循环退出不能把新一代的状态清掉"
        )
        XCTAssertTrue(state.isRunning)
    }

    func testPassiveLoopDoesNotStartWhenCannotRun() {
        var state = PassiveLoopState()
        XCTAssertEqual(state.requestStart(immediate: true, canRun: false), .none)
        XCTAssertFalse(state.isRunning)
        XCTAssertEqual(state.generation, 0)
    }

    /// 已有循环时换服务器（configurationChanged）：immediate 不丢，由循环自己消费。
    func testPassiveConfigurationChangeKeepsImmediateIntent() {
        var state = PassiveLoopState()
        XCTAssertEqual(state.requestStart(immediate: false, canRun: true), .startDelayed)
        XCTAssertFalse(state.consumeWakeRequest())

        XCTAssertEqual(state.requestStart(immediate: true, canRun: true), .reuse)
        XCTAssertTrue(state.consumeWakeRequest(), "换服务器后要立刻补一次，不能干等一个被动间隔")
    }

    // MARK: - 被动拉取提速（30s）+ 保存后唤醒节流

    /// 被动拉取间隔从 180s 收到 30s：拉取本身按 mtime+字节数做增量，一轮只有一次 list。
    func testPassivePullIntervalIsThirtySeconds() {
        XCTAssertEqual(ReaderSyncCoordinator.passivePullInterval, 30)
    }

    /// 连续翻页保存会连续触发 wake：同一 15s 窗口内只放行第一次，其余丢弃。
    func testPassiveWakeThrottleCollapsesBurstsWithinWindow() {
        var throttle = PassiveWakeThrottle(interval: 15)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        var granted = 0
        for offset in stride(from: 0.0, through: 14.0, by: 1.0) {
            if throttle.shouldRequest(now: start.addingTimeInterval(offset)) { granted += 1 }
        }
        XCTAssertEqual(granted, 1, "15s 窗口内多次触发只能换一次唤醒")
        XCTAssertEqual(throttle.lastRequestedAt, start, "窗口起点由放行的第一次决定")
    }

    /// 窗口过去后必须再次放行（不能永久静默）；边界正好等于 interval 也放行。
    func testPassiveWakeThrottleReleasesAfterWindow() {
        var throttle = PassiveWakeThrottle(interval: 15)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(throttle.shouldRequest(now: start))
        XCTAssertFalse(throttle.shouldRequest(now: start.addingTimeInterval(14.999)))
        XCTAssertTrue(throttle.shouldRequest(now: start.addingTimeInterval(15)))
        XCTAssertEqual(
            throttle.lastRequestedAt,
            start.addingTimeInterval(15),
            "窗口要从新的放行时刻重新起算"
        )
    }

    /// 生产用的默认窗口就是 15s：改默认值时测试要跟着一起变红。
    func testPassiveWakeThrottleDefaultsToFifteenSeconds() {
        XCTAssertEqual(PassiveWakeThrottle().interval, 15)
    }

    // MARK: - P2-4 全量同步文案

    private func successfulReport() -> FullSyncReport {
        var report = FullSyncReport()
        report.libraryCount = 274
        report.recordsPushed = 3
        report.recordsPulled = 12
        report.planSynced = true
        report.homeSynced = true
        report.collectionsCount = 2
        return report
    }

    func testFullSyncReportSucceedsOnlyWhenEveryStepSucceeded() {
        XCTAssertTrue(successfulReport().succeeded)
        XCTAssertTrue(successfulReport().failureSummary.isEmpty)
    }

    func testFullSyncReportFailureSummaryCoversNonLibrarySteps() {
        var plan = successfulReport()
        plan.planSynced = false
        plan.planMessage = "阅读计划同步失败：超时"
        XCTAssertFalse(plan.succeeded)
        XCTAssertTrue(plan.failureSummary.contains("阅读计划"))

        var home = successfulReport()
        home.homeSynced = false
        XCTAssertFalse(home.succeeded)
        XCTAssertTrue(home.failureSummary.contains("首页"))

        var records = successfulReport()
        records.recordFailures = 4
        XCTAssertFalse(records.succeeded)
        XCTAssertTrue(records.failureSummary.contains("记录读取失败 4"))

        var pending = successfulReport()
        pending.recordsRemainingPending = 2
        XCTAssertFalse(pending.succeeded)
        XCTAssertTrue(pending.failureSummary.contains("待重试"))

        var conflict = successfulReport()
        conflict.recordConflicts = 1
        XCTAssertFalse(conflict.succeeded)
        XCTAssertTrue(conflict.failureSummary.contains("冲突"))
    }

    /// 「正在同步，请稍候」是忙，不是失败：不能显示成「未完成」。
    func testFullSyncReportBusyIsNotFailure() {
        var busy = FullSyncReport()
        busy.libraryError = "正在同步，请稍候"
        XCTAssertTrue(busy.isBusy)
        XCTAssertFalse(busy.succeeded)
    }

    // MARK: - P2-6 阅读计划目标编辑守卫

    func testPlanGoalGuardKeepsUserEditDuringSync() {
        XCTAssertNil(ReadingPlanGoalGuard(goalAtStart: 30, goalNow: 30).goalOverride)
        XCTAssertFalse(ReadingPlanGoalGuard(goalAtStart: 30, goalNow: 30).goalEditedDuringSync)

        let edited = ReadingPlanGoalGuard(goalAtStart: 30, goalNow: 45)
        XCTAssertTrue(edited.goalEditedDuringSync)
        XCTAssertEqual(edited.goalOverride, 45, "同步期间改的目标不能回退成旧值")
    }

    // MARK: - P2-5 批量落盘

    /// 批量 apply 期间磁盘内容不变，出批后一次写入全部改动。
    func testBatchUpdatePersistsOnlyOnceAtEnd() throws {
        let store = makeStore()
        store.books = Book.samples
        XCTAssertGreaterThanOrEqual(store.books.count, 2)

        // 隔离 store 的临时文件：不再读宿主 App 真实 library.json。
        let url = store.fileURL
        let before = try? Data(contentsOf: url)

        store.beginBatchUpdate()
        var first = store.books[0]
        first.progress = 0.4242
        store.update(first)
        var second = store.books[1]
        second.progress = 0.4343
        store.update(second)

        // 内存里已经更新，磁盘还没动（否则 274 本 = 274 次整库 encode）。
        XCTAssertEqual(store.books[0].progress, 0.4242, accuracy: 0.0001)
        XCTAssertEqual(try? Data(contentsOf: url), before, "批量期间不应落盘")

        store.endBatchUpdate()

        let after = try Data(contentsOf: url)
        XCTAssertNotEqual(after, before, "出批后必须落盘")
        let text = try XCTUnwrap(String(data: after, encoding: .utf8))
        XCTAssertTrue(text.contains("0.4242"))
        XCTAssertTrue(text.contains("0.4343"))
    }

    // MARK: - P2-1 封面缓存失效与取消

    private func writeCover(named name: String, color: UIColor) throws -> URL {
        let url = CoverStore.fileURL(forCoverNamed: name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 56))
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 56))
        }
        try XCTUnwrap(image.pngData()).write(to: url)
        return url
    }

    func testInvalidateBumpsRevisionAndRefetchesNewCover() async throws {
        let cache = CoverImageCache.shared
        let name = "P2Cover-\(UUID().uuidString).jpg"
        let url = try writeCover(named: name, color: .red)
        defer { try? FileManager.default.removeItem(at: url) }

        let revisionBefore = cache.revision
        await cache.prefetch(coverName: name, maxPixel: 64)
        let first = try XCTUnwrap(cache.thumbnail(for: name, maxPixel: 64))
        XCTAssertGreaterThan(cache.revision, revisionBefore)

        let invalidationBefore = cache.invalidationRevision
        cache.invalidate(name)
        XCTAssertNil(cache.thumbnail(for: name, maxPixel: 64), "失效后不能再拿到旧图")
        XCTAssertGreaterThan(cache.invalidationRevision, invalidationBefore, "失效要 bump revision，tile 才会重解")

        // 封面被重写成另一张图：重新解码必须拿到新图，而不是停在旧图。
        let newURL = try writeCover(named: name, color: .blue)
        XCTAssertEqual(newURL, url)
        await cache.prefetch(coverName: name, maxPixel: 64)
        let refreshed = try XCTUnwrap(cache.thumbnail(for: name, maxPixel: 64))
        XCTAssertNotEqual(first.pngData(), refreshed.pngData())
    }

    /// 解码途中封面被重写：这份旧结果必须丢弃，不能写回缓存。
    func testDecodeDuringInvalidateIsDiscarded() async throws {
        let cache = CoverImageCache.shared
        let name = "P2Cover-\(UUID().uuidString).jpg"
        let url = try writeCover(named: name, color: .red)
        defer {
            CoverImageCache.testDecodeDelay = 0
            try? FileManager.default.removeItem(at: url)
        }

        CoverImageCache.testDecodeDelay = 0.4
        let task = Task { await cache.prefetch(coverName: name, maxPixel: 64) }
        try await Task.sleep(nanoseconds: 60_000_000)

        cache.invalidate(name)
        _ = try writeCover(named: name, color: .blue)

        await task.value
        XCTAssertNil(cache.thumbnail(for: name, maxPixel: 64), "解码结束后带旧图的结果不能落缓存")

        CoverImageCache.testDecodeDelay = 0
        await cache.prefetch(coverName: name, maxPixel: 64)
        XCTAssertNotNil(cache.thumbnail(for: name, maxPixel: 64), "重新解码后应拿到新封面")
    }

    /// 取消（tile 滚出视口）时结果不进缓存，也不留下卡死状态。
    func testCancelledPrefetchDoesNotCache() async throws {
        let cache = CoverImageCache.shared
        let name = "P2Cover-\(UUID().uuidString).jpg"
        let url = try writeCover(named: name, color: .green)
        defer {
            CoverImageCache.testDecodeDelay = 0
            try? FileManager.default.removeItem(at: url)
        }

        CoverImageCache.testDecodeDelay = 0.3
        let task = Task { await cache.prefetch(coverName: name, maxPixel: 64) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await task.value

        XCTAssertNil(cache.thumbnail(for: name, maxPixel: 64))

        CoverImageCache.testDecodeDelay = 0
        await cache.prefetch(coverName: name, maxPixel: 64)
        XCTAssertNotNil(cache.thumbnail(for: name, maxPixel: 64), "取消后必须还能重新加载")
    }

    // MARK: - 标记已读完（详情页尾程入口 / 阅读器 100% 自动完成）

    /// 未读完 → 已读完：记录完成前进度、进度置 1、文案变「已读完」。
    func testMarkFinishedSnapshotsProgressAndSetsFinished() {
        let store = makeStore()
        var book = Book(title: "尾程测试", author: "作者", progress: 0.9)
        book.id = UUID()
        store.books = [book]

        store.markFinished(book)

        let finished = store.books.first { $0.id == book.id }
        XCTAssertEqual(finished?.isFinished, true)
        XCTAssertEqual(finished?.progress, 1)
        XCTAssertEqual(finished?.progressBeforeFinish ?? 0, 0.9, accuracy: 0.0001,
                       "取消已读完时要能恢复到完成前的进度")
        XCTAssertEqual(finished?.progressText, "已读完", "已读完后不能再显示百分比")
    }

    /// 重复调用必须幂等：不覆盖 progressBeforeFinish，也不改回其他状态。
    func testMarkFinishedIsIdempotent() {
        let store = makeStore()
        var book = Book(title: "幂等测试", author: "作者", progress: 0.88)
        book.id = UUID()
        store.books = [book]

        store.markFinished(book)
        store.markFinished(book)
        store.markFinished(book)

        let finished = store.books.first { $0.id == book.id }
        XCTAssertEqual(finished?.progressBeforeFinish ?? 0, 0.88, accuracy: 0.0001,
                       "重复标记不能把完成前进度改写成 1.0")
        XCTAssertEqual(finished?.isFinished, true)
        XCTAssertEqual(finished?.progress, 1)
    }

    /// 已经读完的书再调用：原样返回，保留原来的 progress / progressBeforeFinish。
    func testMarkFinishedLeavesAlreadyFinishedBookUntouched() {
        let store = makeStore()
        var book = Book(title: "已读完测试", author: "作者", progress: 0.55,
                        isFinished: true, progressBeforeFinish: 0.55)
        book.id = UUID()
        store.books = [book]

        store.markFinished(book)

        let unchanged = store.books.first { $0.id == book.id }
        XCTAssertEqual(unchanged?.isFinished, true)
        XCTAssertEqual(unchanged?.progress ?? 0, 0.55, accuracy: 0.0001,
                       "已读完的书不应被强制改成 progress = 1")
        XCTAssertEqual(unchanged?.progressBeforeFinish ?? 0, 0.55, accuracy: 0.0001)
    }
}
