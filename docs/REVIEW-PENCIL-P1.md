# Bookself Pencil P1 修复审查（P1-3 / P1-4 / P1-5，只读）

- 日期：2026-12-10
- 审查对象：`docs/AGENT-PENCIL-P1-REPORT.md` 及其声称的改动
  `PencilPreviewInvalidation.swift`、`PencilTextHitTester.swift`、
  `SelectableReaderText.swift`、`BookselfTests/PencilP1RegressionTests.swift`、
  `ReaderLogicVerify/PencilRunner/main.swift`、`ReaderLogicVerify/run_pencil.sh`、
  `Bookself.xcodeproj/project.pbxproj`。
- 对照基线：`docs/REVIEW-IOS-WAVE1-2.md` §2 P1-3 / P1-4 / P1-5。
- 约束：未修改源码/测试/报告，未 commit，未 boot/kill 模拟器；仅写本文件。
- 运行环境：已 boot 的 iPhone 17 Pro（`338E8B41-4BDC-413F-AD40-1103763BDC6E`），
  独立 derivedDataPath `/tmp/DDReviewPencilFix`。

## 0. 结论摘要

- **P0：无。** 未发现崩溃、数据丢失或主线程必现死锁。
- **P1：无新增阻断项。** 三项 P1 均有实质修复与可复跑断言：
  - P1-3 **已解决**：预览脏区改为逐行矩形列表差集，不再用 `old∪new` 包围盒。
  - P1-4 **已解决**：真实 `UITextView` + `NSLayoutManager` 的桥接用例已进入
    `BookselfTests`，`Executed 8 tests, 0 failures` 可复跑。
  - P1-5 **已解决**：run 合并按行判断，1 字符中间行 gap=3 被 `disjointRuns`
    拒绝；`run_pencil.sh` 45/45。
- **P2：** 4 条（全量测试数字不可复跑、P1-3 接线层缺少断言、桥接/短行测试的
  已知边界、脚本/行号文档漂移），见 §3。
- **测试数字：** `run_pencil.sh` 的 45/45 和 P1 定向 XCTest 的 8/8 可复跑；
  报告声称的“全量 270 项 / 2 skipped / 0 failures”在当前工作区**不可复跑**
  （当前为 272 项 / 2 skipped / 1 个测试失败，6 个断言；失败在非 Pencil 的
  `CriticalFixRegressionTests`，见 §4）。

## 1. P0（阻断/确定数据丢失）

无。此次三项改动均为预览、测试、命中合并逻辑；没有改正文属性、locator、
持久化格式或 Pencil 提交链路。

## 2. P1（按原三条逐项判定）

### P1-3 预览脏区：old∪new → 每行矩形差集 —— **已解决**

**实现证据**

- `Bookself/Features/Reader/PencilPreviewInvalidation.swift:23-55`：
  `dirtyRects(from:to:)` 先按 0.5pt 容差匹配 old/new 的每个行分段矩形，
  只把未匹配的 old（removed）和 new（added）作为脏区；随后用
  `covers`（`PencilPreviewInvalidation.swift:72-74`）折叠“同一行变大/变小”
  的新旧重复矩形，结果按 `(minY,minX)` 稳定排序。
- `Bookself/Features/Reader/SelectableReaderText.swift:1069-1080`：
  `updatePencilPreview` 不再计算 `oldUnion ∪ newUnion`，改为
  `PencilPreviewInvalidation.dirtyRects(from: oldRects, to: rects)`，
  并逐个 `setNeedsDisplay(rect.insetBy(dx:-2, dy:-2))`；空集合直接返回。
- `SelectableReaderText.swift:1095-1104`：`draw(_:)` 只绘制与本次 dirty
  rect 相交的 preview 矩形，未变化的行不会被重新绘制。
- 预览矩形来源为 `ApplePencilInput.swift:326-338` 的
  `result.segments.map(\.rect)`；`PencilTextHitTester.makeSegments`
  （`PencilTextHitTester.swift:301-340`）按 `lineIndex` 分行产生矩形，
  因此差集的粒度确实是“行分段”，不是整页包围盒。

**断言证据**

- `ReaderLogicVerify/PencilRunner/main.swift:444-483`：
  9 条 checks，覆盖空集、首次出现、跨行扩展只脏新增行、
  `[row1,row2,row3] → [row1,row2,row3,row4]` 只脏 `row4`、
  同行变长/变短、清空、顺序变化无脏区、换行两行均脏。实跑
  `Pencil checks: 45, failures: 0`。
- `BookselfTests/PencilP1RegressionTests.swift:225-254`：同样的
  `dirtyRects` 断言；`:256-267` 验证生产 `SelectableBodyTextView`
  保存/重复更新/清空 `pencilPreviewRects`。

**判定：已解决。** 关键反例（追加第 4 行时 old∪new 会退化成 1–4 行包围盒）
已被精确断言为只脏 `[row4]`。唯一残留是接线层没有直接观测
`setNeedsDisplay` 的脏区面积（见 P2-2），但生产代码路径本身正确。

### P1-4 真实 TextKit 桥测试 —— **已解决**

**实现证据**

- `Bookself/Features/Reader/PencilTextHitTester.swift:414-480` 的
  `PencilTextLayout.make(in:)` 现在是生产被测对象；测试直接创建
  `UITextView`，访问 `textView.layoutManager`（会进入 TextKit 1
  兼容模式，运行日志已确认），并调用 `ensureLayout(for:)`。
- 测试过程中修正了桥接层坐标 bug：`boundingRect` / `usedRect` 返回
  container 坐标且行首已包含 `lineFragmentPadding`；旧实现再加一次
  padding 会使所有字符框整体偏移 5pt。现 `PencilTextHitTester.swift:430-434`
  只叠加 `textContainerInset`。
- 生产阅读器 `SelectableReaderText.swift:1189-1190` 的
  `textContainerInset = .zero`、`lineFragmentPadding = 0`，故该修复在现网
  是潜在隐患修复，不改变当前阅读器的坐标；测试把非零 padding 口径锁住。

**断言证据**

- `BookselfTests/PencilP1RegressionTests.swift` 共 8 个真实桥测试：
  - `:17-67` 三行真实排版：行片段数 3、逐 UTF-16 单元一个 box、
    location 连续、换行 box 标记、每个字符框与
    `UITextView.firstRect(for:)` 的 x/y 对齐（±1pt）、行框不越界、
    `make` 不改 `attributedText`；
  - `:71-90` `textContainerInset`（top 24 / left 18）整体平移；
  - `:94-125` `NSTextAttachment` + U+FFFC 标记 `isPlaceholder` 且有真实宽高；
  - `:129-156` emoji surrogate 与连字文本 box 数恒等于 UTF-16 长度；
  - `:163-191` 真实排版 1 字符中间行 `abcdef\nx\nghijkl` 必须
    `disjointRuns(gap: 3)`；
  - `:195-221` 相邻行空白 gap 仍桥接为 `5..<13`。
- 实跑：
  `xcodebuild test ... -only-testing:BookselfTests/PencilP1RegressionTests` →
  `Executed 8 tests, with 0 failures`；测试日志明确出现
  `UITextView ... is switching to TextKit 1 compatibility mode because its
  layoutManager was accessed`，不是纯合成 `PencilTextLayout`。
- 文件已进入 `BookselfTests` 源文件列表：`project.pbxproj:68/363/556`
  （`PencilP1RegressionTests.swift in Sources`，测试 target），不是临时探针；
  `project.yml:58-62` 的 `sources: BookselfTests` 也会在重新 xcodegen 时包含它。

**判定：已解决。** 真实 TextKit 桥接层有可复跑的 XCTest；仍限制于模拟器/
TextKit 1，且未覆盖 RTL/多栏/真机字体度量（见 P2-3），但不影响本条验收。

### P1-5 gap 合并按行、1 字符短行不被吞 —— **已解决**

**实现证据**

- `Bookself/Features/Reader/PencilTextHitTester.swift:198-235`：
  run 合并携带 `lastLine`；同一行内才允许 `gap <= maxGapCharacters(3)`；
  跨行（`hit.lineIndex != last.lastLine`）只允许
  `gap <= maxWhitespaceGapCharacters(8)` 且
  `layout.isWhitespaceGap(from:to:)` 全为空白/换行；其余跨行 gap（包括
  1 字符中间行的 `\nx\n` gap=3）一律 `disjointRuns`。
- `PencilTextHitTester.swift:109-111` 的注释已改为“同一行内”语义。
- `PencilTextHitTester.swift:317-340` 的 `makeSegments` 本来就按
  `currentLine` 分行合并，预览分段粒度与新的 run 合并一致。

**fixture / 断言证据**

- `ReaderLogicVerify/PencilRunner/main.swift:145-169`：jump fixture 改为
  先到第一行上方、在 x=5（所有行文字 x≥20）竖直下降，真正绕开中间行；
  断言 `gap == 13`，实跑 45/45 通过。
- `main.swift:171-219`：新增 `abcdef\nx\nghijkl` 的 1 字符中间行
  （gap=3）和 2 字符中间行（gap=4）都必须 `disjointRuns`，均断言精确 gap。
- `main.swift:221-233`：同一行内 gap≤3 仍桥接（A/C 命中合并为 `0..<3`），
  防止修复误杀稀疏采样。
- XCTest 真实排版复验：`PencilP1RegressionTests.swift:163-221` 的
  1 字符短行拒绝与相邻行空白桥接。
- 实跑 `./ReaderLogicVerify/run_pencil.sh` → `Pencil checks: 45, failures: 0`
  （报告称原 33，新增 12）。

**判定：已解决。** 逻辑确实按 `lineIndex` 区分同一行/跨行；1 字符中间行
（gap=3）在合成 fixture 与真实 TextKit 排版中都返回 `disjointRuns(gap: 3)`。
已知边界：hyphenation/软连字符、跨行非空白的附件/占位符会被拒绝，
见 P2-3。

## 3. P2（不阻断，但应记录）

1. **全量测试数字不可复跑（非 P1 代码缺陷）。**
   `docs/AGENT-PENCIL-P1-REPORT.md:89` 声称全量
   `Executed 270 tests, with 2 tests skipped and 0 failures`。本审查在当前
   工作区（`/tmp/DDReviewPencilFix`，同一已 boot 设备）实跑：
   `Executed 272 tests, with 2 tests skipped and 1 test failed`
   （xcresult summary：passed 269 / failed 1 / skipped 2 / total 272；
   xcodebuild 汇总显示 6 个断言失败）。失败全部集中在
   `CriticalFixRegressionTests.testLondonChapterTitlesAreNotLinks`
   （`BookselfTests/RecordSyncCoreTests.swift:726-753`，断言在 `:749`）：
   第 1–6 章标题各被 1 个链接覆盖。该测试与 Pencil 无关，是当前工作区
   并发改动（`ImportService` 保留无效 href 为 `.decorative` 链接，
   `SelectableReaderText` 相应着色）与旧断言冲突；先行审查
   `docs/REVIEW-IOS-SYNC-P1.md:63-69` 已记录同一现象。P1 定向数字
   （`PencilP1RegressionTests` 8/8、`run_pencil.sh` 45/45）可复跑；
   但不能把报告的“全量 0 failures”当作当前工作区事实。
2. **P1-3 接线层没有直接断言 `setNeedsDisplay` 的脏区。**
   `PencilP1RegressionTests.swift:256-267` 只验证 `pencilPreviewRects`
   被保存/清空；`PencilRunner` 的 9 条 checks 只测纯函数
   `PencilPreviewInvalidation.dirtyRects`。生产 `SelectableBodyTextView`
   若未来改回整页 `setNeedsDisplay()`，这两类测试都不会失败。建议给
   `SelectableBodyTextView` 注入一个可观测的 `setNeedsDisplay` spy，或
   在 DEBUG 下记录每次 dirty 面积。文件定位：
   `SelectableReaderText.swift:1069-1080`（生产调用）；
   `PencilP1RegressionTests.swift:258-267`（现有弱断言）。
3. **真实桥测试与短行测试的已知边界未被锁住。**
   `PencilP1RegressionTests` 仅覆盖模拟器 TextKit 1、固定等宽字体、
   显式换行；未覆盖 RTL/多栏/不同系统字体的度量差异
   （报告 `docs/AGENT-PENCIL-P1-REPORT.md:52-56` 已承认）。
   `PencilTextHitTester.swift:224-225` 的跨行白名单只认
   `isBridgeWhitespace`（U+00AD 软连字符、hyphenation 占位不在内），
   跨行图片/附件占位也会被拒绝；当前 fixture 未覆盖这些版式
   （报告 `:76-79` 已列为限制）。这些是边界行为，不是本轮 P1 回退。
4. **文档/脚本小漂移。**
   `ReaderLogicVerify/run_pencil.sh:2` 仍写“直接编译两份生产纯逻辑文件”，
   实际 `:8-13` 编译三份（新增 `PencilPreviewInvalidation.swift`）。
   另外报告的行号引用（如 `SelectableReaderText.swift:1060-1071`）在当前
   文件已漂移到 `:1069-1080`，不影响代码审查结论，但报告应同步。

## 4. 可复跑验证（本审查实际执行）

| 命令 | 结果 |
|---|---|
| `./ReaderLogicVerify/run_pencil.sh` | `Pencil checks: 45, failures: 0`；含 P1-5 短行/jump/same-line 用例与 P1-3 脏区 9 条 checks |
| `xcodebuild test -project Bookself.xcodeproj -scheme Bookself -derivedDataPath /tmp/DDReviewPencilFix -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' -parallel-testing-enabled NO -only-testing:BookselfTests/PencilP1RegressionTests` | `Executed 8 tests, with 0 failures`；`** TEST SUCCEEDED **`；日志含 TextKit 1 桥接模式提示 |
| 同上命令去掉 `-only-testing`（全量） | `Executed 272 tests, with 2 tests skipped and 1 test failed`；唯一失败类 `CriticalFixRegressionTests.testLondonChapterTitlesAreNotLinks`（6 个断言），非 Pencil 路径 |
| `xcodebuild build`（同一 derivedDataPath，隐含在 test 构建阶段） | 构建通过；P1 测试可编译运行 |

- 未 boot/kill 模拟器：复用了审查开始时已 boot 的
  `iPhone 17 Pro (338E8B41-4BDC-413F-AD40-1103763BDC6E)`。
- 未修改源码、测试、报告、工程文件；本文件是唯一写入产物。
- `project.pbxproj` 新文件接线：`PencilPreviewInvalidation.swift` 在 app
  target Sources（`project.pbxproj:31/516`），
  `PencilP1RegressionTests.swift` 在 test target Sources（`:68/556`）。

## 5. 回归检查（Pencil 手势/命中/取消/提交、手指手势、性能）

- **手势：** `ApplePencilInput.swift:63-68` 仍只接收 `.pencil`，
  `cancelsTouchesInView = false`、`requiresExclusiveTouchType = false`；
  手指不经过 recognizer。P1 改动没有改这个文件。
- **命中：** P1-5 的新按行合并逻辑通过 `run_pencil.sh` 的单行、反向、
  稀疏、多行、跳行、1/2 字符短行、same-line gap 用例；
  P1-4 的真实桥测试通过；没有发现“正常多行高亮被误拒”的用例失败。
- **取消/提交：** `PencilStrokeClassifier` 的取消路径（`touchCancelled`、
  `pageChanged`、`appBackgrounded`、`layoutChanged`、`contentsOpened`、
  `systemSelectionActive`）在 `PencilRunner` 第 13 节仍全部通过；
  `ApplePencilInput.swift:301-324` 提交仍只用 classifier 的真实轨迹，
  预测点不进入 `commitSamples`（第 12 节断言 45/45 内通过）。
- **性能：** P1-3 的差集把每次预览更新限制在变化的行分段矩形内；
  `draw(_:)` 只绘制与 dirty rect 相交的 preview（`SelectableReaderText.swift:1095-1104`）。
  未做真机 `CADisplayLink`/Instruments 的 preview→draw 延迟测量，报告也已声明
  （`docs/AGENT-PENCIL-P1-REPORT.md:29-33/106`）；本审查无法替代真机帧率验收。
- **未验证项：** 无 Apple Pencil 真机；`PencilTextLayout.make` 的
  TextKit 1 兼容模式与模拟器字体度量；RTL/多栏/复杂组合字符/hyphenation。
  这些不改变三项“已解决”的代码/测试判定，但仍是交付前应记录的限制。

## 6. 最终判定

| 条目 | 判定 | 依据（摘要） |
|---|---|---|
| P1-3 预览脏区 | **已解决** | `PencilPreviewInvalidation.swift:23-55` 差集；`SelectableReaderText.swift:1069-1080` 逐 rect 失效；P1Runner 9 checks + XCTest 9 断言；关键 `[row1..row3]→[row1..row4]` 只脏 `[row4]` |
| P1-4 真实 TextKit 桥 | **已解决** | `PencilTextHitTester.swift:414-480` 真实 `make`；`PencilP1RegressionTests.swift:17-221` 真实 TextKit 8/8；`firstRect` 对齐、inset/attachment/surrogate/短行均有断言；非临时探针 |
| P1-5 gap 按行/短行 | **已解决** | `PencilTextHitTester.swift:198-235` `lastLine` + `isWhitespaceGap`；P1Runner `:145-233` 新 fixture 精确断言 gap=13/3/4 与 same-line 0..<3；真实排版 XCTest `:163-221` 复验；45/45 |

**总体：** 三项 P1 已实质修复，P0 无；可复跑证据是
`run_pencil.sh` 45/45 与 `PencilP1RegressionTests` 8/8。当前工作区的
全量 XCTest 因非 Pencil 的并发改动有 1 个失败测试（6 个断言），
与报告“全量 270/0”不一致，交付时应按当前工作区重新跑全量并记录该
外部失败，不能把报告数字当作 Pencil P1 的独立证据。

---

审查人：子代理（只读）。本文件是唯一写入产物；未改源码/测试/报告，未 commit。
