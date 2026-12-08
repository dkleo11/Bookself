# 应用图标切换（iOS 事实源）

设置页提供六款系统图标：**棕色是系统主图标**（`AppIcon.appiconset`，
`alternateIconName == nil`），其余五款是备选——原蓝色、黑底棕色、黑底蓝色、棕底棕色、蓝底蓝色。
点一下立即更换桌面图标，重启后保留。iOS 只允许在安装包内**预置**的图标之间切换，
不能运行时选图或上传，所以全部选项随包打包。

## 文件

| 路径 | 作用 |
|---|---|
| `Bookself/Features/Settings/AppIconModel.swift` | 纯映射：六项选项表、`alternateIconName` ↔ 选项 id（可脱离 Xcode 单测） |
| `Bookself/Features/Settings/AppIconPicker.swift` | `AppIconManager`（切换 + 轮询系统状态）+ 设置页选块 |
| `Bookself/Features/Settings/SettingsView.swift` | `iconSection` 与一行调用 |
| `Info.plist`（仓库根） | `CFBundleIcons` / `CFBundleIcons~ipad` 的 `CFBundleAlternateIcons`（5 个键）；其余键仍由 `GENERATE_INFOPLIST_FILE` 生成并合并 |
| `project.yml` | App target 增加一行 `INFOPLIST_FILE: Info.plist`；`ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon` |
| `Bookself/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png` | **棕色**主图标（用户原图 `Bookself_Icon_brown.png`，像素级一致） |
| `Bookself/Resources/AppIcons/*.png` | 5 个 bundle 根散 PNG：`IconBlue`、`01_black_bg_brown`、`02_black_bg_blue`、`03_brown_bg_brown`、`04_blue_bg_blue`；文件名 = plist 键 |
| `Bookself/Resources/Assets.xcassets/AppIconPreview*.imageset` | 6 张设置页预览（appiconset 不能给 `Image()` 用） |
| `tools/generate_app_icons.py` | 从两张原图 + 四张 renders 生成图标/预览；新增四款 id 直接用 renders 源文件名 |
| `AppIconLogicVerify/` | `./AppIconLogicVerify/run.sh`，纯逻辑回归（不需要模拟器） |

## 选项与稳定映射

| 中文名 | id / plist 键 | 来源文件 |
|---|---|---|
| 棕色（默认） | `""`（主图标，传 nil） | `Bookself_Icon_brown.png` |
| 蓝色 | `IconBlue`（沿用旧键，升级保留已选蓝） | `Bookself_Icon_blue.png` |
| 黑底棕色 | `01_black_bg_brown` | `renders/01_black_bg_brown.png` |
| 黑底蓝色 | `02_black_bg_blue` | `renders/02_black_bg_blue.png` |
| 棕底棕色 | `03_brown_bg_brown` | `renders/03_brown_bg_brown.png` |
| 蓝底蓝色 | `04_blue_bg_blue` | `renders/04_blue_bg_blue.png` |

## 关键行为

- 事实来源是 `UIApplication.shared.alternateIconName`，`setAlternateIconName` 的 completion
  一律忽略（它可能带回来系统弹窗链的错误，也可能不回调）；请求发出后 2s / 13s / 25s
  轮询三次，仍未落地才显示「图标没有更换成功，请稍后再试。」
- 不用 `supportsAlternateIcons` 当开关；选中标记只认系统状态，不做乐观更新。
- `nil` → 棕色主图标 `""`；其余五款 id 各自映射到同名备选。
- 旧版本的棕色备选名 `IconBrown`（以及任何未知残留）都映射到棕色主图标 `""`，**不会
  出现不存在的选中项**。升级前选了棕色的用户，升级后看到的仍是棕色且选中态正确。
- 切换回棕色传 `nil`（不是空串）；空串会被系统当成一个不存在的图标。

## 图像处理

- 六张源图都是 1024×1024 RGBA，**alpha 全 255、四角不透明**：不做抠图或改色，
  iOS 侧原图直接打包，系统自己套圆角蒙版；renders 的满幅底色和构图原样保留。
- 内容包围盒（阈值 min(RGB) < 240）：蓝色 653×464，棕色 655×465；四张 renders 因
  满幅底色不同，包围盒只用于资源核对，不做裁切。
- `generate_app_icons.py` 校验：主图标与棕色原图、5 个备选与各自源图逐像素差 0；
  6 张 256px 预览分别与源图缩放后逐像素差 0。

## 验证

```bash
./AppIconLogicVerify/run.sh                      # 29 项断言，纯逻辑
python3 tools/generate_app_icons.py              # 默认读取 bookself making 下 2 原图 + renders

# 只编译 Asset Catalog，验证主图标 / 六张预览资源（不需要模拟器）
xcrun actool Bookself/Resources/Assets.xcassets --compile /tmp/bookself-icons \
  --platform iphonesimulator --minimum-deployment-target 17.0 \
  --app-icon AppIcon --output-partial-info-plist /tmp/bookself-icons/partial.plist
```

已验（本轮）：
- `AppIconLogicVerify` **ALL PASS**（29 项）：六款顺序/中文名、五款备选名一一映射、
  `nil` 与旧 `IconBrown` 都落到棕色主图标、六款往返一致。
- 生成资源像素核对：主图标 + 5 个备选 + 6 张预览与各自源图差 0。
- `xcodegen generate` + `xcodebuild build` 均成功；产物 `Info.plist` 的 iPhone / iPad
  `CFBundleAlternateIcons` 都是 5 个键（`IconBlue` + 四张 renders），`CFBundlePrimaryIcon`
  是 `AppIcon`；bundle 根正好 5 张备选 PNG；`Assets.car` 含 6 张预览。
- 编译后的 `AppIcon60x60@2x` / `AppIcon76x76@2x~ipad` 与棕色原图缩放后平均差 <0.6（重采样误差）。

待验（真机/模拟器，需协调后执行）：六款逐一选中 → 回桌面看图标是否真的换、杀掉重启后保留、
切回棕色；升级覆盖安装后旧蓝色用户保持蓝、旧棕色用户落到棕色主图标；连续切换两次
（iOS 26 模拟器 `lsd` 有一次性 token，第二次可能失败，`launchctl kickstart -k user/501/com.apple.lsd` 后再试）。
