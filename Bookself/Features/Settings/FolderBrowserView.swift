import SwiftUI

/// One folder page. Settings pushes each subfolder through the system navigation stack.
///
/// 子文件夹 / 「上一级」/「回到共享根目录」都是 `NavigationLink(value: FolderRoute(path:))`，
/// 所以**承载它的 NavigationStack 必须声明 `navigationDestination(for: FolderRoute.self)`**
/// （设置页根栈与「服务器详情」sheet 里的栈各声明一次）。没有声明时 SwiftUI 会静默
/// 丢弃这次点击，页面看起来就是「点不动」。
struct FolderLevelView: View {
    let path: String
    /// 每台服务器用自己的客户端：设置页编辑非当前服务器时，也能浏览它自己的共享。
    let client: SMBClient
    let onSelect: (String) -> Void

    init(path: String, client: SMBClient = .shared, onSelect: @escaping (String) -> Void) {
        self.path = path
        self.client = client
        self.onSelect = onSelect
    }

    @State private var folders: [RemoteEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// 只接受最新一次 load 的结果：`.task` 与下拉刷新可能并发。
    @State private var loadToken = 0

    /// 规范化后的路由值；页面标题、面包屑、上一级都从它派生，避免各自算一套。
    private var route: FolderRoute { FolderRoute(path: path) }

    var body: some View {
        List {
            Section {
                if let parent = route.parent {
                    // 浏览器以「当前配置的文件夹」为栈底，没有这一行就永远回不到上一级
                    // （返回按钮退不出栈底，报错分支之外也没有回根目录的入口）。
                    NavigationLink(value: parent) {
                        Label("上一级", systemImage: "arrow.up")
                            .foregroundStyle(.primary)
                    }
                }
                if isLoading && folders.isEmpty {
                    loadingRow
                } else if let errorMessage {
                    errorRow(errorMessage)
                } else if folders.isEmpty {
                    emptyRow
                } else {
                    ForEach(folders) { folder in
                        NavigationLink(value: FolderRoute(path: folder.path)) {
                            folderRow(folder)
                        }
                    }
                }
            } header: {
                Text(route.breadcrumb)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textCase(nil)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(route.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("选择此文件夹") { onSelect(route.path) }
                    .disabled(isLoading || errorMessage != nil)
            }
        }
        .refreshable {
            await load()
        }
        .task {
            await load()
        }
    }

    // MARK: Rows

    private func folderRow(_ folder: RemoteEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 20))
                .foregroundStyle(BooksTheme.accent)
                .frame(width: 26)
            Text(folder.name)
                .font(.body)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private var loadingRow: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("正在读取文件夹…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    private func errorRow(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.red)
            Button("重新加载") {
                Task { await load() }
            }
            .font(.footnote)
            .buttonStyle(.borderless)
            if !route.isRoot {
                NavigationLink("回到共享根目录", value: FolderRoute.root)
                    .font(.footnote)
            }
        }
        .padding(.vertical, 4)
    }

    private var emptyRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("没有子文件夹", systemImage: "folder")
                .font(.subheadline.weight(.medium))
            Text("这个位置下面没有可以进入的文件夹，可以直接「选择此文件夹」。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    // MARK: Titles
    // 标题、面包屑、上一级都由 `FolderRoute` 派生（见 `route`），这里不再各算一套。

    // MARK: Loading

    private func load() async {
        loadToken += 1
        let token = loadToken
        let target = route.path
        isLoading = true
        errorMessage = nil
        defer { if token == loadToken { isLoading = false } }

        do {
            let entries = try await client.list(target)
            guard !Task.isCancelled, token == loadToken else { return }
            folders = entries.filter { $0.isDirectory }
        } catch {
            guard !Task.isCancelled, token == loadToken else { return }
            folders = []
            errorMessage = error.localizedDescription
        }
    }
}

#Preview {
    NavigationStack {
        FolderLevelView(path: "/") { _ in }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderLevelView(path: route.path) { _ in }
            }
    }
}
