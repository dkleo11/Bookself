import SwiftUI
import UniformTypeIdentifiers

private enum LibraryShelfFilter: String, CaseIterable, Identifiable {
    case all, finished, unfinished, pdf, epub
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .finished: "已读完"
        case .unfinished: "未读完"
        case .pdf: "PDF"
        case .epub: "EPUB"
        }
    }

    func matches(_ book: Book) -> Bool {
        switch self {
        case .all: true
        case .finished: book.isFinished
        case .unfinished: !book.isFinished
        case .pdf: book.format == .pdf
        case .epub: book.format == .epub
        }
    }
}

/// "书库" — large title, two 48pt circular buttons (view/sort menu + 藏书 sheet),
/// a 2-column (iPhone) / 6-column (iPad) cover grid and a list mode.
struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("bookself.library.listMode") private var isList = false
    @ObservedObject private var server = ServerSettingsStore.shared
    /// 阅读记录同步（手动同步 / 待重试 / 冲突）状态源。
    @ObservedObject private var sync = ReaderSyncCoordinator.shared
    @State private var showCollections = false
    /// 当前书库来源：本机 / 服务器。**必须持久化**——放在 @State 里时，
    /// 切换 tab、进出详情页导致视图重建后会静默回到「本机」，用户每次都要重选。
    @AppStorage("bookself.library.showServer") private var showServer = false
    @State private var filter: LibraryShelfFilter = .all
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var importNotice: ImportNotice?
    /// 当前书库的自建收藏夹。服务器书库读 `<图书文件夹>/.bookself/collections-v1.json`，
    /// 本机书库存 UserDefaults —— 收藏归属当前书库，换书库就换一份。
    @State private var collections: [ShelfCollection] = []
    @State private var collectionsError: String?
    /// 每次切换书库 / 换服务器都递增：旧的 load 结果晚到时直接丢弃，
    /// 否则会把上一台服务器的收藏夹显示在新书库上。
    @State private var collectionsToken = 0
    @State private var selectedCollectionID: String?
    /// 实测的内容宽度：列数按它算，iPad 竖屏 / 分屏才不会把封面压成一条细图。
    @State private var measuredWidth: CGFloat = 0

    private var contentPadding: CGFloat { BooksTheme.Metric.padding(sizeClass) }

    private var isServerConfigured: Bool {
        ServerSettingsStore.shared.settings.isConfigured
    }

    /// 目标列宽来自 docs/APPLE_BOOKS_UI.md（iPhone 157pt / iPad 167.5pt）。
    /// 以前这里写死 2 / 6 列，iPad 竖屏（834pt）只有 ~105pt 一格。
    private var columnCount: Int {
        let spacing = BooksTheme.Metric.gridSpacing
        let target: CGFloat = sizeClass == .regular ? 167 : 157
        let fallback = sizeClass == .regular ? 6 : 2
        guard measuredWidth > 0 else { return fallback }
        let available = max(measuredWidth - contentPadding * 2, 1)
        let raw = (available + spacing) / (target + spacing)
        return min(6, max(2, Int(raw.rounded())))
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(),
                                  spacing: BooksTheme.Metric.gridSpacing,
                                  alignment: .top),
              count: columnCount)
    }

    private var sourceBooks: [Book] { showServer && isServerConfigured ? library.serverBooks(for: server.settings) : library.localBooks }

    /// 收藏夹的归属文件夹：服务器书库用它把 remotePath 折成「文件夹内相对路径」，
    /// 本机书库为 nil（成员用 book id）。
    private var collectionFolder: String? {
        showServer && isServerConfigured ? SMBClient.normalizedPath(server.settings.folderPath) : nil
    }

    private var collectionStore: ShelfCollectionStore {
        if showServer && isServerConfigured {
            return ShelfCollectionStore(settings: server.settings, password: server.password)
        }
        return ShelfCollectionStore()
    }

    private func collectionKey(for book: Book) -> String? {
        ShelfCollection.bookKey(bookID: book.id.uuidString, remotePath: book.remotePath, folder: collectionFolder)
    }

    private var selectedCollection: ShelfCollection? {
        guard let selectedCollectionID else { return nil }
        return collections.first { $0.id == selectedCollectionID }
    }

    private var visibleBooks: [Book] {
        var list = sourceBooks.filter(filter.matches)
        if let selectedCollection {
            list = list.filter { book in
                guard let key = collectionKey(for: book) else { return false }
                return selectedCollection.bookKeys.contains(key)
            }
        }
        return library.sorted(list)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header

                    Text(showServer && isServerConfigured ? server.settings.serverURLText + " · " + server.settings.folderDisplay : "本机")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, contentPadding)
                    if filter != .all || selectedCollection != nil { filterChip }

                    if visibleBooks.isEmpty {
                        LibraryEmptyShelf(failureMessage: showServer ? remoteFailureMessage : nil)
                            .padding(.top, 64)
                    } else {
                        if showServer, case .failed(let message) = library.remoteState {
                            serverFailureBanner(message)
                        }
                        if isList {
                            bookList
                        } else {
                            coverGrid
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 140)
                .frame(maxWidth: .infinity, alignment: .leading)
                // 记录同步的失败 / 冲突面板挂在内容上，和导入 alert 分属两个视图层级，
                // 不会互相顶掉。
                .alert(item: $sync.alert) { alert in
                    Alert(
                        title: Text(alert.title),
                        message: Text(alert.message),
                        dismissButton: .default(Text("好"))
                    )
                }
                .sheet(item: $sync.conflict) { prompt in
                    RecordSyncConflictSheet(
                        prompt: prompt,
                        onResolve: { choice in
                            Task {
                                guard let outcome = await ReaderSyncCoordinator.shared
                                    .resolve(prompt, choice: choice) else { return }
                                if let book = library.books.first(where: { $0.id == prompt.bookID }) {
                                    RecordSyncUI.applySynced(outcome, book: book, library: library)
                                }
                            }
                        },
                        onCancel: {
                            // 「稍后再说」：冲突状态保留，图标继续提示，下次同步再问。
                            ReaderSyncCoordinator.shared.conflict = nil
                        }
                    )
                }
                .onAppear {
                    sync.retryPendingIfNeeded(books: library.accessibleBooks)
                    reloadCollections()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    sync.retryPendingIfNeeded(books: library.accessibleBooks)
                }
                .onChange(of: server.settings) { _, _ in
                    // 换了服务器 / 文件夹：上一台服务器的图标、待重试集合、冲突面板
                    // 全部作废，避免把 A 服务器的状态显示在 B 服务器的书库上。
                    sync.configurationChanged()
                    reloadCollections(clear: true)
                }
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
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.epub, .pdf],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    importBooks(at: urls)
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        importNotice = ImportNotice(title: "无法打开所选文件",
                                                    message: error.localizedDescription)
                    }
                }
            }
            .alert(item: $importNotice) { notice in
                Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    dismissButton: .default(Text("好"))
                )
            }
            .sheet(isPresented: $showCollections) {
                LibraryCollectionsSheet(
                    books: sourceBooks,
                    collections: collections,
                    collectionsError: collectionsError,
                    folder: collectionFolder,
                    onSelect: { selected in
                        selectedCollectionID = nil
                        filter = selected
                    },
                    onSelectCollection: { collection in
                        filter = .all
                        selectedCollectionID = collection.id
                    },
                    onCreate: { name in
                        createCollection(named: name)
                    }
                )
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Menu {
                Picker("书库位置", selection: $showServer) {
                    Label("本机", systemImage: "iphone").tag(false)
                    if isServerConfigured {
                        Label(server.settings.serverURLText + " · " + server.settings.folderDisplay,
                              systemImage: "externaldrive.connected.to.line.below").tag(true)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("书库").font(BooksTheme.largeTitle).fixedSize()
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showServer && isServerConfigured ? "书库，服务器" : "书库，本机")
            .onChange(of: showServer) { _, _ in
                filter = .all
                // 收藏夹归属书库：切换时先清空再载入，加载期间不显示上一份。
                reloadCollections(clear: true)
            }
            .onChange(of: isServerConfigured) { _, configured in
                if !configured { showServer = false }
            }

            Spacer(minLength: 8)

            importMenu

            Menu {
                Picker("显示方式", selection: $isList) {
                    Label("网格", systemImage: "square.grid.2x2").tag(false)
                    Label("列表", systemImage: "list.bullet").tag(true)
                }
                Picker("排序方式", selection: $library.sortOrder) {
                    ForEach(LibraryStore.SortOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
            } label: {
                LibraryCircleButton(systemImage: "line.3.horizontal")
            }
            .buttonStyle(.plain)
            .tint(.primary)

            Button {
                showCollections = true
            } label: {
                LibraryCircleButton(systemImage: "ellipsis")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, contentPadding)
    }

    /// 导入入口：始终可用的「从「文件」导入」+ 服务器刷新（未配置时置灰并说明）。
    private var importMenu: some View {
        Menu {
            Button {
                showImporter = true
            } label: {
                Label("从「文件」导入", systemImage: "folder")
            }

            Button {
                Task { await library.refreshRemoteLibrary() }
            } label: {
                Label("从服务器刷新书库", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!isServerConfigured || library.remoteState == .loading)

            if !isServerConfigured {
                Section {
                    Text("先在「设置」里配置服务器，才能刷新服务器书库")
                }
            }
            if isImporting {
                Section {
                    Text("正在导入…")
                }
            }
        } label: {
            LibraryCircleButton(systemImage: "plus")
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(isImporting)
    }

    /// 服务器刷新失败时在列表上方就地提示：本机书还在，只是服务器那组没刷新成功。
    private func serverFailureBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text("服务器书库刷新失败：\(message)")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(BooksTheme.circleButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, contentPadding)
    }

    // MARK: Import

    /// 逐个导入（失败不能中断其余文件），结束后用系统 alert 汇报失败项。
    private func importBooks(at urls: [URL]) {
        guard !urls.isEmpty, !isImporting else { return }
        isImporting = true
        Task {
            var imported = 0
            var failures: [String] = []
            for url in urls {
                do {
                    let book = try await ImportService.importBook(at: url)
                    library.upsertImported(book)
                    imported += 1
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            isImporting = false
            guard !failures.isEmpty else { return }
            let title = imported > 0 ? "已导入 \(imported) 本，部分文件失败" : "导入失败"
            importNotice = ImportNotice(title: title, message: failures.joined(separator: "\n"))
        }
    }

    // MARK: 收藏夹

    /// 载入当前书库的收藏夹。`clear` 用于切换书库：先清掉上一份，避免旧书库的
    /// 收藏夹在加载期间继续显示 / 被点进筛选。
    private func reloadCollections(clear: Bool = false) {
        collectionsToken += 1
        let token = collectionsToken
        if clear {
            collections = []
            collectionsError = nil
            selectedCollectionID = nil
        }
        let store = collectionStore
        Task {
            do {
                let loaded = try await store.load()
                guard token == collectionsToken else { return }
                collections = loaded
                collectionsError = nil
                // 选中的收藏夹在换书库后不一定还存在，跟着丢掉。
                if let id = selectedCollectionID, !loaded.contains(where: { $0.id == id }) {
                    selectedCollectionID = nil
                }
            } catch {
                guard token == collectionsToken else { return }
                collectionsError = error.localizedDescription
            }
        }
    }

    private func createCollection(named name: String) {
        collectionsToken += 1
        let token = collectionsToken
        let store = collectionStore
        Task {
            do {
                let updated = try await store.create(name)
                guard token == collectionsToken else { return }
                collections = updated
                collectionsError = nil
                // 新建后不自动切到这份空收藏夹：留在当前列表，用户接着在书籍
                // 菜单里往里加，避免刚建完看到一个空书架。
            } catch {
                guard token == collectionsToken else { return }
                importNotice = ImportNotice(title: "新建收藏夹失败", message: error.localizedDescription)
            }
        }
    }

    /// 书籍更多菜单里的「加入 / 移出收藏夹」。结果带 token 校验：切换书库时
    /// 晚到的写入结果不许覆盖新书库的列表。
    private func toggleMembership(_ collection: ShelfCollection, book: Book) {
        guard let key = collectionKey(for: book) else { return }
        collectionsToken += 1
        let token = collectionsToken
        let store = collectionStore
        Task {
            do {
                let updated = try await store.toggle(key, in: collection.id)
                guard token == collectionsToken else { return }
                collections = updated
                collectionsError = nil
            } catch {
                guard token == collectionsToken else { return }
                importNotice = ImportNotice(title: "收藏夹没有更新", message: error.localizedDescription)
            }
        }
    }

    private var filterChip: some View {
        HStack(spacing: 8) {
            Text(selectedCollection?.name ?? filter.title)
                .font(.system(size: 13, weight: .medium))
            Button {
                filter = .all
                selectedCollectionID = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(BooksTheme.circleButtonFill, in: Capsule())
        .padding(.horizontal, contentPadding)
    }

    // MARK: Grid

    private var coverGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: BooksTheme.Metric.gridSpacing) {
            ForEach(visibleBooks) { book in
                LibraryGridCell(
                    book: book,
                    collections: collections,
                    collectionKey: collectionKey(for: book),
                    onToggleCollection: { collection in
                        toggleMembership(collection, book: book)
                    }
                )
            }
        }
        .padding(.horizontal, contentPadding)
        // iOS 18 的 onGeometryChange 在 iOS 17 上不存在：用 GeometryReader 放到
        // background 里量宽度，只在变化超过 0.5pt 时写回，避免量测→重布局抖动。
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { updateMeasuredWidth(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in
                        updateMeasuredWidth(width)
                    }
            }
        )
    }

    private func updateMeasuredWidth(_ width: CGFloat) {
        if abs(measuredWidth - width) > 0.5 { measuredWidth = width }
    }

    /// 服务器载入失败时要让人看到原因，而不是只显示「这里还没有图书」。
    /// 只在整个书库为空时生效：分组筛选（如 PDF）为空是正常情况，不该报服务器错误。
    private var remoteFailureMessage: String? {
        guard sourceBooks.isEmpty else { return nil }
        if case .failed(let message) = library.remoteState { return message }
        return nil
    }

    // MARK: List

    private var bookList: some View {
        LazyVStack(spacing: 0) {
            ForEach(visibleBooks) { book in
                LibraryListRow(
                    book: book,
                    collections: collections,
                    collectionKey: collectionKey(for: book),
                    onToggleCollection: { collection in
                        toggleMembership(collection, book: book)
                    }
                )
                if book.id != visibleBooks.last?.id {
                    Divider()
                        .padding(.leading, 66)
                }
            }
        }
        .padding(.horizontal, contentPadding)
    }
}

// MARK: - Circular header button

private struct LibraryCircleButton: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: BooksTheme.Metric.headerCircle, height: BooksTheme.Metric.headerCircle)
            .background(BooksTheme.circleButtonFill, in: Circle())
            .contentShape(Circle())
    }
}

private struct CloudAvailabilityIcon: View {
    let book: Book
    @Environment(\.scenePhase) private var scenePhase
    @State private var needsDownload = false

    var body: some View {
        Group {
            if book.originResolved == .server && needsDownload {
                Image(systemName: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("尚未下载到本机")
            }
        }
        .task(id: "\(book.id)-\(scenePhase)") {
            guard book.originResolved == .server else { return }
            // touch: false —— 列表渲染只是探针，不能把这本书在 LRU 里「刷热」，
            // 否则滚动一遍书库就会把别的书的缓存挤掉。
            needsDownload = await BookFileLocator.cachedFileURL(for: book, touch: false) == nil
        }
    }
}

// MARK: - Grid cell

/// Cover (1:1.38) with a metadata row: progress on the left, ellipsis menu on the right.
private struct LibraryGridCell: View {
    let book: Book
    let collections: [ShelfCollection]
    /// 这本书在当前书库里的收藏成员 key；服务器书库是「文件夹内相对路径」，
    /// 本机书库是 book id。nil 表示这本书不属于当前书库（无法加入收藏）。
    let collectionKey: String?
    var onToggleCollection: (ShelfCollection) -> Void

    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var sync = ReaderSyncCoordinator.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: book) {
                BookCover(book: book)
                    .aspectRatio(1 / BooksTheme.Metric.coverAspect, contentMode: .fit)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Text(book.progressText)
                    .font(BooksTheme.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                CloudAvailabilityIcon(book: book)
                RecordSyncStatusIcon(state: sync.state(for: book))
                Menu {
                    if sync.canSyncManually(book) {
                        Button {
                            requestManualSync()
                        } label: {
                            Label("同步阅读记录", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(sync.state(for: book) == .inProgress)
                    }
                    collectionMenu
                    Button(book.isFinished ? "标记为未读" : "标记已读完") {
                        library.toggleFinished(book)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tint(.primary)
            }
        }
    }

    /// 书籍更多菜单里的收藏夹子菜单：列出当前书库的收藏夹，勾选表示已在其中。
    /// 没有收藏夹时整段不出现（不放死入口），新建入口在「藏书」表里。
    @ViewBuilder
    private var collectionMenu: some View {
        if let collectionKey, !collections.isEmpty {
            Menu {
                ForEach(collections) { collection in
                    Button {
                        onToggleCollection(collection)
                    } label: {
                        Label(
                            collection.name,
                            systemImage: collection.bookKeys.contains(collectionKey)
                                ? "checkmark.circle.fill"
                                : "circle"
                        )
                    }
                }
            } label: {
                Label("收藏夹", systemImage: "folder")
            }
        }
    }

    /// 手动同步：结果里的记录（尤其从服务器拉下来的进度）要立刻反映到卡片上。
    private func requestManualSync() {
        guard sync.state(for: book) != .inProgress else { return }
        Task {
            guard let outcome = await ReaderSyncCoordinator.shared.syncNow(book: book) else { return }
            RecordSyncUI.applySynced(outcome, book: book, library: library)
        }
    }
}

// MARK: - List row

/// List mode: 52×78 thumbnail, title / author stack, progress and ellipsis.
private struct LibraryListRow: View {
    let book: Book
    let collections: [ShelfCollection]
    let collectionKey: String?
    var onToggleCollection: (ShelfCollection) -> Void

    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var sync = ReaderSyncCoordinator.shared

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink(value: book) {
                HStack(spacing: 14) {
                    BookCover(book: book)
                        .frame(width: 52, height: 78)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.title)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(book.author.isEmpty ? "未知作者" : book.author)
                            .font(BooksTheme.captionStrong)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(book.progressText)
                .font(BooksTheme.caption)
                .foregroundStyle(.secondary)

            CloudAvailabilityIcon(book: book)
            RecordSyncStatusIcon(state: sync.state(for: book))
            Menu {
                if sync.canSyncManually(book) {
                    Button {
                        requestManualSync()
                    } label: {
                        Label("同步阅读记录", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(sync.state(for: book) == .inProgress)
                }
                collectionMenu
                Button(book.isFinished ? "标记为未读" : "标记已读完") {
                    library.toggleFinished(book)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
        }
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var collectionMenu: some View {
        if let collectionKey, !collections.isEmpty {
            Menu {
                ForEach(collections) { collection in
                    Button {
                        onToggleCollection(collection)
                    } label: {
                        Label(
                            collection.name,
                            systemImage: collection.bookKeys.contains(collectionKey)
                                ? "checkmark.circle.fill"
                                : "circle"
                        )
                    }
                }
            } label: {
                Label("收藏夹", systemImage: "folder")
            }
        }
    }

    private func requestManualSync() {
        guard sync.state(for: book) != .inProgress else { return }
        Task {
            guard let outcome = await ReaderSyncCoordinator.shared.syncNow(book: book) else { return }
            RecordSyncUI.applySynced(outcome, book: book, library: library)
        }
    }
}

// MARK: - Empty state

private struct LibraryEmptyShelf: View {
    var failureMessage: String? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: failureMessage == nil ? "books.vertical" : "exclamationmark.triangle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text(failureMessage == nil ? "这里还没有图书" : "无法载入服务器书库")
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
                Text("从「藏书」中选择其他分组，或导入新的图书。")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
    }
}

// MARK: - 藏书 / collections sheet

private struct LibraryCollectionsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let books: [Book]
    /// 当前书库的自建收藏夹（服务器书库来自服务器文件，本机书库来自 UserDefaults）。
    let collections: [ShelfCollection]
    let collectionsError: String?
    /// 服务器书库的文件夹（用来把 remotePath 折成成员 key）；本机书库为 nil。
    let folder: String?
    let onSelect: (LibraryShelfFilter) -> Void
    let onSelectCollection: (ShelfCollection) -> Void
    let onCreate: (String) -> Void

    @State private var showCreate = false
    @State private var newName = ""

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader

            List {
                Section {
                    filterRow(.finished, icon: "checkmark.circle")
                    filterRow(.unfinished, icon: "circle")
                }
                Section {
                    filterRow(.pdf, icon: "doc.text")
                    filterRow(.epub, icon: "book")
                }
                Section {
                    ForEach(collections) { collection in
                        LibraryCollectionsRow(
                            icon: "folder",
                            title: collection.name,
                            count: memberCount(collection)
                        ) {
                            onSelectCollection(collection)
                            dismiss()
                        }
                    }
                    Button {
                        newName = ""
                        showCreate = true
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 18))
                                .frame(width: 26, alignment: .leading)
                            Text("新建收藏夹")
                                .font(.system(size: 17))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.primary)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let collectionsError {
                        Text("收藏夹载入失败：\(collectionsError)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("收藏夹")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .alert("新建收藏夹", isPresented: $showCreate) {
            TextField("收藏夹名称", text: $newName)
            Button("创建") {
                let name = newName
                dismiss()
                onCreate(name)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("收藏夹只记录成员，不会复制任何图书文件。")
        }
    }

    /// 当前书库里属于这个收藏夹的图书数量（成员按当前书库口径折算 key）。
    private func memberCount(_ collection: ShelfCollection) -> Int {
        books.filter { book in
            guard let key = ShelfCollection.bookKey(
                bookID: book.id.uuidString,
                remotePath: book.remotePath,
                folder: folder
            ) else { return false }
            return collection.bookKeys.contains(key)
        }.count
    }

    private var sheetHeader: some View {
        ZStack {
            Text("藏书")
                .font(.system(size: 17, weight: .semibold))

            HStack(spacing: 12) {
                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .background(BooksTheme.circleButtonFill, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private func filterRow(_ filter: LibraryShelfFilter, icon: String) -> some View {
        LibraryCollectionsRow(icon: icon, title: filter.title, count: books.filter(filter.matches).count) {
            select(filter)
        }
    }

    private func select(_ newFilter: LibraryShelfFilter) {
        onSelect(newFilter)
        dismiss()
    }
}

private struct LibraryCollectionsRow: View {
    let icon: String
    let title: String
    let count: Int
    let action: () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                    .frame(width: 26, alignment: .leading)
                Text(title)
                    .font(.system(size: 17))
                Spacer(minLength: 8)
                Text("\(count)")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Import notice

private struct ImportNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

#Preview {
    LibraryView()
        .environmentObject(LibraryStore.preview)
}
