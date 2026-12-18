import SwiftUI

/// 详情页的提示弹窗：书已不在书库（写状态会静默失效）、远端文件未下载、或下载失败。
private struct DetailNotice: Identifiable {
    enum Kind { case missing, notCached, serverUnconfigured, downloadFailed, foreignServer }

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
    @ObservedObject private var serverSettings = ServerSettingsStore.shared

    @State private var showReader = false
    @State private var notice: DetailNotice?
    @State private var isPreparing = false
    @State private var isDownloading = false
    /// 打开服务器 PDF 时自动下载失败过的书：再次打开只提示，不自动重试。
    /// 用户仍可点「下载到本机」/ 失败弹窗里的「重试」显式重来。
    @State private var autoDownloadFailedBookID: UUID?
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

    /// 这本书所属 profile 的服务端身份。无身份的 legacy 书不参与跨 profile 判断。
    private var bookServerIdentity: String? {
        guard let identity = current.remoteShelfIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identity.isEmpty else { return nil }
        return identity
    }

    private var activeServerIdentity: String {
        ReaderSyncCoordinator.identity(for: ServerSettingsStore.shared.settings)
    }

    /// 书属于另一台 profile：详情页的「打开 / 下载」都不能用当前服务器的缓存与连接。
    private var belongsToOtherServer: Bool {
        guard let bookServerIdentity else { return false }
        return bookServerIdentity != activeServerIdentity
    }

    private var bookServerProfile: ServerSettings? {
        guard let bookServerIdentity else { return nil }
        return ServerSettingsStore.shared.profiles.first {
            ReaderSyncCoordinator.identity(for: $0) == bookServerIdentity
        }
    }

    private var bookServerName: String {
        bookServerProfile?.displayName ?? "原服务器"
    }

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
                        Text(Book.displayAuthor(
                            author: current.author,
                            sourceName: serverSettings.sourceDisplayName(for: current)
                        ))
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 28)

                    actionButton

                    if showsDownloadButton {
                        downloadButton
                    }

                    if showsFinishPrompt {
                        finishPromptButton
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
            // PDF 走独立的 PDFKit 阅读器（单页 / 连续、文本高亮 / 手划）；
            // EPUB 继续走原来的文本重排 ReaderView。
            if current.format == .pdf {
                PDFReaderView(book: current)
                    .environmentObject(library)
            } else {
                ReaderView(book: current)
                    .environmentObject(library)
            }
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
                    primaryButton: .cancel(Text("取消")),
                    secondaryButton: .default(Text("重试")) {
                        startDownload()
                    }
                )
            case .foreignServer:
                return Alert(
                    title: Text("这本书属于另一台服务器"),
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
            circleButton("chevron.left", label: "返回书库") { dismiss() }
            Spacer()
            circleButton(isFinishedResolved ? "checkmark.circle.fill" : "checkmark.circle",
                         label: isFinishedResolved ? "标记为未读" : "标记已读完",
                         tint: isFinishedResolved ? BooksTheme.accent : .primary) {
                toggleFinished()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func circleButton(_ symbol: String,
                              label: String,
                              tint: Color = .primary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                // 着色必须写在 Image 上：以前外层再 .foregroundStyle(accent) 会被这里的
                // .primary 覆盖，已读完的勾选永远不变色。
                .foregroundStyle(tint)
                .frame(width: BooksTheme.Metric.headerCircle, height: BooksTheme.Metric.headerCircle)
                .modifier(OfficialGlassCircle())
                // 命中区 = 整块玻璃圆；只靠 Image 时只有符号本身能点。
                .glassHitArea(.circle)
        }
        .buttonStyle(.plain)
        // 纯图标按钮：VoiceOver 只会读符号名，必须显式给出语义。
        .accessibilityLabel(label)
    }

    // MARK: Action

    private var actionButton: some View {
        Button {
            openBook()
        } label: {
            Text(actionTitle)
                .font(.system(size: 17, weight: .semibold))
                // 强调色（橙）偏亮，浅色模式白字对比度不足；`.primary` 随系统明暗切换。
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .modifier(OfficialGlassTintedCapsule(tint: BooksTheme.accent))
                // 命中区 = 整块玻璃胶囊。以前缺这一行：label 只有 Text，
                // 命中测试只落在「继续阅读」四个字的字形框上，胶囊其余部分全是死区。
                .glassHitArea(.capsule)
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
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .modifier(OfficialGlassCapsule(interactive: true))
            .glassHitArea(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(isDownloading)
    }

    /// 读到尾声（>85%）但还没标记完成时的入口：只差最后一步，替用户收尾。
    private var showsFinishPrompt: Bool {
        !isFinishedResolved && current.progress > 0.85
    }

    /// IOS-P1-07：与首页分区同口径的「已读完」判断。
    /// 原始 `current.isFinished` 只在用户显式点过标记时为真，读到 100% 的书仍是 false，
    /// 顶部按钮会显示成「标记已读完」、操作按钮显示成「继续阅读」。
    private var isFinishedResolved: Bool {
        HomeShelfSections.normalizedFinished(
            isFinished: current.isFinished,
            progress: current.progress,
            pageCount: current.pageCount,
            lastOpened: current.lastOpened
        )
    }

    /// 与「下载到本机」同节奏的官方玻璃胶囊；勾选图标用强调色点题，
    /// 文字仍用 `.primary`（强调色偏亮，浅色模式下不适合正文）。
    private var finishPromptButton: some View {
        VStack(spacing: 8) {
            Text("已经读到这里，标记为已读完？")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                // 标题只作视觉提示；VoiceOver 的语义放在按钮自身的 label/hint。
                .accessibilityHidden(true)

            Button {
                toggleFinished()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(BooksTheme.accent)
                    Text("标记为已读完")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .modifier(OfficialGlassCapsule(interactive: true))
                .glassHitArea(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("标记为已读完")
            .accessibilityHint("已经读到这里，标记后进度记为 100%，书库显示「已读完」")
        }
        .padding(.top, 2)
    }

    private var actionTitle: String {
        if isDownloading { return "正在下载…" }
        if isFinishedResolved { return "重新阅读" }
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
        // 多 profile：A 服务器的书不能拿当前 B 的缓存/连接打开，先要求切回 A。
        if belongsToOtherServer {
            showForeignServerNotice()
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
                return
            }
            // C：用户真正「打开」的服务器 PDF 先整本下载到缓存，成功后本地渲染首页
            // 作封面并写回 coverName，再进入阅读页。EPUB 有 SMB range 抽封面，
            // 保持原有「先下载再阅读」提示；失败过的 PDF 不再自动重试。
            let settings = ServerSettingsStore.shared.settings
            if ServerPDFOpenPolicy.autoDownloadsOnOpen(
                format: snapshot.format,
                isConfigured: settings.isConfigured,
                previouslyFailed: autoDownloadFailedBookID == snapshot.id
            ) {
                let downloaded = await download(snapshot, openAfter: true)
                if !downloaded { autoDownloadFailedBookID = snapshot.id }
                return
            }
            notice = DetailNotice(
                kind: .notCached,
                message: "《\(snapshot.title)》还没有下载到本机。点「下载到本机」保存离线副本，之后就能离线阅读；阅读记录仍然写在服务器上，多台设备共享。"
            )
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

    private func showForeignServerNotice() {
        let message: String
        if bookServerProfile == nil {
            message = "《\(current.title)》记录的服务器配置已被删除。为避免把它的正文/阅读记录写到当前服务器，已阻止打开和下载；原服务器上的文件与记录没有被改动。"
        } else {
            message = "《\(current.title)》属于「\(bookServerName)」，当前书库连接的是另一台服务器。为避免拿错缓存、把阅读记录写到错误的服务器，请先在「设置」里切换到「\(bookServerName)」再打开或下载；阅读记录仍会按书所属的服务器身份校验。"
        }
        notice = DetailNotice(kind: .foreignServer, message: message)
    }

    // MARK: Cache / download

    private func refreshCacheState() async {
        guard current.originResolved == .server else { return }
        guard !isDownloading else { return }
        if belongsToOtherServer {
            isCached = false
            didCheckCache = true
            return
        }
        let cached = await BookFileLocator.cachedFileURL(for: current)
        isCached = cached != nil
        didCheckCache = true
    }

    /// 用户点「下载到本机」：只下载，不进阅读页。
    private func startDownload() {
        guard !isDownloading else { return }
        let snapshot = current
        Task { @MainActor in
            _ = await download(snapshot, openAfter: false)
        }
    }

    /// 整本下载到 `BookCache`，成功后用本地缓存文件重提封面并写回 `coverName`
    /// （PDF 用 PDFKit 渲染首页；失败保持 nil，界面继续显示 PDF 占位）。
    /// `openAfter == true` 表示由用户点「阅读」触发：成功后直接进阅读页。
    /// 返回是否成功；失败弹「下载失败」可重试，且同一本书不会自动再次尝试。
    @discardableResult
    private func download(_ snapshot: Book, openAfter: Bool) async -> Bool {
        guard !isDownloading else { return false }
        guard !belongsToOtherServer else {
            showForeignServerNotice()
            return false
        }
        guard let remotePath = snapshot.remotePath, !remotePath.isEmpty else {
            notice = DetailNotice(kind: .downloadFailed, message: "这本书缺少服务器路径，无法下载。")
            return false
        }
        let settings = ServerSettingsStore.shared.settings
        guard settings.isConfigured else {
            notice = DetailNotice(
                kind: .serverUnconfigured,
                message: "「下载到本机」需要连接服务器。先在「设置」里配置服务器，再把这本书存到本机。"
            )
            return false
        }

        isDownloading = true
        defer {
            isDownloading = false
            didCheckCache = true
        }
        do {
            // IOS-P1-03：用户点「下载到本机」是显式操作。建连 + 下载整段包进用户主动
            // 作用域，饱和态下不会被熔断器当成后台同步拒绝（口令/回写重试同理）。
            let download = await SMBClient.withUserInitiated { () async -> Result<URL, Error> in
                do {
                    try await SMBClient.shared.connect(settings, password: ServerSettingsStore.shared.password)
                    let entry = RemoteEntry(
                        path: remotePath,
                        name: (remotePath as NSString).lastPathComponent,
                        isDirectory: false,
                        size: snapshot.remoteSize ?? 0,
                        modified: nil
                    )
                    return .success(try await RemoteLibrary(folderPath: settings.folderPath).download(entry))
                } catch {
                    return .failure(error)
                }
            }
            // `withUserInitiated` 不是 rethrows（SMBClient 的方法签名本线不动），
            // 所以用 Result 把错误带出作用域，这里再抛进外层 catch 统一处理。
            let url = try download.get()
            let coverName = await CoverStore.makeCover(
                fromFileAt: url, bookID: snapshot.id, format: snapshot.format
            )
            var updated = library.books.first(where: { $0.id == snapshot.id }) ?? snapshot
            if let writeBack = ServerPDFOpenPolicy.coverNameToWriteBack(
                extracted: coverName, existing: updated.coverName
            ) {
                updated.coverName = writeBack
                library.update(updated)
            }
            isCached = true
            // 缓存内容变了：书库封面上的「尚未下载」角标要立刻消失（返回书库时不等重启）。
            LibraryCacheChange.post()
            if openAfter { presentReader() }
            return true
        } catch {
            isCached = false
            notice = DetailNotice(kind: .downloadFailed, message: error.localizedDescription)
            return false
        }
    }

    // MARK: Metadata

    private var metaCard: some View {
        VStack(spacing: 0) {
            metaRow("格式", current.format == .epub ? "EPUB" : "PDF")
            Divider().padding(.leading, 16)
            metaRow("文件大小", fileSizeText)
            Divider().padding(.leading, 16)
            metaRow("位置", locationText)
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

    /// 「文件大小」：本机书读磁盘上的真实文件；服务器书用同步元数据里的
    /// `remoteSize`；两处都拿不到时显示「—」，绝不猜一个看起来合理的数字。
    private var fileSizeText: String {
        BookFileSizeFormatter.string(bytes: resolvedFileSizeBytes)
    }

    private var resolvedFileSizeBytes: Int? {
        if current.originResolved == .local,
           let url = BookFileLocator.localFileURL(for: current),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            return size.intValue
        }
        return current.remoteSize.map { Int($0) }
    }

    /// 「位置」：本机书显示「本机」；服务器书按 `remoteShelfIdentity`
    /// 找回配置里的友好名（如「家庭服务器」），匹配不到回退「服务器」。
    private var locationText: String {
        BookLocationFormatter.string(
            origin: current.originResolved,
            shelfIdentity: current.remoteShelfIdentity,
            servers: serverSettings.profiles.map {
                BookLocationFormatter.ServerEntry(
                    identity: ReaderSyncCoordinator.identity(for: $0),
                    displayName: $0.displayName
                )
            }
        )
    }
}

#Preview {
    NavigationStack {
        BookDetailView(book: Book.samples[0])
            .environmentObject(LibraryStore.preview)
    }
}
