# Pencil P2 修复报告

日期：2026-12-10  
范围：`REVIEW-IOS-WAVE1-2.md` P2-8 / P2-9；`REVIEW-PENCIL-P1.md` P2-2 / P2-3。  
未改动 `ReaderView.swift` / `SelectableReaderText.swift`（另一代理在改），未改 Android，未 git commit。

## 改动

### 1. `ApplePencilInput.swift` — touchesEnded 吸收 coalescedTouches（P2-8）

- `touchesEnded` 现在先遍历 `event.coalescedTouches(for:)`，把 ended event 携带的
  最后一组历史采样全部并入真实轨迹，再追加主 touch 终点；越界点仍立即
  `cancelStroke(.outOfBounds)`。
- `predictedTouches` 不进入 ended 路径，抬笔时仍 `session.discardPredicted()`，
  预测段只用于预览。
- 抽出了纯值类型 `PencilEndSampleInput` + `static assembleEndedSamples(coalesced:main:)`：
  coalesced 全量在前，主 touch 终点在后；主 touch 的 timestamp 已出现在 coalesced
  末尾时不重复追加。抽出的原因：`UITouch`/`UIEvent` 无法在 XCTest 里合成，纯函数
  才能把「ended 也必须吸收 coalesced」锁成回归用例。

### 2. `PencilTextHitTester.swift` — averageLineHeight 跳过图片行（P2-9）

- 旧实现把 `lines.map(\.lineHeight)` 全量平均，一页大图能把行高拉到几百 pt，
  分类器的 scribble/check 阈值随之放大。
- 现在先按行过滤：任何含 `isPlaceholder`（U+FFFC/attachment）的行整行排除，
  且只保留至少有一个可命中文字单元的行；只用这些文本行的 `lineHeight` 求平均。
- 整页没有文本行（纯图片页）时退回 24pt。

### 3. 预览脏区接线层断言（REVIEW-PENCIL-P1 P2-2）

- 生产代码 `SelectableBodyTextView.updatePencilPreview` 未改（禁止修改该文件），
  但在 `BookselfTests` 里新增 `SetNeedsDisplaySpy`：测试期交换
  `UIView.setNeedsDisplay(_:)` 的实现，只记录目标 `SelectableBodyTextView` 的调用，
  其余视图原样转发，`tearDown` 无条件还原。
- `testUpdatePencilPreviewCallsSetNeedsDisplayPerDirtyRow` 逐次断言：
  - 首次出现只失效新行；
  - 跨行扩展只失效新增行（第 1 行不得重绘）；
  - 重复相同矩形 0 次重绘；
  - 清空预览失效全部旧行，且绝不出现整页 `bounds`。
- 若生产代码退回「整页 `setNeedsDisplay()`」或 old∪new 包围盒，该用例会失败。

### 4. 跨行白名单补 U+00AD（REVIEW-PENCIL-P1 P2-3）

- `PencilTextLayout.isBridgeWhitespace` 加入 `0x00AD`（soft hyphen）。TextKit
  hyphenation 在行末断字时插入不可见软连字符，跨行划一个被断字的单词此前会被
  误判 `disjointRuns`。
- 明确**不**把 ASCII `-` / U+2010 等可见连字符加入白名单：它们可能构成「只有一个
  `-` 的独立短行」，吞掉会破坏 P1-5 的短行拒判；用例同时锁住「可见连字符仍拒绝」。

## 新增/更新用例

`ReaderLogicVerify/PencilRunner/main.swift`（纯逻辑，`run_pencil.sh`）：

- 图片行 240pt 必须整行排除，平均行高 = 18；纯图片页 = 24；
- `abcd␭\nefgh`（U+00AD + 换行）跨行桥接为 `0..<10`；
- `abcd-\nefgh`（可见 `-`）仍 `disjointRuns(gap: 2)`。

`BookselfTests/PencilP1RegressionTests.swift`（真实 TextKit / 接线）：

- `testEndedAssemblesCoalescedHistoryBeforeMainTouch`：coalesced 全量 + 主点、
  相同 timestamp 去重、空 coalesced 退化单点；
- `testAverageLineHeightIgnoresImageAttachmentRows`：真实 `UITextView` + 200×200
  `NSTextAttachment`，图片行 >100pt，`averageLineHeight` 与同字体纯文本行高一致；
- `testSoftHyphenBridgesAcrossLines`：合成布局 U+00AD 桥接 / 可见 `-` 拒绝；
- `testUpdatePencilPreviewCallsSetNeedsDisplayPerDirtyRow`：setNeedsDisplay spy。

## 验证

| 命令 | 结果 |
|---|---|
| `sh ReaderLogicVerify/run_pencil.sh` | **49 checks, 0 failures**（较修改前 45 条 +4） |
| `xcodebuild test -only-testing:BookselfTests/PencilP1RegressionTests`（模拟器 iPhone 17 Pro，`-derivedDataPath /tmp/DDPencilP2c`） | **12 tests, 0 failures** |
| 全量 XCTest 同上 derivedData | **291 tests，2 skipped，3 个失败用例 / 35 条断言失败** —— 全部在 `CriticalFixRegressionTests`（`RecordSyncCoreTests.swift:681/728/752/756`，机械 alt 图注过滤）。与 Pencil 无交集，属另一代理正在修改的 P2-10 工作，本任务未触碰 |

Pencil 相关套件与 `run_pencil.sh` 均全绿；全量失败项与本次改动无共享代码路径。

## 已知边界

- ended coalesced 只能覆盖组装纯逻辑，`UITouch`/`UIEvent` 无法在单测里伪造；
  真机 Pencil 的 ended 采样仍需实机验证。
- 跨行白名单只认 U+00AD；如未来 TextKit 以可见连字符字符（U+2010）表示断字，
  需要单独评估（当前不加入以免误吞单字符短行）。
