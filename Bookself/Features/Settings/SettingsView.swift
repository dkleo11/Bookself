import SwiftUI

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
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// 整个 App 界面的外观，和阅读页的 `bookself.reader.appearance` 是两个独立的 key。
    @AppStorage("bookself.appearanceMode") private var appearanceMode = "system"

    @State private var password: String = ""
    @State private var isTesting = false
    @State private var isSyncingReadingTime = false
    @State private var readingTimeStatus: String?
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var folderNavigation: [String] = []
    @State private var usage: BookCache.Usage?
    @State private var showClearConfirm = false
    /// 文件夹相关操作（浏览 / 选择后建记录目录）的反馈就地显示在「图书文件夹」这一节，
    /// 不再写到上面「家庭服务器」节的 statusText 里（按钮在下面按，提示却在上面）。
    @State private var folderMessage: String?
    @State private var folderMessageIsError = false

    var body: some View {
        NavigationStack(path: $folderNavigation) {
            Form {
                appearanceSection
                iconSection
                serverSection
                folderSection
                readingPlanSection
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
                password = store.password
                readingPlan.refreshForToday()
                Task { usage = await BookCache.shared.usage() }
            }
            .navigationDestination(for: String.self) { path in
                FolderLevelView(path: path) { picked in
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
            LabeledContent("地址") {
                TextField("如 192.168.1.20", text: $store.settings.host)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("端口") {
                TextField("445", value: $store.settings.port, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("共享") {
                TextField("如 personal_folder", text: $store.settings.share)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("用户名") {
                TextField("如 leo", text: $store.settings.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
            }
            // 密码只进 Keychain，不落 UserDefaults。
            LabeledContent("密码") {
                SecureField("未设置", text: $password)
                    .multilineTextAlignment(.trailing)
                    .onChange(of: password) { _, newValue in
                        // 只在「跟 Keychain 里已有的值不同」时才写。onAppear 回填、
                        // 或某次 Keychain 读取失败回退成空串，都会触发 onChange；
                        // 那时如果照旧调 setPassword("")，会把已保存的密码直接删掉。
                        guard newValue != store.password else { return }
                        store.setPassword(newValue)
                    }
            }

            Button {
                testConnection()
            } label: {
                HStack(spacing: 8) {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "network")
                    }
                    Text(isTesting ? "正在连接…" : "测试连接")
                        .font(.body.weight(.medium))
                    Spacer()
                    if !isTesting && store.settings.isConfigured {
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .disabled(!store.settings.isConfigured || isTesting)

            if let statusText {
                Text(statusText)
                    .font(.footnote)
                    .foregroundStyle(statusIsError ? .red : .secondary)
            }
        } header: {
            Text("家庭服务器")
        } footer: {
            Text("SMB 共享。地址填 NAS 的局域网 IP 或主机名，例如 192.168.1.20。")
        }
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
                    folderNavigation.append(SMBClient.normalizedPath(store.settings.folderPath))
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
                    Task { await library.refreshRemoteLibrary() }
                } label: {
                    HStack(spacing: 8) {
                        if library.remoteState == .loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text("从服务器刷新书库")
                        Spacer()
                    }
                }
                .disabled(library.remoteState == .loading)

                Text(remoteStatusText)
                    .font(.footnote)
                    .foregroundStyle(remoteStatusIsError ? .red : .secondary)
            }
        } header: {
            Text("图书文件夹")
        } footer: {
            Text("阅读进度、书签、笔记和重点标注会保存在该文件夹的 \(SidecarStore.containerName) 目录里，其他设备连同一个文件夹即可读写。")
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

            HStack {
                Text("今日已读")
                Spacer()
                Text("\(readingPlan.todayMinutes) 分钟 / 目标 \(readingPlan.dailyGoalMinutes) 分钟")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
            Button(isSyncingReadingTime ? "正在同步阅读时长…" : "同步阅读时长") {
                let settings = store.settings
                let password = store.password
                isSyncingReadingTime = true
                readingTimeStatus = nil
                Task {
                    defer { isSyncingReadingTime = false }
                    do {
                        try await readingPlan.syncReadingTime(settings: settings, password: password)
                        if store.settings == settings { readingTimeStatus = "阅读时长已同步" }
                    } catch {
                        if store.settings == settings { readingTimeStatus = "同步失败：\(error.localizedDescription)" }
                    }
                }
            }
            .disabled(!store.settings.isConfigured || isSyncingReadingTime)
            if let readingTimeStatus {
                Text(readingTimeStatus).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("阅读计划")
        } footer: {
            Text("这是每日阅读目标。首页右上角的圆环显示「今日已读分钟 / 每日目标」的完成进度，跨天自动从零开始。")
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

    private func selectFolder(_ picked: String) {
        store.settings.folderPath = picked
        let selected = store.settings
        let client = SMBClient(settings: selected, password: store.password)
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
        Task {
            do {
                try await SMBClient.shared.connect(store.settings, password: password)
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

#Preview {
    SettingsView()
        .environmentObject(LibraryStore.preview)
}
