//
//  PencilStrokeClassifier.swift
//  Bookself
//
//  Apple Pencil「划线转文字高亮」的纯逻辑状态机与轨迹分类器。
//
//  这一文件不依赖 UIKit，也不碰任何文档/视图状态：只吃「真实采样点」，
//  输出 candidate → highlighting → committing / cancelled / rejected 的判定。
//  命中文字由 PencilTextHitTester 单独负责，两者都可以用合成轨迹单测
//  （ReaderLogicVerify/run_pencil.sh）。
//
//  规则来源见 /Users/leo/Desktop/apple_pencil_text_highlight_agent_spec.md §4–§5：
//   - 不允许只看首末点；
//   - 预测采样（predictedTouches）绝不进入真实轨迹或最终提交；
//   - 画圈 / 打勾 / 涂鸦按几何特征拒绝，宁可不出标注也不误标。
//

import Foundation
import CoreGraphics

// MARK: - 采样

/// 一个真实笔尖采样。`isPredicted` 只用于调试标注，正常流程中真实/预测
/// 分别由 `PencilStrokeSession` 分开存放，不混进 classifier。
struct PencilStrokeSample: Equatable {
    var location: CGPoint
    var timestamp: TimeInterval
    var force: CGFloat

    init(location: CGPoint, timestamp: TimeInterval, force: CGFloat = 0) {
        self.location = location
        self.timestamp = timestamp
        self.force = force
    }
}

/// 一笔的输入缓冲：真实采样是唯一可信来源，预测采样只供预览。
/// 真实点一到，之前的预测段整体作废（spec §3.2 / §5）。
struct PencilStrokeSession: Equatable {
    private(set) var realSamples: [PencilStrokeSample] = []
    private(set) var predictedSamples: [PencilStrokeSample] = []

    mutating func begin() {
        realSamples = []
        predictedSamples = []
    }

    /// 追加真实采样（coalescedTouches 解包后的序列）。
    mutating func appendReal(_ sample: PencilStrokeSample) {
        predictedSamples.removeAll()
        guard !realSamples.contains(where: {
            $0.timestamp == sample.timestamp && $0.location == sample.location
        }) else { return }
        realSamples.append(sample)
    }

    mutating func appendReal(_ samples: [PencilStrokeSample]) {
        for sample in samples { appendReal(sample) }
    }

    /// 预测采样每次整体替换；绝不能 append 成永久轨迹。
    mutating func replacePredicted(_ samples: [PencilStrokeSample]) {
        predictedSamples = samples
    }

    mutating func discardPredicted() {
        predictedSamples = []
    }

    /// 实时预览用：真实轨迹 + 最后一段预测（预测部分不可提交）。
    var previewSamples: [PencilStrokeSample] {
        realSamples + predictedSamples
    }

    /// 提交 / 最终命中用：只有真实轨迹。
    var commitSamples: [PencilStrokeSample] {
        realSamples
    }
}

// MARK: - 状态与结果

enum PencilStrokeState: String, Equatable {
    case idle
    case candidate
    case highlighting
    case committing
    case completed
    case cancelled
    case rejected
}

enum PencilStrokeRejectReason: String, Equatable {
    case notStarted
    case tooShort
    case tooVertical
    case scribble
    case checkMark
    case noTextHit
    case jumpedLines
}

enum PencilStrokeCancelReason: String, Equatable {
    case touchCancelled
    case recognizerReset
    case appResignedActive
    case appBackgrounded
    case pageChanged
    case layoutChanged
    case contentsOpened
    case toolChanged
    case systemSelectionActive
    case outOfBounds
    case viewTornDown
    case newStrokeStarted
}

enum PencilStrokeFinishResult: Equatable {
    case commit
    case reject(PencilStrokeRejectReason)
    case cancel(PencilStrokeCancelReason)
}

// MARK: - 轨迹几何指标

struct PencilStrokeMetrics: Equatable {
    var pathLength: CGFloat
    var netDisplacement: CGFloat
    var boundingBox: CGRect
    /// 水平方向净跨度（maxX - minX）。
    var horizontalTravel: CGFloat
    var verticalTravel: CGFloat
    /// |起点→终点| / 路径长度：闭合圈接近 0。
    var closureRatio: CGFloat
    /// 4π·面积 / 路径长度²：细长划线接近 0，圆圈接近 1。
    var circularity: CGFloat
    /// 接近水平（|dy| ≤ 0.6 行高）的线段占总路径长度的比例。
    var horizontalShare: CGFloat
    var horizontalReversals: Int
    var verticalReversals: Int
    var sampleCount: Int
    var duration: TimeInterval
}

// MARK: - 分类器

struct PencilStrokeClassifier {

    struct Configuration {
        /// 当前页正文行高（pt）。分类阈值全部以行高为参照，不绑屏幕像素。
        var lineHeight: CGFloat = 24
        /// 路径长度达到这个值，且水平跨度足够，才从 candidate 进入 highlighting。
        var confirmPathLength: CGFloat = 8
        /// 抬笔时路径长度低于此值 → 拒绝（点按 / 手抖）。
        var minPathLength: CGFloat = 12
        /// 抬笔时水平净跨度低于此值 → 拒绝（竖线不算划线）。
        var minHorizontalTravel: CGFloat = 8
        /// 超过这个距离的相邻点视为一帧内的异常跳点（不直接判失败，
        /// 但会保留原样交给文字命中器的 gap 检查）。
        var maxPointJump: CGFloat = 240
        /// 判定涂鸦（画圈）所需的最小路径长度（行高倍数）。
        var scribbleMinPathLineHeights: CGFloat = 2.4
        /// 涂鸦需要的最小竖直跨度（行高倍数）：单行内来回划不按涂鸦处理。
        var scribbleMinVerticalSpanLineHeights: CGFloat = 1.15
        /// 闭合圈的最大「首尾距离 / 路径长度」。
        var scribbleMaxClosureRatio: CGFloat = 0.35
        /// 闭合圈的最小圆度。
        var scribbleMinCircularity: CGFloat = 0.72
        /// 扁椭圆圈（圈住一个短语）可能圆度不够：允许用「闭合 + 近似水平占比」
        /// 兜底判定，避免把圈选误当划线。
        var scribbleLoopMinVerticalSpanLineHeights: CGFloat = 0.9
        var scribbleLoopMaxHorizontalShare: CGFloat = 0.75
        /// 打勾的最小竖直跨度（行高倍数）。
        var checkMinVerticalSpanLineHeights: CGFloat = 1.25
        /// 打勾的最大水平宽度（行高倍数）。
        var checkMaxWidthLineHeights: CGFloat = 2.6
        /// 打勾允许的水平占比上限：勾的斜线几乎不「水平」。
        var checkMaxHorizontalShare: CGFloat = 0.38
    }

    private(set) var configuration: Configuration
    private(set) var state: PencilStrokeState = .idle
    private(set) var samples: [PencilStrokeSample] = []
    private(set) var rejectReason: PencilStrokeRejectReason?
    private(set) var cancelReason: PencilStrokeCancelReason?
    private var startedAt: TimeInterval?
    private var lastTimestamp: TimeInterval?

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    var isActive: Bool {
        state == .candidate || state == .highlighting || state == .committing
    }

    var metrics: PencilStrokeMetrics? {
        Self.metrics(for: samples, lineHeight: configuration.lineHeight)
    }

    // MARK: 生命周期

    mutating func begin(at point: CGPoint, timestamp: TimeInterval) {
        samples = [PencilStrokeSample(location: point, timestamp: timestamp)]
        startedAt = timestamp
        lastTimestamp = timestamp
        state = .candidate
        rejectReason = nil
        cancelReason = nil
    }

    /// 只接收真实采样（coalescedTouches）。预测采样永远不经过这里。
    mutating func addRealSamples(_ newSamples: [PencilStrokeSample]) {
        guard state == .candidate || state == .highlighting else { return }
        for sample in newSamples {
            if let last = samples.last {
                if last.location == sample.location && last.timestamp == sample.timestamp {
                    continue
                }
                let jump = Self.distance(last.location, sample.location)
                if jump > configuration.maxPointJump {
                    // 极端异常点：跳过它，避免一个坏采样把选区拉到另一页/另一端。
                    continue
                }
            }
            samples.append(sample)
            lastTimestamp = sample.timestamp
        }
        updateConfirmationIfNeeded()
    }

    /// 抬笔。返回「是否允许提交」——真正的文字命中还要由 HitTester 决定。
    mutating func finish() -> PencilStrokeFinishResult {
        if let cancelReason, state == .cancelled {
            return .cancel(cancelReason)
        }
        guard state == .candidate || state == .highlighting else {
            if state == .committing { return .commit }
            if state == .rejected { return .reject(rejectReason ?? .notStarted) }
            return .reject(.notStarted)
        }
        updateConfirmationIfNeeded()
        if let reason = finalRejectReason() {
            state = .rejected
            rejectReason = reason
            return .reject(reason)
        }
        guard state == .highlighting else {
            state = .rejected
            rejectReason = .tooShort
            return .reject(.tooShort)
        }
        state = .committing
        return .commit
    }

    /// 任何中断都走这里：只清状态，绝不让一笔继续到 finish。
    mutating func cancel(_ reason: PencilStrokeCancelReason) {
        guard state != .idle, state != .cancelled, state != .completed, state != .rejected else { return }
        state = .cancelled
        cancelReason = reason
        rejectReason = nil
    }

    /// 命中器确认的文字范围已经交给上层提交。
    mutating func markCompleted() {
        guard state == .committing else { return }
        state = .completed
    }

    /// 命中器在抬笔后拒绝（空范围 / 跳行 / 全在图片上）。
    mutating func reject(_ reason: PencilStrokeRejectReason) {
        guard state == .committing || state == .highlighting || state == .candidate else { return }
        state = .rejected
        rejectReason = reason
    }

    /// 供测试/调试用的状态快照。
    mutating func reset() {
        state = .idle
        samples = []
        rejectReason = nil
        cancelReason = nil
        startedAt = nil
        lastTimestamp = nil
    }

    // MARK: 确认条件

    private mutating func updateConfirmationIfNeeded() {
        guard state == .candidate else { return }
        guard let metrics else { return }
        guard metrics.pathLength >= configuration.confirmPathLength,
              metrics.horizontalTravel >= configuration.minHorizontalTravel else { return }
        state = .highlighting
    }

    private func finalRejectReason() -> PencilStrokeRejectReason? {
        guard let metrics else { return .tooShort }
        guard metrics.pathLength >= configuration.minPathLength else { return .tooShort }
        guard metrics.horizontalTravel >= configuration.minHorizontalTravel else { return .tooVertical }

        let lineHeight = max(configuration.lineHeight, 1)
        let verticalSpan = metrics.verticalTravel

        // 画圈/涂鸦：又长又高、首尾闭合、圆度高。
        if metrics.pathLength >= configuration.scribbleMinPathLineHeights * lineHeight,
           verticalSpan >= configuration.scribbleMinVerticalSpanLineHeights * lineHeight,
           metrics.closureRatio <= configuration.scribbleMaxClosureRatio,
           metrics.circularity >= configuration.scribbleMinCircularity {
            return .scribble
        }

        // 扁椭圆/随手圈：首尾几乎回到同一点、跨越接近一行、水平段占比又不像
        // 正常划线那么高。多行划线的终点通常在下一行，离起点至少半行，不会误伤。
        if metrics.pathLength >= configuration.scribbleMinPathLineHeights * lineHeight,
           verticalSpan >= configuration.scribbleLoopMinVerticalSpanLineHeights * lineHeight,
           metrics.netDisplacement <= 0.6 * lineHeight,
           metrics.horizontalShare <= configuration.scribbleLoopMaxHorizontalShare {
            return .scribble
        }

        // 打勾/陡峭涂鸦：高而窄、几乎没有水平线段。多行划线由大量水平段组成，
        // 不会被这条规则误伤。
        if verticalSpan >= configuration.checkMinVerticalSpanLineHeights * lineHeight,
           metrics.boundingBox.width <= configuration.checkMaxWidthLineHeights * lineHeight,
           metrics.horizontalShare <= configuration.checkMaxHorizontalShare {
            return .checkMark
        }

        return nil
    }

    // MARK: 指标计算

    static func metrics(for samples: [PencilStrokeSample], lineHeight: CGFloat) -> PencilStrokeMetrics? {
        guard samples.count >= 2, let start = samples.first?.location,
              let end = samples.last?.location else { return nil }

        var pathLength: CGFloat = 0
        var minX = start.x, maxX = start.x, minY = start.y, maxY = start.y
        var horizontalDistance: CGFloat = 0
        var lastHorizontalSign = 0
        var lastHorizontalRun: CGFloat = 0
        var horizontalReversals = 0
        var lastVerticalSign = 0
        var lastVerticalRun: CGFloat = 0
        var verticalReversals = 0
        var horizontalShareLength: CGFloat = 0
        let horizontalSlopeLimit = max(3, lineHeight * 0.6)

        var previous = start
        for sample in samples.dropFirst() {
            let point = sample.location
            let dx = point.x - previous.x
            let dy = point.y - previous.y
            let length = hypot(dx, dy)
            pathLength += length

            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)

            if abs(dy) <= horizontalSlopeLimit { horizontalShareLength += length }

            if abs(dx) >= 1 {
                let sign = dx > 0 ? 1 : -1
                if sign == lastHorizontalSign {
                    lastHorizontalRun += abs(dx)
                } else {
                    if lastHorizontalSign != 0, lastHorizontalRun >= 3 { horizontalReversals += 1 }
                    lastHorizontalSign = sign
                    lastHorizontalRun = abs(dx)
                }
            }
            if abs(dy) >= 1 {
                let sign = dy > 0 ? 1 : -1
                if sign == lastVerticalSign {
                    lastVerticalRun += abs(dy)
                } else {
                    if lastVerticalSign != 0, lastVerticalRun >= 3 { verticalReversals += 1 }
                    lastVerticalSign = sign
                    lastVerticalRun = abs(dy)
                }
            }

            horizontalDistance += abs(dx)
            previous = point
        }

        let boundingBox = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let netDisplacement = distance(start, end)
        let closureRatio = pathLength > 0 ? netDisplacement / pathLength : 1
        let area = boundingBox.width * boundingBox.height
        let circularity = pathLength > 0 ? CGFloat.pi * 4 * area / (pathLength * pathLength) : 0
        let horizontalShare = pathLength > 0 ? horizontalShareLength / pathLength : 0
        let duration = max(0, (samples.last?.timestamp ?? 0) - (samples.first?.timestamp ?? 0))

        return PencilStrokeMetrics(
            pathLength: pathLength,
            netDisplacement: netDisplacement,
            boundingBox: boundingBox,
            horizontalTravel: boundingBox.width,
            verticalTravel: boundingBox.height,
            closureRatio: closureRatio,
            circularity: circularity,
            horizontalShare: horizontalShare,
            horizontalReversals: horizontalReversals,
            verticalReversals: verticalReversals,
            sampleCount: samples.count,
            duration: duration
        )
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }
}
