import Foundation

/// 一个可切换的应用图标选项。
///
/// 棕色是系统主图标（`alternateIconName == nil`），其余五款是备选。
/// iOS 只允许在安装包内预置的图标之间切换（不能在运行时选图或上传），
/// 所以这里全部是静态选项：`id` 为空表示主图标，其余与 Info.plist
/// `CFBundleIcons.CFBundleAlternateIcons` 的键、bundle 根散 PNG 文件名一一对应。
struct AppIconOption: Identifiable, Equatable {
    let id: String
    let title: String
    let previewAsset: String

    /// 传给 `UIApplication.setAlternateIconName(_:)` 的名字；棕色主图标必须传 nil。
    var alternateName: String? { AppIconOption.alternateName(forID: id) }

    /// 新增四款直接用 renders 源文件名做稳定 id，避免中文名/顺序变化造成映射漂移。
    static let all: [AppIconOption] = [
        AppIconOption(id: "", title: "棕色", previewAsset: "AppIconPreviewBrown"),
        AppIconOption(id: "IconBlue", title: "蓝色", previewAsset: "AppIconPreviewBlue"),
        AppIconOption(id: "01_black_bg_brown", title: "黑底棕色", previewAsset: "AppIconPreview_01_black_bg_brown"),
        AppIconOption(id: "02_black_bg_blue", title: "黑底蓝色", previewAsset: "AppIconPreview_02_black_bg_blue"),
        AppIconOption(id: "03_brown_bg_brown", title: "棕底棕色", previewAsset: "AppIconPreview_03_brown_bg_brown"),
        AppIconOption(id: "04_blue_bg_blue", title: "蓝底蓝色", previewAsset: "AppIconPreview_04_blue_bg_blue"),
    ]

    /// 旧版本曾把棕色声明成备选图标 `IconBrown`。升级后棕色已经是主图标，
    /// 这个残留名字（以及任何未知名字）都映射到棕色主图标 `""`，
    /// 不再造出不存在的选中态。
    static let legacyBrownAlternateName = "IconBrown"

    /// `alternateIconName` → 选项 id。nil / 旧棕色 / 未知残留都表示棕色主图标。
    static func id(forAlternateName name: String?) -> String {
        guard let name,
              !name.isEmpty,
              all.contains(where: { $0.id == name }) else { return "" }
        return name
    }

    /// 选项 id → 传给系统的名字。棕色主图标与未知 id 都返回 nil，
    /// 空串传给 `setAlternateIconName` 会被系统当成一个不存在的图标。
    static func alternateName(forID id: String) -> String? {
        guard !id.isEmpty, all.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    static func option(for id: String) -> AppIconOption {
        all.first(where: { $0.id == id }) ?? all[0]
    }
}
