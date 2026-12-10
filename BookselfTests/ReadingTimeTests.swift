import XCTest
@testable import Bookself

final class ReadingTimeTests: XCTestCase {
    func testGoalClampsBeforeRounding() {
        XCTAssertEqual(ReadingPlan.clampedGoal(Int.min), 5)
        XCTAssertEqual(ReadingPlan.clampedGoal(Int.max), 180)
    }

    func testDeviceRetryNeverDuplicatesOrRegresses() {
        let day = "2026-12-08"
        let existing = [day: 60.0]
        XCTAssertEqual(ReadingTimeSync.mergeDevice(previous: existing, current: existing), existing)
        XCTAssertEqual(ReadingTimeSync.mergeDevice(previous: existing, current: [day: 30, "corrupt": 5]), existing)
    }

    func testPeerSnapshotsSumAndClamp() {
        let day = "2026-12-08"
        XCTAssertEqual(ReadingTimeSync.totals([[day: 60], [day: 40], [day: -.infinity]])[day], 100)
        XCTAssertEqual(ReadingTimeSync.totals([[day: 86400], [day: 1]])[day], 86400)
    }

    /// 某台设备写出半份 / 坏 JSON 时，只能跳过这台设备，不能让整次同步永久失败。
    func testSnapshotDecodeTreatsCorruptFileAsAbsent() throws {
        XCTAssertEqual(ReadingTimeSync.decodedSnapshot(nil), [:], "文件缺失 = 没有数据")
        XCTAssertEqual(ReadingTimeSync.decodedSnapshot(Data("not json".utf8)), [:], "坏文件不能抛出来")
        XCTAssertEqual(ReadingTimeSync.decodedSnapshot(Data()), [:])
        let day = "2026-12-08"
        let valid = try JSONEncoder().encode([day: 60.0])
        XCTAssertEqual(ReadingTimeSync.decodedSnapshot(valid)[day], 60)
    }

    // MARK: - 阅读计划侧车：合并 / 线格式 / 缺失字段兼容（与 Android 同名同义）

    private func plan(
        goal: Int = 30,
        goalAt: String = "",
        days: [String: [String: Double]] = [:],
        updatedAt: String = ""
    ) -> ReadingPlanRecord {
        ReadingPlanRecord(
            version: 1,
            dailyGoalMinutes: goal,
            goalUpdatedAt: goalAt,
            days: days,
            updatedAt: updatedAt
        )
    }

    func testPlanMergeGoalTakesLaterTimestamp() {
        let older = plan(goal: 30, goalAt: "2026-12-01T00:00:00Z")
        let newer = plan(goal: 45, goalAt: "2026-12-08T00:00:00Z")
        XCTAssertEqual(ReadingPlanRecord.merged(local: newer, remote: older).dailyGoalMinutes, 45)
        XCTAssertEqual(ReadingPlanRecord.merged(local: older, remote: newer).dailyGoalMinutes, 45)
        XCTAssertEqual(ReadingPlanRecord.merged(local: newer, remote: older).goalUpdatedAt, newer.goalUpdatedAt)
    }

    func testPlanMergeEqualTimestampIsDeterministic() {
        let a = plan(goal: 30, goalAt: "2026-12-08T00:00:00Z")
        let b = plan(goal: 45, goalAt: "2026-12-08T00:00:00Z")
        XCTAssertEqual(ReadingPlanRecord.merged(local: a, remote: b).dailyGoalMinutes, 45)
        XCTAssertEqual(ReadingPlanRecord.merged(local: b, remote: a).dailyGoalMinutes, 45)
    }

    func testPlanMergeDaysPerDeviceMaxAndUnion() {
        let a = plan(days: ["2026-12-08": ["device-a": 600, "device-b": 120]])
        let b = plan(days: ["2026-12-08": ["device-a": 300, "device-c": 60], "2026-12-09": ["device-a": 30]])
        let merged = ReadingPlanRecord.merged(local: a, remote: b)
        // 同一设备取较大值（重试 / 重复同步不累加），不同设备取并集。
        XCTAssertEqual(merged.days["2026-12-08"]?["device-a"], 600)
        XCTAssertEqual(merged.days["2026-12-08"]?["device-b"], 120)
        XCTAssertEqual(merged.days["2026-12-08"]?["device-c"], 60)
        XCTAssertEqual(merged.days["2026-12-09"]?["device-a"], 30)
        XCTAssertEqual(ReadingPlanRecord.totals(merged)["2026-12-08"], 780)
    }

    func testPlanMergeIsOrderIndependent() {
        let a = plan(goal: 60, goalAt: "2026-12-08T00:00:01Z",
                     days: ["2026-12-08": ["d1": 10, "d2": 20]], updatedAt: "2026-12-08T00:00:01Z")
        let b = plan(goal: 30, goalAt: "2026-12-07T00:00:01Z",
                     days: ["2026-12-08": ["d1": 15], "2026-12-10": ["d3": 1]], updatedAt: "2026-12-07T00:00:01Z")
        XCTAssertEqual(
            ReadingPlanRecord.merged(local: a, remote: b),
            ReadingPlanRecord.merged(local: b, remote: a)
        )
    }

    func testPlanSanitizesCorruptValues() {
        let merged = ReadingPlanRecord.merged(
            local: plan(days: ["bad-day": ["d1": 10], "2026-12-08": ["": 100, "d1": .nan]]),
            remote: plan(days: ["2026-12-08": ["d1": 90000], "2026-12-09": ["d2": -5]])
        )
        XCTAssertNil(merged.days["bad-day"])
        XCTAssertNil(merged.days["2026-12-08"]?[""])
        XCTAssertEqual(merged.days["2026-12-08"]?["d1"], 86400)
        XCTAssertNil(merged.days["2026-12-09"]?["d2"])
        XCTAssertEqual(ReadingPlanRecord.totals(merged)["2026-12-08"], 86400)
    }

    func testPlanPeerTotalsExcludeOwnDevice() {
        let merged = plan(days: ["2026-12-08": ["me": 600, "other": 40]])
        XCTAssertEqual(ReadingPlanRecord.peerTotals(merged, excluding: "me")["2026-12-08"], 40)
        XCTAssertEqual(ReadingPlanRecord.peerTotals(merged, excluding: "other")["2026-12-08"], 600)
    }

    func testPlanMakeLocalStampsOnlyRealGoalEdits() {
        let day = "2026-12-08"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = ReadingPlanStamp.format(now)

        // 无基线（从未同步过）：目标时间留空，让服务器已有目标优先。
        let fresh = ReadingPlanRecord.makeLocal(
            goalMinutes: 45, ownDays: [day: 600], deviceID: "me", baseline: nil, now: now
        )
        XCTAssertEqual(fresh.dailyGoalMinutes, 45)
        XCTAssertEqual(fresh.goalUpdatedAt, "")
        XCTAssertEqual(fresh.days, [day: ["me": 600]])

        // 目标与基线一致：沿用基线时间，不把每次同步都当成修改。
        let baseline = plan(goal: 45, goalAt: "2026-12-01T00:00:00Z")
        let unchanged = ReadingPlanRecord.makeLocal(
            goalMinutes: 45, ownDays: [day: 600], deviceID: "me", baseline: baseline, now: now
        )
        XCTAssertEqual(unchanged.goalUpdatedAt, "2026-12-01T00:00:00Z")

        // 目标被改过：用本次同步时刻做修改时间。
        let edited = ReadingPlanRecord.makeLocal(
            goalMinutes: 60, ownDays: [day: 700], deviceID: "me", baseline: baseline, now: now
        )
        XCTAssertEqual(edited.goalUpdatedAt, stamp)
    }

    func testPlanDecodeToleratesMissingFieldsAndOldData() throws {
        // 旧 / 半份 JSON：没有 version / goalUpdatedAt / days。
        let partial = #"{"dailyGoalMinutes": 45}"#
        let decoded = try JSONDecoder().decode(ReadingPlanRecord.self, from: Data(partial.utf8))
        XCTAssertEqual(decoded.dailyGoalMinutes, 45)
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.goalUpdatedAt, "")
        XCTAssertTrue(decoded.days.isEmpty)
        XCTAssertEqual(decoded.updatedAt, "")

        // 空对象 → 全默认值。
        let empty = try JSONDecoder().decode(ReadingPlanRecord.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.dailyGoalMinutes, 30)
        XCTAssertEqual(empty.version, 1)
    }

    func testPlanWireFormatMatchesAndroidAndHasNoFractionalSeconds() throws {
        let record = ReadingPlanRecord.makeLocal(
            goalMinutes: 45,
            ownDays: ["2026-12-08": 600],
            deviceID: "device-a",
            baseline: nil,
            now: Date(timeIntervalSince1970: 1_800_000_000.75)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(
            Set(json.keys),
            ["version", "dailyGoalMinutes", "goalUpdatedAt", "days", "updatedAt", "deviceName"]
        )
        let day = try XCTUnwrap(json["days"] as? [String: [String: Double]])
        XCTAssertEqual(day["2026-12-08"]?["device-a"], 600)
        let updated = try XCTUnwrap(json["updatedAt"] as? String)
        XCTAssertNotNil(
            updated.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#, options: .regularExpression),
            "ISO-8601 必须无小数秒：\(updated)"
        )
    }

    func testPlanAbsorbsLegacySnapshotsWithoutDoubleCounting() {
        let segments: [String: [String: Double]] = [
            "old-a": ["2026-12-08": 60, "bad-day": 5],
            "old-b": ["2026-12-08": 30],
        ]
        let days = ReadingPlanRecord.daysFromDeviceSegments(segments)
        XCTAssertEqual(days["2026-12-08"]?["old-a"], 60)
        XCTAssertEqual(days["2026-12-08"]?["old-b"], 30)
        XCTAssertNil(days["bad-day"])

        let merged = ReadingPlanRecord.merged(
            local: plan(days: ["2026-12-08": ["old-a": 90]]),
            remote: ReadingPlanRecord(days: days)
        )
        XCTAssertEqual(merged.days["2026-12-08"]?["old-a"], 90, "同一设备仍取 max，不翻倍")
        XCTAssertEqual(ReadingPlanRecord.totals(merged)["2026-12-08"], 120)
        XCTAssertEqual(ReadingPlanRecord.ownDays(merged, deviceID: "old-b")["2026-12-08"], 30)
    }

    func testPlanPendingMetaRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadingPlanMeta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let meta = FileSyncMetaStore(directory: directory)
        let record = plan(goal: 45, goalAt: "2026-12-08T00:00:00Z",
                          days: ["2026-12-08": ["me": 600]])
        meta.writeReadingPlanPending(record)
        XCTAssertEqual(meta.readReadingPlanPending(), record)
        meta.writeReadingPlanBaseline(record)
        XCTAssertEqual(meta.readReadingPlanBaseline(), record)
        meta.clearReadingPlanPending()
        XCTAssertNil(meta.readReadingPlanPending())
        XCTAssertEqual(meta.readReadingPlanBaseline(), record, "清 pending 不能动基线")
    }

    // MARK: - 前台被动拉取：候选筛选（纯函数）

    private func serverBook(
        path: String,
        lastOpened: Date? = nil,
        progress: Double = 0,
        origin: BookOrigin = .server
    ) -> Book {
        var book = Book(title: (path as NSString).lastPathComponent, author: "server", progress: progress)
        book.origin = origin
        book.remotePath = path
        book.remoteShelfIdentity = "smb://nas:445/Books/Books"
        book.lastOpened = lastOpened
        return book
    }

    private func homeEntry(path: String, lastOpened: Date, progress: Double) -> HomeIndexEntry {
        HomeIndexEntry(
            bookKey: "k-\(path)",
            relativePath: path,
            title: (path as NSString).lastPathComponent,
            lastOpened: HomeIndex.stamp(lastOpened),
            progress: progress,
            updatedAt: HomeIndex.stamp(lastOpened),
            deviceName: "android"
        )
    }

    @MainActor
    func testPassiveCandidatesPickOnlyNewerServerProgress() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-86400)
        let newer = now.addingTimeInterval(-3600)
        let newest = now.addingTimeInterval(-60)

        let stale = serverBook(path: "/Books/stale.epub", lastOpened: now, progress: 0.4)
        let moved = serverBook(path: "/Books/moved.epub", lastOpened: older, progress: 0.2)
        let neverOpened = serverBook(path: "/Books/new.epub", lastOpened: nil, progress: 0)
        let localBook = serverBook(path: "/Books/local.epub", lastOpened: nil, progress: 0.1, origin: .local)

        let home = HomeIndex(books: [
            homeEntry(path: "/Books/stale.epub", lastOpened: older, progress: 0.4),
            homeEntry(path: "/Books/moved.epub", lastOpened: newer, progress: 0.55),
            homeEntry(path: "/Books/new.epub", lastOpened: newest, progress: 0.25),
            homeEntry(path: "/Books/local.epub", lastOpened: newer, progress: 0.9),
        ])

        let candidates = ReaderSyncCoordinator.passiveCandidates(
            books: [stale, moved, neverOpened, localBook], serverHome: home, limit: 10
        )
        XCTAssertEqual(candidates.map(\.title), ["new.epub", "moved.epub"],
                       "只拉服务器 lastOpened 更新或进度已变的服务器书，按最近打开倒序")
        XCTAssertFalse(candidates.contains { $0.title == "local.epub" }, "本机书永不参与服务器拉取")
    }

    @MainActor
    func testPassiveCandidatesRespectLimitAndMissingHome() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let books = (0..<5).map {
            serverBook(path: "/Books/\($0).epub", lastOpened: now.addingTimeInterval(-Double($0 * 60)))
        }
        let home = HomeIndex(books: books.enumerated().map { index, book in
            homeEntry(path: book.remotePath!, lastOpened: now, progress: 0.5 + Double(index) * 0.01)
        })
        XCTAssertEqual(ReaderSyncCoordinator.passiveCandidates(books: books, serverHome: home, limit: 2).count, 2)
        XCTAssertTrue(ReaderSyncCoordinator.passiveCandidates(books: books, serverHome: nil, limit: 10).isEmpty)
        XCTAssertTrue(ReaderSyncCoordinator.passiveCandidates(books: books, serverHome: home, limit: 0).isEmpty)
    }

    func testFullSyncReportSummaryCoversEveryStage() {
        var report = FullSyncReport()
        report.libraryCount = 274
        report.recordsPushed = 2
        report.recordsPulled = 3
        report.planSynced = true
        report.homeSynced = true
        report.collectionsCount = 5
        XCTAssertTrue(report.succeeded)
        let summary = report.summary
        XCTAssertTrue(summary.contains("书库 274 本"))
        XCTAssertTrue(summary.contains("记录推送 2"))
        XCTAssertTrue(summary.contains("拉取 3"))
        XCTAssertTrue(summary.contains("阅读计划已同步"))
        XCTAssertTrue(summary.contains("收藏夹 5 个"))

        var failed = report
        failed.libraryCount = nil
        failed.libraryError = "连接超时"
        failed.planSynced = false
        failed.homeSynced = false
        XCTAssertFalse(failed.succeeded)
        XCTAssertTrue(failed.summary.contains("书库刷新失败"))
        XCTAssertTrue(failed.summary.contains("阅读计划未同步"))
    }

    // MARK: - P1-2：记录增量拉取基线（服务器文件指纹，不跨时钟）

    private func stamp(_ modified: TimeInterval, size: Int64) -> RemoteFileStamp {
        RemoteFileStamp(modifiedAt: modified, byteCount: size)
    }

    /// 回归：服务器 mtime 与「记录内部 updatedAt」是两个时钟。旧实现
    /// `modified <= baseline.updatedAt + 2` 会在设备时钟快于 NAS 时把真实更新永久跳过。
    func testRecordPullGateDoesNotCompareServerMtimeWithRecordLocalClock() {
        // 本机上次同步的记录内部时间是 10_000（这台设备时钟快）；另一台设备刚写了
        // 服务器文件，NAS 上的 mtime 是 9_500（真实时间），文件指纹从 8_000 变到 9_500。
        var baselineRecord = BookRecord(bookKey: "k", relativePath: "/Books/a.epub", title: "a")
        baselineRecord.updatedAt = Date(timeIntervalSince1970: 10_000)
        let serverModified = Date(timeIntervalSince1970: 9_500)

        // 旧判定：会一直把这份「已经更新过的服务器文件」判成旧值。
        XCTAssertTrue(
            serverModified <= baselineRecord.updatedAt.addingTimeInterval(2),
            "前提：旧口径确实会跳过（服务器 mtime 比记录内部时钟早）"
        )
        // 新判定：只比同一来源的服务器指纹，必须拉。
        XCTAssertTrue(RecordPullGate.needsPull(
            server: stamp(9_500, size: 512),
            baseline: stamp(8_000, size: 500)
        ))
    }

    func testRecordPullGateSkipsUnchangedAndPullsEverythingElse() {
        let baseline = stamp(1_800_000_000, size: 480)
        XCTAssertFalse(
            RecordPullGate.needsPull(server: stamp(1_800_000_000, size: 480), baseline: baseline),
            "同一指纹 = 服务器文件没变，跳过"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: stamp(1_800_000_010, size: 480), baseline: baseline),
            "mtime 变新 = 另一台设备写过，拉"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: stamp(1_800_000_000, size: 481), baseline: baseline),
            "同一秒内重写（mtime 相同、大小变了）也必须拉，不能漏"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: stamp(1_799_999_990, size: 480), baseline: baseline),
            "服务器时钟回拨/恢复旧文件宁可多拉一次，也不能永久漏更新"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: nil, baseline: baseline),
            "目录枚举失败/没拿到指纹：保守逐本读"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: baseline, baseline: nil),
            "升级/首次同步没有基线指纹：读一次再记"
        )
        XCTAssertTrue(
            RecordPullGate.needsPull(server: nil, baseline: nil),
            "无服务器指纹时绝不能跳过"
        )
    }

    func testServerStampRoundTripsThroughSyncMeta() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecordStampMeta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let meta = FileSyncMetaStore(directory: directory)
        let value = stamp(1_800_000_123.456, size: 777)
        XCTAssertNil(meta.readServerStamp("abc"))
        XCTAssertTrue(meta.writeServerStamp("abc", value))
        XCTAssertEqual(meta.readServerStamp("abc"), value, "小数秒不能在元数据里被截掉")
        meta.clearServerStamp("abc")
        XCTAssertNil(meta.readServerStamp("abc"))
    }

    // MARK: - P1-1：阅读计划并发写（写前合并 + 回读确认）

    func testPlanWriteMergeBeforeOverwriteKeepsConcurrentDeviceSeconds() {
        let day = "2026-12-08"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let server = plan(
            goal: 30, goalAt: "2026-12-01T00:00:00Z",
            days: [day: ["old": 10]], updatedAt: "2026-12-01T00:00:00Z"
        )
        let deviceA = plan(
            goal: 45, goalAt: "2026-12-08T00:00:00Z",
            days: [day: ["a": 100]], updatedAt: "2026-12-08T00:00:00Z"
        )
        let deviceB = plan(
            goal: 60, goalAt: "2026-12-08T00:00:01Z",
            days: [day: ["b": 200]], updatedAt: "2026-12-08T00:00:01Z"
        )

        // 两台设备都从同一份旧 server 合并后写入：B 的覆盖会丢掉 A 的 100 秒。
        let writeA = ReadingPlanWrite.merged(intended: deviceA, server: server, now: now, deviceName: "A")
        let writeB = ReadingPlanWrite.merged(intended: deviceB, server: server, now: now, deviceName: "B")
        XCTAssertFalse(
            ReadingPlanWrite.confirmed(writeA, readBack: writeB),
            "回读必须发现 B 的覆盖丢了 A 的当天秒数（lost update）"
        )

        // 重读重合并：A 拿 B 刚写的内容再合并一次，两台设备的秒数与更新的目标都在。
        let retry = ReadingPlanWrite.merged(intended: writeA, server: writeB, now: now, deviceName: "A")
        XCTAssertTrue(ReadingPlanWrite.confirmed(retry, readBack: retry))
        XCTAssertEqual(retry.days[day]?["a"], 100)
        XCTAssertEqual(retry.days[day]?["b"], 200)
        XCTAssertEqual(retry.days[day]?["old"], 10)
        XCTAssertEqual(retry.dailyGoalMinutes, 60, "目标按 goalUpdatedAt LWW")
        XCTAssertEqual(retry.version, 1)
    }

    func testPlanWriteConfirmationAcceptsAnotherDeviceNewerGoal() {
        let day = "2026-12-08"
        let intended = plan(
            goal: 45, goalAt: "2026-12-08T00:00:00Z", days: [day: ["a": 100]]
        )
        let readBack = plan(
            goal: 90, goalAt: "2026-12-09T00:00:00Z", days: [day: ["a": 100, "b": 30]]
        )
        XCTAssertTrue(
            ReadingPlanWrite.confirmed(intended, readBack: readBack),
            "另一台设备又改了目标（时间更晚）是合法收敛，不算未确认"
        )
    }

    func testPlanWriteConfirmationRejectsLostSecondsAndGoalRollback() {
        let day = "2026-12-08"
        let intended = plan(
            goal: 45, goalAt: "2026-12-08T00:00:00Z", days: [day: ["a": 100]]
        )
        XCTAssertFalse(
            ReadingPlanWrite.confirmed(
                intended,
                readBack: plan(goal: 45, goalAt: "2026-12-08T00:00:00Z", days: [day: ["b": 1]])
            ),
            "本次写入的设备秒数不在了 = 被覆盖，必须重写"
        )
        XCTAssertFalse(
            ReadingPlanWrite.confirmed(
                intended,
                readBack: plan(goal: 30, goalAt: "2026-12-01T00:00:00Z", days: [day: ["a": 100]])
            ),
            "目标被更旧的版本盖掉 = 未确认"
        )
        XCTAssertFalse(
            ReadingPlanWrite.confirmed(
                intended,
                readBack: plan(goal: 45, goalAt: "2026-12-08T00:00:00Z", days: [day: ["a": 99]])
            ),
            "秒数被回退（同一设备值变小）= 未确认"
        )
    }

    func testPlanWriteKeepsFieldContractAfterMerge() throws {
        // 写前合并不能新增/丢字段：version/dailyGoalMinutes/goalUpdatedAt/days/
        // updatedAt/deviceName 六个键与 Android 同名同义。
        let output = ReadingPlanWrite.merged(
            intended: ReadingPlanRecord(
                version: 1, dailyGoalMinutes: 45, goalUpdatedAt: "2026-12-08T00:00:00Z",
                days: ["2026-12-08": ["me": 600]], updatedAt: "2026-12-08T00:00:00Z"
            ),
            server: ReadingPlanRecord(
                version: 2, dailyGoalMinutes: 30, goalUpdatedAt: "2026-12-01T00:00:00Z",
                days: ["2026-12-08": ["other": 120]], updatedAt: "2026-12-01T00:00:00Z",
                deviceName: "android"
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            deviceName: "ios"
        )
        XCTAssertEqual(output.version, 2)
        XCTAssertEqual(output.dailyGoalMinutes, 45)
        XCTAssertEqual(output.days["2026-12-08"]?["me"], 600)
        XCTAssertEqual(output.days["2026-12-08"]?["other"], 120)
        XCTAssertEqual(output.deviceName, "ios", "合并会丢掉 deviceName，写盘时盖成本次写入设备名")
        let encoder = JSONEncoder()
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(output)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(json.keys),
            ["version", "dailyGoalMinutes", "goalUpdatedAt", "days", "updatedAt", "deviceName"]
        )
    }

    // MARK: - P1-1 残留：强回读 / 锁陈旧策略

    /// 回读确认必须重算 merge：另一台设备用旧快照锁外覆盖、把本机刚写的秒数弄丢时，
    /// 不能只因为「本写入方内容曾在服务器上出现过」就确认成功。
    func testPlanReadBackRecomputesMergeAndDetectsThirdPartyOverwrite() {
        let day = "2026-12-08"
        let goalAt = "2026-12-08T00:00:00Z"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let output = plan(goal: 45, goalAt: goalAt, days: [day: ["a": 100]])
        let bOnly = plan(goal: 45, goalAt: goalAt, days: [day: ["b": 200]])

        XCTAssertFalse(
            ReadingPlanWrite.converged(output, readBack: bOnly, now: now, deviceName: "A"),
            "B 的锁外覆盖丢了 A 的当天秒数，重算 merge 必须发现"
        )
        let both = plan(goal: 45, goalAt: goalAt, days: [day: ["a": 100, "b": 200]])
        XCTAssertTrue(
            ReadingPlanWrite.converged(output, readBack: both, now: now, deviceName: "A"),
            "主文件同时包含双方增量 = 已收敛"
        )
        let newerGoal = plan(goal: 60, goalAt: "2026-12-09T00:00:00Z",
                             days: [day: ["a": 100, "b": 200]])
        XCTAssertTrue(
            ReadingPlanWrite.converged(output, readBack: newerGoal, now: now, deviceName: "A"),
            "对端用更晚 goalUpdatedAt 改目标属于合法 LWW 收敛"
        )
        let olderGoal = plan(goal: 30, goalAt: "2026-12-01T00:00:00Z",
                             days: [day: ["a": 100, "b": 200]])
        XCTAssertFalse(
            ReadingPlanWrite.converged(output, readBack: olderGoal, now: now, deviceName: "A"),
            "目标被更旧版本盖回 = 未确认，必须重写"
        )
        let lowerSeconds = plan(goal: 45, goalAt: goalAt, days: [day: ["a": 99, "b": 200]])
        XCTAssertFalse(
            ReadingPlanWrite.converged(output, readBack: lowerSeconds, now: now, deviceName: "A"),
            "同一设备秒数被回退 = 未确认"
        )
    }

    /// 陈旧锁策略：本进程活跃 token 永不回收；同 PID 已放弃可立即回收；其他设备 /
    /// 旧进程 / 无元数据只按单调时钟观察时长回收，绝不用本机 Date 与 NAS mtime 比较。
    func testPlanLockStalePolicyUsesHeartbeatAndMonotonicObservation() {
        let localDevice = "dev-A"
        let localPID: Int32 = 42
        let active = ReadingPlanLockOwner(
            token: "active-token", deviceID: localDevice, processID: localPID,
            heartbeat: 2, phase: "main#1", startedAt: "2026-12-10T00:00:00Z"
        )
        XCTAssertFalse(
            stale(active, activeTokens: ["active-token"], observed: 10_000),
            "本进程正在持有的 token 永远不能判陈旧（actor 重入也不能删自己的锁）"
        )
        XCTAssertTrue(
            stale(active, activeTokens: [], observed: 0),
            "本进程已放弃的 token 可以立即回收"
        )

        let previousRun = ReadingPlanLockOwner(
            token: "previous-run", deviceID: localDevice, processID: 7,
            heartbeat: 1, phase: "acquried", startedAt: "2026-12-10T00:00:00Z"
        )
        XCTAssertFalse(stale(previousRun, observed: 119), "同设备上次进程：观察不足 120 秒不回收")
        XCTAssertTrue(stale(previousRun, observed: 120), "同设备上次进程：120 秒无心跳才回收")

        let foreign = ReadingPlanLockOwner(
            token: "foreign", deviceID: "dev-B", processID: 9,
            heartbeat: 5, phase: "readback#1", startedAt: "2026-12-10T00:00:00Z"
        )
        XCTAssertFalse(stale(foreign, observed: 299), "其他设备：299 秒仍在宽容期内，不能误删活锁")
        XCTAssertTrue(stale(foreign, observed: 300), "其他设备：持续 300 秒无心跳才回收")

        XCTAssertFalse(stale(nil, observed: 299), "无 owner 元数据：不能凭短时间观察回收")
        XCTAssertTrue(stale(nil, observed: 300), "无 owner 元数据：持续 300 秒才回收")
    }

    /// 主文件坏且无备份 / 首写：必须先落一份可解码 `.bak`；已经读到有效 `.bak` 时
    /// 保留它（主文件待重建），不能把唯一可恢复副本覆盖掉。
    func testPlanBackupPolicyAlwaysLeavesRecoverableBackup() {
        let output = plan(goal: 45, goalAt: "2026-12-08T00:00:00Z",
                          days: ["2026-12-08": ["a": 100]])
        let latest = plan(goal: 30, goalAt: "2026-12-01T00:00:00Z",
                          days: ["2026-12-08": ["old": 10]])

        let firstWrite = ReadingPlanBackupPolicy.decide(source: .missing, latest: nil, output: output)
        XCTAssertTrue(firstWrite.write, "首写 / 坏主文件无备份：必须先写 .bak")
        XCTAssertEqual(firstWrite.record, output, "首写时 .bak = 本次内容，保证随时可恢复")

        let corruptNoBackup = ReadingPlanBackupPolicy.decide(
            source: .missing, latest: nil, output: output
        )
        XCTAssertTrue(corruptNoBackup.write, "坏主文件且无备份：必须先重建 .bak")

        let validMain = ReadingPlanBackupPolicy.decide(source: .main, latest: latest, output: output)
        XCTAssertTrue(validMain.write)
        XCTAssertEqual(validMain.record, latest, "主文件有效时 .bak 保存写前那一份")

        let recoveringFromBackup = ReadingPlanBackupPolicy.decide(
            source: .backup, latest: latest, output: output
        )
        XCTAssertFalse(recoveringFromBackup.write, "唯一有效 .bak 不能在被用来修复主文件前覆盖")
        XCTAssertNil(recoveringFromBackup.record)
    }

    private func stale(
        _ owner: ReadingPlanLockOwner?,
        activeTokens: Set<String> = [],
        observed: TimeInterval
    ) -> Bool {
        ReadingPlanLockPolicy.isStale(
            owner: owner,
            localDeviceID: "dev-A",
            localProcessID: 42,
            activeTokens: activeTokens,
            observedSeconds: observed
        )
    }
}
