import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// App 界面外观。只切换整个 App 的界面配色；阅读页书页的深浅色由
/// `bookself.reader.appearance` 单独控制，两者互不影响。
private enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// Settings: home server + books folder on the server + local cache limits.
struct SettingsView: View {
    @ObservedObject private var store = ServerSettingsStore.shared
    @ObservedObject private var readingPlan = ReadingPlan.shared
    /// 全量同步状态：设置页两个入口（立即同步 / 从服务器刷新书库）共用它。
    @ObservedObject private var sync = ReaderSyncCoordinator.shared
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 整个 App 界面的外观，和阅读页的 `bookself.reader.appearance` 是两个独立的 key。
    @AppStorage("bookself.appearanceMode") private var appearanceMode = "system"

    @State private var isTesting = false
    @State private var isSyncingReadingTime = false
    @State private var readingTimeStatus: String?
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var folderNavigation: [FolderRoute] = []
    @State private var usage: BookCache.Usage?
    @State private var showClearConfirm = false
    /// 文件夹相关操作（浏览 / 选择后建记录目录）的反馈就地显示在「图书文件夹」这一节，
    /// 不再写到上面「家庭服务器」节的 statusText 里（按钮在下面按，提示却在上面）。
    @State private var folderMessage: String?
    @State private var folderMessageIsError = false
    /// 目标 Stepper 的同步防抖任务：连续点只发最后一次。
    @State private var planSyncDebounce: Task<Void, Never>?

    var body: some View {
        NavigationStack(path: $folderNavigation) {
            Form {
                appearanceSection
                iconSection
                serverSection
                folderSection
                syncSection
                readingPlanSection
                readerFontSection
                cacheSection
                UpdateSettingsSection()
                aboutSection
            }
            .formStyle(.grouped)
            .contentMargins(.bottom, 96, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .toolbar(.visible, for: .navigationBar)
            .onAppear {
                readingPlan.refreshForToday()
                Task { usage = await BookCache.shared.usage() }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderLevelView(path: route.path) { picked in
                    guard !folderNavigation.isEmpty else { return }
                    folderNavigation.removeAll()
                    selectFolder(picked)
                }
            }
        }
    }

    // MARK: Appearance

    private var appearanceSection: some View {
        Section {
            Picker("外观", selection: $appearanceMode) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.title).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("外观")
        } footer: {
            Text("只影响 App 界面，不影响阅读页的书页配色。")
        }
    }

    // MARK: App icon

    /// 系统图标切换：随包预置的六款（棕色主图标 + 五款备选）。
    private var iconSection: some View {
        Section {
            AppIconPickerView()
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
        } header: {
            Text("应用图标")
        } footer: {
            Text("棕色是默认图标，另有五款可选；在系统主屏幕上立即更换，重启后保留。")
        }
    }

    // MARK: Server

    private var serverSection: some View {
        Section {
            if store.profiles.isEmpty {
                Text("还没有服务器配置")
                    .foregroundStyle(.secondary)
            } else {
                Picker("当前服务器", selection: activeProfileBinding) {
                    ForEach(store.profiles) { profile in
                        Text(profile.displayName).tag(profile.id)
                    }
                }
                LabeledContent("地址") {
                    Text(store.settings.endpointSummary)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            NavigationLink {
                ServerProfilesView()
            } label: {
                // 图标固定用 DesignSystem 的黄色 token；Form / NavigationLink 默认会继承
                // 全局 tint（RootView 里是 .primary），导致这个服务器图标有时黑有时黄。
                Label {
                    Text(store.profiles.isEmpty ? "添加服务器…" : "管理服务器…")
                } icon: {
                    Image(systemName: "server.rack")
                        .foregroundStyle(BooksTheme.accent)
                }
            }
            if store.settings.isConfigured {
                Button {
                    testConnection()
                } label: {
                    HStack(spacing: 8) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "network")
                                .foregroundStyle(BooksTheme.accent)
                        }
                        Text(isTesting ? "正在连接…" : "测试连接")
                            .font(.body.weight(.medium))
                        Spacer()
                        if !isTesting {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .disabled(isTesting)
            }
            if let statusText {
                Text(statusText)
                    .font(.footnote)
                    .foregroundStyle(statusIsError ? .red : .secondary)
            }
        } header: {
            Text("服务器")
        } footer: {
            Text("可以保存多台 SMB 服务器，切换后首页与书库跟随所选服务器的书库；用户名和密码在「管理服务器」的详情页里维护。")
        }
    }

    private var activeProfileBinding: Binding<String> {
        Binding(
            get: { store.activeProfileID },
            set: { id in
                store.activate(id)
                ReaderSyncCoordinator.shared.configurationChanged()
                library.activeServerChanged()
                // IOS-P1-05：缓存上限是每台服务器自己的设置，切服务器后必须立刻重新
                // 应用，否则新服务器沿用上一台的额度（可能远超/远低于用户选择）。
                Task { await BookCache.shared.setLimit(store.settings.cacheLimitBytes) }
                Task { await library.refreshRemoteLibrary() }
            }
        )
    }

    // MARK: Folder

    private var folderSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前位置").font(.body)
                    Text(store.settings.folderDisplay)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("浏览…") {
                    guard store.settings.isConfigured else {
                        folderMessage = "请先填写服务器地址、共享名称和用户名"
                        folderMessageIsError = true
                        return
                    }
                    folderMessage = nil
                    folderNavigation.append(FolderRoute(path: store.settings.folderPath))
                }
                .buttonStyle(.borderless)
            }
            if let folderMessage {
                Text(folderMessage)
                    .font(.footnote)
                    .foregroundStyle(folderMessageIsError ? .red : .secondary)
            }
            if store.settings.isConfigured == false {
                Text("填写服务器信息后可在共享里选择存放图书的文件夹。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    runFullSync()
                } label: {
                    HStack(spacing: 8) {
                        if sync.isFullSyncRunning || library.remoteState == .loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundStyle(BooksTheme.accent)
                        }
                        Text("从服务器刷新书库")
                        Spacer()
                    }
                }
                .disabled(sync.isFullSyncRunning || library.remoteState == .loading)

                Text(remoteStatusText)
                    .font(.footnote)
                    .foregroundStyle(remoteStatusIsError ? .red : .secondary)
            }
        } header: {
            Text("图书文件夹")
        } footer: {
            Text("阅读进度、书签、笔记和重点标注会保存在该文件夹的 \(SidecarStore.containerName) 目录里，其他设备连同一个文件夹即可读写。这个按钮和下方「立即同步」走同一条全量链路：刷新书库列表后还会同步阅读记录、阅读计划、首页记录与收藏夹。")
        }
    }

    private var remoteStatusText: String {
        switch library.remoteState {
        case .idle: return "尚未从服务器载入书库。"
        case .loading: return "正在读取服务器上的图书…"
        case .loaded(let count): return "已载入 \(count) 本图书。"
        case .failed(let message): return message
        }
    }

    private var remoteStatusIsError: Bool {
        if case .failed = library.remoteState { return true }
        return false
    }

    // MARK: Sync

    /// 「立即同步」：书库列表 + 阅读记录 + 阅读计划 + home.json + 收藏夹一次跑完。
    /// 与「从服务器刷新书库」共用 `ReaderSyncCoordinator.fullSync`，不会出现
    /// 「刷新只换列表、记录和计划没动」的分叉。
    private var syncSection: some View {
        Section {
            Button {
                runFullSync()
            } label: {
                HStack(spacing: 8) {
                    if sync.isFullSyncRunning {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath.circle")
                            .foregroundStyle(BooksTheme.accent)
                    }
                    Text(sync.isFullSyncRunning ? "正在同步…" : "立即同步")
                        .font(.body.weight(.medium))
                    Spacer()
                }
            }
            .disabled(!store.settings.isConfigured || sync.isFullSyncRunning)

            HStack {
                Text("上次同步")
                Spacer()
                Text(lastSyncTimeText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if !sync.lastFullSyncSummary.isEmpty {
                Text(sync.lastFullSyncSummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("同步")
        } footer: {
            Text("立即同步会刷新服务器书库，并把阅读记录（进度 / 标注 / 书签）、阅读计划、首页记录与收藏夹一起推送和拉取。App 在前台时每约 3 分钟自动检查一次服务器：本机有未同步改动会先上传再拉取，失败只落本机待重试并显示图标，不会打断阅读。")
        }
    }

    /// IOS-P2-03：`DateFormatter` 构造昂贵，旧实现每次重算这个文本都新建一个。
    /// 表单格式化器线程安全问题在这里不存在（只在主线程渲染路径用）。
    private static let syncTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private var lastSyncTimeText: String {
        guard let date = sync.lastFullSyncAt else { return "还没有同步过" }
        return Self.syncTimeFormatter.string(from: date)
    }

    // MARK: Reading plan

    private var readingPlanSection: some View {
        Section {
            Stepper(value: $readingPlan.dailyGoalMinutes,
                    in: ReadingPlan.goalRange,
                    step: ReadingPlan.goalStep) {
                HStack {
                    Text("每日阅读目标")
                    Spacer()
                    Text("\(readingPlan.dailyGoalMinutes) 分钟")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .accessibilityValue("\(readingPlan.dailyGoalMinutes) 分钟")
            // 目标改完 0.8 秒后自动并进服务器 `reading-plan.json`（goalUpdatedAt
            // 用这一刻的 LWW 时间戳）。连续点 Stepper 只发最后一次，失败落
            // plan/pending，前台自动同步会重试。
            .onChange(of: readingPlan.dailyGoalMinutes) { _, _ in
                schedulePlanSyncAfterGoalEdit()
            }

            HStack {
                Text("今日已读")
                Spacer()
                Text("\(readingPlan.todayMinutes) 分钟 / 目标 \(readingPlan.dailyGoalMinutes) 分钟")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
            Button(isSyncingReadingTime ? "正在同步阅读计划…" : "立即同步阅读计划") {
                let settings = store.settings
                isSyncingReadingTime = true
                readingTimeStatus = nil
                Task {
                    defer { isSyncingReadingTime = false }
                    // 用户刚点的按钮：整段链路按用户准入路径跑（饱和时不能回
                    // 「自动同步已暂停」，那是自动路径的提示）。
                    let result = await UserSyncEntry.syncReadingPlanNow()
                    guard store.settings == settings else { return }
                    readingTimeStatus = result.success
                        ? "阅读计划已同步（\(readingPlan.dailyGoalMinutes) 分钟）"
                        : result.message
                }
            }
            .disabled(!store.settings.isConfigured || isSyncingReadingTime)
            if let readingTimeStatus {
                Text(readingTimeStatus)
                    .font(.footnote)
                    .foregroundStyle(readingTimeStatus.hasPrefix("阅读计划已") ? Color.secondary : Color.red)
            }
        } header: {
            Text("阅读计划")
        } footer: {
            Text("每日目标与按天阅读时长保存在服务器 `.bookself/reading-plan.json`：目标按修改时间取最新，每天每台设备取最大值。退出阅读或 App 进后台会立即上传本次时长；失败保存在本机，下一轮自动同步重试。")
        }
    }

    // MARK: Reader font

    private var readerFontSection: some View {
        Section {
            NavigationLink {
                ReaderFontSettingsView()
            } label: {
                Label {
                    Text("阅读字体")
                } icon: {
                    Image(systemName: "textformat")
                        .foregroundStyle(BooksTheme.accent)
                }
            }
        } header: {
            Text("阅读字体")
        } footer: {
            Text("导入本地字体文件，供 EPUB / PDF 正文使用；系统能注册的字体格式都支持（.ttf、.otf、.ttc、.otc 等）。也可以在阅读页「自订主题 → 字体」里切换。")
        }
    }

    // MARK: Cache

    private var cacheSection: some View {
        Section {
            Picker("缓存上限", selection: $store.settings.cacheLimitBytes) {
                ForEach(CacheLimitOption.all) { option in
                    Text(option.label).tag(option.bytes)
                }
            }
            .onChange(of: store.settings.cacheLimitBytes) { _, newValue in
                Task {
                    await BookCache.shared.setLimit(newValue)
                    await BookCache.shared.evictIfNeeded()
                    usage = await BookCache.shared.usage()
                    // 淘汰可能删掉了已下载的书：书库的「尚未下载」角标要重查。
                    LibraryCacheChange.post()
                }
            }

            HStack {
                Text("已占用")
                Spacer()
                Text(usageText)
                    .foregroundStyle(.secondary)
            }

            Button("清除设备缓存", role: .destructive) {
                showClearConfirm = true
            }
            .alert("清除设备缓存？", isPresented: $showClearConfirm) {
                Button("清除", role: .destructive) {
                    Task {
                        await BookCache.shared.clear()
                        usage = await BookCache.shared.usage()
                        // 缓存被清空：原来「已下载」的书要重新挂上「尚未下载」角标。
                        LibraryCacheChange.post()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已下载的书会被删除，下次打开时从服务器重新下载。阅读记录保存在服务器文件夹里，不受影响。")
            }
        } header: {
            Text("设备缓存")
        } footer: {
            Text("只缓存已打开的书；超过上限会按最近最少使用自动清理，不影响服务器上的文件和阅读记录。")
        }
    }

    private var usageText: String {
        guard let usage else { return "–" }
        let bytes = ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file)
        return "\(bytes) · \(usage.fileCount) 个文件"
    }

    // MARK: About

    private var aboutSection: some View {
        Section("关于") {
            HStack {
                Text("版本")
                Spacer()
                Text(BookselfVersion.info.text)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Text("Bookself 只读取你自己服务器上的图书，不包含书店与有声书。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Actions

    /// 设置页两个同步入口（立即同步 / 从服务器刷新书库）共用这一条链路。
    private func runFullSync() {
        guard store.settings.isConfigured else {
            folderMessage = "请先配置服务器"
            folderMessageIsError = true
            return
        }
        Task {
            // 「立即同步」/「从服务器刷新书库」都是用户刚点的：整条链路按用户准入路径跑，
            // 否则饱和时只有第一步（书库列表）成功，后面步骤全被自动闸门挡回来。
            let report = await ReaderSyncCoordinator.shared.fullSync(
                library: library, userInitiated: true
            )
            if report.isBusy {
                folderMessage = "正在同步，请稍候"
                folderMessageIsError = false
            } else if report.succeeded {
                folderMessage = "全量同步完成：\(report.summary)"
                folderMessageIsError = false
            } else {
                // 只有全部步骤成功才是「完成」：计划 / 首页 / 记录 / 收藏夹
                // 任一失败都逐条报出来，不能拿 `libraryError` 一条挡掉全部。
                folderMessage = "全量同步未完成：\(report.failureSummary)"
                folderMessageIsError = true
            }
        }
    }

    /// 目标任务防抖：用户在 Stepper 上连续点时只上传最终值。
    private func schedulePlanSyncAfterGoalEdit() {
        planSyncDebounce?.cancel()
        guard store.settings.isConfigured else { return }
        planSyncDebounce = Task {
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            // 用户刚改的目标：同样按用户准入路径上传（饱和时不该被自动闸门挡）。
            _ = await UserSyncEntry.syncReadingPlanNow()
        }
    }

    private func selectFolder(_ picked: String) {
        store.settings.folderPath = picked
        let selected = store.settings
        // 用户刚选的文件夹：饱和闸门不应把「保存」这一步按自动路径拒绝（P1-2）。
        let client = SMBClient(
            settings: selected, password: store.password, userInitiatedByDefault: true
        )
        folderMessage = "已选择图书文件夹：\(picked)"
        folderMessageIsError = false
        Task {
            do {
                try await SidecarStore(client: client, folderPath: picked).ensureContainer()
            } catch {
                guard store.settings == selected else { return }
                folderMessage = "已选择 \(picked)，但无法在服务器上创建阅读记录目录：\(error.localizedDescription)"
                folderMessageIsError = true
            }
            guard store.settings == selected else { return }
            await library.refreshRemoteLibrary()
        }
    }

    private func testConnection() {
        isTesting = true
        statusText = nil
        // 用独立 client 做探测：不能借用 `SMBClient.shared` 的串行闸门，
        // 否则书库长传输 / 大文件下载会把「测试连接」卡在闸门后面几十秒，
        // 看起来像网络坏了。独立连接的 manager 也不会碰当前活跃连接。
        let probe = SMBClient(settings: store.settings, password: store.password)
        Task {
            do {
                // IOS-P1-03：点「测试连接」是用户显式操作，必须包进用户主动作用域。
                // 否则熔断器在连接槽位饱和时会把这次探测当成后台被动同步挡掉，
                // 用户看到的是「自动同步已暂停」而不是真实的连接结果。
                // `withUserInitiated` 不是 rethrows（SMBClient 签名本线不动），用 Result 带出错误。
                let probeResult = await SMBClient.withUserInitiated { () async -> Result<Void, Error> in
                    do {
                        try await probe.connect(store.settings, password: store.password)
                        // 探测成功就主动断开；disconnectShare 失败会按退役策略保活，
                        // 不会把可能中毒的 manager 交给 deinit。
                        await probe.disconnect()
                        return .success(())
                    } catch {
                        return .failure(error)
                    }
                }
                try probeResult.get()
                await MainActor.run {
                    isTesting = false
                    statusText = "已连接 \(store.settings.serverURLText)"
                    statusIsError = false
                }
            } catch {
                await MainActor.run {
                    isTesting = false
                    statusText = error.localizedDescription
                    statusIsError = true
                }
            }
        }
    }
}

// MARK: - Server profiles

/// 多服务器管理：列出所有配置，点一行进入详情（用户名、密码、文件夹都在这里）。
private struct ServerProfilesView: View {
    @ObservedObject private var store = ServerSettingsStore.shared
    @EnvironmentObject private var library: LibraryStore
    @State private var editing: ServerSettings?

    var body: some View {
        List {
            Section {
                ForEach(store.profiles) { profile in
                    Button {
                        editing = profile
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: profile.id == store.activeProfileID
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(profile.id == store.activeProfileID
                                                 ? BooksTheme.accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.displayName)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(profile.endpointSummary)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        if store.profiles.count > 1 {
                            Button(role: .destructive) {
                                // deleteProfile 内部会先把 activeProfileID 换成下一台，
                                // 所以必须在删除「之前」记住这台是不是当前服务器；
                                // 否则删除后 activateCurrent 永远不执行，Home/Search
                                // 继续显示已删服务器的书，点开还会被拦。
                                let wasActive = profile.id == store.activeProfileID
                                store.deleteProfile(profile.id)
                                if wasActive {
                                    activateCurrent()
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        if profile.id != store.activeProfileID {
                            Button {
                                store.activate(profile.id)
                                activateCurrent()
                                editing = nil
                            } label: {
                                Label("设为当前", systemImage: "checkmark")
                            }
                            .tint(BooksTheme.accent)
                        }
                    }
                }
            } footer: {
                Text("当前服务器决定首页与书库显示哪一组书。删除配置只影响本机列表，服务器上的书和阅读记录不会被删除。")
            }
        }
        .navigationTitle("管理服务器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = store.addProfile()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加服务器")
            }
        }
        .sheet(item: $editing) { profile in
            NavigationStack {
                ServerProfileEditorView(profileID: profile.id)
                    .environmentObject(library)
            }
        }
    }

    private func activateCurrent() {
        ReaderSyncCoordinator.shared.configurationChanged()
        library.activeServerChanged()
        // IOS-P1-05：见 `activeProfileBinding`，切换/删除服务器都要重新应用缓存上限。
        Task { await BookCache.shared.setLimit(store.settings.cacheLimitBytes) }
        Task { await library.refreshRemoteLibrary() }
    }
}

/// 单台服务器的编辑页（二级菜单）。主设置页不出现用户名 / 密码。
private struct ServerProfileEditorView: View {
    let profileID: String
    @ObservedObject private var store = ServerSettingsStore.shared
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var share: String
    @State private var username: String
    @State private var folderPath: String
    @State private var password: String
    @State private var isTesting = false
    @State private var status: String?
    @State private var statusIsError = false
    @State private var makeActive: Bool
    /// 「浏览共享文件夹」的独立 sheet（选择后关闭并回填路径）。
    @State private var showFolderBrowser = false
    /// 服务器共享枚举 sheet：不知道共享名时也能直接挑。
    @State private var showSharePicker = false
    /// 只有用户真的改过密码才回写 Keychain；读取失败时为空的初值不能当成「清空密码」。
    @State private var passwordEdited = false

    init(profileID: String) {
        let profile = ServerSettingsStore.shared.profile(id: profileID) ?? ServerSettings()
        self.profileID = profileID
        _name = State(initialValue: profile.name)
        _host = State(initialValue: profile.host)
        _portText = State(initialValue: String(profile.port))
        _share = State(initialValue: profile.share)
        _username = State(initialValue: profile.username)
        _folderPath = State(initialValue: profile.folderPath)
        _password = State(initialValue: ServerSettingsStore.shared.password(for: profile))
        _makeActive = State(initialValue: ServerSettingsStore.shared.activeProfileID == profileID)
    }

    private var draft: ServerSettings {
        var settings = store.profile(id: profileID) ?? ServerSettings()
        settings.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.port = Int(portText) ?? 445
        settings.share = share.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.folderPath = SMBClient.normalizedPath(folderPath)
        return settings
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("名称") {
                    TextField("如 书房 NAS", text: $name)
                        .multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("名称只用于本机区分多台服务器，不影响服务器上的数据。")
            }

            Section("连接") {
                LabeledContent("地址") {
                    TextField("如 192.168.1.20", text: $host)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("端口") {
                    TextField("445", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("共享") {
                    TextField("如 personal_folder", text: $share)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                }
                // 不知道共享名时直接枚举服务器上的共享；host/账号填好即可用。
                Button {
                    showSharePicker = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                        Text(share.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "浏览共享…" : "更换共享…")
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Section {
                LabeledContent("用户名") {
                    TextField("如 leo", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("密码") {
                    SecureField("未设置", text: $password)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: password) { _, _ in passwordEdited = true }
                }
            } header: {
                Text("账户")
            } footer: {
                Text("密码只保存在系统钥匙串，服务器配置 JSON 里不含密码。")
            }

            Section("图书文件夹") {
                LabeledContent("当前位置") {
                    Text(folderPath == "/" ? "共享根目录" : folderPath)
                        .foregroundStyle(.secondary)
                }
                // 浏览放在独立 sheet 里：「选择此文件夹」会把 sheet 关掉、回到编辑页。
                // 原来用 NavigationLink 推到同一个栈里，onSelect 只改了父视图的
                // folderPath、页面却停在浏览页，看起来就是「点了没反应」。
                Button {
                    // 没填共享名时先挑共享，否则文件夹浏览器拿不到共享根目录。
                    if share.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        showSharePicker = true
                    } else {
                        showFolderBrowser = true
                    }
                } label: {
                    HStack {
                        Text("浏览共享文件夹…")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Section {
                Toggle("设为当前服务器", isOn: $makeActive)
                    .disabled(!draft.isConfigured && !makeActive)
            } footer: {
                Text("切换当前服务器后，首页与书库显示这台服务器的书；其它服务器的书仍保留在本机，可随时切回。")
            }

            Section {
                Button {
                    testConnection()
                } label: {
                    HStack(spacing: 8) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        }
                        Text(isTesting ? "正在连接…" : "测试连接")
                        Spacer()
                    }
                }
                .disabled(isTesting || !draft.isConfigured)
                if let status {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(statusIsError ? .red : .secondary)
                }
            }
        }
        // 浏览器的客户端用 `draft`（当前编辑中的服务器配置，可能尚未保存），
        // 不能拿当前生效服务器的 `SMBClient.shared`：那会浏览到另一台共享。
        .sheet(isPresented: $showSharePicker) {
            NavigationStack {
                ServerSharePickerView(
                    settings: draft,
                    password: password
                ) { picked in
                    share = picked
                    // 选完共享直接进入文件夹浏览，省掉「再点一次浏览」的往返。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showFolderBrowser = true
                    }
                }
            }
        }
        .sheet(isPresented: $showFolderBrowser) {
            NavigationStack {
                FolderLevelView(
                    path: folderPath,
                    // 浏览文件夹是用户显式操作：饱和后按 allowedUser 放行（P1-2）。
                    client: SMBClient(
                        settings: draft, password: password, userInitiatedByDefault: true
                    )
                ) { picked in
                    folderPath = picked
                    showFolderBrowser = false
                }
                .navigationDestination(for: FolderRoute.self) { route in
                    FolderLevelView(
                        path: route.path,
                        client: SMBClient(
                            settings: draft, password: password, userInitiatedByDefault: true
                        )
                    ) { picked in
                        folderPath = picked
                        showFolderBrowser = false
                    }
                }
            }
        }
        .navigationTitle(store.profile(id: profileID)?.displayName ?? "服务器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear {
            if store.activeProfileID != profileID,
               store.profile(id: profileID)?.isConfigured == true {
                status = "保存后可把它设为当前服务器。"
            }
        }
    }

    private func save() {
        var updated = draft
        updated.profileID = profileID
        store.updateProfile(updated)
        // Keychain 读取失败时 `password` 为空；用户没改密码就不写回，避免把已存密码删掉。
        if passwordEdited {
            store.setPassword(password, for: updated)
        }
        if makeActive && store.activeProfileID != profileID {
            store.activate(profileID)
        }
        let isActive = store.activeProfileID == profileID
        if isActive {
            ReaderSyncCoordinator.shared.configurationChanged()
            library.activeServerChanged()
            Task {
                if updated.isConfigured {
                    // 保存设置是用户显式操作（P1-2）：这个 client 按用户路径放行。
                    try? await SidecarStore(
                        client: SMBClient(
                            settings: updated, password: password, userInitiatedByDefault: true
                        ),
                        folderPath: SMBClient.normalizedPath(updated.folderPath)
                    ).ensureContainer()
                    await library.refreshRemoteLibrary()
                }
            }
        }
        dismiss()
    }

    private func testConnection() {
        isTesting = true
        status = nil
        statusIsError = false
        let settings = draft
        let secret = password
        Task {
            do {
                let client = SMBClient(settings: settings, password: secret)
                _ = try await client.list(settings.folderPath, userInitiated: true)
                isTesting = false
                status = "连接成功。"
                statusIsError = false
            } catch {
                isTesting = false
                status = error.localizedDescription
                statusIsError = true
            }
        }
    }
}

// MARK: - 阅读字体管理

/// 字体专用子页：导入任意本机字体、选择阅读字体、删除与预览。
/// 与阅读页「自订主题 → 字体」共用 `ReaderFontLibrary` 和同一个
/// `bookself.reader.customFont`，所以在这里选中后，EPUB / PDF 正文、
/// 分页测量和自订主题预览都会用同一款字。
private struct ReaderFontSettingsView: View {
    @AppStorage("bookself.reader.customFont") private var selectedFontId = ReaderFontCatalog.systemId
    @AppStorage(ReaderFontLibrary.revisionKey) private var fontRevision = 0

    @State private var importedOptions: [ReaderFontOption] = []
    @State private var showFileImporter = false
    @State private var importing = false
    @State private var status: String?
    @State private var statusIsError = false
    @State private var removeCandidate: ReaderFontOption?

    private var allOptions: [ReaderFontOption] {
        let systemOptions = ReaderFontCatalog.options.filter {
            !$0.supportsImport || ReaderFontLibrary.shared.isInstalled(optionId: $0.id)
        }
        return systemOptions + importedOptions
    }

    /// 已导入字体统一在管理区展示，便于删除。
    /// 目录里目前没有任何固定导入槽位（`supportsImport` 恒 false），所以只有
    /// 通用导入的字体需要管理；旧版的 catalogImports 分支已确认不可达并删除。
    private var managedImportedOptions: [ReaderFontOption] {
        importedOptions
    }

    private var selectedResolution: ReaderFontLibrary.Resolution {
        ReaderFontLibrary.shared.resolve(familyKey: selectedFontId, bold: false, size: 18)
    }

    var body: some View {
        Form {
            currentSection
            importedSection
            importSection
            previewSection
        }
        .formStyle(.grouped)
        .navigationTitle("阅读字体")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            normalizeSelection()
            refresh()
        }
        .onChange(of: fontRevision) { _, _ in refresh() }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.acceptedFontTypes,
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .alert(
            "删除\(removeCandidate?.label ?? "字体")？",
            isPresented: Binding(
                get: { removeCandidate != nil },
                set: { if !$0 { removeCandidate = nil } }
            ),
            presenting: removeCandidate
        ) { option in
            Button("删除并从本机移除", role: .destructive) { delete(option) }
            Button("取消", role: .cancel) {}
        } message: { option in
            Text("只会删除本机保存的这份字体文件；之后正文会回退到系统字体，原文件可以重新导入。")
        }
    }

    // MARK: 选择

    private var currentSection: some View {
        Section {
            ForEach(allOptions) { option in
                Button {
                    choose(option)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label)
                                .foregroundStyle(.primary)
                            Text(detail(for: option))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if selectedFontId == option.id {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(BooksTheme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isSelectable(option))
                .opacity(isSelectable(option) ? 1 : 0.55)
            }
        } header: {
            Text("当前阅读字体")
        } footer: {
            Text("正文、分页测量与自订主题预览共用同一款字。不可用的系统字体已变灰。")
        }
    }

    private func detail(for option: ReaderFontOption) -> String {
        if option.supportsImport {
            // 目录里暂无固定导入槽位；若将来恢复，也只用通用文案，绝不回显字体族名。
            let faces = ReaderFontLibrary.shared.installedFonts(optionId: option.id)
            return faces.isEmpty ? "未导入（会回退系统字体）"
                : "已导入字体文件（\(faces.count) 个文件）"
        }
        if ReaderFontCatalog.isImportedFontId(option.id) {
            let faces = ReaderFontLibrary.shared.installedFonts(optionId: option.id)
            return faces.isEmpty ? "字体文件不在本机（会回退系统字体）" : option.detail
        }
        let resolution = ReaderFontLibrary.shared.resolve(familyKey: option.id, bold: false, size: 12)
        return resolution.isFallback ? (resolution.fallbackReason ?? option.detail) : option.detail
    }

    private func isSelectable(_ option: ReaderFontOption) -> Bool {
        if option.supportsImport || ReaderFontCatalog.isImportedFontId(option.id) {
            return ReaderFontLibrary.shared.isInstalled(optionId: option.id)
        }
        return ReaderFontLibrary.shared.isAvailable(familyKey: option.id)
    }

    private func choose(_ option: ReaderFontOption) {
        guard isSelectable(option) else { return }
        selectedFontId = option.id
        status = nil
        statusIsError = false
        UISelectionFeedbackGenerator().selectionChanged()
    }

    // MARK: 已导入

    private var importedSection: some View {
        Section {
            if managedImportedOptions.isEmpty {
                Text("还没有导入字体")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(managedImportedOptions) { option in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label)
                            Text(detail(for: option))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button {
                            removeCandidate = option
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("删除\(option.label)")
                    }
                }
            }
        } header: {
            Text("已导入字体")
        } footer: {
            Text("字体文件保存在 App 的 Application Support/ReaderFonts，每次启动重新注册；删除文件即注销并使用系统字体。")
        }
    }

    // MARK: 导入

    private var importSection: some View {
        Section {
            Button {
                showFileImporter = true
            } label: {
                HStack(spacing: 10) {
                    Label("导入字体文件…", systemImage: "square.and.arrow.down")
                    Spacer()
                    if importing {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(importing)

            if let status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(statusIsError ? Color.red : Color.secondary)
            }
        } header: {
            Text("导入")
        } footer: {
            Text("支持 CoreText 能加载的所有字体格式（.ttf、.otf、.ttc、.otc 等）。WOFF / WOFF2 是网页字体封装，CoreText 不能直接注册，暂不支持。请只导入你有权使用的字体文件。")
        }
    }

    // MARK: 预览

    private var previewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("春风又绿江南岸，明月何时照我还。\nThe quick brown fox jumps over the lazy dog. 1234567890")
                    .font(previewFont)
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(previewStatusText)
                    .font(.caption)
                    .foregroundStyle(selectedResolution.isFallback ? Color.red : Color.secondary)
            }
            .padding(.vertical, 4)
        } header: {
            Text("预览")
        } footer: {
            Text("预览与正文使用同一字体；字体本身缺少的字形由系统自动回退补齐。")
        }
    }

    /// 预览区状态行：导入字体只显示通用名称，真实族名不进任何 UI 文案。
    private var previewStatusText: String {
        if let reason = selectedResolution.fallbackReason {
            return "实际使用：\(reason)"
        }
        if selectedResolution.source == .importedFile {
            return "实际使用：导入字体（已导入）"
        }
        return "实际使用：\(selectedResolution.faceName)（\(selectedResolution.source.label)）"
    }

    private var previewFont: Font {
        guard !selectedResolution.isFallback,
              selectedResolution.source != .systemDefault else {
            return .system(size: 18)
        }
        return .custom(selectedResolution.font.fontName, size: 18)
    }

    // MARK: 导入 / 删除

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            status = "选择字体文件失败：\(error.localizedDescription)"
            statusIsError = true
        case .success(let urls):
            guard let url = urls.first else { return }
            importing = true
            status = nil
            statusIsError = false
            Task {
                let outcome: Result<ReaderFontLibrary.InstalledFont, Error>
                do {
                    let face = try await Task.detached(priority: .userInitiated) {
                        try ReaderFontLibrary.shared.importFont(from: url)
                    }.value
                    outcome = .success(face)
                } catch {
                    outcome = .failure(error)
                }
                await MainActor.run {
                    importing = false
                    switch outcome {
                    case .success(let face):
                        refresh()
                        selectedFontId = face.optionId
                        // 真实族名 / 文件名只进日志，不进 UI 状态行。
                        status = "已导入字体文件，已设为当前阅读字体"
                        statusIsError = false
                        UISelectionFeedbackGenerator().selectionChanged()
                    case .failure(let error):
                        refresh()
                        status = error.localizedDescription
                        statusIsError = true
                    }
                }
            }
        }
    }

    private func delete(_ option: ReaderFontOption) {
        removeCandidate = nil
        let removed = ReaderFontLibrary.shared.removeImported(optionId: option.id)
        guard !removed.isEmpty else { return }
        refresh()
        if selectedFontId == option.id
            || ReaderFontCatalog.normalize(id: selectedFontId) == option.id {
            selectedFontId = ReaderFontCatalog.systemId
        }
        status = "已删除\(option.label)，正文已回退系统字体"
        statusIsError = false
    }

    private func refresh() {
        importedOptions = ReaderFontLibrary.shared.importedFontOptions()
    }

    /// 旧版本 / Android 别名与已下线固定槽位的存值都交给字体库统一迁移：
    /// 已导入的字体保留（文件被删时界面会明确提示回退），旧槽位尽量接回本机同款字，
    /// 其他未知值回退系统默认。字号 / 行距等其它偏好不受影响。
    private func normalizeSelection() {
        selectedFontId = ReaderFontLibrary.shared.normalizeSelection(selectedFontId)
    }

    private static let acceptedFontTypes: [UTType] = {
        var types: [UTType] = [.font]
        for ext in ReaderFontLibrary.supportedExtensions {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()
}

#Preview {
    SettingsView()
        .environmentObject(LibraryStore.preview)
}
