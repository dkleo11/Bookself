import XCTest
@testable import Bookself

/// 目录面板顶部四分段（章节 / 高亮 / 笔记 / 书签）的纯状态回归。
/// 覆盖需求：默认「章节」、四个分段互相切换、某类为空时仍可切到其它分类并显示自己的空态。
final class ReaderContentsTabTests: XCTestCase {

    private func makeCounts(chapters: Int = 0, highlights: Int = 0,
                            notes: Int = 0, bookmarks: Int = 0) -> [ReaderContentsTab: Int] {
        [.chapters: chapters, .highlights: highlights, .notes: notes, .bookmarks: bookmarks]
    }

    // MARK: - 分段顺序与文案

    func testTabOrderAndTitles() {
        XCTAssertEqual(ReaderContentsTab.allCases, [.chapters, .highlights, .notes, .bookmarks],
                       "顶部按钮顺序必须是章节 / 高亮 / 笔记 / 书签")
        XCTAssertEqual(ReaderContentsTab.allCases.map(\.title), ["章节", "高亮", "笔记", "书签"])
    }

    // MARK: - 选中切换

    func testDefaultSelectionIsChapters() {
        let state = ReaderContentsTabState()
        XCTAssertEqual(state.selected, .chapters, "目录面板默认选中「章节」")
        XCTAssertTrue(state.isSelected(.chapters))
        XCTAssertFalse(state.isSelected(.highlights))
    }

    func testSelectingEachTabSwitchesExclusively() {
        var state = ReaderContentsTabState(
            counts: makeCounts(chapters: 8, highlights: 3, notes: 2, bookmarks: 1)
        )
        for tab in ReaderContentsTab.allCases {
            state.select(tab)
            XCTAssertEqual(state.selected, tab)
            XCTAssertTrue(state.isSelected(tab))
            for other in ReaderContentsTab.allCases where other != tab {
                XCTAssertFalse(state.isSelected(other), "\(other.title) 不应与 \(tab.title) 同时选中")
            }
        }
        XCTAssertEqual(state.count(for: .chapters), 8)
        XCTAssertEqual(state.count(for: .highlights), 3)
        XCTAssertEqual(state.count(for: .notes), 2)
        XCTAssertEqual(state.count(for: .bookmarks), 1)
    }

    // MARK: - 空分类

    func testEmptyCategoryStaysSelectableAndDoesNotBlockOthers() {
        // 每个分类都是 0：所有按钮仍可点，点谁就选谁，并显示该分类的空态。
        var state = ReaderContentsTabState(counts: makeCounts())
        for tab in ReaderContentsTab.allCases {
            XCTAssertTrue(state.isSelectable(tab), "数量为 0 的分段不能置灰")
            state.select(tab)
            XCTAssertEqual(state.selected, tab, "空分类也必须能切换过去")
            XCTAssertTrue(state.selectedIsEmpty)
            XCTAssertEqual(state.count(for: tab), 0)
        }
    }

    func testOneEmptyCategoryDoesNotHideNonEmptyTabs() {
        // 只有笔记为空；章节 / 高亮 / 书签都有内容，互相切换不受影响。
        var state = ReaderContentsTabState(
            counts: makeCounts(chapters: 6, highlights: 4, notes: 0, bookmarks: 2)
        )
        XCTAssertEqual(state.selected, .chapters)
        XCTAssertFalse(state.selectedIsEmpty)

        state.select(.highlights)
        XCTAssertEqual(state.selected, .highlights)
        XCTAssertEqual(state.count(for: .highlights), 4)
        XCTAssertFalse(state.selectedIsEmpty)

        state.select(.notes)
        XCTAssertEqual(state.selected, .notes)
        XCTAssertTrue(state.selectedIsEmpty, "空分类选中后应显示「暂无笔记」")
        XCTAssertTrue(state.isSelectable(.notes), "空笔记分段仍可点，不能置灰")

        state.select(.bookmarks)
        XCTAssertEqual(state.selected, .bookmarks)
        XCTAssertEqual(state.count(for: .bookmarks), 2)
        XCTAssertFalse(state.selectedIsEmpty)

        state.select(.chapters)
        XCTAssertEqual(state.selected, .chapters)
        XCTAssertEqual(state.count(for: .chapters), 6)
    }

    func testCountsClampNegativeAndMissingKeysReadZero() {
        let state = ReaderContentsTabState(counts: [.highlights: -3])
        XCTAssertEqual(state.count(for: .highlights), 0)
        XCTAssertEqual(state.count(for: .notes), 0)
        XCTAssertEqual(state.count(for: .chapters), 0)
        XCTAssertEqual(state.count(for: .bookmarks), 0)
    }

    // MARK: - 空态文案 / 无障碍

    func testEachTabHasItsOwnEmptyTitle() {
        XCTAssertEqual(ReaderContentsTab.highlights.emptyTitle(bookFormat: .epub), "暂无高亮")
        XCTAssertEqual(ReaderContentsTab.notes.emptyTitle(bookFormat: .epub), "暂无笔记")
        XCTAssertEqual(ReaderContentsTab.bookmarks.emptyTitle(bookFormat: .pdf), "暂无书签")
        XCTAssertEqual(ReaderContentsTab.chapters.emptyTitle(bookFormat: .pdf), "该 PDF 无章节")
        XCTAssertEqual(ReaderContentsTab.chapters.emptyTitle(bookFormat: .epub), "暂无章节")
    }

    func testEmptyTitlesAreDistinctSoOneEmptyTabNeverBlanksPanel() {
        let titles = ReaderContentsTab.allCases.map { $0.emptyTitle(bookFormat: .epub) }
        XCTAssertEqual(Set(titles).count, titles.count, "各分段空态必须各说各的，不能整块共用一句")
    }

    func testAccessibilityLabelIncludesTitleAndCount() {
        XCTAssertEqual(ReaderContentsTab.highlights.accessibilityLabel(count: 3), "高亮，3 项")
        XCTAssertEqual(ReaderContentsTab.notes.accessibilityLabel(count: 1), "笔记，1 项")
        XCTAssertEqual(ReaderContentsTab.bookmarks.accessibilityLabel(count: 0), "书签，暂无内容")
        XCTAssertEqual(ReaderContentsTab.chapters.accessibilityLabel(count: 0), "章节，暂无内容")
    }

    /// 0 数量常显：「高亮 0」而不是只剩标题（旧实现 count == 0 时静默隐藏）。
    func testSegmentTitleAlwaysShowsCountIncludingZero() {
        XCTAssertEqual(ReaderContentsTab.highlights.segmentTitle(count: 0), "高亮 0")
        XCTAssertEqual(ReaderContentsTab.notes.segmentTitle(count: 0), "笔记 0")
        XCTAssertEqual(ReaderContentsTab.chapters.segmentTitle(count: 19), "章节 19")
        XCTAssertEqual(ReaderContentsTab.bookmarks.segmentTitle(count: 1), "书签 1")
        XCTAssertEqual(ReaderContentsTab.notes.segmentTitle(count: -2), "笔记 0", "脏负值按 0 显示")
    }

    /// 四个分段标题互不相同且都带数字，缩窄宽度时靠缩字号而不是隐藏 0。
    func testSegmentTitlesAreDistinctAndNumeric() {
        let titles = ReaderContentsTab.allCases.map { $0.segmentTitle(count: 0) }
        XCTAssertEqual(Set(titles).count, titles.count)
        XCTAssertTrue(titles.allSatisfy { $0.hasSuffix(" 0") })
    }
}
