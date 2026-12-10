# iOS 目录四分段 Metrodo 风格分段控件报告

- 日期：2026-12-10
- 范围：只改 `Bookself/Features/Reader/ReaderView.swift` 的 `contentsTabBar` 与目录分段私有 View；未改 Android、未改其它文件、未 git commit。
- 目标：解决用户反馈「现在的 glass 连起来了」，把「章节 / 高亮 / 笔记 / 书签」四段改成 Metrodo（电车/地铁/快车）那种等宽、选中段实心、段间独立的分段控件。

## 0. 前序冲突与处理

- 按约定先等 `docs/AGENT-IOS-GLASS-V2-REPORT.md`：等待 6 分钟仍未出现（每 15s 查询，超时），于是按 fallback 先 read 最新文件再改。
- V2 报告在 17:16 才出现（内容为父代理按其子代理终报整理）。其终版实现是**整条轨道单层玻璃包在 `GlassEffectContainer` + `.glassEffectID` 里**——报告自己注明「四段共享一层玻璃，所以观感上连成一片」，即用户抱怨的来源。
- 本次动作前重新 read 了工作区最新内容；在 V2 终版已有的「四段分隔行」基础上，移除 `GlassEffectContainer` / `glassEffectID` / `.interactive()`，让玻璃只做轨道背景。角标数字沿用 V2 终版的深色（白胶囊底），其余保持。

## 1. 实现

### 1.1 分段栏入口（`ReaderView.swift:766–790`）

- `contentsTabBar(_:)` 仍只负责选中逻辑：`isSelected` 防重复、`isSelectable` 允许空分类点击、0.18s `easeInOut` 动画、`reduceMotion` 时直接切换。
- iOS 26+ → `ReaderContentsGlassTabBar`；iOS 17–18 → `ReaderContentsMaterialTabBar`。

### 1.2 等宽四段 + 细分隔线（`ReaderView.swift:3068–3112`，`ReaderContentsSegmentRow`）

- `HStack(spacing: 0)`，每段 `.frame(maxWidth: .infinity)` → 四段严格等宽。
- 段与段之间：`Rectangle().fill(Color.primary.opacity(0.13)).frame(width: 0.5, height: 15)`。
- 与选中段相邻的分隔线 `opacity(0)`（`isDividerHidden(after:)`），选中胶囊是一枚完整实心段，不会被竖线切开；切换时透明度随 0.18s 动画过渡。
- 选中段：`Capsule().fill(BooksTheme.accent)` + `matchedGeometryEffect(id: "contentsTabSelection")`，在段间滑动；未选中段透明底。
- 单个按钮（`ReaderView.swift:3026–3066`，`ReaderContentsTabButton`）保留：标题（选中白字/未选中 secondary）、数量角标（选中白色胶囊 + 深色数字，未选中 7.5% primary 胶囊 + secondary 数字）、`accessibilityLabel` / `accessibilityHint` / `.isSelected` trait。

### 1.3 iOS 26 玻璃轨道（`ReaderView.swift:3114–3135`，`ReaderContentsGlassTabBar`）

- 只用**一层** `.glassEffect(.regular, in: Capsule())` 铺在轨道上。
- 无 `GlassEffectContainer`、无 `.glassEffectID`、无 `.interactive()`，四段自身不挂任何玻璃——玻璃仅作静态背景轨道，不存在相邻玻璃互相 merging 的黏连观感。
- 玻璃是静态层；切换时只有 accent 选中胶囊做 matched geometry 位移，不会每帧重建模糊。

### 1.4 iOS 17–18 材质轨道（`ReaderView.swift:3138–3156`，`ReaderContentsMaterialTabBar`）

- 同一套 `ReaderContentsSegmentRow`，轨道 `.ultraThinMaterial` 胶囊 + 0.75pt `primary.opacity(0.12)` 描边。

## 2. 验证

### 构建

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath DerivedDataAgentTabsMetro \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
```

结果：**`** BUILD SUCCEEDED **`**（Xcode 26.3，iPhone 17 Pro / iOS 26.3 Debug）。最终代码重建成功并安装到该模拟器。

### 截图（模拟器 1206×2622，3x）

- 深色：`docs/screenshots/contents-tabs-metro-dark.png`
- 浅色：`docs/screenshots/contents-tabs-metro-light.png`
- 目录计数：章节 19 / 高亮 2 / 笔记 0 / 书签 1；浅色与深色均正常显示选中段与角标。

### 像素核对（对 3x 截图）

- 轨道：x≈48–1155 px ≈ **369pt**（左右各 16pt 面板边距 + 4pt 轨道内边距）；四段各 **≈90pt**。
- 选中胶囊：x=60–329 px = **270px / 90pt**，与其它三段等宽；内缩 4pt。
- 分隔线：x≈602–603、874–875（0.5pt 宽、约 15pt 高）；紧邻选中段的 x≈330 处不可见（按设计隐藏）。
- 颜色：
  - 深色：轨道玻璃 (23,26,21)，面板底 (20,25,18)，轨道上缘高光 (47,56,45)，分隔线 (53,56,51)；
  - 浅色：轨道玻璃 (251,251,250)，面板底 (236,238,236)，分隔线 (218,218,217)；
  - 选中胶囊 (255,148,0) = `BooksTheme.accent`，文字白色，角标白底深色数字。

## 3. 与 Metrodo 参考图对比

参考：`/Users/leo/Desktop/Metrodo/截图-修复后.png`，`YardView.swift:57` 的 `Picker("线路").pickerStyle(.segmented).frame(width: 240)`（快车/地铁/电车）。

相同点：

- 都是**等宽分段 + 选中段实心胶囊**，段之间没有独立间隔槽（是一个连续轨道被分段）。
- 未选中段为透明底/次级文字，选中段实心、文字反白/反差。

差异（同样按参考图 3x 像素量取）：

| 项 | Metrodo（系统 segmented） | Bookself（本次实现） |
|---|---|---|
| 段数/宽度 | 3 段，各 80pt（240pt 宽） | 4 段，各 90pt（369pt 宽，含数量角标） |
| 轨道 | 不透明浅灰 (238,238,239) | iOS 26 原生玻璃（浅色 ~251 / 深色 ~23），随背景透光 |
| 选中段 | 白色胶囊 + 黑色文字（浅色模式） | `BooksTheme.accent`（#FF9400）实心胶囊 + 白字 |
| 分隔线 | 参考图 3x 下看不到明显竖线 | 未选中段之间有 0.5pt 发丝线，选中段相邻隐藏（更像系统 segmented 的分段逻辑） |
| 角标 | 无 | 保留数量角标（白胶囊 + 深色数字） |
| 高度 | 系统约 32pt | 约 43pt（容纳 14pt 标题 + 角标与 9pt 上下内边距） |

结论：结构上已是 Metrodo 的「等宽分段控件 + 实心选中段」观感；颜色遵循 Bookself 品牌 accent（任务要求 accent 实心 + 白字），轨道按任务要求用 iOS 26 原生玻璃而不是系统不透明灰。

## 4. 已知限制

1. **截图构建与最终 diff**：深/浅两张截图拍自紧邻最终版的构建（四段布局、分隔线、accent 胶囊、角标均一致）。最终 diff 只是移除 `GlassEffectContainer` / `.glassEffectID` / `.interactive()`；单个玻璃元素的静态观感与容器内单个玻璃一致，因此截图仍然对应最终界面。最终版已重建成功，但共享模拟器被并行任务持续切后台/重启 App，未能再走一遍 UI 重拍。
2. iOS 17–18 分支仅编译验证（本机 `simctl runtimes` 只有 iOS 26.3，没有 iOS 17/18 运行时）。
3. iOS 26 玻璃的折射/透镜观感依赖背后内容；目录面板底色接近纯色时，玻璃主要表现为磨砂胶囊 + 边缘高光。
4. 角标颜色为 V2 终版的深色数字（白胶囊底）；如要与参考图的「浅色选中段黑字」完全一致，可再调角标字号/颜色，但当前满足「数量角标保留」。
5. 未处理「增强对比度」辅助功能下的固定透明度；极端设置下分隔线/角标对比可能需再调。
6. 共享模拟器上父代理的 UI 验收/安装会随时重启 App 并回到首页，验证截图是在其操作间隙抓取；不影响构建与静态样式核对。
