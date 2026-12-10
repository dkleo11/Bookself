# iOS 官方玻璃改造与返回钮迁移审查（只读）

- 日期：2026-12-10
- 审查对象：`Bookself/Features/Reader/ReaderView.swift`、`SelectableReaderText.swift`、`ReaderCustomThemeView.swift` 的玻璃/返回钮改动；`docs/AGENT-IOS-OFFICIAL-GLASS-REPORT.md`；`docs/screenshots/official-glass-*.png`。
- 约束：未修改任何源码、测试、工程文件或报告；未 `git commit`；未 boot/kill 模拟器；仅写本文件。构建使用 `/tmp/DDReviewGlass`。
- 方法：全仓库静态扫描（material / glass / blur / stroke / shadow / gradient）+ 现行源码逐段核对 + `xcodebuild build` + 对 8 张 3x 截图做 PIL 像素/几何测量。

## 0. 结论摘要

- **P0：未发现**。当前工作区可编译；未发现崩溃、主流程阻断或确定性数据丢失。
- **P1：2 项**：
  1. 三个真正移除“仿玻璃描边/阴影”的改动面（正文选区菜单、脚注弹窗、自订主题面板）没有 after 截图，视觉验收证据不完整。
  2. 返回钮“显示互斥”成立，但 `jumpBackStack` 与 `jumpBackAnchor` 数据层可同时存在；链接跳转后再拖进度条，较新的 `jumpBackAnchor` 被旧栈按钮遮蔽，点击回跳后锚点被清空，较新的来路不可达。
- **P2：6 项**，集中在 0 数量被隐藏/无障碍文案退化、iOS 17–18 仅编译未运行、无性能测量、iPad 未截图、`jumpBackStack` 存原始页号而非 locator、部分 toast/返回钮两态截图缺失。
- **验收结论：有条件通过**。官方玻璃口径、全仓库无自建玻璃残余、顶部无返回钮、左下角位置均成立；但“三个关键改动面 after 截图”和“混合态回跳优先级”应补齐/明确后再按“完全达成”关闭。

## 1. 全仓库自建玻璃审计

### 1.1 扫描结果

`grep -rniE "material|glass|blur|visualeffect" --include=*.swift Bookself`（排除注释）只有以下运行时使用点：

- `ReaderView.swift:3048,3061,3077,3096`：iOS 26 `.glassEffect`（四个官方封装内）。
- `ReaderView.swift:3050,3063,3079,3100`：iOS 17–18 `.ultraThinMaterial` / `.regularMaterial`（同一封装内）。
- `ReaderCustomThemeView.swift:179`、`SelectableReaderText.swift:577`：`OfficialGlassPanel`。
- `SelectableReaderText.swift:854`、`ReaderView.swift:557,578,2320`：`OfficialGlassCapsule`。
- `ReaderView.swift:1862`：`GlassEffectContainer`（阅读菜单/设定面板）。

全仓库 **没有** `.blur(...)`、`UIVisualEffectView`、`UIBlurEffect`，也没有在 `.background(material)` 外再叠自建白色描边、渐变高光或多层仿玻璃阴影的代码。报告 §1/§1.1 的“已收敛到四个官方封装”与源码一致。

### 1.2 保留项复核（均非玻璃）

| 位置 | 内容 | 判定 |
|---|---|---|
| `BooksTheme.swift:251,334` | 书封 `.shadow(black 0.18, r8, y4)` | 封面投影，纯装饰，非玻璃 |
| `BooksTheme.swift:316-330` | 占位封面 `LinearGradient` + 左侧暗角 | 不透明封面绘制，非玻璃 |
| `BookDetailView.swift:182-193` | 顶部色调 `LinearGradient` 渐隐到 `systemBackground` | 不透明背景装饰，非玻璃 |
| `ReaderView.swift:2000-2025` | 翻页卡片背景：主题不透明底色 + 深色拖动时 9% 白填充/10% 白细边 | 页面层次/卡片抬升，非玻璃；浅色下白色层为 0 |
| `BooksTheme.swift:16`、各 `LibraryView`/`BookDetailView`/`ReaderSyncCoordinator` 圆钮 | `.tertiarySystemFill` / `.quaternary` | 系统语义填充，非玻璃/非自建 |
| `AppIconPicker.swift:122`、`BookDetailView.swift:271`、`ReaderView.swift:3385`、`SelectableReaderText.swift:621` | 选中态内容描边（图标/进度/主题 swatch/颜色点） | 内容选择边框，非玻璃 |
| `RootView.swift:24-38` | 系统 `TabView` / `tabItem` | 系统控件，iOS 26 由系统渲染玻璃 |

结论：未发现残留自建玻璃或“material + 描边/高光/阴影”混搭。

## 2. 官方性与 iOS 版本分支

- `OfficialGlassCircle`（`ReaderView.swift:3044-3052`）：iOS 26 `content.glassEffect(.regular.interactive(), in: Circle())`；否则 `content.background(.ultraThinMaterial, in: Circle())`。
- `OfficialGlassCapsule`（`:3057-3066`）：iOS 26 `.glassEffect(.regular, in: Capsule())`；否则 `.regularMaterial`。
- `OfficialGlassPanel`（`:3070-3082`）：iOS 26 `.glassEffect(.regular, in: shape)`；否则 `.regularMaterial`。
- `ReaderMenuGlass`（`:3087-3103`）：iOS 26 `.glassEffect(.regular, in: shape)` + `.glassEffectID("readerMenuPanel")` + `.glassEffectTransition(...)`；否则仅 `.regularMaterial`，已删除旧 `.shadow(black 0.3, r18, y8)`。
- 目录分段（`ReaderView.swift:774-783`）：`Picker("目录分类", selection:)` + `.pickerStyle(.segmented)`。这是系统控件，iOS 26 由系统呈现官方分段外观，iOS 17–18 用系统默认分段外观；没有任何自建轨道/描边/分隔线/选中胶囊。
- 构建目标：`IPHONEOS_DEPLOYMENT_TARGET = 17.0`，SDK 26.2。两个 `#available` 分支均参与类型检查。

未发现 iOS 26 玻璃与旧系统 material 在同一分支混用；每个 surface 只在二选一分支中取一种官方实现。

## 3. 行为核查

### 3.1 目录四分段

- 切换：`contentsTabBinding()` 读 `contentsTabs.selected`，写回先判 `tab != selected && isSelectable`，再按 `reduceMotion` 走直接切换或 0.18s 动画（`ReaderView.swift:787-800`）。
- 空分类：`ReaderContentsTabState.isSelectable` 恒为 `true`（`:122`），空分类可选；`ReaderContentsTabTests.testEmptyCategoryStaysSelectableAndDoesNotBlockOthers` 覆盖。
- 数量：`contentsTabTitle` 仅在 `count > 0` 时附数字（`:805-807`）；本书实测「章节 19 / 高亮 2 / 笔记 / 书签 1」，笔记为 0 时不显示 0。
- 无障碍：系统 `Picker` 提供分段选择语义；当前段标签就是 `Text` 内容（含数字）。旧的 `ReaderContentsTab.accessibilityLabel(count:)`（`:95-97`）与 `.accessibilityHint`/`.isSelected` 不再挂到控件上，`accessibilityLabel` 现为仅测试引用的死代码。

### 3.2 返回钮

- 顶部 chrome（`ReaderView.swift:2241-2257`）只保留「关闭阅读页」与「添加/移除本页书签」，**已删除** `jumpBackStack` 的 `arrow.uturn.backward` 分支；全文件 `arrow.uturn.backward` 只出现在页脚（`:2339,2343`）。
- 页脚左槽（`:2334-2346`）：`if !jumpBackStack.isEmpty` → `jumpBack()`（label「回到链接跳转前的位置」）；`else if jumpBackAnchor != nil` → `performJumpBack()`（label「回到这一批操作前的位置」）；两者在视图上互斥。
- 跳转记录：`jumpToPageIndex`/`openInternalLink` 会先清 `jumpBackAnchor` 再压栈（`:1077-1078`、`:1608-1613`）；`jumpBack()` 弹栈并清 anchor（`:1623-1636`）；`performJumpBack()` 清 anchor（`:2534-2547`）。
- 回归风险：`commitScrub` 在链接跳转后仍会设置 `jumpBackAnchor`，但不清理 `jumpBackStack`（`:2583-2596`）。此时视图只显示栈按钮，较新的拖动锚点被隐藏；点栈按钮回跳后 `jumpBack()` 又把 anchor 清空，拖动前位置无法再回。见 P1-2。
- 菜单/脚注/双钮：菜单与设定面板共用 `GlassEffectContainer`/`glassEffectID`（`:1859-1904`）；页脚右侧「更多」仅在 `chromeVisible` 时出现（`:2348-2354`）；脚注弹窗 zIndex 7 覆盖页面。代码层未见交互互斥或遮挡新增。

## 4. 截图/像素验证

### 4.1 文件与来源

- 8 张 `docs/screenshots/official-glass-*.png` 均为 1206×2622 RGBA（3x，402×874pt）。
- 源码 mtime：`ReaderView.swift` 18:57:37、`SelectableReaderText.swift` 18:57:47、`ReaderCustomThemeView.swift` 18:57:47；截图 19:03:46–19:10:42，全部晚于源码。
- 与旧 `contents-tabs-metro-*`/`contents-tabs-glass-v2-*` 的 MD5 均不相同，未复用旧图。

### 4.2 目录分段（实测）

`official-glass-contents-light.png`：

- 轨道 bbox x=48–1157px、y=456–551px → **1109×96px = 369.7×32pt**。
- 选中段白色胶囊 bbox x=54–317px、y=462–545px → **264×83px = 88×27.7pt**，即轨道内缩 2pt。
- 轨道颜色约 (228,228,228)，选中胶囊 (254,254,254)，选中文字黑色；这是系统 segmented 的几何与配色，不再是旧 Metro 实现的 43pt 高自建轨道 + `BooksTheme.accent` 选中胶囊（旧截图实测选中色 (255,148,0)）。
- 深色：轨道约 (43,47,45)，选中胶囊约 (101,103,105)，列表底 (28,28,30) 与报告一致。

### 4.3 返回钮（实测）

`official-glass-footer-back-dark.png`：

- 左下返回钮（`arrow.uturn.backward`）连通域 bbox x=54–185px、y=2352–2483px → **18–61.7pt、784–827.7pt，44×44pt**（左边距 18pt、底边距约 46pt）。
- 左上按钮为 38×38px 的 `xmark` 形状；顶部右侧为书签；**顶部无返回箭头**。
- 同一截图页码 61/545；顶部标题「第一章 革命事由 · 1/70」。

`official-glass-reader-light.png` 左下无按钮（纯白），说明未触发回跳时左槽为空；`official-glass-reader-dark.png` 仅右下有「更多」圆钮。

### 4.4 证据缺口

- 没有 `SelectableReaderText.menuCard`（正文选区菜单）的 after 截图；而该处正是旧代码中“白色 0.5pt 描边 + 黑 0.25 阴影”被删除的位置。
- 没有 `footnotePopupView`（脚注弹窗）的 after 截图。
- 没有 `ReaderCustomThemeView`（自订主题面板）的 after 截图；`official-glass-settings-panel-dark.png` 是 `ReaderSettingsPanel`，不是自订主题。
- 没有 toast / 双页拖动提示胶囊的 after 截图；报告只在 AX 文本里描述返回钮点击后消失，未附前后两张图。

## 5. P0（阻断）

无。当前 `/tmp/DDReviewGlass` 构建成功；未发现崩溃、编译阻断、主流程数据丢失。

## 6. P1（建议本版补齐/修正后再关闭）

### P1-1 三个核心改动面缺 after 截图

- 位置：`SelectableReaderText.swift:577`（`menuCard`）、`ReaderView.swift:1136`（`footnotePopupView`）、`ReaderCustomThemeView.swift:179`（自订主题卡片）。
- 证据：`docs/AGENT-IOS-OFFICIAL-GLASS-REPORT.md` §3 的截图清单只有 reader/chrome、更多菜单、设定面板、目录、页脚返回；`docs/screenshots` 下无正文选区菜单、脚注弹窗、自订主题的 official-glass 图。被删除的自建白色描边/阴影恰好集中在 `SelectableReaderText` 菜单，当前只能证明“代码已换 modifier”，不能证明 iOS 26 的实际玻璃渲染、对比度、圆角与层级。
- 影响：报告“所有自建玻璃已移除”的视觉验收链不完整；这是用户本轮的核心验收点。
- 建议：用当前构建在同一台 338E8B41 上补 3 组浅/深截图（选区菜单、脚注弹窗、主题与设定→自订），并注明截图对应的构建时间。

### P1-2 混合态回跳：较新的 `jumpBackAnchor` 被旧 `jumpBackStack` 遮蔽且回跳后清空

- 位置：`ReaderView.swift:2338-2346`（显示优先级）、`:2583-2596`（`commitScrub` 设 anchor）、`:1623-1636`（`jumpBack` 清 anchor）。
- 证据：
  - 链接跳转（如 10→235）后 `jumpBackStack=[10]`、`jumpBackAnchor=nil`；随后拖动进度条到 500，`commitScrub` 设 `jumpBackAnchor=235`，但不清 `jumpBackStack`。
  - 页脚只显示 `jumpBackStack` 的「回到链接跳转前的位置」，不显示「回到这一批操作前的位置」；点它执行 `jumpBack()` 回到 10，并执行 `jumpBackAnchor = nil`，235 这个较新来路从此不可达。
  - 报告 §1 只承诺“视图两态互斥”，未说明数据层可并存及优先级；代码注释同样只写“两态互斥，不会同时出现两个钮”。
- 影响：链接跳转后紧接着拖进度条/快速翻页这一常见路径，用户无法回到最近一次操作前的位置；相较旧版“顶部链接返回 + 页脚批次返回”双入口，属于功能可达性回退。
- 建议：明确优先级并在数据层互斥：`commitScrub`/`recordUserTurn` 产生新 anchor 时清空 `jumpBackStack`，或给两种来路加时间戳并显示较新者；若产品坚持栈优先，至少在报告中写明“anchor 会被栈遮蔽”。

## 7. P2（不阻断，记录/排期）

1. **0 数量被隐藏 + 无障碍文案退化**：`ReaderView.swift:805-807` 在 count=0 时只显示标题；`ReaderContentsTab.accessibilityLabel(count:)`（`:95-97`）已无 UI 引用，测试仍断言“暂无内容”。本书截图「笔记」无 0；此前 Glass/Metro 波次的要求是“数量角标（含 0）常显”。系统 Picker 仍可读标题，但空分类的“暂无内容”语义丢失。
2. **iOS 17–18 仅编译验证**：本机只有 iOS 26.3 runtime；`#available` 回退分支没有运行时截图。`ReaderMenuGlass` 回退分支删阴影后，`.regularMaterial` 面板在深色/浅色下的边缘对比度未实测。
3. **性能无测量**：静态审计确认无自建 blur/多层渐变玻璃，模糊均来自系统；但没有 Instruments/xctrace 数据。玻璃圆钮 4 个 + 打开时菜单/面板，按代码量属轻量，但不能用报告证明掉帧情况。
4. **iPad 双页未截图**：`footerBand` 在 spread 下仍为全页宽、左下 18pt（`ReaderPageLogic.swift:434-438`），代码位置正确；报告自述未重拍 iPad，实际布局未验收。
5. **`jumpBackStack` 存原始页号**：`[Int]` 而非 locator（`:229`）；改字号/旋转重排后栈内页号可能失效，只有 `jumpBackAnchor` 有跨排版 locator。此问题在旧版也存在，但现在它是页脚唯一链接返回入口，影响更直接。
6. **toast / 双态消失缺截图**：`ReaderView.swift:557,578,2320`、`SelectableReaderText.swift:854` 的胶囊均改为 `OfficialGlassCapsule`，无 after 图；返回钮点击后消失只有报告文字，无前后截图。
7. **截图早于报告最终构建 3 分钟**：源码 mtime 18:57 早于所有截图，代码层面一致；但报告所列 `DerivedDataAgentNoFakeGlass` app 产物 19:13，晚于最后一张截图 19:10。不是缺陷，建议报告明确截图对应的构建，避免“最终构建 after”口径争议。

## 8. 逐项验收表

| 验收项 | 结论 | 证据/理由 |
|---|---|---|
| 全仓库无自建玻璃 | **达成** | 全部 material/glass 仅在 4 个官方封装；无 `.blur`/`UIVisualEffectView`；白色描边/阴影均在非玻璃内容层 |
| iOS 26 用官方 Liquid Glass | **代码达成，视觉部分达成** | 4 个封装均 `.glassEffect`；reader/chrome/menu/settings/contents 有截图；选区菜单/脚注/自订主题无截图（P1-1） |
| iOS 17–18 只用官方 material/系统控件 | **代码达成，运行时未验** | `.ultraThinMaterial`/`.regularMaterial` + 系统 Picker；仅编译，无 iOS 17/18 runtime（P2-2） |
| 无玻璃/material 混搭 | **达成** | 每个 surface 的 `#available` 二选一；iOS 26 分支无 material，旧分支无 glassEffect |
| 目录四分段切换 | **代码达成，UI 证据有限** | Picker 绑定 + `isSelectable` + 0.18s/reduceMotion；测试覆盖；截图只有首段选中 |
| 空分类可切换 | **达成（代码/测试）** | `isSelectable` 恒 true；`ReaderContentsTabTests` 覆盖空分类；无空态截图 |
| 数量显示 | **部分达成** | 非零数量正确（19/2/1）；0 数量隐藏，与旧“含 0 常显”口径不一致（P2-1） |
| 无障碍 | **基本达成** | 系统 Picker 原生语义；空分类“暂无内容”标签丢失，`accessibilityLabel` 成死代码（P2-1） |
| 返回钮在左下角 | **达成** | 截图像素 bbox 18–61.7pt / 784–827.7pt，44×44；代码 `footerBand.minX` |
| 顶部无返回钮 | **达成** | 顶部 chrome 仅 xmark + bookmark；全文件 arrow.uturn.backward 仅页脚两处；截图顶部无箭头 |
| 两态互斥 | **显示达成，数据层有缺口** | if/else 只渲染一个；但 `jumpBackStack` 与 `jumpBackAnchor` 可并存，见 P1-2 |
| 菜单/脚注/页脚双钮交互 | **基本达成，脚注无视觉证据** | 菜单/设定有截图；脚注只代码；页脚左右槽位互不重叠 |
| 性能（模糊层） | **静态达成，未测量** | 无自建模糊层；系统玻璃/材质为唯一来源；无 Instruments 数据（P2-3） |
| 构建 | **达成** | `/tmp/DDReviewGlass`：`** BUILD SUCCEEDED **`（Xcode 26.3，SDK 26.2，deployment 17.0） |

## 9. 复跑与限制

- 构建：`xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug -derivedDataPath /tmp/DDReviewGlass -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build` → BUILD SUCCEEDED。
- 静态扫描：`grep -rniE "material|glass|blur|visualeffect" --include=*.swift Bookself`；`grep -rnE ".blur\\(|UIVisualEffectView|UIBlurEffect" --include=*.swift Bookself` → 0。
- 像素测量：PIL/numpy，8 张 1206×2622；分段轨道/胶囊、页脚按钮 bbox、深色列表底色已实测。
- 未执行：iOS 17/18 运行时截图（无 runtime）；iPad 截图；真机性能；选区菜单/脚注/自订主题的交互重拍。
- 本文件是唯一写入产物；未改源码/测试/工程文件，未 commit，未 boot/kill 模拟器。
