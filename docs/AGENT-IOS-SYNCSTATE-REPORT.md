# iOS 全量同步后仍显示「未同步」修复报告

日期：2026-12-11
分支：`fix/ios-syncstate`（base `4bbafcb`）
范围：`ReaderSyncCoordinator.swift` / `SidecarStore.swift` / `LocalRecordStore.swift` /
`BookselfTests/RecordSyncCoreTests.swift`

## 根因复核

1. `ReaderSyncCoordinator.state(for:)` 只查内存 `states`；未登记的书默认
   `.notSynced`，磁盘上有 pending 才显示 `.pending`。
2. `pullRecords` 只有**真正逐本读到并 apply 成功**的书才写 `states[key] = .upToDate`。
3. 增量拉取按 `RecordPullGate` 的文件指纹跳过未变化的书 → 这些书永远不写状态；
   服务器上没有记录的书也直接 `continue`。结果：打开 App 自动同步 / 点「立即同步」后，
   绝大多数书的图标仍是「未同步」。

## 修复

### 1. 拉取后按「本机 vs 服务器」实际内容判定状态（`SidecarStore.swift`）

新增纯逻辑 `RecordSyncStateResolver`：

| 本机记录 | 服务器记录 | 判定 |
|---|---|---|
| nil | nil | `.upToDate`（无记录可同步，图标隐藏） |
| nil | 有 | `.upToDate`（本机无记录、服务器有，已对齐） |
| 有 | nil | `.pending`（本机这份还没推上去） |
| 两边都有，progress / page / updatedAt 一致 | | `.upToDate` |
| 两边都有，本机 `updatedAt` 更新 | | `.pending`（有未推送改动） |
| 两边都有，服务器更新 | | `.upToDate`（服务器优先语义不变，拉取后已对齐） |
| 读取失败 | | `.failed` |

> 需求里的 `.pendingPush` / `.error` 对应现有枚举的 `.pending` / `.failed`
> （未新增 case，避免改动 UI 与其他同步状态机；`RecordSyncStatusIcon` 已覆盖两者）。

`SyncState` 增加 `String` raw value（持久化用）与 `showsRecordSyncIcon`；
原有 case 与比较语义不变。

### 2. `pullRecords` 每本扫描到的书都写状态（`ReaderSyncCoordinator.swift`）

- 本机有 pending → `.pending`（不再因为跳过而保留默认 `.notSynced`）。
- 指纹与上次成功拉取一致 → 服务器内容就是 baseline → `.upToDate`（不逐本读也更新）。
- 指纹变了：读到并应用 → `.upToDate`；读到但书不在当前书库 → 按 baseline/服务器
  记录判定且不推进基线（保持原「下一轮再拉」语义）。
- 服务器没有记录 → 两边都没有则 `.upToDate`（隐藏图标），本机有 baseline 则 `.pending`。
- 读取失败 → `.failed`。
- 出循环后一次性并入 `states`（单次 `@Published` 发布），再统一落盘；冲突 /
  进行中的书不被扫描结果覆盖。
- 等串行链期间切换服务器 → 直接终止本轮，不写任何状态。

### 3. 状态持久化与冷启动

新增 `SyncStateLedger`（`LocalRecordStore.swift`）：
`SyncMeta/<server 身份哈希>/sync-states.json`，按服务器身份隔离。
只持久化稳定状态（`.upToDate` / `.failed` / `.notSynced` / `.notSyncable`）；
`.pending` 由 `pending/` 目录重建、`.conflict` 需要用户处理、`.inProgress` 是瞬时态，
都不落盘。`refreshConfiguration` 冷启动时 hydrate，`state(for:)` 额外用 baseline
目录作为「至少同步成功过一次」的兜底；磁盘 pending 优先于旧快照。

### 4. UI 刷新

- `pullRecords` 结束时一次性发布 `states`，书库卡片 `RecordSyncStatusIcon` 立即重绘。
- 全量同步结束（`fullSync`）显式 `objectWillChange.send()`，即使状态快照无变化也保证
  回到书库页时图标按本次判定刷新。

### 5. 未改动

- 墓碑合并、删除抵消、服务器优先（`SidecarStore.merged` / `openingRecord` /
  `BookRecordSyncPlanner` / `BookRecordSyncer`）均未改。
- 未改 Android，未 push。

## 单测（写在 `BookselfTests/RecordSyncCoreTests.swift`，未执行）

`RecordSyncStateResolverTests`：

- `testUnchangedFingerprintConsistentRecordIsUpToDate`：指纹相同
  `RecordPullGate.needsPull == false`，内容一致 → `.upToDate`。
- `testLocalNewerThanServerIsPendingPush`：本机 progress/page/updatedAt 更新 → `.pending`。
- `testReadFailureIsErrorState`：读取失败 → `.failed`。
- `testNoRecordBookHidesIcon`：两边无记录 → `.upToDate` 且 `showsRecordSyncIcon == false`。
- `testRemoteOnlyRecordIsUpToDate`：本机无记录、服务器有 → `.upToDate`。
- `testServerNewerRecordIsUpToDate`：服务器更新 → 拉取后 `.upToDate`。
- `testSyncStateLedgerPersistsOnlyStableStates`：pending/conflict/inProgress 不落盘。

## 验证

```
cd /Users/leo/Desktop/.bookself-wt/ios-syncstate
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-syncstate build
```

结果：`** BUILD SUCCEEDED **`。

另外用同一命令加 `build-for-testing` 编译了测试 target：`** TEST BUILD SUCCEEDED **`
（只编译，未运行 `xcodebuild test`，未启动/安装模拟器）。
