import XCTest
@testable import Bookself

/// 阅读器「启动恢复 / 进度落盘 / 页内滚动」的纯决策回归测试。
///
/// 每条断言对应一个可复现的 bug；同一批用例也在 `ReaderLogicVerify/main.swift`
/// 用独立脚本跑过（那边不需要模拟器，直接编译 `ReaderPageLogic.swift`）。
final class ReaderPageLogicTests: XCTestCase {

    // MARK: - 启动恢复位置

    /// 记录第 500 页，当前排版只有 200 页（换字号 / 从 iPhone 换到 iPad 双页）。
    /// 旧实现夹到最后一页 → 进度被改写成 100%，整本书变「已读完」。
    func testRestoreOutOfRangeUsesProgressInsteadOfLastPage() {
        XCTAssertEqual(
            ReaderPageLogic.restorePosition(pageNumber: 500, progress: 0.5, pageCount: 200),
            99,
            "越界页号必须按 progress 回到书中间，不能夹到最后一页"
        )
    }

    /// 记录只写了 progress（另一台设备 / 外部工具写入）：不能从第一页开始。
    func testRestoreWithProgressOnly() {
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 0.5, pageCount: 200), 99)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 1.0, pageCount: 300), 299)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 0, pageCount: 200), 0)
    }

    /// 页号在当前排版里存在时必须原样恢复，不能被换算弄漂。
    func testRestoreInRangeIsExact() {
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 5, progress: 5.0 / 200.0, pageCount: 200), 4)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 200, progress: 1.0, pageCount: 200), 199)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 1, progress: 0, pageCount: 1), 0)
    }

    /// 同一套排版里 `页号 / 总页数 == progress`；对不上就说明记录是另一套排版写下的
    /// （换字号 / iPhone ↔ iPad）：iPhone 上读到 60%，iPad 打开不能停在第 20 页。
    func testRestoreAcrossLayoutPrefersProgress() {
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 20, progress: 0.6, pageCount: 200), 119)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 100, progress: 0.5, pageCount: 400), 199)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 20, progress: 0.1, pageCount: 200), 19)
    }

    /// 老记录只写了页号（progress 是 0）：不能当成「没读过」而从第一页开始。
    func testRestoreLegacyPageOnly() {
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 120, progress: 0, pageCount: 800), 119)
    }

    func testRestoreSanitisesDirtyValues() {
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 0, progress: -3, pageCount: 200), 0)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 5, progress: .nan, pageCount: 200), 4)
        XCTAssertEqual(ReaderPageLogic.restorePosition(pageNumber: 9, progress: .nan, pageCount: 1), 0)
    }

    func testProgressToIndexIsInverseOfPageFooter() {
        XCTAssertEqual(ReaderPageLogic.indexFor(progress: 0.5, pageCount: 200), 99)
        XCTAssertEqual(ReaderPageLogic.indexFor(progress: 1.0 / 300.0, pageCount: 300), 0)
        XCTAssertEqual(ReaderPageLogic.indexFor(progress: 1, pageCount: 300), 299)
    }

    // MARK: - 进度落盘时机

    /// 恢复落页不是用户读到的位置：打开一本书又退出，不能把恢复出的页号写回记录。
    func testRestoreIsNotAProgressWrite() {
        XCTAssertFalse(ReaderPageLogic.canWriteProgress(
            contentLoaded: true, contentAvailable: true, userMovedPage: false
        ))
    }

    /// 「正在排版…」时退出（正文还没加载）不能写进度。
    func testExitWhileContentLoadingDoesNotWrite() {
        XCTAssertFalse(ReaderPageLogic.canWriteProgress(
            contentLoaded: false, contentAvailable: true, userMovedPage: true
        ))
    }

    /// 服务器书没下载到本机（整页提示）：pages 只是占位空串。
    func testUndownloadedBookDoesNotWrite() {
        XCTAssertFalse(ReaderPageLogic.canWriteProgress(
            contentLoaded: true, contentAvailable: false, userMovedPage: true
        ))
    }

    func testUserPageTurnWritesProgress() {
        XCTAssertTrue(ReaderPageLogic.canWriteProgress(
            contentLoaded: true, contentAvailable: true, userMovedPage: true
        ))
    }

    // MARK: - 整章一页的页内滚动

    /// iPad 横屏双页是一章一页：章比屏幕高，不能滚就永远读不到后半章（静默丢字）。
    func testSpreadPagesMustScroll() {
        XCTAssertTrue(ReaderPageLogic.needsInternalScrolling(spread: true, paginated: false))
    }

    /// 分页失败 / 版心太窄时回退成「一章一页」，同样必须能滚。
    func testFallbackSinglePageMustScroll() {
        XCTAssertTrue(ReaderPageLogic.needsInternalScrolling(spread: false, paginated: false))
    }

    /// 已经分好页的页必须禁止滚动，否则用户能把分页裁掉的末行拖出来。
    func testPaginatedPagesMustNotScroll() {
        XCTAssertFalse(ReaderPageLogic.needsInternalScrolling(spread: false, paginated: true))
    }

    // MARK: - 10 秒滚动窗口快速翻页回跳

    func testRapidTurnWindowOffersAnchorAfterStrictlyMoreThanTenPages() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let events = (0..<11).map {
            ReaderPageLogic.TurnEvent(time: base.addingTimeInterval(Double($0)),
                                      fromPage: 20 + $0, pagesAdvanced: 1)
        }
        XCTAssertEqual(
            ReaderPageLogic.rapidJumpBackAnchor(events: events,
                                                now: base.addingTimeInterval(10)),
            20,
            "10 秒内累计 11 页（严格大于 10）应回到第一批之前的第 20 页"
        )
    }

    func testRapidTurnWindowIgnoresExactlyTenPages() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let events = (0..<10).map {
            ReaderPageLogic.TurnEvent(time: base.addingTimeInterval(Double($0)),
                                      fromPage: 20 + $0, pagesAdvanced: 1)
        }
        XCTAssertNil(ReaderPageLogic.rapidJumpBackAnchor(events: events,
                                                         now: base.addingTimeInterval(10)))
    }

    func testRapidTurnWindowCountsSpreadPages() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        let events = (0..<6).map {
            ReaderPageLogic.TurnEvent(time: base.addingTimeInterval(Double($0) * 0.4),
                                      fromPage: 40 + $0 * 2, pagesAdvanced: 2)
        }
        XCTAssertEqual(
            ReaderPageLogic.rapidJumpBackAnchor(events: events,
                                                now: base.addingTimeInterval(2.4)),
            40
        )
    }

    func testRapidTurnWindowOnlyCountsRecentEvents() {
        let base = Date(timeIntervalSince1970: 1_000_000)
        var events = (0..<11).map {
            ReaderPageLogic.TurnEvent(time: base.addingTimeInterval(Double($0)),
                                      fromPage: 20 + $0, pagesAdvanced: 1)
        }
        events += (0..<2).map {
            ReaderPageLogic.TurnEvent(time: base.addingTimeInterval(20 + Double($0)),
                                      fromPage: 40 + $0, pagesAdvanced: 1)
        }
        XCTAssertNil(ReaderPageLogic.rapidJumpBackAnchor(events: events,
                                                         now: base.addingTimeInterval(21)))
    }

    // MARK: - 进度条拖动

    func testProgressScrubRequiresHorizontalDragPastThreshold() {
        XCTAssertFalse(ReaderPageLogic.shouldBeginScrub(dx: 1, dy: 1))
        XCTAssertTrue(ReaderPageLogic.shouldBeginScrub(dx: 20, dy: 4))
        XCTAssertFalse(ReaderPageLogic.shouldBeginScrub(dx: 8, dy: 40))
        XCTAssertTrue(ReaderPageLogic.shouldCancelScrub(dx: 10, dy: 40))
    }

    func testProgressFillStaysInsideTrack() {
        XCTAssertEqual(ReaderPageLogic.progressFillWidth(trackWidth: 4, fraction: 0.5), 4)
        XCTAssertEqual(ReaderPageLogic.progressFillWidth(trackWidth: 160, fraction: 1.2), 160)
        XCTAssertEqual(ReaderPageLogic.progressFillWidth(trackWidth: 160, fraction: -0.2), 6)
        XCTAssertEqual(ReaderPageLogic.progressFillWidth(trackWidth: 160, fraction: .nan), 6)
        XCTAssertEqual(ReaderPageLogic.progressFillWidth(trackWidth: 0, fraction: 1), 0)
    }

    func testProgressScrubTargetMatchesFooterProgress() {
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: 0.5, pageCount: 200), 99)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: 1.0, pageCount: 200), 199)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: 0, pageCount: 200), 0)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: -0.4, pageCount: 200), 0)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: 1.8, pageCount: 200), 199)
    }
}
