# iOS 目录四分段 Metrodo 风格改版审查（只读）

- 日期：2026-12-10
- 审查对象：`Bookself/Features/Reader/ReaderView.swift` 的 `contentsTabBar` 及目录分段私有 View；`docs/AGENT-IOS-TABS-METRO-REPORT.md`；`docs/screenshots/contents-tabs-metro-light.png` / `contents-tabs-metro-dark.png`。
- 参考：`/Users/leo/Desktop/Metrodo/coding/Metrodo/YardView.swift:57` 的 `Picker(...).pickerStyle(.segmented).frame(width: 240)` 与 `/Users/leo/Desktop/Metrodo/截图-修复后.png`。
- 约束：未修改源码、测试、报告、工程文件；未 `git commit`；未 boot/kill 模拟器；仅写本文件。
- 方法：代码级核查 + 对 3x 截图做 PIL 像素/对比度测量 + 在 `/tmp/DDReviewTabs` 重建当前工作区。未安装/启动 App 做交互验收。

## 0. 结论摘要

- **P0：未发现**阻断级缺陷。当前代码可编译，选中/空分类/无障碍/reduceMotion 的代码路径完整，iOS 17–18 分支与 iOS 26 分支共用同一套分段行。
- **P1：2 项**：
  1. **最终版没有 after 视觉证据**；深色截图与改版前 V2 的截图逐字节相同，浅色截图也早于最终构建。报告自述相对 V2 只移除了 `GlassEffectContainer`/`glassEffectID`/`.interactive()`，而当前仍是**单个连续玻璃轨道**；因此“四段连成一片”的核心观感是否被改变，交付物无法证明。
  2. **段间分隔强度不足**：0.5pt、15pt 高、13% primary 的发丝线，浅色实测仅 **1.35:1**（深色 1.48:1），且只占 43pt 轨道的 35%。1x 视图下未选中的三段仍像一条连续白轨道上的文字，未达到用户明确的“段间明确分隔”。
- **P2：8 项**（选中标题对比度、未选中文字/角标对比度、深色轨道轮廓、回退分支 2pt 高度差、非首段/空态/动画缺少 UI 证据、固定字号与点击高度、报告对比表的一处推断错误、无按压反馈）。
- **验收结论：有条件达成（不建议直接关闭）**。等宽、实心选中、单一玻璃轨道、material 回退的结构是对的；但“明确分隔”和“最终版视觉验收”两项未闭环，建议微调分隔线并用最终构建重拍后再判“完全达成”。

## 1. 实现核查

### 1.1 入口与状态

- `contentsTabBar(_:)`（`ReaderView.swift:766–790`）只处理选中逻辑：`guard !tabs.isSelected(tab), tabs.isSelectable(tab)`；`reduceMotion` 时直接 `select`，否则 `withAnimation(.easeInOut(duration: 0.18))`。
- iOS 26+ → `ReaderContentsGlassTabBar`；否则 → `ReaderContentsMaterialTabBar`（`:785–789`）。分支选择正确。
- `ReaderContentsTabState.isSelectable` 恒为 `true`（`:122`），空分类可点；`ReaderContentsTabTests` 覆盖默认选中、互斥切换、空分类可切、角标计数与无障碍文案（该测试文件未被本次改动触碰）。

### 1.2 四段布局与分隔

- `ReaderContentsSegmentRow`（`:3068–3112`）：`HStack(spacing: 0)`，四个 `ReaderContentsTabButton` 均 `.frame(maxWidth: .infinity)`，四段等宽。
- 段间：`Rectangle().fill(Color.primary.opacity(0.13)).frame(width: 0.5, height: 15)`；与选中段相邻的分隔线 `opacity(0)`（`isDividerHidden(after:)`）。
- 选中段：`Capsule().fill(BooksTheme.accent)` + `matchedGeometryEffect(id: "contentsTabSelection")`，作为按钮 `.background`；未选中透明底。
- 这确实是系统 segmented control 的常见“轨道 + 实心选中段 + 相邻分隔线隐藏”逻辑，不是四块独立玻璃。

### 1.3 玻璃/材质轨道

- iOS 26：`ReaderContentsGlassTabBar`（`:3118–3135`）只在整行 `.padding(4)` 后调用一次 `.glassEffect(.regular, in: Capsule())`，再 `.padding(.vertical, 1)`。无 `GlassEffectContainer`、无 `glassEffectID`、无 `.interactive()`。全文件其余 `GlassEffectContainer` 只用于阅读菜单（`:1846`），不在目录栏。
- iOS 17–18：`ReaderContentsMaterialTabBar`（`:3138–3156`）同一 `ReaderContentsSegmentRow`，`.background(.ultraThinMaterial, in: Capsule())` + `Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)`。
- 两分支共用行/选中胶囊/分隔逻辑，代码级一致性成立；差异是材质轨道没有 `.padding(.vertical, 1)`（见 P2-4）。

### 1.4 按钮/角标/无障碍

- `ReaderContentsTabButton`（`:3029–3066`）：标题 14pt（选中 semibold、未选中 medium），数量 11pt monospacedDigit；选中角标白胶囊 + `Color.black.opacity(0.82)` 数字，未选中 `Color.primary.opacity(0.075)` 胶囊 + secondary 数字。
- 选中白字、未选中 secondary；`accessibilityLabel` 含标题与数量（0 读“暂无内容”），`accessibilityHint` 选中/切换文案，`.accessibilityAddTraits(.isSelected)`。VoiceOver 语义是四个独立按钮，顺序为章节/高亮/笔记/书签。

### 1.5 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /tmp/DDReviewTabs \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：`** BUILD SUCCEEDED **`（2026-12-10 17:55，Xcode 26.3 / iOS 26.x SDK，部署目标 iOS 17.0）。构建包含 iOS 26 与 iOS 17–18 两个 `#available` 分支的类型检查。

## 2. 截图/像素核查

截图均为 1206×2622（3x，402pt 宽）。

| 项 | 实测 | 与报告 |
|---|---|---|
| 轨道 x 范围 | 48–1155 px = 1107px ≈ 369pt | 一致 |
| 轨道内边距 | 左右各 12px = 4pt；内容区 60–1143 | 一致 |
| 四段宽度 | 270 / 270 / 270 / 268 px（≈90pt，末段受亚像素舍入少 2px） | “四段严格等宽”基本一致，非严格到像素 |
| 选中胶囊 | x 60–328，y 472–574 = 269×102px ≈ 89.7×34pt；track 内缩 4pt | 一致（报告写 60–329/270px） |
| 分隔线 | x 602–603、874–875；y 501–545 = 45px = 15pt；x≈330 处不可见（选中相邻隐藏） | 一致 |
| 轨道高度 | y 459–586 = 128px ≈ 42.7pt | 一致（报告约 43pt） |
| 浅色 | 轨道 (251,251,250)，面板 (236,238,236)，分隔线 (218,218,217) | 一致 |
| 深色 | 轨道 (23,26,21)，面板 (20,25,18)，上缘高光 (47,56,45)，分隔线 (53,56,51) | 一致 |
| 选中色 | (255,148,0) = `BooksTheme.accent` | 一致 |

对比度（PIL/相对亮度计算，非目测）：

- 分隔线 vs 轨道：浅色 **1.35:1**；深色 **1.48:1**。
- 轨道 vs 面板：浅色 **1.13:1**；深色 **1.01:1**（深色轨道轮廓几乎不可见，仅靠 1px 边缘高光）。
- 选中标题白字 vs accent：**2.21:1**。
- 未选中标题：浅色 (144,144,144) vs 251 = **3.08:1**；深色 (131,132,129) vs (23,26,21) = **4.67:1**。
- 未选中角标：数字 4.54:1（浅）/6.15:1（深）；胶囊底 vs 轨道仅 **1.18:1 / 1.23:1**。
- 选中角标：深色数字 (46,45,44) on (255,251,245) ≈ 10:1，清晰。

## 3. P0（阻断）

无。未发现崩溃、不可编译、功能性数据丢失或主流程阻断。当前工作区在 `/tmp/DDReviewTabs` 构建成功；空分类、切换状态、无障碍标签在代码与现有单元测试层面成立。

## 4. P1（建议本版修复/补齐后再交付）

### P1-1 最终版没有 after 视觉证据；深色截图与 V2 逐字节相同

- 位置：`docs/screenshots/contents-tabs-metro-dark.png`、`contents-tabs-metro-light.png`、`docs/REVIEW...` 对应报告 §4.1；`ReaderView.swift:3114–3135`。
- 证据：
  - `md5(contents-tabs-metro-dark.png) = md5(contents-tabs-glass-v2-dark.png) = 6f5c08093db527a0df1268b5ec56a37a`，两文件**逐字节相同**。V2 报告 §验证把 `contents-tabs-glass-v2-dark.png` 列为 V2 的深色截图。
  - mtime：`contents-tabs-metro-dark.png` 17:03:57；`contents-tabs-glass-v2-dark.png` 17:10:00；`ReaderView.swift` 最终 17:22:17；`DerivedDataAgentTabsMetro` 的 app 目录 17:22；`contents-tabs-metro-light.png` 17:18:07。两张 Metro 截图都早于最终代码/构建。
  - 报告 §4.1 自述“最终版已重建成功，但……未能再走一遍 UI 重拍”。
  - 报告自述本次相对 V2 只移除 `GlassEffectContainer` / `glassEffectID` / `.interactive()`；当前 `ReaderContentsGlassTabBar` 仍是**单个** `.glassEffect` 胶囊轨道。若 V2 的单层玻璃轨道正是用户抱怨“连成一片”的版本，这次改动没有增加任何可见的分段；深色截图与 V2 相同就是直接证据。
- 影响：无法证明用户抱怨的核心观感在最终版被改变。当前唯一一张浅色层截图是改前构建；深色层截图是 V2 文件。视觉验收证据链不完整，不能据此把任务判为“完全达成”。
- 建议：用最终代码、同一台模拟器/同一本书，重拍 light/dark 各一张；再补一张选中中间段（如“高亮”）的截图，证明 matchedGeometry 位移与相邻分隔线隐藏；最好保留同位置改前截图做 before/after。若最终版与 V2 静态观感确实相同，应在报告中明确写“相对 V2 无可视差异”，而不是把它当作新样式。

### P1-2 段间分隔在浅色下过弱，未达到“明确分隔”

- 位置：`ReaderView.swift:3097–3102`（`Color.primary.opacity(0.13)`、`height: 15`）。
- 证据：
  - 3x 截图实测分隔线只有 2px 宽（0.5pt）、45px 高（15pt）；轨道高 128px（42.7pt），分隔线只占 **35%** 高度。
  - 对比度：浅色 218 vs 251 = **1.35:1**；深色 53 vs 23 = **1.48:1**。低于常见 UI 分隔线/非文本 3:1 的目标；在 1x 视图下是两条很淡的短竖线。
  - 当“章节”选中时，x≈330 的分隔线按设计隐藏；其余三段之间只剩 x≈602/874 两条淡痕，视觉上仍是一条连续白轨道 + 三个文字标签，而不是四个明确分段的段。选中段本身清晰，但“段间明确分隔”这一项没有完全成立。
  - 报告 §3 表把 Metrodo 参考“看不到明显竖线”当作风格差异不准确：参考图是 3 段、中间“地铁”选中，系统 segmented 会把选中段两侧的分隔线隐藏，不能据此推断系统 segmented 没有分隔线。实际系统分隔线更接近控件内高、对比度也更高。
- 影响：用户明确要求“段间明确分隔像 segmented control”；浅色模式下这条最弱，第一段选中时尤其明显。若用户上一轮抱怨的就是“连成一片”，当前发丝线可能不足以改变观感。
- 建议：把分隔线提高到约 `Color.primary.opacity(0.22–0.28)`、线高 24–30pt（或轨道内高减 4–6pt），保持“与选中段相邻隐藏”；浅色/深色各重拍一张。若产品更偏好 Metrodo 的无竖线观感，则应改为更强的轨道内缩/胶囊边缘来分隔四段，而不是停留在 0.5pt/13% 的中间态。

## 5. P2（不阻断，但应记录/排期）

1. **选中标题白字对比度偏低**：白字 on #FF9400 = **2.21:1**（14pt semibold），低于 WCAG AA 对普通文本的 4.5:1。视觉截图里仍显清晰，但属于品牌色 + 白字的全局问题；若要严格可读，选中段用深色字（黑 on accent = 9.49:1）或把填充改为更深一档的 accent。角标本身（白底深字）不受影响。
2. **未选中标题浅色 3.08:1**：`Color.secondary` 在 251 白轨道上约 (144,144,144)，14pt medium 偏淡；深色 4.67:1 正常。可把未选中标题改为 `Color.primary.opacity(0.62–0.7)` 或提高 secondary 权重，尤其浅色。
3. **未选中角标胶囊几乎不可见**：胶囊底 vs 轨道仅 1.18:1（浅）/1.23:1（深），数字本身 4.54/6.15 可读。用户说“角标可读”已基本满足，但胶囊形状读不出来；若希望角标是一个清楚的 chip，把底色从 7.5% 提到 10–12%。
4. **深色轨道轮廓 1.01:1**：轨道 (23,26,21) 与面板 (20,25,18) 几乎同色，只靠上缘 1px 高光；浅色也只有 1.13:1。玻璃在纯色面板上本来就会这样（报告已承认为已知限制），但 segmented control 的轨道轮廓是 affordance 的一部分。可考虑给两条分支都加 0.5–0.75pt 的极淡描边（material 分支已有 0.75pt）；或在深色下把玻璃 tint 稍微提亮。
5. **iOS 17–18 分支的 2pt 高度差与描边差**：glass 分支有 `.padding(.vertical, 1)`，material 分支没有，因而 iOS 17–18 的轨道比 iOS 26 矮约 2pt；material 有 0.75pt stroke，glass 无对应描边。结构/选中逻辑一致，但跨系统观感不完全一致；且本机无 iOS 17/18 runtime，只有编译验证。
6. **非首段选中/空态/动画/reduceMotion 没有 UI 证据**：唯一截图是“章节”选中。代码上 `matchedGeometryEffect`、0.18s 动画、`reduceMotion` 直接切换、空分类可点都成立，但没有中间段/末尾段截图，无法验证位移路径、相邻分隔线隐藏的对称性，以及空分类点入后的空态视觉。
7. **字号固定与点击高度**：标题 14pt、角标 11pt 都用 `.system(size:)`，不随 Dynamic Type 缩放；按钮内容高约 34.7pt（< 44pt HIG，但系统 segmented 本身也约 32pt，属于同一量级）。若面向大字号用户，建议用 `@ScaledMetric`/`relativeTo` 或至少验证最大动态字号下四段不截断。
8. **无按压反馈 + 报告对比表小误差**：`ButtonStyle(.plain)` 没有 pressed 高亮，点未选中段时只有 0.18s 后胶囊滑动，系统 segmented 有即时按压反馈；可加一个很轻的 pressed opacity/scale。报告写“四段严格等宽”，3x 实测末段 268px vs 其余 270px（亚像素舍入），不影响观感但不应写成“严格”。另报告称参考图看不到分隔线，实际是中间段选中导致相邻分隔线被系统隐藏（见 P1-2）。

## 6. 与 Metrodo 参考对比

参考控制（`YardView.swift:57`）：3 段、`frame(width: 240)`、系统 `.segmented`，截图实测轨道 x≈362–844（240pt）、高 96px=32pt、轨道 (238,238,239)、选中段白色胶囊 (255,255,255) + 黑字。选中“地铁”在中间，因此两侧系统分隔线被隐藏，截图上看不到竖线。

| 项 | Metrodo | Bookself 本次 |
|---|---|---|
| 段数/宽度 | 3 段，每段 80pt（240pt 轨道） | 4 段，每段 ≈90pt（369pt 轨道） |
| 轨道 | 不透明浅灰 238 | iOS 26 单层玻璃（浅 251 / 深 23），iOS 17–18 ultraThinMaterial |
| 选中段 | 白色实心胶囊 + 黑字 | `#FF9400` 实心胶囊 + 白字 |
| 段间 | 系统分隔线（选中中间时两侧隐藏） | 0.5pt/15pt 发丝线，选中相邻隐藏 |
| 角标 | 无 | 保留数量角标（白胶囊 + 深字） |
| 高度 | 32pt | 42.7pt（容纳角标） |

结论：

- **结构上像**：等宽、连续轨道被分段、选中段实心、未选中段透明/次级文字；这正是 Metrodo 的 segmented 结构。
- **视觉上不是像素级复刻**：颜色是 Bookself 品牌 accent，轨道是玻璃而非不透明灰，高度更高；这些是按任务要求的品牌/平台差异，可以接受。
- **唯一未达标的显式要求是“段间明确分隔”**：浅色发丝线 1.35:1、15pt/43pt，视觉上仍偏“连成一片”；见 P1-2。
- **最终版视觉未被证明**：见 P1-1。

## 7. 验收表

| 验收项 | 结论 | 证据/理由 |
|---|---|---|
| 四段等宽 | **达成** | HStack spacing 0 + 四段 maxWidth infinity；3x 实测 270/270/270/268px ≈ 90pt |
| 段间明确分隔 | **未完全达成** | 0.5pt/15pt/13% → 浅 1.35:1、深 1.48:1；1x 下未选中三段仍像连续轨道 |
| 选中段实心清晰 | **达成** | #FF9400 胶囊 x60–328/y472–574，4pt 内缩；白字+白底深字角标；浅/深一致 |
| 像 Metrodo 分段控件 | **结构达成，视觉有条件** | 等宽+连续轨道+实心选中+相邻隐藏；颜色/高度/玻璃为依据任务的差异；分隔强度不足 |
| iOS 26 原生玻璃轨道 | **代码达成，最终视觉未证** | 单个 `.glassEffect(.regular, in: Capsule())`，无 container/ID/interactive；截图轨道 251/23 有 1px 上缘高光；但截图非最终构建 |
| iOS 17–18 官方 material | **代码达成，运行时未验** | 同一分段行 + `.ultraThinMaterial` + 0.75pt stroke；仅编译，无 iOS 17/18 runtime |
| 深浅色/角标可读 | **基本达成** | 选中角标 ~10:1；未选中数字 4.54/6.15；选中标题 2.21:1、未选中浅色标题 3.08:1 偏低 |
| 切换动画 | **代码达成，未 UI 验证** | 0.18s easeInOut + matchedGeometry；reduceMotion 直接切换；只有首段选中截图 |
| 空分类可点 | **代码达成，未 UI 验证** | `isSelectable` 恒 true；`ReaderContentsTabTests` 覆盖；截图“笔记 0”只证明角标，不证明点击 |
| 无障碍 | **基本达成** | accessibilityLabel/Hint/isSelected trait；固定字号、无 Dynamic Type |
| 回退分支代码级一致性 | **基本达成** | 共用 ReaderContentsSegmentRow/选中胶囊/分隔逻辑；glass 多 1pt 上下 padding，material 有 stroke |

## 8. 可复跑验证（本次实际执行）

| 命令/方法 | 结果 |
|---|---|
| `xcodebuild ... -derivedDataPath /tmp/DDReviewTabs -destination 'id=338E8B41-...' build` | `** BUILD SUCCEEDED **`（17:55，当前工作区） |
| `md5 contents-tabs-metro-dark.png contents-tabs-glass-v2-dark.png` | 均为 `6f5c08093db527a0df1268b5ec56a37a`（逐字节相同） |
| `stat` 截图/源码/构建目录 mtime | dark 17:03:57；light 17:18:07；ReaderView 17:22:17；DerivedData app 17:22 |
| PIL 像素测量 | 轨道 48–1155；胶囊 60–328/472–574；分隔线 602–603、874–875、高 45px；颜色与报告一致 |
| 对比度计算 | 分隔线 1.35:1（浅）/1.48:1（深）；白字 on accent 2.21:1；未选中标题 3.08:1/4.67:1 |

未执行：`xcodebuild test`（会启动 App/占用共享模拟器，按约束未做）；iOS 17/18 运行时截图（本机无该 runtime）；最终版 UI 交互（未安装/启动 App）。

## 9. 建议

1. **先修 P1-2**：把分隔线提高到 0.22–0.28 primary、24–30pt 高（相邻选中仍隐藏），或改为更强的轨道内缩/段间分隔；以浅色 1x 视图为验收基准。
2. **再补 P1-1**：用最终代码重拍 light/dark，并补中间段选中的一张；若最终版与 V2 无可见差异，报告应明确写出来，不能把 V2 截图当作 after。
3. **P2 优先**：选中标题深色字或加深 accent（对比度）、未选中文字/角标 chip 提高一档、深色轨道加极淡描边、iOS 17–18 与 iOS 26 统一 1pt 垂直 padding。
4. **验收补齐**：加一个 UI 测试/截图覆盖“高亮”选中后的胶囊位移、相邻分隔线隐藏、空“笔记”点击后的空态；以及 reduceMotion 下直接切换。

---

审查人：子代理（只读）。本文件是唯一写入产物；未改源码/测试/报告，未 commit，未 boot/kill 模拟器。
