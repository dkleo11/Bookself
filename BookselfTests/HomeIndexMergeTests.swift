import XCTest
@testable import Bookself

/// 首页索引合并的回归用例（IOS-P1-01）。
///
/// 不变量：**位置块与状态块来自不同记录时，位置块的 100% 不能拼进合并结果。**
/// 旧实现先取 `lastOpened` 更晚者做整条基准（含 `progress = 1.0`），再用状态胜者
/// 覆盖 `isFinished` / `updatedAt`；于是「取消已读完」（`isFinished = false`）在合并后
/// 变成「未读完 + progress 1.0」。界面与另一端都按「progress >= 1.0 即已读完」重新
/// 归一，取消操作被弹回已读完。合并必须与 Android `SidecarStore.combine` 同口径。
final class HomeIndexMergeTests: XCTestCase {

    private func entry(
        key: String = "Books/demo.epub",
        lastOpened: String,
        progress: Double,
        updatedAt: String,
        isFinished: Bool
    ) -> HomeIndexEntry {
        HomeIndexEntry(
            bookKey: key,
            relativePath: key,
            title: "示例",
            lastOpened: lastOpened,
            progress: progress,
            updatedAt: updatedAt,
            deviceName: "test",
            isFinished: isFinished
        )
    }

    /// 场景：设备 B 上读到 100% 后被标成已读完，设备 A 接着取消完成态并回退进度。
    /// 位置胜者是那条陈旧的 100%（`lastOpened` 更晚），状态胜者是取消记录。
    func testStaleFinishedPositionCannotResurrectCancelledState() {
        let cancelled = entry(
            lastOpened: "2026-01-02T00:00:00Z",
            progress: 0.42,
            updatedAt: "2026-01-03T00:00:00Z",
            isFinished: false
        )
        let staleDone = entry(
            lastOpened: "2026-01-04T00:00:00Z",
            progress: 1.0,
            updatedAt: "2026-01-01T00:00:00Z",
            isFinished: true
        )

        let merged = HomeIndex.combine(staleDone, cancelled)

        XCTAssertFalse(merged.isFinished, "取消完成后合并结果不能又变成已读完")
        XCTAssertEqual(merged.progress, 0.42, accuracy: 0.0001,
                       "位置块的 100% 不能拼进取消后的结果，否则界面按 progress >= 1 又归一成已读完")
        XCTAssertEqual(merged.lastOpened, "2026-01-04T00:00:00Z", "最近打开时间仍取位置胜者")
        XCTAssertEqual(merged.updatedAt, "2026-01-03T00:00:00Z", "状态时间仍取状态胜者")
    }

    /// 同一条已读完记录两边一致时，100% 必须原样保留（不能因为加了防御就被抹平）。
    func testConsistentFinishedEntryKeepsFullProgress() {
        let done = entry(
            lastOpened: "2026-01-04T00:00:00Z",
            progress: 1.0,
            updatedAt: "2026-01-04T00:00:00Z",
            isFinished: true
        )

        let merged = HomeIndex.combine(done, done)

        XCTAssertTrue(merged.isFinished)
        XCTAssertEqual(merged.progress, 1.0, accuracy: 0.0001)
    }

    /// 普通阅读中（没有完成态冲突）的进度不能被防御逻辑改写。
    func testOrdinaryProgressIsPreserved() {
        let reading = entry(
            lastOpened: "2026-01-05T00:00:00Z",
            progress: 0.87,
            updatedAt: "2026-01-05T00:00:00Z",
            isFinished: false
        )
        let older = entry(
            lastOpened: "2026-01-01T00:00:00Z",
            progress: 0.10,
            updatedAt: "2026-01-01T00:00:00Z",
            isFinished: false
        )

        let merged = HomeIndex.combine(reading, older)

        XCTAssertFalse(merged.isFinished)
        XCTAssertEqual(merged.progress, 0.87, accuracy: 0.0001)
    }

    /// 合并必须与参数顺序无关，否则「本机先写 / 服务器先写」会得到两种结果。
    func testCombineIsOrderIndependent() {
        let cancelled = entry(
            lastOpened: "2026-01-02T00:00:00Z",
            progress: 0.42,
            updatedAt: "2026-01-03T00:00:00Z",
            isFinished: false
        )
        let staleDone = entry(
            lastOpened: "2026-01-04T00:00:00Z",
            progress: 1.0,
            updatedAt: "2026-01-01T00:00:00Z",
            isFinished: true
        )

        XCTAssertEqual(HomeIndex.combine(cancelled, staleDone), HomeIndex.combine(staleDone, cancelled))
    }

    /// 状态胜者自己没有合法进度（0）时不能把位置块的 100% 留下来，应兜底为 0。
    func testCancelledWithoutProgressFallsBackToZero() {
        let cancelled = entry(
            lastOpened: "2026-01-02T00:00:00Z",
            progress: 0,
            updatedAt: "2026-01-03T00:00:00Z",
            isFinished: false
        )
        let staleDone = entry(
            lastOpened: "2026-01-04T00:00:00Z",
            progress: 1.0,
            updatedAt: "2026-01-01T00:00:00Z",
            isFinished: true
        )

        let merged = HomeIndex.combine(cancelled, staleDone)

        XCTAssertFalse(merged.isFinished)
        XCTAssertEqual(merged.progress, 0, accuracy: 0.0001)
    }
}
