import XCTest
import CoreGraphics
import SwiftUI
@testable import Bookself

/// 「整块玻璃胶囊 / 圆钮都是命中区」的纯几何回归。
///
/// 视图的命中测试本身没法在无模拟器环境里断言（`contentShape` 走的是 SwiftUI
/// 内部 hit-test 管线），所以这里守住可测的那一半：`GlassHitGeometry` 与
/// `View.glassHitArea(_:)` 用的是同一套形状语义 —— 胶囊/圆的内切形状。
/// 只要这个几何不退化，`glassHitArea` 声明出来的命中区就覆盖整块玻璃。
///
/// 对应的真实 bug：详情页「继续阅读」只有四个字能点，胶囊左右两侧与上下留白
/// 全是死区（label 只有 `Text`，命中区就是字形框）。
final class GlassHitAreaTests: XCTestCase {

    private func inside(_ x: CGFloat,
                        _ y: CGFloat,
                        _ width: CGFloat,
                        _ height: CGFloat,
                        _ shape: GlassHitShape) -> Bool {
        GlassHitGeometry.contains(CGPoint(x: x, y: y), in: CGSize(width: width, height: height), shape: shape)
    }

    // MARK: - 详情页主行动胶囊（300 × 50）

    /// 整块胶囊：中线左右两端、上下边缘都算命中，只有四个透明角不算。
    func testCapsuleCoversWholeVisiblePill() {
        let w: CGFloat = 300, h: CGFloat = 50
        XCTAssertTrue(inside(150, 25, w, h, .capsule), "正中必须命中")
        XCTAssertTrue(inside(6, 25, w, h, .capsule), "左端圆弧内必须命中（旧实现只有文字能点）")
        XCTAssertTrue(inside(294, 25, w, h, .capsule), "右端圆弧内必须命中")
        XCTAssertTrue(inside(150, 1.5, w, h, .capsule), "上边缘中线必须命中")
        XCTAssertTrue(inside(150, 48.5, w, h, .capsule), "下边缘中线必须命中")

        XCTAssertFalse(inside(1, 1, w, h, .capsule), "左上透明角不属于胶囊")
        XCTAssertFalse(inside(299, 1, w, h, .capsule), "右上透明角不属于胶囊")
        XCTAssertFalse(inside(1, 49, w, h, .capsule), "左下透明角不属于胶囊")
        XCTAssertFalse(inside(299, 49, w, h, .capsule), "右下透明角不属于胶囊")
    }

    /// 旧实现只命中文字：文字框（100 × 20）之外的点全落空。用这条把 bug 语义钉住。
    func testTextSizedHitBoxLeavesDeadZoneThatCapsuleFixes() {
        let w: CGFloat = 300, h: CGFloat = 50
        let textRect = CGRect(x: (w - 100) / 2, y: (h - 20) / 2, width: 100, height: 20)
        let deadPoint = CGPoint(x: 10, y: 25)

        XCTAssertFalse(textRect.contains(deadPoint), "文字框本身不覆盖胶囊左端")
        XCTAssertTrue(inside(deadPoint.x, deadPoint.y, w, h, .capsule), "补了 contentShape 后左端必须可点")
    }

    // MARK: - 次行动胶囊（300 × 46）

    func testCapsuleHeight46Edges() {
        let w: CGFloat = 300, h: CGFloat = 46
        XCTAssertTrue(inside(8, 23, w, h, .capsule))
        XCTAssertTrue(inside(292, 23, w, h, .capsule))
        XCTAssertTrue(inside(150, 0.5, w, h, .capsule))
        XCTAssertTrue(inside(150, 45.5, w, h, .capsule))
        XCTAssertFalse(inside(0.5, 0.5, w, h, .capsule))
    }

    /// 竖长胶囊（宽 < 高）也要在两端封圆，不能退化成矩形。
    func testVerticalCapsule() {
        XCTAssertTrue(inside(22, 4, 44, 120, .capsule))
        XCTAssertTrue(inside(22, 116, 44, 120, .capsule))
        XCTAssertFalse(inside(1, 1, 44, 120, .capsule))
    }

    // MARK: - 圆钮

    /// 44pt 圆：整圆可点，四角不可点（和 `.glassHitArea(.circle)` 一致）。
    func testCircleCoversWholeGlassCircle() {
        XCTAssertTrue(inside(22, 22, 44, 44, .circle))
        XCTAssertTrue(inside(22, 1, 44, 44, .circle), "上边缘必须命中")
        XCTAssertTrue(inside(1, 22, 44, 44, .circle), "左边缘必须命中")
        XCTAssertTrue(inside(43, 22, 44, 44, .circle))
        XCTAssertTrue(inside(22, 43, 44, 44, .circle))

        XCTAssertFalse(inside(1, 1, 44, 44, .circle), "圆外四角不属于圆钮")
        XCTAssertFalse(inside(43, 43, 44, 44, .circle))
    }

    /// 藏书 sheet 的 32pt 关闭圆钮。
    func testSmallCircle() {
        XCTAssertTrue(inside(16, 16, 32, 32, .circle))
        XCTAssertTrue(inside(16, 1, 32, 32, .circle))
        XCTAssertFalse(inside(1, 1, 32, 32, .circle))
    }

    // MARK: - 边界

    func testDegenerateAndOutOfBoundsPointsAreMisses() {
        XCTAssertFalse(inside(0, 0, 0, 0, .capsule), "零尺寸不命中")
        XCTAssertFalse(inside(0, 0, 100, 0, .circle), "零高度不命中")
        XCTAssertFalse(inside(-1, 25, 300, 50, .capsule), "胶囊外的点不命中")
        XCTAssertFalse(inside(150, 51, 300, 50, .capsule), "胶囊外的点不命中")
        XCTAssertFalse(inside(-1, 22, 44, 44, .circle), "圆外的点不命中")
    }
}
