import SwiftUI

/// "首页" — Apple Books Home tab: large title + reading-goal ring,
/// a horizontally scrolling "继续阅读" shelf and a "待读" cover shelf.
/// Metrics come from docs/APPLE_BOOKS_UI.md (iPhone 402×874pt, iPad 1210×834pt).
struct HomeView: View {
    @EnvironmentObject private var library: LibraryStore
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

                    if library.accessibleBooks.isEmpty {
                        HomeEmptyShelf(failureMessage: remoteFailureMessage)
                            .padding(.top, 72)
                    } else {
                        if !library.continueReading.isEmpty {
                            section(title: "继续阅读") {
                                continueShelf
                            }
                        }
                        if !library.wantToRead.isEmpty {
                            section(title: "待读") {
                                coverShelf(library.wantToRead)
                            }
                        }
                        if !library.finished.isEmpty {
                            section(title: "已读完") {
                                coverShelf(library.finished)
                            }
                        }
                    }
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
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { readingPlan.refreshForToday() }
            }
            .sheet(isPresented: $showReadingPlanDetail) {
                ReadingPlanDetailSheet(plan: readingPlan)
            }
        }
    }

    // MARK: Header

    private var header: some View {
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

    private var continueShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 16) {
                ForEach(library.continueReading) { book in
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
                        HomeShelfTile(book: book, width: 112)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, contentPadding)
            .padding(.vertical, 8)
        }
    }

    /// 书库为空 + 服务器载入失败时，空态必须说清原因（否则像是书被人清空了）。
    private var remoteFailureMessage: String? {
        guard library.accessibleBooks.isEmpty else { return nil }
        if case .failed(let message) = library.remoteState { return message }
        return nil
    }
}

// MARK: - Continue-reading card

/// 249×80 (iPhone) / 280×84 (iPad) card: 37×56 thumbnail, three-line text stack,
/// trailing ellipsis. Background is the cover palette at low opacity.
private struct HomeContinueCard: View {
    let book: Book
    let size: CGSize

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 12) {
                BookCover(book: book)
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
                .padding(.trailing, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
                .padding(.trailing, 2)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BookCover(book: book)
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
            guard entry.key.hasPrefix(prefix), day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  let seconds = (entry.value as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0 else { return }
            days[day] = min(seconds, 86400)
        }
        let peers = try await ReadingTimeSync.run(settings: settings, password: password, id: id, days: days)
        guard ServerSettingsStore.shared.settings == settings else { return }
        defaults.set(peers, forKey: Self.readingTimePeersKey + "." + settings.serverURLText + "|" + SMBClient.normalizedPath(settings.folderPath))
        refreshForToday()
    }

    private func totalToday() -> Double {
        let day = Self.dayKey()
        let local = defaults.double(forKey: StorageKey.day(day))
        let settings = defaults.data(forKey: "bookself.serverSettings").flatMap {
            try? JSONDecoder().decode(ServerSettings.self, from: $0)
        }
        let peers = settings.flatMap { config -> [String: Double]? in
            guard config.isConfigured else { return nil }
            let key = Self.readingTimePeersKey + "." + config.serverURLText + "|" + SMBClient.normalizedPath(config.folderPath)
            return defaults.dictionary(forKey: key) as? [String: Double]
        } ?? [:]
        return ReadingTimeSync.sanitizedSeconds(ReadingTimeSync.sanitizedSeconds(local) + ReadingTimeSync.sanitizedSeconds(peers[day] ?? 0))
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

    private init(defaults: UserDefaults = .standard) {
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
    var failureMessage: String? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: failureMessage == nil ? "books.vertical" : "exclamationmark.triangle")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.tertiary)
            Text(failureMessage == nil ? "书库还没有图书" : "无法载入服务器书库")
                .font(BooksTheme.sectionTitle)
            if let failureMessage {
                Text(failureMessage)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Text("到「设置」检查服务器与图书文件夹，然后点「从服务器刷新书库」。")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            } else {
                Text("在「书库」中导入 EPUB 或 PDF，开始你的阅读。")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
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
