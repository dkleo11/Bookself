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
}
