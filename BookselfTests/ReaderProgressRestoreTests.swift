import XCTest
@testable import Bookself

/// 「打开书进度跳到 2% / 13 页」的回归测试（纯逻辑，不依赖模拟器/UI）。
///
/// 实测数据（《伦敦蒙难记》，iPhone 17 Pro，560 页）：
/// - 服务器记录：progress=0.6553191489361702、page=154、
///   locator=ep:OEBPS/text00012.html:3470:0:孙中山手书大总统誓词…
/// - 本机 library.json：progress=0.0232（2%）
/// - 旧代码先按 locator 落页，但首次恢复时 `paginated` 尚未赋值，锚点表退回
///   「每章一条、startOffset=0」的章节级锚点 → 只解到章起始页 12（第 13 页 / 2%）。
///
/// 规则：恢复位置以 progress / page 为主；locator 只在 progress 缺失时兜底，
/// 或与 progress 换算页相差不超过 max(2 页, 2% 总页数) 时用于消掉取整差。
final class ReaderProgressRestoreTests: XCTestCase {

    private let londonPageCount = 560
    /// 服务器记录里的真实进度（65.53%）。
    private let serverProgress = 0.6553191489361702
    /// 本机 library.json 被旧 bug 写坏的进度（2.32%）。
    private let localStaleProgress = 0.0232

    // MARK: - 主修复：progress 优先

    /// 书库显示 66% → 打开必须落在 560 页的第 367 页（0 基 366），
    /// 而不是章节起始页 12（第 13 页 / 2%）。
    func testOpenUsesServerProgressWhenLibraryStillHasLocalTwoPercent() {
        // 旧 bug 会把本机 2% 换算成第 13 页；服务器 65.5% 必须换算到第 367 页。
        XCTAssertEqual(ReaderPageLogic.indexFor(progress: localStaleProgress,
                                                pageCount: londonPageCount), 12)
        XCTAssertEqual(ReaderPageLogic.indexFor(progress: serverProgress,
                                                pageCount: londonPageCount), 366)

        let restored = ReaderPageLogic.resolveRestoredPage(
            pageNumber: 154,            // 记录页号来自另一套排版，与 progress 不自洽
            progress: serverProgress,
            pageCount: londonPageCount,
            locatorPage: 12             // 旧章节级锚点解出的章起始页
        )
        XCTAssertEqual(restored, 366, "服务器 66% 必须落在 560 页的第 367 页")
        XCTAssertNotEqual(restored, 12, "不能退回 locator 解出的章起始页")
    }

    /// locator 与 progress 换算页偏差超过 max(2, 2% 总页数) → 弃用 locator。
    /// 本书 2% 容差 = 11 页；章首 12 与 366 差 354 页，必须采用 progress。
    func testLargeLocatorDeviationFallsBackToProgress() {
        let tolerance = max(2, Int((Double(londonPageCount)
            * ReaderPageLogic.locatorProgressTolerance).rounded()))
        XCTAssertEqual(tolerance, 11)
        XCTAssertGreaterThan(abs(12 - 366), tolerance)

        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: 154,
                progress: serverProgress,
                pageCount: londonPageCount,
                locatorPage: 12
            ),
            366
        )
    }

    /// 缺 page、只有 progress（另一台设备写的记录）同样按比例恢复。
    func testProgressOnlyRestoresToRatioPage() {
        let expected = ReaderPageLogic.indexFor(progress: serverProgress,
                                                pageCount: londonPageCount)
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: nil,
                progress: serverProgress,
                pageCount: londonPageCount,
                locatorPage: nil
            ),
            expected
        )
    }

    // MARK: - locator 兜底：progress 缺失 / 容差内

    /// progress 缺失（老记录只写了 locator）：locator 是唯一精确来源，
    /// 必须按字符落页，不能被记录里过期的 page 或首页拉回去。
    func testLocatorIsUsedWhenProgressMissing() {
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: 12,
                progress: 0,
                pageCount: londonPageCount,
                locatorPage: 250
            ),
            250
        )
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: nil,
                progress: 0,
                pageCount: londonPageCount,
                locatorPage: 250
            ),
            250
        )
        // progress 是脏值（NaN）同样按缺失处理。
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: nil,
                progress: .nan,
                pageCount: londonPageCount,
                locatorPage: 250
            ),
            250
        )
    }

    /// locator 落在容差内时采用：同排版下它能消掉 progress 的取整差。
    func testLocatorWithinToleranceRefinesProgressPage() {
        let count = 200
        let primary = ReaderPageLogic.restorePosition(pageNumber: nil, progress: 0.5,
                                                      pageCount: count)
        XCTAssertEqual(primary, 99)
        // 200 页的 2% 容差 = 4 页。
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: nil, progress: 0.5, pageCount: count, locatorPage: 103
            ),
            103
        )
        // 超出容差 1 页（diff = 5 > 4）：回到 progress 换算页。
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: nil, progress: 0.5, pageCount: count, locatorPage: 104
            ),
            primary
        )
    }

    /// 同排版重开（page / progress 自洽）直接采用记录页号，不被 locator 弄漂。
    func testSameLayoutRecordPageIsExact() {
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: 154, progress: 154.0 / 560.0,
                pageCount: 560, locatorPage: 153
            ),
            153, "locator 差 1 页在容差内，采用更精确的 locator"
        )
        XCTAssertEqual(
            ReaderPageLogic.resolveRestoredPage(
                pageNumber: 154, progress: 154.0 / 560.0,
                pageCount: 560, locatorPage: nil
            ),
            153, "没有 locator 时同排版记录页号原样恢复"
        )
    }

    // MARK: - 拉取记录：指纹未变也要纠正书库进度漂移

    /// 服务器文件指纹没变（needsPull=false），但 baseline 记录是 66%、
    /// 本机 library.json 仍是 2%：必须应用 baseline 进度修复卡片。
    func testPullAppliesBaselineProgressWhenStampUnchangedButLibraryDrifted() {
        var baseline = BookRecord(bookKey: "k", relativePath: "/Books/london.epub",
                                  title: "伦敦蒙难记")
        baseline.progress = serverProgress
        baseline.page = 154
        let stamp = RemoteFileStamp(modifiedAt: 1_800_000_000, byteCount: 480)

        XCTAssertFalse(
            RecordPullGate.needsPull(server: stamp, baseline: stamp),
            "前提：文件指纹相同，旧实现会直接跳过这本书"
        )
        XCTAssertEqual(
            RecordPullGate.driftedProgress(baseline: baseline, local: localStaleProgress),
            serverProgress,
            "baseline 66% 与本机 2% 不一致 → 必须应用服务器进度"
        )
    }

    func testPullDriftGateIgnoresMatchingProgressAndEmptyRecords() {
        var baseline = BookRecord(bookKey: "k", relativePath: "/Books/london.epub",
                                  title: "伦敦蒙难记")
        baseline.progress = serverProgress
        XCTAssertNil(RecordPullGate.driftedProgress(baseline: baseline,
                                                    local: serverProgress),
                     "进度一致不需要写回")
        XCTAssertEqual(RecordPullGate.driftedProgress(baseline: baseline,
                                                      local: .nan),
                       serverProgress,
                       "本机进度非法（NaN）时也要按服务器值修复，不能当作一致")

        // 空记录（progress=0、page 有值但无 locator）不是权威：不能抹掉本机 2%。
        var empty = BookRecord(bookKey: "k", relativePath: "/Books/london.epub",
                               title: "伦敦蒙难记")
        empty.page = 154
        XCTAssertNil(RecordPullGate.driftedProgress(baseline: empty, local: localStaleProgress))
        XCTAssertNil(RecordPullGate.driftedProgress(baseline: nil, local: localStaleProgress))
    }
}
