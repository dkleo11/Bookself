//
//  PencilPreviewInvalidation.swift
//  Bookself
//
//  Pencil 实时预览的脏区计算（纯 CoreGraphics，可独立编译回归）。
//
//  预览矩形来自 `PencilTextHitTester` 的每行分段（`PencilHighlightSegment.rect`），
//  因此这里按「行矩形列表」做 diff：只有新增/移除/变化的行矩形才需要失效，
//  未变化的行保持干净。不能用 old∪new 的包围盒——一笔跨越多行时，包围盒会把
//  起点到终点的整页区域标脏，每批 coalescedTouches 都把整页文本重绘一遍。
//

import Foundation
import CoreGraphics

enum PencilPreviewInvalidation {
    /// 几何相等容差（pt）。同一行、同一 Range 重复排版产生的亚像素差异
    /// 不应该触发整行重绘。
    static let tolerance: CGFloat = 0.5

    /// 返回需要重绘的矩形集合（视图坐标）。顺序按（minY, minX）稳定排序，
    /// 便于测试断言；调用方逐个 `setNeedsDisplay(_:)`。
    static func dirtyRects(from oldRects: [CGRect], to newRects: [CGRect]) -> [CGRect] {
        let old = sanitize(oldRects)
        let new = sanitize(newRects)

        var matchedOld = Array(repeating: false, count: old.count)
        var matchedNew = Array(repeating: false, count: new.count)
        for (oldIndex, oldRect) in old.enumerated() {
            for (newIndex, newRect) in new.enumerated() where !matchedNew[newIndex] {
                if approximatelyEqual(oldRect, newRect) {
                    matchedOld[oldIndex] = true
                    matchedNew[newIndex] = true
                    break
                }
            }
        }

        var removed = old.enumerated().filter { !matchedOld[$0.offset] }.map(\.element)
        var added = new.enumerated().filter { !matchedNew[$0.offset] }.map(\.element)

        // 同一行「变大」时新矩形完整覆盖旧矩形，只失效新矩形即可；缩小则只失效
        // 旧矩形。这样笔画在同一行内延伸只重绘一次，而不是新旧各来一遍。
        removed.removeAll { oldRect in
            added.contains { newRect in covers(newRect, oldRect) }
        }
        added.removeAll { newRect in
            removed.contains { oldRect in covers(oldRect, newRect) }
        }

        return (removed + added).sorted { lhs, rhs in
            if abs(lhs.minY - rhs.minY) > tolerance { return lhs.minY < rhs.minY }
            return lhs.minX < rhs.minX
        }
    }

    private static func sanitize(_ rects: [CGRect]) -> [CGRect] {
        rects.filter {
            !$0.isNull && !$0.isEmpty
                && $0.width.isFinite && $0.height.isFinite
                && $0.minX.isFinite && $0.minY.isFinite
        }
    }

    private static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    private static func covers(_ outer: CGRect, _ inner: CGRect) -> Bool {
        outer.insetBy(dx: -tolerance, dy: -tolerance).contains(inner)
    }
}
