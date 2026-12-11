import Foundation
import CoreGraphics

/// 阅读页里「不依赖 UIKit」的决策：启动恢复位置、进度落盘时机、分页失败时的保守估算切页。
///
/// 单独放在纯 Foundation 文件里，是为了让这些判断能被独立测试直接跑 RED/GREEN，
/// 不需要编译 App、不需要模拟器；App 侧 `ReaderView` 只是调用方。
enum ReaderPageLogic {

    // MARK: 启动恢复位置

    /// 记录（或旧 UserDefaults）给出的位置 → 当前排版下的 0 基页下标。
    ///
    /// - 页号在当前分页里存在、且与进度自洽（`页号 / 总页数 == progress`）：原样用。
    ///   同排版重开书属于这种情况，不会被换算弄漂。
    /// - 页号越界（换过字号 / 从 iPhone 换到 iPad 双页）：按 progress 比例回到书里。
    ///   **绝不夹到最后一页**——那等于把「读到一半」变成「已读完」，退出时还会把
    ///   100% 推给服务器覆盖另一台设备。
    /// - 页号在范围内但与进度对不上：这条记录是另一套排版写下的（iPhone 上读到 60%，
    ///   iPad 打开却是第 20 页），同样以进度为准。
    /// - 只有 progress 没有页码：按比例换算，不要退回第一页。
    static func restorePosition(pageNumber: Int?, progress: Double, pageCount: Int) -> Int {
        let count = max(pageCount, 1)
        let safeProgress = progress.isFinite ? min(max(progress, 0), 1) : 0

        if let pageNumber, pageNumber > 0 {
            let index = pageNumber - 1
            if index < count {
                // 老记录只写了页号（progress 还是 0）：按页号恢复。
                if safeProgress <= 0 { return index }
                // 我们自己的写入永远满足 page / 总页数 == progress；留 1.5 页余量
                // 容忍计数口径的微小差异，不把同排版误判成「换了排版」。
                let implied = Double(pageNumber) / Double(count)
                if abs(implied - safeProgress) * Double(count) <= 1.5 { return index }
                return indexFor(progress: safeProgress, pageCount: count)
            }
            if safeProgress > 0 { return indexFor(progress: safeProgress, pageCount: count) }
            // 页号越界且没有任何进度信息：落第一页，绝不落末页。
            // 落末页会被 adoptRestoredPage 当成 100% 写回书库，退出时还会
            // markFinished 并把「已读完」推给服务器，覆盖另一台设备的位置。
            return 0
        }
        return indexFor(progress: safeProgress, pageCount: count)
    }

    /// locator 与 progress 的允许偏差：max(2 页, 总页数的 2%)。
    /// 书末大量插图 / 附录页会让「字符比例」和「页数比例」差出十几个百分点；
    /// 落在这个容差之外说明两者锚的不是同一处，恢复位置必须以 progress 为准。
    static let locatorProgressTolerance = 0.02

    /// 打开书时的最终落页：`progress` / `page` 是主口径，locator 只在
    /// 「progress 缺失（<=0，老记录或外部工具只写了 locator）」时兜底。
    ///
    /// 背景（《伦敦蒙难记》实测）：服务器记录 progress=0.655 / page=154 /
    /// locator=ep:…text00012.html:3470…，但 locator 解析时 `paginated` 还没赋值，
    /// `pageAnchors()` 回退成「每章一条、startOffset=0」的章节级锚点，只解到该章
    /// 起始页 12（2%）。书库卡片显示 66%，打开却回到 2%。恢复位置不能以这种
    /// 不可靠的 locator 为准：
    /// - 先按 `restorePosition(pageNumber:progress:pageCount:)` 得到主值（同排版
    ///   且与 progress 自洽时直接采用记录页号，否则按 progress 换算）；
    /// - locator 只在与主值相差不超过 `max(2, 2% 总页数)` 时采用（同排版下它更精确，
    ///   能消掉 progress 的取整差）；
    /// - 偏差大（旧章节级锚点 / 字符比例与页数比例口径不同）→ 弃用 locator。
    static func resolveRestoredPage(
        pageNumber: Int?,
        progress: Double,
        pageCount: Int,
        locatorPage: Int?
    ) -> Int {
        let count = max(pageCount, 1)
        let safeProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let primary = restorePosition(pageNumber: pageNumber, progress: safeProgress, pageCount: count)
        guard let locatorPage, locatorPage >= 0, locatorPage < count else { return primary }
        // progress 缺失（老记录 / 外部工具只写了 locator）：locator 是唯一精确来源。
        if safeProgress <= 0 { return locatorPage }
        // locator 是「章节 key + 章内字符偏移」，与排版无关，是跨设备唯一精确锚点。
        // progress 是「页数比例」，不同排版的页数分布不均（起章另起页、插图页），
        // 实测同一 46% 在 iPad 落到「第五章 1/14」、iPhone 落到「第六章 5/14」，
        // 差一整章。所以 locator 与 progress 换算页足够接近时以 locator 为准；
        // 偏差超过 max(2, 2% 总页数) 说明两者锚的不是同一处（典型是分页器未就绪时
        // 解出的章节起始页），必须回退到 progress，避免打开书跳回章首。
        let tolerance = max(2, Int((Double(count) * locatorProgressTolerance).rounded()))
        if abs(locatorPage - primary) <= tolerance { return locatorPage }
        return primary
    }

    /// progress = 已读页数 / 总页数（页脚、书库卡片与记录都用这个口径）。
    static func indexFor(progress: Double, pageCount: Int) -> Int {
        let count = max(pageCount, 1)
        guard progress.isFinite, progress > 0 else { return 0 }
        let readPages = Int((min(progress, 1) * Double(count)).rounded(.up))
        return min(max(readPages - 1, 0), count - 1)
    }

    // MARK: 重新阅读已读完的书

    /// 打开一本「已读完」的书时，恢复落页用的进度。
    ///
    /// 已读完的书，记录里的 progress 通常是 1（或末页页码），直接恢复会落到书末
    /// 100%，用户从第一页重新读起反而被顶到最后一页。重新阅读必须优先用标记完成
    /// 前保存的 `progressBeforeFinish`；没有快照（旧数据 / 在末页直接标记）或快照
    /// 本身已经是 100% 时回到第一页（0），绝不落到末页。
    static func resumeProgressAfterFinish(progressBeforeFinish: Double?) -> Double {
        guard let value = progressBeforeFinish, value.isFinite else { return 0 }
        let clamped = min(max(value, 0), 1)
        return clamped >= 1 ? 0 : clamped
    }

    // MARK: 进度落盘

    /// 能不能把当前页写进阅读记录。
    ///
    /// 只认「用户自己翻到的页」。恢复落页、旋转 / 改字号后的程序化落页、
    /// 正文还没加载完就退出（「正在排版…」）都不算读到的位置，写进去只会污染
    /// 记录：最典型的是把按旧排版算出的页号夹成最后一页 → 100% → 已读完。
    static func canWriteProgress(contentLoaded: Bool, contentAvailable: Bool, userMovedPage: Bool) -> Bool {
        contentLoaded && contentAvailable && userMovedPage
    }

    // MARK: 保守估算分页（真实分页算不出来时的降级路径）

    /// 保守估算的分页结果。`textHeight` 是这一页**可用于正文**的高度（调用方已扣页底余量），
    /// 每页最多 `linesPerPage` 行、每行最多 `charactersPerLine` 个 UTF-16 单元。
    struct EstimatedPagination: Equatable {
        let ranges: [NSRange]
        let linesPerPage: Int
        let charactersPerLine: Int
    }

    /// 分页器真正失败 / 抛不出可用结果时的兜底：按行高与字符宽度估算切页。
    ///
    /// 只允许横向翻页，所以每一页都必须能被正文框完整装下：先把页高换算成最大行数，
    /// 再把版心宽换算成每行最多几个字符，超出的部分切到下一页。字符宽度由调用方按
    /// 「字号 + 字距 + 字偶距」给一个偏大的保守值；换行符留在当前页末尾，下一页不会
    /// 因为切页多出一个空行。返回的 ranges 首尾相接，覆盖整段正文，一段字符都不会丢。
    static func estimatedPageRanges(
        text: String,
        textWidth: CGFloat,
        textHeight: CGFloat,
        lineHeight: CGFloat,
        characterWidth: CGFloat
    ) -> EstimatedPagination {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else {
            return EstimatedPagination(ranges: [], linesPerPage: 0, charactersPerLine: 0)
        }
        let safeLineHeight = lineHeight.isFinite ? max(lineHeight, 1) : 1
        let safeCharacterWidth = characterWidth.isFinite ? max(characterWidth, 1) : 1
        let safeWidth = textWidth.isFinite ? max(textWidth, 1) : 1
        let safeHeight = textHeight.isFinite ? max(textHeight, 1) : 1
        let linesPerPage = max(Int((safeHeight / safeLineHeight).rounded(.down)), 1)
        let charactersPerLine = max(Int((safeWidth / safeCharacterWidth).rounded(.down)), 1)

        var ranges: [NSRange] = []
        var pageStart = 0
        var line = 1
        var column = 0
        var index = 0
        while index < length {
            let character = nsText.character(at: index)
            if character == 0xFFFC {
                // 插图占位符：单独占一页。图片/图注的实际高度只受「整页」约束，
                // 与文字同页时无法保证一定装得下（估算阶段拿不到位图尺寸）。
                if pageStart < index {
                    ranges.append(NSRange(location: pageStart, length: index - pageStart))
                }
                ranges.append(NSRange(location: index, length: 1))
                index += 1
                pageStart = index
                line = 1
                column = 0
                continue
            }
            if character == 10 || character == 13 {
                // 换行终止一行；换行留在本页末尾，下一页从新行开始。
                index += 1
                column = 0
                line += 1
                if line > linesPerPage {
                    ranges.append(NSRange(location: pageStart, length: index - pageStart))
                    pageStart = index
                    line = 1
                }
                continue
            }
            if column + 1 > charactersPerLine {
                // 这一行放不下：折到下一行；超出行容量就在本字符前切页。
                column = 0
                line += 1
                if line > linesPerPage {
                    ranges.append(NSRange(location: pageStart, length: index - pageStart))
                    pageStart = index
                    line = 1
                }
            }
            column += 1
            index += 1
        }
        if pageStart < length {
            ranges.append(NSRange(location: pageStart, length: length - pageStart))
        }
        return EstimatedPagination(
            ranges: ranges,
            linesPerPage: linesPerPage,
            charactersPerLine: charactersPerLine
        )
    }

    /// 估算一段文本占几行（与 `estimatedPageRanges` 同一口径）：段内按
    /// `charactersPerLine` 折行，段间的 `\n` / `\r` 换行；末尾换行不再多算一行。
    /// 测试用它断言「每一页都不超过页容量」，也供估算函数自检。
    static func estimatedLineCount(of text: String, charactersPerLine: Int) -> Int {
        let columns = max(charactersPerLine, 1)
        let nsText = text as NSString
        var lines = 0
        var segment = 0
        for index in 0..<nsText.length {
            let character = nsText.character(at: index)
            if character == 10 || character == 13 {
                lines += max(Int((Double(segment) / Double(columns)).rounded(.up)), 1)
                segment = 0
            } else {
                segment += 1
            }
        }
        if segment > 0 || lines == 0 {
            lines += max(Int((Double(segment) / Double(columns)).rounded(.up)), 1)
        }
        return lines
    }

    // MARK: 10 秒滚动窗口内的快速翻页回跳

    /// 一次「用户主动翻页」事件。`fromPage` 是这次翻页之前所在的 0 基页，
    /// `pagesAdvanced` 这次推进了几页（单页 = 1，双页 = 2）。
    struct TurnEvent: Equatable {
        let time: Date
        let fromPage: Int
        let pagesAdvanced: Int

        init(time: Date, fromPage: Int, pagesAdvanced: Int) {
            self.time = time
            self.fromPage = fromPage
            self.pagesAdvanced = pagesAdvanced
        }
    }

    /// 触发「小回跳钮」的判定：在 `window` 秒的滚动窗口内，累计翻过的页数
    /// **严格大于** `pageThreshold` 才触发；返回这批操作开始前的那一页。
    ///
    /// 只应传入用户主动翻页（点击 / 轻扫）的事件——恢复落页、程序化重排、
    /// 单次目录 / 进度跳转都不记录，否则「一次跳 300 页」会被误判成快速翻页。
    static func rapidJumpBackAnchor(
        events: [TurnEvent],
        now: Date,
        window: TimeInterval = 10,
        pageThreshold: Int = 10
    ) -> Int? {
        let recent = events.filter { now.timeIntervalSince($0.time) <= window }
        guard !recent.isEmpty else { return nil }
        let advanced = recent.reduce(0) { $0 + $1.pagesAdvanced }
        guard advanced > pageThreshold else { return nil }
        // 锚点 = 窗口内最早一条事件的「翻页前所在页」。
        return recent.min(by: { $0.time < $1.time })?.fromPage
    }

    // MARK: 回跳来路（链跳 / 拖动提交 / 快翻提交共用同一个栈）

    /// 一条来路的来源，决定页脚唯一那个回跳钮的无障碍文案。
    enum JumpBackSource: String, Equatable {
        /// 目录 / 标注 / 书签 / 内部链接的跳页。
        case link
        /// 进度条拖动的提交。
        case scrub
        /// 快速翻页批次。
        case rapidTurn

        /// 「回到……前的位置」的完整读法。
        var accessibilityLabel: String {
            switch self {
            case .link: return "回到链接跳转前的位置"
            case .scrub: return "回到拖动进度前的位置"
            case .rapidTurn: return "回到这一批翻页前的位置"
            }
        }
    }

    /// 一次「来路」：跳转前的页号 + 跨排版 locator（换字号 / 旋转后优先按 locator 落页）。
    struct JumpBackEntry: Equatable {
        let pageIndex: Int
        let locator: String?
        let source: JumpBackSource

        init(pageIndex: Int, locator: String?, source: JumpBackSource) {
            self.pageIndex = pageIndex
            self.locator = locator
            self.source = source
        }
    }

    /// 回跳历史：链跳、拖动提交、快翻批次**共用一个栈**，后进先出。
    ///
    /// 旧实现把来路拆成 `jumpBackStack: [Int]` 与 `jumpBackAnchor` 两份状态，视图只显示
    /// 其中一份：链跳 10→235 后再拖进度到 500（来路 235）时，钮仍指向链跳来路；
    /// 点它回到 10 并把 anchor 清空，较新的 235 从此不可达。合成一个栈后：
    /// - 每次新来路都入栈，按钮永远指向**最近一次**来路；
    /// - 连点逐条回退，两类来路不会互相清空；
    /// - 与栈顶同页的来路不重复入栈（连点不会原地停两次），栈长有上限。
    struct JumpBackHistory: Equatable {
        /// 长会话里连续跳转再多，也只留最近这么多次来路。
        static let limit = 20

        private(set) var entries: [JumpBackEntry] = []

        var isEmpty: Bool { entries.isEmpty }
        var count: Int { entries.count }
        /// 最近一次来路 = 页脚回跳钮指向的目标。
        var mostRecent: JumpBackEntry? { entries.last }

        /// 记一条来路。与栈顶同页（重复来路）时忽略，避免连点两次原地不动。
        mutating func push(pageIndex: Int, locator: String?, source: JumpBackSource) {
            guard pageIndex >= 0 else { return }
            if let last = entries.last, last.pageIndex == pageIndex { return }
            entries.append(JumpBackEntry(pageIndex: pageIndex, locator: locator, source: source))
            if entries.count > Self.limit {
                entries.removeFirst(entries.count - Self.limit)
            }
        }

        mutating func pop() -> JumpBackEntry? { entries.popLast() }

        mutating func clear() { entries.removeAll() }
    }

    /// 回跳来路 → 当前排版的页下标。
    ///
    /// 栈里同时存了「当时页号」与跨排版 locator：改字号 / 旋转 / 换设备重排后，旧页号
    /// 可能已经落在别的文字上，因此优先按 locator（章节 key + 章内偏移 + 校验片段）
    /// 在当前锚点表重新解析；只有 locator 缺失或解析失败时才退回旧页号。
    /// 返回值夹在当前页数范围内，空书返回 0。
    static func resolveJumpBackPage(
        _ entry: JumpBackEntry,
        pageCount: Int,
        anchors: [ReaderLocator.PageAnchor],
        chapterText: (String) -> String?
    ) -> Int {
        let upper = max(pageCount - 1, 0)
        if let locator = entry.locator,
           case let .chapter(key, offset, _, quote) = ReaderLocator.parse(locator),
           let text = chapterText(key),
           let resolved = ReaderLocator.resolveOffset(
               chapterText: text, recordedOffset: offset, quote: quote
           ),
           let page = ReaderLocator.pageIndex(chapterKey: key, offset: resolved, anchors: anchors) {
            return min(max(page, 0), upper)
        }
        return min(max(entry.pageIndex, 0), upper)
    }

    // MARK: 进度条拖动

    /// 页脚命中层与进度条轨道共用的命名坐标空间（原点 = 整页左上角）。
    /// `Box.trackRect` 也是同一套页面坐标，二者必须成对使用。
    static let scrubCoordinateSpaceName = "readerFooter"

    /// 是否进入进度「预览」：水平方向要过阈值，且横向位移明显大于纵向。
    /// 空点（位移几乎为 0）与竖滑都不进入预览。
    static func shouldBeginScrub(dx: CGFloat, dy: CGFloat, threshold: CGFloat = 12) -> Bool {
        let ax = abs(dx), ay = abs(dy)
        return ax >= threshold && ax >= ay * 1.2
    }

    /// 拖动途中若纵向占优（用户在竖滑），应取消本次拖动、不提交跳页。
    static func shouldCancelScrub(dx: CGFloat, dy: CGFloat) -> Bool {
        abs(dy) > max(abs(dx) * 1.2, 14)
    }

    /// 翻页手势与进度拖动会话互斥：scrub 会话进行中（已建立预览或本次触摸已
    /// 判定为拖进度）时，pageDeck 的 DragGesture 必须完全不动作，绝不能
    /// `beginTurn` 把 `isTurning` / `isSettling` 置位——那会让 scrub 的
    /// `guard !isTurning` 直接 return，用户感受就是「拖到一半自动松开」。
    static func pageDeckDragAllowed(scrubSessionActive: Bool, scrubFraction: Double?) -> Bool {
        !scrubSessionActive && scrubFraction == nil
    }

    /// 拖动落点横坐标（页面 / 页脚坐标）→ 轨道比例 0...1。
    ///
    /// 轨道最左 = 0、最右 = 1：先把落点减去轨道左边缘，再除以轨道宽。
    /// 旧实现直接用 `location.x / trackWidth`（见 `handleScrubChanged`），而命中层经
    /// `.position(...)` 后手势拿到的 `location` 是**整页**坐标，分母却只有 210pt 的
    /// 轨道宽：iPhone 竖屏轨道左边缘在 x≈90，落点一过 x=210 比例就 ≥1 被夹成 1；
    /// iPad 横屏（整页 1024、轨道左边缘≈407）更是任何落点都 ≥1 —— 于是一向右拖
    /// 就提交到最后一页。落点在轨道外时夹到 0 / 1。
    static func scrubFraction(locationX: CGFloat, trackMinX: CGFloat, trackWidth: CGFloat) -> Double {
        guard locationX.isFinite, trackMinX.isFinite, trackWidth.isFinite, trackWidth > 0 else {
            return 0
        }
        let fraction = (locationX - trackMinX) / trackWidth
        return Double(min(max(fraction, 0), 1))
    }

    static func progressFillWidth(trackWidth: CGFloat, fraction: Double) -> CGFloat {
        guard trackWidth.isFinite, trackWidth > 0 else { return 0 }
        let progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        return min(trackWidth, max(6, trackWidth * progress))
    }

    /// 拖动落点（进度条位置 0...1）→ 当前排版的 0 基页下标。
    /// 与页脚 `progressFraction = (pageIndex + 1) / 总页数` 同一口径，松手只提交一次。
    static func scrubTargetIndex(fraction: Double, pageCount: Int) -> Int {
        let count = max(pageCount, 1)
        let safe = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let readPages = Int((safe * Double(count)).rounded(.up))
        return min(max(readPages - 1, 0), count - 1)
    }

    /// 松手提交的页下标：拖动期间每次 `onChanged` 都把落点固化成
    /// `scrubPreviewTarget`，松手只提交这个「所见页」，不再按 `onEnded` 坐标重算。
    ///
    /// 轨道 210pt、637 页时每 pt ≈ 3.03 页（637 / 210）：手势最后一帧到抬手之间
    /// 1–2pt 的位移就是 3–6 页，正是「预览停在第 299 页、松手跳到第 304 页」的来源
    /// （1.5pt 的抖动在 637 页上恰好跨 5 页）。0.5% 轨道比例（210pt ≈ 1pt）以内的
    /// 抬手位移明确不重算；超过也仍以预览页为准 —— 页脚已经显示这一页，预览即承诺。
    ///
    /// 只有预览从未建立（VoiceOver adjustable 等程序化路径）才允许用 `endFraction`
    /// 兜底换算。返回值已按当前页数夹紧，可直接提交。
    static func scrubCommitTarget(
        previewTarget: Int?,
        endFraction: Double?,
        pageCount: Int
    ) -> Int? {
        let count = max(pageCount, 1)
        if let previewTarget {
            return min(max(previewTarget, 0), count - 1)
        }
        guard let endFraction, endFraction.isFinite else { return nil }
        return scrubTargetIndex(fraction: endFraction, pageCount: count)
    }

    /// 抬手帧相对最后预览帧的「抖动」阈值：0.5% 轨道宽（210pt ≈ 1.05pt）。
    /// 预览 target 已固化时提交不重算，这个常量只用来把容忍边界写清并单测，
    /// 避免以后有人把 `onEnded` 坐标重新接回提交路径。
    static let scrubEndJitterTolerance = 0.005

    static func scrubEndDeltaIsJitter(previewFraction: Double?, endFraction: Double?) -> Bool {
        guard let previewFraction, let endFraction,
              previewFraction.isFinite, endFraction.isFinite else { return false }
        return abs(endFraction - previewFraction) < scrubEndJitterTolerance
    }

    /// 拖动预览的章节标签：EPUB 有章节元数据时显示「第 N 章」，有真实标题就附上；
    /// PDF / 无章节元数据返回 nil，只保留页码（不把「第 N 页」伪装成章节）。
    static func scrubChapterHint(
        chapterTitle: String,
        chapterIndex: Int,
        hasChapterMetadata: Bool
    ) -> String? {
        guard hasChapterMetadata, chapterIndex >= 0 else { return nil }
        let title = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "第 \(chapterIndex + 1) 章" }
        // 标题本身已是「第三章 …」这类章标题时不再叠加阿拉伯数字序号。
        if title.hasPrefix("第") && title.contains("章") { return title }
        return "第 \(chapterIndex + 1) 章 · \(title)"
    }

    /// 拖动预览页脚：保留原页码，有章节标签时放在页码之前（Android 同一口径）。
    static func scrubPreviewLabel(pageNumber: Int, pageCount: Int, chapterHint: String?) -> String {
        let count = max(pageCount, 1)
        let page = min(max(pageNumber, 1), count)
        let pages = "\(page) / \(count)"
        guard let chapterHint, !chapterHint.isEmpty else { return pages }
        return "\(chapterHint) · \(pages)"
    }

    // MARK: 双页页脚页码

    /// 双页（iPad 横屏）页脚的页码文案，与竖屏共用 `Box.labelRect`。
    ///
    /// 与 `spreadBody` 的「0 基偶数下标为左页」同一口径：单页阅读留下的奇数
    /// 页号（例如第 148 页）落到跨页里时，当前页按该跨页的**左页**算，不能把
    /// 右侧页码当成整跨页码。跨页两页都可见时显示 `147–148 / 340` 表示范围；
    /// 总页数为奇数时最后一跨只有左页，退回竖屏同款的 `147 / 340`。
    static func spreadFooterLabel(pageIndex: Int, pageCount: Int) -> String {
        let count = max(pageCount, 1)
        let index = min(max(pageIndex, 0), count - 1)
        let left = index - index % 2
        let leftPage = left + 1
        let rightPage = min(left + 2, count)
        guard rightPage > leftPage else { return "\(leftPage) / \(count)" }
        return "\(leftPage)–\(rightPage) / \(count)"
    }

    // MARK: 笔记笔形图标（绘制层，不改正文）
    //
    // 笔形图标只能画在正文上：任何「插入一个字符 / 零宽符」的做法都会让同一章里
    // 所有标注的 UTF-16 偏移整体漂移，`ep:` locator 全部失效。这里只算几何：
    // 图标矩形由「首字字形框」换算，绘制与命中都在 UITextView 的 draw/手势层完成。

    /// 笔记笔形图标的绘制矩形：以首字字形框为中心，边长按字号收进行框。
    /// 输入输出都只涉及几何，不触碰任何字符串。
    static func notePenIconRect(glyphRect: CGRect, pointSize: CGFloat) -> CGRect {
        let height = glyphRect.height.isFinite ? max(glyphRect.height, 1) : 1
        let size = pointSize.isFinite ? max(pointSize, 1) : 1
        let side = max(min(size, height) * 0.92, 1)
        return CGRect(
            x: glyphRect.midX - side / 2,
            y: glyphRect.midY - side / 2,
            width: side,
            height: side
        )
    }

    /// 这条笔记是否「从本页开始」：跨页笔记的续段不在页首重复画笔。
    /// 仅判断 locator 的章节偏移与当前页的起点关系，不改变任何偏移。
    static func noteStartsOnPage(locator: ReaderLocator.Target?, pageIndex: Int,
                                 chapterKey: String, chapterStartOffset: Int) -> Bool {
        guard let locator else { return false }
        switch locator {
        case .chapter(let key, let offset, _, _):
            return key == chapterKey && offset >= max(chapterStartOffset, 0)
        case .legacyPage(let page, let start, _):
            return page == pageIndex && (start ?? 0) >= 0
        }
    }
}

// MARK: - 版心 / 页眉 / 页脚坐标

/// 阅读页「正文 / 页眉 / 页脚按钮 / 进度条 / 页码 / 拖动命中区」的纯几何模型。
///
/// 这些数字原先散在 `ReaderView` 里（52 / 80 / 210 / 18 / 44 / 12 / `offset 10` / `offset 20`），
/// 没有一个地方能回答「正文最后一行和页码之间到底剩多少」。页脚用 `offset(y:)`
/// 把「进度条 + 页码」整体下推 10pt，正是这些偏移让页码越出 44pt 按钮带、
/// 双页进度条落到按钮带中心以下 20pt。集中到这里以后：
///
/// 1. `ReaderView` 只从 `Box` 取坐标，不再自己算魔法数；
/// 2. 测试可以按真机尺寸逐项断言「正文不碰页脚 / 页码不压进度条 / 命中区不侵入正文」。
enum ReaderPageLayout {

    // MARK: 页眉带（chrome）
    /// 圆钮 44 + 顶边 4 = 48；正文从 52 开始，留 4pt 间隙。
    static let topInset: CGFloat = 52
    static let chromeTopPadding: CGFloat = 4
    static let chromeButtonSize: CGFloat = 44
    static var chromeBandHeight: CGFloat { chromeTopPadding + chromeButtonSize }

    // MARK: 页脚带
    /// 按钮 44 + 距底 12；正文与按钮带之间的间隙按正文自然行高缩放（见 `textToFooterGap`）。
    static let footerButtonSize: CGFloat = 44
    static let footerButtonBottomInset: CGFloat = 12
    /// 正文底部 → 页底的总预留（ReaderPageMetrics 的 bottomInset 就是它 + 安全区）。
    static func footerReserve(lineHeight: CGFloat) -> CGFloat {
        footerButtonBottomInset + footerButtonSize + textToFooterGap(lineHeight: lineHeight)
    }

    /// 正文末行与页脚按钮带之间的净距：随字号（自然行高）缩放，基线约 10pt。
    /// 14pt 字约 8pt、20pt 约 10pt、32pt 约 15pt；不再用固定常量，换字号后间距才会跟着变。
    static func textToFooterGap(lineHeight: CGFloat) -> CGFloat {
        guard lineHeight.isFinite, lineHeight > 0 else { return 8 }
        return max(8, lineHeight * 0.4)
    }

    // MARK: 页码 / 进度条
    static let progressTrackHeight: CGFloat = 3
    static let progressLabelSpacing: CGFloat = 6
    /// 12pt 字的行高（`UIFont.systemFont(ofSize: 12).lineHeight` ≈ 14.3，取 17 留缩放余量）。
    static let progressLabelHeight: CGFloat = 17
    /// 页码底边距页底的距离：原来靠 `offset(y: 10)` 下推，实际把页码顶出按钮带 0.7pt。
    static let footerLabelBottomGap: CGFloat = 8
    /// 透明拖动层高度（视觉条只有 3pt，命中区 48pt：手指向上/向下离开轨道后
    /// 仍留在同一手势里，不再一出 30pt 条就断）。
    static let scrubHitHeight: CGFloat = 48

    // MARK: 横向
    static let sideInset: CGFloat = 18
    static let edgeToTrackSpacing: CGFloat = 12
    static let trackMaxWidth: CGFloat = 210

    // MARK: 双页
    static let spreadGutter: CGFloat = 56
    /// 双页外边距基数（不含按页宽比例的 `pageMargin`）：原实现硬编码 28。
    static let spreadOuterInset: CGFloat = 28
    static let spreadRunningHeadHeight: CGFloat = 34
    /// 双页栏宽 / 外边距的唯一公式：分页器（`spreadColumnWidth`）与渲染
    /// （`spreadBody`）必须拿到逐点相同的数字，否则一栏「刚好 N 行」会变 N+1 行，
    /// 栏底被裁掉；横屏旋转后分页与显示也不能各算各的。
    static func spreadPageLayout(pageWidth: CGFloat,
                                 pageMargin: CGFloat) -> (outerInset: CGFloat, columnWidth: CGFloat) {
        let outer = spreadOuterInset + pageWidth * pageMargin
        let column = max((pageWidth - outer * 2 - spreadGutter) / 2, 1)
        return (outer, column)
    }
    /// 浮层（Toast / 拖动预览）高度：贴在按钮带上，绝不压正文。
    static let floatingLayerHeight: CGFloat = 34

    /// 容器是否已经把内容缩进安全区。
    ///
    /// `fullScreenCover` 里的 `GeometryReader` 默认**已经被安全区缩进**（`size` 不含
    /// 状态栏/Home 指示器），这时 52 / 80 直接叠加即可；但只要有外层 `.ignoresSafeArea`、
    /// 或某些系统版本的呈现路径把内容铺到屏幕边缘，`size` 就是整屏，52/80 会**少预留**
    /// 一个安全区：第一行钻进灵动岛、页码压在 Home 指示器上。这里用内容在窗口里的
    /// 起点（`minY ≈ 0` = 铺满）判断，两种情况都不会重复预留。
    struct SafeArea: Equatable {
        let top: CGFloat
        let bottom: CGFloat
        let contentOriginInWindow: CGFloat

        static let none = SafeArea(top: 0, bottom: 0, contentOriginInWindow: 1)

        var extraTop: CGFloat { contentOriginInWindow < 1 ? max(top, 0) : 0 }
        var extraBottom: CGFloat { contentOriginInWindow < 1 ? max(bottom, 0) : 0 }
    }

    struct Box {
        let pageSize: CGSize
        let horizontalInset: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
        /// 底部安全区（Home 指示器）高度：0 = 容器已缩进安全区；>0 = 铺满屏幕路径。
        /// 页脚要贴着「安全区底边」而不是物理屏幕底边，否则页码会压在 Home 指示器上。
        private let extraBottom: CGFloat

        init(pageSize: CGSize, horizontalInset: CGFloat, lineHeight: CGFloat,
             safeArea: SafeArea = .none) {
            self.pageSize = pageSize
            self.horizontalInset = max(horizontalInset, 1)
            self.topInset = ReaderPageLayout.topInset + safeArea.extraTop
            self.bottomInset = ReaderPageLayout.footerReserve(lineHeight: lineHeight) + safeArea.extraBottom
            self.extraBottom = safeArea.extraBottom
        }

        /// 页脚 / 页码 / 命中区对齐的「内容底边」：铺满屏幕时上移一个安全区。
        var bottomAnchor: CGFloat { pageSize.height - extraBottom }

        var textWidth: CGFloat { max(pageSize.width - horizontalInset * 2, 1) }
        var textHeight: CGFloat { max(pageSize.height - topInset - bottomInset, 1) }
        var textRect: CGRect {
            CGRect(x: horizontalInset, y: topInset, width: textWidth, height: textHeight)
        }

        /// 页眉带（`chrome` 从页面顶边画到 48）。
        var chromeBand: CGRect {
            CGRect(x: 0, y: 0, width: pageSize.width, height: ReaderPageLayout.chromeBandHeight)
        }

        /// 页脚按钮带：高 44、左右各 18、底边距内容底 12。
        var footerBand: CGRect {
            CGRect(
                x: ReaderPageLayout.sideInset,
                y: bottomAnchor - ReaderPageLayout.footerButtonBottomInset - ReaderPageLayout.footerButtonSize,
                width: max(pageSize.width - ReaderPageLayout.sideInset * 2, 1),
                height: ReaderPageLayout.footerButtonSize
            )
        }

        var leadingButtonRect: CGRect {
            CGRect(x: footerBand.minX, y: footerBand.minY,
                   width: ReaderPageLayout.footerButtonSize, height: ReaderPageLayout.footerButtonSize)
        }

        var trailingButtonRect: CGRect {
            CGRect(x: footerBand.maxX - ReaderPageLayout.footerButtonSize, y: footerBand.minY,
                   width: ReaderPageLayout.footerButtonSize, height: ReaderPageLayout.footerButtonSize)
        }

        /// 轨道宽度：两侧按钮 + 12 间距之外的可居中宽度，上限 210。
        var trackWidth: CGFloat {
            let clearance = ReaderPageLayout.sideInset
                + ReaderPageLayout.footerButtonSize
                + ReaderPageLayout.edgeToTrackSpacing
            return min(ReaderPageLayout.trackMaxWidth, max(1, pageSize.width - clearance * 2))
        }

        /// 进度条与页码一条中轴：页码永远在轨道正下方，两者都不越出页脚带。
        var trackRect: CGRect {
            let labelBottom = footerBand.maxY - ReaderPageLayout.footerLabelBottomGap
            let labelTop = labelBottom - ReaderPageLayout.progressLabelHeight
            let y = labelTop - ReaderPageLayout.progressLabelSpacing - ReaderPageLayout.progressTrackHeight
            return CGRect(x: (pageSize.width - trackWidth) / 2, y: y,
                          width: trackWidth, height: ReaderPageLayout.progressTrackHeight)
        }

        var labelRect: CGRect {
            CGRect(x: trackRect.minX,
                   y: trackRect.maxY + ReaderPageLayout.progressLabelSpacing,
                   width: trackWidth, height: ReaderPageLayout.progressLabelHeight)
        }

        /// 核心命中矩形（与轨道同宽）：纵向 48pt、以轨道为中轴，但不许碰到正文
        /// （否则在正文上起手会被当成拖进度），底边停在内容底边之上 4pt。
        /// 这是纯几何的保守基准（violations / 独立校验脚本直接断言它）；
        /// 实际可起手的横向范围见 `scrubHitLayerRect`。
        var scrubHitRect: CGRect {
            let height = ReaderPageLayout.scrubHitHeight
            let lowestTop = textRect.maxY + 8
            let top = max(trackRect.midY - height / 2, lowestTop)
            let bottom = min(top + height, bottomAnchor - 4)
            return CGRect(x: trackRect.minX, y: bottom - height,
                          width: trackRect.width, height: height)
        }

        /// 实际命中层矩形：在核心矩形基础上横向铺满整页（x = 0、width = pageSize.width），
        /// 手指左右滑出 210pt 轨道也不会离开可起手区域。
        var scrubHitLayerRect: CGRect {
            let core = scrubHitRect
            return CGRect(x: 0, y: core.minY, width: pageSize.width, height: core.height)
        }

        /// 实际可起手拖动的横向分段：整页宽命中带扣掉左右两个 44pt 按钮所在的竖条。
        /// 命中层是页脚 `ZStack` 的底层，按钮在上层本来就会优先接收点击；这里再把
        /// 几何交叠也去掉，`violations` 才能继续断言「命中区不盖住按钮」。
        var scrubHitRects: [CGRect] {
            let band = scrubHitLayerRect
            let leading = leadingButtonRect
            let trailing = trailingButtonRect
            let rects = [
                CGRect(x: 0, y: band.minY, width: max(leading.minX, 0), height: band.height),
                CGRect(x: leading.maxX, y: band.minY,
                       width: max(trailing.minX - leading.maxX, 0), height: band.height),
                CGRect(x: trailing.maxX, y: band.minY,
                       width: max(pageSize.width - trailing.maxX, 0), height: band.height)
            ]
            return rects.filter { $0.width > 0.5 }
        }

        /// 底部浮层（Toast / 拖动预览）的横条：贴在按钮带内，不压正文。
        func floatingRect(height: CGFloat = ReaderPageLayout.floatingLayerHeight) -> CGRect {
            CGRect(x: 0,
                   y: bottomAnchor - ReaderPageLayout.footerButtonBottomInset - height,
                   width: pageSize.width, height: height)
        }

        /// 双页每栏正文高度：栏顶 = textRect.minY，页眉（书名）占 `runningHeadHeight`。
        func spreadColumnTextHeight(runningHeadHeight: CGFloat = ReaderPageLayout.spreadRunningHeadHeight) -> CGFloat {
            max(textHeight - runningHeadHeight, 1)
        }

        /// 版式自洽检查（测试用）：返回所有被违反的约束，空数组 = 没有互相遮挡。
        var violations: [String] {
            var issues: [String] = []
            if chromeBand.maxY > textRect.minY {
                issues.append("页眉带 \(chromeBand.maxY) 压到正文顶部 \(textRect.minY)")
            }
            if textRect.maxY > footerBand.minY {
                issues.append("正文底部 \(textRect.maxY) 越过页脚带 \(footerBand.minY)")
            }
            if footerBand.maxY > bottomAnchor {
                issues.append("页脚带越出内容底边")
            }
            if labelRect.maxY > footerBand.maxY {
                issues.append("页码底 \(labelRect.maxY) 越出按钮带 \(footerBand.maxY)")
            }
            if labelRect.minY < trackRect.maxY {
                issues.append("页码压到进度条")
            }
            if trackRect.intersects(leadingButtonRect) || trackRect.intersects(trailingButtonRect) {
                issues.append("进度条与按钮重叠")
            }
            if scrubHitRect.intersects(textRect) {
                issues.append("进度拖动命中区侵入正文")
            }
            for rect in scrubHitRects
            where rect.intersects(leadingButtonRect) || rect.intersects(trailingButtonRect) {
                issues.append("进度拖动命中区盖住按钮")
            }
            if scrubHitRect.maxY > bottomAnchor || scrubHitRect.minY < 0 {
                issues.append("进度拖动命中区越出内容底边")
            }
            if floatingRect().intersects(textRect) {
                issues.append("底部浮层压到正文")
            }
            if textRect.height < 1 || textRect.width < 1 {
                issues.append("正文区域为空")
            }
            return issues
        }
    }
}

// MARK: - 内部链接路由（目录章节 / 脚注）

/// `bookself://` 路由的纯逻辑：正文里的链接 → 阅读页动作。
///
/// 单独放在这里是为了能直接测「URL 编码 / 解码是否对称、页码解析是否严格、
/// 注释与跳章是否走不同分支」——这条链路出问题时，UI 上只表现为「点注释没反应」，
/// 从 UIKit 的 `shouldInteractWith` 里根本看不出是编码丢了还是 host 判断错了。
enum ReaderLinkRouter {
    static let scheme = "bookself"
    static let noteHost = "note"
    static let pageHost = "open"
    /// 注释正文随 URL 走的长度上限（超长尾注只弹前 1200 字）。
    static let noteTextLimit = 1200

    enum Destination: Equatable {
        case note(String)
        case page(index: Int, anchor: Int?)
    }

    static func noteURL(_ text: String) -> URL? {
        let body = String(text.prefix(noteTextLimit))
        guard !body.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = noteHost
        components.queryItems = [URLQueryItem(name: "text", value: body)]
        return components.url
    }

    static func pageURL(page: Int, anchor: Int?) -> URL? {
        guard page >= 0 else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = pageHost
        var items = [URLQueryItem(name: "page", value: String(page))]
        if let anchor, anchor >= 0 {
            items.append(URLQueryItem(name: "anchor", value: String(anchor)))
        }
        components.queryItems = items
        return components.url
    }

    static func destination(for url: URL) -> Destination? {
        guard url.scheme == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = components.queryItems ?? []
        switch components.host {
        case noteHost:
            guard let text = items.first(where: { $0.name == "text" })?.value,
                  !text.isEmpty else { return nil }
            return .note(text)
        case pageHost:
            guard let raw = items.first(where: { $0.name == "page" })?.value,
                  let page = Int(raw), page >= 0 else { return nil }
            let anchor = items.first(where: { $0.name == "anchor" })?.value.flatMap(Int.init)
            return .page(index: page, anchor: anchor)
        default:
            return nil
        }
    }

    /// 注释链接的点击是否应该被「翻页 / 切工具栏」的轻点手势吞掉。
    ///
    /// 外层是页面级 `SpatialTapGesture`（左右 1/6 翻页、中间切 chrome），
    /// 正文里的链接是 UITextView 自己的轻点。两者是并行手势，同一次点击会同时
    /// 触发：点左 1/6 里的脚注号，弹窗弹出的同时还会翻一页。链接动作发生后
    /// `window` 秒内的页面轻点一律放弃。
    static func shouldSuppressPageTap(lastLinkAction: Date?, now: Date = Date(),
                                      window: TimeInterval = 0.45) -> Bool {
        guard let lastLinkAction else { return false }
        let delta = now.timeIntervalSince(lastLinkAction)
        return delta >= 0 && delta <= window
    }
}
