import SwiftUI

/// 直接枚举一台 SMB 服务器上可用的共享，避免用户必须先知道共享名才能浏览。
///
/// 服务端实现见 `SMBClient.listShares(settings:password:)`：它内部连 IPC$ 跑
/// shareEnum，不会打断正在用于读书的共享连接。这里只负责选择，保存仍由
/// `ServerProfileEditorView` 统一写回。
struct ServerSharePickerView: View {
    let settings: ServerSettings
    let password: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var shares: [RemoteShare] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// 只接受最新一次加载的结果（重试/返回时可能并发）。
    @State private var loadToken = 0

    private var endpoint: String {
        let host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "尚未填写服务器地址" }
        let port = settings.port == 0 ? 445 : settings.port
        return port == 445 ? "smb://\(host)" : "smb://\(host):\(port)"
    }

    var body: some View {
        List {
            Section {
                if isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取共享列表…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Button("重新读取") {
                            Task { await load() }
                        }
                        .font(.footnote)
                    }
                    .padding(.vertical, 4)
                } else if shares.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("没有可选的共享", systemImage: "externaldrive")
                            .font(.subheadline.weight(.medium))
                        Text("服务器没有向这个账号公开任何共享；可以直接在表单里手动填写共享名。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(shares) { share in
                        Button {
                            onSelect(share.name)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive")
                                    .font(.system(size: 18))
                                    .foregroundStyle(BooksTheme.accent)
                                    .frame(width: 26)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(share.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    if !share.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(share.comment)
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text(endpoint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textCase(nil)
            } footer: {
                Text("选中共享后会回填到服务器表单；随后可再点「浏览共享文件夹…」选择图书文件夹。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("选择共享")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
        }
        .refreshable {
            await load()
        }
        .task {
            await load()
        }
    }

    private func load() async {
        loadToken += 1
        let token = loadToken
        isLoading = true
        errorMessage = nil
        defer { if token == loadToken { isLoading = false } }

        do {
            let listed = try await SMBClient(settings: settings, password: password).listShares()
            guard !Task.isCancelled, token == loadToken else { return }
            shares = listed
        } catch {
            guard !Task.isCancelled, token == loadToken else { return }
            shares = []
            errorMessage = error.localizedDescription
        }
    }
}

#Preview {
    NavigationStack {
        ServerSharePickerView(
            settings: {
                var settings = ServerSettings()
                settings.host = "192.168.1.20"
                settings.username = "leo"
                return settings
            }(),
            password: "",
            onSelect: { _ in }
        )
    }
}
