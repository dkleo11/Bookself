import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// "首页" — Apple Books Home tab: large title + reading-goal ring,
/// a horizontally scrolling "继续阅读" shelf and a "待读" cover shelf.
/// Metrics come from docs/APPLE_BOOKS_UI.md (iPhone 402×874pt, iPad 1210×834pt).
struct HomeView: View {
    @EnvironmentObject private var library: LibraryStore
    /// 头部要显示当前激活服务器的名字，切换服务器后立刻刷新（与 Android 一致）。
    @ObservedObject private var server = ServerSettingsStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var readingPlan = ReadingPlan.shared

    @State private var showReadingPlanDetail = false

    private var contentPadding: CGFloat { BooksTheme.Metric.padding(sizeClass) }
    private var isWide: Bool { sizeClass == .regular }

    /// 249×80 on iPhone, ~280×84 on iPad.
    private var continueCardSize: CGSize {
        isWide ? CGSize(width: 280, height: 84) : CGSize(width: 249, height: 80)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    header

                    // 一次取快照：`library.homeSections` 是整库派生的缓存值，
                    // 旧写法在 body / 各分区 / 各货架里重复读取十次，每次都要重算。
                    shelfSections(library.homeSections)
                }
                .padding(.top, 8)
                .padding(.bottom, 140)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            // iOS 26 的悬浮 tab 条浮在内容之上；contentMargins 在当前布局里没有
            // 真正把最后一行推上去，所以再用内容自身的底部留白兜底（140pt）。
            .contentMargins(.bottom, 96, for: .scrollContent)
            .background(Color(uiColor: .systemBackground))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Book.self) { book in
                BookDetailView(book: book)
            }
            .onAppear { readingPlan.refreshForToday() }
            #if DEBUG
            .task { await HomePerfProbe.run(library: library) }
            #endif
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { readingPlan.refreshForToday() }
            }
            .sheet(isPresented: $showReadingPlanDetail) {
                ReadingPlanDetailSheet(plan: readingPlan)
            }
        }
    }

    @ViewBuilder
    private func shelfSections(_ sections: HomeShelfSections) -> some View {
        if sections.isEmpty {
            emptyShelf
                .padding(.top, 72)
        } else {
            if !sections.continueReading.isEmpty {
                section(title: "继续阅读") {
                    continueShelf(sections.continueReading)
                }
            }
            if !sections.wantToRead.isEmpty {
                section(title: "待读") {
                    coverShelf(sections.wantToRead)
                }
            }
            if !sections.finished.isEmpty {
                section(title: "已读完") {
                    coverShelf(sections.finished)
                }
            }
            // 本机导入的书单独一个分区：不随激活服务器变化，
            // 也不混进服务器三分区（与 Android 首页一致）。
            if !sections.local.isEmpty {
                section(title: "本机") {
                    coverShelf(sections.local)
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 16) {
                Text("首页")
                    .font(BooksTheme.largeTitle)
                Spacer(minLength: 8)
                Button {
                    showReadingPlanDetail = true
                } label: {
                    HomeGoalRing(minutes: readingPlan.todayMinutes,
                                 goal: readingPlan.dailyGoalMinutes)
                        // 环本身 34pt；包一层 44pt 让点击区达到 HIG 最小尺寸。
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("阅读计划：今日已读 \(readingPlan.todayMinutes) 分钟，每日目标 \(readingPlan.dailyGoalMinutes) 分钟")
                .accessibilityHint("显示今日阅读进度")
            }
            // 首页内容跟随当前激活服务器，明确显示这一台的名字（书库页的「来源」
            // 只是列表筛选，不影响这里）。
            Text(server.settings.isConfigured ? "服务器：\(server.settings.displayName)" : "本机图书")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, contentPadding)
    }

    // MARK: Sections

    private func section<Content: View>(title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(BooksTheme.sectionTitle)
                .padding(.horizontal, contentPadding)

            content()
        }
    }

    private func continueShelf(_ books: [Book]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 16) {
                ForEach(books) { book in
                    NavigationLink(value: book) {
                        HomeContinueCard(book: book, size: continueCardSize)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, contentPadding)
            .padding(.vertical, 4)
        }
    }

    private func coverShelf(_ books: [Book]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 16) {
                ForEach(books) { book in
                    NavigationLink(value: book) {
                        HomeShelfTile(book: book, width: 112, maxPixel: 384)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, contentPadding)
            .padding(.vertical, 8)
        }
    }

    // MARK: Empty / loading state

    /// 只有服务器确实返回了空目录、且首页记录与本地回退都没有内容时，才显示
    /// 「书库还没有图书」；加载中 / 离线 / 读记录时不能假装书被清空了。
    private var emptyShelf: some View {
        HomeEmptyShelf(
            title: emptyTitle,
            message: emptyMessage,
            extraMessage: isFailure ? "到「设置」检查服务器与图书文件夹，然后重试。" : nil,
            isFailure: isFailure,
            // 失败空态必须能就地重试：只给一句「去设置里检查」，改完还得回书库找菜单。
            onRetry: isFailure ? { Task { await library.refreshRemoteLibrary() } } : nil
        )
    }

    private var isFailure: Bool {
        if case .failed = library.remoteState { return true }
        return false
    }

    private var emptyTitle: String {
        if !library.homeIndexReady { return "正在载入首页记录…" }
        if isFailure { return "无法载入服务器书库" }
        if waitingForServerListing { return "正在载入服务器书库…" }
        return "书库还没有图书"
    }

    private var emptyMessage: String? {
        if !library.homeIndexReady { return "正在读取这台服务器的首页记录，请稍候。" }
        if case .failed(let message) = library.remoteState { return message }
        if waitingForServerListing { return "正在从服务器读取图书列表，请稍候。" }
        return "在「书库」中导入 EPUB 或 PDF，开始你的阅读。"
    }

    /// 服务器还没返回目录（首次刷新 / 正在刷新）时算「载入中」。
    private var waitingForServerListing: Bool {
        guard server.settings.isConfigured else { return false }
        if case .loaded = library.remoteState { return false }
        return true
    }
}

// MARK: - Continue-reading card

/// 249×80 (iPhone) / 280×84 (iPad) card: 37×56 thumbnail, three-line text stack,
/// trailing ellipsis. Background is the cover palette at low opacity.
private struct HomeContinueCard: View {
    let book: Book
    let size: CGSize

    var body: some View {
        HStack(spacing: 12) {
            // 37×56pt @3x = 111×168px；192 已覆盖且留余量。
            BookCover(book: book, maxPixel: 192)
                .frame(width: 37, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(book.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .multilineTextAlignment(.leading)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("图书 · \(book.progressText)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.trailing, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(width: size.width, height: size.height, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(BooksTheme.cardTint(for: book).opacity(0.30))
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Cover shelf tile

/// 112pt-wide cover with title (13) and author (11) underneath.
private struct HomeShelfTile: View {
    let book: Book
    let width: CGFloat
    var maxPixel: Int = 384

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BookCover(book: book, maxPixel: maxPixel)
                .frame(width: width, height: width * BooksTheme.Metric.coverAspect)

            VStack(alignment: .leading, spacing: 2) {
                Text(book.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
    }
}

// MARK: - Reading plan store

/// 阅读计划：每日目标分钟 + 按天累计的阅读时长。
///
/// 存储（UserDefaults 标准域，Home / Settings / Reader 共享同一份数据）：
/// - `bookself.readingPlan.dailyGoalMinutes`：每日目标分钟（Int，5...180，步进 5）
/// - `bookself.readingPlan.<yyyy-MM-dd>`：当天累计阅读秒数（Double）；换一天自动从 0 开始
///
/// 阅读器只需调用 `ReadingPlan.recordReading(seconds:)`，首页圆环与设置页会实时刷新。
final class ReadingPlan: ObservableObject {
    static let shared = ReadingPlan()

    static let goalRange: ClosedRange<Int> = 5...180
    static let goalStep: Int = 5
    static let defaultGoalMinutes: Int = 30

    enum StorageKey {
        static let dailyGoalMinutes = "bookself.readingPlan.dailyGoalMinutes"
        static func day(_ dayKey: String) -> String { "bookself.readingPlan.\(dayKey)" }
    }

    private let defaults: UserDefaults
    private static let readingTimeDeviceKey = "bookself.readingTime.deviceID"
    private static let readingTimePeersKey = "bookself.readingTime.peers"

    @MainActor
    func syncReadingTime(settings: ServerSettings, password: String) async throws {
        let id = defaults.string(forKey: Self.readingTimeDeviceKey) ?? UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.readingTimeDeviceKey)
        let prefix = "bookself.readingPlan."
        let days = defaults.dictionaryRepresentation().reduce(into: [String: Double]()) { days, entry in
            let day = String(entry.key.dropFirst(prefix.count))
            guard entry.key.hasPrefix(prefix), Self.isDayKey(day),
                  let seconds = (entry.value as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0 else { return }
            days[day] = min(seconds, 86400)
        }
        let peers = try await ReadingTimeSync.run(settings: settings, password: password, id: id, days: days)
        guard ServerSettingsStore.shared.settings == settings else { return }
        // IOS-P1-12：读写两侧都用同一个归一化服务器键（`ReaderSyncCoordinator.identity`），
        // 旧代码读路径自己拼 `serverURLText|path`，同一台 NAS 换个写法（大小写、尾斜杠、
        // `smb://` 前缀）就会写到 A 键、读 B 键，今日进度永远少算服务器那部分。
        defaults.set(peers, forKey: Self.peersKey(for: settings))
        cachedSettingsRaw = nil
        cachedPeersKey = nil
        cachedLegacyPeersKey = nil
        refreshForToday()
    }

    /// IOS-P1-12：`totalToday()` 在每次阅读计时回调（`addReading`）里都会跑。
    /// 旧实现每次都把 `bookself.serverSettings` 的 JSON 再解码一遍再拼键 ——
    /// 阅读计时是高频路径，等于每几秒一次 JSON 解码。这里把「原始 Data → 新/旧服务器键」
    /// 一起缓存起来，只在设置真的变了（Data 不等）时重算，既避免高频 JSON 解码，
    /// 又修复冷启动或缓存清空后 `cachedSettingsRaw == nil` 导致旧键回退失效的问题。
    private var cachedSettingsRaw: Data?
    private var cachedPeersKey: String?
    private var cachedLegacyPeersKey: String?
    private static let writtenSettingsKey = "bookself.serverSettings"

    /// 归一化后的服务器身份（与同步、锁观察共用一套口径）。
    static func peersKey(for settings: ServerSettings) -> String {
        readingTimePeersKey + "." + ReaderSyncCoordinator.identity(for: settings)
    }

    /// 旧版本本线用过的键，仅用于兼容读取（写完新键后老数据仍能算进来）。
    static func legacyPeersKey(for settings: ServerSettings) -> String {
        readingTimePeersKey + "." + settings.serverURLText + "|" + SMBClient.normalizedPath(settings.folderPath)
    }

    private func peersStorageKeys() -> (primary: String?, legacy: String?) {
        let raw = defaults.data(forKey: Self.writtenSettingsKey)
        if raw != cachedSettingsRaw {
            cachedSettingsRaw = raw
            if let decoded = raw.flatMap({ try? JSONDecoder().decode(ServerSettings.self, from: $0) }),
               decoded.isConfigured {
                cachedPeersKey = Self.peersKey(for: decoded)
                cachedLegacyPeersKey = Self.legacyPeersKey(for: decoded)
            } else {
                cachedPeersKey = nil
                cachedLegacyPeersKey = nil
            }
        }
        return (cachedPeersKey, cachedLegacyPeersKey)
    }

    /// 今日服务器侧总秒数。新键优先，空时回落到旧键（升级当天不丢今日数据）。
    private func peerTodaySeconds(_ day: String) -> Double {
        let keys = peersStorageKeys()
        if let key = keys.primary, let value = (defaults.dictionary(forKey: key) as? [String: Double])?[day] {
            return value
        }
        if let legacy = keys.legacy, let value = (defaults.dictionary(forKey: legacy) as? [String: Double])?[day] {
            return value
        }
        return 0
    }

    /// IOS-P2-03：原来用 `range(of:options:.regularExpression)` 判日期，
    /// 每次阅读计时回调都要编译一次正则。这里换成等价的定长数字检查。
    private static func isDayKey(_ value: String) -> Bool {
        guard value.count == 10 else { return false }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else { return false }
        return parts.allSatisfy { part in part.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    private func totalToday() -> Double {
        let day = Self.dayKey()
        let local = defaults.double(forKey: StorageKey.day(day))
        let peers = peerTodaySeconds(day)
        return ReadingTimeSync.sanitizedSeconds(ReadingTimeSync.sanitizedSeconds(local) + ReadingTimeSync.sanitizedSeconds(peers))
    }
    private var dayChangeObserver: NSObjectProtocol?

    /// 每日目标分钟（5...180，步进 5）。写入即持久化，并通知首页 / 设置页刷新。
    @Published var dailyGoalMinutes: Int {
        didSet {
            let clamped = Self.clampedGoal(dailyGoalMinutes)
            guard clamped == dailyGoalMinutes else {
                dailyGoalMinutes = clamped
                return
            }
            defaults.set(dailyGoalMinutes, forKey: StorageKey.dailyGoalMinutes)
        }
    }

    /// 今日累计阅读秒数（按天持久化，避免逐次取整丢失时长）。
    @Published private(set) var todaySeconds: Double = 0

    /// 今日已读分钟（向下取整）。
    var todayMinutes: Int { Int(todaySeconds / 60) }

    /// 今日进度 0...1：today / goal，封顶 1。
    var progress: Double {
        min(1, Double(todayMinutes) / Double(max(dailyGoalMinutes, 1)))
    }

    /// 距离目标还差多少分钟。
    var remainingMinutes: Int { max(0, dailyGoalMinutes - todayMinutes) }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedGoal = defaults.object(forKey: StorageKey.dailyGoalMinutes) as? Int
        dailyGoalMinutes = Self.clampedGoal(storedGoal ?? Self.defaultGoalMinutes)
        todaySeconds = totalToday()
        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshForToday()
        }
    }

    deinit {
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
        }
    }

    /// 重新读取「今天」的累计值：跨天或从后台回到前台时调用，旧的一天自然归 0。
    func refreshForToday() {
        let stored = totalToday()
        if stored != todaySeconds {
            todaySeconds = stored
        }
    }

    /// 记录一次阅读时长（秒）。父代理从阅读器调用，可在任意线程调用。
    static func recordReading(seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        shared.addReading(seconds: seconds)
    }

    private func addReading(seconds: Double) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.addReading(seconds: seconds) }
            return
        }
        let key = StorageKey.day(Self.dayKey())
        let total = ReadingTimeSync.sanitizedSeconds(defaults.double(forKey: key)) + seconds
        defaults.set(ReadingTimeSync.sanitizedSeconds(total), forKey: key)
        refreshForToday()
        // 阅读器退出 / 进后台会调用 `recordReading`：这次会话的时长变化要马上
        // 并入服务器 `.bookself/reading-plan.json`。同步失败时协调器已把快照
        // 落成 `SyncMeta/<服务器>/plan/pending.json`，下一轮自动重试。
        Task { @MainActor in
            ReaderSyncCoordinator.shared.syncReadingPlan(force: true)
        }
    }

    static func clampedGoal(_ value: Int) -> Int {
        let bounded = min(max(value, goalRange.lowerBound), goalRange.upperBound)
        return ((bounded - goalRange.lowerBound) / goalStep) * goalStep + goalRange.lowerBound
    }

    /// 日期 key，例如 `2026-12-07`。
    static func dayKey(for date: Date = Date()) -> String {
        let components = Calendar(identifier: .gregorian)
            .dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0,
                      components.month ?? 0,
                      components.day ?? 0)
    }
}

// MARK: - Reading plan detail sheet

/// 点按首页圆环后的轻量详情：今日进度、每日目标与一句说明。
private struct ReadingPlanDetailSheet: View {
    @ObservedObject var plan: ReadingPlan
    @Environment(\.dismiss) private var dismiss

    private var statusSentence: String {
        if plan.todayMinutes >= plan.dailyGoalMinutes {
            return "今天的每日阅读目标已完成。"
        }
        return "今天已读 \(plan.todayMinutes) 分钟，距每日目标还差 \(plan.remainingMinutes) 分钟。"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 26) {
                HomeGoalRing(minutes: plan.todayMinutes,
                             goal: plan.dailyGoalMinutes,
                             scale: 2.8)
                    .padding(.top, 12)

                VStack(spacing: 8) {
                    Text("\(plan.todayMinutes) / \(plan.dailyGoalMinutes) 分钟")
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                    Text(statusSentence)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Text("每日目标可在「设置」中调整。")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("阅读计划")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(380)])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Reading goal ring

/// Apple Books 风格的圆环：环内是今日分钟数，下方一行小字是每日目标。
private struct HomeGoalRing: View {
    let minutes: Int
    let goal: Int
    var scale: CGFloat = 1

    private var fraction: Double {
        min(1, Double(minutes) / Double(max(goal, 1)))
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.25), lineWidth: 3 * scale)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(BooksTheme.accent,
                        style: StrokeStyle(lineWidth: 3 * scale, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: -1 * scale) {
                Text("\(minutes)")
                    .font(.system(size: 12 * scale, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                Text("\(goal)")
                    .font(.system(size: 7 * scale, weight: .regular, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .frame(width: 34 * scale, height: 34 * scale)
        .animation(.easeOut(duration: 0.25), value: fraction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("今日阅读 \(minutes) 分钟，目标 \(goal) 分钟")
    }
}

// MARK: - Empty state

private struct HomeEmptyShelf: View {
    var title: String
    var message: String? = nil
    var extraMessage: String? = nil
    var isFailure: Bool = false
    /// 服务器载入失败时的就地重试入口（nil 时不显示按钮）。
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: isFailure ? "exclamationmark.triangle" : "books.vertical")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(BooksTheme.sectionTitle)
            if let message {
                Text(message)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let extraMessage {
                Text(extraMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            if let onRetry {
                Button(action: onRetry) {
                    Text("重新载入")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(BooksTheme.accent)
                        .frame(minWidth: 120, minHeight: 44)
                        .background(BooksTheme.accent.opacity(0.10), in: Capsule())
                        // 命中区 = 整块胶囊，不只是文字。
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
    }
}

#Preview {
    HomeView()
        .environmentObject(LibraryStore.preview)
}

#if DEBUG
// MARK: - Temporary performance probe (DEBUG only; enabled with BOOKSELF_PERF_PROBE=1)

/// 记录 `HomeShelfSections.from` 的调用次数与总耗时，用来对比优化前后主线程成本。
enum HomePerfCounters {
    private static let lock = NSLock()
    private static var callCount = 0
    private static var totalSeconds: Double = 0
    static let enabled = ProcessInfo.processInfo.environment["BOOKSELF_PERF_PROBE"] == "1"

    static func recordSections(_ elapsed: Double) {
        lock.lock()
        callCount += 1
        totalSeconds += elapsed
        lock.unlock()
    }

    static func drain() -> (calls: Int, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        let result = (callCount, totalSeconds)
        callCount = 0
        totalSeconds = 0
        return result
    }
}

@MainActor
private enum HomePerfProbe {
    private static var hasRun = false

    static func run(library: LibraryStore) async {
        guard HomePerfCounters.enabled, !hasRun else { return }
        hasRun = true

        let watchdog = MainThreadWatchdog()
        watchdog.start()

        // 启动后的第一次 body 已经跑过 sections；先给启动阶段留一点时间。
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let startup = HomePerfCounters.drain()
        NSLog("[PERF] startup sections calls=%d total=%.1fms avg=%.2fms books=%d",
              startup.calls, startup.seconds * 1000,
              startup.calls > 0 ? startup.seconds * 1000 / Double(startup.calls) : 0,
              library.books.count)

        // 1) 直接量 sections 的计算成本（等价于一次 SwiftUI body 里第一次取 sections）。
        var samples: [Double] = []
        for _ in 0..<10 {
            let start = CFAbsoluteTimeGetCurrent()
            _ = library.homeSections
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        samples.sort()
        NSLog("[PERF] homeSections x10 ms: min=%.1f median=%.1f max=%.1f",
              samples.first ?? 0, samples[samples.count / 2], samples.last ?? 0)
        let direct = HomePerfCounters.drain()
        NSLog("[PERF] direct calls=%d total=%.1fms", direct.calls, direct.seconds * 1000)

        // 2) 用 CADisplayLink 连续滚动首页 8 秒，量帧间隔与掉帧。
        let driver = ScrollDriver()
        driver.start()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        driver.stop()

        NSLog("[PERF] scroll frames=%d fps=%.1f maxFrameGap=%.1fms hitches>50ms=%d stalls>100ms=%d scrolled=%.0fpt",
              driver.frames, driver.fps, driver.maxGapMs,
              driver.hitches50, driver.stalls100, driver.scrolledPoints)
        NSLog("[PERF] scroll sections calls=%d total=%.1fms avg=%.2fms",
              driver.sectionCalls, driver.sectionSeconds * 1000,
              driver.sectionCalls > 0 ? driver.sectionSeconds * 1000 / Double(driver.sectionCalls) : 0)

        // 3) 三排封面货架同时横向滚动 8 秒：验证「新 tile 出现时封面解码」不再卡主线程。
        let horizontal = HorizontalShelfDriver()
        horizontal.start()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        horizontal.stop()
        NSLog("[PERF] horizontal frames=%d fps=%.1f maxFrameGap=%.1fms hitches>50ms=%d stalls>100ms=%d",
              horizontal.frames, horizontal.fps, horizontal.maxGapMs,
              horizontal.hitches50, horizontal.stalls100)

        NSLog("[PERF] watchdog maxMainGap=%.1fms", watchdog.maxGapMs)
        watchdog.stop()
    }
}

/// 后台线程每 5ms 向主队列发一个空任务，测量「入队→执行」的延迟 ≈ 主线程被阻塞的时长。
final class MainThreadWatchdog {
    private let lock = NSLock()
    private var running = false
    private var recordedMax: Double = 0
    private var thread: Thread?

    var maxGapMs: Double {
        lock.lock(); defer { lock.unlock() }
        return recordedMax * 1000
    }

    func start() {
        running = true
        let thread = Thread { [weak self] in
            guard let self else { return }
            while self.isRunning {
                let enqueued = CFAbsoluteTimeGetCurrent()
                let semaphore = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    let ran = CFAbsoluteTimeGetCurrent()
                    self.record(gap: ran - enqueued)
                    semaphore.signal()
                }
                _ = semaphore.wait(timeout: .now() + 0.25)
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        thread.name = "bookself.main-thread-watchdog"
        self.thread = thread
        thread.start()
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func record(gap: Double) {
        lock.lock()
        recordedMax = max(recordedMax, gap)
        lock.unlock()
    }
}

/// 找到首页的纵向 UIScrollView 并让它匀速向下滚，用 CADisplayLink 记录每帧间隔。
@MainActor
private final class ScrollDriver: NSObject {
    private weak var scrollView: UIScrollView?
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var lastTick: CFTimeInterval = 0
    private var startOffset: CGFloat = 0
    private(set) var frames = 0
    private(set) var maxGapMs: Double = 0
    private(set) var hitches50 = 0
    private(set) var stalls100 = 0
    private(set) var scrolledPoints: CGFloat = 0

    var fps: Double {
        let elapsed = CACurrentMediaTime() - startedAt
        return elapsed > 0 ? Double(frames) / elapsed : 0
    }

    var sectionCalls: Int { sectionSummary.calls }
    var sectionSeconds: Double { sectionSummary.seconds }
    private var sectionSummary: (calls: Int, seconds: Double) = (0, 0)

    func start() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
            let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }
        scrollView = Self.largestVerticalScrollView(in: window)
        guard let scrollView else {
            NSLog("[PERF] no vertical scroll view found")
            return
        }
        startOffset = scrollView.contentOffset.y
        startedAt = CACurrentMediaTime()
        lastTick = 0
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        sectionSummary = HomePerfCounters.drain()
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if lastTick > 0 {
            let gapMs = (now - lastTick) * 1000
            maxGapMs = max(maxGapMs, gapMs)
            if gapMs > 50 { hitches50 += 1 }
            if gapMs > 100 { stalls100 += 1 }
        }
        lastTick = now
        frames += 1

        guard let scrollView else { return }
        let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        let next = min(scrollView.contentOffset.y + 2.5, maxOffset)
        if next > scrollView.contentOffset.y { scrolledPoints += next - scrollView.contentOffset.y }
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: next), animated: false)
    }

    private static func largestVerticalScrollView(in view: UIView) -> UIScrollView? {
        var best: UIScrollView?
        func walk(_ node: UIView) {
            if let scroll = node as? UIScrollView,
               scroll.contentSize.height > scroll.bounds.height + 200,
               scroll.contentSize.height > (best?.contentSize.height ?? 0) {
                best = scroll
            }
            for sub in node.subviews { walk(sub) }
        }
        walk(view)
        return best
    }
}

/// 首页的横向货架（继续阅读 / 待读 / 已读完 / 本机）同时滚动，专门踩封面首帧加载。
@MainActor
private final class HorizontalShelfDriver: NSObject {
    private var shelves: [UIScrollView] = []
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var lastTick: CFTimeInterval = 0
    private var direction: CGFloat = 1
    private(set) var frames = 0
    private(set) var maxGapMs: Double = 0
    private(set) var hitches50 = 0
    private(set) var stalls100 = 0

    var fps: Double {
        let elapsed = CACurrentMediaTime() - startedAt
        return elapsed > 0 ? Double(frames) / elapsed : 0
    }

    func start() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
            let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }
        shelves = Self.horizontalShelves(in: window)
        NSLog("[PERF] horizontal shelves found=%d", shelves.count)
        guard !shelves.isEmpty else { return }
        startedAt = CACurrentMediaTime()
        lastTick = 0
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if lastTick > 0 {
            let gapMs = (now - lastTick) * 1000
            maxGapMs = max(maxGapMs, gapMs)
            if gapMs > 50 { hitches50 += 1 }
            if gapMs > 100 { stalls100 += 1 }
        }
        lastTick = now
        frames += 1

        for shelf in shelves {
            let maxOffset = max(0, shelf.contentSize.width - shelf.bounds.width)
            guard maxOffset > 0 else { continue }
            var next = shelf.contentOffset.x + 3 * direction
            if next >= maxOffset {
                next = maxOffset
                direction = -1
            } else if next <= 0 {
                next = 0
                direction = 1
            }
            shelf.setContentOffset(CGPoint(x: next, y: shelf.contentOffset.y), animated: false)
        }
    }

    private static func horizontalShelves(in view: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        func walk(_ node: UIView) {
            if let scroll = node as? UIScrollView,
               scroll.contentSize.width > scroll.bounds.width + 200,
               scroll.bounds.height < 300 {
                result.append(scroll)
            }
            for sub in node.subviews { walk(sub) }
        }
        walk(view)
        return result
    }
}
#endif
