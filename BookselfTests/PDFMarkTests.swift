import CoreGraphics
import XCTest
@testable import Bookself

/// PDF 阅读器纯逻辑回归：标注 schema 编解码、归一化坐标互逆、页码 / 进度换算、
/// 划线合并与命中测试。不依赖模拟器 UI，可在常规单测 target 里跑。
final class PDFMarkTests: XCTestCase {

    // MARK: - 编解码

    func testPDFMarkEncodesISO8601AndSchemaKeys() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let mark = PDFMark(
            page: 3,
            type: .highlight,
            color: "#FFD54F",
            text: "选中文字",
            rects: [PDFMarkRect(x: 0.1, y: 0.2, w: 0.3, h: 0.05)],
            points: [],
            lineWidth: 0.004,
            createdAt: date
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(mark)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["page"] as? Int, 3)
        XCTAssertEqual(object["type"] as? String, "highlight")
        XCTAssertEqual(object["color"] as? String, "#FFD54F")
        XCTAssertEqual(object["text"] as? String, "选中文字")
        XCTAssertEqual(object["createdAt"] as? String, PDFMarkDate.encode(date))
        XCTAssertEqual(object["lineWidth"] as? Double, 0.004)

        let rects = try XCTUnwrap(object["rects"] as? [[String: Any]])
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0]["x"] as? Double, 0.1)
        XCTAssertEqual(rects[0]["y"] as? Double, 0.2)
        XCTAssertEqual(rects[0]["w"] as? Double, 0.3)
        XCTAssertEqual(rects[0]["h"] as? Double, 0.05)

        let decoded = try JSONDecoder().decode(PDFMark.self, from: data)
        XCTAssertEqual(decoded.id, mark.id)
        XCTAssertEqual(decoded.createdAt.timeIntervalSince1970,
                       mark.createdAt.timeIntervalSince1970,
                       accuracy: 1)
        XCTAssertEqual(decoded.rects, mark.rects)
    }

    func testPDFMarkDecodesLegacyMissingOptionalFields() throws {
        let json = """
        {"id":"6F0A5B39-1F35-4D0E-9C6B-2E1A7D4F8C12","page":1,"type":"ink",
         "points":[{"x":0.1,"y":0.2},{"x":0.2,"y":0.3}],"createdAt":"2026-12-11T04:05:06Z"}
        """
        let mark = try JSONDecoder().decode(PDFMark.self, from: Data(json.utf8))
        XCTAssertEqual(mark.page, 1)
        XCTAssertEqual(mark.type, .ink)
        XCTAssertEqual(mark.color, PDFMarkPalette.defaultHex)
        XCTAssertEqual(mark.lineWidth, PDFMarkPalette.inkLineWidth)
        XCTAssertEqual(mark.rects, [])
        XCTAssertEqual(mark.points.count, 2)
        XCTAssertEqual(mark.text, nil)
        XCTAssertEqual(PDFMarkDate.encode(mark.createdAt), "2026-12-11T04:05:06Z")
    }

    func testBookRecordKeepsPDFMarksThroughSidecarCodec() throws {
        var record = BookRecord(bookKey: "abc", relativePath: "books/a.pdf", title: "A")
        record.page = 4
        record.progress = 0.4
        record.pdfMarks = [
            PDFMark(
                page: 2, type: .highlight, color: "#FFD54F",
                text: "quote", rects: [PDFMarkRect(x: 0.1, y: 0.1, w: 0.2, h: 0.03)],
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        ]
        let data = SidecarStore.encodeRecord(record)
        let decoded = try XCTUnwrap(try SidecarStore.decodeRecord(data))
        XCTAssertEqual(decoded.page, 4)
        XCTAssertEqual(decoded.pdfMarks, record.pdfMarks)
    }

    func testOldRecordWithoutPDFMarksDecodes() throws {
        let json = """
        {"bookKey":"abc","relativePath":"books/a.epub","title":"A","progress":0.25,
         "bookmarks":[],"notes":[],"highlights":[],
         "updatedAt":"2026-12-11T04:05:06Z","deviceName":"iPad"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(BookRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.pdfMarks)
    }

    // MARK: - 坐标归一化

    func testNormalizedRectRoundTripsWithPageOrigin() {
        let bounds = CGRect(x: 10, y: 20, width: 200, height: 400)
        let pageRect = CGRect(x: 60, y: 320, width: 40, height: 20)
        let normalized = PDFMarkGeometry.normalizedRect(pageRect, in: bounds)

        XCTAssertEqual(normalized.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(normalized.y, 0.2, accuracy: 1e-9)
        XCTAssertEqual(normalized.w, 0.2, accuracy: 1e-9)
        XCTAssertEqual(normalized.h, 0.05, accuracy: 1e-9)

        let back = PDFMarkGeometry.pageRect(normalized, in: bounds)
        XCTAssertEqual(back.minX, pageRect.minX, accuracy: 1e-9)
        XCTAssertEqual(back.minY, pageRect.minY, accuracy: 1e-9)
        XCTAssertEqual(back.width, pageRect.width, accuracy: 1e-9)
        XCTAssertEqual(back.height, pageRect.height, accuracy: 1e-9)
    }

    func testNormalizedPointRoundTripsAndFlipsY() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 200)
        // 页面坐标 (20, 160) 在 PDF 坐标系（y 向上）里位于页面底部附近。
        let point = CGPoint(x: 20, y: 160)
        let normalized = PDFMarkGeometry.normalizedPoint(point, in: bounds)
        XCTAssertEqual(normalized.x, 0.2, accuracy: 1e-9)
        XCTAssertEqual(normalized.y, 0.2, accuracy: 1e-9)  // 顶部起算的 20%
        let back = PDFMarkGeometry.pagePoint(normalized, in: bounds)
        XCTAssertEqual(back.x, point.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, point.y, accuracy: 1e-9)
    }

    func testNormalizedCoordinatesAreClamped() {
        let rect = PDFMarkRect(x: -0.2, y: 1.4, w: 0.5, h: 0.5).clamped
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.y, 1)
        XCTAssertEqual(rect.w, 0)
        XCTAssertEqual(rect.h, 0)

        let point = PDFMarkPoint(x: 2, y: -3).clamped
        XCTAssertEqual(point.x, 1)
        XCTAssertEqual(point.y, 0)
    }

    // MARK: - 页号 / 进度

    func testProgressConversions() {
        XCTAssertEqual(PDFReaderProgress.recordPage(forPageIndex: 3), 4)
        XCTAssertEqual(PDFReaderProgress.progress(pageIndex: 3, pageCount: 10), 0.4, accuracy: 1e-9)
        XCTAssertEqual(PDFReaderProgress.progress(pageIndex: 9, pageCount: 10), 1.0, accuracy: 1e-9)
        XCTAssertEqual(PDFReaderProgress.progress(pageIndex: 0, pageCount: 0), 0)

        // page 与 progress 自洽 → 信 page（1 基）。
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: 4, progress: 0.4, pageCount: 10), 3)
        // page 与 progress 不自洽（另一套排版）→ 按 progress 兜底。
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: 4, progress: 0.9, pageCount: 10), 8)
        // page 越界 → 按 progress，绝不夹到末页。
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: 99, progress: 0.9, pageCount: 10), 8)
        // 越界且 progress == 0 → 第 1 页（不能落末页，否则退出会推 100%）。
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: 99, progress: 0, pageCount: 10), 0)
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: nil, progress: 0.4, pageCount: 10), 3)
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: nil, progress: 0, pageCount: 10), 0)
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: nil, progress: 1, pageCount: 10), 9)
        // 实测记录：page 46 / progress 46/281。
        XCTAssertEqual(
            PDFReaderProgress.pageIndex(
                recordPage: 46, progress: 0.16370106761565836, pageCount: 281
            ),
            45
        )
        // 旧 Android 文本排版的越界页号（page 356 / count 356，progress 0）→ 第 1 页。
        XCTAssertEqual(PDFReaderProgress.pageIndex(recordPage: 356, progress: 0, pageCount: 356), 0)
    }

    func testProgressBarFractionClampsLocally() {
        XCTAssertEqual(PDFReaderProgress.pageIndex(fraction: -5, pageCount: 10), 0)
        XCTAssertEqual(PDFReaderProgress.pageIndex(fraction: 5, pageCount: 10), 9)
        XCTAssertEqual(PDFReaderProgress.pageIndex(fraction: 0.5, pageCount: 10), 5)
        XCTAssertEqual(PDFReaderProgress.pageIndex(fraction: 0.5, pageCount: 1), 0)
    }

    func testMarkSanitizingDropsInvalidEntries() {
        XCTAssertNil(PDFMark(page: -1, type: .highlight,
                             rects: [PDFMarkRect(x: 0, y: 0, w: 0.1, h: 0.1)]).sanitized)
        XCTAssertNil(PDFMark(page: 0, type: .highlight,
                             rects: [PDFMarkRect(x: 0, y: 0, w: 0, h: 0)]).sanitized)
        XCTAssertNil(PDFMark(page: 0, type: .ink,
                             points: [PDFMarkPoint(x: 0.1, y: 0.1)]).sanitized)

        let rects = PDFMark(page: 0, type: .highlight,
                            rects: [PDFMarkRect(x: -0.1, y: 0.9, w: 0.5, h: 0.5)])
        let clean = rects.sanitized
        XCTAssertNotNil(clean)
        XCTAssertEqual(clean?.rects.first?.x, 0)
        XCTAssertEqual(clean?.rects.first?.w, 0.5)
        XCTAssertEqual(clean?.rects.first?.h ?? -1, 0.1, accuracy: 1e-9)
    }

    // MARK: - 合并

    func testPDFMarksMergeByIDUnionAndConverges() {
        var older = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        older.updatedAt = Date(timeIntervalSince1970: 100)
        older.pdfMarks = [
            PDFMark(page: 0, type: .highlight, color: "#FFD54F",
                    rects: [PDFMarkRect(x: 0.1, y: 0.1, w: 0.2, h: 0.02)])
        ]

        var newer = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        newer.updatedAt = Date(timeIntervalSince1970: 200)
        newer.pdfMarks = [
            PDFMark(page: 1, type: .ink, color: "#A5D6A7",
                    points: [PDFMarkPoint(x: 0.1, y: 0.1), PDFMarkPoint(x: 0.4, y: 0.2)])
        ]

        // A 端新画的线不能被 B 端的旧记录整组覆盖：并集保留两端。
        let a = SidecarStore.merged(local: older, remote: newer)
        let b = SidecarStore.merged(local: newer, remote: older)
        XCTAssertEqual(Set((a.pdfMarks ?? []).map(\.id)),
                       Set((older.pdfMarks ?? []).map(\.id) + (newer.pdfMarks ?? []).map(\.id)))
        XCTAssertEqual(a.pdfMarks, b.pdfMarks)
    }

    func testDeletingAllPDFMarksPropagatesAsEmptySet() {
        var older = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        older.updatedAt = Date(timeIntervalSince1970: 100)
        let deleted = PDFMark(page: 0, type: .ink, points: [
            PDFMarkPoint(x: 0.1, y: 0.1), PDFMarkPoint(x: 0.2, y: 0.2)
        ])
        older.pdfMarks = [deleted]

        var newer = older
        newer.updatedAt = Date(timeIntervalSince1970: 300)
        newer.pdfMarks = []
        newer.pdfMarkDeletions = [deleted.id.uuidString.lowercased()]

        let merged = SidecarStore.merged(local: older, remote: newer)
        XCTAssertEqual(merged.pdfMarks, [])
        XCTAssertEqual(merged.pdfMarkDeletions, [deleted.id.uuidString.lowercased()])
        XCTAssertFalse(BookRecordSyncPlanner.collectionsEqual(older, newer))
    }

    func testPDFMarkDeletionsSurviveMergeAndFilterMarks() {
        let deletedID = UUID()
        let kept = PDFMark(page: 1, type: .ink,
                           points: [PDFMarkPoint(x: 0.1, y: 0.1), PDFMarkPoint(x: 0.2, y: 0.2)])
        var a = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        a.pdfMarks = [kept]
        a.pdfMarkDeletions = [deletedID.uuidString.lowercased()]

        var b = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        b.pdfMarks = [
            PDFMark(id: deletedID, page: 1, type: .ink,
                    points: [PDFMarkPoint(x: 0.1, y: 0.1), PDFMarkPoint(x: 0.2, y: 0.2)]),
            PDFMark(page: 2, type: .highlight,
                    rects: [PDFMarkRect(x: 0.1, y: 0.1, w: 0.2, h: 0.02)])
        ]
        b.pdfMarkDeletions = [deletedID.uuidString.uppercased()]

        let merged = SidecarStore.merged(local: a, remote: b)
        XCTAssertEqual(merged.pdfMarkDeletions, [deletedID.uuidString.lowercased()])
        XCTAssertEqual(Set((merged.pdfMarks ?? []).map(\.page)), [1, 2])
        XCTAssertFalse((merged.pdfMarks ?? []).contains { $0.id == deletedID })
        XCTAssertTrue(BookRecordSyncPlanner.collectionsEqual(
            SidecarStore.merged(local: a, remote: b),
            SidecarStore.merged(local: b, remote: a)
        ))
    }

    func testCollectionsEqualSurvivesMarkOrder() {
        let mark = PDFMark(page: 0, type: .highlight,
                           rects: [PDFMarkRect(x: 0, y: 0, w: 0.2, h: 0.02)])
        let other = PDFMark(page: 1, type: .ink,
                            points: [PDFMarkPoint(x: 0.1, y: 0.1), PDFMarkPoint(x: 0.3, y: 0.3)])
        var a = BookRecord(bookKey: "abc", relativePath: "a.pdf", title: "A")
        a.pdfMarks = [mark, other]
        var b = a
        b.pdfMarks = [other, mark]
        XCTAssertTrue(BookRecordSyncPlanner.collectionsEqual(a, b))
        b.pdfMarks = [mark]
        XCTAssertFalse(BookRecordSyncPlanner.collectionsEqual(a, b))
        XCTAssertFalse(BookRecordSyncer.hasNoCollections(a))
    }

    // MARK: - P2-B：PDF 完成事件只写一次（旧「每次落盘续写」语义已废弃）

    /// 旧实现 `stampPDFFinishEvent` 每次在末页落盘都写 `max(now, 旧 + 1ms)`：
    /// 用户在末页加批注 / 划线 / 再落盘就把事件一路推后，另一台设备更晚的取消
    /// 被按「陈旧」放行、徽标被反杀（P2-B）。
    ///
    /// 新语义（`PDFFinishLogic.shouldStampEvent` + `applyPDFFinishEvent`）：
    /// 完成事件只在记录里**还没有**任何事件时写入一次，之后本机永远写不出比记录更晚的事件。
    func testFinishEventIsWrittenOnlyWhenRecordHasNone() {
        var record = BookRecord(
            bookKey: "k", relativePath: "/Books/a.pdf", title: "a",
            progress: 1.0, locator: "pdf:10", page: 10,
            updatedAt: Date(), deviceName: "test-device"
        )
        let firstArrival = Date(timeIntervalSince1970: 1_700_000_000)

        // 记录里没有事件 → 写入这次真实到达末页的时刻。
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: firstArrival)
        XCTAssertEqual(record.finishedChangedAt, firstArrival)

        // 已有事件 → 后续落盘（哪怕落盘时刻更晚）一律不覆盖。
        let laterSave = firstArrival.addingTimeInterval(600)
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: laterSave)
        XCTAssertEqual(record.finishedChangedAt, firstArrival)

        // 另一台设备更晚的事件也不能被本机顶掉。
        record.finishedChangedAt = laterSave
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: firstArrival)
        XCTAssertEqual(record.finishedChangedAt, laterSave)
    }

    /// 进度 < 1、或没有「本次真实到达末页」的时间入参时，不写事件
    /// （退出中途落盘 / 停在中间页 / 已在末页再加批注都走这条）。
    func testFinishEventIgnoresNonEndProgressAndMissingEvent() {
        var record = BookRecord(
            bookKey: "k", relativePath: "/Books/a.pdf", title: "a",
            progress: 0.5, locator: "pdf:5", page: 5,
            updatedAt: Date(), deviceName: "test-device"
        )
        let at = Date(timeIntervalSince1970: 1_700_003_000)
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 0.5, eventAt: at)
        XCTAssertNil(record.finishedChangedAt)
        PDFReaderController.applyPDFFinishEvent(to: &record, progress: 1.0, eventAt: nil)
        XCTAssertNil(record.finishedChangedAt)
    }

    // MARK: - 命中测试

    func testHighlightAndInkHitTesting() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 200)
        let highlight = PDFMark(
            page: 0, type: .highlight,
            rects: [PDFMarkRect(x: 0.1, y: 0.2, w: 0.3, h: 0.1)]
        )
        // 归一化 (0.2, 0.25) 落在高亮矩形内。
        let inside = CGPoint(x: 20, y: 150)
        XCTAssertTrue(PDFMarkGeometry.hitTest(inside, mark: highlight, in: bounds))
        let outside = CGPoint(x: 80, y: 40)
        XCTAssertFalse(PDFMarkGeometry.hitTest(outside, mark: highlight, in: bounds))

        let ink = PDFMark(
            page: 0, type: .ink,
            points: [PDFMarkPoint(x: 0.1, y: 0.5), PDFMarkPoint(x: 0.9, y: 0.5)],
            lineWidth: 0.004
        )
        // 水平线的页面 y = 100；点在 (50, 103) 应在容差内。
        XCTAssertTrue(PDFMarkGeometry.hitTest(
            CGPoint(x: 50, y: 103), mark: ink, in: bounds, tolerance: 6
        ))
        XCTAssertFalse(PDFMarkGeometry.hitTest(
            CGPoint(x: 50, y: 160), mark: ink, in: bounds, tolerance: 6
        ))
    }
}
