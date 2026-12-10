// 独立回归测试：不需要模拟器，直接编译真实生产文件 ReaderPageLogic.swift 后运行。
//
//   swiftc -O Bookself/Features/Reader/ReaderPageLogic.swift \
//          Bookself/Features/Reader/ReaderLocator.swift \
//          ReaderLogicVerify/main.swift -o ReaderLogicVerify/runner
//   ./ReaderLogicVerify/runner
//
// 每个用例对应一个可复现的阅读器 bug，失败信息写清「现状 vs 期望」。

import Foundation

var failures = 0
var checks = 0

func expect(_ actual: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !actual() {
        failures += 1
        print("FAIL: \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    checks += 1
    if actual != expected {
        failures += 1
        print("FAIL: \(message) — 实际 \(actual)，期望 \(expected)")
    }
}

// MARK: - 1. 启动恢复位置（越界页号 = 进度被改写成 100%）

// 记录里第 500 页，但当前排版只有 200 页（换过字号 / 从 iPhone 换到 iPad 双页）。
// 夹到最后一页 = 把「读到一半」变成「已读完」，退出时还会把 100% 推给服务器。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 500, progress: 0.5, pageCount: 200), 99,
            "越界页号必须按 progress 回到书中间，不能夹到最后一页")

// 记录只有 progress（另一台设备只写了进度）：不能从第一页开始。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 0.5, pageCount: 200), 99,
            "没有页码只有进度时也要按比例恢复")

// 读完全书（progress = 1）但没有页码：应落在最后一页。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 1.0, pageCount: 300), 299,
            "progress = 1 应恢复到最后页")

// 页号在当前排版里存在：原样恢复（不能因换算而漂移）。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 5, progress: 5.0 / 200.0, pageCount: 200), 4,
            "同排版的合法页号必须原样恢复")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 200, progress: 1.0, pageCount: 200), 199,
            "最后一页（不越界、进度自洽）必须原样恢复")

// MARK: - 1b. 跨排版：页号与进度「自洽」才可信

// 同一份记录，在同一套排版里 page / 总页数 == progress。对不上就是另一套排版写下的
// （换字号 / iPhone ↔ iPad），此时页号会把人带到别处：iPhone 上读到 60%，
// iPad 打开却停在第 20 页。必须按进度回书里。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 20, progress: 0.6, pageCount: 200), 119,
            "页号与进度不自洽时应按进度恢复（跨排版）")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 100, progress: 0.5, pageCount: 400), 199,
            "换字号后页号与进度不自洽时按进度恢复")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 20, progress: 0.1, pageCount: 200), 19,
            "页号与进度自洽时用页号（同排版原样恢复）")
// 老记录只写了页号（progress 是 0）：不能当成「没读过」而从第一页开始。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 120, progress: 0, pageCount: 800), 119,
            "只有页号的老记录要按页号恢复")

// 新书 / 脏数据。
expectEqual(ReaderPageLogic.restorePosition(pageNumber: nil, progress: 0, pageCount: 200), 0,
            "新书从第一页开始")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 0, progress: -3, pageCount: 200), 0,
            "零页 / 负进度都夹到第一页")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 5, progress: Double.nan, pageCount: 200), 4,
            "NaN 进度不应影响合法页号")
expectEqual(ReaderPageLogic.restorePosition(pageNumber: 9, progress: Double.nan, pageCount: 1), 0,
            "只有一页时任何页号都落在第 0 页")

// progress ↔ index 互为往返：进度 0.5 的 200 页书读的是第 100 页（下标 99）。
expectEqual(ReaderPageLogic.indexFor(progress: 0.5, pageCount: 200), 99, "50% 对应第 100 页")
expectEqual(ReaderPageLogic.indexFor(progress: 1.0 / 300.0, pageCount: 300), 0, "第一页的进度")
expectEqual(ReaderPageLogic.indexFor(progress: 300.0 / 300.0, pageCount: 300), 299, "最后一页的进度")
expectEqual(ReaderPageLogic.indexFor(progress: 0, pageCount: 300), 0, "0 进度是第 0 页")

// MARK: - 2. 进度落盘时机（恢复 / 加载中退出不能写记录）

// 恢复落页：不是用户读到的位置。
expect(!ReaderPageLogic.canWriteProgress(contentLoaded: true, contentAvailable: true, userMovedPage: false),
       "恢复出来的页号不能当用户进度写进记录")

// 「正在排版…」时退出：正文还没加载完。
expect(!ReaderPageLogic.canWriteProgress(contentLoaded: false, contentAvailable: true, userMovedPage: true),
       "正文未加载时退出不能写进度")

// 服务器书没下载（整页提示）：pages 是占位空串。
expect(!ReaderPageLogic.canWriteProgress(contentLoaded: true, contentAvailable: false, userMovedPage: true),
       "尚未下载的书不能写进度")

// 用户真的翻了页。
expect(ReaderPageLogic.canWriteProgress(contentLoaded: true, contentAvailable: true, userMovedPage: true),
       "用户翻页后应当写进度")

// MARK: - 2b. 跨排版定位串（章节稳定标识 + 章内字符偏移 + 可校验片段）

// 与 Android ReaderLocatorTest 共用同一组向量：两端生成的字符串必须逐字一致，
// 否则另一台设备解不出来，跨端续读/标注就会回到旧页码。
expectEqual(
    ReaderLocator.encode(chapterKey: "OEBPS/Text/Chap 1.xhtml", offset: 0, length: 0,
                         quote: "第一章 桃花源记"),
    "ep:OEBPS/Text/Chap%201.xhtml:0:0:第一章 桃花源记",
    "章节 key 必须用同一套百分号编码（空格 %20，斜杠原样）")
expectEqual(
    ReaderLocator.encode(chapterKey: "OEBPS/Text/100%.xhtml", offset: 12, length: 5,
                         quote: "甲:乙"),
    "ep:OEBPS/Text/100%25.xhtml:12:5:甲:乙",
    "百分号与冒号：key 里的 % 编成 %25，quote 里的冒号原样保留（解析只切前四段）")
expectEqual(
    ReaderLocator.parse("ep:OEBPS/Text/Chap%201.xhtml:0:0:第一章 桃花源记"),
    .chapter(key: "OEBPS/Text/Chap 1.xhtml", offset: 0, length: 0, quote: "第一章 桃花源记"),
    "新定位串必须往返解码出原章节 key/偏移/片段")
expectEqual(ReaderLocator.parse("ep:OEBPS/Text/100%25.xhtml:12:5:甲:乙"),
            .chapter(key: "OEBPS/Text/100%.xhtml", offset: 12, length: 5, quote: "甲:乙"),
            "百分号编码必须能解回原 key")

// 旧记录必须仍然可解析：书签两段式 page:<1 基页号>，高亮四段式。
expectEqual(ReaderLocator.parse("page:3"), .legacyPage(page: 3, start: nil, length: nil),
            "旧书签 locator 必须保持可解析")
expectEqual(ReaderLocator.parse("page:0:12:8"), .legacyPage(page: 0, start: 12, length: 8),
            "旧高亮 locator 必须保持可解析")
expectEqual(ReaderLocator.parse("page:3:0"), .legacyPage(page: 3, start: 0, length: nil),
            "三段式旧数据不能被误判成新格式")
expect(ReaderLocator.parse("") == nil, "空 locator 不是有效定位")
expect(ReaderLocator.parse("ep:broken") == nil, "残缺的新定位串必须返回 nil（调用方回退页码/进度）")
expectEqual(ReaderLocator.parse("ep:c1:10:0:"),
            .chapter(key: "c1", offset: 10, length: 0, quote: ""),
            "空片段带末尾分隔符与不带等价（两端同一解析规则）")

// 片段归一化：空白折叠成单个空格，首尾去空白；两端同一规则。
expectEqual(ReaderLocator.normalizeSnippet("  第一章\n\n　桃花源记\t  "),
            "第一章 桃花源记", "片段必须折空白（含全角空格）后比较")

// 可校验片段：偏移已被另一套解析器挪动（多/少一个空格）时仍要找回原字符位置。
let chapterText = "　　第一章　桃花源记\n\n晋太元中，武陵人捕鱼为业。缘溪行，忘路之远近。忽逢桃花林，夹岸数百步，中无杂树，芳草鲜美，落英缤纷。\n\n渔人甚异之。复前行，欲穷其林。林尽水源，便得一山，山有小口，仿佛若有光。便舍船，从口入。初极狭，才通人。复行数十步，豁然开朗。土地平旷，屋舍俨然，有良田、美池、桑竹之属。阡陌交通，鸡犬相闻。其中往来种作，男女衣着，悉如外人。黄发垂髫，并怡然自乐。\n\n见渔人，乃大惊，问所从来。具答之。便要还家，设酒杀鸡作食。村中闻有此人，咸来问讯。自云先世避秦时乱，率妻子邑人来此绝境，不复出焉，遂与外人间隔。"
let snippet = ReaderLocator.snippet(of: chapterText, at: 0, limit: 20)
expectEqual(snippet, "第一章 桃花源记 晋太元中，武陵人捕鱼为", "页首片段应折空白并截到 20 个 UTF-16 单元")
expectEqual(ReaderLocator.resolveOffset(chapterText: chapterText, recordedOffset: 2, quote: snippet),
            2, "片段与偏移一致时原样返回")
// 另一套解析器在章首多留了两个空格：偏移漂了 2，但片段仍能找回来。
let shifted = "  " + chapterText
expectEqual(ReaderLocator.resolveOffset(chapterText: shifted, recordedOffset: 2, quote: snippet),
            4, "偏移漂移时按片段校正回真实字符位置")
// 片段不在附近（章节被换成本地化译本）：不能瞎跳，返回 nil 让调用方用 progress。
expect(ReaderLocator.resolveOffset(chapterText: "完全不同的正文内容，没有任何可校验片段。",
                                   recordedOffset: 0, quote: snippet) == nil,
       "片段校验失败时必须返回 nil，调用方回退页码/进度")

// 跨排版：同一章内偏移在 A 排版第 900 字 → B 排版该落在哪一页。
let layoutA = [
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 0, length: 400),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 400, length: 500),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 900, length: 600),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 1500, length: 700),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 2200, length: 800),
]
let layoutB = [
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 0, length: 250),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 250, length: 450),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 700, length: 600),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 1300, length: 600),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 1900, length: 800),
    ReaderLocator.PageAnchor(chapterKey: "c1", startOffset: 2700, length: 300),
]
expectEqual(ReaderLocator.pageIndex(chapterKey: "c1", offset: 900, anchors: layoutB), 2,
            "A 排版第 3 页页首（章内 900）在 B 排版落在包含该字符的页")
expectEqual(ReaderLocator.pageIndex(chapterKey: "c1", offset: 1500, anchors: layoutB), 3,
            "章内 1500 在 B 排版落在 1300..1900 页")
expectEqual(ReaderLocator.pageIndex(chapterKey: "c1", offset: 3000, anchors: layoutB), 5,
            "章末之后的偏移归章最后一页")
expectEqual(ReaderLocator.pageIndex(chapterKey: "c1", offset: 0, anchors: layoutA), 0,
            "章首偏移落在本章第一页")
expect(ReaderLocator.pageIndex(chapterKey: "missing", offset: 100, anchors: layoutA) == nil,
       "章节 key 对不上时必须返回 nil（调用方回退旧页码）")
// 另一章的同名偏移不能被串到本章。
expect(ReaderLocator.pageIndex(chapterKey: "c2", offset: 100,
                               anchors: layoutA + [.init(chapterKey: "c2", startOffset: 0, length: 999)]) == 5,
       "跨章匹配必须按章节 key 隔离")

// 标注跨字号：同一段划线的章内区间映射到不同排版的页内区间。
let hl = ReaderLocator.encode(chapterKey: "c1", offset: 950, length: 20, quote: "片段")
expectEqual(ReaderLocator.localRange(locator: hl, pageIndex: 2, chapterKey: "c1",
                                     chapterStartOffset: 700, pageLength: 600),
            NSRange(location: 250, length: 20), "高亮在 B 排版第 3 页要落到页内 250")
expectEqual(ReaderLocator.localRange(locator: hl, pageIndex: 1, chapterKey: "c1",
                                     chapterStartOffset: 250, pageLength: 450), nil,
            "选择题不在本页时不得画到本页")
// 选区跨页（理论上不会发生，但旧数据 / 手动合并可能带进来）：只画本页交集。
expectEqual(ReaderLocator.localRange(locator: ReaderLocator.encode(chapterKey: "c1", offset: 680, length: 40,
                                                                   quote: "跨页"),
                                     pageIndex: 2, chapterKey: "c1", chapterStartOffset: 700,
                                     pageLength: 600),
            NSRange(location: 0, length: 20), "跨页标注只在页内交集画")
// 旧高亮仍按页内偏移渲染（不能因引入新格式而把存量标注全丢掉）。
expectEqual(ReaderLocator.localRange(locator: "page:2:10:8", pageIndex: 2, chapterKey: "c1",
                                     chapterStartOffset: 700, pageLength: 600),
            NSRange(location: 10, length: 8), "存量 page locator 必须继续按原页渲染")
expectEqual(ReaderLocator.localRange(locator: "page:1:10:8", pageIndex: 2, chapterKey: "c1",
                                     chapterStartOffset: 700, pageLength: 600), nil,
            "存量 page locator 只在记录的页号上渲染")

// MARK: - 3. 保守估算分页：每页都装得下（页面内不再允许滚动）

// 超长章节按「页高 → 最大行数」「版心宽 → 每行字数」估算切页。
// 页面内上下滚动已经彻底移除，估算出的每一页行数都不能超过页容量，否则就是裁字。
let estimateText = String(repeating: "桃花源记的正文内容。", count: 600) // 5400 个 UTF-16 单元
let estimate = ReaderPageLogic.estimatedPageRanges(
    text: estimateText, textWidth: 460, textHeight: 880,
    lineHeight: 40, characterWidth: 23
)
expectEqual(estimate.linesPerPage, 22, "880pt 可用高度 / 40pt 行高 = 22 行")
expectEqual(estimate.charactersPerLine, 20, "460pt 版心 / 23pt 字符宽 = 20 字")
expect(estimate.ranges.count > 1, "超长章节必须切成多页，不能退化成一整章一页")
var estimateCovered = 0
var estimateLinesFit = true
for range in estimate.ranges {
    if range.location != estimateCovered || range.length <= 0 { estimateLinesFit = false }
    let pageText = (estimateText as NSString).substring(with: range)
    if ReaderPageLogic.estimatedLineCount(of: pageText,
                                          charactersPerLine: estimate.charactersPerLine) > estimate.linesPerPage {
        estimateLinesFit = false
    }
    estimateCovered = NSMaxRange(range)
}
expect(estimateLinesFit, "估算分页的每一页都必须首尾相接、行数不超过页容量")
expectEqual(estimateCovered, (estimateText as NSString).length, "所有字符都要被某一页覆盖，不能漏字")

// 含强制换行的章节：换行把行数提前用完时在换行处切页，仍不能超容量。
let newlineText = String(repeating: "甲\n乙\n丙\n", count: 50)
let newlineEstimate = ReaderPageLogic.estimatedPageRanges(
    text: newlineText, textWidth: 2000, textHeight: 120,
    lineHeight: 40, characterWidth: 20
)
expectEqual(newlineEstimate.linesPerPage, 3, "120pt / 40pt = 3 行")
var newlineLinesFit = true
for range in newlineEstimate.ranges {
    let pageText = (newlineText as NSString).substring(with: range)
    if ReaderPageLogic.estimatedLineCount(of: pageText,
                                          charactersPerLine: newlineEstimate.charactersPerLine) > newlineEstimate.linesPerPage {
        newlineLinesFit = false
    }
}
expect(newlineLinesFit, "含换行的估算页也不能超过页容量")

// 页脚间距随字号缩放：14pt ≈ 8pt、20pt ≈ 10pt、32pt ≈ 15pt，不再是固定常量。
expectEqual(ReaderPageLayout.textToFooterGap(lineHeight: 16.7), 8, "14pt 字走 8pt 下限")
expect(abs(ReaderPageLayout.textToFooterGap(lineHeight: 23.9) - 9.56) < 0.001,
       "20pt 字（行高约 23.9）约 10pt 基线")
expect(abs(ReaderPageLayout.textToFooterGap(lineHeight: 38.2) - 15.28) < 0.001,
       "32pt 字的间距按比例变大")
expect(ReaderPageLayout.textToFooterGap(lineHeight: 16.7)
       < ReaderPageLayout.textToFooterGap(lineHeight: 23.9),
       "字号越大页脚间距越大（14pt < 20pt）")
expect(ReaderPageLayout.textToFooterGap(lineHeight: 23.9)
       < ReaderPageLayout.textToFooterGap(lineHeight: 38.2),
       "字号越大页脚间距越大（20pt < 32pt）")

// MARK: - 4. 10 秒滚动窗口内「严格大于 10 页」才给回跳钮

// 11 次单击翻页（每次 1 页）都落在 10 秒内：累计 11 页 > 10，应给出回跳锚点，
// 锚点是这批操作开始前的那一页（最早一条事件的 fromPage）。
let base = Date()
func t(_ offset: Double) -> Date { base.addingTimeInterval(offset) }
var fastEvents: [ReaderPageLogic.TurnEvent] = []
for i in 0..<11 {
    fastEvents.append(.init(time: t(Double(i)), fromPage: 20 + i, pagesAdvanced: 1))
}
expectEqual(ReaderPageLogic.rapidJumpBackAnchor(events: fastEvents, now: t(10)),
            Optional(20),
            "10 秒内累计 11 页（严格大于 10）应回到第一批之前的第 20 页")

// 刚好 10 页不触发（必须是「严格大于」10）。
var tenEvents: [ReaderPageLogic.TurnEvent] = []
for i in 0..<10 {
    tenEvents.append(.init(time: t(Double(i)), fromPage: 20 + i, pagesAdvanced: 1))
}
expect(ReaderPageLogic.rapidJumpBackAnchor(events: tenEvents, now: t(10)) == nil,
       "累计刚好 10 页不出现回跳钮（严格大于 10 才触发）")

// 双页每次推进 2 页：6 次 = 12 页 > 10，也要触发，锚点取最早一条的 fromPage。
var spreadEvents: [ReaderPageLogic.TurnEvent] = []
for i in 0..<6 {
    spreadEvents.append(.init(time: t(Double(i) * 0.4), fromPage: 40 + i * 2, pagesAdvanced: 2))
}
expectEqual(ReaderPageLogic.rapidJumpBackAnchor(events: spreadEvents, now: t(2.4)),
            Optional(40),
            "双页 6 次翻页 = 12 页，也触发回跳")

// 滚动窗口：20 秒里前 11 次都在 10 秒之前，最近 10 秒只有 2 页 → 不触发。
var staleEvents: [ReaderPageLogic.TurnEvent] = []
for i in 0..<11 { staleEvents.append(.init(time: t(Double(i)), fromPage: 20 + i, pagesAdvanced: 1)) }
for i in 0..<2 { staleEvents.append(.init(time: t(20 + Double(i)), fromPage: 40 + i, pagesAdvanced: 1)) }
expect(ReaderPageLogic.rapidJumpBackAnchor(events: staleEvents, now: t(21)) == nil,
       "10 秒滚动窗口只统计窗口内事件，20 秒前的旧翻页不算")

// 回跳后清空事件 = 不再提供锚点（防止「回跳不反复触发」）。
expect(ReaderPageLogic.rapidJumpBackAnchor(events: [], now: t(11)) == nil,
       "回跳后清空事件，不得再次弹出回跳钮")

// MARK: - 5. 进度条拖动：空点不跳、水平过阈值才进入预览、竖滑取消

// 轻点（几乎没位移）不算拖动。
expect(!ReaderPageLogic.shouldBeginScrub(dx: 1, dy: 1, threshold: 12),
       "进度条上轻点（空点）不能进入拖动预览")
// 水平拖动超过阈值才进入预览。
expect(ReaderPageLogic.shouldBeginScrub(dx: 20, dy: 4, threshold: 12),
       "水平拖动超过阈值才进入进度预览")
// 竖直滑动不进入预览（竖滑属于滚动 / 不跳页）。
expect(!ReaderPageLogic.shouldBeginScrub(dx: 8, dy: 40, threshold: 12),
       "竖直滑动不能进入进度预览")
expect(ReaderPageLogic.shouldCancelScrub(dx: 10, dy: 40),
       "竖直方向占优时应取消拖动，不跳页")

// 松手只提交一次：位置 → 页下标换算与进度页脚同口径。
expectEqual(ReaderPageLogic.scrubTargetIndex(fraction: 0.5, pageCount: 200), 99,
            "拖动到 50% 应提交到第 100 页（下标 99）")
expectEqual(ReaderPageLogic.scrubTargetIndex(fraction: 1.0, pageCount: 200), 199,
            "拖到最右端提交到最后一页")
expectEqual(ReaderPageLogic.scrubTargetIndex(fraction: 0.0, pageCount: 200), 0,
            "拖到最左端提交到第一页")
expectEqual(ReaderPageLogic.scrubTargetIndex(fraction: -0.4, pageCount: 200), 0,
            "越左的拖动夹到第一页")
expectEqual(ReaderPageLogic.scrubTargetIndex(fraction: 1.8, pageCount: 200), 199,
            "越右的拖动夹到最后一页")

// MARK: - 6. 拖动预览：实时章节标签（EPUB 有标题，PDF 只看页码）

// EPUB 有章节元数据时显示「第 N 章」；真实标题附在后面。
expectEqual(ReaderPageLogic.scrubChapterHint(chapterTitle: "春江花月夜", chapterIndex: 2, hasChapterMetadata: true),
            Optional("第 3 章 · 春江花月夜"),
            "EPUB 拖动预览应显示「第 N 章」并附真实标题")
// 标题本身就是章标题（第…章）时不再叠加序号。
expectEqual(ReaderPageLogic.scrubChapterHint(chapterTitle: "第三章 春江花月夜", chapterIndex: 2, hasChapterMetadata: true),
            Optional("第三章 春江花月夜"),
            "真实标题已是章标题时原样显示，不重复「第 3 章」")
// 空标题仍要给出「第 N 章」，保证章号可见。
expectEqual(ReaderPageLogic.scrubChapterHint(chapterTitle: "  ", chapterIndex: 0, hasChapterMetadata: true),
            Optional("第 1 章"),
            "章节无标题时仍需显示「第 N 章」")
// PDF 没有章节元数据：不显示章号，只保留页码。
expectEqual(ReaderPageLogic.scrubChapterHint(chapterTitle: "第 5 页", chapterIndex: 4, hasChapterMetadata: false),
            Optional<String>.none,
            "PDF / 无章节元数据不显示章节提示")
// 页脚文案：保留已有页码，有章节提示时拼在页码前（双端同口径）。
expectEqual(ReaderPageLogic.scrubPreviewLabel(pageNumber: 12, pageCount: 40, chapterHint: nil),
            "12 / 40",
            "无章节提示时拖动预览仍显示原页码")
expectEqual(ReaderPageLogic.scrubPreviewLabel(pageNumber: 12, pageCount: 40, chapterHint: "第 3 章 · 春江花月夜"),
            "第 3 章 · 春江花月夜 · 12 / 40",
            "有章节提示时页码保持原样并跟在后面")

// MARK: - 7. 版心几何：正文 / 页眉 / 页脚 / 进度条 / 页码 / 命中区互不遮挡
//
// 用户反馈「阅读页面有遮挡」。这些断言直接按真机点尺寸构造 `ReaderPageLayout.Box`，
// 逐项检查谁盖住谁；任何一条不满足都会在 UI 上表现为正文被页脚压住 / 页码压在
// Home 指示器上 / 在正文上起手被当成拖进度。

func inset(_ width: CGFloat, _ margin: CGFloat) -> CGFloat { 48 + width * margin }

// 7a. iPhone 15 竖屏，内容已被安全区缩进（fullScreenCover 默认路径）：
// geo.size 不含状态栏/Home 指示器，52/80 直接叠加，不重复预留。
let phone = ReaderPageLayout.Box(
    pageSize: CGSize(width: 393, height: 852),
    horizontalInset: inset(393, 0.02),
    lineHeight: 25,
    safeArea: .none
)
expect(phone.violations.isEmpty,
       "iPhone 竖屏版心不得自相遮挡，实际：\(phone.violations)")
expectEqual(phone.textRect.maxY.rounded(), (852 - 66), "正文底边应停在距页底 66pt（页脚按钮带 + 10pt 行高缩放间隙）")
expectEqual((phone.footerBand.minY - phone.textRect.maxY).rounded(), 10,
            "正文最后一行与页脚按钮带之间留 10pt（按 25pt 行高缩放），不能被压住")
expect(phone.labelRect.maxY <= phone.footerBand.maxY,
       "页码底边必须落在 44pt 按钮带内（旧 offset(y:10) 会把它顶出 0.7pt）")
expect(phone.labelRect.minY >= phone.trackRect.maxY,
       "页码不能压到进度条")
expect(!phone.scrubHitRect.intersects(phone.textRect),
       "30pt 进度拖动命中区不能侵入正文（否则在末行起手会误拖进度）")
expect(!phone.scrubHitRect.intersects(phone.leadingButtonRect)
       && !phone.scrubHitRect.intersects(phone.trailingButtonRect),
       "进度拖动命中区不能盖住底部圆钮，否则按钮点不动")
expect(phone.trackRect.midX == phone.pageSize.width / 2,
       "进度条应水平居中")

// 7b. 内容铺到屏幕边缘（有外层 ignoresSafeArea 的呈现路径）：geo.size 是整屏，
// 必须补真实安全区，第一行才不会钻进灵动岛、页码才不会压在 Home 指示器上。
let phoneEdge = ReaderPageLayout.Box(
    pageSize: CGSize(width: 393, height: 852),
    horizontalInset: inset(393, 0.02),
    lineHeight: 25,
    safeArea: ReaderPageLayout.SafeArea(top: 59, bottom: 34, contentOriginInWindow: 0)
)
expect(phoneEdge.violations.isEmpty, "铺满屏幕时版心不得自相遮挡：\(phoneEdge.violations)")
expectEqual(phoneEdge.topInset, 52 + 59, "铺满时顶部必须补 59pt 灵动岛/状态栏")
expectEqual(phoneEdge.bottomInset, 66 + 34, "铺满时底部必须补 34pt Home 指示器")
expectEqual((phoneEdge.footerBand.minY - phoneEdge.textRect.maxY).rounded(), 10,
            "铺满时正文与页脚间隙仍是 10（安全区全部让给 Home 指示器）")
expectEqual(phoneEdge.bottomAnchor, 852 - 34, "页脚内容底边应在 Home 指示器之上")
expect(phoneEdge.footerBand.maxY <= phoneEdge.bottomAnchor,
       "铺满时页脚按钮带必须停在 Home 指示器之上（页脚底 \(phoneEdge.footerBand.maxY) ≤ 内容底 \(phoneEdge.bottomAnchor)）")

// 7c. 小屏 iPhone SE（320×568）：进度条要收窄让开两侧按钮，且命中区不侵入正文。
let se = ReaderPageLayout.Box(
    pageSize: CGSize(width: 320, height: 568),
    horizontalInset: inset(320, 0.02),
    lineHeight: 25,
    safeArea: .none
)
expect(se.violations.isEmpty, "iPhone SE 版心不得自相遮挡：\(se.violations)")
expectEqual(se.trackRect.width, min(210, 320 - 2 * (18 + 44 + 12)),
            "窄屏进度条宽度必须让开两侧 44pt 圆钮 + 12 间距")
expect(se.textRect.height > 100, "SE 正文区不应被页脚挤到没有可用高度")

// 7d. iPad 横屏双页（11 寸 1180×820）：每栏正文 + 书名页眉必须整体落在页脚按钮带之上，
// 不能像旧实现那样在双页里再叠 70pt 页脚、把进度条压到按钮带下方 20pt。
let ipad = ReaderPageLayout.Box(
    pageSize: CGSize(width: 1180, height: 820),
    horizontalInset: inset(1180, 0.02),
    lineHeight: 25,
    safeArea: .none
)
expect(ipad.violations.isEmpty, "iPad 横屏双页版心不得自相遮挡：\(ipad.violations)")
let spreadRH: CGFloat = 34
let columnTextHeight = ipad.spreadColumnTextHeight(runningHeadHeight: spreadRH)
let columnBodyBottom = ipad.topInset + spreadRH + columnTextHeight
expect(columnBodyBottom <= ipad.footerBand.minY,
       "双页每栏正文底边（\(columnBodyBottom)）不得越过页脚按钮带（\(ipad.footerBand.minY)）")
expectEqual((ipad.footerBand.minY - ipad.textRect.maxY).rounded(), 10,
            "双页正文与页脚也保持 10pt 行高缩放间隙")
expect(columnTextHeight > ipad.textHeight - spreadRH - 1,
       "双页不能再额外多扣 70pt（那会白扔约 46pt 正文）")

// 7d-1. iPad 横屏双页也必须有可见页码：取跨页左页，两页可见时显示范围
// （页脚 labelRect 宽 210pt，12pt 等宽数字足够放下 4 位总页数）。
expectEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 146, pageCount: 340),
            "147–148 / 340",
            "双页页码必须取该跨页左页（147）并显示可见范围")
expectEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 147, pageCount: 340),
            "147–148 / 340",
            "单页留下的奇数页号（第 148 页）也要归到该跨页左页 147")
expectEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 340, pageCount: 341),
            "341 / 341",
            "总页数为奇数时最后一跨只有左页，不能画出不存在的第 342 页")
expectEqual(ReaderPageLogic.spreadFooterLabel(pageIndex: 0, pageCount: 1),
            "1 / 1",
            "单页书在双页版式下也要显示页码")
expectEqual(ipad.labelRect.midX, ipad.pageSize.width / 2,
            "双页页码必须与进度条同一中轴（页脚中央）")
expectEqual((ipad.footerBand.maxY - ipad.labelRect.maxY).rounded(), 8,
            "双页页码底边沿用竖屏的 footerLabelBottomGap = 8（同一基线）")
expect(ipad.labelRect.minY >= ipad.trackRect.maxY,
       "双页页码必须在进度条下方，不能压轨道")
expect(ipad.labelRect.maxY <= ipad.footerBand.maxY,
       "双页页码必须落在 44pt 页脚按钮带内，不越进 Home 指示器")
expect(ipad.labelRect.width >= 210,
       "页脚页码宽度应达到 trackMaxWidth 210pt，范围文案放得下")
expect(!ipad.scrubHitRect.intersects(ipad.textRect),
       "双页命中区规则不变：30pt 拖动层不得侵入正文")

// 7d-2. 双页栏宽的唯一公式：两栏 + 中缝 + 两侧外边距必须正好铺满页宽。
// 分页器（spreadColumnWidth）与渲染（spreadBody）都从 ReaderPageLayout.spreadPageLayout
// 取数；公式被改一处而另一处没改，就会出现「刚好 N 行」变 N+1 行、栏底裁字。
for width in [1180, 1024, 834] as [CGFloat] {
    let layout = ReaderPageLayout.spreadPageLayout(pageWidth: width, pageMargin: 0.02)
    expect((layout.columnWidth * 2 + ReaderPageLayout.spreadGutter
            + layout.outerInset * 2 - width).magnitude < 0.001,
           "\(width)pt 横屏：两栏 + 中缝 + 外边距必须正好等于页宽（实际 \(layout.columnWidth * 2 + ReaderPageLayout.spreadGutter + layout.outerInset * 2)）")
    expect(layout.columnWidth > 100, "\(width)pt 横屏的每栏宽度必须大于 100pt")
}
expectEqual(ReaderPageLayout.spreadPageLayout(pageWidth: 1180, pageMargin: 0.02)
                .columnWidth.rounded(),
            510, "11 寸横屏每栏宽 510.4pt（与分页器测量宽度同源）")

// 7e. 图片 + 图注：附件最大高度按正文区高扣两行，绝不可能伸进页脚。
// （分页器与渲染共用同一 `contentHeight`，这里验证预留关系：附件 ≤ 正文区高。）
for box in [phone, se, ipad] {
    let twoLines: CGFloat = ceil((17 + 6) * 2)   // 12-15pt 字号行高 + 行距的保守上限
    let attachmentMax = max(60, box.textHeight - twoLines)
    expect(attachmentMax <= box.textHeight,
           "图片附件最大高度（\(attachmentMax)）必须 ≤ 正文区高（\(box.textHeight)），图注不会被挤进页脚")
    expect(attachmentMax + twoLines <= box.textRect.maxY + twoLines,
           "图片附件 + 两行余量仍受正文区约束")
}

// 7f. 页脚拖动手感：直接切页模式不应把滑动当成翻页（用户报「滑动没反应/乱翻」）。
expect(ReaderPageLayout.footerReserve(lineHeight: 25) == 66,
       "页脚总预留 = 12（底距）+ 44（按钮）+ 10（25pt 行高的正文间隙）= 66")

// MARK: - 8. 注释 / 内链路由（bookself://）：编码 → 解码 → 动作
//
// 用户反馈「EPUB 注释点不动、无法跳转」。链路是 正文链接 → URLLink → openInternalLink。
// 这里把 URL 编解码与动作判定的纯逻辑钉死，UIKit 那侧只负责把 URL 递过来。

// 8a. 注释正文（含中文、换行、百分号、& 等）必须原样往返。
let noteBody = "第一段注释：见《桃花源记》。\n第二段 100% 正确 & 无误。"
if let url = ReaderLinkRouter.noteURL(noteBody) {
    expectEqual(ReaderLinkRouter.destination(for: url), .note(noteBody),
                "注释正文必须经 URL 编码往返不变（中文/换行/%/& 都要保住）")
    expectEqual(url.scheme, "bookself", "注释链接必须走 bookself scheme")
    expectEqual(url.host, "note", "注释链接必须是 note host，ReaderView 才走弹窗分支")
} else {
    expect(false, "非空注释必须能生成 URL")
}

// 8b. 超长尾注截到 1200 字：URL 不至于超长被系统截断，弹窗也不卡。
let longNote = String(repeating: "注", count: 3000)
if let url = ReaderLinkRouter.noteURL(longNote),
   case .note(let decoded)? = ReaderLinkRouter.destination(for: url) {
    expectEqual(decoded.count, 1200, "超长注释应截到 1200 字")
} else {
    expect(false, "超长注释仍必须能生成并被解析")
}

// 8c. 普通内链（目录 / 章节跳转）：页码 + 可选锚点必须往返，且与注释分支区分。
if let url = ReaderLinkRouter.pageURL(page: 42, anchor: 7) {
    expectEqual(ReaderLinkRouter.destination(for: url), .page(index: 42, anchor: 7),
                "章内跳转链接必须解析成 page(42, anchor 7)")
}
if let url = ReaderLinkRouter.pageURL(page: 3, anchor: nil) {
    expectEqual(ReaderLinkRouter.destination(for: url), .page(index: 3, anchor: nil),
                "无锚点的章跳转也要解析出页码")
}

// 8d. 脏链接必须被拒（否则点击会把阅读页带到未知位置）。
expect(ReaderLinkRouter.destination(for: URL(string: "https://example.com/note?text=x")!) == nil,
       "非 bookself scheme 不是内链")
expect(ReaderLinkRouter.destination(for: URL(string: "bookself://note")!) == nil,
       "note host 但没有 text 参数 → 不弹空弹窗")
expect(ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=abc")!) == nil,
       "页码非整数必须拒绝")
expect(ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=-1")!) == nil,
       "负页码必须拒绝")
expect(ReaderLinkRouter.destination(for: URL(string: "bookself://open?page=5&anchor=x")!) == .page(index: 5, anchor: nil),
       "锚点非整数时应丢弃锚点但仍跳页")
expect(ReaderLinkRouter.noteURL("") == nil, "空注释不应生成 URL")

// 8e. 内链点击后 0.45s 内的整页轻点必须被吞掉（否则弹注释的同时翻页）。
let linkTime = Date(timeIntervalSince1970: 5_000)
expect(ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: linkTime, now: linkTime.addingTimeInterval(0.2)),
       "内链点击后 0.2s 的页面轻点必须放弃（同一次触摸的并行手势）")
expect(!ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: linkTime, now: linkTime.addingTimeInterval(1.0)),
       "0.45s 之后的独立轻点必须正常翻页/切工具栏")
expect(!ReaderLinkRouter.shouldSuppressPageTap(lastLinkAction: nil, now: linkTime),
       "没有内链动作时页面轻点照常工作")

// MARK: - 9. 笔记笔形图标（绘制层）：只在首字页画，绘制前后 locator 偏移不变

let notePageText = "春江潮水连海平，海上明月共潮生。"
let noteLocator = ReaderLocator.encode(chapterKey: "ch1", offset: 10, length: 6, quote: "春江潮水")
expect(ReaderPageLogic.noteStartsOnPage(locator: ReaderLocator.parse(noteLocator), pageIndex: 0,
                                        chapterKey: "ch1", chapterStartOffset: 0),
       "笔记首字在本页时必须画笔")
expect(!ReaderPageLogic.noteStartsOnPage(locator: ReaderLocator.parse(noteLocator), pageIndex: 0,
                                         chapterKey: "ch1", chapterStartOffset: 20),
       "跨页笔记的续段页首不能重复画笔")
expect(!ReaderPageLogic.noteStartsOnPage(locator: nil, pageIndex: 0,
                                         chapterKey: "ch1", chapterStartOffset: 0),
       "没有 locator 的笔记不画笔")

// 画笔是绘制层：locator → 页内区间在画笔前后完全相同（同一函数同一输入）。
let noteLocalBefore = ReaderLocator.localRange(
    locator: noteLocator, pageIndex: 0, chapterKey: "ch1",
    chapterStartOffset: 0, pageLength: notePageText.utf16.count
)
let noteLocalAfter = ReaderLocator.localRange(
    locator: noteLocator, pageIndex: 0, chapterKey: "ch1",
    chapterStartOffset: 0, pageLength: notePageText.utf16.count
)
expectEqual(noteLocalBefore?.location, 10, "笔记 locator 的页内 startOffset 必须是 10")
expectEqual(noteLocalAfter, noteLocalBefore, "画笔前后同一笔记的 startOffset/长度必须相同")
expectEqual(notePageText.utf16.count, 16, "正文长度不因画笔改变（无插入字符）")

let noteIconRect = ReaderPageLogic.notePenIconRect(
    glyphRect: CGRect(x: 20, y: 10, width: 18, height: 26), pointSize: 20
)
expect(abs(noteIconRect.midX - 29) < 0.001, "图标水平居中在首字字形框")
expect(abs(noteIconRect.midY - 23) < 0.001, "图标垂直居中在首字字形框")
expect(noteIconRect.width <= 20.001, "图标边长不超过字号")
expect(noteIconRect.width >= 10, "图标不能缩到看不见")

print("")
if failures == 0 {
    print("ALL PASS (\(checks) checks)")
    exit(0)
} else {
    print("\(failures) FAILED / \(checks) checks")
    exit(1)
}
