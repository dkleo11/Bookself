# Apple Pencil 划线转文字高亮 — 实施报告

日期：2026-12-10
范围：Bookself iOS（SwiftUI + UITextView/TextKit 1 预分页阅读器，iOS 17+）
规格：`/Users/leo/Desktop/apple_pencil_text_highlight_agent_spec.md` §0.5 / §0.6 / §14

## 结论（先行）

- 已实现 Apple Pencil 在正文上划线 → 逐行、逐字符命中 → 实时文字高亮预览 → 抬笔后提交现有 `BookHighlight`（`ep:` locator / 默认 `#FFD54A`），走 sidecar + `ReaderSyncCoordinator`。
- **不向正文插入任何字符**：预览与正式高亮都只做 overlay 绘制 / `backgroundColor` 属性；正文文本、UTF-16 偏移、现有 locator 完全不变。
- 手指翻页、中间点击切工具栏、竖拖、长按选字、链接 / 脚注 / 笔记图标点击均未改动；Pencil recognizer 只接收 `UITouch.type == .pencil`。
- 构建通过；合成轨迹回归 33 项全绿；真实 TextKit 排版探针在模拟器上通过；真机 Apple Pencil 无法在当前环境验证（明确声明见「已知限制」）。

## 文件与职责（新增文件均在 `Bookself/Features/Reader/`）

| 文件 | 行段 | 职责 |
|---|---|---|
| `Bookself/Features/Reader/ApplePencilInput.swift` | 25–388 | Pencil 专用 `UIGestureRecognizer`：采集 touches、coalesced / predicted、取消/中断、预览回调、提交回调、手势仲裁 |
| `Bookself/Features/Reader/PencilStrokeClassifier.swift` | 39–417 | 纯逻辑：真实/预测采样会话（39–75）、candidate→highlighting→committing/cancelled/rejected 状态机、轨迹几何指标、画圈/打勾/过短/纯竖线拒绝 |
| `Bookself/Features/Reader/PencilTextHitTester.swift` | 45–468 | 纯逻辑：排版快照（`PencilTextLayout`）与逐行逐字符命中；`#if canImport(UIKit)` 桥（400–468）用 `NSLayoutManager` lineFragment + glyph `boundingRect` 构建快照 |
| `Bookself/Features/Reader/SelectableReaderText.swift` | 137, 347, 728–757, 915–928, 1056–1102, 1171, 1225–1260, 1411, 1486–1529, 1721 附近 | 预览绘制层、Pencil recognizer 安装、提交到现有高亮链路、取消钩子、view 拆毁清理 |
| `Bookself/Features/Reader/ReaderView.swift` | 192, 637, 661–675, 2212 | 目录/设置/阅读菜单/自订主题/进后台时递增 `pencilInterruptToken`，打断当前笔迹 |
| `ReaderLogicVerify/PencilRunner/main.swift` | 1–381 | 独立合成轨迹回归（见验证） |
| `ReaderLogicVerify/run_pencil.sh` | — | 直接编译两份生产纯逻辑文件 + 合成用例，无需模拟器 |

> `Bookself.xcodeproj/project.pbxproj` 由 `xcodegen generate` 重新生成（新文件已自动纳入 target）；未改动 ImportService / Services / Home / Settings / Android 仓库，未 git commit。

## 状态机与阈值

### 状态机（`PencilStrokeClassifier`）

```text
idle
 └─ Pencil down（起点在正文 10pt 内、不在 U+FFFC 图片上、无系统选字） → candidate
candidate
 ├─ 路径 ≥ 8pt 且水平净跨度 ≥ 8pt → highlighting（recognizer 同步置 .began）
 ├─ 抬笔时轨迹不合格 → rejected（tooShort / tooVertical / scribble / checkMark）
 └─ touchesCancelled / 进后台 / 翻页 / 排版变化 / 目录弹出 / 系统选字 / 越界 → cancelled
highlighting
 ├─ 每次真实采样 / coalesced 批量更新 → 重新命中并刷新预览
 ├─ 抬笔且 HitTester 给出一段连续 Range → committing → completed（提交 BookHighlight）
 ├─ 抬笔但空命中 / 跳行 / 全在图片上 → rejected（noTextHit / jumpedLines）
 └─ 任意中断 → cancelled（清预览，不提交）
```

所有取消路径都走 `PencilHighlightGestureRecognizer.cancelStroke(reason:)`（`ApplePencilInput.swift:94`）：`touchCancelled`、`recognizerReset`、`appResignedActive`、`appBackgrounded`、`pageChanged`、`layoutChanged`、`contentsOpened`、`toolChanged`、`systemSelectionActive`、`outOfBounds`、`viewTornDown`、`newStrokeStarted`。取消后 `finish()` 只可能返回 `.cancel`，不会提交。

### 分类阈值（`PencilStrokeClassifier.Configuration`，`PencilStrokeClassifier.swift:149–186`）

| 阈值 | 值 | 说明 |
|---|---|---|
| `lineHeight` | 当页 `averageLineHeight` | 所有阈值按行高定义，不绑像素密度 |
| `confirmPathLength` | 8pt | candidate → highlighting 的最小路径长度 |
| `minPathLength` | 12pt | 抬笔最短路径 |
| `minHorizontalTravel` | 8pt | 水平净跨度（竖线不算划线） |
| `maxPointJump` | 240pt | 单个异常采样跳点过滤 |
| 画圈（圆） | 路径 ≥ 2.4 行高；竖直跨度 ≥ 1.15 行高；首尾距离/路径 ≤ 0.35；圆度 ≥ 0.72 | → `scribble` |
| 扁椭圆圈 | 路径 ≥ 2.4 行高；竖直跨度 ≥ 0.9 行高；首尾距离 ≤ 0.6 行高；水平段占比 ≤ 0.75 | → `scribble` |
| 打勾 / 陡峭涂鸦 | 竖直跨度 ≥ 1.25 行高；宽度 ≤ 2.6 行高；水平段占比 ≤ 0.38 | → `checkMark` |

「水平段」定义：单段 `|dy| ≤ max(3, 0.6 × lineHeight)` 计入水平路径；`horizontalShare = 水平路径 / 总路径`。正常多行划线由大量水平段组成（通常 > 75%），不会被圈选 / 打勾规则误伤（回归已覆盖「正常两行划线必须 commit」）。

### 命中阈值（`PencilTextHitConfiguration`，`PencilTextHitTester.swift`）

| 参数 | 值 | 说明 |
|---|---|---|
| `glyphToleranceX` / `glyphToleranceY` | 2pt / 1.5pt | 字符矩形扩张；受行高约束，不会同时命中上下两行 |
| `lineTolerance` | 6pt | 行片段参与命中的垂直余量 |
| `maxGapCharacters` | 3 个 UTF-16 单元 | 允许软换行 / 一个漏采样字符 |
| `maxWhitespaceGapCharacters` | 8 个 UTF-16 单元 | 断层只含空白/换行时允许的更大跨度 |
| `minHitCharacters` | 1 | 单个 CJK 字符合法 |
| 越界 | 视图 bounds 外扩 12pt | 一笔越出正文视图即取消，绝不映射到相邻页 |

逐段用 Liang–Barsky 线段-矩形裁剪判断真实轨迹（不是只看采样点）；同一行相邻命中字符合并；跨行只在 gap 为空白或 ≤3 字符时合并；合并后仍有多段（跳行）→ `disjointRuns` 拒绝整笔，不把中间整行吞进高亮。最终 Range 会扩展到完整 grapheme cluster（组合附加符号 / emoji surrogate 不会被切半）；U+FFFC 图片与图标附件（`.attachment`）标记为 placeholder，不参与命中。

## 坐标转换

1. Pencil `touch.location(in: textView)` → 正文 UITextView 视图坐标（页面正文层与分页器版心同宽高，`textContainerInset = .zero`、`lineFragmentPadding = 0`）。
2. `PencilTextLayout.make(in:)`：
   - `NSLayoutManager.enumerateLineFragments(forGlyphRange:)` 取每行 `usedRect`；
   - `characterRange(forGlyphRange:actualGlyphRange:)` 取行内字符范围；
   - 每个 UTF-16 单元用 `glyphRange(forCharacterRange:)` + `boundingRect(forGlyphRange:in:)` 取字形框；
   - 所有矩形统一加 `textContainerInset + lineFragmentPadding` 偏移（本页为 0，但保持公式完整）。
3. HitTester 输出页内 UTF-16 `NSRange` → `ReaderView/SelectableReaderText` 现有换算：
   `ReaderLocator.encode(chapterKey:, offset: chapterStartOffset + range.location, length: range.length, quote:)`
   → `ep:<章节 key>:<章内偏移>:<长度>:<片段>`，保存进 `BookHighlight`。
4. 排版变化（字号 / 行距 / 页宽 / 主题 / 单双页切换 / 翻页）会改变 `renderSignature`；`updateUIView` 在重建 attributedText 之前先取消进行中的笔迹（`SelectableReaderText.swift:1225`），旧坐标绝不继续使用。

## 输入事件处理

- **只 Pencil**：`allowedTouchTypes = [UITouch.TouchType.pencil.rawValue]` + delegate `shouldReceive` 再校验 `touch.type == .pencil`；`cancelsTouchesInView = false`、`delaysTouchesBegan/Ended = false`，手指手势完全不受影响。
- **手势仲裁**：Pencil 笔迹期间通过既有 `onInteractionActiveChange` 把 `textInteractionActive` 置 true，锁住整页 SwiftUI `DragGesture`（翻页）与 `SpatialTapGesture`（左右 1/6 翻页 / 中间切工具栏）；抬笔/取消恢复 false。手指本身不经过 Pencil recognizer，行为不变。系统长按选字 / 已有选区 / 菜单在场时，Pencil 起点直接让位（`selectionConflictCheck`）。
- **coalescedTouches**：`event.coalescedTouches(for:)` 的所有真实采样追加进 `PencilStrokeSession.realSamples`；主 touch 不在数组时补末尾点，保证快速划动不漏字。
- **predictedTouches**：只写入 `predictedSamples` 并用于 `refreshPreview()`；任何真实点到达都会整体清空预测段；`commitSamples` 只返回真实轨迹。`touchesEnded` 显式 `discardPredicted()` 后才做最终命中。
- **touchesCancelled / 中断**：`touchesCancelled`、recognizer reset、`willResignActive`、`didEnterBackground`、翻页/排版变化（`updateUIView`）、目录/设置/阅读菜单/自订主题弹出与 scenePhase 非 active（`pencilInterruptToken`）、系统选择、越界、视图拆毁 → 全部清预览、不提交。
- **hover**：不安装 hover 手势，hover 不会产生标注。
- **Pencil 双击 / 挤压**：不映射为高亮；保持系统行为。

## 实时预览与提交

- 预览：`SelectableBodyTextView.pencilPreviewRects`（`SelectableReaderText.swift:1056`）→ `draw(_:)` 在 `super.draw` **之前**填充圆角矩形（`draw` 层，文字下方），颜色 `#FFD54A @ 0.55`；只 `setNeedsDisplay` 旧/新矩形并集，不重建 `UITextView`、不重排整页、不改 `attributedText`。
- 提交（`SelectableReaderText.swift:728` `handlePencilHighlight`）：校验 Range → 取 quote → 生成 `ep:` locator（章节为空时回退 `page:`）→ 去重（同 locator 只校正颜色）→ `BookHighlight(locator:text:colorHex:"#FFD54A")` → `saveHighlights()`（与菜单「重点标示」同一个 UserDefaults 键）→ `dismissSelection()` 触发 `onInteractionActiveChange(false)` → `ReaderView.syncAnnotationsIfNeeded()` 按 id 合并进 `BookRecord`，走 `queueRecordUpdate` / `ReaderSyncCoordinator` 的 sidecar 串行保存。
- 正式高亮仍是现有 `.backgroundColor` 属性绘制；预览与正式层不插入任何字符、不产生 offset 漂移。

## 验证结果

1. **构建**（要求命令）：
   ```sh
   cd /Users/leo/Desktop/Bookself
   xcodegen generate
   xcodebuild -project Bookself.xcodeproj -scheme Bookself \
     -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentPencil \
     -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
   ```
   → `** BUILD SUCCEEDED **`（仅复用已 boot 的模拟器，未 boot/shutdown/kill 任何设备）。

2. **合成轨迹回归**：`./ReaderLogicVerify/run_pencil.sh` → `Pencil checks: 33, failures: 0`
   覆盖：单行左→右、反向（右→左）、多行（自然换行/折返）、跳行拒绝（disjointRuns）、画圈拒绝、扁椭圆圈选拒绝、打勾拒绝、稀疏采样（仅首尾点仍命中中间字）、预测采样不进入 commit、真实点到来自动作废预测、各类取消（touchCancelled / 翻页 / 进后台 / 排版变化 / 目录弹出 / 系统选择）不提交、U+FFFC 图片占位跳过、跨图片仍命中两侧文字、emoji surrogate 不切半、短点按/纯竖线拒绝、空轨迹/正文外拒绝。

3. **既有回归**：`./ReaderLogicVerify/run.sh` → `ALL PASS (149 checks)`。
   `xcodebuild test -only-testing:BookselfTests/ReaderPageLogicTests` → `Executed 43 tests, with 0 failures`，`** TEST SUCCEEDED **`（正文 UITextView 禁止滚动、笔记笔形锚点等现有行为未回归）。

4. **真实 TextKit 排版探针**（临时 XCTest，验证后已删除文件，不影响仓库最终内容）：
   - 真实 `UITextView` + `NSLayoutManager` 上 `PencilTextLayout.make` 产出行片段与逐字框；
   - 首行轨迹命中 Range 覆盖预期字符；
   - `NSTextAttachment`（U+FFFC）只标记 placeholder：只在图片上划线 → `noTextHit`，跨图片划线 → Range `0..<5`。
   → 2 个探针用例全部 passed。

5. **真机 Apple Pencil**：当前环境不可用（模拟器无法注入 Pencil 触控）。**未做真机验收**，见下。

## 已知限制与后续

1. **真机 Pencil 未验证**：iOS 模拟器不产生 `.pencil` 类型 UITouch，无法覆盖真实笔压、倾斜、coalesced 时序、Pencil 双击/挤压、系统 Scribble 交互。算法由合成轨迹 + 真实 TextKit 排版探针证明，仍需一台 iPad + Apple Pencil 做验收（重点：快速划动漏字、Pencil 长按与系统选字竞争、页面边缘）。
2. **一笔跨页 / 跨栏不合并**：光标越出当前正文视图 bounds 外扩 12pt 即取消；这是规格 §0.6 的明确取舍。
3. **多栏 / RTL / 竖排**：当前解析器不产出这些版式；命中算法按几何位置工作，理论上不依赖 LTR，但未做验收，保留为后续扩展。
4. **跳行 / 大断层拒绝**：轨迹在字符索引上留下 >3 个非空白字符断层时整笔拒绝（宁可不出标注，也不把跳过的整行吞入）；用户若划过两行但中间漏掉整行，需要重划。
5. **画圈/打勾为启发式**：圆形、扁椭圆、陡峭 V 形按几何特征拒绝；极端手绘（非常扁的圈、带装饰的勾）可能误判为划线而生成高亮，或正常划线因抖动过大被误拒。阈值集中在 `PencilStrokeClassifier.Configuration`，可按真机反馈调整。
6. **扫描版 PDF / 无文字层**：没有可命中的字形 → `noTextHit` 静默拒绝，不伪造文字 Range；没有退出高亮工具或手写批注的独立模式。
7. **预览矩形是「每行连续段的外接矩形」**：不是按每个字形裁剪的精细高亮；与 Apple Books 的观感一致，但行内大空隙会被矩形覆盖。
8. **重复/重叠高亮**：同一 locator 去重；部分重叠的两次划线会生成两条独立 `BookHighlight`，与现有选区高亮行为一致；删除仍走现有「移除重点标示」菜单，无 Pencil 橡皮擦专门入口。
9. **Pencil 起点容差 10pt**：从页边距（正文框外）起笔不会触发；若未来正文视图 inset 改变，坐标公式已包含 `textContainerInset + lineFragmentPadding`。
10. **不需要 / 未实现**：Undo/Redo（项目原本没有 Pencil 专用的编辑历史）、手写批注层、hover 预览、多笔合并。

## 未完成项

- 真机 Apple Pencil 验收（本环境无设备）。
- 多栏 / RTL / 竖排版式的专项验收（解析器当前不产出）。
- 若产品需要「圈选后插入高亮」或「手写批注」的明确工具模式，需要在工具切换层增加模式仲裁（当前按规格默认一律把画圈视为涂鸦拒绝）。
