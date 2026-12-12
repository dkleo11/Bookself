# iOS「已读完徽标」第三轮修复报告

- 分支：`fix/ios-finish-badge`（基线 `7432654`，本轮在 `912aa7d + 7ba228c` 之上）
- 设备：iPhone 17 Pro Max `B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77`
- 结论：复审 P0-1 / P0-2 已闭环，P1-1 / P1-2 已修，P2-1 已收窄；P1-3 按任务要求只报告不改 Android。

---

## 1. P0-1：口径与真实 186 本统计

**选定口径：`progress >= 1` 一律视为已读完。** 仅对首页条目保留一个排除项：
`pageCount == 0 && lastOpened == nil`（0 页且从未打开）的纯占位 100% 不归一。
记录回写路径不需要 lastOpened：侧车记录本身只会在书被打开后产生，记录里的 100%
就是阅读证据。

理由：真实书库 280 本里 `progress == 1.0 && isFinished == false` 共 **186 本
（132 EPUB + 54 PDF）**，其中：

| 统计项 | 数量 |
|---|---|
| `pageCount > 0` | **0** |
| `pageCount == 0` | **186** |
| `lastOpened` 有值 | **186** |
| `lastOpened` 为 nil | **0** |

数据来自模拟器 `Documents/library.json`（只读拷贝后统计），并且这 186 本在
`Records/Home/server-350…json`（276 条，188 条 100%/未读完）里 **186/186 都有对应条目**。
生产代码没有任何回写 `Book.pageCount` 的路径，pageCount 不能当门槛。

改动：`HomeShelfSections.normalizedFinished` 成为唯一口径，用于
`HomeShelfSections.from`（记录路径 + 书架快照回退路径）、`applyHomeIndex`、
`applyReadingRecord`。186 本有 lastOpened 的书在启动合并 home 记录后全部
`isFinished = true`，卡片显示「已读完」，并从「继续阅读」移入「已读完」分区。

## 2. P0-2：取消后重开不再反弹（真实打开链路）

打开链路三处接线：

1. **`ReaderSyncCoordinator.loadReadingRecord(for:localCancelledAt:)`**：本机
   `finishedStateDate` 非 nil（刚取消）且 pending 是 `<1` 进度、服务器仍为 `1.0` 时，
   用 pending 的标量（`SidecarStore.openingRecordForPending`），并把 pending 的 reason
   保留为 `取消已读完，等待同步`；普通翻页 pending 仍维持「服务器优先」。
2. **`ReaderOpenRestore.plan`（ReaderView 的 `applyRecord` 决策）**：记录事件时间
   （`finishedChangedAt`，缺失才退回 `updatedAt`）不晚于本机取消时间时，丢弃记录的
   page / progress / locator，改用本机取消后的进度；`restoringCancelledRecord` 阻止
   程序化落页回写书架进度。
3. **`ReaderOpenRestore.adoptRestoredPage`**：生产 `adoptRestoredPage` 改为调用它；
   刚取消 / 已读完 / 正文不可用时只定位、不写 `markOpened(progress:)`，绝不会再用
   `progress = 1.0` 回写卡片。

覆盖真实链路的测试（不只是一条 `applyReadingRecord` 单测）：

- `FinishedBadgeTests.testCancelThenReopenThroughRestoreChainKeepsCanceledProgress`
  （取消 → `openingRecordForPending` → `ReaderOpenRestore.plan` → 落页 41/100 →
  `adoptRestoredPage` → 卡片仍 42% → 下一次翻页 43% 不自动完成）
- `RecordSyncCoreTests.testOpeningRecordForPendingPrefersCanceledProgress`
- `RecordSyncCoreTests.testOpeningRecordForPendingKeepsServerWithoutCancelState`
- `RecordSyncCoreTests.testOpeningRecordForPendingYieldsToNewerRemoteFinishEvent`

## 3. P1 逐条

| 条目 | 状态 | 说明 |
|---|---|---|
| P1-1 外来服务器/配置缺失取消只 NSLog | **已修** | 直接写入路径先落所属身份的 pending 再直写；成功清 pending，失败保留。其它 profile 的 pending 在切回该服务器后由 `retryPendingIfNeeded` / 被动循环补写；配置缺失的本机回退 pending 由 `LibraryStore.init` 调 `replayLocalFallbackCancelPendings` 在下次启动补写。`enqueueReaderSave` 返回 Bool，排队失败不再静默。 |
| P1-2 `updatedAt` 是写入时间 | **已修** | `BookRecord` 新增 `finishedChangedAt`（完成/取消**事件**时间，旧侧车缺键为 nil）；取消、末页自动完成都写事件时间；`applyReadingRecord` 用事件时间决胜（缺失才退回 `updatedAt`）；`withScalars` 随标量传递。新增延迟推送用例（写入晚于取消、完成事件早于取消 → 不补完成）。 |
| P1-3 Android 混合版本 | **仅报告** | 不在本任务范围；`LibraryRepository.kt:1530` 仍把 lastOpened 写进 updatedAt，跨端根治需 Android 同批。 |

## 4. P2-1 progressText

改回四舍五入（与 Android 一致），只对 `>= 0.995` 且未读完特判显示「99%」。
真实数据：旧全局 floor 有 40/269 本与 Android 差 1%、14 本显示「0%」；新口径下
这 40 本恢复一致，仅剩 3 本 0.995–0.999 的「99% vs 100%」为有意差异，0 本显示「0%」。

## 5. 测试真实输出

命令（`dd-fix3-badge`，设备 `B1EA2831`，日志 `~/.hermes/cache/scratch/fix3-fulltest.log`）：

```text
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=B1EA2831-8FE1-43C1-B9D7-EADA4A0B9E77' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-fix3-badge test \
  -only-testing:BookselfTests/FinishedBadgeTests \
  -only-testing:BookselfTests/FinishedRereadTests \
  -only-testing:BookselfTests/HomeIndexSyncTests \
  -only-testing:BookselfTests/HomeShelfSectionsTests \
  -only-testing:BookselfTests/IOSHomeP2Tests \
  -only-testing:BookselfTests/RecordSyncCoreTests
```

真实结果（exit 0，2026-12-12 11:55）：

```text
FinishedBadgeTests     24 tests, 0 failures
FinishedRereadTests     9 tests, 0 failures
HomeIndexSyncTests     11 tests, 0 failures
HomeShelfSectionsTests 14 tests, 0 failures
IOSHomeP2Tests         22 tests, 0 failures
RecordSyncCoreTests    49 tests, 0 failures
BookselfTests.xctest  129 tests, 0 failures
** TEST SUCCEEDED **
```

宿主数据核对（B1EA2831 容器；`xcodebuild test` 会轮换容器 UUID，比对用规范化内容）：

| 时点 | library.json | home.json |
|---|---|---|
| 跑前 | 12 本；raw sha `f45ca7eb…`；normalized `ce2123ca…` | 无 home 镜像 |
| 跑后 | 12 本；raw sha `f45ca7eb…`；normalized `ce2123ca…`（逐书内容一致） | 无 home 镜像 |

测试没有改写宿主 `library.json`；本轮 P1-1 用例使用注入的临时 meta 目录，
不写宿主 `Documents/Records/SyncMeta`。

## 6. 改动边界

未改 `SMBClient.swift`；未改 `SidecarStore` 的同步/合并/墓碑语义（只给 `BookRecord`
加可选字段、`withScalars` 传递事件时间、新增打开时的 pending 裁决纯函数）。
`ReaderSyncCoordinator` 只做打开链路最小接线：`loadReadingRecord` 增加取消 pending
窄例外、`enqueueReaderSave` 返回是否排队成功、新增按身份取 meta 目录的 helper。

## 7. 已知残留（未在本轮处理）

- P1-3 Android 混合版本（见上）。
- P2-2 取消已读完后没有任何有效位置时回 0（「从头重读」语义），仍存在。
- 侧车日期 ISO8601 无小数秒：同一秒内的完成/取消事件会被截断到整秒，极端同秒竞态仍可能误判。
- `HomeShelfSectionsTests` 的离线镜像仍写宿主 `Documents/Records/Home`（用 defer 清理），
  与复审 P2-3 相同，未扩大。
