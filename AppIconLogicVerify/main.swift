import Foundation

// 独立回归测试：直接编译真实的 AppIconModel.swift，不需要 Xcode、不需要模拟器。
// 图标选择只依赖「系统报告的真实状态」，这一层是纯映射，必须在这里守住。

var failures = 0
func expect(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    } else {
        print("ok: \(message)")
    }
}

// 1) 选项表：棕色主图标 + 五款备选，键与 Info.plist 的 CFBundleAlternateIcons 一致
let ids = AppIconOption.all.map(\.id)
expect(ids == ["", "IconBlue", "01_black_bg_brown", "02_black_bg_blue",
               "03_brown_bg_brown", "04_blue_bg_blue"],
       "选项顺序与键：原棕/原蓝/四张 renders，实际 \(ids)")
expect(AppIconOption.all.map(\.title) == ["棕色", "蓝色", "黑底棕色", "黑底蓝色", "棕底棕色", "蓝底蓝色"],
       "显示名六款，实际 \(AppIconOption.all.map(\.title))")
expect(Set(AppIconOption.all.map(\.previewAsset)).count == AppIconOption.all.count,
       "每个选项有独立的预览图")
expect(AppIconOption.all.count == 6, "六款图标，实际 \(AppIconOption.all.count)")
expect(AppIconOption.all.filter { !$0.id.isEmpty }.count == 5, "五款备选")

// 2) 系统状态 -> 选项 id。alternateIconName == nil 表示棕色主图标
expect(AppIconOption.id(forAlternateName: nil) == "", "nil 映射到棕色主图标")
expect(AppIconOption.id(forAlternateName: "IconBlue") == "IconBlue", "IconBlue 映射到原蓝色")
for option in AppIconOption.all where !option.id.isEmpty {
    expect(AppIconOption.id(forAlternateName: option.id) == option.id,
           "\(option.title) 的备选名映射到自身")
}
// 旧版本的棕色备选名如今就是主图标本身，不能再造出不存在的选中项
expect(AppIconOption.id(forAlternateName: "IconBrown") == "", "旧 IconBrown 名称映射到棕色主图标")
expect(AppIconOption.id(forAlternateName: AppIconOption.legacyBrownAlternateName) == "",
       "legacyBrownAlternateName 与旧键一致并映射到棕色")
// 未知的备选名（旧版本残留 / 手工改包）不能假装选中某个选项，退回棕色
expect(AppIconOption.id(forAlternateName: "IconLegacy") == "", "未知备选名退回棕色")

// 3) 选项 id -> 传给 setAlternateIconName 的名字（棕色主图标必须传 nil，不能传空串）
expect(AppIconOption.alternateName(forID: "") == nil, "棕色主图标传 nil")
for option in AppIconOption.all where !option.id.isEmpty {
    expect(AppIconOption.alternateName(forID: option.id) == option.id,
           "\(option.title) 传给系统的是自身 id")
}
expect(AppIconOption.alternateName(forID: "IconBrown") == nil, "旧 IconBrown id 退回主图标")
expect(AppIconOption.alternateName(forID: "IconLegacy") == nil, "未知 id 传 nil")

// 4) 往返一致
for option in AppIconOption.all {
    expect(AppIconOption.id(forAlternateName: option.alternateName) == option.id,
           "往返一致：\(option.title)")
}

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
