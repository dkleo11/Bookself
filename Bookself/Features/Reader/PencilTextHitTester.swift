//
//  PencilTextHitTester.swift
//  Bookself
//
//  Apple Pencil 划线的「逐行、逐字符」文字命中器。
//
//  输入是当前页的排版快照（NSLayoutManager 的 lineFragment + 每个 UTF-16
//  单元的 glyph boundingRect）和一条视图坐标轨迹；输出页内 UTF-16 Range +
//  每行高亮矩形。纯逻辑部分不依赖 UIKit，UIKit 桥（make(in:)）用
//  #if canImport(UIKit) 包住，方便 ReaderLogicVerify/run_pencil.sh 在 macOS
//  上直接编译同一份生产代码。
//
//  关键约定：
//   - 返回的 Range 是「当前页文本」里的 UTF-16 Range，交给 ReaderView 现有
//     ReaderLocator（page.chapterStartOffset + range.location）换算 `ep:` 定位串；
//   - U+FFFC 图片/图标附件占位不参与命中，不会被当作文字；
//   - 轨迹的真实线段参与命中（不是只看采样点），因此稀疏采样也能盖住中间的字；
//   - 命中区间之间出现大的字符断层（跳行）时拒绝整笔，不把跳过的整行吞进高亮。
//

import Foundation
import CoreGraphics

// MARK: - 排版快照

struct PencilGlyphBox: Equatable {
    /// 该 box 覆盖的 UTF-16 Range。通常 length == 1；连字/组合字符可能聚合。
    let characterRange: NSRange
    /// 视图坐标（含 textContainerInset / lineFragmentPadding）。
    let rect: CGRect
    /// U+FFFC 图片或图标附件占位：不命中、不可选。
    let isPlaceholder: Bool
    /// 换行 / 段落分隔符：不命中，但可作为合并桥梁。
    let isLineBreak: Bool
}

struct PencilTextLine: Equatable {
    /// 行片段实际使用区域（视图坐标）。
    let lineRect: CGRect
    let glyphBoxes: [PencilGlyphBox]

    var lineHeight: CGFloat { max(lineRect.height, 1) }
}

struct PencilTextLayout: Equatable {
    let text: String
    let lines: [PencilTextLine]

    var textLength: Int { (text as NSString).length }

    /// 只按纯文本行计算平均行高。
    ///
    /// 图片/附件占位会撑高所在行片段（一页大图能把 lineHeight 拉到几百 pt），
    /// 而分类器的 scribble/check/阈值都按这个行高缩放，行高被放大后画圈/打勾
    /// 可能不再被拒绝。因此任何含 `isPlaceholder` 的行整行排除；只剩文本行参与
    /// 平均。整页没有文本行时退回默认值，交给调用方按 24pt 判定。
    var averageLineHeight: CGFloat {
        let textLines = lines.filter { line in
            guard !line.glyphBoxes.contains(where: \.isPlaceholder) else { return false }
            return line.glyphBoxes.contains { !$0.isPlaceholder && !$0.isLineBreak }
        }
        let heights = textLines.map(\.lineHeight).filter { $0 > 1 }
        guard !heights.isEmpty else { return 24 }
        return heights.reduce(0, +) / CGFloat(heights.count)
    }

    /// 点到最近一行文字带的最小距离。用于「起点必须落在正文附近」的判定。
    func distanceToText(from point: CGPoint) -> CGFloat {
        guard !lines.isEmpty else { return .greatestFiniteMagnitude }
        var best = CGFloat.greatestFiniteMagnitude
        for line in lines {
            let dx = max(max(line.lineRect.minX - point.x, 0), point.x - line.lineRect.maxX)
            let dy = max(max(line.lineRect.minY - point.y, 0), point.y - line.lineRect.maxY)
            best = min(best, hypot(dx, dy))
        }
        return best
    }

    /// 点落在某个 U+FFFC 附件的绘制矩形内（含 2pt 容差）时返回该矩形。
    func placeholderRect(containing point: CGPoint) -> CGRect? {
        for line in lines {
            for box in line.glyphBoxes where box.isPlaceholder {
                if box.rect.insetBy(dx: -2, dy: -2).contains(point) { return box.rect }
            }
        }
        return nil
    }

    /// gap 是否只由空白/换行/软连字符组成（用于允许「自然换行」跨行合并，
    /// 但不吞跳行）。
    func isWhitespaceGap(from start: Int, to end: Int) -> Bool {
        guard start >= 0, end >= start else { return false }
        let nsText = text as NSString
        guard end <= nsText.length else { return false }
        for index in start..<end {
            if !Self.isBridgeWhitespace(nsText.character(at: index)) { return false }
        }
        return true
    }

    /// 跨行合并白名单：空白 + 换行 + U+00AD 软连字符。
    ///
    /// U+00AD（soft hyphen）是 TextKit 自动断字（hyphenation）插入的不可见字符；
    /// 它出现在「行末断字」的 gap 里，必须当作可桥接，否则跨行划一个被断字的
    /// 单词会被误判成 disjointRuns。ASCII `-` / U+2010 等可见连字符**不**加入
    /// 白名单：它们可能构成「只有一个 `-` 的独立短行」，吞掉会破坏 P1-5 的
    /// 短行拒判。
    static func isBridgeWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0xAD, 0x1680,
             0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }
}

// MARK: - 配置与结果

struct PencilTextHitConfiguration: Equatable {
    /// 字符矩形水平/垂直扩张量（pt）：容差受行高约束，避免同时选到上下两行。
    var glyphToleranceX: CGFloat = 2.0
    var glyphToleranceY: CGFloat = 1.5
    /// 行片段参与命中的垂直余量（起点落在行框上下方一点点也能开始）。
    var lineTolerance: CGFloat = 6.0
    /// 同一行内允许的最大 UTF-16 断层（稀疏采样漏掉 1–2 个字符）；跨行不适用。
    /// 跨行合并只接受全空白 gap（见 `maxWhitespaceGapCharacters`）。
    var maxGapCharacters: Int = 3
    /// 断层只含空白/换行时允许的更大跨度（段落间距）。
    var maxWhitespaceGapCharacters: Int = 8
    /// 至少命中的 UTF-16 字符数（1 个 CJK 字也算有效高亮）。
    var minHitCharacters: Int = 1
}

struct PencilHighlightSegment: Equatable {
    /// 该段在本页文本里的 UTF-16 Range。
    let range: NSRange
    /// 预览绘制矩形（视图坐标）。
    let rect: CGRect
    let lineIndex: Int
}

struct PencilTextHitResult: Equatable {
    let range: NSRange
    let segments: [PencilHighlightSegment]
    /// 覆盖到的行数（调试/测试用）。
    let lineCount: Int
}

enum PencilTextHitFailure: Equatable {
    case emptyTrajectory
    case emptyLayout
    case noTextHit
    case tooFewCharacters
    case disjointRuns(gap: Int)
}

enum PencilTextHitOutcome: Equatable {
    case hit(PencilTextHitResult)
    case failed(PencilTextHitFailure)
}

// MARK: - 命中器

enum PencilTextHitTester {

    /// 当前页轨迹 → 文字 Range。算法：
    /// 1. 只用真实线段（相邻采样点连线）测试每个字符矩形，避免「首末点取范围」；
    /// 2. 同一行内相邻命中字符合并；跨行只在 gap 全为空白/换行时合并；
    /// 3. 合并后若仍有多段（明显跳行/跳过整段文字）→ 拒绝，绝不把中间吞进来。
    static func hitTest(
        trajectory: [CGPoint],
        layout: PencilTextLayout,
        configuration: PencilTextHitConfiguration = PencilTextHitConfiguration()
    ) -> PencilTextHitOutcome {
        guard !trajectory.isEmpty else { return .failed(.emptyTrajectory) }
        guard !layout.lines.isEmpty, layout.textLength > 0 else { return .failed(.emptyLayout) }

        let bbox = bounds(of: trajectory).insetBy(
            dx: -max(configuration.glyphToleranceX, configuration.lineTolerance),
            dy: -max(configuration.glyphToleranceY, configuration.lineTolerance)
        )

        var hits: [(lineIndex: Int, box: PencilGlyphBox)] = []
        for (lineIndex, line) in layout.lines.enumerated() {
            let band = line.lineRect.insetBy(
                dx: -configuration.lineTolerance,
                dy: -configuration.lineTolerance
            )
            guard band.intersects(bbox) else { continue }

            for box in line.glyphBoxes {
                guard !box.isPlaceholder, !box.isLineBreak else { continue }
                let rect = box.rect
                guard rect.width > 0.5 || rect.height > 0.5 else { continue }
                let expanded = rect.insetBy(
                    dx: -configuration.glyphToleranceX,
                    dy: -configuration.glyphToleranceY
                )
                guard expanded.intersects(bbox) else { continue }
                if trajectoryIntersects(expanded, trajectory: trajectory) {
                    hits.append((lineIndex, box))
                }
            }
        }

        guard !hits.isEmpty else { return .failed(.noTextHit) }
        hits.sort { lhs, rhs in
            if lhs.box.characterRange.location == rhs.box.characterRange.location {
                return lhs.box.characterRange.length < rhs.box.characterRange.length
            }
            return lhs.box.characterRange.location < rhs.box.characterRange.location
        }

        // 合并全局命中区间；间隙超过阈值说明轨迹跳过了文字。
        //
        // 关键：合并判据必须按行区分（P1-5）。
        //  - 同一行内 gap ≤ maxGapCharacters：稀疏采样漏掉的字，允许桥接；
        //  - 跨行（或换到下一行片段）只允许 gap 全为空白/换行（自然折行、空行），
        //    长度仍受 maxWhitespaceGapCharacters 限制；
        //  - 其余跨行 gap 一律拒绝，绝不把「跳过的整行」吞进高亮——包括中间
        //    只有 1 个字符的超短行（gap 恰好 3 也不能吞）。
        var runs: [(start: Int, end: Int, lastLine: Int)] = []
        var widestRejectedGap = 0
        for hit in hits {
            let range = hit.box.characterRange
            guard range.length > 0 else { continue }
            let start = range.location
            let end = NSMaxRange(range)

            if var last = runs.last {
                let gap = start - last.end
                if gap <= 0 {
                    last.end = max(last.end, end)
                    last.lastLine = hit.lineIndex
                    runs[runs.count - 1] = last
                    continue
                }
                let sameLine = hit.lineIndex == last.lastLine
                let bridgeable = (sameLine && gap <= configuration.maxGapCharacters)
                    || (gap <= configuration.maxWhitespaceGapCharacters
                        && layout.isWhitespaceGap(from: last.end, to: start))
                if bridgeable {
                    last.end = max(last.end, end)
                    last.lastLine = hit.lineIndex
                    runs[runs.count - 1] = last
                    continue
                }
                widestRejectedGap = max(widestRejectedGap, gap)
            }
            runs.append((start, end, hit.lineIndex))
        }

        guard runs.count == 1, let run = runs.first else {
            return .failed(.disjointRuns(gap: widestRejectedGap))
        }

        // 扩展到完整 grapheme cluster：组合附加符号 / emoji ZWJ 序列不能被切半。
        // （只影响最终 Range；预览矩形仍按实际命中的字形段绘制。）
        let nsText = layout.text as NSString
        var clusterStart = run.start
        var clusterEnd = run.end
        if clusterStart >= 0, clusterStart < nsText.length {
            clusterStart = nsText.rangeOfComposedCharacterSequence(at: clusterStart).location
        }
        if clusterEnd > clusterStart, clusterEnd <= nsText.length {
            let lastCluster = nsText.rangeOfComposedCharacterSequence(at: clusterEnd - 1)
            clusterEnd = max(clusterEnd, NSMaxRange(lastCluster))
        }
        let clusterRange = NSRange(location: clusterStart, length: clusterEnd - clusterStart)

        guard clusterRange.length >= configuration.minHitCharacters else {
            return .failed(.tooFewCharacters)
        }

        let segments = makeSegments(
            hitBoxes: hits.map(\.box),
            within: clusterRange,
            lineIndices: hits.map(\.lineIndex),
            configuration: configuration,
            layout: layout
        )

        return .hit(PencilTextHitResult(
            range: clusterRange,
            segments: segments,
            lineCount: max(1, Set(segments.map(\.lineIndex)).count)
        ))
    }

    // MARK: 每行分段（预览矩形）

    private static func makeSegments(
        hitBoxes: [PencilGlyphBox],
        within run: NSRange,
        lineIndices: [Int],
        configuration: PencilTextHitConfiguration,
        layout: PencilTextLayout
    ) -> [PencilHighlightSegment] {
        struct Entry {
            let lineIndex: Int
            let box: PencilGlyphBox
        }

        var entries: [Entry] = []
        for (index, box) in hitBoxes.enumerated() {
            let range = box.characterRange
            guard range.location >= run.location, NSMaxRange(range) <= NSMaxRange(run) else { continue }
            entries.append(Entry(lineIndex: lineIndices[index], box: box))
        }
        entries.sort {
            if $0.box.characterRange.location == $1.box.characterRange.location {
                return $0.lineIndex < $1.lineIndex
            }
            return $0.box.characterRange.location < $1.box.characterRange.location
        }

        var segments: [PencilHighlightSegment] = []
        var currentLine: Int?
        var currentStart = 0
        var currentEnd = 0
        var currentRect = CGRect.null

        func flush() {
            guard currentLine != nil, currentEnd > currentStart, !currentRect.isNull else { return }
            let rect = currentRect.insetBy(dx: 0, dy: 0)
            segments.append(PencilHighlightSegment(
                range: NSRange(location: currentStart, length: currentEnd - currentStart),
                rect: rect,
                lineIndex: currentLine ?? 0
            ))
        }

        for entry in entries {
            let range = entry.box.characterRange
            let start = range.location
            let end = NSMaxRange(range)

            if currentLine == entry.lineIndex {
                let gap = start - currentEnd
                let bridgeable = gap <= configuration.maxGapCharacters
                    || (gap <= configuration.maxWhitespaceGapCharacters
                        && layout.isWhitespaceGap(from: currentEnd, to: start))
                if bridgeable {
                    currentEnd = max(currentEnd, end)
                    currentRect = currentRect.union(entry.box.rect)
                    continue
                }
            }
            flush()
            currentLine = entry.lineIndex
            currentStart = start
            currentEnd = end
            currentRect = entry.box.rect
        }
        flush()
        return segments
    }

    // MARK: 几何

    private static func bounds(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func trajectoryIntersects(_ rect: CGRect, trajectory: [CGPoint]) -> Bool {
        guard let first = trajectory.first else { return false }
        if trajectory.count == 1 {
            return rect.contains(first)
        }
        var previous = first
        for point in trajectory.dropFirst() {
            let segmentBox = CGRect(
                x: min(previous.x, point.x),
                y: min(previous.y, point.y),
                width: abs(point.x - previous.x),
                height: abs(point.y - previous.y)
            )
            if segmentBox.intersects(rect),
               segmentIntersectsRect(previous, point, rect: rect) {
                return true
            }
            previous = point
        }
        return false
    }

    /// Liang–Barsky 线段裁剪：判断线段与矩形是否有交点。
    private static func segmentIntersectsRect(_ a: CGPoint, _ b: CGPoint, rect: CGRect) -> Bool {
        if rect.contains(a) || rect.contains(b) { return true }
        let dx = b.x - a.x
        let dy = b.y - a.y
        var t0: CGFloat = 0
        var t1: CGFloat = 1

        let p: [CGFloat] = [-dx, dx, -dy, dy]
        let q: [CGFloat] = [a.x - rect.minX, rect.maxX - a.x, a.y - rect.minY, rect.maxY - a.y]

        for index in 0..<4 {
            if p[index] == 0 {
                if q[index] < 0 { return false }
            } else {
                let ratio = q[index] / p[index]
                if p[index] < 0 {
                    if ratio > t1 { return false }
                    if ratio > t0 { t0 = ratio }
                } else {
                    if ratio < t0 { return false }
                    if ratio < t1 { t1 = ratio }
                }
            }
        }
        return true
    }
}

// MARK: - TextKit 桥（iOS 专用）

#if canImport(UIKit)
import UIKit

extension PencilTextLayout {
    /// 把当前 UITextView 的 TextKit 1 排版读成快照。只读，不改 attributedText、
    /// 不触发整文档重排（只是 ensureLayout 当前 textContainer）。
    static func make(in textView: UITextView) -> PencilTextLayout {
        let text = textView.text ?? ""
        let nsText = text as NSString
        guard nsText.length > 0 else {
            return PencilTextLayout(text: text, lines: [])
        }

        let manager = textView.layoutManager
        let container = textView.textContainer
        if manager.numberOfGlyphs == 0 {
            manager.ensureLayout(for: container)
        }
        guard manager.numberOfGlyphs > 0 else {
            return PencilTextLayout(text: text, lines: [])
        }

        let inset = textView.textContainerInset
        // `boundingRect(forGlyphRange:in:)` / `usedRect` 返回的是 **container 坐标**，
        // 行首已经包含 lineFragmentPadding；这里只需要叠加 textContainerInset。
        // 旧实现再加一次 lineFragmentPadding，会让所有字符框整体右移 5pt（P1-4 实测定点）。
        let origin = CGPoint(x: inset.left, y: inset.top)
        let attributed = textView.attributedText

        var lines: [PencilTextLine] = []
        let glyphRange = NSRange(location: 0, length: manager.numberOfGlyphs)
        manager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, lineGlyphRange, _ in
            let charRange = manager.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
            guard charRange.length > 0 else { return }
            var boxes: [PencilGlyphBox] = []
            boxes.reserveCapacity(charRange.length)

            var index = charRange.location
            let end = min(NSMaxRange(charRange), nsText.length)
            while index < end {
                let unit = nsText.character(at: index)
                let isPlaceholder = unit == 0xFFFC
                    || (attributed?.attribute(.attachment, at: index, effectiveRange: nil) != nil)
                let isLineBreak = unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029

                var rect = CGRect.zero
                if !isLineBreak {
                    let glyphs = manager.glyphRange(
                        forCharacterRange: NSRange(location: index, length: 1),
                        actualCharacterRange: nil
                    )
                    if glyphs.length > 0 {
                        rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
                    }
                }

                boxes.append(PencilGlyphBox(
                    characterRange: NSRange(location: index, length: 1),
                    rect: rect.offsetBy(dx: origin.x, dy: origin.y),
                    isPlaceholder: isPlaceholder,
                    isLineBreak: isLineBreak
                ))
                index += 1
            }

            lines.append(PencilTextLine(
                lineRect: usedRect.offsetBy(dx: origin.x, dy: origin.y),
                glyphBoxes: boxes
            ))
        }

        return PencilTextLayout(text: text, lines: lines)
    }
}
#endif
