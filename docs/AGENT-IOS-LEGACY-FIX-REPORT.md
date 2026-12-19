# iOS 遗留项修复报告：isLoadingLibrary 无人消费 / pending 扫描未排除 reading-plan

分支 `fix/ios-legacy`（基线 `def5a82`，1.2.0 之后）。两条都是审计报告里的 IOS 侧遗留，
不是新问题。

## 一、`LibraryStore.isLoadingLibrary` 没有任何界面消费者

### 问题

`LibraryStore` 在大书库（`library.json` > `asyncLoadThreshold` = 512 KB）冷启动时把
读盘 + 解码挪到后台线程，后台期间 `books` 仍是空数组、`isLoadingLibrary == true`，
解码完成由 `applyLoad` 复位。注释写着「界面可以据此显示占位而不是书库空了」，但
`Features/` 里没有任何消费者：这段窗口里书库页的 `visibleBooks` 为空，直接落到
`LibraryEmptyShelf`，超大书库冷启动会先闪一下「这里还没有图书」。

### 改法

`Bookself/Features/Library/LibraryView.swift`

- `:199-218` 空态分支改成 `switch LibraryShelfPlaceholder.resolve(isLoadingRemoteShelf:isLoadingLibrary:)`：
  `.remoteLoading` → `LibraryLoadingShelf(message: "正在读取服务器书库…")`（文案与行为不变）、
  `.localLoading` → `LibraryLoadingShelf(message: "正在载入书库…")`、`.empty` → 原
  `LibraryEmptyShelf(...)`（含失败原因 + 就地重试）。
  `library.isLoadingLibrary` 就在 `:201` 传入 —— 这就是原来缺失的那条接线。
- `:1053-1085` 新增 `enum LibraryShelfPlaceholder`（`.remoteLoading` / `.localLoading` /
  `.empty` + 纯判定 `resolve`）与 `LibraryLoadingShelf` 的 `message` 参数。
  判定优先级：**服务器列目录 > 本机后台解码 > 真空态** —— 服务器书库也读 `library.books`
  （`serverBooks(for:)` 是它的派生），本机还没加载完时两条同时成立，保留服务器文案
  更贴近用户此刻看到的东西，也保证既有的服务器目录读取逻辑一字未动。

### 变异证据

1. **视图不消费**（把空态分支改回只判 `isLoadingRemoteShelf`，`resolve` 保留）：

```
error: ... : XCTAssertTrue failed - LibraryView 必须把自己的 library.isLoadingLibrary 传进空态占位判定（审计遗留：这个 @Published 没有消费者）
error: ... : XCTAssertTrue failed - 空态分支必须处理本机后台解码（localLoading），只保留服务器分支等于没接线
error: ... : XCTAssertTrue failed - 本机加载占位要有自己的文案（ProgressView + 正在载入书库…）
Executed 1 test, with 3 failures (0 unexpected) — ** TEST FAILED **
```

2. **判定丢分支**（`resolve` 里删掉 `if isLoadingLibrary { return .localLoading }`）：

```
error: ... : XCTAssertEqual failed: ("empty") is not equal to ("localLoading") - 本机大书库后台解码时必须是加载占位，不能显示「这里还没有图书」
Executed 1 test, with 1 failure (0 unexpected) — ** TEST FAILED **
```

3. **标志不置位**（`load()` 里删掉 `isLoadingLibrary = true`，等于旧行为里这个标志无意义）：

```
error: ... : XCTAssertTrue failed - 大书库冷启动必须在后台解码期间置 isLoadingLibrary = true（书库页据此显示占位而不是空态）
error: ... : XCTAssertEqual failed: ("0") is not equal to ("400") - 解码完成后大书库必须完整出现在内存里
Executed 1 test, with 2 failures (0 unexpected) — ** TEST FAILED **
```

三条都改回后复绿（`Executed 5 tests, with 0 failures`）。

**关于形状测试**：`testLibraryViewWiresIsLoadingLibraryIntoEmptyState` 断言的是源码形态
（`LibraryView.swift` 里存在 `isLoadingLibrary: library.isLoadingLibrary`、`case .localLoading:`、
`正在载入书库…`，且不再是 `LibraryLoadingShelf()`）。原因：`isLoadingLibrary` 是
`private(set)`，只能由真后台解码置位，SwiftUI `body` 没有可注入状态，工程也没有
ViewInspector 之类视图树断言依赖。所以「占位优先级」用行为测试
（`testEmptyShelfPlaceholderPrefersLoadingOverEmptyState`）覆盖，「视图确实接线」用形状断言
覆盖 —— 断言写成接线后的形态，删掉消费点必须失败（见变异 1）。

## 二、pending 扫描没排除阅读计划键

### 问题

P0-04 已把阅读计划元数据从 `pending/reading-plan.json` 搬到 `<server>/plan/`，新版本不再往
pending 写计划文件。但升级后的旧残留 / 异常路径仍可能留下 `pending/reading-plan.json`：
`LibraryStore.replayLocalFallbackCancelPendings` 扫 `pending/*.json` 时按「文件名去掉 .json
即 bookKey」处理，只要该文件能解码成 `PendingEdit` 且 `reason` 恰好是
`ReaderSyncCoordinator.cancelPendingReason`，就会被当成「本机回退的取消记录」重放，
并且因为 `backend.save` 成功被 `clearPending` 删掉 —— 计划文件被当成书写进记录后端。

### 改法

`Bookself/Models/LibraryStore.swift:1047-1052`（唯一一处 `pending/*.json` 扫描点）：

```swift
let key = String(name.dropLast(5))
// 阅读计划已迁到 `plan/`（P0-04），此处双保险：旧版本残留 / 异常路径写下的
// `pending/reading-plan.json` 不是书，不能当成「待补写的取消记录」重放。
guard !ReaderSyncCoordinator.nonBookPendingKeys.contains(key) else { continue }
```

排除集合复用 `ReaderSyncCoordinator.nonBookPendingKeys`（`["reading-plan"]`，与
`scanPending` 同一份事实源），按去掉 `.json` 后的键比较。`LibraryStore` 里没有其它
`pending/*.json` 列举点（`readPending` / `pendingCount` / `scanPending` 分别属于
`FileSyncMetaStore` / `ReaderSyncCoordinator`，后者已有过滤，且不在本次白名单内）。

### 变异证据

删掉那行 `guard`（旧行为）：

```
error: ... : XCTAssertEqual failed: ("2") is not equal to ("1") - 只补写真书；reading-plan 不是书，不能计入待补写条数
error: ... : XCTAssertEqual failed: ("["fallback-key", "reading-plan"]") is not equal to ("["fallback-key"]") - reading-plan 绝不能被当成取消记录写进记录后端
error: ... : XCTAssertNotNil failed - reading-plan 残留文件不许因为「补写成功」被清掉（它不是书）
Executed 1 test, with 3 failures (0 unexpected) — ** TEST FAILED **
```

改回后复绿。

## 测试

新增 `BookselfTests/LibraryLoadingAndPendingTests.swift`（5 个用例），
`Bookself.xcodeproj/project.pbxproj` 手工加 4 处引用（PBXBuildFile / PBXFileReference /
group children / Sources phase，UUID `C1F1100300000000000000D1` /
`C1F1100200000000000000D1`）。未跑 xcodegen。

- 隔离：所有落盘用例只写 `FileManager.temporaryDirectory` 下自建目录 + 独立
  `UserDefaults` suite；`LibraryStore` 一律用 `init(isolatedFileURL:defaults:)`，
  不碰宿主 App 容器的 `library.json`。跑前对模拟器容器 `library.json` 做 sha256 备份，
  跑后核对一致（`82669e66…` 前后相同）。
- 设备：只用 iPhone 17 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`；derivedDataPath
  `/Users/leo/.hermes/cache/scratch/dd-ios-legacy`。

自跑本类：

```
Executed 5 tests, with 0 failures (0 unexpected) in 0.106 (0.110) seconds
** TEST SUCCEEDED **
```

全量（`test-without-building`）：

```
Executed 605 tests, with 17 tests skipped and 0 failures (0 unexpected) in 6.537 (6.776) seconds
** TEST EXECUTE SUCCEEDED **
```

（基线 600 + 新增 5 = 605；skipped 17 与基线一致，失败 0。）

## 未测项

- 没有做真机 / 真服务器的「超大书库冷启动闪空态」人眼验证：只在单测里验证
  `isLoadingLibrary` 的后台窗口与占位判定；视图层是形状断言 + 判定函数行为测试，
  没有 UI 快照或 XCUITest 走真实渲染。首帧时序（后台解码窗口是否短到看不见）没有量化。
- 服务器书库路径（`showServer` + 已配置）下 `remoteState == .loaded` 而本机还在后台解码时，
  显示的是 `localLoading`（"正在载入书库…"）而不是服务器文案：单测只覆盖了判定优先级，
  没有对这条组合做真实服务器联调。
- `ReaderSyncCoordinator.scanPending` 的既有过滤本次未改也未新增测试（不在白名单内）。
- pending 扫描的其它调用方（`retryPendingIfNeeded` 等）在真实 SMB 环境下的行为未重跑，
  只覆盖了 `replayLocalFallbackCancelPendings` 的本地文件路径。
