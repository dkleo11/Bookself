//
//  ApplePencilInput.swift
//  Bookself
//
//  Apple Pencil 输入适配层：一个只吃 Pencil 的 UIGestureRecognizer。
//
//  为什么不用 UITextView 的 touchesBegan/touchesMoved：
//   - UITextView 自身有选择/编辑手势，重写 touches 容易被它们 cancelTouchesInView；
//   - 独立 recognizer 可以精确设置 allowedTouchTypes = [.pencil]、
//     cancelsTouchesInView = false，手指的翻页 / 点按 / 长按选字完全不受影响。
//
//  生命周期（与 spec §4 对应）：
//   idle → (Pencil down 且起点在正文附近) candidate
//   candidate → (移动超过阈值) highlighting
//   highlighting → (Pencil ended) 交给 HitTester，命中则 commit
//   任意阶段收到 touchesCancelled / 进后台 / 翻页 / 排版变化 / 目录弹出 → cancelled
//
//  coalescedTouches 追加进真实轨迹；predictedTouches 只进 preview，绝不提交。
//  预览矩形交给 SelectableBodyTextView.draw(_:) 在正文下方绘制，不重建 UITextView。
//

import UIKit
import os

final class PencilHighlightGestureRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {

    private let logger = Logger(subsystem: "com.leo.bookself", category: "pencil")
    private var session = PencilStrokeSession()
    private var classifier = PencilStrokeClassifier()
    private var beganRecognizing = false
    private var strokeActivityActive = false
    private var layoutCache: (token: String, layout: PencilTextLayout)?
    private var lastPreviewRects: [CGRect] = []
    private var observers: [NSObjectProtocol] = []

    /// 当前排版版本（由 Coordinator 在 updateUIView 时设置）。变化即缓存失效；
    /// 若有半截笔迹，Coordinator 会先 cancel 再更新它。
    var layoutToken: String = "" {
        didSet {
            if layoutToken != oldValue { layoutCache = nil }
        }
    }

    /// 预览矩形变化（视图坐标）。空数组表示清空预览。
    var onPreviewChange: (([CGRect]) -> Void)?
    /// 命中并完成一笔：Range 是当前页文本的 UTF-16 Range。只在真实轨迹上计算。
    var onCommit: ((NSRange) -> Void)?
    /// Pencil 笔迹进行中通知父视图锁住翻页/切工具栏手势；结束/取消时解锁。
    var onStrokeActivityChange: ((Bool) -> Void)?

    /// 起点必须离正文多近才算候选（pt）。
    var startTextTolerance: CGFloat = 10
    /// 笔尖离开正文视图边界的容差（pt）。越过即取消，绝不跨页合并。
    var outOfBoundsTolerance: CGFloat = 12
    /// 系统选择已经出现（长按/拉杆）时不再抢注高亮。
    var selectionConflictCheck: (() -> Bool)?

    private(set) var isTrackingStroke = false

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        // 只接收 Pencil；手指 / 鼠标 / 触控板都不会让这个 recognizer 开始。
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.cancelStroke(.appResignedActive)
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.cancelStroke(.appBackgrounded)
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - 外部取消

    /// 翻页 / 目录弹出 / 字号变化 / 视图拆毁 / 进后台…… 统一入口。
    func cancelStroke(_ reason: PencilStrokeCancelReason) {
        guard isTrackingStroke else { return }
        classifier.cancel(reason)
        clearPreview()
        if beganRecognizing, state == .began || state == .changed {
            state = .cancelled
        }
        resetStroke()
        logger.debug("pencil stroke cancelled: \(reason.rawValue, privacy: .public)")
    }

    func invalidateLayout() {
        layoutCache = nil
    }

    // MARK: - 触控生命周期

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard state == .possible, !isTrackingStroke else { return }
        guard let touch = touches.first(where: { $0.type == .pencil }) else {
            // 理论上有 allowedTouchTypes 兜底；万一收到手指，直接失败，绝不影响原手势。
            state = .failed
            return
        }
        startStroke(with: touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard isTrackingStroke, let view else { return }
        guard let touch = touches.first(where: { $0.type == .pencil }) else { return }

        if let selectionConflictCheck, selectionConflictCheck() {
            cancelStroke(.systemSelectionActive)
            return
        }

        // coalescedTouches 是真实历史采样：必须全部进轨迹（快速划动才不漏字）。
        var newSamples: [PencilStrokeSample] = []
        let coalesced = event.coalescedTouches(for: touch) ?? [touch]
        for coalescedTouch in coalesced {
            let point = coalescedTouch.location(in: view)
            guard view.bounds.insetBy(dx: -outOfBoundsTolerance, dy: -outOfBoundsTolerance)
                .contains(point) else {
                cancelStroke(.outOfBounds)
                return
            }
            newSamples.append(PencilStrokeSample(
                location: point,
                timestamp: coalescedTouch.timestamp,
                force: coalescedTouch.force
            ))
        }
        // 主 touch 有时不在 coalesced 数组里：末尾补上，保证轨迹连续。
        if let last = newSamples.last, last.timestamp != touch.timestamp {
            let point = touch.location(in: view)
            guard view.bounds.insetBy(dx: -outOfBoundsTolerance, dy: -outOfBoundsTolerance)
                .contains(point) else {
                cancelStroke(.outOfBounds)
                return
            }
            newSamples.append(PencilStrokeSample(
                location: point,
                timestamp: touch.timestamp,
                force: touch.force
            ))
        }

        session.appendReal(newSamples)
        classifier.addRealSamples(newSamples)

        // predictedTouches 只用于实时预览：整体替换，真实点到达后自动作废。
        let predicted = (event.predictedTouches(for: touch) ?? []).map {
            PencilStrokeSample(
                location: $0.location(in: view),
                timestamp: $0.timestamp,
                force: $0.force
            )
        }
        session.replacePredicted(predicted)

        advanceRecognitionIfPossible()
        refreshPreview()
    }

    /// `touchesEnded` 的 ended-event 采样输入（纯值，便于回归测试；UITouch 无法在单测里合成）。
    struct PencilEndSampleInput {
        let point: CGPoint
        let timestamp: TimeInterval
        let force: CGFloat
    }

    /// 组装抬笔时的真实采样：coalescedTouches（历史采样，可能包含最后一组快速移动）
    /// 全量在前，主 touch 终点在后。主 touch 的 timestamp 已出现在 coalesced 末尾时
    /// 不重复追加。返回的数组直接喂 `session.appendReal` / `classifier.addRealSamples`。
    static func assembleEndedSamples(
        coalesced: [PencilEndSampleInput],
        main: PencilEndSampleInput?
    ) -> [PencilStrokeSample] {
        var samples = coalesced.map {
            PencilStrokeSample(location: $0.point, timestamp: $0.timestamp, force: $0.force)
        }
        if let main, samples.last?.timestamp != main.timestamp {
            samples.append(PencilStrokeSample(
                location: main.point, timestamp: main.timestamp, force: main.force
            ))
        }
        return samples
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard isTrackingStroke, let view else {
            if state == .possible { state = .failed }
            return
        }
        guard let touch = touches.first(where: { $0.type == .pencil }) else {
            cancelStroke(.touchCancelled)
            return
        }

        if selectionConflictCheck?() == true {
            // 抬笔瞬间系统选择已经接管：不提交，交还原有选字链路。
            cancelStroke(.systemSelectionActive)
            if state == .possible { state = .failed }
            return
        }

        // 终点也是真实采样：先吸收 ended event 的 coalescedTouches（最后一组快速
        // 移动的采样常常只出现在这里，漏掉会让终点前一小段不参与命中），再补主
        // touch 终点。预测段一律丢弃，绝不参与最终命中。
        var coalescedInputs: [PencilEndSampleInput] = []
        for coalescedTouch in (event.coalescedTouches(for: touch) ?? []) {
            let point = coalescedTouch.location(in: view)
            guard view.bounds.insetBy(dx: -outOfBoundsTolerance, dy: -outOfBoundsTolerance)
                .contains(point) else {
                cancelStroke(.outOfBounds)
                return
            }
            coalescedInputs.append(PencilEndSampleInput(
                point: point,
                timestamp: coalescedTouch.timestamp,
                force: coalescedTouch.force
            ))
        }
        let endPoint = touch.location(in: view)
        guard view.bounds.insetBy(dx: -outOfBoundsTolerance, dy: -outOfBoundsTolerance)
            .contains(endPoint) else {
            cancelStroke(.outOfBounds)
            return
        }
        let endSamples = Self.assembleEndedSamples(
            coalesced: coalescedInputs,
            main: PencilEndSampleInput(
                point: endPoint,
                timestamp: touch.timestamp,
                force: touch.force
            )
        )
        if !endSamples.isEmpty {
            session.appendReal(endSamples)
            classifier.addRealSamples(endSamples)
        }
        session.discardPredicted()

        let finish = classifier.finish()
        var committed = false
        if case .commit = finish {
            committed = commitIfPossible()
        }
        clearPreview()

        if beganRecognizing {
            state = .ended
        } else {
            state = .failed
        }
        if committed {
            logger.debug("pencil highlight committed")
        } else {
            logger.debug("pencil stroke finished without commit")
        }
        resetStroke()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        cancelStroke(.touchCancelled)
        if state == .possible { state = .failed }
    }

    override func reset() {
        super.reset()
        if isTrackingStroke {
            classifier.cancel(.recognizerReset)
            clearPreview()
            resetStroke()
        }
    }

    // MARK: - 状态机推进

    private func startStroke(with touch: UITouch) {
        guard let view else {
            state = .failed
            return
        }
        let layout = currentLayout()
        guard !layout.lines.isEmpty else {
            state = .failed
            return
        }
        let point = touch.location(in: view)
        guard view.bounds.insetBy(dx: -2, dy: -2).contains(point),
              layout.distanceToText(from: point) <= startTextTolerance,
              layout.placeholderRect(containing: point) == nil,
              selectionConflictCheck?() != true else {
            // 起点在页边距 / 图片 / 页外：不是高亮手势，交还原有交互。
            state = .failed
            return
        }

        var configuration = PencilStrokeClassifier.Configuration()
        configuration.lineHeight = layout.averageLineHeight
        classifier = PencilStrokeClassifier(configuration: configuration)
        classifier.begin(at: point, timestamp: touch.timestamp)

        session.begin()
        session.appendReal(PencilStrokeSample(
            location: point,
            timestamp: touch.timestamp,
            force: touch.force
        ))

        beganRecognizing = false
        isTrackingStroke = true
        setStrokeActivity(true)
        logger.debug("pencil stroke candidate at \(point.x, privacy: .public),\(point.y, privacy: .public)")
    }

    private func advanceRecognitionIfPossible() {
        guard isTrackingStroke else { return }
        guard classifier.state == .highlighting else { return }
        if !beganRecognizing {
            beganRecognizing = true
            state = .began
        } else if state == .began || state == .changed {
            state = .changed
        }
    }

    private func commitIfPossible() -> Bool {
        guard let layout = layoutCache?.layout else { return false }
        // 只提交 classifier 实际采用的真实轨迹（它已过滤异常跳点，且从不接收预测采样）。
        let trajectory = classifier.samples.map(\.location)
        switch PencilTextHitTester.hitTest(trajectory: trajectory, layout: layout) {
        case .hit(let result):
            guard result.range.length > 0 else {
                classifier.reject(.noTextHit)
                return false
            }
            classifier.markCompleted()
            onCommit?(result.range)
            return true
        case .failed(let failure):
            switch failure {
            case .disjointRuns:
                classifier.reject(.jumpedLines)
            default:
                classifier.reject(.noTextHit)
            }
            logger.debug("pencil hit test rejected: \(String(describing: failure), privacy: .public)")
            return false
        }
    }

    private func refreshPreview() {
        guard isTrackingStroke, classifier.state == .highlighting else { return }
        guard let layout = layoutCache?.layout else { return }
        // 真实轨迹取 classifier 的采样（已过滤异常点）；预测段单独拼在后面，仅供预览。
        let trajectory = classifier.samples.map(\.location)
            + session.predictedSamples.map(\.location)
        switch PencilTextHitTester.hitTest(trajectory: trajectory, layout: layout) {
        case .hit(let result):
            setPreviewRects(result.segments.map(\.rect))
        case .failed:
            setPreviewRects([])
        }
    }

    private func setPreviewRects(_ rects: [CGRect]) {
        guard rects != lastPreviewRects else { return }
        lastPreviewRects = rects
        onPreviewChange?(rects)
    }

    private func clearPreview() {
        guard !lastPreviewRects.isEmpty else { return }
        lastPreviewRects = []
        onPreviewChange?([])
    }

    private func resetStroke() {
        isTrackingStroke = false
        beganRecognizing = false
        setStrokeActivity(false)
        session.begin()
        classifier.reset()
    }

    private func setStrokeActivity(_ active: Bool) {
        guard strokeActivityActive != active else { return }
        strokeActivityActive = active
        onStrokeActivityChange?(active)
    }

    private func currentLayout() -> PencilTextLayout {
        if let layoutCache, layoutCache.token == layoutToken {
            return layoutCache.layout
        }
        guard let textView = view as? UITextView else {
            return PencilTextLayout(text: "", lines: [])
        }
        let layout = PencilTextLayout.make(in: textView)
        layoutCache = (layoutToken, layout)
        return layout
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        touch.type == .pencil
    }

    /// 只对自己的关系放开并行：Pencil 高亮不阻塞 UITextView 的选择/链接手势，
    /// 同时也不会被它们顶掉（我们从不修改 selectedRange）。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === self || otherGestureRecognizer === self
    }
}
