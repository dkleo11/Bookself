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
