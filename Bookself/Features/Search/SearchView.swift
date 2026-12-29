import Foundation
import SwiftUI

/// "搜索" — local-only search over the library (no store, no online catalogue).
/// Layout follows IMG_5301: large title, rounded search field, "最近搜索" list.
struct SearchView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private static let recentsKey = "bookself.search.recents"

    @State private var query = ""
    /// 真实的搜索历史，跨启动保留；首次启动为空，交给下方空态文案说明。
    @State private var recents: [String] =
        UserDefaults.standard.stringArray(forKey: SearchView.recentsKey) ?? []
    /// 搜索结果由防抖任务写入，不再在每次 body 求值时同步折叠 + 转拼音整个书库。
    @State private var results: [Book] = []
    /// 当前 `results` 对应的查询词：输入变了但防抖任务还没跑完时，不能把旧结果显示成新查询的结果。
    @State private var resultsQuery = ""
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var prewarmTask: Task<Void, Never>?
    /// 每本书的折叠/拼音 key 只算一次：`applyingTransform(.toLatin)` 是大头，
    /// 原来每敲一个字符、每次视图刷新都重算一遍，书多时输入明显卡顿。
    @MainActor private static var searchKeyCache: [String: String] = [:]

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cacheKey(for book: Book) -> String {
        "\(book.id.uuidString)|\(book.title)|\(book.author)"
    }

    @MainActor private static func cachedSearchKey(for book: Book) -> String {
        let key = cacheKey(for: book)
        if let cached = searchKeyCache[key] { return cached }
        let value = searchKey(book.title + " " + book.author)
        if searchKeyCache.count > 5000 { searchKeyCache.removeAll(keepingCapacity: true) }
        searchKeyCache[key] = value
        return value
    }

    /// 折叠大小写、音调、全角/半角，并把中日韩字符转成拼音：
    /// 于是「ＡＢＣ」与「abc」、「zhongguo」与「中国」都能互搜。
    /// IOS-P2-01：`Task.detached` 里调用 → 必须是 nonisolated，
    /// 否则 Swift 6 报「main actor-isolated static method in nonisolated context」。
    nonisolated private static func searchKey(_ text: String) -> String {
        var key = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "zh_Hans_CN")
        )
        if let latin = key.applyingTransform(.toLatin, reverse: false) {
            key = latin.folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: nil
            )
        }
        return key.replacingOccurrences(of: " ", with: "")
    }

    @MainActor private func scheduleSearch() {
        searchTask?.cancel()
        let needleText = trimmed
        let needle = Self.searchKey(needleText)
        guard !needle.isEmpty else {
            results = []
            resultsQuery = ""
            isSearching = false
            return
        }
        // 输入已经变了：先收起旧结果，避免「输入 x 却显示上一次查询的书」。
        resultsQuery = ""
        isSearching = true
        searchTask = Task { @MainActor in
            // 输入暂停 150ms 再算：连打时不再每个字符都扫一遍书库。
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let books = library.accessibleBooks
            // key 在 MainActor 上取（缓存只在这里读写），过滤只比较字符串。
            var keyed: [(book: Book, key: String)] = []
            keyed.reserveCapacity(books.count)
            for book in books {
                keyed.append((book, Self.cachedSearchKey(for: book)))
            }
            let filtered = LibraryStore.deduplicatedByID(
                keyed
                    .filter { $0.key.contains(needle) }
                    .map { $0.book }
            )
            .sorted { lhs, rhs in
                let result = lhs.title.localizedStandardCompare(rhs.title)
                if result == .orderedSame { return lhs.id.uuidString < rhs.id.uuidString }
                return result == .orderedAscending
            }
            guard !Task.isCancelled else { return }
            results = filtered
            resultsQuery = needleText
            isSearching = false
        }
    }

    /// 在后台把全部书名的折叠/拼音 key 预热一次；首屏输入不再为整个书库做同步转换。
    private func prewarmSearchKeys() {
        let snapshot = library.accessibleBooks.map { book in
            (key: Self.cacheKey(for: book), text: book.title + " " + book.author)
        }
        prewarmTask?.cancel()
        prewarmTask = Task { @MainActor in
            let entries = await Task.detached(priority: .utility) { () -> [(String, String)] in
                snapshot.map { ($0.key, Self.searchKey($0.text)) }
            }.value
            guard !Task.isCancelled else { return }
            for (key, value) in entries where Self.searchKeyCache[key] == nil {
                Self.searchKeyCache[key] = value
            }
        }
    }

    private var padding: CGFloat { BooksTheme.Metric.padding(horizontalSizeClass) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("搜索")
                        .font(BooksTheme.largeTitle)
                        .padding(.top, 8)

                    searchField

                    if trimmed.isEmpty {
                        recentSection
                    } else if resultsQuery != trimmed || isSearching {
                        searchingRow
                    } else if results.isEmpty {
                        Text("没有找到与「\(trimmed)」匹配的图书")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    } else {
                        resultsSection
                    }
                }
                .padding(.horizontal, padding)
                .padding(.bottom, 140)
                .frame(maxWidth: horizontalSizeClass == .regular ? 760 : .infinity, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Color(uiColor: .systemBackground))
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: query) { _, _ in scheduleSearch() }
            .onChange(of: library.accessibleBooks) { _, _ in
                prewarmSearchKeys()
                scheduleSearch()
            }
            .onAppear { prewarmSearchKeys() }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Book.self) { book in
                BookDetailView(book: book)
            }
        }
    }

    // MARK: Field

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
            TextField("你的书库", text: $query)
                .font(.system(size: 16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(commitSearch)
            if !trimmed.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        // 搜索框容器 = 页面 chrome：官方玻璃面板。
        // iOS 26+ `.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))`，
        // iOS 17–18 系统 `.regularMaterial`；不自建填充/描边/高光/阴影。
        // TextField 仍是普通可输入控件，焦点、清除按钮与键盘行为不变。
        .modifier(OfficialGlassPanel(cornerRadius: 12))
    }

    // MARK: Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近搜索")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                if !recents.isEmpty {
                    Button("清除") {
                        recents = []
                        persistRecents()
                    }
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 8)

            if recents.isEmpty {
                Text("搜索书名或作者，结果来自本机与当前服务器的书库。")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .padding(.top, 10)
            } else {
                ForEach(recents, id: \.self) { term in
                    Button {
                        query = term
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                            Text(term)
                                .font(.system(size: 16))
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .padding(.vertical, 11)
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 24)
                }
            }
        }
        .padding(.top, 6)
    }

    // MARK: Results

    private var searchingRow: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("正在搜索…")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resultsSection: some View {
        LazyVStack(spacing: 0) {
            ForEach(results) { book in
                NavigationLink(value: book) {
                    HStack(spacing: 12) {
                        BookCover(book: book, maxPixel: 192)
                            .frame(width: 52, height: 78)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(book.title)
                                .font(.system(size: 15, weight: .medium))
                                .lineLimit(1)
                            Text(book.author.isEmpty ? "未知作者" : book.author)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(book.progressText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 点结果是最常见的搜索路径：和键盘「搜索」一样写入最近搜索。
                .simultaneousGesture(TapGesture().onEnded { commitSearch() })
                if book.id != results.last?.id {
                    Divider().padding(.leading, 64)
                }
            }
        }
    }

    private func commitSearch() {
        guard !trimmed.isEmpty else { return }
        // 大小写 / 全半角不同也算同一个词，避免「Coffee」「coffee」两条。
        recents.removeAll {
            $0.compare(trimmed,
                       options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        recents.insert(trimmed, at: 0)
        if recents.count > 6 { recents.removeLast(recents.count - 6) }
        persistRecents()
    }

    private func persistRecents() {
        UserDefaults.standard.set(recents, forKey: Self.recentsKey)
    }
}

#Preview {
    SearchView()
        .environmentObject(LibraryStore.preview)
}
