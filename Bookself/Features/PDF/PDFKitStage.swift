import PDFKit
import SwiftUI
import UIKit

/// PDFView 的 SwiftUI 容器。所有 PDFKit 配置（模式 / 缩放 / 叠层 provider /
/// 手势）都在 `PDFReaderController` 里，这里只负责把实例挂进视图层级。
///
/// 观感对齐「预览」：底色透明，露出 SwiftUI 侧的系统分组背景；
/// 页影与页间距交给 PDFKit（`pageShadowsEnabled` / `pageBreakMargins`），
/// 不自建渐变或装饰层。
struct PDFKitStage: UIViewRepresentable {
    @ObservedObject var controller: PDFReaderController

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.autoScales = true
        view.pageShadowsEnabled = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        controller.configure(view)
    }

    static func dismantleUIView(_ view: PDFView, coordinator: ()) {
        // PDFKit 的 overlay provider 是 weak；视图销毁时把它摘掉，
        // 避免残留的页面叠层继续引用控制器。
        view.pageOverlayViewProvider = nil
    }
}
