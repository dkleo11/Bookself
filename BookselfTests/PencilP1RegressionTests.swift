import XCTest
import UIKit
import CoreGraphics
@testable import Bookself

/// Pencil 审查 P1-3/P1-4/P1-5 的回归测试（可复跑，不依赖任何已删除的临时探针）。
///
/// - P1-4：真实 `UITextView` + `NSLayoutManager` 的 `PencilTextLayout.make` 集成用例；
/// - P1-5：真实 TextKit 排版下「跳过 1 字符短行」必须 disjointRuns；
/// - P1-3：预览脏区按行矩形列表 diff，只有变化的行失效。
final class PencilP1RegressionTests: XCTestCase {

    override func tearDown() {
        SetNeedsDisplaySpy.uninstall()
        super.tearDown()
    }

    // MARK: - 真实排版桥（P1-4）

    /// 固定文本 + 固定等宽字体 + 固定宽度：3 行（显式换行），逐 UTF-16 单元一个 box。
    @MainActor
    func testMakeReadsRealTextKitLineFragmentsAndBoxes() {
        let text = "ABCDEFGHIJ\nKLMNOPQRST\nQRSTUVWXYZ"
        let textView = makeTextView(text: text)
        let layout = PencilTextLayout.make(in: textView)

        XCTAssertEqual(layout.text, text)
        XCTAssertEqual(layout.textLength, (text as NSString).length)
        XCTAssertEqual(layout.lines.count, 3, "固定宽度 + 显式换行必须得到 3 个行片段")

        let first = layout.lines[0]
        XCTAssertGreaterThanOrEqual(first.glyphBoxes.count, 10)
        // 每个 UTF-16 单元一个 box，location 连续（不依赖字形数量：连字也是一单元一 box）。
        for (offset, box) in first.glyphBoxes.enumerated() {
            XCTAssertEqual(box.characterRange.location, offset)
            XCTAssertEqual(box.characterRange.length, 1)
        }
        if first.glyphBoxes.count > 10 {
            XCTAssertTrue(first.glyphBoxes[10].isLineBreak, "第 11 个 UTF-16 单元是换行")
        }

        let letterBoxes = first.glyphBoxes.filter { !$0.isLineBreak }
        XCTAssertEqual(letterBoxes.count, 10)
        XCTAssertEqual(letterBoxes.map(\.characterRange.location), Array(0..<10))
        for (index, box) in letterBoxes.enumerated() {
            XCTAssertGreaterThan(box.rect.width, 1, "字符 \(index) 必须有真实宽度")
            XCTAssertGreaterThan(box.rect.height, 1, "字符 \(index) 必须有真实高度")
            // 与 UITextView 自己的坐标口径对齐（含 textContainerInset 与行内边距）。
            let systemRect = firstRect(forCharacterAt: index, in: textView)
            XCTAssertEqual(box.rect.minX, systemRect.minX, accuracy: 1.0,
                           "字符 \(index) 的桥接 x 必须与 UITextView.firstRect 一致")
            XCTAssertEqual(box.rect.minY, systemRect.minY, accuracy: 1.0,
                           "字符 \(index) 的桥接 y 必须与 UITextView.firstRect 一致")
        }

        // 第二/三行严格在第一行下方，且行起点回到左边距。
        let second = layout.lines[1]
        let third = layout.lines[2]
        XCTAssertGreaterThan(second.lineRect.minY, first.lineRect.minY + 5)
        XCTAssertGreaterThan(third.lineRect.minY, second.lineRect.minY + 5)
        XCTAssertEqual(second.glyphBoxes.first?.characterRange.location, 11)
        XCTAssertEqual(third.glyphBoxes.first?.characterRange.location, 22)

        // 快照不能跑出视图、也不能把行框算到负坐标。
        for line in layout.lines {
            XCTAssertGreaterThanOrEqual(line.lineRect.minX, 0)
            XCTAssertGreaterThanOrEqual(line.lineRect.minY, 0)
            XCTAssertLessThanOrEqual(line.lineRect.maxX, textView.bounds.width)
        }
        // make 只读：文本不能被改动。
        XCTAssertEqual(textView.text, text)
    }

    /// textContainerInset 必须整体平移所有矩形，不能重复叠加行内边距。
    @MainActor
    func testMakeOffsetsByTextContainerInset() {
        let text = "Hello"
        let plain = makeTextView(text: text, inset: .zero)
        let shifted = makeTextView(text: text, inset: UIEdgeInsets(top: 24, left: 18, bottom: 0, right: 0))

        let a = PencilTextLayout.make(in: plain)
        let b = PencilTextLayout.make(in: shifted)
        XCTAssertEqual(a.lines.count, 1)
        XCTAssertEqual(b.lines.count, 1)

        let aBox = a.lines[0].glyphBoxes.first?.rect ?? .zero
        let bBox = b.lines[0].glyphBoxes.first?.rect ?? .zero
        XCTAssertEqual(bBox.minX - aBox.minX, 18, accuracy: 1.0, "left inset 必须整体平移 18pt")
        XCTAssertEqual(bBox.minY - aBox.minY, 24, accuracy: 1.0, "top inset 必须整体平移 24pt")

        let aLine = a.lines[0].lineRect
        let bLine = b.lines[0].lineRect
        XCTAssertEqual(bLine.minX - aLine.minX, 18, accuracy: 1.0)
        XCTAssertEqual(bLine.minY - aLine.minY, 24, accuracy: 1.0)
    }

    /// U+FFFC 附件必须被标记为 placeholder（不参与命中）。
    @MainActor
    func testMakeMarksTextAttachmentAsPlaceholder() {
        let attachment = NSTextAttachment()
        attachment.image = makeSolidImage(size: CGSize(width: 24, height: 24))
        attachment.bounds = CGRect(x: 0, y: -6, width: 24, height: 24)

        let attributed = NSMutableAttributedString(string: "A\u{FFFC}B")
        attributed.addAttribute(.font, value: UIFont.systemFont(ofSize: 17),
                                range: NSRange(location: 0, length: attributed.length))
        attributed.addAttribute(.attachment, value: attachment, range: NSRange(location: 1, length: 1))

        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 5, bottom: 8, right: 5)
        textView.attributedText = attributed
        textView.layoutManager.ensureLayout(for: textView.textContainer)

        let layout = PencilTextLayout.make(in: textView)
        XCTAssertEqual(layout.lines.count, 1)
        let placeholder = layout.lines[0].glyphBoxes.first { $0.characterRange.location == 1 }
        XCTAssertNotNil(placeholder, "附件字符必须进入排版快照")
        XCTAssertEqual(placeholder?.isPlaceholder, true, "附件字符必须标记 isPlaceholder")
        XCTAssertEqual(placeholder?.isLineBreak, false)
        XCTAssertGreaterThan(placeholder?.rect.width ?? 0, 10, "附件矩形必须有真实宽度")
        XCTAssertGreaterThan(placeholder?.rect.height ?? 0, 10, "附件矩形必须有真实高度")

        let others = layout.lines[0].glyphBoxes.filter { $0.characterRange.location != 1 }
        XCTAssertEqual(others.count, 2)
        XCTAssertTrue(others.allSatisfy { !$0.isPlaceholder })
        for box in others {
            XCTAssertGreaterThan(box.rect.width, 1)
        }
        XCTAssertEqual(layout.text, "A\u{FFFC}B")
    }

    /// 逐 UTF-16 单元枚举：emoji surrogate 与连字文本都不能少 box。
    @MainActor
    func testMakeEnumeratesEveryUTF16UnitIncludingSurrogatesAndLigatures() {
        let emojiText = "A\u{1F600}B"
        let emojiView = makeTextView(text: emojiText)
        let emojiLayout = PencilTextLayout.make(in: emojiView)
        XCTAssertEqual(emojiLayout.lines.count, 1)
        XCTAssertEqual(emojiLayout.lines[0].glyphBoxes.count, 4, "emoji 占 2 个 UTF-16 单元，共 4 个 box")
        XCTAssertEqual(emojiLayout.lines[0].glyphBoxes.map(\.characterRange.location), [0, 1, 2, 3])

        // 用真实排版做一次命中：emoji 必须扩展成完整 grapheme cluster（0..<4）。
        let boxes = emojiLayout.lines[0].glyphBoxes
        let start = CGPoint(x: boxes[0].rect.midX, y: boxes[0].rect.midY)
        let end = CGPoint(x: boxes[3].rect.midX, y: boxes[3].rect.midY)
        let outcome = PencilTextHitTester.hitTest(trajectory: [start, end], layout: emojiLayout)
        guard case .hit(let result) = outcome else {
            return XCTFail("真实排版 emoji 轨迹必须命中，实际 \(outcome)")
        }
        XCTAssertEqual(result.range, NSRange(location: 0, length: 4))

        // 连字（fi 等）不能让逐单元枚举漏字：box 数量恒等于 UTF-16 长度。
        let ligatureText = "office"
        let ligatureView = makeTextView(text: ligatureText)
        let ligatureLayout = PencilTextLayout.make(in: ligatureView)
        XCTAssertEqual(ligatureLayout.lines[0].glyphBoxes.count,
                       (ligatureText as NSString).length,
                       "有连字时仍必须每个 UTF-16 单元一个 box")
        XCTAssertEqual(ligatureLayout.lines[0].glyphBoxes.map(\.characterRange.location),
                       Array(0..<6))
    }

    // MARK: - 短行跳行（P1-5，真实排版）

    /// "abcdef\nx\nghijkl"：中间行只有 1 个字符。轨迹从第一行 f 绕开中间行到第三行 g，
    /// 字符 gap 恰好 3（"\nx\n"）；旧全局 gap≤3 会把 x 吞进高亮，现在必须 disjointRuns。
    @MainActor
    func testRealLayoutRejectsOneCharacterMiddleLine() {
        let text = "abcdef\nx\nghijkl"
        let textView = makeTextView(text: text)
        let layout = PencilTextLayout.make(in: textView)
        XCTAssertEqual(layout.lines.count, 3)
        XCTAssertEqual(layout.lines[1].glyphBoxes.filter { !$0.isLineBreak }.count, 1)

        guard let fBox = layout.lines[0].glyphBoxes.first(where: { $0.characterRange.location == 5 }),
              let gBox = layout.lines[2].glyphBoxes.first(where: { $0.characterRange.location == 9 })
        else {
            return XCTFail("真实排版缺少 f/g 字符框")
        }

        // 从 f 向右出到页面右缘外，竖直下降（不经过任何行带），再从第三行右侧回到 g。
        let farX = textView.bounds.width - 20
        let outcome = PencilTextHitTester.hitTest(
            trajectory: [
                CGPoint(x: fBox.rect.midX, y: fBox.rect.midY),
                CGPoint(x: farX, y: fBox.rect.midY),
                CGPoint(x: farX, y: gBox.rect.midY),
                CGPoint(x: gBox.rect.midX, y: gBox.rect.midY),
            ],
            layout: layout
        )
        guard case .failed(.disjointRuns(let gap)) = outcome else {
            return XCTFail("跳过 1 字符短行必须 disjointRuns，实际 \(outcome)")
        }
        XCTAssertEqual(gap, 3, "断层必须是 \"\\nx\\n\" 的 3 个 UTF-16 单元")
    }

    /// 正常相邻两行（自然折行/显式换行）仍必须合并成同一个 Range，不能被短行规则误伤。
    @MainActor
    func testRealLayoutStillBridgesAdjacentLinesWhitespace() {
        let text = "abcdef\nghijkl"
        let textView = makeTextView(text: text)
        let layout = PencilTextLayout.make(in: textView)
        XCTAssertEqual(layout.lines.count, 2)

        guard let fBox = layout.lines[0].glyphBoxes.first(where: { $0.characterRange.location == 5 }),
              let gBox = layout.lines[1].glyphBoxes.first(where: { $0.characterRange.location == 7 })
        else {
            return XCTFail("真实排版缺少 f/g 字符框")
        }
        let farX = textView.bounds.width - 20
        let outcome = PencilTextHitTester.hitTest(
            trajectory: [
                CGPoint(x: fBox.rect.midX, y: fBox.rect.midY),
                CGPoint(x: farX, y: fBox.rect.midY),
                CGPoint(x: farX, y: gBox.rect.midY),
                CGPoint(x: gBox.rect.midX, y: gBox.rect.midY),
            ],
            layout: layout
        )
        guard case .hit(let result) = outcome else {
            return XCTFail("相邻行空白 gap 必须桥接，实际 \(outcome)")
        }
        // f(5) 到 l(12)：f,\n,g..l → Range 5..<13（长度 8）。
        XCTAssertEqual(result.range, NSRange(location: 5, length: 8))
    }

    // MARK: - 预览脏区（P1-3）

    func testPreviewInvalidationDiffsRowRects() {
        let row1 = CGRect(x: 20, y: 0, width: 320, height: 18)
        let row2 = CGRect(x: 20, y: 24, width: 240, height: 18)
        let row3 = CGRect(x: 20, y: 48, width: 180, height: 18)
        let row4 = CGRect(x: 20, y: 72, width: 120, height: 18)

        XCTAssertTrue(PencilPreviewInvalidation.dirtyRects(from: [], to: []).isEmpty)
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [], to: [row1]), [row1])
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [row1, row2, row3]),
                       [row2, row3],
                       "跨行扩展只失效新增行，不能退化成 1–3 行包围盒")
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(
            from: [row1, row2, row3], to: [row1, row2, row3, row4]),
                       [row4],
                       "追加第 4 行时第 1–3 行必须保持干净")

        let grown = CGRect(x: 20, y: 0, width: 360, height: 18)
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [grown]), [grown],
                       "同一行变长：新矩形覆盖旧矩形，只失效新矩形")
        let shrunk = CGRect(x: 20, y: 0, width: 120, height: 18)
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [shrunk]), [row1],
                       "同一行变短：旧矩形覆盖新矩形，只失效旧矩形")

        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [row1, row2], to: []),
                       [row1, row2], "清空预览必须失效所有旧行")
        XCTAssertTrue(PencilPreviewInvalidation.dirtyRects(from: [row1, row2], to: [row2, row1]).isEmpty,
                      "顺序变化但集合相同：无脏区")
        XCTAssertEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [row2]),
                       [row1, row2], "换行：旧行与行行都要失效")
    }

    /// 生产视图上的接线：preview rects 被保存，重复更新不触发重绘逻辑变更。
    @MainActor
    func testUpdatePencilPreviewStoresRects() {
        let textView = SelectableBodyTextView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let row1 = CGRect(x: 20, y: 0, width: 320, height: 18)
        textView.updatePencilPreview([row1])
        XCTAssertEqual(textView.pencilPreviewRects, [row1])
        textView.updatePencilPreview([row1])
        XCTAssertEqual(textView.pencilPreviewRects, [row1])
        textView.updatePencilPreview([])
        XCTAssertTrue(textView.pencilPreviewRects.isEmpty)
    }

    // MARK: - Pencil P2 回归（ended coalesced / 图片行高 / 软连字符 / 脏区接线）

    /// P2-8：touchesEnded 必须吸收 ended event 的 coalescedTouches。
    /// UITouch/UIEvent 无法在单测里合成，因此直接测生产代码抽出的纯组装逻辑：
    /// coalesced 全量在前、主 touch 终点在后、相同 timestamp 不重复。
    func testEndedAssemblesCoalescedHistoryBeforeMainTouch() {
        typealias Input = PencilHighlightGestureRecognizer.PencilEndSampleInput
        let coalesced = [
            Input(point: CGPoint(x: 100, y: 9), timestamp: 1.00, force: 0.5),
            Input(point: CGPoint(x: 110, y: 9), timestamp: 1.01, force: 0.5),
            Input(point: CGPoint(x: 120, y: 9), timestamp: 1.02, force: 0.5),
        ]
        // 主 touch 的 timestamp 与最后一枚 coalesced 相同：不得重复追加。
        let deduped = PencilHighlightGestureRecognizer.assembleEndedSamples(
            coalesced: coalesced,
            main: Input(point: CGPoint(x: 125, y: 9), timestamp: 1.02, force: 0.5)
        )
        XCTAssertEqual(deduped.count, 3)
        XCTAssertEqual(deduped.map(\.location), coalesced.map(\.point))
        XCTAssertEqual(deduped.map(\.timestamp), [1.00, 1.01, 1.02])

        // 主 touch 是更晚的新采样：必须追加在末尾，保证终点被计入命中。
        let appended = PencilHighlightGestureRecognizer.assembleEndedSamples(
            coalesced: coalesced,
            main: Input(point: CGPoint(x: 130, y: 9), timestamp: 1.03, force: 0.5)
        )
        XCTAssertEqual(appended.count, 4)
        XCTAssertEqual(appended.last?.location, CGPoint(x: 130, y: 9))
        XCTAssertEqual(appended.last?.timestamp, 1.03)

        // 没有 coalesced 时退化成单点，不能返回空轨迹。
        let single = PencilHighlightGestureRecognizer.assembleEndedSamples(
            coalesced: [],
            main: Input(point: CGPoint(x: 40, y: 20), timestamp: 2.0, force: 0.7)
        )
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single.first?.location, CGPoint(x: 40, y: 20))
    }

    /// P2-9：真实 TextKit 下大图附件把行片段撑到 ~200pt，平均行高仍必须只取文本行。
    @MainActor
    func testAverageLineHeightIgnoresImageAttachmentRows() {
        let text = "Before\n\u{FFFC}\nAfter"
        let attachment = NSTextAttachment()
        attachment.image = makeSolidImage(size: CGSize(width: 200, height: 200))
        attachment.bounds = CGRect(x: 0, y: 0, width: 200, height: 200)

        let attributed = NSMutableAttributedString(string: text)
        let font = UIFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        attributed.addAttribute(.font, value: font, range: NSRange(location: 0, length: attributed.length))
        attributed.addAttribute(.attachment, value: attachment, range: NSRange(location: 7, length: 1))

        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 5, bottom: 8, right: 5)
        textView.attributedText = attributed
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        let layout = PencilTextLayout.make(in: textView)

        XCTAssertGreaterThanOrEqual(layout.lines.count, 3)
        let imageLine = layout.lines.first { line in
            line.glyphBoxes.contains { $0.isPlaceholder }
        }
        XCTAssertNotNil(imageLine, "附件行必须存在")
        XCTAssertGreaterThan(imageLine?.lineHeight ?? 0, 100, "fixture 的图片行必须被撑到 >100pt")

        // 同一字体纯文本视图的真实行高。
        let plainView = makeTextView(text: "Before\nAfter")
        let plainHeight = PencilTextLayout.make(in: plainView).averageLineHeight
        XCTAssertEqual(layout.averageLineHeight, plainHeight, accuracy: 1.0,
                       "平均行高必须排除图片行，只等于纯文本行高")

        // 整页只有图片：退回默认 24pt，不能被整页图片撑大。
        let onlyImage = PencilTextLayout(text: "\u{FFFC}", lines: [
            PencilTextLine(lineRect: CGRect(x: 0, y: 0, width: 300, height: 300), glyphBoxes: [
                PencilGlyphBox(characterRange: NSRange(location: 0, length: 1),
                               rect: CGRect(x: 0, y: 0, width: 300, height: 300),
                               isPlaceholder: true, isLineBreak: false)
            ])
        ])
        XCTAssertEqual(onlyImage.averageLineHeight, 24)
    }

    /// 跨行白名单必须包含 U+00AD 软连字符（hyphenation），可见连字符仍拒绝。
    func testSoftHyphenBridgesAcrossLines() {
        let text = "abcd\u{00AD}\nefgh"
        let layout = PencilTextLayout(text: text, lines: [
            PencilTextLine(lineRect: CGRect(x: 20, y: 0, width: 60, height: 20), glyphBoxes: [
                PencilGlyphBox(characterRange: NSRange(location: 0, length: 1), rect: CGRect(x: 20, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 1, length: 1), rect: CGRect(x: 30, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 2, length: 1), rect: CGRect(x: 40, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 3, length: 1), rect: CGRect(x: 50, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 4, length: 1), rect: CGRect(x: 60, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 5, length: 1), rect: .zero, isPlaceholder: false, isLineBreak: true),
            ]),
            PencilTextLine(lineRect: CGRect(x: 20, y: 24, width: 40, height: 20), glyphBoxes: [
                PencilGlyphBox(characterRange: NSRange(location: 6, length: 1), rect: CGRect(x: 20, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 7, length: 1), rect: CGRect(x: 30, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 8, length: 1), rect: CGRect(x: 40, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 9, length: 1), rect: CGRect(x: 50, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
            ]),
        ])
        // 绕开软连字符框 (x 60–70)，只划 a–d 和 e–h。
        let outcome = PencilTextHitTester.hitTest(
            trajectory: [
                CGPoint(x: 25, y: 9), CGPoint(x: 55, y: 9),
                CGPoint(x: 55, y: -10), CGPoint(x: 25, y: 33), CGPoint(x: 75, y: 33),
            ],
            layout: layout
        )
        guard case .hit(let result) = outcome else {
            return XCTFail("U+00AD 软连字符必须桥接跨行 gap，实际 \(outcome)")
        }
        XCTAssertEqual(result.range, NSRange(location: 0, length: 10))

        // 可见 ASCII 连字符不在白名单：必须仍被拒绝。
        let hard = "abcd-\nefgh"
        let hardLayout = PencilTextLayout(text: hard, lines: [
            PencilTextLine(lineRect: CGRect(x: 20, y: 0, width: 60, height: 20), glyphBoxes: [
                PencilGlyphBox(characterRange: NSRange(location: 0, length: 1), rect: CGRect(x: 20, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 1, length: 1), rect: CGRect(x: 30, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 2, length: 1), rect: CGRect(x: 40, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 3, length: 1), rect: CGRect(x: 50, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 4, length: 1), rect: CGRect(x: 60, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 5, length: 1), rect: .zero, isPlaceholder: false, isLineBreak: true),
            ]),
            PencilTextLine(lineRect: CGRect(x: 20, y: 24, width: 40, height: 20), glyphBoxes: [
                PencilGlyphBox(characterRange: NSRange(location: 6, length: 1), rect: CGRect(x: 20, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 7, length: 1), rect: CGRect(x: 30, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 8, length: 1), rect: CGRect(x: 40, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
                PencilGlyphBox(characterRange: NSRange(location: 9, length: 1), rect: CGRect(x: 50, y: 24, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
            ]),
        ])
        let hardOutcome = PencilTextHitTester.hitTest(
            trajectory: [
                CGPoint(x: 25, y: 9), CGPoint(x: 55, y: 9),
                CGPoint(x: 55, y: -10), CGPoint(x: 25, y: 33), CGPoint(x: 75, y: 33),
            ],
            layout: hardLayout
        )
        guard case .failed(.disjointRuns(let gap)) = hardOutcome else {
            return XCTFail("可见连字符跨行 gap 必须拒绝，实际 \(hardOutcome)")
        }
        XCTAssertEqual(gap, 2)
    }

    /// P1-3/P2：接线层直接观察 setNeedsDisplay——必须逐脏行失效，不能整页重绘。
    @MainActor
    func testUpdatePencilPreviewCallsSetNeedsDisplayPerDirtyRow() {
        let textView = SelectableBodyTextView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let row1 = CGRect(x: 20, y: 0, width: 320, height: 18)
        let row2 = CGRect(x: 20, y: 24, width: 240, height: 18)
        let row3 = CGRect(x: 20, y: 48, width: 180, height: 18)

        SetNeedsDisplaySpy.install(on: textView)

        // 首次出现 → 只失效第一行。
        textView.updatePencilPreview([row1])
        XCTAssertEqual(SetNeedsDisplaySpy.takeRecorded(),
                       [row1.insetBy(dx: -2, dy: -2)])

        // 跨行扩展到第二行 → 只失效新增行，第一行不得重绘。
        textView.updatePencilPreview([row1, row2])
        XCTAssertEqual(SetNeedsDisplaySpy.takeRecorded(),
                       [row2.insetBy(dx: -2, dy: -2)])

        // 再扩到第三行 → 只失效第三行。
        textView.updatePencilPreview([row1, row2, row3])
        XCTAssertEqual(SetNeedsDisplaySpy.takeRecorded(),
                       [row3.insetBy(dx: -2, dy: -2)])

        // 重复相同矩形 → 完全不应重绘。
        textView.updatePencilPreview([row1, row2, row3])
        XCTAssertTrue(SetNeedsDisplaySpy.takeRecorded().isEmpty)

        // 清空 → 三行全部失效，但绝不是整页 bounds。
        textView.updatePencilPreview([])
        let cleared = SetNeedsDisplaySpy.takeRecorded()
        XCTAssertEqual(Set(cleared), Set([row1, row2, row3].map { $0.insetBy(dx: -2, dy: -2) }))
        XCTAssertFalse(cleared.contains(textView.bounds),
                       "预览失效必须按行，不能退化成整页 setNeedsDisplay()")

        SetNeedsDisplaySpy.uninstall()
    }

    // MARK: - Helpers

    @MainActor
    private func makeTextView(
        text: String,
        font: UIFont = .monospacedSystemFont(ofSize: 16, weight: .regular),
        size: CGSize = CGSize(width: 200, height: 400),
        inset: UIEdgeInsets = UIEdgeInsets(top: 8, left: 5, bottom: 8, right: 5)
    ) -> UITextView {
        let textView = UITextView(frame: CGRect(origin: .zero, size: size))
        textView.isEditable = false
        textView.isSelectable = true
        textView.textContainerInset = inset
        textView.textContainer.lineFragmentPadding = 5
        textView.font = font
        textView.text = text
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        return textView
    }

    @MainActor
    private func makeSolidImage(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// 用 UITextInput 的 UITextRange 口径取单字符在视图里的矩形（系统 ground truth）。
    @MainActor
    private func firstRect(forCharacterAt index: Int, in textView: UITextView) -> CGRect {
        guard let start = textView.position(from: textView.beginningOfDocument, offset: index),
              let end = textView.position(from: start, offset: 1),
              let range = textView.textRange(from: start, to: end)
        else {
            return .zero
        }
        return textView.firstRect(for: range)
    }
}

/// 测试专用的 `setNeedsDisplay(_:)` spy：交换 `UIView` 的实现，只记录目标视图的调用，
/// 其余视图原样转发给系统实现。用于锁住「预览按行失效而非整页重绘」的接线行为。
private enum SetNeedsDisplaySpy {
    private static weak var target: UIView?
    private static var recorded: [CGRect] = []
    private static var installed = false

    static func install(on view: UIView) {
        target = view
        recorded = []
        guard !installed else { return }
        let original = class_getInstanceMethod(UIView.self,
            #selector(UIView.setNeedsDisplay(_:)))!
        let swizzled = class_getInstanceMethod(UIView.self,
            #selector(UIView.spy_setNeedsDisplay(_:)))!
        method_exchangeImplementations(original, swizzled)
        installed = true
    }

    static func uninstall() {
        guard installed else { return }
        let original = class_getInstanceMethod(UIView.self,
            #selector(UIView.setNeedsDisplay(_:)))!
        let swizzled = class_getInstanceMethod(UIView.self,
            #selector(UIView.spy_setNeedsDisplay(_:)))!
        method_exchangeImplementations(original, swizzled)
        installed = false
        target = nil
        recorded = []
    }

    static func record(view: UIView, rect: CGRect) {
        guard view === target else { return }
        recorded.append(rect)
    }

    static func takeRecorded() -> [CGRect] {
        defer { recorded = [] }
        return recorded
    }
}

extension UIView {
    /// 交换后这个 selector 指向系统原实现；直接调用即转发。
    @objc fileprivate func spy_setNeedsDisplay(_ rect: CGRect) {
        SetNeedsDisplaySpy.record(view: self, rect: rect)
        spy_setNeedsDisplay(rect)
    }
}
