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
}
