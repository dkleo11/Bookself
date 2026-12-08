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

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var results: [Book] {
        let needle = Self.searchKey(trimmed)
        guard !needle.isEmpty else { return [] }
        return library.accessibleBooks
            .filter { Self.searchKey($0.title + " " + $0.author).contains(needle) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// 折叠大小写、音调、全角/半角，并把中日韩字符转成拼音：
    /// 于是「ＡＢＣ」与「abc」、「zhongguo」与「中国」都能互搜。
    private static func searchKey(_ text: String) -> String {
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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                Text("搜索书名或作者，结果只来自本地书库。")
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

    private var resultsSection: some View {
        VStack(spacing: 0) {
            ForEach(results) { book in
                NavigationLink(value: book) {
                    HStack(spacing: 12) {
                        BookCover(book: book)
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
