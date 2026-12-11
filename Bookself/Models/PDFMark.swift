import CoreGraphics
import Foundation
import UIKit

// MARK: - PDF 划线标注（跨端 schema）
//
// 与 Android `PDFMark` 使用同一份 JSON 线格式。坐标**一律**归一化到页面宽高
// 0…1（x/y 从页面左上角起算、y 向下），因此换设备、换缩放、换阅读模式都稳定。
// `page` 是 0-based PDF 页索引；`highlight` 用 `rects`，`ink` 用 `points`。
//
// 旧客户端把 `pdfMarks` 当未知键忽略；本类型自身的可选字段也全部做缺省兜底，
// 单条标注损坏不会拖垮整份阅读记录。

enum PDFMarkKind: String, Codable, Hashable, Sendable {
    case highlight
    case ink
}

/// 归一化矩形（x/y/w/h 均为 0…1）。
struct PDFMarkRect: Codable, Hashable, Sendable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    var clamped: PDFMarkRect {
        let cx = PDFMarkGeometry.unit(x)
        let cy = PDFMarkGeometry.unit(y)
        let sourceW = w.isFinite ? w : 0
        let sourceH = h.isFinite ? h : 0
        // 矩形完全落在页面外（含贴在边界之外）时没有可见面积：x/y 夹进单位正方形，
        // 宽高归零，`sanitized` 会直接丢掉这条标注。
        guard x < 1, y < 1, x + sourceW > 0, y + sourceH > 0 else {
            return PDFMarkRect(x: cx, y: cy, w: 0, h: 0)
        }
        let cw = min(max(sourceW, 0), 1 - cx)
        let ch = min(max(sourceH, 0), 1 - cy)
        return PDFMarkRect(x: cx, y: cy, w: cw, h: ch)
    }
}

/// 归一化点（x/y 从页面左上角起算、y 向下）。
struct PDFMarkPoint: Codable, Hashable, Sendable {
    var x: Double
    var y: Double

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }

    var clamped: PDFMarkPoint {
        PDFMarkPoint(x: PDFMarkGeometry.unit(x), y: PDFMarkGeometry.unit(y))
    }
}

/// 一条划线标注。
///
/// 用自定义 Codable 固定 `createdAt` 的 ISO-8601 字符串口径（与 BookRecord 的
/// 日期格式一致，Android 直接 `Instant.parse`）；即使调用方用默认 JSONEncoder
/// 也不会写成浮点秒。
struct PDFMark: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var page: Int
    var type: PDFMarkKind
    var color: String
    var text: String?
    var rects: [PDFMarkRect]
    var points: [PDFMarkPoint]
    var lineWidth: Double
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, page, type, color, text, rects, points, lineWidth, createdAt
    }

    init(
        id: UUID = UUID(),
        page: Int,
        type: PDFMarkKind,
        color: String = PDFMarkPalette.defaultHex,
        text: String? = nil,
        rects: [PDFMarkRect] = [],
        points: [PDFMarkPoint] = [],
        lineWidth: Double = PDFMarkPalette.inkLineWidth,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.page = page
        self.type = type
        self.color = color
        self.text = text
        self.rects = rects
        self.points = points
        self.lineWidth = lineWidth
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        page = (try? container.decode(Int.self, forKey: .page)) ?? 0
        type = (try? container.decode(PDFMarkKind.self, forKey: .type)) ?? .highlight
        color = (try? container.decode(String.self, forKey: .color)) ?? PDFMarkPalette.defaultHex
        text = try? container.decode(String.self, forKey: .text)
        rects = (try? container.decode([PDFMarkRect].self, forKey: .rects)) ?? []
        points = (try? container.decode([PDFMarkPoint].self, forKey: .points)) ?? []
        lineWidth = (try? container.decode(Double.self, forKey: .lineWidth)) ?? PDFMarkPalette.inkLineWidth
        if let raw = try? container.decode(String.self, forKey: .createdAt),
           let date = PDFMarkDate.decode(raw) {
            createdAt = date
        } else if let seconds = try? container.decode(Double.self, forKey: .createdAt) {
            createdAt = Date(timeIntervalSince1970: seconds)
        } else {
            createdAt = Date()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(page, forKey: .page)
        try container.encode(type, forKey: .type)
        try container.encode(color, forKey: .color)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encode(rects, forKey: .rects)
        try container.encode(points, forKey: .points)
        try container.encode(lineWidth, forKey: .lineWidth)
        try container.encode(PDFMarkDate.encode(createdAt), forKey: .createdAt)
    }

    /// 清洗外部输入：页号不为负、坐标夹到页面内、按类型丢弃无内容标注。
    var sanitized: PDFMark? {
        guard page >= 0 else { return nil }
        switch type {
        case .highlight:
            let cleaned = rects.map(\.clamped).filter { $0.w > 0.0005 && $0.h > 0.0005 }
            guard !cleaned.isEmpty else { return nil }
            return PDFMark(
                id: id, page: page, type: .highlight, color: color,
                text: text, rects: cleaned, points: [], lineWidth: lineWidth,
                createdAt: createdAt
            )
        case .ink:
            let cleaned = points.map(\.clamped)
            guard cleaned.count >= 2 else { return nil }
            return PDFMark(
                id: id, page: page, type: .ink, color: color,
                text: text, rects: [], points: cleaned, lineWidth: lineWidth,
                createdAt: createdAt
            )
        }
    }
}

/// PDFMark 的 ISO-8601 时间格式（UTC、无小数秒，与侧车 BookRecord.updatedAt 同口径）。
enum PDFMarkDate {
    static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    static func encode(_ date: Date) -> String {
        formatter().string(from: date)
    }

    static func decode(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        if let date = formatter().date(from: string) { return date }
        // 宽容解析少数带小数秒的实现；写回仍是统一的秒级 ISO-8601。
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fractional.timeZone = TimeZone(secondsFromGMT: 0)
        return fractional.date(from: string)
    }
}

// MARK: - 归一化坐标换算

/// 页面坐标 ↔ 归一化坐标（0…1、y 向下）的纯函数集合。
///
/// 所有落盘/反序列化都走这里，保证「屏幕坐标 → 记录」与「记录 → PDFAnnotation」
/// 严格互逆；旋转页只需传入同一个 `bounds`，换算仍然成立。
enum PDFMarkGeometry {
    static func unit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    /// PDF/UIKit 页面矩形（y 向上）→ 归一化矩形（y 向下）。
    static func normalizedRect(_ rect: CGRect, in bounds: CGRect) -> PDFMarkRect {
        guard bounds.width > 0, bounds.height > 0 else {
            return PDFMarkRect(x: 0, y: 0, w: 0, h: 0)
        }
        let x = (rect.minX - bounds.minX) / bounds.width
        let y = (bounds.maxY - rect.maxY) / bounds.height
        let w = rect.width / bounds.width
        let h = rect.height / bounds.height
        return PDFMarkRect(x: x, y: y, w: w, h: h).clamped
    }

    /// 归一化矩形 → PDF 页面矩形（y 向上）。
    static func pageRect(_ rect: PDFMarkRect, in bounds: CGRect) -> CGRect {
        let clamped = rect.clamped
        let width = clamped.w * bounds.width
        let height = clamped.h * bounds.height
        let x = bounds.minX + clamped.x * bounds.width
        let y = bounds.maxY - (clamped.y + clamped.h) * bounds.height
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// PDF/UIKit 页面坐标（y 向上）→ 归一化坐标（y 向下）。
    static func normalizedPoint(_ point: CGPoint, in bounds: CGRect) -> PDFMarkPoint {
        guard bounds.width > 0, bounds.height > 0 else { return PDFMarkPoint(x: 0, y: 0) }
        let x = (point.x - bounds.minX) / bounds.width
        let y = (bounds.maxY - point.y) / bounds.height
        return PDFMarkPoint(x: x, y: y).clamped
    }

    /// 归一化坐标 → PDF 页面坐标。
    static func pagePoint(_ point: PDFMarkPoint, in bounds: CGRect) -> CGPoint {
        let clamped = point.clamped
        return CGPoint(
            x: bounds.minX + clamped.x * bounds.width,
            y: bounds.maxY - clamped.y * bounds.height
        )
    }

    /// 点到折线的最近距离（页面坐标），用于橡皮擦命中测试。
    static func distance(from point: CGPoint, toPolyline points: [CGPoint]) -> CGFloat {
        guard !points.isEmpty else { return .greatestFiniteMagnitude }
        guard points.count > 1 else {
            return hypot(point.x - points[0].x, point.y - points[0].y)
        }
        var best = CGFloat.greatestFiniteMagnitude
        for index in 1..<points.count {
            best = min(best, distance(from: point, toSegment: points[index - 1], points[index]))
        }
        return best
    }

    private static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        let cx = a.x + t * dx
        let cy = a.y + t * dy
        return hypot(point.x - cx, point.y - cy)
    }

    /// 橡皮擦 / 点按删除的命中测试：`point` 是页面坐标，`tolerance` 是页面点数。
    static func hitTest(
        _ point: CGPoint,
        mark: PDFMark,
        in bounds: CGRect,
        tolerance: CGFloat = 6
    ) -> Bool {
        switch mark.type {
        case .highlight:
            return mark.rects.contains { rect in
                pageRect(rect, in: bounds).insetBy(dx: -tolerance, dy: -tolerance).contains(point)
            }
        case .ink:
            let pagePoints = mark.points.map { pagePoint($0, in: bounds) }
            let halfWidth = max(2, CGFloat(mark.lineWidth) * bounds.width / 2)
            return distance(from: point, toPolyline: pagePoints) <= tolerance + halfWidth
        }
    }
}

// MARK: - 阅读模式 / 工具 / 颜色

/// 两种阅读模式：单页横向翻页 / 竖向连续滚动。
enum PDFReadingMode: String, CaseIterable, Identifiable, Hashable {
    case singlePage
    case continuous

    var id: String { rawValue }

    var title: String {
        switch self {
        case .singlePage: return "单页翻页"
        case .continuous: return "竖向连续"
        }
    }

    var icon: String {
        switch self {
        case .singlePage: return "rectangle.portrait.on.rectangle.portrait"
        case .continuous: return "list.bullet.rectangle.portrait"
        }
    }

    var toggled: PDFReadingMode {
        self == .singlePage ? .continuous : .singlePage
    }
}

/// 模式的记忆位置。选**全局**（不是按书）理由：模式是显示偏好，像字号一样，
/// 换一本书还保持用户选过的阅读姿势；按书存会让用户每次换书都被强行改回默认。
enum PDFReadingModeStore {
    static let key = "bookself.pdf.readingMode"

    static func mode(defaults: UserDefaults = .standard) -> PDFReadingMode {
        guard let raw = defaults.string(forKey: key),
              let mode = PDFReadingMode(rawValue: raw) else { return .continuous }
        return mode
    }

    static func set(_ mode: PDFReadingMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: key)
    }
}

/// 标注工具。四个语义彼此独立：
/// - `read`：浏览（滚动 / 双击缩放）；
/// - `text`：文字划线（允许 PDF 文本选择，选中后点「高亮」落标注）；
/// - `ink`：自由划线（任意手写，扫描件也能画；接管页面手势）；
/// - `erase`：橡皮（点按划线删除，先二次确认）。
enum PDFReaderTool: String, CaseIterable, Identifiable, Hashable {
    case read
    case text
    case ink
    case erase

    var id: String { rawValue }

    var title: String {
        switch self {
        case .read: return "阅读"
        case .text: return "文字划线"
        case .ink: return "自由划线"
        case .erase: return "橡皮"
        }
    }

    var icon: String {
        switch self {
        case .read: return "hand.tap"
        case .text: return "highlighter"
        case .ink: return "pencil.tip"
        case .erase: return "eraser"
        }
    }

    /// 顶栏无障碍提示：把「文字划线」与「自由划线」的差别讲清楚。
    var accessibilityHint: String {
        switch self {
        case .read: return "正常浏览，滚动和缩放页面"
        case .text: return "选中文字后点高亮；再点一次退出"
        case .ink: return "在页面上任意手写；再点一次退出"
        case .erase: return "点按划线删除，删除前会确认；再点一次退出"
        }
    }
}

/// 划线颜色：黄色系为默认，另提供绿 / 蓝 / 粉供用户区分重点。
enum PDFMarkPalette {
    static let defaultHex = "#FFD54F"
    static let inkLineWidth = 0.004
    /// 手划线宽三档（归一到页面宽度）：细 / 标准 / 粗。
    /// 中间档与旧默认值一致，历史标注的 lineWidth 仍然能正常渲染。
    static let inkLineWidths: [Double] = [0.0025, 0.004, 0.008]
    static let hexes = ["#FFD54F", "#A5D6A7", "#90CAF9", "#F48FB1"]

    static func uiColor(hex: String) -> UIColor {
        UIColor(pdfHex: hex) ?? UIColor.systemYellow
    }

    static func color(hex: String) -> UIColor {
        uiColor(hex: hex)
    }
}

extension UIColor {
    /// `#RRGGBB` / `#RRGGBBAA`（也接受不带 `#`）。
    convenience init?(pdfHex: String) {
        var raw = pdfHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("#") { raw.removeFirst() }
        guard raw.count == 6 || raw.count == 8,
              let value = UInt64(raw, radix: 16) else { return nil }
        if raw.count == 6 {
            self.init(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        } else {
            self.init(
                red: CGFloat((value >> 24) & 0xFF) / 255,
                green: CGFloat((value >> 16) & 0xFF) / 255,
                blue: CGFloat((value >> 8) & 0xFF) / 255,
                alpha: CGFloat(value & 0xFF) / 255
            )
        }
    }
}

// MARK: - 页码 / 进度换算

/// 阅读器页码与记录字段的换算（BookRecord.page 是 1-based，PDFMark.page 是 0-based）。
enum PDFReaderProgress {
    static func recordPage(forPageIndex index: Int) -> Int {
        max(index, 0) + 1
    }

    static func progress(pageIndex: Int, pageCount: Int) -> Double {
        guard pageCount > 0 else { return 0 }
        let index = min(max(pageIndex, 0), pageCount - 1)
        return Double(index + 1) / Double(pageCount)
    }

    /// 打开书时恢复页：记录里的 1-based 页号只有在「落在本 PDF 页数内**且**与进度自洽
    /// （±1.5 页）」时才可信；越界 / 不自洽说明是另一套排版（旧版把 PDF 当文本流分页，
    /// 或 EPUB 记录混入）写下的页号，一律按 progress 兜底。绝不能把越界页号夹到末页：
    /// 那会把「读到一半」变成「已读完」，退出时再推 100% 覆盖另一台设备。
    static func pageIndex(recordPage: Int?, progress: Double, pageCount: Int) -> Int {
        guard pageCount > 0 else { return 0 }
        let fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
        let progressIndex = fraction > 0
            ? min(max(Int((fraction * Double(pageCount)).rounded()) - 1, 0), pageCount - 1)
            : 0
        guard let recordPage, recordPage >= 1 else { return progressIndex }
        let candidate = recordPage - 1
        guard candidate < pageCount else { return progressIndex }
        // progress == 0 且 page > 1：旧记录字段缺失 / 被旧排版污染，落第 1 页而不是信页号。
        guard fraction > 0 else { return 0 }
        let expected = fraction * Double(pageCount) - 1
        return abs(Double(candidate) - expected) <= 1.5 ? candidate : progressIndex
    }

    /// 进度条局部坐标 → 页索引（clamp 到 0…1，不经过任何 PDFView 坐标换算）。
    static func pageIndex(fraction: Double, pageCount: Int) -> Int {
        guard pageCount > 1 else { return 0 }
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let raw = (clamped * Double(pageCount - 1)).rounded()
        return min(max(Int(raw), 0), pageCount - 1)
    }
}
