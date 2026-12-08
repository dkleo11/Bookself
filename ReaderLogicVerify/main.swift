// 独立回归测试：不需要模拟器，直接编译真实生产文件 ReaderPageLogic.swift 后运行。
//
//   swiftc -O Bookself/Features/Reader/ReaderPageLogic.swift \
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

// MARK: - 3. 整章一页必须能页内滚动（iPad 双页 / 分页失败回退）

// iPad 横屏双页 = 一章一页；章比屏幕高，不能滚就永远读不到后半章。
expect(ReaderPageLogic.needsInternalScrolling(spread: true, paginated: false),
       "iPad 双页（一章一页）必须允许页内滚动，否则章末丢字")

// 分页失败 / 版心太窄时回退成「一章一页」，同样要能滚。
expect(ReaderPageLogic.needsInternalScrolling(spread: false, paginated: false),
       "未分页的整章页必须允许页内滚动")

// 已经分好页的页绝不能滚：允许滚动就能把分页裁掉的末行拖出来。
expect(!ReaderPageLogic.needsInternalScrolling(spread: false, paginated: true),
       "已分页的页必须禁止滚动")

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

print("")
if failures == 0 {
    print("ALL PASS (\(checks) checks)")
    exit(0)
} else {
    print("\(failures) FAILED / \(checks) checks")
    exit(1)
}
