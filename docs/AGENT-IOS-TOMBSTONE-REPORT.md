# iOS 整记录墓碑「一次性压制」报告

分支：`feat/ios-tombstone`
基线：先 `git merge integration/ios-latest`（`4bbafcb`，含 server-progress 串行链与
library 官方 Liquid Glass），合并无冲突（该基线只改了 `LibraryView.swift` / `SearchView.swift`）。
参考实现：Android `Bookself-Android` 提交 `9cbb3d3`（墓碑一次性压制，重读可重建）、
`b2396e4`（统一推送闸门）、`48dc05f`（开书本机备份 / pending 时间戳 / UI 状态清理）。

## 1. 结论

服务器上某本书的整记录文件被删除（`deleteRecord` 写零字节空文件 = 墓碑）后，iOS 现在
与 Android 语义对称：

| 场景 | 行为 |
| --- | --- |
| 本机 pending 内容时间早于墓碑 mtime（旧副本） | **压制**：不写远端、不推进 baseline、不清 pending；推送返回 `.notSyncable("记录已删除")` |
| 本机内容时间晚于墓碑 mtime + 2s（删除后重新阅读） | **允许重建**：正常推送覆盖墓碑，成功后清 pending、推进 baseline |
| 本机内容时间落在墓碑 mtime ±2s 内（含恰好 +2s） | 仍按旧副本压制（判据是严格大于窗口） |
| 远端文件**缺失**（从未同步过 / 外部直删） | 不是墓碑，仍按「本机唯一副本」首推 |
| 墓碑 mtime 拿不到 / 探测报错 | **保守压制**：没有证据就不复活删除 |
| 打开书遇到墓碑 | 不把本机旧 pending 交给阅读器恢复旧页码；墓碑前旧副本直接清掉，避免下一次保存 / 标注把它顶回服务器 |
| `deleteRecord` | 先写远端墓碑；**确认写成功后才清** pending / baseline / 拉取指纹 / 退回本机记录，并把书架卡片进度归零；写失败则本机副本原样保留 |

## 2. 改动

### `Bookself/Services/SMBClient.swift`

- 新增 `RemoteFileAttributes`（字节数 + mtime 的最小投影）与 `fileAttributes(_:)`。
  一次 `attributesOfItem` 同时拿到「是否存在 / 是否空文件 / 删除时间」三态证据；
  文件不存在映射为 `SMBClientError.notFound`。`fileSize` 改为复用该接口。

### `Bookself/Services/SidecarStore.swift`

- 新增 `RecordTombstoneProbe`：`.absent`（文件缺失）/ `.alive`（有内容）/ `.tombstone(modifiedAt:)`。
  `loadRecord` 把缺失与空文件都折成 nil，这个三态探测把它们重新分开。
- 新增 `tombstoneRebuildTolerance = 2`（秒），与 Android `TOMBSTONE_REBUILD_TOLERANCE_MS = 2000` 同值。
- `SidecarStore.recordTombstone(bookKey:)`：实现三态探测；IO 错误原样抛出（由调用方保守压制）。
- `SidecarStore.deleteRecord(bookKey:)` 改为 `async -> Bool`（`@discardableResult`）：只有
  `writeAtomically(Data())` 成功才返回 true；失败只打日志，不抛给 UI。
- `SidecarRemote` 协议新增 `recordTombstone` / `deleteRecord`，默认实现为 `.absent` / `false`
  （内存 fake 与只读远端行为不变）。
- 新增 `RecordDeletionCore.delete(bookKey:remote:meta:)`：**先写墓碑、确认成功后才**
  `clearPending` + `clearBaseline`；失败不清本机副本（否则既没墓碑也丢唯一进度）。
- `BookRecordSyncer`：
  - `allowsTombstoneRebuild(_:tombstoneAt:)`：本机内容 `updatedAt > mtime + 2s` 才放行；
    mtime 不可用一律 false。
  - `execute` 的 `.push` 决策点加统一闸门：仅当 `remoteNow == nil` 时探测，只拦
    `.tombstone`；`.absent` 仍首推。压制时不 commit、不写 baseline、pending 保留。
  - 探测报错 → `.notSyncable("记录已删除")`（保守，不写远端）。
- `RecordPullGate.isTombstone(_:)`：零字节指纹 = 墓碑（纯函数，可单测）。

### `Bookself/Services/ReaderSyncCoordinator.swift`

- `loadReadingRecord` 在 `remote == nil` 时先探测墓碑，再走新增纯函数
  `openRecordWhenRemoteMissing(pending:tombstone:)`：
  - `.absent` / `.alive` → 沿用 pending（旧行为）；
  - 探测失败（nil）→ 不恢复本机副本；
  - `.tombstone` → 只有 pending 明显晚于 mtime + 2s 才返回，否则返回 nil；
  - 确认墓碑且被压制时，直接清掉本机 pending / baseline / 拉取指纹（见 5.1 的取舍）。
- 新增 `deleteRecord(book:library:)`：在该书 per-key 串行链内写墓碑并清本机副本；
  额外清 `serverStamp`、退回本机记录（`LocalRecordStore`，按 `book.id`）、
  `pendingKeys`、失败标记，成功后调用 `library.clearReadingState(for:)`。
- `pullRecords` 在 `loadRecord == nil` 时：清 `serverStamp`（修复每轮重复拉取的 P2）；
  若本次枚举指纹是零字节墓碑，同时清 `baseline`——删除已经生效，旧基线不能再当底稿。
  拉取不会把墓碑内容应用回书架（避免「删除又回来」）。

### `Bookself/Models/LibraryStore.swift`

- 新增 `clearReadingState(for:)`：记录删除确认成功后把书架条目的进度 / 当前页 /
  最近打开 / 已读完状态 / `progressBeforeFinish` 归零，并清掉「已读完状态」时间戳，
  避免卡片继续显示删除前的 80%。服务器书同时发布本机首页快照并调度 home.json 同步。
- 新增私有 `clearFinishedStateDate(_:)`。

### `Bookself/Features/Reader/ReaderView.swift`

- 打开书时记录为 nil（墓碑被压制 / 尚无记录）：把 `annotationBaselineHighlights` /
  `annotationBaselineNotes` / `lastAnnotationSignature` 初始化为本机当前标注，确保
  「只是打开、没改标注」不会在退出 flush 时把 UserDefaults 里删除前的旧标注
  （连同旧进度）重放回服务器。用户真的新增 / 删除标注时签名变化，仍会正常保存。

### `Bookself/Services/LocalRecordStore.swift`

- `ServerRecordStore.delete` 适配 `deleteRecord -> Bool`（通用入口忽略返回值；
  协调器自己的删除路径检查返回值并决定是否清本机副本）。

## 3. 单测

`BookselfTests/RecordSyncCoreTests.swift` 新增 12 条（扩展 `FakeRemote` 支持墓碑
三态、探测失败、删除成功/失败计数）：

1. `testTombstoneSuppressesOlderPending` — 旧 pending 被压制：0 次远端写、墓碑保留、
   pending 不丢、baseline 不推进；
2. `testTombstoneAllowsNewerPendingToRebuild` — 晚于 mtime + 10s：允许覆盖重建、
   墓碑消失、pending 清空、baseline 推进到新页；
3. `testTombstoneGracePeriodSuppressesClockSkewedContent` — +1.5s 仍在窗口内，压制；
4. `testTombstoneWindowBoundaryIsStillSuppressed` — 恰好 +2s 仍压制（严格大于才放行）；
5. `testMissingRecordFileIsNotTreatedAsTombstone` — `.absent` 正常首推；
6. `testTombstoneProbeFailureIsSuppressed` — 探测抛错 → 保守压制，pending 保留；
7. `testOpenTombstonedBookDoesNotReturnOldPending` — 开书不返回墓碑前旧进度；
8. `testOpenTombstonedBookAllowsRebuildOnlyAfterWindow` — 开书侧 +2s / +2.5s 边界；
9. `testOpenRecordWhenRemoteStateIsNotAConfirmedTombstone` — 缺失 / 损坏 / 探测失败 /
   mtime 缺失的处置；
10. `testDeleteRecordWritesTombstoneAndClearsLocalCopies` — 墓碑成功 → pending/baseline 清空；
11. `testDeleteRecordFailureKeepsLocalCopies` — 墓碑失败 → 本机副本原样保留；
12. `testPullGateOnlyTreatsZeroByteStampAsTombstone` — 零字节指纹才是墓碑；缺失/正常不是。

按任务约束**只编译、未执行**（未启动 / 安装模拟器，未跑 `xcodebuild test`）。

## 4. 构建验证

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-tombstone
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-tombstone build
```

结果：`exit=0`，`** BUILD SUCCEEDED **`。

另跑 `build-for-testing` 验证新增单测可编译：`** TEST BUILD SUCCEEDED **`（未执行测试）。
仅有原有 `SelectableReaderText.swift` 的 `UITextItemInteraction` 弃用警告与 AppIntents
元数据提示，本次新增代码无 warning / error。

## 5. 取舍与残留风险

### 5.1 开书遇到墓碑时清掉本机旧副本（比 Android 更强）

Android `prepareOnOpen` 在墓碑压制时返回 null，但把 pending / mirror 留在本机。
iOS 不能只照搬：`performReaderSave` 的底稿是 `base ?? pending ?? baseline`，并且会把
`updatedAt` 无条件盖成 `now()`。如果留着旧 pending，用户打开书后只是加一条书签 /
标注（或退出时 UserDefaults 旧标注触发 flush），下一次保存就会带着旧 pending 的页号
推上去，把墓碑顶掉——违反「旧副本仍被压制」。

因此 iOS 在**确认墓碑且判定为旧副本**时清掉 pending / baseline / 拉取指纹：
删除即删除；之后用户真的重新阅读产生的新进度从空记录开始，保存时 `updatedAt = now()`
自然晚于墓碑 mtime，重建照常可走。代价是：删除前本机尚未上传的旧标注不会保留在
pending 里（它们本来就是另一台设备已删除的内容）。Android 的「pending 保留」在 iOS
的保存底稿语义下不可用，这里有意不做字面照搬。

### 5.2 时钟偏差限制

本机 pending `updatedAt` 是本机时钟，墓碑 mtime 来自服务器时钟。2 秒只吸收正常 NTP
抖动：

- 本机时钟慢 → 删除后真实的新进度可能被判成旧副本，继续压制（不复活、不丢本机内容）；
- 本机时钟快 → 删除前的旧副本可能被判成新进度，覆盖重建（墓碑丢失）。

与 Android 同一风险，未引入新偏差源。

### 5.3 没有删除入口 UI

本次只补数据层 API（`ReaderSyncCoordinator.deleteRecord(book:library:)`）与清理语义；
iOS 书库 / 详情页当前没有「删除阅读记录」入口，`clearReadingState` 暂时只由该 API
调用。将来接菜单时直接调用 `deleteRecord(book:library:)` 即可，失败（墓碑没写上）
返回 false，调用方不应显示「已删除」。

### 5.4 其他

- `deleteRecord` 走 per-key 串行链，与在途阅读器保存 / 拉取不会交叉；但 SMB 没有
  原子删除，墓碑写入仍是「原子写空文件」，与 Android 同。
- 墓碑探测在每次 `remoteNow == nil` 的 push 上多一次 stat；正常推送（远端有记录）
  不付这个成本。若 stat 与 load 之间另一台设备刚写回记录，`guardedSave` 的
  写前重读会兜底（stale 重试）。
