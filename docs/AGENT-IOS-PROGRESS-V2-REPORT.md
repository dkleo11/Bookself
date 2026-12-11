# iOS 打开书进度修复报告（fix/ios-progress-v2）

- 分支：`fix/ios-progress-v2`（base `4bbafcb`）
- 范围：阅读记录恢复落页 + 服务器进度应用回 `LibraryStore` + 拉取记录漂移纠正
- 未改动：进度条 scrub / 页脚几何（另一批代理负责）

## 1. 根因（实测证据）

《伦敦蒙难记》，iPhone 17 Pro，当前排版 560 页：

```
loadReadingRecord resultProgress=0.6553 resultPage=154
pageFromRecordLocator key=OEBPS/text00012.html chapterIndex=12
  resolved=3470 page=12 anchorsForChapter=1 firstPage=12 lastPage=12 totalAnchors=19
restore 分页完成 recordPage=154 recordProgress=0.6553 count=560 newIndex=12
```

- 服务器记录：`progress=0.6553191489361702`、`page=154`、
  `locator=ep:OEBPS/text00012.html:3470:0:孙中山手书大总统誓词…`。
- 本机 `library.json`：`progress=0.0232`（2%，章起始页 12/560 留下的坏值）。
- `ReaderView.repaginate()` 恢复时先调用 `pageFromRecordLocator()`；此时
  `paginated` 还没赋值，`pageAnchors()` 回退到 `parsedBook.chapters` 的
  **章节级锚点**（19 章 = 19 条、`startOffset=0`），所以 locator 只能解到
  第 12 章起始页 12，丢失了 3470 的章内偏移 → 打开落在第 13 页 / 2%。
- 此外本书页数比例 65.5% 与字符比例 53.7% 不一致（书末大量插图 / 附录页），
  即使锚点改成逐页，跨排版时按字符偏移也不如 `progress`（页数比例）可靠。

## 2. 改动

### 2.1 恢复位置以 progress / page 为主（ReaderPageLogic.swift）

新增纯函数 `ReaderPageLogic.resolveRestoredPage(pageNumber:progress:pageCount:locatorPage:)`：

1. 主值 = `restorePosition(pageNumber:progress:pageCount:)`：
   - 页号在当前排版内且与 progress 自洽（±1.5 页）→ 原样用记录页号；
   - 越界 / 与 progress 不自洽 → 按 progress 换算（绝不夹到最后一页）。
2. locator 仅两种情况采用：
   - `progress <= 0`（缺失 / 老记录 / 外部工具只写 locator）→ 直接用 locator 页；
   - locator 页与主值相差 ≤ `max(2, 2% 总页数)` → 用 locator（同排版下更精确，
     可消掉 progress 的取整差）。
3. 偏差超过容差（实测 12 vs 366，差 354 页，容差 11）→ 弃用 locator，取 progress。

`ReaderView.repaginate()` 的 `awaitingPageRestore` 分支改为调用该函数。

**验收口径**：书库显示 66% → 打开落在 560 页的第 367 页（0 基 366）。

### 2.2 pageFromRecordLocator 使用当前分页结果（ReaderView.swift）

- 新增 `ReaderView.pageAnchors(for: [BookPaginator.Page])`，用本次刚算出的
  `result.pages` 生成逐页锚点（`chapterKey` + `startOffset` + 页长）。
- `pageFromRecordLocator(pages:)` 接收 `result.pages`，不再依赖尚未赋值的
  `paginated`；`repaginate` 恢复时传 `result.pages`。
- 老记录（progress 缺失）也能按字符偏移精确落页，不再只能落到章首页。

### 2.3 打开书时把记录进度应用回 LibraryStore

- `LibraryStore.applyReadingRecord(bookID:progress:page:touchLastOpened:)`：
  写回 `progress` + `currentPage`，变化时 `save()`，服务器书继续走
  `publishLocalHomeIndexChange()` + `scheduleHomeSync()`（卡片 / 详情页 / 首页刷新）。
- `ReaderView.prepareBook()` 在 `applyRecord(record)` 后调用
  `applyRecordProgressToLibrary(record)`，打开即以服务器记录为准回写书架，
  不等分页完成；空记录（`progress <= 0`）不是权威，不会把本机有效进度抹成 0。
- `RecordSyncUI.apply` 改走 `LibraryStore.applyReadingRecord`，同步落地时也一并
  回写页码。

### 2.4 pullRecords 指纹未变也纠正进度漂移（ReaderSyncCoordinator.swift）

- `RecordPullGate.driftedProgress(baseline:local:)`（SidecarStore.swift）：
  文件指纹没变时，若 baseline 记录进度（>0）与本机 `book.progress` 不一致，
  返回应采用的服务器进度；空记录 / 进度一致返回 nil。
- `pullRecords` 在 `needsPull == false` 分支用 baseline 应用进度到书架；
  仍保留 pending 书跳过（不覆盖未上传改动），也不逐本读侧车。

## 3. 单元测试（已写入，未执行）

`BookselfTests/ReaderProgressRestoreTests.swift`：

- `testOpenUsesServerProgressWhenLibraryStillHasLocalTwoPercent`
  - 本机 2% → 第 13 页；服务器 65.5319% / 560 页 → 第 367 页（0 基 366）；
  - 记录 page=154 + 章节级 locator 页 12 → 恢复 366。
- `testLargeLocatorDeviationFallsBackToProgress`：容差 = max(2, 2%×560)=11，
  locator 12 与 progress 366 差 354 → progress 优先。
- `testProgressOnlyRestoresToRatioPage`：只有 progress 时按比例恢复。
- `testLocatorIsUsedWhenProgressMissing`：progress=0/NaN 时 locator 精确落页。
- `testLocatorWithinToleranceRefinesProgressPage`：差 ≤4 页（200 页 / 2%）采用
  locator；差 5 页弃用。
- `testSameLayoutRecordPageIsExact`：同排版 page/progress 自洽时记录页号原样恢复。
- `testPullAppliesBaselineProgressWhenStampUnchangedButLibraryDrifted`：
  指纹相同（needsPull=false）+ baseline 66% vs 本机 2% → 漂移判据返回 66%。
- `testPullDriftGateIgnoresMatchingProgressAndEmptyRecords`：一致 / NaN / 空记录 /
  无 baseline 的行为边界。

测试目标已通过 `xcodegen generate` 加入 `Bookself.xcodeproj`。

## 4. 验证

- 主构建（任务给定命令，签名正常）：
  `xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-progress-v2 build`
  → `** BUILD SUCCEEDED **`。
- 测试编译（不启动模拟器、不执行测试）：
  `xcodebuild ... -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-progress-v2-tests build-for-testing CODE_SIGNING_ALLOWED=NO`
  → `** TEST BUILD SUCCEEDED **`（新增测试文件可编译）。
- 按任务约束未 boot / install 模拟器，未运行 `xcodebuild test`。

## 5. 风险与已知限制

1. **容差取 max(2, 2%)**：同一位置字符比例与页数比例天然可能差十几个百分点
   （插图 / 附录书）。差距超过容差时 locator 被弃用，恢复以书库显示的 progress
   为准——这是产品口径（显示 66% 就必须打开在 66% 附近），但同排版下若用户
   刚好读到字符密度异常的位置，页号可能差几页。
2. **`progress <= 0` 不视为权威**：打开书不会用 0 覆盖本机已有进度；老记录只有
   locator 时仍按 locator 落页。若服务器记录被旧客户端写成 progress=0/page=无效，
   会走 `openingRecordForScalarlessServer` 的既有逻辑。
3. **pullRecords 的漂移纠正依赖 baseline**：升级后首次同步若没有 baseline 指纹，
   `needsPull=true` 会整本拉取（现有行为）；已有 baseline 且指纹不变才用本地
   纠正路径。baseline 与服务器文件不一致的窗口（另一台设备刚写但指纹未更新）
   仍由指纹判据负责拉取。
4. **`LibraryStore.applyReadingRecord` 会触发首页同步**：打开书应用服务器进度后，
   服务器书会按既有 `markOpened` 路径发布本机首页镜像并防抖写 `home.json`，
   可能比旧实现多一次首页写盘；这是为了让首页/书库立即显示 66%，不是进度回写
   服务器记录。
5. **未做真机/模拟器 UI 验收**：按任务约束只做构建与单测落盘，恢复页 367/560
   的最终效果需父代理在真机日志或模拟器上复核。
