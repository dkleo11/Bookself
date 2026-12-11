# iOS 合并报告：服务器书库导入自动上传

- 集成分支：`integration/ios-wave3`
- 合入分支：`fix/ios-import-shelf`（tip `a58e3a5` feat(ios): 服务器书库导入自动上传并创建阅读记录）
- 合并前基点：`a7d1b55`（fix(pdf): 已读完的书重读从 progressBeforeFinish 落页）
- 合并提交：`a84b943`（两父提交 `a7d1b55` + `a58e3a5`）
- 修复提交：`bde3c42`（fix(test): 恢复 locator 容差落页 / PDF 越界标注归零，附合并报告）
- 未 push，仅本地提交。

## 1. 合并与冲突处理

### 1.1 实际冲突情况

`git merge fix/ios-import-shelf --no-ff` 由 ort 策略**自动合并成功，没有产生文本冲突标记**。预期中的三个文件情况如下：

| 文件 | 结果 | 说明 |
| --- | --- | --- |
| `Bookself/Models/LibraryStore.swift` | 自动合并 | 双方改动落在不同区域：导入分支改 `upsertImported` 返回值并新增 `replaceImportedWithServerBook` / `serverBook` / `nonisolated stableRemoteID`；集成分支改 `markOpened(resumeIfFinished:)`、`keepsLocalResumeState`、home 合并与防抖。 |
| `Bookself/Features/Library/LibraryView.swift` | 自动合并 | 导入分支改「位置」语义与 `importBooks` 上传流程（约 105 / 444 行）；集成分支改玻璃按钮命中区 `glassHitArea`（约 700+ / 1000+ 行），互不重叠。 |
| `Bookself/Services/ImportService.swift` | **无改动、无冲突** | `git diff 6e3f8ff...a58e3a5 -- Bookself/Services/ImportService.swift` 为空；该分支新增的是独立文件 `Bookself/Services/ServerImportService.swift`，未修改 `ImportService`。 |
| `Bookself/Services/ReaderSyncCoordinator.swift` | 自动合并 | 仅把 `identity(for:)` 标记为 `nonisolated`，另有一处 `pdfMarks` 描述文案，均与集成分支不冲突。 |
| `Bookself.xcodeproj/project.pbxproj` | 自动合并 | 新文件 `ServerImportService.swift`、`ServerImportShelfTests.swift` 已加入对应 target。 |

自动合并后逐个区域核对了双方语义，未出现「同一段代码被单方覆盖」的情况：

- **导入侧语义保留**：书库位置选中服务器 → 先本机导入（失败不丢书）→ 上传到 `settings.folderPath` → 同名冲突不覆盖 → 回读大小校验 → 替换为服务器书并写初始阅读记录；位置为「本机 / 全部」或服务器未配置时保持纯本机导入并提示原因。
- **集成分支语义保留**：已读完重读（`markOpened` 的 `resumeIfFinished` 自动取消已读完、`progressBeforeFinish` 落页）、`keepsLocalResumeState` 防止远端旧「已读完」打回 100%、home 合并/防抖、玻璃按钮整块命中区、PDF 阅读器与文件大小位置行均未被合并覆盖。
- 编译通过（见第 2 节），说明新增 API（`Book.remoteSize`、`LibraryStore.serverBook`、`replaceImportedWithServerBook` 等）与集成分支现有模型一致。

### 1.2 合并带进来的文件

```
Bookself.xcodeproj/project.pbxproj            |   8 +
Bookself/Features/Library/LibraryView.swift   |  98 ++++--
Bookself/Models/LibraryStore.swift            |  81 ++++-
Bookself/Services/ReaderSyncCoordinator.swift |   2 +-
Bookself/Services/ServerImportService.swift   | 244 +++++++++++++
BookselfTests/ServerImportShelfTests.swift    | 226 +++++++++++++
docs/AGENT-IOS-IMPORT-SHELF-REPORT.md         | 163 +++++++++
```

## 2. 构建

命令（与任务给定一致）：

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-wave3
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-wave3 build
```

结果：**BUILD SUCCEEDED**（Xcode 26.3 / iOS Simulator SDK，目标 iPhone 17 Pro 模拟器）。

## 3. 全量单元测试

命令在构建命令基础上改为 `test`，并输出 result bundle：

```bash
xcodebuild test -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-wave3 \
  -resultBundlePath /Users/leo/.hermes/cache/scratch/test-ios-import-merge.xcresult
```

### 3.1 最终结果

- **总计 446 个用例**
- **失败 0**
- **环境跳过 15**
- 实际执行耗时约 12.9 秒
- 新导入测试 `ServerImportShelfTests`：12 个用例全部通过
- 结果包：`/Users/leo/.hermes/cache/scratch/test-ios-import-merge.xcresult`
- 全量日志：`/Users/leo/.hermes/cache/scratch/test-ios-import-merge-full.log`

### 3.2 合并后首跑失败（均为合并前既有问题）

首次跑全量时为 **4 个用例 / 5 条断言失败**。已用 `a7d1b55` 的独立 worktree 只跑这两个测试类复现，确认**合并前同样失败**，与本次合并无关（合并 diff 未触及这两个文件）：

| 用例 | 断言 | 实际 |
| --- | --- | --- |
| `PDFMarkTests.testNormalizedCoordinatesAreClamped` | `rect.w == 0` | 0.5 |
| `ReaderProgressRestoreTests.testOpenUsesServerProgressWhenLibraryStillHasLocalTwoPercent` | 页 366 / 不等于 12 | 12 |
| `ReaderProgressRestoreTests.testLargeLocatorDeviationFallsBackToProgress` | 页 366 | 12 |
| `ReaderProgressRestoreTests.testLocatorWithinToleranceRefinesProgressPage` | 容差外回到 99 | 104 |

修复方式（未删除、未放宽任何测试）：

1. `Bookself/Features/Reader/ReaderPageLogic.swift`：`resolveRestoredPage` 之前**无条件返回 locator**，与自身文档和测试约定不符。恢复为文档口径：
   - progress 缺失（≤0）→ locator 兜底；
   - locator 与 progress 换算页偏差 ≤ `max(2, 2% 总页数)` → 采用 locator（保留「同排版 locator 更精确」的原有修复意图）；
   - 偏差更大 → 回退 progress（防止分页器未就绪时解出的章节起始页把 66% 打回 2%）。
2. `Bookself/Models/PDFMark.swift`：`PDFMarkRect.clamped` 对**完全落在页面外**的矩形（如 `y = 1.4`）会留下 `w = 0.5, h = 0`。现在整块越界时宽高归零，`sanitized` 会丢弃该无效标注；部分越界矩形仍按原逻辑保留并裁剪高度。

修复后该两个测试类 22 个用例全通过，随后全量 446 全通过。

### 3.3 环境跳过用例（15 个）

| 用例 | 原因 |
| --- | --- |
| `CriticalFixRegressionTests.testCatBookNoteBlocksStayOutOfBodyButStillPopup` | 书库未挂载 |
| `CriticalFixRegressionTests.testCatBookTextContractMatchesAndroid` | 书库未挂载 |
| `CriticalFixRegressionTests.testFootnoteMigrationOnRealCatBookRecord` | 真实书 / 侧车记录不在本机（/Volumes 未挂载） |
| `CriticalFixRegressionTests.testLondonBookImagesDoNotGetMechanicalCaptions` | 书库未挂载 |
| `CriticalFixRegressionTests.testLondonChapterTitlesAreDecorativeNotNavigableLinks` | 书库未挂载 |
| `CriticalFixRegressionTests.testLondonChapterTitlesUseLinkBlueWithoutLinkAttribute` | 书库未挂载 |
| `CriticalFixRegressionTests.testLondonContentsPageChapterLinks` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testAllChapterHeadingsAreDecorativeLinks` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testAllReaderThemesTitleColorIsThemeText` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testAnnotationOverTitleKeepsGlyphColor` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testChapterFiveTitleAcrossStylesAndWidths` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testChapterFiveTitleAttributesFullRenderPath` | 书库未挂载 |
| `LondonTitleColorRegressionTests.testChapterFiveTitleIsDecorativeWithoutTarget` | 书库未挂载 |
| `IsolatedSMBTests.testReadingTimeAndProgressOverLoopbackSMB` | 需设置 `BOOKSELF_LOOPBACK_SMB=1` 的隔离 SMB fixture |
| `RemoteCoverTests.testRemoteZipReaderMatchesLocalExtraction` | 无可用 EPUB fixture（`BOOKSELF_TEST_EPUB` / fixture.epub） |

以上均为依赖外部素材 / 挂载卷 / 环境的既有跳过，不属于本次改动失败。

## 4. 能否装机

- **模拟器：可以装机并启动。** 已用 `xcrun simctl install 338E8B41-4BDC-413F-AD40-1103763BDC6E .../Bookself.app` 安装，`simctl launch com.leo.bookself` 成功拉起后正常退出。
- **真机：本次未验证。** 只产出 Simulator Debug 产物；真机安装需要开发者签名 / provisioning profile，本次任务未做 Archive 或真机签名验证。代码层面无编译错误，具备继续做真机包的前提。

产物路径：`/Users/leo/.hermes/cache/scratch/dd-ios-wave3/Build/Products/Debug-iphonesimulator/Bookself.app`

## 5. 结论

- `fix/ios-import-shelf` 已合入 `integration/ios-wave3`（merge `a84b943`），无文本冲突，双方语义经核对与编译验证均保留。
- Debug 构建通过；全量 446 用例 0 失败（15 项环境跳过）。
- 合并前既有 5 条断言失败已按测试约定修复，未删改测试。
- 未 push。
