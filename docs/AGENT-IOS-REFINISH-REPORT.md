# iOS 重新阅读已读完的书：进度记录与自动取消已读完

- 分支：`fix/ios-refinish`（base `29aee4a`）
- 范围：`Bookself/Features/Reader/`、`Bookself/Models/LibraryStore.swift`、单测与工程文件
- 未改动 `Bookself/Features/PDF/`（由另一代理负责）

## 1. 现状与根因

`markFinished` / `toggleFinished` 的完成分支会把一本书置为：

- `isFinished = true`
- `progress = 1`
- `progressBeforeFinish = 完成前的进度`
- 完成状态时间戳 `finishedStateDate = now`

重开这本书时，阅读器从侧车记录恢复位置，而记录里的 `progress` 通常就是 1（或末页页码 / 末页 locator），所以会直接落到 100% 末页；`applyRecordProgressToLibrary` 还会把这个 100% 回写书架。

翻页本身**没有**被 `ReaderPageLogic.canWriteProgress` 拦住：只要 `contentLoaded && contentAvailable && userMovedPage`，`persistPageProgress` 就会写入新进度。真正阻止「重新阅读」生效的是下面几处：

1. `LibraryStore.markOpened` 只改 `progress` / `lastOpened`，不会把 `isFinished` 置回 `false`，也不清 `progressBeforeFinish`；书库 / 详情页因此一直停在「已读完」，`progressText` 也一直返回「已读完」。
2. `homeIndexFromBooks` 继续把 `isFinished = true` 写进 `home.json`，首页「已读完」分区和服务端记录都被维持。
3. `applyHomeIndex` 只按 `updatedAt` 采纳完成状态：服务器上更早写下的 `isFinished=true` 可能在本机重新阅读后把状态打回 100%。
4. 打开已读完的书时，恢复落页直接使用记录里的 100% / 末页页码，没有使用 `progressBeforeFinish`。

结论：拦截点不在 `canWriteProgress` / 记录写入队列，而在「进度写入 → 完成状态机」缺少自动转换，以及打开时的恢复口径。

## 2. 修复内容

### 2.1 翻页自动取消已读完（`LibraryStore.markOpened`）

`markOpened(_:progress:resumeIfFinished:)` 新增 `resumeIfFinished` 参数（默认 `true`，即用户真实阅读）：

- 写入 `progress < 1` 且书当前是 `isFinished` 时：
  - `isFinished = false`
  - `progressBeforeFinish = nil`
  - 更新完成状态时间戳（与 `toggleFinished` 的取消分支同口径）
- 普通翻页不碰完成状态时间戳；`progress = 1` 时保持已读完，交给 `markFinished` 的幂等 guard。
- 服务器书会立即发布本机首页镜像，并以 `delay: 0` 写回 `home.json`（`isFinished=false`），不走普通翻页的 3 秒防抖。
- 程序化落页（恢复位置 / 重排）传 `resumeIfFinished: false`，打开书本身不会取消已读完；只有用户翻页 / 拖进度条才会。

`ReaderView.persistPageProgress` 原本就调用 `markOpened(book, progress:)`，因此翻页路径无需额外判断即自动生效；PDF 阅读器的用户翻页回调同样调用 `markOpened(progress:)`，也自动获得该行为（未改 PDF 目录）。

### 2.2 重开落页优先 `progressBeforeFinish`（`ReaderView` + `ReaderPageLogic`）

- 新增 `ReaderPageLogic.resumeProgressAfterFinish(progressBeforeFinish:)`：
  - 有有效快照 → 用它（0…1）；
  - 无快照 / 非法值 / 快照本身为 100% → 返回 0（第一页）。
- `ReaderView.prepareBook` 在打开时读取书库当前书：
  - 已读完：不把记录里的 100% 进度回写书架，覆盖本次恢复用的 `recordProgress` 为完成前进度，清空 `recordPageNumber` / `recordLocator`（它们都指向末页），并清掉旧的 UserDefaults 页号缓存；
  - 未读完：保持原有「记录进度回写书架」行为。
- `adoptRestoredPage` 对「正在打开已读完的书」跳过书架进度写入：恢复落页是程序化定位，等用户真的翻页时再由 `markOpened` 取消已读完并写入新进度。

### 2.3 服务端兼容

- iOS 侧车 `BookRecord` 没有 `isFinished` 字段；服务端的「已读完」状态由 `home.json` 的 `HomeIndexEntry.isFinished` 承载。取消已读后 `homeIndexFromBooks` 写入的是 `isFinished=false`，完成状态 `updatedAt` 使用刚更新的完成状态时间戳。
- 阅读记录写回（`ReaderSyncCoordinator.performReaderSave`）保持原有 `withScalars` 规则：用户翻页产生的 `progress/page/locator` 作为本次写入方胜出，不会被打开时读到的服务器 100% 标量覆盖。打开时的「服务器记录优先」逻辑未改动，仍只在打开时生效。
- 新增 `LibraryStore.keepsLocalResumeState(local:entry:)` 并在 `applyHomeIndex` 使用：本机未读完、读到一半（`0 < progress < 1`）、最后一次打开不早于远端条目，且远端条目是 `isFinished=true` 时，不采纳远端的完成状态，并把本机完成状态时间抬到该条目之后；真正更晚的远端完成状态仍可覆盖。这样服务器上更早的「已读完」不会把本机正在重新阅读的书打回 100%。

## 3. 单元测试（`BookselfTests/FinishedRereadTests.swift`）

- `testPageTurnAfterReopenClearsFinishedAndPersistsProgress`：`markFinished` → 重开翻页 → `isFinished=false`、`progress` 已写入、`progressBeforeFinish=nil`、`progressText="50%"`，并校验 `library.json` 落盘内容。
- `testOpeningWithoutPageTurnKeepsFinishedState`：只打开不翻页，已读完状态与完成前快照保持不变。
- `testProgrammaticRestoreDoesNotCancelFinished`：程序化落页带进度也不能取消已读完。
- `testFinishedResumeUsesProgressBeforeFinish`：重开落页用 42% 而不是记录里的末页 / 100%。
- `testFinishedResumeWithoutSnapshotStartsAtFirstPage`：没有快照时回第一页，不落末页。
- `testFinishedResumeTreatsFullProgressSnapshotAsFirstPage`：100% 快照视为无效落点。
- `testServerFinishedEntryDoesNotOverrideLocalRereading`：服务器更早的 `isFinished=true` 不覆盖本机重新阅读。
- `testServerFinishedEntryAppliesWhenLocalHasNotStartedRereading`：本机尚未开始重读时仍采纳服务器完成状态（保证 guard 不过宽）。
- `testKeepsLocalResumeStateOnlyForActiveReading`：纯判定边界。

测试文件已加入 `BookselfTests` target（`Bookself.xcodeproj/project.pbxproj`）。

## 4. 构建与验证

按任务指定命令执行：

```
cd /Users/leo/Desktop/.bookself-wt/ios-refinish && \
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-refinish build
```

结果：`** BUILD SUCCEEDED **`。

另外执行 `build-for-testing`（同一 destination / derivedData）确认单测可编译，结果 `** TEST BUILD SUCCEEDED **`；按要求未安装 / 启动模拟器、未执行 `test`。

## 5. 改动文件

- `Bookself/Models/LibraryStore.swift`：`markOpened` 自动取消已读完；`keepsLocalResumeState` + `applyHomeIndex` 服务端完成状态守卫。
- `Bookself/Features/Reader/ReaderView.swift`：已读完书重开时的落页覆盖、跳过记录 100% 回写书架、恢复落页不写书架进度。
- `Bookself/Features/Reader/ReaderPageLogic.swift`：`resumeProgressAfterFinish` 纯逻辑。
- `BookselfTests/FinishedRereadTests.swift`：新增回归测试。
- `Bookself.xcodeproj/project.pbxproj`：把测试文件加入 `BookselfTests` target。

## 6. 边界与后续

- `Bookself/Features/PDF/` 未改动。PDF 的用户翻页通过 `markOpened(progress:)` 同样会取消已读完；但 PDF 打开时的初始落页在 `PDFReaderController` 内按记录进度恢复，仍可能落到末页，需 PDF 代理在 PDF 目录内接入 `progressBeforeFinish`（本次受「不要动 PDF 目录」约束未改）。
- 本次只做了编译验证，未在模拟器上跑 UI / 单测（按任务要求）。
