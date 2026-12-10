# iOS 官方玻璃化报告（去除全部自建/仿玻璃）

- 日期：2026-12-10
- 范围：只改 `Bookself/Features/Reader/ReaderView.swift`、`SelectableReaderText.swift`、`ReaderCustomThemeView.swift`（阅读页 UI）。
- 约束遵守：不改数据 / 同步 / 分页 / 手势逻辑；不改 Android；未 git commit。
- 官方口径：iOS 26+ 一律用系统 Liquid Glass（`.glassEffect` / `GlassEffectContainer` / `.glassEffectID` / `.glassEffectTransition`）或直接使用系统控件；iOS 17–18 一律只用系统 `.regularMaterial` / `.ultraThinMaterial` / 系统控件默认外观。所有自建白色描边、白色高光层、仿玻璃多层阴影已移除。

## 1. 逐处对照表

| 位置（文件:行） | 旧：自建 / 仿玻璃 | 现：苹果官方方案 |
|---|---|---|
| `ReaderView.swift:766-783`（`contentsTabBar`） | 目录顶栏 `ReaderContentsGlassTabBar` / `ReaderContentsMaterialTabBar`：自建胶囊轨道 + `glassEffect` 或 `.regularMaterial` 轨道 + 0.75pt 描边 + 选中段自绘 accent 胶囊 + 段间分隔线（旧实现见 `git show HEAD`；前序 Tabs-Native 改动已移除符号） | `Picker("目录分类", selection:)` + `.pickerStyle(.segmented)`，与 Metrodo 同款系统分段控件。iOS 26 由系统自动渲染官方 Liquid Glass 分段；iOS 17–18 自动用系统默认分段外观。四段标题带数量（章节 19 / 高亮 2 / 笔记 / 书签 1），无任何自建玻璃/描边/分隔线。**本次复核为已达成状态，未再改。** |
| `ReaderView.swift:2447-2458`（`readerCircle`，顶部 chrome 关闭 / 书签 / 跳转来路） | `.background(.ultraThinMaterial, in: Circle())` 单独铺系统材质；无官方玻璃分支 | `.modifier(OfficialGlassCircle())`：iOS 26+ `.glassEffect(.regular.interactive(), in: Circle())`；iOS 17–18 `.ultraThinMaterial` 系统材质。无描边/高光/阴影。 |
| `ReaderView.swift:3044-3053`（`OfficialGlassCircle`） | 旧 `ReaderCircleGlass` 仅覆盖页脚圆钮；顶部 chrome 未走它 | 统一圆钮 modifier：iOS 26+ 系统 Liquid Glass，旧系统系统 `.ultraThinMaterial`；顶部 chrome 与页脚圆钮共用同一官方实现。 |
| `ReaderView.swift:2459-2470`（`readerGlassCircle`，页脚圆钮） | 引用私有 `ReaderCircleGlass`（iOS 26 `.glassEffect`，旧系统 material） | 引用 `OfficialGlassCircle`，行为不变但命名与顶部 chrome 统一；无自建高光/描边/阴影。 |
| `ReaderView.swift:3087-3103`（`ReaderMenuGlass`，阅读菜单 / 主题设定面板） | iOS 26 已有 `.glassEffect`；iOS 17–18 为 `.regularMaterial` **+ `.shadow(black 0.3, radius 18, y 8)` 仿玻璃阴影** | iOS 26+ 保留系统 `.glassEffect(.regular)` + `.glassEffectID("readerMenuPanel")` + `.glassEffectTransition(...)`（`GlassEffectContainer` 包裹）；iOS 17–18 只用系统 `.regularMaterial`，**删除额外阴影**。无自建高光/描边。 |
| `ReaderView.swift:1130-1138`（脚注弹窗 `footnotePopupView`） | `.regularMaterial` 圆角卡 + `.shadow(black 0.25, radius 24, y 10)` 仿玻璃投影 | `.modifier(OfficialGlassPanel(cornerRadius: 18))`：iOS 26+ 系统 `.glassEffect(.regular, in:)`；旧系统系统 `.regularMaterial`；无额外阴影。 |
| `ReaderView.swift:557`（重排提示胶囊） | `.background(.regularMaterial, in: Capsule())` | `.modifier(OfficialGlassCapsule())`：iOS 26+ 系统 `.glassEffect(.regular, in: Capsule())`；旧系统系统 material；无仿玻璃附加层。 |
| `ReaderView.swift:578`（阅读页 toast 胶囊） | `.background(.regularMaterial, in: Capsule())` | 同上 `OfficialGlassCapsule`。 |
| `ReaderView.swift:2320`（双页拖动章节提示胶囊） | `.background(.ultraThinMaterial, in: Capsule())` | 同上 `OfficialGlassCapsule`。 |
| `SelectableReaderText.swift:538-578`（正文选区菜单 `menuCard`） | `.regularMaterial` 圆角面板 **+ 白色 0.5pt `strokeBorder(Color.white.opacity(0.08))` + `.shadow(black 0.25, radius 22, y 10)`**，属于典型自建玻璃描边+高光+阴影组合 | `.modifier(OfficialGlassPanel(cornerRadius: ReaderTextMenu.cornerRadius))`：iOS 26+ 系统 Liquid Glass；iOS 17–18 系统 `.regularMaterial`；**删除白色描边与额外阴影**。仍保留 `.environment(\.colorScheme, .dark)`（系统深色外观，不是自建玻璃层）。 |
| `SelectableReaderText.swift:846-861`（正文 toast） | `.background(.regularMaterial, in: Capsule())` | `.modifier(OfficialGlassCapsule())`。 |
| `ReaderCustomThemeView.swift:161-179`（自订主题卡片） | `.regularMaterial` 圆角卡片（无描边/阴影，但 iOS 26 仍非 Liquid Glass） | `.modifier(OfficialGlassPanel(cornerRadius: cardCorner))`：iOS 26+ 系统 `.glassEffect`；旧系统系统 `.regularMaterial`。 |
| `ReaderView.swift:2241-2246`（顶部 chrome）＋ `2334-2355`（页脚左槽位） | 链接跳转后的返回钮显示在左上角 chrome（`arrow.uturn.backward`，`jumpBackStack` 非空时）；页脚左槽位只处理 `jumpBackAnchor` | 顶部 chrome 删除该返回钮；页脚左槽位统一：`jumpBackStack` 非空 → `jumpBack()`（label「回到链接跳转前的位置」）；否则 `jumpBackAnchor != nil` → `performJumpBack()`（label「回到这一批操作前的位置」）。两态互斥，不会同时出现两个钮。 |

### 1.1 全 App 其余位置审计（无自建玻璃）

| 位置 | 现状 | 归类 |
|---|---|---|
| `RootView.swift:24-38` | 系统 `TabView` / `tabItem`，iOS 26 由系统渲染底部 tab 玻璃 | 系统控件，保留 |
| `HomeView.swift:245-248`、`560` | 书封色调卡片 / accent 10% 胶囊 | 纯装饰填充，非玻璃 |
| `LibraryView.swift:422,567,657,1078`、`BooksTheme.swift:16` | `.tertiarySystemFill` 圆钮/筛选 chip/横幅 | 系统填充色，非玻璃 |
| `LibraryView.swift:589`、`BookDetailView.swift:182-191` | GeometryReader 量宽 / 顶部色调渐变背景 | 纯装饰，保留 |
| `BookDetailView.swift:271`、`AppIconPicker.swift:122` | 进度胶囊描边 / 选图标描边 | 内容边框，非玻璃 |
| `BooksTheme.swift:251,334` | 书封 `.shadow(black 0.18, r8, y4)` | 封面投影，纯装饰，保留 |
| `BooksTheme.swift:316-330` | 占位封面 `LinearGradient` + 左侧暗角渐变 | 封面绘制，纯装饰，保留 |
| `ReaderView.swift:2001-2021` | 翻页卡片阴影 / 深色主题白边抬升 | 页面卡片层次，非玻璃，保留 |
| `ReaderView.swift:1105,3200,3239,3265,3373` | `.quaternary` 系统语义填充的关闭/字号/翻页/自订按钮 | 系统填充，非玻璃 |
| `ReaderSyncCoordinator.swift:1412` | `.quaternary` 胶囊按钮 | 系统填充，非玻璃 |

结论：`Bookself/` 下所有 `.regularMaterial` / `.ultraThinMaterial` / `glassEffect` 出现点均已收敛到 `OfficialGlassCircle` / `OfficialGlassCapsule` / `OfficialGlassPanel` / `ReaderMenuGlass` 四个官方封装；没有任何 `.background(material)` 再叠加自建描边、渐变高光或仿玻璃阴影。

## 2. 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath DerivedDataAgentNoFakeGlass \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：**`** BUILD SUCCEEDED **`**（Xcode 26.3，iPhone 17 Pro / iOS 26.3，Debug；退出码 0）。构建产物已安装到该模拟器并实际走查。

## 3. 模拟器截图

均来自 `xcrun simctl io 338E8B41-4BDC-413F-AD40-1103763BDC6E screenshot`（1206×2622）：

| 截图 | 内容 |
|---|---|
| `docs/screenshots/official-glass-contents-light.png` | 目录面板浅色：系统分段「章节 19 / 高亮 2 / 笔记 / 书签 1」，列表正常 |
| `docs/screenshots/official-glass-contents-dark.png` | 目录面板深色：列表底色采样 (28,28,30)，确认深色生效 |
| `docs/screenshots/official-glass-reader-light.png` | 阅读页浅色 + 顶部圆钮 / 页脚「更多」圆钮 |
| `docs/screenshots/official-glass-reader-dark.png` | 阅读页深色 + 圆钮玻璃 |
| `docs/screenshots/official-glass-reader-menu-light.png` | 「更多」菜单浅色（系统 Liquid Glass 面板） |
| `docs/screenshots/official-glass-reader-menu-dark.png` | 「更多」菜单深色 |
| `docs/screenshots/official-glass-settings-panel-dark.png` | 「主题与设定」深色玻璃面板 |
| `docs/screenshots/official-glass-footer-back-dark.png` | 目录跳章后：页脚**左下角**返回钮（AX label「回到链接跳转前的位置」），顶部 chrome 无返回钮 |

交互验证（AX 实测）：

- 目录分段为单个 `AXTabGroup`，标题 OCR 为「章节 19 高亮 2 笔记 书签 1」。
- 从目录点「第一章 革命事由」跳到 61/545 后，AX 树里顶部只有「关闭阅读页」「添加本页书签」，页脚左槽位出现 `AXButton`「回到链接跳转前的位置」@ (1341, 821, 37, 37)；点击后回到 10/545，该钮消失，顶部仍无返回钮。

## 4. 限制

- 本机 `simctl runtimes` 只有 iOS 26.3，iOS 17–18 分支仅通过编译（`IPHONEOS_DEPLOYMENT_TARGET=17.0`）与代码审计验证，未在 iOS 17/18 模拟器截图。
- 截图仅覆盖 iPhone 17 Pro 竖屏；iPad 双页布局未重新截图（本次改动为玻璃材质替换与页脚返回钮位置，不影响分页/手势逻辑）。
- 模拟器外观在测试期间临时切到深色，结束后已恢复为浅色 / `bookself.appearanceMode=light`；模拟器未 boot / kill。
