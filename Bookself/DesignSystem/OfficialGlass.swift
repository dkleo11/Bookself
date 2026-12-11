import SwiftUI

/// 官方玻璃圆钮：iOS 26+ 由系统渲染 Liquid Glass（`.glassEffect`），
/// iOS 17–18 回退到系统 `.ultraThinMaterial`（苹果 HIG 官方 material）。
/// 不叠加任何自建高光、渐变、描边或额外阴影。
struct OfficialGlassCircle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

/// 官方玻璃胶囊（浮动提示等）：iOS 26+ 系统 Liquid Glass，旧系统系统 material。
/// `interactive` 供可点击的胶囊按钮使用（系统按压形变），静态浮层保持默认关闭。
/// 不自建描边/高光/多层阴影。
struct OfficialGlassCapsule: ViewModifier {
    var interactive: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if interactive {
                content.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                content.glassEffect(.regular, in: Capsule())
            }
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

/// 带强调色 tint 的官方玻璃胶囊（主行动按钮）：
/// iOS 26+ 用 `.glassEffect(.regular.tint(tint).interactive(), in: Capsule())`，
/// iOS 17–18 回退到系统 `.regularMaterial` 叠强调色半透明着色（不做实心色块）。
/// 文字建议配 `.primary`：强调色（橙）偏亮，浅色下白字对比度不足。
struct OfficialGlassTintedCapsule: ViewModifier {
    let tint: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(tint).interactive(), in: Capsule())
        } else {
            content.background {
                ZStack {
                    Capsule().fill(.regularMaterial)
                    Capsule().fill(tint.opacity(0.30))
                }
            }
        }
    }
}

/// 官方玻璃圆角面板（脚注弹窗 / 自订主题卡片等）：
/// iOS 26+ 系统 Liquid Glass，旧系统系统 `.regularMaterial`，不再叠仿玻璃阴影。
struct OfficialGlassPanel: ViewModifier {
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

// MARK: - 命中区域

/// 玻璃控件的命中形状（与视觉形状一致）。
enum GlassHitShape {
    case capsule
    case circle
}

extension View {
    /// 声明「整块玻璃」都是命中区域。
    ///
    /// **必须写在 `.modifier(OfficialGlass…)` 之后。**
    /// iOS 26 的 `.glassEffect` 只把玻璃画在内容下层，effect 层不参与命中测试；
    /// 而命中区域默认由 label 自己的内容决定 —— `Text` 只命中字形框、`Image`
    /// 只命中符号框。于是胶囊/圆里除了文字图标以外的透明区域全是死区
    /// （「继续阅读」只有那四个字能点的根因）。`contentShape` 写在玻璃之后
    /// 描述的是「完成后的控件」，命中区才等于整块玻璃。
    ///
    /// 旧系统走 `.background(.regularMaterial, in:)` 时背景本身可命中，但同样
    /// 用这个修饰器统一声明，两条路径的手感才一致。
    @ViewBuilder
    func glassHitArea(_ shape: GlassHitShape) -> some View {
        switch shape {
        case .capsule:
            contentShape(Capsule())
        case .circle:
            contentShape(Circle())
        }
    }
}

/// 命中形状的纯几何实现，仅供单元测试守住「整块玻璃可点」这条不变量。
/// 语义与 `glassHitArea(_:)` 相同：胶囊/圆的内切形状，四角不算命中。
enum GlassHitGeometry {
    static func contains(_ point: CGPoint, in size: CGSize, shape: GlassHitShape) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        guard point.x >= 0, point.x <= size.width, point.y >= 0, point.y <= size.height else {
            return false
        }
        let radius: CGFloat
        let centerX: CGFloat
        let centerY: CGFloat

        switch shape {
        case .capsule:
            radius = min(size.width, size.height) / 2
            if size.width >= size.height {
                centerX = min(max(point.x, radius), size.width - radius)
                centerY = size.height / 2
            } else {
                centerX = size.width / 2
                centerY = min(max(point.y, radius), size.height - radius)
            }
        case .circle:
            radius = min(size.width, size.height) / 2
            centerX = size.width / 2
            centerY = size.height / 2
        }

        let dx = point.x - centerX
        let dy = point.y - centerY
        return (dx * dx + dy * dy).squareRoot() <= radius + 0.0001
    }
}
