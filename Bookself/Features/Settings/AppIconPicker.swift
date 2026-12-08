import SwiftUI
import UIKit

/// 把用户的选择落到系统图标上。
///
/// 事实来源始终是 `UIApplication.shared.alternateIconName`：`setAlternateIconName`
/// 的 completion 不可靠（可能带回来系统弹窗链的错误，也可能永远不回调），
/// 所以不据它更新选中态，只在发出请求后轮询系统状态；也不拿
/// `supportsAlternateIcons` 当开关（它与实际能否切换并不一致）。
@MainActor
final class AppIconManager: ObservableObject {
    static let shared = AppIconManager()

    /// 当前系统真正在用的图标选项 id（"" = 棕色主图标）。
    @Published private(set) var currentID: String = ""
    /// 正在更换的目标选项 id；非 nil 时界面显示进度。
    @Published private(set) var pendingID: String?
    @Published private(set) var failureMessage: String?

    /// 发请求后的检查时间点（秒）。逐次放宽，最后一轮仍没落地才报错。
    private let checkDelays: [Double] = [2, 13, 25]
    private var checkTask: Task<Void, Never>?

    var isSwitching: Bool { pendingID != nil }

    /// 从系统读回真实状态。选中标记只认这个值，永远不做乐观更新。
    func refresh() {
        currentID = AppIconOption.id(forAlternateName: UIApplication.shared.alternateIconName)
    }

    func select(_ option: AppIconOption) {
        refresh()
        guard pendingID == nil, option.id != currentID else { return }
        failureMessage = nil
        pendingID = option.id
        apply(option, attempt: 0)
    }

    /// 从后台回到前台时重新同步。系统会挂起后台里的轮询任务，
    /// 不能因为「还在转圈」就让界面一直停在旧状态。
    func synchronizeAfterForeground() {
        refresh()
        guard let target = pendingID, currentID == target else { return }
        checkTask?.cancel()
        pendingID = nil
        failureMessage = nil
    }

    private func apply(_ option: AppIconOption, attempt: Int) {
        checkTask?.cancel()
        UIApplication.shared.setAlternateIconName(option.alternateName)
        let delay = checkDelays[min(attempt, checkDelays.count - 1)]
        checkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.verify(option, attempt: attempt)
        }
    }

    private func verify(_ option: AppIconOption, attempt: Int) {
        let actual = AppIconOption.id(forAlternateName: UIApplication.shared.alternateIconName)
        if actual == option.id {
            currentID = actual
            pendingID = nil
            failureMessage = nil
            return
        }
        if attempt + 1 < checkDelays.count {
            apply(option, attempt: attempt + 1)
        } else {
            currentID = actual
            pendingID = nil
            failureMessage = "图标没有更换成功，请稍后再试。"
        }
    }
}

/// 设置页的「应用图标」选块：棕色（主图标）/ 蓝色 / 四款 renders，带真实预览图。
struct AppIconPickerView: View {
    @ObservedObject private var manager = AppIconManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 六款图标：3 列 2 行，避免在 iPhone 宽度上把 64pt 图标挤出屏幕。
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
                spacing: 12
            ) {
                ForEach(AppIconOption.all) { option in
                    iconCell(option)
                }
            }
            if let failureMessage = manager.failureMessage {
                Text(failureMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
        .onAppear { manager.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { manager.synchronizeAfterForeground() }
        }
    }

    private func iconCell(_ option: AppIconOption) -> some View {
        let isCurrent = manager.currentID == option.id
        let isPending = manager.pendingID == option.id
        return Button {
            manager.select(option)
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Image(option.previewAsset)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    isCurrent ? Color.accentColor : Color.primary.opacity(0.12),
                                    lineWidth: isCurrent ? 2 : 0.5
                                )
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if isCurrent {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.accentColor)
                                    .offset(x: 4, y: 4)
                            }
                        }
                    if isPending {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.black.opacity(0.35))
                            .frame(width: 64, height: 64)
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                }
                .frame(width: 64, height: 64)
                Text(option.title)
                    .font(.caption)
                    .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }
        }
        .buttonStyle(.plain)
        .disabled(manager.isSwitching)
        .accessibilityLabel(option.title)
        .accessibilityIdentifier("appIcon.\(option.id.isEmpty ? "default" : option.id)")
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }
}
