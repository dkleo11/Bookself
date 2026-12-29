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
        // IOS-P1-07：筛选口径必须与首页分区（`HomeShelfSections.normalizedFinished`）
        // 一致 —— 直接读 `isFinished` 会让「读到 100% 但没点标记」的书同时不出现在
        // 「已读完」里，还赖在「未读完」里，和首页「已读完」自相矛盾。
        let finished = HomeShelfSections.normalizedFinished(
            isFinished: book.isFinished,
            progress: book.progress,
            pageCount: book.pageCount,
            lastOpened: book.lastOpened
        )
        switch self {
        case .all: return true
        case .finished: return finished
        case .unfinished: return !finished
        case .pdf: return book.format == .pdf
        case .epub: return book.format == .epub
        }
    }
}

/// 书库「排序方式」在 UserDefaults 里的唯一 key。
///
/// 书库页（`@AppStorage`）与冷启动（`BookselfApp.init`）共用这一份：`LibraryStore` 的
/// 默认值是「最近阅读」，只在 `LibraryView.onAppear` 回读的话，首帧已经按默认值排过一次
/// 网格，「排序方式」选择器也会先显示「最近阅读」再跳成用户上次选的那项。
enum LibrarySortPreference {
    static let storageKey = "bookself.library.sortOrder"

    /// 上次落盘的排序方式；没有存过或值非法时返回 nil（保持 `LibraryStore` 的默认值）。
    static func stored(from defaults: UserDefaults = .standard) -> LibraryStore.SortOrder? {
        guard let raw = defaults.string(forKey: storageKey) else { return nil }
        return LibraryStore.SortOrder(rawValue: raw)
    }

    /// 写入排序方式：由选单动作直接落盘，避免在 Menu 选中事务内同时触发 `@AppStorage` 与 `@Published` 双重视图失效。
    static func save(_ order: LibraryStore.SortOrder, to defaults: UserDefaults = .standard) {
        defaults.set(order.rawValue, forKey: storageKey)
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
    /// 收藏夹写操作的串行链（见 `enqueueCollectionWork`）：连续新建/加书不能并行整份写。
    @State private var collectionWork: Task<Void, Never>?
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

    /// 书库左上角「位置」的语义值。当前快照只有「本机 / 当前激活服务器」两档；
    /// 选中服务器时导入文件必须自动上传（见 `ServerImportService`）。
    /// 服务器配置缺失时仍返回 `.server`，让导入路径能给出「未配置」提示。
    private var currentLocation: LibraryLocation {
        if showServer {
            return .server(shelfIdentity: ReaderSyncCoordinator.identity(for: server.settings))
        }
        return .local
    }

    /// 收藏夹的归属文件夹：服务器书库用它把 remotePath 折成「文件夹内相对路径」，
    /// 本机书库为 nil（成员用 book id）。
    private var collectionFolder: String? {
        showServer && isServerConfigured ? SMBClient.normalizedPath(server.settings.folderPath) : nil
    }

    private var collectionStore: ShelfCollectionStore {
        if showServer && isServerConfigured {
            // 收藏夹是用户在书库里点出来的：饱和时不能按自动路径拿空列表。
            return UserSyncEntry.collectionStore(
                settings: server.settings, password: server.password
            )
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

    // MARK: 排序方式持久化

    /// 切换排序方式并落盘：只触发 `library.sortOrder` 单次发布，避免与 `@AppStorage` 双重失效。
    private func selectSortOrder(_ order: LibraryStore.SortOrder) {
        if library.sortOrder != order {
            library.sortOrder = order
        }
        LibrarySortPreference.save(order)
    }

    /// 冷启动 / 首次进入书库时把上次的排序方式读回内存（`LibraryStore` 的默认值是最近阅读）。
    private func restoreSortOrderIfNeeded() {
        guard let stored = LibrarySortPreference.stored() else { return }
        if library.sortOrder != stored { library.sortOrder = stored }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header

                    Text(showServer && isServerConfigured ? server.settings.selectorTitle + " · " + server.settings.folderDisplay : "本机")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, contentPadding)
                    if filter != .all || selectedCollection != nil { filterChip }

                    let books = visibleBooks
                    if books.isEmpty {
                        // 先判「加载中」：服务器第一次列目录要几秒，这段时间 sourceBooks
                        // 还是空的，直接走空态会让人以为服务器书库没有书。大书库冷启动
                        // 把读盘 / 解码挪到后台（`isLoadingLibrary`）时同理：这时「空」
                        // 也不代表没有书，同样不能显示「这里还没有图书」。
                        switch LibraryShelfPlaceholder.resolve(
                            isLoadingRemoteShelf: isLoadingRemoteShelf,
                            isLoadingLibrary: library.isLoadingLibrary
                        ) {
                        case .remoteLoading:
                            LibraryLoadingShelf(message: "正在读取服务器书库…")
                                .padding(.top, 64)
                        case .localLoading:
                            LibraryLoadingShelf(message: "正在载入书库…")
                                .padding(.top, 64)
                        case .empty:
                            LibraryEmptyShelf(
                                failureMessage: showServer ? remoteFailureMessage : nil,
                                // 失败空态要能就地重试：只有一段「到设置里检查…」的文案，
                                // 用户改完设置还得靠回去再找菜单里的刷新入口。
                                onRetry: {
                                    Task { await library.refreshRemoteLibrary() }
                                }
                            )
                                .padding(.top, 64)
                        }
                    } else {
                        if showServer, case .failed(let message) = library.remoteState {
                            serverFailureBanner(message)
                        }
                        if isList {
                            bookList(books)
                        } else {
                            coverGrid(books)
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
                                // 用户刚在冲突面板上点了「用本机 / 用服务器」：
                                // 整段链路按用户准入路径跑。
                                guard let outcome = await UserSyncEntry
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
                    restoreSortOrderIfNeeded()
                    sync.retryPendingIfNeeded(books: library.accessibleBooks)
                    reloadCollections()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    sync.retryPendingIfNeeded(books: library.accessibleBooks)
                }
                .onChange(of: server.settings) { old, new in
                    // 只有「服务器身份」变化才算换了服务器 / 文件夹。缓存上限、
                    // 显示名这类字段不影响来源；把它们也当成换服务器会误清同步状态、
                    // 收藏夹筛选，甚至丢掉一条刚弹出的记录冲突提示。
                    let oldIdentity = ReaderSyncCoordinator.identity(for: old)
                    let newIdentity = ReaderSyncCoordinator.identity(for: new)
                    guard oldIdentity != newIdentity else { return }
                    // 上一台服务器的图标、待重试集合、冲突面板全部作废，避免把
                    // A 服务器的状态显示在 B 服务器的书库上。
                    sync.configurationChanged()
                    reloadCollections(clear: true)
                }
                // 设置页「立即同步」/「从服务器刷新书库」跑完整链路后，收藏夹文件
                // 可能已经在服务器上换成最新版本；书库页还活着就重读一次。
                .onReceive(NotificationCenter.default.publisher(for: LibrarySyncChange.notification)) { _ in
                    reloadCollections()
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
                    },
                    onRename: { collection, newName in
                        renameCollection(collection, to: newName)
                    },
                    onDelete: { collection in
                        deleteCollection(collection)
                    },
                    // 收藏夹文件读失败时能就地重读，不用退出书库再进来。
                    onReload: { reloadCollections() }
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
                        Label(server.settings.selectorTitle + " · " + server.settings.folderDisplay,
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
            .accessibilityLabel(showServer && isServerConfigured ? "书库，\(server.settings.selectorTitle)" : "书库，本机")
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

            // 不用 Menu 内嵌双 Picker + 自定义 Binding：在 iOS 17–26 的 UIMenu 桥接下，
            // Picker 选中回调与批量导入后的后台封面更新、@AppStorage + @Published 双写叠加时
            // 容易触发菜单重入或布局失效闪退；改为显式 Section + Button 语义完全一致且无重入。
            Menu {
                Section("显示方式") {
                    Button {
                        if isList { isList = false }
                    } label: {
                        Label("网格", systemImage: isList ? "square.grid.2x2" : "checkmark")
                    }
                    Button {
                        if !isList { isList = true }
                    } label: {
                        Label("列表", systemImage: isList ? "checkmark" : "list.bullet")
                    }
                }
                Section("排序方式") {
                    ForEach(LibraryStore.SortOrder.allCases) { order in
                        Button {
                            selectSortOrder(order)
                        } label: {
                            if library.sortOrder == order {
                                Label(order.label, systemImage: "checkmark")
                            } else {
                                Text(order.label)
                            }
                        }
                    }
                }
            } label: {
                LibraryCircleButton(systemImage: "line.3.horizontal")
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .accessibilityLabel("排序与显示方式")

            Button {
                showCollections = true
            } label: {
                LibraryCircleButton(systemImage: "ellipsis")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("藏书")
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
                // IOS-P1-06：与设置页、首页重开、Android 书库页统一走 `fullSync` ——
                // 只刷文件列表的话，阅读进度、书签、首页记录与收藏夹都不会跟着更新。
                Task { await ReaderSyncCoordinator.shared.fullSync(library: library, userInitiated: true) }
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
        .accessibilityLabel("导入与服务器刷新")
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
        // 页面级 chrome（服务器刷新失败提示）：官方玻璃面板；
        // 不自建填充色、描边、高光或投影。
        .modifier(OfficialGlassPanel(cornerRadius: 10))
        .padding(.horizontal, contentPadding)
    }

    // MARK: Import

    /// 逐个导入（失败不能中断其余文件），结束后用系统 alert 汇报失败项。
    ///
    /// 书库位置选中某台服务器时：先按原行为导入本机（失败时书不会丢），再自动
    /// 上传到 `settings.folderPath`、改成服务器书并写一条初始阅读记录；位置为
    /// 「本机」/「全部」或服务器未配置时保持纯本机导入，并把原因提示给用户。
    private func importBooks(at urls: [URL]) {
        guard !urls.isEmpty, !isImporting else { return }
        isImporting = true
        let placement = ServerImportService.placement(
            for: currentLocation,
            serverConfigured: server.settings.isConfigured
        )
        let settings = server.settings
        let password = server.password
        Task {
            var imported = 0
            var uploaded = 0
            var failures: [String] = []
            var partialNotes: [String] = []
            for url in urls {
                do {
                    let book = try await ImportService.importBook(at: url)
                    let localBook = library.upsertImported(book)
                    imported += 1
                    guard placement == .uploadToServer else { continue }
                    do {
                        let result = try await ServerImportService.upload(
                            book: localBook,
                            originalFileName: url.lastPathComponent,
                            settings: settings,
                            password: password
                        )
                        library.replaceImportedWithServerBook(
                            localBook: localBook, serverBook: result.book
                        )
                        uploaded += 1
                        if let warning = result.recordWriteFailure {
                            partialNotes.append(
                                "\(url.lastPathComponent)：已上传到服务器，但创建阅读记录失败：\(warning)"
                            )
                        }
                    } catch {
                        // 上传失败 / 同名冲突：本机书已经 upsert 进书库，原样保留。
                        failures.append(
                            "\(url.lastPathComponent)：已保留在本机书库，上传服务器失败：\(error.localizedDescription)"
                        )
                    }
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if uploaded > 0 {
                // 列一遍服务器并重建书架：确认上传的书以远端条目形态出现；
                // 同时发布本地首页快照并写服务器 home.json，另一台设备能看到。
                await library.refreshRemoteLibrary()
            }
            isImporting = false

            let unconfigured = placement == .localOnlyServerUnconfigured
            if failures.isEmpty {
                if !partialNotes.isEmpty {
                    importNotice = ImportNotice(
                        title: "已上传 \(uploaded) 本，部分阅读记录未创建",
                        message: partialNotes.joined(separator: "\n")
                    )
                    return
                }
                guard imported > 0 else { return }
                if uploaded > 0 {
                    importNotice = ImportNotice(
                        title: "已导入 \(uploaded) 本到「\(settings.displayName)」",
                        message: "已上传到 \(settings.folderDisplay)，并创建了阅读记录；另一台设备刷新书库后即可看到。"
                    )
                } else if unconfigured {
                    importNotice = ImportNotice(
                        title: "尚未配置服务器，已导入 \(imported) 本到本机书库",
                        message: "在「设置」里配置服务器后，选中服务器书库导入时才会自动上传。"
                    )
                } else if showServer && isServerConfigured {
                    importNotice = ImportNotice(
                        title: "已导入 \(imported) 本到本机书库",
                        message: "当前正在查看服务器书库，切到「本机」就能看到这些新书。"
                    )
                } else {
                    importNotice = ImportNotice(title: "已导入 \(imported) 本", message: "已加入本机书库。")
                }
                return
            }
            var message = failures + partialNotes
            if unconfigured {
                message.insert("尚未配置服务器，以上文件只导入了本机书库。", at: 0)
            }
            let title = imported > 0 ? "已导入 \(imported) 本，部分文件失败" : "导入失败"
            importNotice = ImportNotice(title: title, message: message.joined(separator: "\n"))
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
                collectionsError = "收藏夹载入失败：" + error.localizedDescription
            }
        }
    }

    private func createCollection(named name: String) {
        collectionsToken += 1
        let token = collectionsToken
        let store = collectionStore
        // 串行链：连续新建 / 加书时后一次写会基于前一次写完的文件，不会互相覆盖。
        enqueueCollectionWork {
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

    /// 重命名收藏夹。校验（空名 / 超长 / 重名）在 Store 层统一做；
    /// 失败落到 `collectionsError`，藏书 sheet 就地显示，不打断已打开的列表。
    private func renameCollection(_ collection: ShelfCollection, to newName: String) {
        collectionsToken += 1
        let token = collectionsToken
        let store = collectionStore
        enqueueCollectionWork {
            do {
                let updated = try await store.rename(collection.id, to: newName)
                guard token == collectionsToken else { return }
                collections = updated
                collectionsError = nil
            } catch {
                guard token == collectionsToken else { return }
                collectionsError = "重命名失败：" + error.localizedDescription
            }
        }
    }

    /// 删除收藏夹：只删成员列表，图书文件留在书库。删除当前选中的收藏夹时
    /// 筛选回到「全部」，避免顶栏还挂着一个已不存在的名字。
    private func deleteCollection(_ collection: ShelfCollection) {
        collectionsToken += 1
        let token = collectionsToken
        let store = collectionStore
        enqueueCollectionWork {
            do {
                let updated = try await store.delete(collection.id)
                guard token == collectionsToken else { return }
                collections = updated
                collectionsError = nil
                if let selected = selectedCollectionID,
                   selected == collection.id || !updated.contains(where: { $0.id == selected }) {
                    selectedCollectionID = nil
                    filter = .all
                }
            } catch {
                guard token == collectionsToken else { return }
                collectionsError = "删除失败：" + error.localizedDescription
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
        // 与 createCollection 共用同一条串行链：一次「加入多本」连着点，
        // 每次都 load→save 整份文件，并行时会丢掉前一次的成员。
        enqueueCollectionWork {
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

    /// 收藏夹写操作的串行链。
    ///
    /// `collectionStore` 每次求值都新建 `ShelfCollectionStore` + `SMBClient`，
    /// 两个并行的 `load → save` 会让后写的一方基于旧文件快照，静默丢掉前一次的
    /// 成员；并发整文件写还可能留下截断内容。串行的代价是连续点多本时总耗时变长，
    /// 这是拿数据正确性的必要代价。
    private func enqueueCollectionWork(_ operation: @escaping () async -> Void) {
        let previous = collectionWork
        collectionWork = Task { @MainActor in
            _ = await previous?.value
            await operation()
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
        // 筛选胶囊是 chrome：官方玻璃胶囊（静态展示，只有内部 × 可点，不挂 interactive）。
        .modifier(OfficialGlassCapsule())
        .padding(.horizontal, contentPadding)
    }

    // MARK: Grid

    private func coverGrid(_ books: [Book]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: BooksTheme.Metric.gridSpacing) {
            ForEach(books) { book in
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

    /// 服务器书库还在读目录：这时「空」不代表没有书，不能显示「这里还没有图书」。
    private var isLoadingRemoteShelf: Bool {
        guard showServer, isServerConfigured else { return false }
        if case .loading = library.remoteState { return true }
        return false
    }

    /// 服务器载入失败时要让人看到原因，而不是只显示「这里还没有图书」。
    /// 只在整个书库为空时生效：分组筛选（如 PDF）为空是正常情况，不该报服务器错误。
    private var remoteFailureMessage: String? {
        guard sourceBooks.isEmpty else { return nil }
        if case .failed(let message) = library.remoteState { return message }
        return nil
    }

    // MARK: List

    private func bookList(_ books: [Book]) -> some View {
        let lastID = books.last?.id
        return LazyVStack(spacing: 0) {
            ForEach(books) { book in
                LibraryListRow(
                    book: book,
                    collections: collections,
                    collectionKey: collectionKey(for: book),
                    onToggleCollection: { collection in
                        toggleMembership(collection, book: book)
                    }
                )
                if book.id != lastID {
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
            // 顶部圆钮 = 页面 chrome：官方玻璃圆钮（iOS 26 系统 Liquid Glass，旧系统 system material）。
            .modifier(OfficialGlassCircle())
            // 整块玻璃圆可点：Menu / Picker / Button 都靠 label 自己的 contentShape 定命中区。
            .glassHitArea(.circle)
    }
}

// MARK: - 缓存内容变化信号 + 角标

/// 「缓存内容变了」的信号：**下载成功、清除缓存、改缓存上限**后发一次。
///
/// 「尚未下载」角标是 cell 内的 `@State` 探测结果，`.task(id:)` 只认书 id 与
/// scenePhase；下载完成 / 缓存被清都不会改变这两个值，于是角标一直挂着或再也不回来。
/// `BookCache` 在 Services 层没有 revision，这里用一个通知补上这个信号
/// （只发通知、不持有可变态，避免跨文件共享可变全局状态）。
enum LibraryCacheChange {
    static let notification = Notification.Name("bookself.cacheContentChanged")

    /// 只在真正改动缓存内容的入口调用：详情页下载成功、设置页清除缓存 / 改缓存上限。
    static func post() {
        NotificationCenter.default.post(name: notification, object: nil)
    }
}

private struct CloudAvailabilityIcon: View {
    let book: Book
    @Environment(\.scenePhase) private var scenePhase
    @State private var needsDownload = false
    /// 缓存变化次数：其它页面（详情页下载、设置页清缓存）改动缓存后，角标要立刻重查。
    @State private var cacheRevision = 0

    var body: some View {
        Group {
            if book.originResolved == .server && needsDownload {
                Image(systemName: "icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("尚未下载到本机")
            }
        }
        .task(id: "\(book.id)-\(scenePhase)-\(cacheRevision)") {
            guard book.originResolved == .server else { return }
            // touch: false —— 列表渲染只是探针，不能把这本书在 LRU 里「刷热」，
            // 否则滚动一遍书库就会把别的书的缓存挤掉。
            needsDownload = await BookFileLocator.cachedFileURL(for: book, touch: false) == nil
        }
        .onReceive(NotificationCenter.default.publisher(for: LibraryCacheChange.notification)) { _ in
            cacheRevision += 1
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
                BookCover(book: book, maxPixel: 384)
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
            // 用户点了卡片上的「同步阅读记录」：按用户准入路径跑（饱和时不能回
            // 「自动同步已暂停」）。
            guard let outcome = await UserSyncEntry.syncNow(book: book) else { return }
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
    @ObservedObject private var server = ServerSettingsStore.shared
    @ObservedObject private var sync = ReaderSyncCoordinator.shared

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink(value: book) {
                HStack(spacing: 14) {
                    BookCover(book: book, maxPixel: 192)
                        .frame(width: 52, height: 78)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.title)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(Book.displayAuthor(
                            author: book.author,
                            sourceName: server.sourceDisplayName(for: book)
                        ))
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
            // 列表行同样：用户点按，按用户准入路径跑。
            guard let outcome = await UserSyncEntry.syncNow(book: book) else { return }
            RecordSyncUI.applySynced(outcome, book: book, library: library)
        }
    }
}

// MARK: - Empty / loading state

/// 空书架时该显示哪一种占位。
///
/// 两种「空」都不是真的没有书：服务器第一次列目录要几秒（`remoteState == .loading`），
/// 大书库冷启动把读盘 / 解码挪到后台（`isLoadingLibrary`）。任一成立都必须只显示进度，
/// 不能显示「这里还没有图书」——否则超大书库会先闪一下空态。
///
/// 抽成纯判定（视图只负责画）是为了让「哪个占位优先」可以被单测直接覆盖。
enum LibraryShelfPlaceholder: Equatable {
    /// 服务器书库正在列目录。
    case remoteLoading
    /// 本机书库冷启动后台解码中（`LibraryStore.isLoadingLibrary`）。
    case localLoading
    /// 真的没有书（或筛选后为空）。
    case empty

    /// 判定顺序：服务器列目录 > 本机后台解码 > 真空态。
    /// 服务器路径也读 `library.books`（`serverBooks(for:)` 是它的派生），本机还没加载完时
    /// 两条同时成立，先说是「服务器还在读」更贴近用户此刻看到的东西。
    static func resolve(
        isLoadingRemoteShelf: Bool,
        isLoadingLibrary: Bool
    ) -> LibraryShelfPlaceholder {
        if isLoadingRemoteShelf { return .remoteLoading }
        if isLoadingLibrary { return .localLoading }
        return .empty
    }
}

/// 书库正在载入时的占位：只显示进度，不宣称「这里还没有图书」。
private struct LibraryLoadingShelf: View {
    /// 来源文案：服务器列目录 / 本机大书库后台解码。
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(message)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
    }
}

private struct LibraryEmptyShelf: View {
    var failureMessage: String? = nil
    /// 服务器载入失败时的就地重试入口（nil 时不显示按钮）。
    var onRetry: (() -> Void)? = nil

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
                Text("到「设置」检查服务器与图书文件夹，然后重试。")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                if let onRetry {
                    Button(action: onRetry) {
                        Text("重新载入")
                            .font(.system(size: 15, weight: .semibold))
                            // 强调色（橙）偏亮，玻璃底上不再用同色文字；
                            // `.primary` 随系统明暗切换，保证可读。
                            .foregroundStyle(.primary)
                            .frame(minWidth: 120, minHeight: 44)
                            // 主行动钮走官方「强调色 tint 玻璃胶囊」，不画实心色块。
                            .modifier(OfficialGlassTintedCapsule(tint: BooksTheme.accent))
                            // 命中区 = 整块胶囊：空书库的「重新载入」以前也只有文字能点。
                            .glassHitArea(.capsule)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            } else {
                Text("点右上角 ⋯ 打开「藏书」选择其他分组，或者点「+」导入新的图书。")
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
    let onRename: (ShelfCollection, String) -> Void
    let onDelete: (ShelfCollection) -> Void
    /// 收藏夹载入失败时的重读入口（父视图的 `reloadCollections`）。
    var onReload: (() -> Void)? = nil

    @State private var showCreate = false
    @State private var newName = ""
    /// 待改名的收藏夹（非 nil 即弹出重命名 alert，TextField 预填当前名字）。
    @State private var renameTarget: ShelfCollection?
    @State private var renameName = ""
    /// 待删除的收藏夹（非 nil 即弹出确认 alert）。
    @State private var deleteTarget: ShelfCollection?

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )
    }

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
                        LibraryCollectionRow(
                            name: collection.name,
                            count: memberCount(collection),
                            onSelect: {
                                onSelectCollection(collection)
                                dismiss()
                            },
                            onRename: { beginRename(collection) },
                            onDelete: { deleteTarget = collection }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteTarget = collection
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                beginRename(collection)
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                        .contextMenu {
                            Button { beginRename(collection) } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button(role: .destructive) { deleteTarget = collection } label: {
                                Label("删除收藏夹", systemImage: "trash")
                            }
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
                        VStack(alignment: .leading, spacing: 6) {
                            Text(collectionsError)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let onReload {
                                Button("重新读取") { onReload() }
                                    .font(.footnote)
                                    .buttonStyle(.borderless)
                            }
                        }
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
        .alert("重命名收藏夹", isPresented: renamePresented, presenting: renameTarget) { target in
            TextField("收藏夹名称", text: $renameName)
            Button("重命名") {
                onRename(target, renameName)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("名称需为 1 至 80 个字符，且不能与其它收藏夹重名。")
        }
        .alert("删除收藏夹？", isPresented: deletePresented, presenting: deleteTarget) { target in
            Button("删除", role: .destructive) {
                onDelete(target)
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("「\(target.name)」里的书不会从书库删除。")
        }
    }

    /// 打开重命名 alert 并预填旧名。
    private func beginRename(_ collection: ShelfCollection) {
        renameName = collection.name
        renameTarget = collection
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
                        // 关sheet的圆钮也是 chrome：官方玻璃圆钮，保持 32pt 热区不变。
                        .modifier(OfficialGlassCircle())
                        // 32pt 圆里只有 13pt 的 × 是字形区，补上整圆命中区。
                        .glassHitArea(.circle)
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

/// 收藏夹专用行：左侧点进筛选，右侧「…」菜单提供重命名 / 删除，
/// 同时挂了 swipeActions 与 contextMenu，习惯任意手势的用户都能找到。
private struct LibraryCollectionRow: View {
    let name: String
    let count: Int
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 14) {
                    Image(systemName: "folder")
                        .font(.system(size: 18))
                        .frame(width: 26, alignment: .leading)
                    Text(name)
                        .font(.system(size: 17))
                        .lineLimit(1)
                        .truncationMode(.tail)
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

            Menu {
                Button { onRename() } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button(role: .destructive) { onDelete() } label: {
                    Label("删除收藏夹", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("管理收藏夹「\(name)」")
        }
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
