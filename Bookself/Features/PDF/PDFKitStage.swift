import PDFKit
import SwiftUI
import UIKit

/// PDFView 子类。PDFKit 在缩放、换页、切换单页 / 连续模式时会重建内部的
/// 滚动视图与手势识别器；控制器需要一个「布局完成」的回调，把自由划线 /
/// 橡皮模式下的内部 pan 抑制重新压回去，否则下一次单指拖动会变回翻页 /
/// 滚动，表现就是「手划有时画不出来」。
final class BookselfPDFView: PDFView {
    /// 由控制器在 attach 时设置；布局回调在主线程触发。
    var onLayoutSubviews: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayoutSubviews?()
    }
}

/// PDFView 的 SwiftUI 容器。所有 PDFKit 配置（模式 / 缩放 / 叠层 provider /
/// 手势）都在 `PDFReaderController` 里，这里只负责把实例挂进视图层级。
///
/// 观感对齐「预览」：底色透明，露出 SwiftUI 侧的系统分组背景；
/// 页影与页间距交给 PDFKit（`pageShadowsEnabled` / `pageBreakMargins`），
/// 不自建渐变或装饰层。
struct PDFKitStage: UIViewRepresentable {
    @ObservedObject var controller: PDFReaderController

    func makeUIView(context: Context) -> BookselfPDFView {
        let view = BookselfPDFView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.autoScales = true
        view.pageShadowsEnabled = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        return view
    }

    func updateUIView(_ view: BookselfPDFView, context: Context) {
        controller.configure(view)
    }

    static func dismantleUIView(_ view: BookselfPDFView, coordinator: ()) {
        // PDFKit 的 overlay provider 是 weak；视图销毁时把它摘掉，
        // 避免残留的页面叠层继续引用控制器。
        view.onLayoutSubviews = nil
        view.pageOverlayViewProvider = nil
    }
}
