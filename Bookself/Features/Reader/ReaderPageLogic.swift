import Foundation

/// 阅读页里「不依赖 UIKit」的决策：启动恢复位置、进度落盘时机、整章一页的页内滚动。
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
            return count - 1
        }
        return indexFor(progress: safeProgress, pageCount: count)
    }

    /// progress = 已读页数 / 总页数（页脚、书库卡片与记录都用这个口径）。
    static func indexFor(progress: Double, pageCount: Int) -> Int {
        let count = max(pageCount, 1)
        guard progress.isFinite, progress > 0 else { return 0 }
        let readPages = Int((min(progress, 1) * Double(count)).rounded(.up))
        return min(max(readPages - 1, 0), count - 1)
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

    // MARK: 正文滚动

    /// 这一页要不要允许页内滚动。
    ///
    /// 「一章一页」的页（iPad 双页、分页失败回退）必须能滚，否则章末既翻不到也
    /// 滚不到，等于静默丢字；已经分好页的页必须禁止滚动，否则用户能把分页裁掉
    /// 的末行拖出来，分页与渲染的边界就再也对不上了。
    static func needsInternalScrolling(spread: Bool, paginated: Bool) -> Bool {
        spread || !paginated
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

    // MARK: 进度条拖动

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
}
