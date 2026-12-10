// 独立回归测试：Apple Pencil 划线分类器 + 文字命中器。
// 直接编译两份生产文件（PencilStrokeClassifier.swift / PencilTextHitTester.swift），
// 不需要模拟器，符合 spec §10.5「分类器与 UI 输入分离，用合成轨迹单测」。
//
// 运行：./ReaderLogicVerify/run_pencil.sh
//
// 覆盖：单行、反向、多行、跳行、画圈拒绝、打勾拒绝、稀疏采样、预测不污染、
//       取消不提交、U+FFFC 附件跳过、emoji surrogate 不切半。

import Foundation
import CoreGraphics

var failures = 0
var checks = 0

func expect(_ actual: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !actual() {
        failures += 1
        print("FAIL: \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    checks += 1
    if actual != expected {
        failures += 1
        print("FAIL: \(message) — 实际 \(actual)，期望 \(expected)")
    }
}

// MARK: - 合成排版

struct LineSpec {
    let ranges: [NSRange]
    let originX: CGFloat
    let originY: CGFloat
}

func makeLayout(text: String,
                lines: [LineSpec],
                characterWidth: CGFloat = 10,
                glyphHeight: CGFloat = 18,
                lineHeight: CGFloat = 20) -> PencilTextLayout {
    var built: [PencilTextLine] = []
    for spec in lines {
        var boxes: [PencilGlyphBox] = []
        for (offset, range) in spec.ranges.enumerated() {
            boxes.append(PencilGlyphBox(
                characterRange: range,
                rect: CGRect(x: spec.originX + CGFloat(offset) * characterWidth,
                             y: spec.originY,
                             width: characterWidth,
                             height: glyphHeight),
                isPlaceholder: range.location < (text as NSString).length
                    ? (text as NSString).character(at: range.location) == 0xFFFC
                    : false,
                isLineBreak: range.location < (text as NSString).length
                    ? SelfBridge.isLineBreak((text as NSString).character(at: range.location))
                    : false
            ))
        }
        built.append(PencilTextLine(
            lineRect: CGRect(x: spec.originX, y: spec.originY,
                             width: CGFloat(spec.ranges.count) * characterWidth,
                             height: lineHeight),
            glyphBoxes: boxes
        ))
    }
    return PencilTextLayout(text: text, lines: built)
}

enum SelfBridge {
    static func isLineBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }
}

func unitRanges(start: Int, count: Int) -> [NSRange] {
    (0..<count).map { NSRange(location: start + $0, length: 1) }
}

func singleLineLayout(_ text: String) -> PencilTextLayout {
    let ns = text as NSString
    return makeLayout(text: text, lines: [
        LineSpec(ranges: unitRanges(start: 0, count: ns.length), originX: 20, originY: 0)
    ])
}

func rangeOfHits(_ outcome: PencilTextHitOutcome) -> NSRange? {
    if case .hit(let result) = outcome { return result.range }
    return nil
}

// MARK: - 1. 单行左→右

let ascii = "ABCDEFGHIJ"
let single = singleLineLayout(ascii)
let ltr = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 25, y: 9), CGPoint(x: 47, y: 9)],
    layout: single
)
expectEqual(rangeOfHits(ltr), NSRange(location: 0, length: 3),
            "单行 A→C：轨迹覆盖前三个字符")

// MARK: - 2. 单行反向（右→左必须得到同一范围）

let rtl = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 47, y: 9), CGPoint(x: 25, y: 9)],
    layout: single
)
expectEqual(rangeOfHits(rtl), NSRange(location: 0, length: 3),
            "反向划线必须与正向得到同一 Range")

// MARK: - 3. 稀疏采样：只有首尾两点，中间字符也必须命中

let sparse = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 25, y: 9), CGPoint(x: 75, y: 9)],
    layout: single
)
expectEqual(rangeOfHits(sparse), NSRange(location: 0, length: 6),
            "稀疏采样用线段插值命中中间字符（0..<6）")

// MARK: - 4. 多行（自然换行 + 行末折返）

let multilineText = "abcdef\nghijkl"
let multilineLayout = makeLayout(text: multilineText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 6), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 7, count: 6), originX: 20, originY: 24)
])
let multiline = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 75, y: 9),   // 第一行完整 a–f
        CGPoint(x: 26, y: 33), CGPoint(x: 58, y: 33), // 第二行 g–j
    ],
    layout: multilineLayout
)
expectEqual(rangeOfHits(multiline), NSRange(location: 0, length: 11),
            "两行划线合并成一个连续 Range（含换行，0..<11）")
if case .hit(let result) = multiline {
    expectEqual(result.lineCount, 2, "多行命中应覆盖 2 行")
    expect(result.segments.count >= 2, "多行预览至少两段矩形")
}

// MARK: - 5. 跳行：真正绕开中间整行 → 拒绝整笔，不吞中间

let jumpText = "abcdefg\nhijklmn\nopqrstu"
let jumpLayout = makeLayout(text: jumpText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 7), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 8, count: 7), originX: 20, originY: 24),
    LineSpec(ranges: unitRanges(start: 16, count: 7), originX: 20, originY: 48)
])
// 真跳行轨迹：从第一行 a–c 出发，向上绕出所有行带，在中间行的左侧（x=5，
// 中间行文字从 x=20 开始）竖直下降，再进入第三行 o–q。竖直段不穿过中间行的
// 任何字符矩形——旧 fixture 在 x=45 下降，实际穿过了中间行第 3 个字符。
let jump = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 45, y: 9),      // 第一行 a–c
        CGPoint(x: 45, y: -10), CGPoint(x: 5, y: -10),   // 绕到第一行上方、页面左缘
        CGPoint(x: 5, y: 57),                            // 中间行左侧竖直下降
        CGPoint(x: 25, y: 57), CGPoint(x: 45, y: 57),    // 第三行 o–q
    ],
    layout: jumpLayout
)
if case .failed(.disjointRuns(let gap)) = jump {
    expectEqual(gap, 13, "真跳行必须被拒绝，断层 = 第一行末到第三行首（实际 \(gap)）")
} else {
    expect(false, "跳行轨迹必须返回 disjointRuns，实际 \(jump)")
}

// MARK: - 5b. 跳过一个「只有 1 个字符」的中间行 → 必须拒绝（P1-5）

// text: "abcdef\nx\nghijkl" —— 中间行只有 1 个字符。
// 第一行命中到 f（UTF-16 6），第三行首 g（UTF-16 9）：gap = "\nx\n" = 3。
// 旧实现全局 gap ≤ 3 直接桥接，把用户没划到的 x 吞进高亮。
let shortRowText = "abcdef\nx\nghijkl"
let shortRowLayout = makeLayout(text: shortRowText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 7), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 7, count: 2), originX: 20, originY: 24),
    LineSpec(ranges: unitRanges(start: 9, count: 6), originX: 20, originY: 48)
])
// 轨迹覆盖第一行 a–f，再从左侧绕开中间行进入第三行 g：
// 竖直段在 x=5（中间行 2 个字符从 x=20 开始），不碰中间行字符。
let shortRowJump = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 75, y: 9),    // 第一行 a–f
        CGPoint(x: 5, y: 9),                           // 退到页面左缘
        CGPoint(x: 5, y: 57),                          // 中间行左侧竖直下降
        CGPoint(x: 25, y: 57),                         // 第三行 g
    ],
    layout: shortRowLayout
)
if case .failed(.disjointRuns(let gap)) = shortRowJump {
    expectEqual(gap, 3, "1 字符短行被跳过时 gap=3 也必须拒绝，不得吞行（实际 \(gap)）")
} else {
    expect(false, "跳过 1 字符短行必须 disjointRuns，实际 \(shortRowJump)")
}

// 2 字符中间行：gap = "\nxy\n" = 4，同样必须拒绝。
let twoRowText = "abcdef\nxy\nghijkl"
let twoRowLayout = makeLayout(text: twoRowText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 7), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 7, count: 3), originX: 20, originY: 24),
    LineSpec(ranges: unitRanges(start: 10, count: 6), originX: 20, originY: 48)
])
let twoRowJump = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 75, y: 9),    // 第一行 a–f
        CGPoint(x: 5, y: 9),                           // 退到页面左缘
        CGPoint(x: 5, y: 57),                          // 中间行左侧竖直下降
        CGPoint(x: 25, y: 57),                         // 第三行 g
    ],
    layout: twoRowLayout
)
if case .failed(.disjointRuns(let gap)) = twoRowJump {
    expectEqual(gap, 4, "2 字符短行被跳过时 gap=4 必须拒绝（实际 \(gap)）")
} else {
    expect(false, "跳过 2 字符短行必须 disjointRuns，实际 \(twoRowJump)")
}

// MARK: - 5c. 同一行内 gap ≤ 3 仍允许桥接（稀疏采样漏掉中间字）

// 单行 "ABCDEFGHIJ"，人为只让 A、C 命中（轨迹从 A 上方绕开 B）：
// 同一行 gap=1，应当合并出 0..<3（而不是因为 B 没被划到就断裂）。
let sameLineGap = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 25, y: -5),
        CGPoint(x: 45, y: -5), CGPoint(x: 45, y: 9),
    ],
    layout: single
)
expectEqual(rangeOfHits(sameLineGap), NSRange(location: 0, length: 3),
            "同一行内 gap≤3 必须桥接（稀疏采样漏掉 B，0..<3）")

// MARK: - 6. U+FFFC 图片占位不参与命中

let placeholderText = "ab\u{FFFC}cd"
var placeholderLayout = singleLineLayout(placeholderText)
// 把占位字符的矩形加宽成整张图片，后面的 c/d 也移到图片右侧。
let rebuiltBoxes: [PencilGlyphBox] = [
    PencilGlyphBox(characterRange: NSRange(location: 0, length: 1), rect: CGRect(x: 20, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    PencilGlyphBox(characterRange: NSRange(location: 1, length: 1), rect: CGRect(x: 30, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    PencilGlyphBox(characterRange: NSRange(location: 2, length: 1), rect: CGRect(x: 40, y: 0, width: 40, height: 18), isPlaceholder: true, isLineBreak: false),
    PencilGlyphBox(characterRange: NSRange(location: 3, length: 1), rect: CGRect(x: 80, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    PencilGlyphBox(characterRange: NSRange(location: 4, length: 1), rect: CGRect(x: 90, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
]
placeholderLayout = PencilTextLayout(text: placeholderText, lines: [
    PencilTextLine(lineRect: CGRect(x: 20, y: 0, width: 80, height: 20), glyphBoxes: rebuiltBoxes)
])
let overImage = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 45, y: 9), CGPoint(x: 75, y: 9)],
    layout: placeholderLayout
)
if case .failed(.noTextHit) = overImage {
    expect(true, "只在 U+FFFC 图片上划线不产生文字命中")
} else {
    expect(false, "图片占位必须被跳过，实际 \(overImage)")
}
let acrossImage = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 22, y: 9), CGPoint(x: 105, y: 9)],
    layout: placeholderLayout
)
expectEqual(rangeOfHits(acrossImage), NSRange(location: 0, length: 5),
            "跨图片的划线仍命中两侧文字（Range 含占位，不额外插入字符）")

// MARK: - 7. emoji / surrogate pair 不被切半

let emojiText = "a\u{1F600}b"
let emojiLayout = makeLayout(text: emojiText, lines: [
    LineSpec(ranges: [
        NSRange(location: 0, length: 1),
        NSRange(location: 1, length: 2),
        NSRange(location: 3, length: 1),
    ], originX: 20, originY: 0)
])
let emoji = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 25, y: 9), CGPoint(x: 45, y: 9)],
    layout: emojiLayout
)
expectEqual(rangeOfHits(emoji), NSRange(location: 0, length: 4),
            "emoji 命中必须覆盖完整 surrogate pair（0..<4）")

// MARK: - 8. 分类器：单行正常划线进入 highlighting 并允许 commit

var classifierConfig = PencilStrokeClassifier.Configuration()
classifierConfig.lineHeight = 24

func stroke(_ points: [CGPoint], into classifier: inout PencilStrokeClassifier, startTime: TimeInterval = 0) {
    guard let first = points.first else { return }
    classifier.begin(at: first, timestamp: startTime)
    var time = startTime
    for point in points.dropFirst() {
        time += 0.01
        classifier.addRealSamples([PencilStrokeSample(location: point, timestamp: time)])
    }
}

var normal = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 25, y: 9), CGPoint(x: 45, y: 9), CGPoint(x: 75, y: 9)], into: &normal)
expectEqual(normal.state, .highlighting, "正常单行划线必须进入 highlighting")
expectEqual(normal.finish(), .commit, "正常划线抬笔后允许提交")

// MARK: - 9. 分类器：画圈拒绝

var circle = PencilStrokeClassifier(configuration: classifierConfig)
var circlePoints: [CGPoint] = []
let center = CGPoint(x: 100, y: 100)
let radius: CGFloat = 40
for index in 0...24 {
    let angle = CGFloat(index) / 24 * 2 * .pi
    circlePoints.append(CGPoint(x: center.x + cos(angle) * radius,
                                y: center.y + sin(angle) * radius))
}
stroke(circlePoints, into: &circle)
let circleFinish = circle.finish()
if case .reject(let reason) = circleFinish {
    expectEqual(reason, .scribble, "画圈必须按涂鸦拒绝")
} else {
    expect(false, "画圈必须返回 reject(.scribble)，实际 \(circleFinish)")
}

// MARK: - 10. 分类器：打勾拒绝

var check = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 40, y: 40), CGPoint(x: 60, y: 80), CGPoint(x: 100, y: 40)], into: &check)
let checkFinish = check.finish()
if case .reject(let reason) = checkFinish {
    expect(reason == .checkMark || reason == .scribble,
           "打勾应被拒绝（实际原因 \(reason)）")
} else {
    expect(false, "打勾必须拒绝，实际 \(checkFinish)")
}

// MARK: - 10b. 分类器：圈住一个短语的扁椭圆也要拒绝

var loop = PencilStrokeClassifier(configuration: classifierConfig)
var loopPoints: [CGPoint] = []
for index in 0...24 {
    let angle = CGFloat(index) / 24 * 2 * .pi
    loopPoints.append(CGPoint(x: 100 + cos(angle) * 60,
                              y: 40 + sin(angle) * 18))
}
stroke(loopPoints, into: &loop)
let loopFinish = loop.finish()
if case .reject(let reason) = loopFinish {
    expectEqual(reason, .scribble, "扁椭圆圈选必须按涂鸦拒绝")
} else {
    expect(false, "扁椭圆圈选必须拒绝，实际 \(loopFinish)")
}

// MARK: - 10c. 分类器：正常两行划线不得被圈选规则误伤

var twoLine = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 25, y: 9), CGPoint(x: 75, y: 9),
        CGPoint(x: 26, y: 33), CGPoint(x: 58, y: 33)], into: &twoLine)
expectEqual(twoLine.finish(), .commit, "正常两行划线必须允许提交（不能按圈选误拒）")

// MARK: - 11. 分类器：太短 / 纯竖线拒绝

var tap = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 30, y: 10), CGPoint(x: 33, y: 11)], into: &tap)
expect(tap.finish() != .commit, "短点按不得产生高亮")

var vertical = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 30, y: 10), CGPoint(x: 31, y: 60), CGPoint(x: 30, y: 90)], into: &vertical)
expect(vertical.finish() != .commit, "纯竖线不得产生文字高亮")

// MARK: - 12. 预测采样不污染提交轨迹

var session = PencilStrokeSession()
session.begin()
session.appendReal(PencilStrokeSample(location: CGPoint(x: 25, y: 9), timestamp: 1))
session.appendReal(PencilStrokeSample(location: CGPoint(x: 47, y: 9), timestamp: 1.01))
session.replacePredicted([
    PencilStrokeSample(location: CGPoint(x: 70, y: 9), timestamp: 1.02),
    PencilStrokeSample(location: CGPoint(x: 95, y: 9), timestamp: 1.03),
])
expectEqual(session.commitSamples.count, 2, "提交轨迹只能含 2 个真实采样")
expectEqual(session.previewSamples.count, 4, "预览轨迹含真实 + 预测")
expectEqual(session.commitSamples.last?.location, CGPoint(x: 47, y: 9) as CGPoint?,
            "预测点绝不能出现在 commitSamples")

let commitOutcome = PencilTextHitTester.hitTest(
    trajectory: session.commitSamples.map(\.location), layout: single
)
let previewOutcome = PencilTextHitTester.hitTest(
    trajectory: session.previewSamples.map(\.location), layout: single
)
expectEqual(rangeOfHits(commitOutcome), NSRange(location: 0, length: 3),
            "提交命中只按真实轨迹（0..<3）")
expectEqual(rangeOfHits(previewOutcome), NSRange(location: 0, length: 8),
            "预览可更长，但不影响最终保存")

// 新的真实点到达后，预测段必须整体作废。
session.appendReal(PencilStrokeSample(location: CGPoint(x: 52, y: 9), timestamp: 1.04))
expectEqual(session.predictedSamples.count, 0, "真实点到达后预测段必须清空")

// MARK: - 13. 取消后不得提交

var cancelled = PencilStrokeClassifier(configuration: classifierConfig)
stroke([CGPoint(x: 25, y: 9), CGPoint(x: 45, y: 9), CGPoint(x: 75, y: 9)], into: &cancelled)
expectEqual(cancelled.state, .highlighting, "取消前已经进入 highlighting")
cancelled.cancel(.touchCancelled)
let cancelledFinish = cancelled.finish()
if case .cancel(let reason) = cancelledFinish {
    expectEqual(reason, .touchCancelled, "touchesCancelled 之后 finish 只能返回 cancel")
} else {
    expect(false, "取消后不得 commit，实际 \(cancelledFinish)")
}

// 页面切换 / 进后台 / 排版变化同理。
for reason in [PencilStrokeCancelReason.pageChanged, .appBackgrounded,
               .layoutChanged, .contentsOpened, .systemSelectionActive] {
    var cancelled = PencilStrokeClassifier(configuration: classifierConfig)
    stroke([CGPoint(x: 25, y: 9), CGPoint(x: 45, y: 9)], into: &cancelled)
    cancelled.cancel(reason)
    let finish = cancelled.finish()
    if case .cancel = finish {
        expect(true, "\(reason.rawValue) 取消路径不提交")
    } else {
        expect(false, "\(reason.rawValue) 取消路径不得提交，实际 \(finish)")
    }
}

// MARK: - 14. 空轨迹 / 无文字命中

let noPoints = PencilTextHitTester.hitTest(trajectory: [], layout: single)
if case .failed(.emptyTrajectory) = noPoints {
    expect(true, "空轨迹拒绝")
} else {
    expect(false, "空轨迹必须拒绝，实际 \(noPoints)")
}

let offText = PencilTextHitTester.hitTest(
    trajectory: [CGPoint(x: 25, y: 300), CGPoint(x: 75, y: 300)],
    layout: single
)
if case .failed(.noTextHit) = offText {
    expect(true, "正文之外不命中")
} else {
    expect(false, "正文之外必须 noTextHit，实际 \(offText)")
}

// MARK: - 14b. averageLineHeight 跳过图片/附件行（P2-9）

let imageLineText = "abcd\u{FFFC}efgh"
let imageLineLayout = PencilTextLayout(text: imageLineText, lines: [
    PencilTextLine(lineRect: CGRect(x: 20, y: 0, width: 40, height: 18), glyphBoxes: [
        PencilGlyphBox(characterRange: NSRange(location: 0, length: 1), rect: CGRect(x: 20, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
        PencilGlyphBox(characterRange: NSRange(location: 1, length: 1), rect: CGRect(x: 30, y: 0, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    ]),
    PencilTextLine(lineRect: CGRect(x: 20, y: 20, width: 200, height: 240), glyphBoxes: [
        PencilGlyphBox(characterRange: NSRange(location: 2, length: 1), rect: CGRect(x: 20, y: 20, width: 200, height: 240), isPlaceholder: true, isLineBreak: false),
        PencilGlyphBox(characterRange: NSRange(location: 3, length: 1), rect: CGRect(x: 220, y: 30, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    ]),
    PencilTextLine(lineRect: CGRect(x: 20, y: 270, width: 40, height: 18), glyphBoxes: [
        PencilGlyphBox(characterRange: NSRange(location: 4, length: 1), rect: CGRect(x: 20, y: 270, width: 10, height: 18), isPlaceholder: false, isLineBreak: false),
    ]),
])
expectEqual(imageLineLayout.averageLineHeight, 18,
            "图片/附件行（240pt）必须整行排除，平均行高只取文本行 18pt")

let imageOnlyLayout = PencilTextLayout(text: "\u{FFFC}", lines: [
    PencilTextLine(lineRect: CGRect(x: 0, y: 0, width: 300, height: 300), glyphBoxes: [
        PencilGlyphBox(characterRange: NSRange(location: 0, length: 1), rect: CGRect(x: 0, y: 0, width: 300, height: 300), isPlaceholder: true, isLineBreak: false),
    ]),
])
expectEqual(imageOnlyLayout.averageLineHeight, 24,
            "整页只有图片行时退回默认 24pt，不能被 300pt 图片撑大")

// MARK: - 14c. 跨行白名单：U+00AD 软连字符可桥接；可见连字符仍拒绝（P2-2/3）

// text: "abcd\u{00AD}\nefgh"（0xAD 软连字符 + 换行构成跨行 gap）
let softHyphenText = "abcd\u{00AD}\nefgh"
let softHyphenLayout = makeLayout(text: softHyphenText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 6), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 6, count: 4), originX: 20, originY: 24),
])
// 轨迹覆盖第一行 a–d 后从 x=55 上行绕开软连字符框（x 60–70），再覆盖第二行 e–h。
let softHyphen = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 55, y: 9),
        CGPoint(x: 55, y: -10), CGPoint(x: 25, y: 33),
        CGPoint(x: 75, y: 33),
    ],
    layout: softHyphenLayout
)
expectEqual(rangeOfHits(softHyphen), NSRange(location: 0, length: 10),
            "跨行 gap 含 U+00AD 软连字符时必须桥接成连续 Range（0..<10）")

// 可见 ASCII 连字符不进白名单：gap 里只有 "-" 时仍要拒绝，避免吞掉「只有 - 的短行」。
let hardHyphenText = "abcd-\nefgh"
let hardHyphenLayout = makeLayout(text: hardHyphenText, lines: [
    LineSpec(ranges: unitRanges(start: 0, count: 6), originX: 20, originY: 0),
    LineSpec(ranges: unitRanges(start: 6, count: 4), originX: 20, originY: 24),
])
let hardHyphen = PencilTextHitTester.hitTest(
    trajectory: [
        CGPoint(x: 25, y: 9), CGPoint(x: 55, y: 9),
        CGPoint(x: 55, y: -10), CGPoint(x: 25, y: 33),
        CGPoint(x: 75, y: 33),
    ],
    layout: hardHyphenLayout
)
if case .failed(.disjointRuns(let gap)) = hardHyphen {
    expectEqual(gap, 2, "可见连字符不得桥接，gap=2 必须拒绝（实际 \(gap)）")
} else {
    expect(false, "可见连字符跨行 gap 必须 disjointRuns，实际 \(hardHyphen)")
}

// MARK: - 15. 预览脏区：按行矩形列表 diff（P1-3）

func rowRect(_ y: CGFloat, width: CGFloat) -> CGRect {
    CGRect(x: 20, y: y, width: width, height: 18)
}

let row1 = rowRect(0, width: 320)
let row2 = rowRect(24, width: 240)
let row3 = rowRect(48, width: 180)
let row4 = rowRect(72, width: 120)

expect(PencilPreviewInvalidation.dirtyRects(from: [], to: []).isEmpty,
       "没有预览时不应产生脏区")
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [], to: [row1]), [row1],
            "首次出现只失效新行")
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [row1, row2, row3]),
            [row2, row3],
            "跨行笔画扩展时只失效新增行，不失效未变的第一行")
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1, row2, row3],
                                                 to: [row1, row2, row3, row4]),
            [row4],
            "追加第 4 行时只失效第 4 行（不能退化为 1–4 行包围盒）")

let grownRow1 = CGRect(x: 20, y: 0, width: 360, height: 18)
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [grownRow1]),
            [grownRow1],
            "同一行变长时新矩形覆盖旧矩形，只需失效新矩形")

let shrunkRow1 = CGRect(x: 20, y: 0, width: 120, height: 18)
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [shrunkRow1]),
            [row1],
            "同一行变短时旧矩形覆盖新矩形，只需失效旧矩形")

expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1, row2], to: []),
            [row1, row2],
            "清空预览时所有旧行都失效")
expect(PencilPreviewInvalidation.dirtyRects(from: [row1, row2], to: [row2, row1]).isEmpty,
       "顺序变化但矩形集合相同：没有需要重绘的区域")
expectEqual(PencilPreviewInvalidation.dirtyRects(from: [row1], to: [row2]), [row1, row2],
            "换行（旧的移除 + 新的出现）：两行都要失效")

// MARK: - 汇总

print("Pencil checks: \(checks), failures: \(failures)")
if failures > 0 {
    exit(1)
}
