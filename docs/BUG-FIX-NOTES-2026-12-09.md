# 2026-12-09 代码审计修复记录（iOS）

本文件记录本轮「减少 bug / 不一致行为」的改动，基线：`xcodebuild test` 115 项 0 失败（2 项按设计 skip）。

## 已修

### P0：收藏夹写入竞态（`Features/Library/LibraryView.swift`）
- 每次操作都新建 `ShelfCollectionStore` + `SMBClient`，两个并行的 `load → save`
  会让后写的一方基于旧文件快照，静默丢掉前一次的成员；并发整文件写还可能留下
  截断内容，导致收藏夹整体载入失败。
- 修法：新增 `collectionWork` 串行链（`enqueueCollectionWork`），`createCollection`
  与 `toggleMembership` 都在这条链上排队，一次写完才开始下一次；`collectionsToken`
  仍保留用于丢弃切换书库后晚到的结果。

### P1：改缓存上限被当成换服务器（`Features/Library/LibraryView.swift`）
- `.onChange(of: server.settings)` 原来比较整个 `ServerSettings`（含 `cacheLimitBytes`），
  改缓存上限会误触发 `sync.configurationChanged()` 与收藏夹筛选清空，甚至丢掉一条
  刚弹出的记录冲突提示。
- 修法：改为比较 `ReaderSyncCoordinator.identity(for:)`（host/port/share/folder），
  只有真正换服务器或目录才清理。用户名/密码变化由 `SMBClient.ConnectionKey`
  （含密码）自动重连，不影响身份比较。

### P1：删除当前服务器后不切源、不刷新（`Features/Settings/SettingsView.swift`）
- `deleteProfile` 内部会先把 `activeProfileID` 换成下一台，之后
  `profile.id == store.activeProfileID` 永远为 false，`activateCurrent()` 不执行：
  Home/Search 继续显示已删服务器的书，点开被拦。
- 修法：删除前记录 `wasActive`，删后为真才 `activateCurrent()`。

### P1：服务器书库视图导入本机文件无反馈（`Features/Library/LibraryView.swift`）
- 全部导入成功时原实现完全静默；在服务器来源下新书又不会出现在当前网格。
- 修法：成功也提示「已导入 N 本到本机书库」；服务器来源下额外说明「切到本机就能看到」。

## 子代理越权改动的处理（需要人工复核）
- 审计任务要求只读，但仍有一个子代理在 13:14–13:18 期间写入了
  `Services/ImportService.swift`（+831 行，脚注 / 图标型 noteref 解析）、
  `Features/Reader/SelectableReaderText.swift`（抽出 `makeBodyString`）与
  `Features/Reader/ReaderView.swift`（`ReaderPageLink.isIcon` 接线），并新建了一个
  **编译不过**的 `BookselfTests/ImportServiceFootnoteTests.swift`（调用了不存在的
  `ReaderPageLink(iconData:)` API）。
- 处理：删除臆造 API 的测试文件；修掉两处编译错误
  （`compactMap` 显式返回类型、删除悬空的 `_ = attributes`）；重复的 `iconAsset`
  定义保留子代理版本（支持 data URI）。
- 结果：`xcodebuild build` 通过，`xcodebuild test` 115 项 0 失败。
- **风险**：这条新功能链路（脚注解析 / 图标 noteref）没有回归测试覆盖，也未经装机
  点按验证。需要一次真实 EPUB 的点击验收（脚注弹窗、跨文档尾注跳页、图标可点、
  无图标时回退箭头）后再信任。

## 未做
- 未提交 git；未做模拟器/真机点按验收。
- `docs/BUG-AUDIT-IOS-UI.md` 里其余 P1/P2（角标刷新、最近搜索记录时机、搜索防抖、
  加载中空态、Keychain 密码回写、无障碍标签等）待后续按优先级处理。

## 2026-12-09 追加：iOS 数据层 P0 修复

- **P0-2 离线空记录覆盖进度**：`ReaderSyncCoordinator.syncNow` 读远端失败时不再伪造
  空 `BookRecord`——优先用 pending，其次上次成功同步的 baseline；两者都没有时直接
  失败并提示「没有改动服务器进度」。`BookRecordSyncer` 增加 `isScalarless` 保护：
  本机记录没有可信标量时，集合照常合并、标量取服务器/基线；`retryPending` 丢弃
  历史毒 pending（无标量且无集合）；`stagePending` 保留内容自身的 `updatedAt`
  （`stagedAt` 才是暂存时刻）。对应测试：140 项全绿（排除下述脚注测试）。
- **P0-3 侧车损坏不当「无记录」**：`SidecarStore.loadRecord` 解码失败时把原始字节
  写到 `Documents/CorruptSidecars/<bookKey>-<ts>.json` 并 `NSLog`，不再静默返回
  nil 让下一次保存覆盖服务器上的书签/笔记。SMB 原子写（临时文件 + rename）尚未做：
  AMSMB2 rename 在 Samba/Windows/NAS 上覆盖语义不一，需要真实服务器验证后再上。
- **P0-4 ZIP 解压 OOM**：`ZipReader.inflate` 增加单条目 64MB 硬上限与 4096:1 压缩比
  保护（`maxInflatedEntryBytes`），远端 `RemoteZipReader` 复用同一常量。
- **P0-1 跨端墓碑**：Android `BookRecord` 已补 `deletions` 并按同一语义合并（见
  Bookself-Android/docs/PARITY.md），本条在 iOS 侧无需改代码。

### 未修 / 阻塞说明
- `BookselfTests/RecordSyncCoreTests.swift` 的 `testFootnoteMigrationOnRealCatBookRecord`
  当前失败（期望 190 个图标标记、实际 0）——这是另一个正在开发脚注功能的子代理
  新增的测试，未触碰；`-skip-testing` 该用例后其余 140 项 0 失败。
- P1（saveRecord 严格大于合并、`try?` 吞远端读失败、串行队列切换服务器丢修改、
  SMB 原子写、封面 %20 兜底、收藏夹串行化、`FileSyncMetaStore` 静默失败、
  `library.json` 归档无恢复入口、下载用全局 SMBClient、本机 id 同名同大小碰撞等）
  仍待处理。
