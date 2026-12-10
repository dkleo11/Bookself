# iOS 官方玻璃最终状态审查（只读）

- 日期：2026-12-10 20:35 CST
- 审查对象：当前工作区（`ReaderView.swift` mtime 20:37、`SelectableReaderText.swift` / `ReaderCustomThemeView.swift` mtime 18:57）玻璃相关代码，以及 `docs/AGENT-IOS-OFFICIAL-GLASS-REPORT.md`（19:13）、`docs/REVIEW-IOS-OFFICIAL-GLASS.md`（19:55）之后的改动。
- 范围限定：**只审玻璃**。`ReaderView.swift` 20:14 之后的 `jumpBackHistory` / `ReaderPageLogic.JumpBackEntry` 返回栈改动由另一代理在改，未评价其行为正确性，只确认它没有触碰玻璃封装。
- 约束遵守：未修改任何源码/测试/工程文件；未 `git commit`；未 boot/kill 模拟器；唯一写入本文件。构建产物写到 `/tmp/DDReviewGlassFinal`，不进入仓库。
- **并发编辑提示**：`ReaderView.swift`（20:37）与 `ReaderSyncCoordinator.swift`（21:00）在审查期间仍被其他代理改动，本文行号以 20:44 的快照为准；玻璃四个封装的内容在 19:55 审查后未变，仅整体行号随返回栈/同步改动漂移 ±数行。

## 0. 结论摘要

- **P0：无**。当前工作区编译通过；全仓库无自建仿玻璃；iOS 26 / 旧系统分支均为官方 API；目录四分段是系统 `Picker(.segmented)`；未发现玻璃叠加。
- **P1：2 项（证据/平台覆盖缺口，不推翻口径结论）**
  1. iOS 17–18 无运行时验证（本机只有 iOS 26.3 runtime），且旧系统分支删掉阴影后，圆钮在纯白页面上的对比度未实测。
  2. 三个曾删自绘描边/阴影的面中，只有正文选区菜单补了 after 截图；脚注弹窗、自订主题面板、toast 胶囊仍无 after 截图。
- **P2：5 项**，见 §6。
- **验收结论：通过（玻璃口径）**。四项硬指标——全仓库无自建玻璃、iOS 26 走官方 `.glassEffect`/系统控件、iOS 17–18 只用官方 material/系统控件、目录四分段为系统 Picker、无玻璃叠加——在当前代码与截图上均成立。P1 是覆盖度补证项，不是口径回退。

## 1. 全仓库自建玻璃扫描

执行：

```bash
grep -rnE "material|Material|glassEffect|GlassEffect|blur\(|UIBlurEffect|UIVisualEffectView|visualEffect" --include=*.swift Bookself
```

运行时代码里 material / glass token 只有 **9 行，全部在 `ReaderView.swift` 的四个官方封装内部**：

| 行 | 内容 | 归属 |
|---|---|---|
| 3056 | `content.glassEffect(.regular.interactive(), in: Circle())` | `OfficialGlassCircle`（iOS 26 分支） |
| 3058 | `content.background(.ultraThinMaterial, in: Circle())` | `OfficialGlassCircle`（iOS 17–18 分支） |
| 3069 | `content.glassEffect(.regular, in: Capsule())` | `OfficialGlassCapsule`（iOS 26） |
| 3071 | `content.background(.regularMaterial, in: Capsule())` | `OfficialGlassCapsule`（旧系统） |
| 3085 | `content.glassEffect(.regular, in: shape)` | `OfficialGlassPanel`（iOS 26） |
| 3087 | `content.background(.regularMaterial, in: shape)` | `OfficialGlassPanel`（旧系统） |
| 3104–3106 | `.glassEffect(.regular, in: shape)` + `.glassEffectID("readerMenuPanel", in:)` + `.glassEffectTransition(...)` | `ReaderMenuGlass`（iOS 26） |
| 3111 | `content.background(.regularMaterial, in: shape)` | `ReaderMenuGlass`（旧系统，当前 3108） |

- `Bookself/` 下（43 个 Swift 文件）其余位置 **0 处** `Material` / `glassEffect`；`SelectableReaderText.swift:579`、`ReaderCustomThemeView.swift:10` 只是注释文本。
- 全仓库 **0 处** `.blur(` / `UIBlurEffect` / `UIVisualEffectView` / `.visualEffect`。
- 旧符号 `ReaderCircleGlass`、`ReaderContentsGlassTabBar`、`ReaderContentsMaterialTabBar` 已无定义也无引用（grep 0 命中），只剩 `ReaderView.swift:767` 一处说明性注释提到 "Metro"。
- 自建描边/高光/阴影是否与 material 混搭：**没有**。所有 material 都只出现在 `background(material, in: shape)` 或 `glassEffect` 单行里，周围没有任何 `strokeBorder` / 白色高光层 / 额外 `.shadow`。

### 1.1 保留项复核（均非玻璃）

| 位置 | 内容 | 判定 |
|---|---|---|
| `BooksTheme.swift:251,334` | 书封 `.shadow(black 0.18, r8, y4)` | 封面投影，非玻璃 |
| `BooksTheme.swift:316–330` | 封面 `LinearGradient` + 左上暗角 | 不透明封面绘制，非玻璃 |
| `BooksTheme.swift:350/395/414` | 封面上的 `.white.opacity(0.35)` 细线与 `.black.opacity` 胶囊 | 封面文字底衬，非玻璃 |
| `BookDetailView.swift:185` | 顶部色调 `LinearGradient` 渐隐到 `systemBackground` | 不透明装饰背景，非玻璃 |
| `ReaderView.swift:2022,2035,2038` | 翻页卡片：底色 + 深色拖动时 9% 白填充 + 0.10 白 0.6pt 细边 | 非 material 的卡片抬升，见 P2-2 |
| `ReaderView.swift:2380–2381` | 进度条 `Capsule().fill(.primary.opacity(0.16/0.55))` | 控件轨道/进度，非玻璃 |
| `ReaderView.swift:1895,2084` | 菜单/自订主题的 `Color.black.opacity(0.6)` 遮罩 | 遮罩层，非玻璃，见 P2-3 |
| `ReaderView.swift:3393`、`SelectableReaderText.swift:621`、`AppIconPicker.swift:122`、`BookDetailView.swift:271`、`HomeView.swift:501/504` | 主题 swatch / 选区手柄 / 图标选中框 / 进度胶囊 / 书封描边 | 内容选择边框，非玻璃 |
| `ReaderView.swift:3002/3008` | `Color(uiColor: .systemBackground)` | 页面底色，非玻璃 |

结论：**全仓库没有自建仿玻璃残留**；唯一的模糊/半透明来源是系统的 `glassEffect` 与 `.ultraThinMaterial` / `.regularMaterial`。

## 2. 版本分支与官方性

- `OfficialGlassCircle`（`ReaderView.swift:3052`）：iOS 26 `.glassEffect(.regular.interactive(), in: Circle())`；否则 `.ultraThinMaterial`。
- `OfficialGlassCapsule`（`:3065`）：iOS 26 `.glassEffect(.regular, in: Capsule())`；否则 `.regularMaterial`。
- `OfficialGlassPanel`（`:3078`）：iOS 26 `.glassEffect(.regular, in: shape)`；否则 `.regularMaterial`。
- `ReaderMenuGlass`（`:3095`）：iOS 26 `.glassEffect` + `glassEffectID` + `glassEffectTransition`；否则仅 `.regularMaterial`（旧 `.shadow(black 0.3, r18, y8)` 已删）。
- 菜单/设定面板由 `readerMenus`（`:1878–1883`）在 iOS 26 才套 `GlassEffectContainer(spacing: 0)`，旧系统直接渲染 `readerMenuLayers`，不伪造容器。
- Deployment target 17.0，两个 `#available(iOS 26.0, *)` 分支都参与类型检查；每个 surface 二选一，**同一视图不会既 glassEffect 又 material**。
- 使用点：`557` / `578` / `1140` / `2338`（胶囊+面板）、`2473` / `2485`（圆钮）、`3140` / `3229`（菜单面板）、`SelectableReaderText.swift:577`（选区菜单）、`:854`（toast）、`ReaderCustomThemeView.swift:179`（自订主题卡片）。全部落在四个封装或 `ReaderMenuGlass`。

## 3. 目录四分段

`contentsTabBar`（`ReaderView.swift:774–785`）：

```swift
Picker("目录分类", selection: contentsTabBinding()) {
    ForEach(ReaderContentsTab.allCases) { tab in
        Text(contentsTabTitle(tab, count: tabs.count(for: tab)))
            .tag(tab)
            .accessibilityLabel(tab.accessibilityLabel(count: tabs.count(for: tab)))
    }
}
.pickerStyle(.segmented)
```

- `ReaderContentsTab` 恰为 4 个 case（`ReaderView.swift:48`：chapters/highlights/notes/bookmarks），所以是**系统四分段 Picker**，无自建轨道/描边/分隔线/选中胶囊。
- 与上次审查相比的当前状态变化：数量改为**常显含 0**（`segmentTitle(count:)` ＝ `"\(title) \(max(count, 0))"`，`:96–99`），VoiceOver 用 `accessibilityLabel(count:)`（`:89`，「章节，暂无内容」），此前 P2「0 被隐藏 + 无障碍文案退化」已修。
- 新截图 `official-glass-contents-zero-light.png`（20:19）实测四段为「章节 19 / 高亮 2 / 笔记 0 / 书签 1」，轨道浅灰、选中段白色胶囊、无段间竖线——系统 segmented 外观；空分类仍可点（`isSelectable` 恒 true，`ReaderContentsTabTests` 覆盖）。
- `SettingsView.swift:93` 的「外观」也是 `.pickerStyle(.segmented)` 系统控件。

## 4. 是否玻璃叠加

- 每个玻璃面只挂**一次** modifier（圆钮/胶囊/面板/菜单），没有「material 底 + glassEffect 面」的双层结构。
- 每个封装内是 `if #available` 二选一，不存在 iOS 26 分支再叠 material 的代码。
- `GlassEffectContainer` 只包菜单浮层与设定面板两个 `readerMenuLayers`，二者用同一 `glassEffectID` / namespace，属官方 morph 用法，不是叠两层玻璃。
- 圆钮（`readerCircle` / `readerGlassCircle`）在 `footerBand` 上一次性绘制，无额外 `.background(material)`。
- 唯一的层叠是「面板 + 黑 0.6 遮罩」（遮罩不是玻璃）与「菜单在上、页脚按钮在下」的空间覆盖，代码层不存在重复模糊。

## 5. 证据与复核

### 5.1 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -derivedDataPath /tmp/DDReviewGlassFinal \
  -destination 'generic/platform=iOS Simulator' build
```

结果：**`** BUILD SUCCEEDED **`**（20:39，工作区当时包含 ReaderView 20:37 的在改返回栈代码与全部玻璃封装）。20:44 与 21:00 的复跑失败，错误全部落在 `ReaderSyncCoordinator.swift:843-895`（`passiveState` 未定义）——那是另一代理 21:00:54 正在编辑的同步代码，与玻璃无关；并发编辑期间构建结果不稳定，不能据此判玻璃回退。未运行单测（需要 boot 模拟器，本次禁止）。

### 5.2 截图

| 文件 | 时间 | 覆盖 |
|---|---|---|
| `official-glass-reader-light.png` / `-dark.png` | 19:03 / 19:07 | 阅读页顶部圆钮 + 页脚「更多」 |
| `official-glass-reader-menu-light.png` / `-dark.png` | 19:04 / 19:08 | 更多菜单面板 |
| `official-glass-settings-panel-dark.png` | 19:10 | 主题与设定玻璃面板 |
| `official-glass-contents-light.png` / `-dark.png` | 19:04 / 19:08 | 目录面板（旧版数量，无 0） |
| `official-glass-footer-back-dark.png` | 19:09 | 页脚左下返回钮（返回栈相关，仅确认其为玻璃圆钮） |
| `official-glass-contents-zero-light.png` | **20:19** | 四段含 0 的系统分段 |
| `official-glass-fix-selection-menu-light.png` | **20:20** | 正文选区菜单（原自绘白描边/阴影位置） |

- 视觉实测：选区菜单为深色半透明系统材质，**无白描边、无顶部高光带、无强投影**；圆钮为系统材质平面圆，无描边/内高光/仿玻璃阴影。
- 仍缺 after 截图：脚注弹窗（`:1140`）、自订主题面板（`ReaderCustomThemeView.swift:179`）、toast / 双页提示胶囊（`557/578/2338`、`SelectableReaderText.swift:854`）。

## 6. P0 / P1 / P2

### P0（阻断）

无。

### P1（本版建议补齐）

1. **iOS 17–18 仅编译验证，浅色白底圆钮对比度未实测**。本机只有 iOS 26.3 runtime，旧分支只靠 `#available` 类型检查；`OfficialGlassCircle` 回退到 `.ultraThinMaterial` 且按新口径删掉了阴影与描边，在纯白书页上可能只剩近白色圆盘（截图 `official-glass-reader-light.png` 中圆钮为不透明白圆）。属可读性/可发现性风险，需 iOS 17 或 18 模拟器（或真机）实测浅/深两态。
2. **脚注弹窗、自订主题面板、toast 胶囊仍无 after 截图**。这三处都从「material/阴影」换成了官方封装（`:1140`、`ReaderCustomThemeView.swift:179`、`557/578/2338`、`SelectableReaderText.swift:854`），代码已改但视觉验收链缺这三组；选区菜单已在 20:20 补齐。

### P2（记录，不阻断）

1. **性能无测量**：全仓库已无自建 blur/多层渐变玻璃，模糊全部来自系统；但没有 Instruments 数据支撑「无掉帧」。
2. **翻页卡片的白色抬升层处在口径边界**：`ReaderView.swift:2035/2038` 在深色主题拖动时叠 9% 白填充 + 0.6pt 白描边。它不是 material（卡片底色为不透明主题色），按「玻璃」口径不算违规，但视觉上确实是自绘亮边；若后续要求「零自绘高光」需单独确认是否保留。
3. **黑 0.6 遮罩是自绘层**（`:1895`、`:2084`），非玻璃，但与 iOS 26 系统 dimming 不一致；本次不改。
4. **iPad 双页未截图**：玻璃位置由 `ReaderFooterLayout` 常量决定，代码正确，运行时未验收。
5. **`OfficialGlassPanel` 在 iOS 26 上仍靠 `.environment(\.colorScheme, .dark)` 强制深色**（`SelectableReaderText.swift:581`）：Liquid Glass 的色调自适应与强制 colorScheme 的交互只在浅色页面截图验证过一次，未覆盖深色页面/不同壁纸；如出现浅色玻璃配白字需复查。

## 7. 逐项验收

| 验收项 | 结论 | 依据 |
|---|---|---|
| 全仓库无自建仿玻璃 | **达成** | 9 处 material/glass token 全在 4 个官方封装；0 处 blur/UIVisualEffectView；无 material+描边/高光/阴影组合 |
| iOS 26 走官方 `.glassEffect`/系统控件 | **达成（代码+多面截图）** | 4 个封装均 `.glassEffect`，菜单用 `GlassEffectContainer`/`glassEffectID`；TabView/Picker/List 均系统控件 |
| iOS 17–18 只用官方 material | **代码达成，运行时未验** | `.ultraThinMaterial`/`.regularMaterial` + 系统 Picker；仅编译（P1-1） |
| 无玻璃/material 混搭叠加 | **达成** | 每个 surface 单 modifier、`#available` 二选一；无双层 material |
| 目录四分段为系统 Picker(.segmented) | **达成** | `Picker` + `.pickerStyle(.segmented)`，4 case；截图确认系统轨道/选中胶囊 |
| 数量显示（含 0）与无障碍 | **达成** | `segmentTitle` 常显含 0；`accessibilityLabel(count:)` 已挂回控件并有测试 |
| 视觉证据完整度 | **部分** | 选区菜单已补；脚注/自订主题/toast 缺（P1-2） |
| 构建 | **达成（玻璃代码）** | 20:39 BUILD SUCCEEDED（ReaderView 20:37 版本）；21:00 失败仅因并发编辑 `ReaderSyncCoordinator` |

## 8. 复跑命令

```bash
grep -rnE "material|Material|glassEffect|GlassEffect|blur\(|UIBlurEffect|UIVisualEffectView" --include=*.swift Bookself
grep -rn ".blur(" --include=*.swift Bookself        # 0 命中
xcodebuild ... -destination 'generic/platform=iOS Simulator' build   # BUILD SUCCEEDED
```

## 9. 限制

- 未 boot 模拟器，未重拍任何截图，未跑单测。
- iOS 17/18 runtime 缺失，旧系统外观无法运行验证。
- 返回栈相关 `jumpBackHistory` 改动未审（另一代理进行中）；本次只确认上述改动没有触及四个玻璃封装与 `contentsTabBar`。
