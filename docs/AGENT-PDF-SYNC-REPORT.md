# PDF 阅读记录跨端同步修复报告（2026-12-11）

## 结论

PDF 阅读记录不同步由三处根因叠加造成，已双端修复并实测：

1. **iOS 打开 PDF 恢复落页存在通知竞态**：`PDFView` 挂上 `document` 时先发一次「当前页 = 0」的 `PDFViewPageChanged`，把记录页 45（page 46）改成 0，随后的 `go(to:)` 又按 0 落页；用户只打开看一眼再退出，就会把服务器记录从 `page 46 / progress 0.1637` 覆盖成 `page 1 / progress 0.00356`（device 变成 iOS 的 `macbook-pro.local`）。这是用户看到「iOS 一开书进度就没了」的直接原因。
2. **两端恢复页判据不一致**：iOS 无条件信 `record.page`（越界会夹到末页），Android 只按 `progress` 反推、从不信 `page`。旧版 Android 曾把 PDF 当文本流分页，记录里的 page 可能属于另一套排版；两端各用一半规则，跨端落页会偏。
3. **pdfMarks 合并策略不一致**：iOS 按 `updatedAt` 整组 LWW，Android 按 id 并集。iOS 会把另一端新加的划线整组吞掉（本地记录较新时），Android 并集又可能把另一端已删除的划线复活；删除也没有跨端墓碑。

修复后同一本书（《毛主席语录》key `9e101d1f05fca918e3a3f973`）实测：
**iOS 写入 page 62 → Android 打开落在 62；Android 写入 page 64 → iOS 打开落在 64；iOS 画的 ink 在 Android 同页可见；Android 之前存的高亮在 iOS 同页可见。**

## 复现步骤（修复前，iOS build = 分支基线 b3856a8）

1. 服务器 `records/9e101d1f05fca918e3a3f973.json` 由 Android 写入：

```json
{
  "bookKey": "9e101d1f05fca918e3a3f973",
  "progress": 0.16370106761565836,
  "locator": "pdf:46",
  "page": 46,
  "pdfMarks": ["...5 条（4 条 page 142，1 条 page 45）"],
  "updatedAt": "2026-12-11T07:40:52Z",
  "deviceName": "sdk_gphone64_arm64"
}
```

2. iPhone 17 Pro 模拟器安装当前分支，打开《毛主席语录》→ 顶部页码显示 **1 / 281**（应显示 46 / 281）。
3. 直接点返回退出（未翻页、未画线）→ 服务器记录变成：

```json
{
  "progress": 0.0035587188612099642,
  "page": 1,
  "locator": "pdf:1",
  "pdfMarks": ["仍为 5 条"],
  "updatedAt": "2026-12-11T07:51:47Z",
  "deviceName": "macbook-pro.local"
}
```

4. 日志证实根因：

```
Bookself: PDF pageDidChange index=0 oldPageIndex=45 pending=true
Bookself: PDF jump target=0 currentPageIndex=0 pending=true
```

`pageDidChange` 先于初始落页发生，把 `pageIndex` 从 45 改成 0，随后 `jump` 目标已是 0。退出时 `persistFinal()` 因 `userChangedPosition` 被置真而写回服务器。

## 根因

### 1. iOS 初始恢复竞态（`Bookself/Features/PDF/PDFReaderController.swift`）

`configure(view:)` 里 `view.document = document` 会同步发出 `.PDFViewPageChanged`（index 0），`pdfViewPageDidChange()` 无条件 `pageIndex = 0`；之后 `jump(to: pageIndex)` 拿到的是 0。修复前 `pendingInitialJump` 既没在通知里挡，也没在 `go(to:)` 后等布局稳定。

### 2. 页号恢复判据（iOS `PDFReaderProgress.pageIndex` / Android `PdfReaderScreen`）

- iOS 旧逻辑：`recordPage > 0` 就 `min(max(recordPage - 1, 0), pageCount - 1)`，越界页号夹到末页；旧版 Android 的文本流页号（如 356/356）会被当成「已读完」。
- Android 旧逻辑：`progress > 0` 时完全忽略 `page`；`progress == 0` 时又信 `page`。两端各偏一半，跨端恢复不一致。

### 3. pdfMarks 合并（iOS `SidecarStore.mergedPDFMarks` / Android `mergeRecords`）

- iOS：整组按 `updatedAt` LWW。打开书后本地保存 `updatedAt` 一定最新，于是「本地那份」会覆盖远端——如果另一台设备在两次保存之间新增了划线，就会被整组吞掉。
- Android：按 id 并集，但没有跨端删除墓碑（删除只写本机 SharedPreferences），iOS 端整组 LWW 时删除能传，Android 并集时删除会复活。
- id 大小写：iOS 写大写 UUID，Android 小写；并集比较必须统一小写。

## 修法

### iOS（分支 `fix/ios-pdf-sync`，base `b3856a8`）

- `Bookself/Features/PDF/PDFReaderController.swift`
  - `pdfViewPageDidChange()`：`pendingInitialJump` 期间忽略页面变化通知（恢复闸门）。
  - `jump(to:)` 不再立即解除闸门；新增 `scheduleInitialRestore(in:)`：等首次布局 150ms 后落页，200ms 后校验 `view.currentPage == pageIndex`，最多 6 次；落点稳定才解除闸门。`configure` / `pdfViewDidLayout` 都会触发（布局重建后重试）。
  - `load()` 过滤 `pdfMarkDeletions` 中的划线；删除划线时把所有本机删除 id 写进 `pdfMarkDeletions`（持久化到记录）。
  - 保存（`persist` / `saveDirect`）在 `includeMarks` 时同时写 `pdfMarks` 和 `pdfMarkDeletions`。
- `Bookself/Models/PDFMark.swift`
  - `PDFReaderProgress.pageIndex(recordPage:progress:pageCount:)`：page 必须 1-based、在页数内且与 `progress` 自洽（±1.5 页）才采用；否则按 progress；越界页号不夹末页；`progress == 0 && page > 1` 落第 1 页。
- `Bookself/Services/SidecarStore.swift`
  - `BookRecord` 新增可选 `pdfMarkDeletions: [String]?`（小写 UUID，旧侧车缺键可解码）。
  - `merged()`：pdfMarks 改按 id 并集（同 id 取 `createdAt` 较新、同秒按内容签名确定性裁决），再按删除墓碑并集过滤；`pdfMarkDeletions` 取并集。
  - `collectionsEqual` / `hasNoCollections` / `isEmptyBody` / `cleanedForWrite` 都纳入 `pdfMarkDeletions` 并过滤已删 mark。
- `BookselfTests/PDFMarkTests.swift`：更新页号判据与 merge 语义，新增「越界页号不夹末页」「删除墓碑并集」「乱序收敛」用例（15 个 PDFMarkTests 全绿）。

### Android（分支 `fix/android-pdf-sync`，base `92f4da6`）

- `model/BookRecord.kt`
  - 新增可选 `pdfMarkDeletions: List<String>?` 与 `allPdfMarkDeletions`。
  - `mergeRecords`：pdfMarks 按 id 并集，删除墓碑并集后过滤；`cleanRecord` 规范化墓碑并过滤 mark；新增 `mergePdfMarkDeletions`。
- `model/PdfMarkGeometry.kt`：新增 `pdfPageIndexForRecord(recordPage, progress, pageCount)`，与 iOS 同判据（1-based、自洽 ±1.5 页、越界/污染按 progress，progress=0 且 page>1 落第 1 页）。
- `ui/screens/PdfReaderScreen.kt`：打开落页改用上述函数；`deletedMarkIds` 同时读取记录墓碑与旧版 SharedPreferences；`persistCurrent` 写 `pdfMarkDeletions` 并过滤已删 mark；unchanged 比较包含墓碑。
- `services/SidecarStore.kt`：`collectionsEqual` 纳入 `pdfMarkDeletions`（顺序无关）。
- 单测：`PdfMarkGeometryTest` 新增页号恢复用例；`PdfMarkSyncTest` 新增墓碑并集/清理用例。

## 实测证据（修复后）

设备：iPhone 17 Pro `338E8B41-4BDC-413F-AD40-1103763BDC6E`，Android `emulator-5554`；服务器 `~/mnt/pf/Books/.bookself/records/9e101d1f05fca918e3a3f973.json`。

> 测试完成后已把该记录与 `home.json` 恢复到测试前状态：`page 46 / progress 0.1637 / deviceName sdk_gphone64_arm64`。下面 JSON 中的 page 62/64 是实测过程快照，不是当前服务器状态。

1. **iOS 打开恢复**：同一记录（page 46）→ 顶部与底部均显示 `46 / 281`，页面正文即第 46 页；`PDFViewPageChanged` 日志不再出现「index=0 old=45 pending=true」导致的跳页。
2. **打开即退出不覆盖**：退出后记录保持 `page 46 / progress 0.1637 / updatedAt 07:40:52Z / device sdk_gphone64_arm64` 不变。
3. **iOS 写入 → Android 读取**：iOS 进度条拖到第 62 页并退出 →

```json
{
  "progress": 0.2206405693950178,
  "page": 62,
  "locator": "pdf:62",
  "updatedAt": "2026-12-11T08:15:31Z",
  "deviceName": "macbook-pro.local"
}
```

Android 打开同书 → 顶部 `62 / 281`、底部 `62 / 281`，页面内容与 iOS 第 62 页一致。
4. **Android 写入 → iOS 读取**：Android 竖向滚动到第 64 页并退出 →

```json
{
  "progress": 0.2277580071174377,
  "page": 64,
  "locator": "pdf:64",
  "updatedAt": "2026-12-11T08:19:29Z",
  "deviceName": "sdk_gphone64_arm64",
  "pdfMarkDeletions": [
    "2af9a9ea-87cc-4cbf-a5e3-5a60d96d6d62",
    "3df7570f-b4a6-409a-a2c8-052015721821",
    "b8967574-2cb8-49ab-83f5-1366fc6b450f"
  ]
}
```

iOS 打开同书 → AX 标题与底部均显示 `64 / 281`，正文为第 64 页。
5. **Android → iOS pdfMarks**：iOS 第 46 页曾显示 Android 早期写入的黄色高亮（id `2af9a9ea…`，page 45 0-based；对应文字「占据中国人口的百分之八十到九十…」）。该条后来被 Android 本机删除墓碑按新语义同步删除（见上面的 `pdfMarkDeletions`），属预期行为。
6. **iOS → Android pdfMarks**：iOS 在第 64 页用「自由划线」画一条笔迹（ink），服务器新增：

```json
{
  "id": "9E02F569-CC5B-4180-BDED-FA1171F55D4F",
  "page": 63,
  "type": "ink",
  "points": ["19 个归一化点"],
  "createdAt": "2026-12-11T08:21:15Z"
}
```

Android 打开同书第 64 页，页面上出现该黄色手划笔迹（截图 `android-reader-mark.png`）。
7. **服务端记录总览**：修复后记录 `pdfMarks` 5 条（4 条 page 142 高亮 + 1 条 page 63 iOS ink），`pdfMarkDeletions` 3 条（Android 本机旧删除），两端字段名、page 0-based、坐标 0–1 约定一致。

## 验证命令

- iOS：`xcodebuild ... -destination 'platform=iOS Simulator,id=338E8B41-...' -derivedDataPath ~/.hermes/cache/scratch/dd-ios-pdf-sync build` → **BUILD SUCCEEDED**
- iOS：`xcodebuild ... test-without-building -only-testing:BookselfTests/PDFMarkTests` → **15/15 passed**
- Android：`./gradlew :app:compileDebugKotlin :app:testDebugUnitTest` → **BUILD SUCCESSFUL**（testDebugUnitTest 全绿）
- Android：`./gradlew :app:assembleDebug` → **BUILD SUCCESSFUL**，`adb install -r` 成功

## 未做 / 已知限制

- iOS 文本层长按选字高亮、Android 文本层选词高亮没有在本轮用 UI 实测（ink 已实测；高亮数据链路相同且单测覆盖）。
- 划线删除的 UI 删除流程没有实机点击（墓碑合并有单测）；本次验证中 Android 的旧本机删除墓碑已实际写入服务器并同步删除。
- `pdfMarkDeletions` 是新增可选字段：旧客户端会忽略（iOS Optional / Android `ignoreUnknownKeys`），旧客户端写回时可能丢失墓碑，属旧版本兼容限制。
- 两端时钟差仍按现有 ±2 秒墓碑判据处理，未改。
