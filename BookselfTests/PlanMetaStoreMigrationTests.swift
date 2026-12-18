import XCTest
@testable import Bookself

/// 阅读计划同步元数据的布局隔离（IOS-P0-04）。
///
/// 核心不变量：**阅读计划不是书**。旧实现把计划基线 / 待重试写进书籍共用的
/// `base/reading-plan.json`、`pending/reading-plan.json`，`scanPending` 把
/// `pending/*.json` 一律当书 —— 计划同步失败一次，全量同步结果里就永久多出
/// 「仍待重试 1 本」，而 `retryPending("reading-plan")` 用书籍记录格式解码计划文件
/// 必然失败，文件永远删不掉。新布局固定 `<server>/plan/{base,pending}.json`，
/// 并在读取时把旧文件迁移过去、删掉遗留。
///
/// 全部用例只在临时目录里跑（绝不触碰宿主 App 容器的真实 Records/SyncMeta）。
final class PlanMetaStoreMigrationTests: XCTestCase {

    private var serverDirectory: URL!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        serverDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("PlanMetaStore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: serverDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let serverDirectory {
            try? fileManager.removeItem(at: serverDirectory)
        }
        serverDirectory = nil
        try super.tearDownWithError()
    }

    // MARK: - 夹具

    private func record(goal: Int = 45, seconds: Double = 600) -> ReadingPlanRecord {
        ReadingPlanRecord(
            dailyGoalMinutes: goal,
            goalUpdatedAt: "2026-01-02T03:04:05Z",
            days: ["2026-01-02": ["dev-a": seconds]],
            updatedAt: "2026-01-02T03:04:05Z",
            deviceName: "device-a"
        )
    }

    private func write(_ record: ReadingPlanRecord, to url: URL) throws {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(record).write(to: url, options: [.atomic])
    }

    private func legacyURL(_ kind: String) -> URL {
        serverDirectory
            .appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent("reading-plan.json", isDirectory: false)
    }

    private func planURL(_ kind: String) -> URL {
        serverDirectory
            .appendingPathComponent("plan", isDirectory: true)
            .appendingPathComponent(kind + ".json", isDirectory: false)
    }

    private func names(in directory: URL) -> Set<String> {
        Set((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    // MARK: - 新布局

    func testReadingPlanMetaIsWrittenOutsideBookDirectories() throws {
        let store = FileSyncMetaStore(directory: serverDirectory)

        XCTAssertTrue(store.writeReadingPlanBaseline(record(goal: 45)), "基线应写成功")
        XCTAssertTrue(store.writeReadingPlanPending(record(goal: 55)), "待重试应写成功")

        // 计划元数据只在 plan/ 子目录。
        XCTAssertTrue(fileManager.fileExists(atPath: planURL("base").path), "缺少 plan/base.json")
        XCTAssertTrue(fileManager.fileExists(atPath: planURL("pending").path), "缺少 plan/pending.json")

        // 书籍的 base/ pending/ 目录里绝不能出现 reading-plan.json（否则会被当书）。
        XCTAssertFalse(
            fileManager.fileExists(atPath: legacyURL("base").path),
            "书籍 base/ 目录里不该有 reading-plan.json"
        )
        XCTAssertFalse(
            fileManager.fileExists(atPath: legacyURL("pending").path),
            "书籍 pending/ 目录里不该有 reading-plan.json"
        )

        // 回读内容一致（计划可正常读写）。
        XCTAssertEqual(store.readReadingPlanBaseline(), record(goal: 45))
        XCTAssertEqual(store.readReadingPlanPending(), record(goal: 55))
    }

    // MARK: - 旧布局迁移

    func testLegacyPlanFilesAreMigratedIntoPlanDirectory() throws {
        // 旧版本真的会写成这样：base/reading-plan.json 与 pending/reading-plan.json。
        try write(record(goal: 45), to: legacyURL("base"))
        try write(record(goal: 55), to: legacyURL("pending"))

        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)

        XCTAssertTrue(fileManager.fileExists(atPath: planURL("base").path), "旧基线应迁移到 plan/base.json")
        XCTAssertTrue(fileManager.fileExists(atPath: planURL("pending").path), "旧待重试应迁移到 plan/pending.json")
        XCTAssertFalse(fileManager.fileExists(atPath: legacyURL("base").path), "遗留 base/reading-plan.json 必须删掉")
        XCTAssertFalse(fileManager.fileExists(atPath: legacyURL("pending").path), "遗留 pending/reading-plan.json 必须删掉")

        let store = FileSyncMetaStore(directory: serverDirectory)
        XCTAssertEqual(store.readReadingPlanBaseline(), record(goal: 45), "迁移后基线内容不能丢")
        XCTAssertEqual(store.readReadingPlanPending(), record(goal: 55), "迁移后待重试内容不能丢")
    }

    func testLegacyFilesAreDroppedWhenNewLayoutAlreadyExists() throws {
        // 新布局已有文件时旧文件只删不留（旧快照不能回灌覆盖新基线）。
        let store = FileSyncMetaStore(directory: serverDirectory)
        XCTAssertTrue(store.writeReadingPlanBaseline(record(goal: 90)))
        try write(record(goal: 15), to: legacyURL("base"))

        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)

        XCTAssertFalse(fileManager.fileExists(atPath: legacyURL("base").path), "旧文件必须删掉")
        XCTAssertEqual(
            store.readReadingPlanBaseline(), record(goal: 90),
            "新布局是唯一事实源，旧快照不得覆盖"
        )
    }

    func testReadMigratesLegacyLayoutAutomatically() throws {
        // 不显式调迁移：第一次读计划元数据时也要自动迁移（老用户升级即生效）。
        try write(record(goal: 33), to: legacyURL("pending"))

        let store = FileSyncMetaStore(directory: serverDirectory)
        XCTAssertEqual(store.readReadingPlanPending(), record(goal: 33), "读取时应自动迁移旧文件")
        XCTAssertFalse(
            fileManager.fileExists(atPath: legacyURL("pending").path),
            "读取后遗留文件必须已删除"
        )
    }

    func testMigrationIsIdempotent() throws {
        try write(record(goal: 45), to: legacyURL("base"))
        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)
        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)
        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)

        XCTAssertEqual(names(in: serverDirectory.appendingPathComponent("plan", isDirectory: true)),
                       ["base.json"])
    }

    // MARK: - scanPending 不得把计划当书

    func testPendingScanIgnoresReadingPlanKey() throws {
        let pendingDirectory = serverDirectory.appendingPathComponent("pending", isDirectory: true)
        try fileManager.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        try write(record(), to: pendingDirectory.appendingPathComponent("reading-plan.json"))
        try Data("{}".utf8).write(to: pendingDirectory.appendingPathComponent("a1b2c3.json"))

        let keys = ReaderSyncCoordinator.bookKeys(
            fromPendingNames: ReaderSyncCoordinator.pendingFileNames(in: pendingDirectory)
        )

        XCTAssertEqual(keys, ["a1b2c3"], "只有真书才计入待重试，reading-plan 必须排除")
    }

    /// 验收原文：存在阅读计划待重试时，scanPending 不计入书本数且 recordsRemainingPending == 0。
    func testPlanPendingDoesNotCountAsBookOrRemainingPending() throws {
        let pendingDirectory = serverDirectory.appendingPathComponent("pending", isDirectory: true)
        try fileManager.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        try write(record(), to: pendingDirectory.appendingPathComponent("reading-plan.json"))

        let bookKeys = ReaderSyncCoordinator.bookKeys(
            fromPendingNames: ReaderSyncCoordinator.pendingFileNames(in: pendingDirectory)
        )
        XCTAssertTrue(bookKeys.isEmpty, "计划待重试不能算成一本待重试的书")

        // 全量同步报告里 counts == scanPending 的结果（全推成功 → 0）。
        var report = FullSyncReport()
        report.recordsRemainingPending = bookKeys.count
        XCTAssertEqual(report.recordsRemainingPending, 0, "存在计划待重试时 recordsRemainingPending 必须为 0")
        XCTAssertFalse(
            report.failureSummary.contains("仍待重试"),
            "报告不该出现「仍待重试」，实际：\(report.failureSummary)"
        )
    }

    /// scanPending 入口本身：老布局残留在 pending/ 下的计划文件要在扫描前被搬走并过滤。
    func testScanPendingEntryMigratesAndFiltersPlanFile() throws {
        let pendingDirectory = serverDirectory.appendingPathComponent("pending", isDirectory: true)
        try fileManager.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        try write(record(), to: pendingDirectory.appendingPathComponent("reading-plan.json"))
        try write(record(), to: serverDirectory
            .appendingPathComponent("base", isDirectory: true)
            .appendingPathComponent("reading-plan.json"))

        FileSyncMetaStore.migrateLegacyReadingPlanFiles(in: serverDirectory)

        XCTAssertTrue(
            names(in: pendingDirectory).isEmpty,
            "迁移后 pending/ 里不该再留着 reading-plan.json"
        )
        XCTAssertEqual(
            names(in: serverDirectory.appendingPathComponent("plan", isDirectory: true)),
            ["base.json", "pending.json"]
        )
        XCTAssertEqual(
            ReaderSyncCoordinator.bookKeys(
                fromPendingNames: ReaderSyncCoordinator.pendingFileNames(in: pendingDirectory)
            ),
            [],
            "扫描结果必须是空集合（不是 1 本）"
        )
    }

    /// IOS-P1-11：基线落盘失败时不能再无条件清掉待重试副本 —— 否则下一轮会当成
    /// 「从没同步过」，把服务器目标压过来，并丢掉这次没落盘的时长。
    func testBaselineWriteFailureKeepsPendingForRetry() throws {
        let store = FileSyncMetaStore(directory: serverDirectory)
        let plan = record()
        XCTAssertTrue(store.writeReadingPlanPending(plan), "前置：待重试副本必须写成功")

        let planDirectory = serverDirectory.appendingPathComponent("plan", isDirectory: true)
        try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: planDirectory.path)
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: planDirectory.path)
        }

        XCTAssertFalse(store.writeReadingPlanBaseline(plan), "plan/ 不可写时基线写入必须报失败")
        XCTAssertNotNil(store.readReadingPlanPending(), "基线写失败时必须保留待重试副本，等下一轮重放")
    }
}
