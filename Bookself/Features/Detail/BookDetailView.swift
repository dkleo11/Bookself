import SwiftUI

/// 详情页的提示弹窗：书已不在书库（写状态会静默失效）、远端文件未下载、或下载失败。
private struct DetailNotice: Identifiable {
    enum Kind { case missing, notCached, serverUnconfigured, downloadFailed }

    let id = UUID()
    let kind: Kind
    let message: String
}

/// Book detail page. Apple Books shows the cover over a cover-tinted gradient,
/// a bold centred title, a filled reading button, blurb and metadata card.
struct BookDetailView: View {
    let book: Book

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var library: LibraryStore

    @State private var showReader = false
    @State private var notice: DetailNotice?
    @State private var isPreparing = false
    @State private var isDownloading = false
    /// 服务器书在本机的离线副本状态；本机书不参与（永远是 .missing，但界面不看它）。
    @State private var isCached = false
    @State private var didCheckCache = false

    private var current: Book {
        library.books.first(where: { $0.id == book.id }) ?? book
    }

    private var padding: CGFloat { BooksTheme.Metric.padding(horizontalSizeClass) }

    private var coverWidth: CGFloat {
        horizontalSizeClass == .regular ? 232 : 196
    }

    private var tint: Color { BooksTheme.cardTint(for: current) }

    private var isServerBook: Bool { current.originResolved == .server }

    /// 「下载到本机」只对服务器书且未缓存时出现（本机书本来就在磁盘上）。
    private var showsDownloadButton: Bool {
        isServerBook && didCheckCache && !isCached
    }

    var body: some View {
        ZStack(alignment: .top) {
            background

            ScrollView {
                VStack(spacing: 16) {
                    BookCover(book: current)
                        .frame(width: coverWidth, height: coverWidth * 1.5)
                        .padding(.top, 96)

                    VStack(spacing: 7) {
                        Text(current.title)
                            .font(.system(size: 26, weight: .bold))
                            .multilineTextAlignment(.center)
                        Text(current.author.isEmpty ? "未知作者" : current.author)
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 28)

                    actionButton

                    if showsDownloadButton {
                        downloadButton
                    }

                    if !current.blurb.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("简介")
                                .font(.system(size: 20, weight: .bold))
                            Text(current.blurb)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .lineSpacing(4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                    }

                    metaCard
                }
                .padding(.horizontal, padding)
                .padding(.bottom, 120)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            topBar
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .fullScreenCover(isPresented: $showReader) {
            ReaderView(book: current)
                .environmentObject(library)
        }
        .task(id: current.id) {
            await refreshCacheState()
        }
        .alert(item: $notice) { notice in
            switch notice.kind {
            case .missing:
                return Alert(
                    title: Text("这本书已不在书库中"),
                    message: Text(notice.message),
                    dismissButton: .default(Text("返回书库")) { dismiss() }
                )
            case .notCached:
                return Alert(
                    title: Text("尚未下载到本机"),
                    message: Text(notice.message),
                    primaryButton: .cancel(Text("取消")),
                    secondaryButton: .default(Text("下载到本机")) {
                        startDownload()
                    }
                )
            case .serverUnconfigured:
                return Alert(
                    title: Text("服务器未配置"),
                    message: Text(notice.message),
                    dismissButton: .default(Text("好"))
                )
            case .downloadFailed:
                return Alert(
                    title: Text("下载失败"),
                    message: Text(notice.message),
                    dismissButton: .default(Text("好"))
                )
            }
        }
    }

    // MARK: Background

    private var background: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            LinearGradient(
                colors: [tint.opacity(colorScheme == .dark ? 0.50 : 0.32),
                         Color(uiColor: .systemBackground).opacity(0)],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.42)
            )
            .ignoresSafeArea()
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack {
            circleButton("chevron.left") { dismiss() }
            Spacer()
            circleButton(current.isFinished ? "checkmark.circle.fill" : "checkmark.circle",
                         tint: current.isFinished ? BooksTheme.accent : .primary) {
                toggleFinished()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func circleButton(_ symbol: String,
                              tint: Color = .primary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                // 着色必须写在 Image 上：以前外层再 .foregroundStyle(accent) 会被这里的
                // .primary 覆盖，已读完的勾选永远不变色。
                .foregroundStyle(tint)
                .frame(width: BooksTheme.Metric.headerCircle, height: BooksTheme.Metric.headerCircle)
                .background(BooksTheme.circleButtonFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Action

    private var actionButton: some View {
        Button {
            openBook()
        } label: {
            Text(actionTitle)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(BooksTheme.accent, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isPreparing || isDownloading)
        .padding(.top, 8)
    }

    /// 服务器书未缓存时的离线副本入口；下载中显示进度并禁用。
    private var downloadButton: some View {
        Button {
            startDownload()
        } label: {
            HStack(spacing: 8) {
                if isDownloading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(BooksTheme.accent)
                    Text("正在下载…")
                } else {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 16, weight: .semibold))
                    Text("下载到本机")
                }
            }
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(BooksTheme.accent)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(BooksTheme.accent.opacity(0.08), in: Capsule())
            .overlay {
                Capsule().strokeBorder(BooksTheme.accent.opacity(0.7), lineWidth: 1)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDownloading)
    }

    private var actionTitle: String {
        if current.isFinished { return "重新阅读" }
        return current.progress > 0 ? "继续阅读" : "阅读"
    }

    // MARK: Open / state actions

    /// 打开与「标记已读完」都以「书还在书库里」为前提：`LibraryStore` 的两个写方法
    /// 都是 `guard let idx = … else { return }`，书被服务器刷新掉之后按钮会静默失效。
    private func openBook() {
        guard let snapshot = library.books.first(where: { $0.id == book.id }) else {
            showMissingNotice()
            return
        }
        // 本机书（含从「文件」导入、以及没有文件的历史样书）直接进阅读页：
        // 以前这里一律要求 remotePath + 缓存，本机导入的书会被误报「尚未下载到本机」。
        guard snapshot.originResolved == .server else {
            presentReader()
            return
        }
        guard !isPreparing else { return }
        isPreparing = true
        Task { @MainActor in
            let cached = await BookFileLocator.cachedFileURL(for: snapshot)
            isPreparing = false
            isCached = cached != nil
            didCheckCache = true
            if cached != nil {
                presentReader()
            } else {
                notice = DetailNotice(
                    kind: .notCached,
                    message: "《\(snapshot.title)》还没有下载到本机。点「下载到本机」保存离线副本，之后就能离线阅读；阅读记录仍然写在服务器上，多台设备共享。"
                )
            }
        }
    }

    private func presentReader() {
        guard library.books.contains(where: { $0.id == book.id }) else {
            showMissingNotice()
            return
        }
        library.markOpened(current)
        showReader = true
    }

    private func toggleFinished() {
        guard library.books.contains(where: { $0.id == book.id }) else {
            showMissingNotice()
            return
        }
        library.toggleFinished(current)
    }

    private func showMissingNotice() {
        notice = DetailNotice(
            kind: .missing,
            message: "服务器刷新或删除后，这本书已不在书库中，继续操作不会写入任何阅读进度。"
        )
    }

    // MARK: Cache / download

    private func refreshCacheState() async {
        guard current.originResolved == .server else { return }
        guard !isDownloading else { return }
        let cached = await BookFileLocator.cachedFileURL(for: current)
        isCached = cached != nil
        didCheckCache = true
    }

    /// 从服务器下载离线副本。来源保持 server、记录仍写服务器；
    /// 成功后顺手用缓存文件补一张真实封面。
    private func startDownload() {
        guard !isDownloading else { return }
        let snapshot = current
        guard let remotePath = snapshot.remotePath, !remotePath.isEmpty else { return }
        let settings = ServerSettingsStore.shared.settings
        guard settings.isConfigured else {
            notice = DetailNotice(
                kind: .serverUnconfigured,
                message: "「下载到本机」需要连接服务器。先在「设置」里配置服务器，再把这本书存到本机。"
            )
            return
        }

        isDownloading = true
        Task { @MainActor in
            defer { isDownloading = false }
            do {
                try await SMBClient.shared.connect(settings, password: ServerSettingsStore.shared.password)
                let entry = RemoteEntry(
                    path: remotePath,
                    name: (remotePath as NSString).lastPathComponent,
                    isDirectory: false,
                    size: snapshot.remoteSize ?? 0,
                    modified: nil
                )
                let url = try await RemoteLibrary(folderPath: settings.folderPath).download(entry)
                let coverName = await CoverStore.makeCover(
                    fromFileAt: url, bookID: snapshot.id, format: snapshot.format
                )
                var updated = library.books.first(where: { $0.id == snapshot.id }) ?? snapshot
                if let coverName, updated.coverName != coverName {
                    updated.coverName = coverName
                    library.update(updated)
                }
                isCached = true
                didCheckCache = true
            } catch {
                isCached = false
                didCheckCache = true
                notice = DetailNotice(kind: .downloadFailed, message: error.localizedDescription)
            }
        }
    }

    // MARK: Metadata

    private var metaCard: some View {
        VStack(spacing: 0) {
            metaRow("格式", current.format == .epub ? "EPUB" : "PDF")
            Divider().padding(.leading, 16)
            metaRow("进度", current.progressText)
            Divider().padding(.leading, 16)
            metaRow("加入日期", current.dateAdded.formatted(date: .abbreviated, time: .omitted))
        }
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 6)
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 15))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

#Preview {
    NavigationStack {
        BookDetailView(book: Book.samples[0])
            .environmentObject(LibraryStore.preview)
    }
}
