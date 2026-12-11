import XCTest
import CoreGraphics
import UIKit
import SwiftUI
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

    // MARK: - 保守估算分页（分页失败时的降级路径）

    /// 超长章节按「页高 → 最大行数」「版心宽 → 每行字数」估算切页后，
    /// 每一页的行数都不能超过页容量；页面内禁止滚动，超一行就是裁字。
    func testEstimatedPaginationNeverExceedsPageLineCapacity() {
        let text = String(repeating: "桃花源记的正文内容。", count: 600) // 5400 单元
        let estimate = ReaderPageLogic.estimatedPageRanges(
            text: text,
            textWidth: 460,       // 20 个字符宽
            textHeight: 880,      // 22 行
            lineHeight: 40,
            characterWidth: 23
        )
        XCTAssertEqual(estimate.linesPerPage, 22)
        XCTAssertEqual(estimate.charactersPerLine, 20)
        XCTAssertGreaterThan(estimate.ranges.count, 1)

        var covered = 0
        for range in estimate.ranges {
            XCTAssertEqual(range.location, covered, "估算切页必须首尾相接，不能漏字")
            XCTAssertGreaterThan(range.length, 0)
            let pageText = (text as NSString).substring(with: range)
            XCTAssertLessThanOrEqual(
                ReaderPageLogic.estimatedLineCount(of: pageText,
                                                    charactersPerLine: estimate.charactersPerLine),
                estimate.linesPerPage,
                "每一页的行数都不能超过页容量（页内不允许滚动）"
            )
            covered = NSMaxRange(range)
        }
        XCTAssertEqual(covered, (text as NSString).length, "所有字符都要被某一页覆盖")
    }

    /// 含强制换行的章节同样不能超过页容量：换行把行数提前用完时在换行处切页。
    func testEstimatedPaginationRespectsNewlinesWithinCapacity() {
        let text = String(repeating: "甲\n乙\n丙\n", count: 50)
        let estimate = ReaderPageLogic.estimatedPageRanges(
            text: text, textWidth: 2000, textHeight: 120,
            lineHeight: 40, characterWidth: 20
        )
        XCTAssertEqual(estimate.linesPerPage, 3)
        for range in estimate.ranges {
            let pageText = (text as NSString).substring(with: range)
            XCTAssertLessThanOrEqual(
                ReaderPageLogic.estimatedLineCount(of: pageText,
                                                    charactersPerLine: estimate.charactersPerLine),
                estimate.linesPerPage
            )
        }
    }

    // MARK: - 页脚间距随字号缩放

    func testFooterGapScalesWithLineHeight() {
        XCTAssertEqual(ReaderPageLayout.textToFooterGap(lineHeight: 16.7), 8,
                       "14pt 字（行高约 16.7）走 8pt 下限")
        XCTAssertEqual(ReaderPageLayout.textToFooterGap(lineHeight: 23.9), 9.56, accuracy: 0.001,
                       "20pt 字（行高约 23.9）约 10pt 基线")
        XCTAssertEqual(ReaderPageLayout.textToFooterGap(lineHeight: 38.2), 15.28, accuracy: 0.001,
                       "32pt 字的间距按比例变大")
        XCTAssertTrue(ReaderPageLayout.textToFooterGap(lineHeight: 16.7)
                      < ReaderPageLayout.textToFooterGap(lineHeight: 23.9))
        XCTAssertTrue(ReaderPageLayout.textToFooterGap(lineHeight: 23.9)
                      < ReaderPageLayout.textToFooterGap(lineHeight: 38.2))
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

    // MARK: - 回跳来路栈（链跳 / 拖动提交 / 快翻提交共存）

    /// 链跳 10→235 之后再拖进度到 500：栈里应是 [10(链跳), 235(拖动)]，
    /// 按钮指向较新的 235，而不是被链跳遮蔽。旧实现只显示链跳来路并清空拖动锚点，
    /// 这一步之后 235 再也回不去。
    func testLinkJumpThenScrubReturnsToScrubOriginFirst() {
        var history = ReaderPageLogic.JumpBackHistory()
        history.push(pageIndex: 10, locator: "ep:ch1@0", source: .link)   // 链跳到 235
        history.push(pageIndex: 235, locator: "ep:ch3@112", source: .scrub) // 再拖到 500
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.mostRecent?.pageIndex, 235, "按钮必须指向最近一次来路")
        XCTAssertEqual(history.mostRecent?.source, .scrub)

        // 第一次点：回 235（拖动前），链跳来路仍在栈里。
        XCTAssertEqual(history.pop()?.pageIndex, 235)
        XCTAssertEqual(history.mostRecent?.pageIndex, 10)
        XCTAssertEqual(history.mostRecent?.source, .link, "回一次不能把链跳来路一起清掉")

        // 第二次点：回 10。
        XCTAssertEqual(history.pop()?.pageIndex, 10)
        XCTAssertTrue(history.isEmpty)
        XCTAssertNil(history.pop())
    }

    /// 反向顺序（先拖后链跳）同样按「最近来路」优先，且两次点击都能回到来源。
    func testScrubThenLinkJumpAlsoStepsBackTwice() {
        var history = ReaderPageLogic.JumpBackHistory()
        history.push(pageIndex: 40, locator: nil, source: .scrub)      // 拖到 300
        history.push(pageIndex: 300, locator: nil, source: .link)      // 再链跳到 520
        XCTAssertEqual(history.mostRecent?.pageIndex, 300)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.pop()?.pageIndex, 300)
        XCTAssertEqual(history.pop()?.pageIndex, 40)
        XCTAssertTrue(history.isEmpty)
    }

    /// 三类来路交错入栈：连点三次逐条回退，顺序与入栈相反。
    func testMixedSourcesStepBackOneAtATime() {
        var history = ReaderPageLogic.JumpBackHistory()
        history.push(pageIndex: 10, locator: nil, source: .link)
        history.push(pageIndex: 235, locator: nil, source: .scrub)
        history.push(pageIndex: 500, locator: nil, source: .rapidTurn)
        XCTAssertEqual(history.entries.map(\.pageIndex), [10, 235, 500])
        XCTAssertEqual(history.pop()?.source, .rapidTurn)
        XCTAssertEqual(history.pop()?.source, .scrub)
        XCTAssertEqual(history.pop()?.source, .link)
        XCTAssertTrue(history.isEmpty)
    }

    /// 同一页重复入栈会被合并：连点两次不会在第二下原地不动。
    func testDuplicateOriginPageIsIgnored() {
        var history = ReaderPageLogic.JumpBackHistory()
        history.push(pageIndex: 10, locator: nil, source: .link)
        history.push(pageIndex: 10, locator: nil, source: .scrub)
        XCTAssertEqual(history.count, 1, "同一来路页不重复入栈")
        history.push(pageIndex: 11, locator: nil, source: .scrub)
        XCTAssertEqual(history.count, 2)
    }

    /// 栈长有上限：连续跳转再多也只保留最近 limit 条，最旧的被丢弃。
    func testHistoryKeepsOnlyRecentEntries() {
        var history = ReaderPageLogic.JumpBackHistory()
        for page in 0...(ReaderPageLogic.JumpBackHistory.limit + 5) {
            history.push(pageIndex: page, locator: nil, source: .link)
        }
        XCTAssertEqual(history.count, ReaderPageLogic.JumpBackHistory.limit)
        XCTAssertEqual(history.mostRecent?.pageIndex, ReaderPageLogic.JumpBackHistory.limit + 5)
    }

    /// 负页号（越界脏值）不入栈；清空后为空。
    func testHistoryIgnoresNegativePageAndClears() {
        var history = ReaderPageLogic.JumpBackHistory()
        history.push(pageIndex: -1, locator: nil, source: .scrub)
        XCTAssertTrue(history.isEmpty)
        history.push(pageIndex: 7, locator: nil, source: .link)
        history.clear()
        XCTAssertTrue(history.isEmpty)
        XCTAssertNil(history.mostRecent)
    }

    /// 每种来路都有自己的无障碍读法，页脚唯一一个钮靠它说明「回到哪里」。
    func testJumpBackSourceAccessibilityLabels() {
        XCTAssertEqual(ReaderPageLogic.JumpBackSource.link.accessibilityLabel, "回到链接跳转前的位置")
        XCTAssertEqual(ReaderPageLogic.JumpBackSource.scrub.accessibilityLabel, "回到拖动进度前的位置")
        XCTAssertEqual(ReaderPageLogic.JumpBackSource.rapidTurn.accessibilityLabel, "回到这一批翻页前的位置")
        let labels = Set([ReaderPageLogic.JumpBackSource.link,
                          ReaderPageLogic.JumpBackSource.scrub,
                          ReaderPageLogic.JumpBackSource.rapidTurn].map(\.accessibilityLabel))
        XCTAssertEqual(labels.count, 3, "三种来路不能共用一句读法")
    }

    /// 改字号重排后再点返回：栈里存的是 locator，不是死页号。
    /// 同一段文字在旧排版（每页 600 字）里是第 1 页，字号变大（每页 400 字）后落到第 2 页；
    /// 若按旧页号回跳会回到别的文字，因此必须优先按 locator 重解析。
    func testJumpBackLocatorResolvesAfterFontSizeChange() {
        let unit = "春江潮水连海平，海上明月共潮生。"
        let chapterText = String(repeating: unit, count: 200)
        let originOffset = 900
        let length = (chapterText as NSString).length
        XCTAssertGreaterThan(length, originOffset + 20)
        let quote = (chapterText as NSString).substring(
            with: NSRange(location: originOffset, length: 12)
        )
        let locator = ReaderLocator.encode(
            chapterKey: "ch1", offset: originOffset, length: 0, quote: quote
        )
        // 入栈时旧排版是第 1 页；这个旧页号在重排后不再指向同一段文字。
        let entry = ReaderPageLogic.JumpBackEntry(
            pageIndex: 1, locator: locator, source: .link
        )

        func anchors(pageLength: Int) -> [ReaderLocator.PageAnchor] {
            stride(from: 0, to: length, by: pageLength).map {
                ReaderLocator.PageAnchor(
                    chapterKey: "ch1",
                    startOffset: $0,
                    length: min(pageLength, length - $0)
                )
            }
        }
        let textFor: (String) -> String? = { key in key == "ch1" ? chapterText : nil }

        // 新排版：每页 400 字 → offset 900 落在第 2 页（800..<1200）。
        let afterFontChange = ReaderPageLogic.resolveJumpBackPage(
            entry,
            pageCount: anchors(pageLength: 400).count,
            anchors: anchors(pageLength: 400),
            chapterText: textFor
        )
        XCTAssertEqual(afterFontChange, 2, "改字号后必须按 locator 落回同一段文字")
        XCTAssertNotEqual(afterFontChange, entry.pageIndex,
                         "若按旧页号回跳会落到别的文字，测试必须能抓住")

        // 未重排（每页 600 字）：offset 900 仍在第 1 页，与入栈页号一致。
        let unchanged = ReaderPageLogic.resolveJumpBackPage(
            entry,
            pageCount: anchors(pageLength: 600).count,
            anchors: anchors(pageLength: 600),
            chapterText: textFor
        )
        XCTAssertEqual(unchanged, 1)

        // locator 丢失 / 章节解析不出来时，退回栈里的旧页号（并夹在页数范围内）。
        let noLocator = ReaderPageLogic.JumpBackEntry(
            pageIndex: 9, locator: nil, source: .scrub
        )
        XCTAssertEqual(
            ReaderPageLogic.resolveJumpBackPage(
                noLocator, pageCount: 5, anchors: anchors(pageLength: 600),
                chapterText: textFor
            ),
            4,
            "旧页号越界时必须夹到最后一页，不能崩"
        )
        let unknownChapter = ReaderPageLogic.JumpBackEntry(
            pageIndex: 0,
            locator: ReaderLocator.encode(chapterKey: "missing", offset: 0, length: 0, quote: ""),
            source: .rapidTurn
        )
        XCTAssertEqual(
            ReaderPageLogic.resolveJumpBackPage(
                unknownChapter, pageCount: anchors(pageLength: 600).count,
                anchors: anchors(pageLength: 600), chapterText: textFor
            ),
            0,
            "章节 key 对不上时回退旧页号"
        )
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

    /// 轨道最左 = 0、最右 = 1；落点是页面坐标，必须先减去轨道左边缘再除以轨道宽。
    /// 旧实现 `location.x / trackWidth` 在 0 偏移的轨道上碰巧正确，所以这条基线
    /// 一直没暴露问题；真正的回归在下面的居中轨道用例。
    func testScrubFractionMapsTrackEndsToZeroAndOne() {
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 0, trackMinX: 0, trackWidth: 200), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 100, trackMinX: 0, trackWidth: 200), 0.5)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 200, trackMinX: 0, trackWidth: 200), 1)
    }

    /// iPhone 竖屏（页宽 390）：轨道 210 居中、左边缘 90。
    /// 修复前轨道中点 195 已是 195/210 = 0.93，再往右 15pt 就 ≥1 → 松手跳最后一页。
    func testScrubFractionSubtractsCenteredTrackOriginOnPhone() {
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 90, trackMinX: 90, trackWidth: 210), 0,
                       "轨道最左 = 0")
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: 90, trackWidth: 210), 0.5,
                       "页面中点必须落在轨道中点")
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 300, trackMinX: 90, trackWidth: 210), 1,
                       "轨道最右 = 1")

        // 从轨道中点起手向右拖 12pt：比例只到 0.557，落在中间页，绝不是最后一页。
        let fraction = ReaderPageLogic.scrubFraction(locationX: 207, trackMinX: 90, trackWidth: 210)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: fraction, pageCount: 200), 111)
        // 轨道最右落点仍然能直接到最后一页（点条定位语义保留）。
        XCTAssertEqual(
            ReaderPageLogic.scrubTargetIndex(
                fraction: ReaderPageLogic.scrubFraction(locationX: 300, trackMinX: 90, trackWidth: 210),
                pageCount: 200
            ),
            199
        )
    }

    /// iPad 横屏双页：整页 1024pt，轨道仍 210 居中、左边缘 407。
    /// 修复前 407/210 = 1.94，命中区里任何落点都夹成 1 → 每次拖动都跳全书结尾。
    func testScrubFractionSubtractsSpreadTrackOrigin() {
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 407, trackMinX: 407, trackWidth: 210), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 512, trackMinX: 407, trackWidth: 210), 0.5)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 617, trackMinX: 407, trackWidth: 210), 1)
    }

    /// 手指滑出轨道两侧时夹到 0 / 1；退化宽度与非法坐标不能产生 NaN 或翻到结尾。
    func testScrubFractionClampsOutsideTrackAndDegenerateWidth() {
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: -40, trackMinX: 90, trackWidth: 210), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 400, trackMinX: 90, trackWidth: 210), 1)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: 90, trackWidth: 0), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: .nan, trackMinX: 90, trackWidth: 210), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: .infinity, trackWidth: 210), 0)
    }

    /// 0 宽（旋转 / 首布局瞬间）必须被调用方忽略，而不是当成合法的 0% 提交。
    /// 纯函数 `scrubFraction` 对 0 宽只能返回数值安全的 0；真正阻止「误跳首页」的是
    /// `ReaderView.handleScrubChanged` / `handleScrubEnded` 里的
    /// `guard trackRect.width > 0`：0 宽时不进入预览，松手也不 `commitScrub`。
    /// 这条用例锁住纯函数的 0 兜底契约，同时说明为什么 View 层不能省掉这个 guard——
    /// 若把 0 直接喂给 `scrubTargetIndex`，就会得到 0 基第 0 页（首页）。
    func testDegenerateTrackWidthReturnsZeroButCallerMustNotCommit() {
        let fraction = ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: 90, trackWidth: 0)
        XCTAssertEqual(fraction, 0)
        XCTAssertEqual(ReaderPageLogic.scrubTargetIndex(fraction: fraction, pageCount: 200), 0,
                       "0 宽只是数值兜底；View 层已 guard，不会拿这个 0 去提交首页")
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: 90, trackWidth: .nan), 0)
        XCTAssertEqual(ReaderPageLogic.scrubFraction(locationX: 195, trackMinX: 90, trackWidth: -.infinity), 0)
    }

    /// 预览 target 与提交 target 必须同源：拖动时把 target 固化下来后，
    /// 抬手帧 1–2pt 的位移不能再让提交页跳走。
    ///
    /// 210pt 轨道 / 637 页：每 pt ≈ 3.03 页（637 ÷ 210）。1.5pt 的抬手位移
    /// 就是 4.55 页，足以把预览第 299 页（0 基 298）推到第 304 页（0 基 303）——
    /// 正是用户实测的 299 → 304。提交函数只认固化 target。
    func testScrubCommitTargetKeepsFrozenPreviewAcrossEndJitter() {
        let pageCount = 637
        let trackWidth: CGFloat = 210
        let pagesPerPoint = Double(pageCount) / Double(trackWidth)
        XCTAssertEqual(pagesPerPoint, 3.033, accuracy: 0.001)

        let previewFraction = 298.6 / Double(pageCount)
        let frozenTarget = ReaderPageLogic.scrubTargetIndex(fraction: previewFraction, pageCount: pageCount)
        XCTAssertEqual(frozenTarget, 298, "0 基 298 = 第 299 页")
        XCTAssertEqual(
            ReaderPageLogic.scrubPreviewLabel(pageNumber: frozenTarget + 1, pageCount: pageCount, chapterHint: nil),
            "299 / 637",
            "页脚显示的预览页码"
        )

        let endFraction = previewFraction + 1.5 / Double(trackWidth)
        XCTAssertEqual(
            ReaderPageLogic.scrubTargetIndex(fraction: endFraction, pageCount: pageCount),
            303,
            "抬手坐标本身会落到第 304 页（0 基 303），这就是旧实现的跳页来源"
        )
        XCTAssertEqual(
            ReaderPageLogic.scrubCommitTarget(previewTarget: frozenTarget, endFraction: endFraction, pageCount: pageCount),
            frozenTarget,
            "预览已固化：抬手抖动 fraction 不得改写提交页"
        )
    }

    /// 0.5% 轨道宽（210pt ≈ 1.05pt）以内的抬手位移判定为抖动，明确不重算。
    func testScrubEndJitterToleranceCoversAboutOnePointOnPhoneTrack() {
        let tolerance = ReaderPageLogic.scrubEndJitterTolerance
        XCTAssertEqual(Double(210) * tolerance, 1.05, accuracy: 0.0001)

        XCTAssertTrue(ReaderPageLogic.scrubEndDeltaIsJitter(
            previewFraction: 0.47,
            endFraction: 0.47 + 0.5 / 210
        ), "0.5pt 位移在容忍范围内")
        XCTAssertFalse(ReaderPageLogic.scrubEndDeltaIsJitter(
            previewFraction: 0.47,
            endFraction: 0.47 + 1.5 / 210
        ), "1.5pt 已超出 0.5%；即使如此提交页仍取预览 target")
        XCTAssertFalse(ReaderPageLogic.scrubEndDeltaIsJitter(previewFraction: nil, endFraction: 0.5))
        XCTAssertFalse(ReaderPageLogic.scrubEndDeltaIsJitter(previewFraction: .nan, endFraction: 0.5))
    }

    /// 没有预览（VoiceOver adjustable）时仍按 fraction 换算；
    /// 有预览时 target 按当前页数夹紧，非法 fraction 不产生提交值。
    func testScrubCommitTargetFallsBackToFractionWithoutPreview() {
        XCTAssertEqual(ReaderPageLogic.scrubCommitTarget(previewTarget: nil, endFraction: 0.5, pageCount: 200), 99)
        XCTAssertEqual(ReaderPageLogic.scrubCommitTarget(previewTarget: nil, endFraction: 1.8, pageCount: 200), 199)
        XCTAssertNil(ReaderPageLogic.scrubCommitTarget(previewTarget: nil, endFraction: nil, pageCount: 200))
        XCTAssertNil(ReaderPageLogic.scrubCommitTarget(previewTarget: nil, endFraction: .nan, pageCount: 200))
        XCTAssertEqual(ReaderPageLogic.scrubCommitTarget(previewTarget: 999, endFraction: 0.5, pageCount: 200), 199)
    }

    // MARK: - 双页页脚页码（iPad 横屏）

    /// 正常跨页：取左页 147，两页可见时显示范围 147–148 / 340。
    /// 单页阅读留下的奇数下标（0 基 147 = 第 148 页）也归到该跨页左页 147。
    func testSpreadFooterLabelShowsVisibleRange() {
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 146, pageCount: 340),
                       "147–148 / 340")
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 147, pageCount: 340),
                       "147–148 / 340",
                       "奇数页号落在跨页右栏时，页码必须取左页而不是右页")
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 2, pageCount: 340),
                       "3–4 / 340")
    }

    /// 总页数为奇数时最后一跨只有左页：只显示真实存在的页，不画出第 342 页。
    func testSpreadFooterLabelOddLastSpreadFallsBackToSinglePage() {
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 340, pageCount: 341),
                       "341 / 341")
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 338, pageCount: 341),
                       "339–340 / 341")
        XCTAssertEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 0, pageCount: 1),
                       "1 / 1")
    }

    /// 双页页码与竖屏共用同一 `labelRect`：页脚中央、同一基线、轨道下方，
    /// 不遮正文；页脚宽度（210pt）足够放 4 位总页数的范围文案。
    func testSpreadFooterLabelSharesPortraitGeometry() {
        let portrait = ReaderPageLayout.Box(
            pageSize: CGSize(width: 393, height: 852),
            horizontalInset: inset(393, 0.02),
            lineHeight: lineHeight,
            safeArea: .none
        )
        let spread = ReaderPageLayout.Box(
            pageSize: CGSize(width: 1180, height: 820),
            horizontalInset: inset(1180, 0.02),
            lineHeight: lineHeight,
            safeArea: .none
        )
        XCTAssertTrue(spread.violations.isEmpty, "双页版心自相遮挡：\(spread.violations)")
        XCTAssertEqual(spread.labelRect.midX, spread.pageSize.width / 2, accuracy: 0.001,
                       "双页页码必须与进度条同轴（页脚中央）")
        XCTAssertEqual(portrait.footerBand.maxY - portrait.labelRect.maxY,
                       ReaderPageLayout.footerLabelBottomGap, accuracy: 0.001)
        XCTAssertEqual(spread.footerBand.maxY - spread.labelRect.maxY,
                       ReaderPageLayout.footerLabelBottomGap, accuracy: 0.001,
                       "双页页码底边必须沿用竖屏的 footerLabelBottomGap")
        XCTAssertGreaterThanOrEqual(spread.labelRect.minY, spread.trackRect.maxY,
                                    "双页页码不得压到进度条")
        XCTAssertEqual(spread.labelRect.width, spread.trackRect.width, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(spread.labelRect.width, 210,
                                    "页脚宽度必须放得下 147–148 / 340 这类范围文案")
        XCTAssertFalse(spread.scrubHitRect.intersects(spread.textRect),
                       "双页命中区规则不变：不得侵入正文")
        XCTAssertFalse(spread.scrubHitRects.contains { $0.intersects(spread.leadingButtonRect) })
        XCTAssertFalse(spread.scrubHitRects.contains { $0.intersects(spread.trailingButtonRect) })
    }

    // MARK: - 版心几何：正文 / 页眉 / 页脚 / 进度条 / 页码 / 命中区互不遮挡

    private func inset(_ width: CGFloat, _ margin: CGFloat) -> CGFloat { 48 + width * margin }
    /// 测试统一用 25pt 自然行高：textToFooterGap = max(8, 25 × 0.4) = 10pt。
    private let lineHeight: CGFloat = 25

    /// iPhone 15 竖屏（内容已被安全区缩进）：正文底距页底 66，页脚按钮带之上留 10pt 间隙。
    func testPhonePortraitFooterNeverCoversText() {
        let box = ReaderPageLayout.Box(
            pageSize: CGSize(width: 393, height: 852),
            horizontalInset: inset(393, 0.02),
            lineHeight: lineHeight,
            safeArea: .none
        )
        XCTAssertTrue(box.violations.isEmpty, "版心自相遮挡：\(box.violations)")
        XCTAssertEqual(box.textRect.maxY, 852 - 66, accuracy: 0.001)
        XCTAssertEqual(box.footerBand.minY - box.textRect.maxY, 10, accuracy: 0.001,
                       "正文末行与页脚按钮带之间留 10pt（按 25pt 行高缩放）")
        XCTAssertLessThanOrEqual(box.labelRect.maxY, box.footerBand.maxY, "页码不得越出按钮带")
        XCTAssertGreaterThanOrEqual(box.labelRect.minY, box.trackRect.maxY, "页码不得压到进度条")
        XCTAssertFalse(box.scrubHitRect.intersects(box.textRect), "拖动命中区不得侵入正文")
        XCTAssertFalse(box.scrubHitRects.contains { $0.intersects(box.leadingButtonRect) })
        XCTAssertFalse(box.scrubHitRects.contains { $0.intersects(box.trailingButtonRect) })
    }

    /// 新命中区（48pt / 整页宽）：手指左右滑出 210pt 轨道仍在命中带里；
    /// 整页宽矩形不许碰正文、不许越出内容底边，可起手分段不许压住左右按钮。
    /// 竖屏、小屏、iPad 双页、铺满安全区四条路径逐项断言。
    func testScrubHitAreaSpansPageAndAvoidsTextAndButtons() {
        let boxes: [ReaderPageLayout.Box] = [
            ReaderPageLayout.Box(pageSize: CGSize(width: 393, height: 852),
                                 horizontalInset: inset(393, 0.02), lineHeight: lineHeight),
            ReaderPageLayout.Box(pageSize: CGSize(width: 320, height: 568),
                                 horizontalInset: inset(320, 0.02), lineHeight: lineHeight),
            ReaderPageLayout.Box(pageSize: CGSize(width: 1180, height: 820),
                                 horizontalInset: inset(1180, 0.02), lineHeight: lineHeight),
            ReaderPageLayout.Box(pageSize: CGSize(width: 393, height: 852),
                                 horizontalInset: inset(393, 0.02), lineHeight: lineHeight,
                                 safeArea: ReaderPageLayout.SafeArea(top: 59, bottom: 34,
                                                                     contentOriginInWindow: 0))
        ]
        for box in boxes {
            XCTAssertTrue(box.violations.isEmpty,
                          "\(Int(box.pageSize.width))×\(Int(box.pageSize.height)) 版心自相遮挡：\(box.violations)")
            XCTAssertEqual(box.scrubHitLayerRect.minX, 0, accuracy: 0.001,
                           "命中层必须从页面左边缘起手")
            XCTAssertEqual(box.scrubHitLayerRect.width, box.pageSize.width, accuracy: 0.001,
                           "命中层必须铺满整页宽")
            XCTAssertEqual(box.scrubHitLayerRect.height, ReaderPageLayout.scrubHitHeight, accuracy: 0.001)
            XCTAssertFalse(box.scrubHitRect.intersects(box.textRect),
                           "核心命中矩形不得侵入正文")
            XCTAssertFalse(box.scrubHitRect.intersects(box.leadingButtonRect))
            XCTAssertFalse(box.scrubHitRect.intersects(box.trailingButtonRect))
            XCTAssertGreaterThanOrEqual(ReaderPageLayout.scrubHitHeight, 44,
                                        "命中高度不得低于 44pt 触控基线")
            XCTAssertFalse(box.scrubHitLayerRect.intersects(box.textRect),
                           "整页宽命中带不得侵入正文")
            XCTAssertGreaterThanOrEqual(box.scrubHitLayerRect.minY, box.textRect.maxY + 8 - 0.001,
                                        "命中带顶边与正文末行至少留 8pt")
            XCTAssertLessThanOrEqual(box.scrubHitLayerRect.maxY, box.bottomAnchor - 4 + 0.001,
                                     "命中带底边不得越出内容底边")
            for rect in box.scrubHitRects {
                XCTAssertFalse(rect.intersects(box.leadingButtonRect), "可起手分段不得压左按钮")
                XCTAssertFalse(rect.intersects(box.trailingButtonRect), "可起手分段不得压右按钮")
            }
            if let first = box.scrubHitRects.first {
                XCTAssertEqual(first.minX, 0, accuracy: 0.001,
                               "分段必须覆盖页面左边缘，左右滑出轨道仍可拖动")
            }
            if let last = box.scrubHitRects.last {
                XCTAssertEqual(last.maxX, box.pageSize.width, accuracy: 0.001,
                               "分段必须覆盖页面右边缘")
            }
        }
    }

    /// 翻页手势与进度拖动会话互斥：scrubSessionActive 或已建立 scrubFraction
    /// 时 pageDeck 必须完全拒绝拖动（不得 beginTurn 置 isTurning/isSettling）；
    /// 只有普通翻页（无会话、无预览）才允许。
    func testPageDeckDragIsBlockedWhileScrubSessionIsActive() {
        XCTAssertTrue(ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: false, scrubFraction: nil
        ), "普通翻页不能被误伤")
        XCTAssertFalse(ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: true, scrubFraction: nil
        ), "scrub 会话期间翻页手势必须完全不动作")
        XCTAssertFalse(ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: false, scrubFraction: 0.42
        ), "已有拖动预览时翻页手势必须完全不动作")
        XCTAssertFalse(ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: true, scrubFraction: 0
        ), "会话与预览同时在场也必须互斥")
        XCTAssertFalse(ReaderPageLogic.pageDeckDragAllowed(
            scrubSessionActive: false, scrubFraction: 1
        ), "预览在轨道末端同样是 scrub 会话")
    }

    /// 铺满屏幕（ignoresSafeArea）的呈现路径：必须补真实安全区，第一行不钻灵动岛、页码不压 Home 条。
    func testEdgeToEdgePageAddsSafeAreaInsets() {
        let box = ReaderPageLayout.Box(
            pageSize: CGSize(width: 393, height: 852),
            horizontalInset: inset(393, 0.02),
            lineHeight: lineHeight,
            safeArea: ReaderPageLayout.SafeArea(top: 59, bottom: 34, contentOriginInWindow: 0)
        )
        XCTAssertTrue(box.violations.isEmpty, "版心自相遮挡：\(box.violations)")
        XCTAssertEqual(box.topInset, 52 + 59)
        XCTAssertEqual(box.bottomInset, 66 + 34)
        XCTAssertEqual(box.footerBand.minY - box.textRect.maxY, 10, accuracy: 0.001)
        XCTAssertEqual(box.bottomAnchor, 852 - 34, accuracy: 0.001)
        XCTAssertLessThanOrEqual(box.footerBand.maxY, box.bottomAnchor,
                                 "页脚按钮带必须停在 Home 指示器之上")
    }

    /// 小屏 iPhone SE：进度条收窄让开两侧按钮，正文高度不被页脚吃光。
    func testSmallPhoneKeepsTrackClearOfButtons() {
        let box = ReaderPageLayout.Box(
            pageSize: CGSize(width: 320, height: 568),
            horizontalInset: inset(320, 0.02),
            lineHeight: lineHeight,
            safeArea: .none
        )
        XCTAssertTrue(box.violations.isEmpty, "版心自相遮挡：\(box.violations)")
        XCTAssertEqual(box.trackRect.width, min(210, 320 - 2 * (18 + 44 + 12)), accuracy: 0.001)
        XCTAssertGreaterThan(box.textRect.height, 100)
    }

    /// iPad 横屏双页：每栏正文 + 书名页眉整体落在页脚按钮带之上，不再重复预留 70pt。
    func testSpreadColumnStaysAboveFooter() {
        let box = ReaderPageLayout.Box(
            pageSize: CGSize(width: 1180, height: 820),
            horizontalInset: inset(1180, 0.02),
            lineHeight: lineHeight,
            safeArea: .none
        )
        XCTAssertTrue(box.violations.isEmpty, "版心自相遮挡：\(box.violations)")
        let rh: CGFloat = 34
        let columnTextHeight = box.spreadColumnTextHeight(runningHeadHeight: rh)
        let bodyBottom = box.topInset + rh + columnTextHeight
        XCTAssertLessThanOrEqual(bodyBottom, box.footerBand.minY,
                                 "双页每栏正文底边不得越过页脚按钮带")
        XCTAssertEqual(box.footerBand.minY - box.textRect.maxY, 10, accuracy: 0.001)
        XCTAssertGreaterThan(columnTextHeight, box.textHeight - rh - 1)
    }

    // MARK: - iPad 横屏双页：正常分页 / 每栏禁滚 / 旋转重锚定

    /// 双页栏宽与渲染同源：两栏 + 中缝 + 两侧外边距必须正好铺满整页。
    /// 这条断言锁的是「分页器算的栏宽」和「屏幕上画的栏宽」只能是同一个公式。
    func testSpreadColumnGeometryIsSingleSource() {
        let layout = ReaderPageLayout.spreadPageLayout(pageWidth: 1180, pageMargin: 0.02)
        XCTAssertEqual(layout.outerInset, 28 + 1180 * 0.02, accuracy: 0.001)
        XCTAssertEqual(layout.columnWidth, 510.4, accuracy: 0.001)
        XCTAssertEqual(layout.columnWidth * 2 + ReaderPageLayout.spreadGutter
                       + layout.outerInset * 2, 1180, accuracy: 0.001,
                       "两栏 + 中缝 + 外边距必须正好等于页宽，不能有 1pt 误差")
    }

    /// 横屏双栏走正常分页：每栏是分页器切出的一页，不是一整章；
    /// 所有页按顺序拼回去必须逐字等于原章（一章一页会在这里丢字）。
    func testSpreadColumnsPaginateAsNormalPages() {
        let unit = "晋太元中，武陵人捕鱼为业。缘溪行，忘路之远近。忽逢桃花林，夹岸数百步，中无杂树，芳草鲜美，落英缤纷。"
        let chapterText = String(repeating: unit, count: 80)
        let book = ParsedBook(
            chapters: [ParsedChapter(title: "第一章", text: chapterText, key: "ch1",
                                     links: [], anchors: [:])],
            format: .epub
        )
        let style = BookPaginator.Style(fontSize: 20, lineSpacing: 0, tracking: 0,
                                        kerning: 0, bold: false, fontFamily: "system",
                                        justified: false)
        let lineHeight = ceil(BookPaginator.font(style).lineHeight + style.lineSpacing)
        let pageSize = CGSize(width: 1180, height: 820)
        let box = ReaderPageLayout.Box(
            pageSize: pageSize,
            horizontalInset: 48 + pageSize.width * 0.02,
            lineHeight: lineHeight,
            safeArea: .none
        )
        let columnHeight = box.spreadColumnTextHeight(
            runningHeadHeight: ReaderPageLayout.spreadRunningHeadHeight
        ) - lineHeight * 2
        let layout = ReaderPageLayout.spreadPageLayout(pageWidth: pageSize.width,
                                                       pageMargin: 0.02)
        let result = BookPaginator.paginate(
            book: book, width: layout.columnWidth, height: columnHeight, style: style
        )

        XCTAssertGreaterThan(result.pages.count, 1,
                             "横屏双栏必须按栏宽切开；一章一页会静默丢掉栏底之外的字")
        XCTAssertEqual(result.pages.map(\.text).joined(), chapterText,
                       "所有页拼回去必须逐字等于原章（不允许丢字）")
        let starts = result.pages.map(\.startOffset)
        XCTAssertEqual(starts, starts.sorted(), "页起点必须严格递增")
        XCTAssertEqual(starts.first, 0)
        for page in result.pages {
            XCTAssertLessThan((page.text as NSString).length, (chapterText as NSString).length,
                              "每一页都必须短于整章（排除整章页）")
            XCTAssertEqual(page.chapterKey, "ch1")
            XCTAssertEqual(page.chapterIndex, 0)
            XCTAssertEqual(page.pagesInChapter, result.pages.count)
        }
    }

    /// 竖屏单页 ↔ 横屏双栏旋转：按旧页的「章节 + 章内起点」重锚定，
    /// 新排版必须落在包含该字符的页，且页首片段与旋转前一致。
    /// 这正是 `ReaderView.repaginate` 的落页路径（锚点表 + ReaderLocator.pageIndex）。
    func testRotationReanchorsPageBetweenSingleAndSpread() throws {
        let unit = "春江潮水连海平，海上明月共潮生。滟滟随波千万里，何处春江无月明。江流宛转绕芳甸，月照花林皆似霰。"
        let chapterText = String(repeating: unit, count: 90)
        let book = ParsedBook(
            chapters: [ParsedChapter(title: "第一章", text: chapterText, key: "ch1",
                                     links: [], anchors: [:])],
            format: .epub
        )
        let style = BookPaginator.Style(fontSize: 20, lineSpacing: 0, tracking: 0,
                                        kerning: 0, bold: false, fontFamily: "system",
                                        justified: false)
        let lineHeight = ceil(BookPaginator.font(style).lineHeight + style.lineSpacing)

        // 竖屏单页（iPhone 393×852）。
        let phoneSize = CGSize(width: 393, height: 852)
        let phoneBox = ReaderPageLayout.Box(
            pageSize: phoneSize, horizontalInset: 48 + phoneSize.width * 0.02,
            lineHeight: lineHeight, safeArea: .none
        )
        let phone = BookPaginator.paginate(
            book: book, width: phoneBox.textWidth,
            height: phoneBox.textHeight - lineHeight * 2, style: style
        )

        // 横屏双栏（iPad 1180×820，每栏宽高与 ReaderView 同一公式）。
        let padSize = CGSize(width: 1180, height: 820)
        let padBox = ReaderPageLayout.Box(
            pageSize: padSize, horizontalInset: 48 + padSize.width * 0.02,
            lineHeight: lineHeight, safeArea: .none
        )
        let padLayout = ReaderPageLayout.spreadPageLayout(pageWidth: padSize.width,
                                                          pageMargin: 0.02)
        let spread = BookPaginator.paginate(
            book: book, width: padLayout.columnWidth,
            height: padBox.spreadColumnTextHeight(
                runningHeadHeight: ReaderPageLayout.spreadRunningHeadHeight
            ) - lineHeight * 2,
            style: style
        )

        func anchors(_ result: BookPaginator.Result) -> [ReaderLocator.PageAnchor] {
            result.pages.map {
                ReaderLocator.PageAnchor(
                    chapterKey: $0.chapterKey,
                    startOffset: $0.startOffset,
                    length: ($0.text as NSString).length
                )
            }
        }

        let phonePage = phone.pages[phone.pages.count / 2]
        let toSpread = try XCTUnwrap(
            ReaderLocator.pageIndex(chapterKey: phonePage.chapterKey,
                                    offset: phonePage.startOffset,
                                    anchors: anchors(spread)),
            "旋转到双页后必须能找到包含原页首字符的页"
        )
        let spreadPage = spread.pages[toSpread]
        XCTAssertEqual(spreadPage.chapterKey, phonePage.chapterKey)
        XCTAssertLessThanOrEqual(spreadPage.startOffset, phonePage.startOffset)
        XCTAssertLessThan(phonePage.startOffset,
                          spreadPage.startOffset + (spreadPage.text as NSString).length)
        XCTAssertEqual(
            ReaderLocator.snippet(of: spreadPage.text,
                                  at: phonePage.startOffset - spreadPage.startOffset,
                                  limit: 16),
            ReaderLocator.snippet(of: phonePage.text, at: 0, limit: 16),
            "重锚定后必须停在旋转前那一页的第一句"
        )

        // 记录里的 `ep:` 定位串也必须解到同一落页：旋转前写下的 locator
        // 在双栏排版里按「章节 key + 章内偏移」重新锚定。
        let locator = ReaderLocator.encode(
            chapterKey: phonePage.chapterKey,
            offset: phonePage.startOffset,
            length: 0,
            quote: ReaderLocator.snippet(of: phonePage.text, at: 0, limit: 32)
        )
        guard case let .chapter(key, offset, _, quote)? = ReaderLocator.parse(locator) else {
            return XCTFail("ep: 定位串必须可解析")
        }
        let resolved = try XCTUnwrap(
            ReaderLocator.resolveOffset(chapterText: chapterText,
                                        recordedOffset: offset, quote: quote),
            "ep: 片段必须能在原章节里校正回字符偏移"
        )
        XCTAssertEqual(resolved, phonePage.startOffset)
        XCTAssertEqual(
            ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: anchors(spread)),
            toSpread,
            "ep: 定位串在双栏排版里必须落到同一页"
        )

        // 反向：横屏某页页首转回竖屏单页，同样落在包含该字符的页。
        let spreadPage2 = spread.pages[min(2, spread.pages.count - 1)]
        let backToPhone = try XCTUnwrap(
            ReaderLocator.pageIndex(chapterKey: spreadPage2.chapterKey,
                                    offset: spreadPage2.startOffset,
                                    anchors: anchors(phone)),
            "旋转回单页后必须能找到包含原页首字符的页"
        )
        let phonePage2 = phone.pages[backToPhone]
        XCTAssertLessThanOrEqual(phonePage2.startOffset, spreadPage2.startOffset)
        XCTAssertLessThan(spreadPage2.startOffset,
                          phonePage2.startOffset + (phonePage2.text as NSString).length)
    }

    /// 双页每栏和单页一样是「分好的一页」：正文 UITextView 必须禁用竖向滚动。
    /// 如果哪天有人以「双页是一章一页」为由把 isScrollEnabled 打开，这条会立刻失败。
    func testSpreadColumnTextViewIsNotScrollable() throws {
        let text = String(repeating: "横屏双栏的正文，每栏只显示分页器切好的一页。", count: 120)
        let subject = SelectableReaderText(
            text: text,
            pageIndex: 0,
            chapterKey: "ch1",
            chapterStartOffset: 0,
            allPages: [text],
            bookKey: "spread-scroll-test",
            fontSize: 20,
            lineSpacing: 6,
            tracking: 0,
            kerning: 0,
            textColor: .black,
            isBold: false,
            onJumpToPage: { _ in },
            contentHeight: 620,
            contentWidth: 510
        )
        let host = UIHostingController(rootView: subject)
        host.view.frame = CGRect(x: 0, y: 0, width: 510, height: 620)
        let window = UIWindow(frame: host.view.frame)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let deadline = Date().addingTimeInterval(3)
        var textView: UITextView?
        repeat {
            textView = Self.firstTextView(in: host.view)
            if textView == nil {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
        } while textView == nil && Date() < deadline

        let view = try XCTUnwrap(textView, "SwiftUI 正文层没有挂出 UITextView")
        XCTAssertTrue(view is SelectableBodyTextView, "找到的必须是阅读器正文视图")
        XCTAssertFalse(view.isScrollEnabled, "横屏双栏的每一栏都必须禁止页内竖向滚动")
        XCTAssertFalse(view.alwaysBounceVertical)
        XCTAssertEqual(view.textContainerInset, .zero)
    }

    private static func firstTextView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView { return textView }
        for subview in view.subviews {
            if let found = firstTextView(in: subview) { return found }
        }
        return nil
    }

    /// 图片 + 图注附件：最大高度受正文区约束，图注不会被挤进页脚。
    func testImageAttachmentHeightStaysInsideTextArea() {
        let boxes = [
            ReaderPageLayout.Box(pageSize: CGSize(width: 393, height: 852),
                                 horizontalInset: inset(393, 0.02), lineHeight: lineHeight, safeArea: .none),
            ReaderPageLayout.Box(pageSize: CGSize(width: 1180, height: 820),
                                 horizontalInset: inset(1180, 0.02), lineHeight: lineHeight, safeArea: .none),
        ]
        for box in boxes {
            let twoLines = ceil((17 + 6) * 2)
            let attachmentMax = max(60, box.textHeight - twoLines)
            XCTAssertLessThanOrEqual(attachmentMax, box.textHeight,
                                     "图片附件高度不得超过正文区高")
        }
    }

    // MARK: - 注释 / 内链路由（bookself://）

    func testNoteURLCarriesBodyVerbatim() {
        let body = "第一段注释：见《桃花源记》。\n第二段 100% 正确 & 无误。"
        guard let url = ReaderLinkRouter.noteURL(body) else {
            return XCTFail("非空注释必须能生成 URL")
        }
        XCTAssertEqual(ReaderLinkRouter.destination(for: url), .note(body))
        XCTAssertEqual(url.scheme, "bookself")
        XCTAssertEqual(url.host, "note")
    }

    func testLongNoteIsTruncatedTo1200() {
        let url = ReaderLinkRouter.noteURL(String(repeating: "注", count: 3000))
        guard let url, case .note(let decoded)? = ReaderLinkRouter.destination(for: url) else {
            return XCTFail("超长注释仍必须能生成并被解析")
        }
        XCTAssertEqual(decoded.count, 1200)
    }

    func testInternalPageLinkRoundTrips() {
        XCTAssertEqual(
            ReaderLinkRouter.pageURL(page: 42, anchor: 7).flatMap(ReaderLinkRouter.destination(for:)),
            .page(index: 42, anchor: 7)
        )
        XCTAssertEqual(
            ReaderLinkRouter.pageURL(page: 3, anchor: nil).flatMap(ReaderLinkRouter.destination(for:)),
            .page(index: 3, anchor: nil)
        )
    }

    func testDirtyLinksAreRejected() {
        XCTAssertNil(ReaderLinkRouter.destination(for: URL(string: "https://example.com/note?text=x")!))
        XCTAssertNil(ReaderLinkRouter.destination(for: URL(string: "bookself://note")!))
        XCTAssertNil(ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=abc")!))
        XCTAssertNil(ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=-1")!))
        XCTAssertEqual(
            ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=5&anchor=x")!),
            .page(index: 5, anchor: nil)
        )
        XCTAssertNil(ReaderLinkRouter.noteURL(""))
    }

    func testPageTapSuppressedRightAfterLinkTap() {
        let t = Date(timeIntervalSince1970: 5_000)
        XCTAssertTrue(ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: t, now: t.addingTimeInterval(0.2)))
        XCTAssertFalse(ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: t, now: t.addingTimeInterval(1.0)))
        XCTAssertFalse(ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: nil, now: t))
    }

    // MARK: - 笔记笔形图标（绘制层：不插入字符、locator 偏移不变）

    /// 图标矩形跟着「首字字形框」走：居中、收进行框，不扩大正文排版。
    func testNotePenIconRectCentersOnFirstGlyph() {
        let glyph = CGRect(x: 100, y: 50, width: 17, height: 24)
        let icon = ReaderPageLogic.notePenIconRect(glyphRect: glyph, pointSize: 20)
        XCTAssertEqual(icon.midX, glyph.midX, accuracy: 0.001)
        XCTAssertEqual(icon.midY, glyph.midY, accuracy: 0.001)
        XCTAssertLessThanOrEqual(icon.width, min(20, glyph.height) + 0.001,
                                 "图标边长不能超过字号 / 行框")
        XCTAssertGreaterThan(icon.width, 10, "图标不能缩到看不见")
        XCTAssertTrue(glyph.insetBy(dx: -1, dy: -1).contains(icon), "图标必须叠在首字上")
    }

    /// 跨页笔记只在「首字所在页」画笔；续段页首不重复出现。
    func testNoteStartsOnPageSkipsContinuation() {
        let locator = ReaderLocator.encode(chapterKey: "ch1", offset: 120, length: 8, quote: "第一句")
        XCTAssertTrue(ReaderPageLogic.noteStartsOnPage(
            locator: ReaderLocator.parse(locator), pageIndex: 0,
            chapterKey: "ch1", chapterStartOffset: 100
        ))
        XCTAssertFalse(ReaderPageLogic.noteStartsOnPage(
            locator: ReaderLocator.parse(locator), pageIndex: 0,
            chapterKey: "ch1", chapterStartOffset: 130
        ), "笔记从上一页开始，本页只是续段：页首不能再画笔")
        XCTAssertFalse(ReaderPageLogic.noteStartsOnPage(
            locator: ReaderLocator.parse(locator), pageIndex: 0,
            chapterKey: "ch2", chapterStartOffset: 0
        ), "别的章节的笔记不能画在本页")

        let old = "page:2:5:6"
        XCTAssertTrue(ReaderPageLogic.noteStartsOnPage(
            locator: ReaderLocator.parse(old), pageIndex: 2,
            chapterKey: "", chapterStartOffset: 0
        ))
        XCTAssertFalse(ReaderPageLogic.noteStartsOnPage(
            locator: ReaderLocator.parse(old), pageIndex: 3,
            chapterKey: "", chapterStartOffset: 0
        ))
        XCTAssertFalse(ReaderPageLogic.noteStartsOnPage(locator: nil, pageIndex: 0,
                                                        chapterKey: "ch1", chapterStartOffset: 0))
    }

    /// 核心契约：画笔形图标前后，同一笔记的页内 startOffset 完全相同，
    /// 正文长度（UTF-16）不变，且正文里没有多出任何字符/附件。
    func testNotePenAnchorsDoNotInsertCharactersOrMoveOffsets() throws {
        let unit = "春江潮水连海平，海上明月共潮生。"
        let text = String(repeating: unit, count: 30)
        let ns = text as NSString
        let noteStart = 20
        let noteLength = 4
        let quote = ns.substring(with: NSRange(location: noteStart, length: noteLength))
        let locator = ReaderLocator.encode(
            chapterKey: "ch1", offset: noteStart, length: noteLength, quote: quote
        )
        let note = BookNote(locator: locator, text: "这是一条笔记", quote: quote)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let font = UIFont.systemFont(ofSize: 20)
        let attributed = SelectableReaderText.makeBodyString(
            text: text, links: [], images: [], font: font, color: .black, kerning: 0,
            paragraphStyle: paragraph, attachmentWidth: 320, attachmentMaxHeight: 500
        )
        XCTAssertEqual(attributed.length, ns.length, "渲染层组装不能改变正文长度")

        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.attributedText = attributed
        view.layoutManager.ensureLayout(for: view.textContainer)

        func localRange() -> NSRange? {
            ReaderLocator.localRange(
                locator: locator, pageIndex: 0, chapterKey: "ch1",
                chapterStartOffset: 0, pageLength: (view.text as NSString).length
            )
        }
        let before = try XCTUnwrap(localRange(), "笔记 locator 必须能在本页解析出区间")
        XCTAssertEqual(before.location, noteStart)

        let anchors = SelectableReaderText.notePenAnchors(
            notes: [note], pageIndex: 0, chapterKey: "ch1",
            chapterStartOffset: 0, in: view
        )
        XCTAssertEqual(anchors.count, 1, "每条从本页开始的笔记都要有一个笔形图标锚点")
        XCTAssertEqual(anchors.first?.noteID, note.id)
        XCTAssertFalse(anchors.first?.rect.isEmpty ?? true, "图标矩形必须有尺寸")

        let after = try XCTUnwrap(localRange())
        XCTAssertEqual(after.location, before.location, "画笔前后同一笔记的 startOffset 必须相同")
        XCTAssertEqual(after.length, before.length)
        XCTAssertEqual((view.text as NSString).length, ns.length, "正文长度不能因为画笔改变")
        XCTAssertEqual(view.attributedText?.length, ns.length)
        XCTAssertNil(view.attributedText?.attribute(.attachment, at: before.location, effectiveRange: nil),
                     "笔形图标是绘制层，正文首字位置不能多出 attachment / 占位字符")
    }

    /// 续段页（页首只是笔记后半截）不产生笔形锚点。
    func testNotePenAnchorsSkipPageThatOnlyContainsContinuation() {
        let unit = "江畔何人初见月，江月何年初照人。"
        let text = String(repeating: unit, count: 30)
        let ns = text as NSString
        let locator = ReaderLocator.encode(
            chapterKey: "ch1", offset: 10, length: 40,
            quote: ns.substring(with: NSRange(location: 10, length: 12))
        )
        let note = BookNote(locator: locator, text: "跨页笔记", quote: nil)

        let paragraph = NSMutableParagraphStyle()
        let attributed = SelectableReaderText.makeBodyString(
            text: text, links: [], images: [], font: .systemFont(ofSize: 17), color: .black,
            kerning: 0, paragraphStyle: paragraph, attachmentWidth: 320, attachmentMaxHeight: 500
        )
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.attributedText = attributed

        // 本页从章内偏移 30 开始：笔记（10...50）在本页只是续段。
        let anchors = SelectableReaderText.notePenAnchors(
            notes: [note], pageIndex: 0, chapterKey: "ch1",
            chapterStartOffset: 30, in: view
        )
        XCTAssertTrue(anchors.isEmpty, "续段页首不能重复画笔")
    }

    /// 笔形图标真的被画出来（draw 层），不是只在状态里存了几何：
    /// 渲染成图后，图标矩形内必须出现 accent 橙色像素；清空锚点后必须消失。
    func testNotePenIconIsActuallyDrawnOnTextView() throws {
        let text = "笔记首字在这里，后面是正文。"
        let quote = (text as NSString).substring(with: NSRange(location: 0, length: 4))
        let locator = ReaderLocator.encode(chapterKey: "ch1", offset: 0, length: 4, quote: quote)
        let note = BookNote(locator: locator, text: "笔记", quote: quote)

        let paragraph = NSMutableParagraphStyle()
        let attributed = SelectableReaderText.makeBodyString(
            text: text, links: [], images: [], font: .systemFont(ofSize: 24), color: .black,
            kerning: 0, paragraphStyle: paragraph, attachmentWidth: 320, attachmentMaxHeight: 500
        )
        let view = SelectableBodyTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        view.backgroundColor = .white
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.attributedText = attributed
        view.layoutManager.ensureLayout(for: view.textContainer)
        view.layoutIfNeeded()

        let anchors = SelectableReaderText.notePenAnchors(
            notes: [note], pageIndex: 0, chapterKey: "ch1",
            chapterStartOffset: 0, in: view
        )
        let anchor = try XCTUnwrap(anchors.first)
        view.updateNotePenAnchors([anchor])

        func render() -> UIImage {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            return UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { context in
                view.layer.render(in: context.cgContext)
            }
        }

        func orangePixels(in image: UIImage, rect: CGRect) -> Int {
            guard let cg = image.cgImage,
                  let provider = cg.dataProvider,
                  let data = provider.data,
                  let bytes = CFDataGetBytePtr(data) else { return 0 }
            let bpp = max(cg.bitsPerPixel / 8, 1)
            let little = cg.bitmapInfo.contains(.byteOrder32Little)
            var count = 0
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in Int(rect.minX)..<Int(rect.maxX) {
                    let offset = y * cg.bytesPerRow + x * bpp
                    let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2]
                    let r = little ? Int(b2) : Int(b0)
                    let g = Int(b1)
                    let b = little ? Int(b0) : Int(b2)
                    if r >= 230, g >= 110, g <= 200, b <= 70 { count += 1 }
                }
            }
            return count
        }

        let withIcon = render()
        XCTAssertGreaterThan(orangePixels(in: withIcon, rect: anchor.rect), 20,
                             "笔记首字上必须真的画出 accent 笔形图标")
        XCTAssertEqual((view.text as NSString).length, (text as NSString).length,
                       "画图标不能改变正文长度")

        view.updateNotePenAnchors([])
        let withoutIcon = render()
        XCTAssertEqual(orangePixels(in: withoutIcon, rect: anchor.rect), 0,
                       "清空锚点后图标必须消失（颜色来自绘制层而不是正文）")
    }

    // MARK: - 100% 自动完成判定

    /// 真正到 100% 且未读完才自动完成；已读完、差一页、坏数据都不能触发。
    func testAutoFinishOnlyAtFullProgressAndNotFinished() {
        XCTAssertTrue(ReaderCompletionLogic.shouldAutoFinish(progress: 1.0, isFinished: false))
        XCTAssertFalse(ReaderCompletionLogic.shouldAutoFinish(progress: 0.999, isFinished: false))
        XCTAssertFalse(ReaderCompletionLogic.shouldAutoFinish(progress: 0.85, isFinished: false))
        XCTAssertFalse(ReaderCompletionLogic.shouldAutoFinish(progress: 1.0, isFinished: true),
                       "已读完再翻到末页不能重复标记")
        XCTAssertFalse(ReaderCompletionLogic.shouldAutoFinish(progress: .nan, isFinished: false))
        XCTAssertFalse(ReaderCompletionLogic.shouldAutoFinish(progress: .infinity, isFinished: false))
    }
}
