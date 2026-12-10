import SwiftUI

/// 设置 › 软件更新：自动检查开关（默认开）、立即检查、就地状态行。
///
/// 软件源与发布页地址硬编码为官方地址（与 Lietae 一致），设置里不提供修改入口。
struct UpdateSettingsSection: View {
    @AppStorage(UpdateDefaults.autoCheck) private var autoCheck = true

    @ObservedObject private var checker = UpdateChecker.shared
    @State private var isManualChecking = false
    @State private var manualMessage: String?
    @State private var manualMessageIsError = false

    var body: some View {
        Section {
            Toggle("自动检查更新", isOn: $autoCheck)
                .tint(BooksTheme.accent)

            Button {
                runManualCheck()
            } label: {
                HStack(spacing: 8) {
                    if isManualChecking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(BooksTheme.accent)
                    }
                    Text(isManualChecking ? "正在检查…" : "立即检查更新")
                    Spacer()
                }
            }
            .disabled(isManualChecking)

            Text(statusText)
                .font(.footnote)
                .foregroundStyle(statusIsError ? .red : .secondary)
        } header: {
            Text("软件更新")
        } footer: {
            Text("开启后每次打开 App 会自动检查新版本，发现更新只提示一次（同一版本只提示一次）；只提示，不会自动下载或安装。")
        }
    }

    // MARK: - 状态

    private var statusText: String {
        if let manualMessage { return manualMessage }
        return checker.lastOutcome ?? "尚未检查过更新。"
    }

    private var statusIsError: Bool {
        manualMessage != nil && manualMessageIsError
    }

    // MARK: - 立即检查

    private func runManualCheck() {
        guard !isManualChecking else { return }
        isManualChecking = true
        manualMessage = nil
        manualMessageIsError = false
        Task { @MainActor in
            let result = await checker.checkNow()
            isManualChecking = false
            switch result {
            case .upToDate(let current):
                manualMessage = "已是最新版本（\(current)）。"
                manualMessageIsError = false
            case .alreadyNotified(let version):
                manualMessage = "新版本 \(version) 此前已提示过。"
                manualMessageIsError = false
            case .prompted:
                // 更新弹窗由根视图弹出，这里不重复反馈。
                manualMessage = nil
            case .failed(let message):
                manualMessage = message
                manualMessageIsError = true
            }
        }
    }
}

#Preview {
    Form {
        UpdateSettingsSection()
    }
}
