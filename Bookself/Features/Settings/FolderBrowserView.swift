import SwiftUI

/// One folder page. Settings pushes each subfolder through the system navigation stack.
struct FolderLevelView: View {
    let path: String
    let onSelect: (String) -> Void

    @State private var folders: [RemoteEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// 只接受最新一次 load 的结果：`.task` 与下拉刷新可能并发。
    @State private var loadToken = 0

    var body: some View {
        List {
            Section {
                if path != "/" {
                    // 浏览器以「当前配置的文件夹」为栈底，没有这一行就永远回不到上一级
                    // （返回按钮退不出栈底，报错分支之外也没有回根目录的入口）。
                    NavigationLink(value: parentPath) {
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
                        NavigationLink(value: folder.path) {
                            folderRow(folder)
                        }
                    }
                }
            } header: {
                Text(breadcrumb)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textCase(nil)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("选择此文件夹") { onSelect(path) }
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
            if path != "/" {
                NavigationLink("回到共享根目录", value: "/")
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

    /// Full path from the share root, e.g. "共享根目录 › 图书 › 小说".
    private var breadcrumb: String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.isEmpty { return "共享根目录" }
        return (["共享根目录"] + parts).joined(separator: " › ")
    }

    private var title: String {
        path.split(separator: "/").last.map(String.init) ?? "选择图书文件夹"
    }

    /// 上一级目录（`/` 的上一级还是 `/`）。
    private var parentPath: String {
        let normalized = SMBClient.normalizedPath(path)
        guard normalized != "/" else { return "/" }
        var parts = normalized.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return "/" }
        parts.removeLast()
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    // MARK: Loading

    private func load() async {
        loadToken += 1
        let token = loadToken
        isLoading = true
        errorMessage = nil
        defer { if token == loadToken { isLoading = false } }

        do {
            let entries = try await SMBClient.shared.list(path)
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
    NavigationStack { FolderLevelView(path: "/") { _ in } }
}
