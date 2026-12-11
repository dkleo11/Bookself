# iOS 书库：选中服务器位置时导入自动上传并建阅读记录

- 分支：`fix/ios-import-shelf`
- base：`6e3f8ff`
- 日期：2026-12-11
- 范围：iOS only（Android 对应实现不在本 worktree）

## 1. 结论

书库位置选中某台已配置的服务器时，从「文件」导入的每个文件会：

1. 先按原流程导入本机（`ImportService.importBook` + `LibraryStore.upsertImported`），失败时书不会丢；
2. 复用现有 SMB 链路 `SMBClient.connect` + `write` 上传到 `settings.folderPath`，写后 `fileAttributes` 回读校验字节数；
3. 成功后把本机条目改写成服务器书（`origin = .server`、`remotePath`、`remoteShelfIdentity = 当前 identity`、`remoteSize`、`fileName = nil`），并立刻写入 `library.json`；
4. 用现有 `SidecarStore.saveRecord` 在 `<folderPath>/.bookself/records/<bookKey>.json` 写一条初始记录（progress 0、page 0、本机 deviceName、updatedAt 当前时间）；
5. 全部文件处理完后调用 `LibraryStore.refreshRemoteLibrary()`：重新列服务器书架、发布本地首页快照并写服务器 `home.json`，卡片与首页都出现这本新书。

位置为「本机」或「全部」时保持原有纯本机导入，不上传、不写服务器记录。

## 2. 与任务书的一处差异（重要）

任务书写「全部 / 本机 / 某台服务器」三档；**本基线（6e3f8ff）的 iOS 书库位置选择器实际只有两档**：

- `LibraryView.swift:323` `Picker("书库位置", selection: $showServer)`：`本机` / `当前激活服务器`；
- 「全部 / 已读完 / 未读完 / PDF / EPUB」是 `LibraryShelfFilter`，属于**内容筛选**，不是位置。

因此实现按真实代码建模：`LibraryLocation` 保留 `.all`（纯策略层，行为等同本机，供之后的多来源视图使用），当前 UI 只会产生 `.local` / `.server`。没有新增第三档 UI，避免与现有书库来源设计冲突。

## 3. 行为矩阵

| 书库位置 | 服务器配置 | 导入结果 | 服务器记录 | UI 反馈 |
|---|---|---|---|---|
| 本机 | 任意 | 纯本机书（原行为） | 不写 | 「已导入 N 本」/「已加入本机书库」 |
| 全部（策略保留，当前 UI 无此档） | 任意 | 纯本机书（原行为） | 不写 | 同「本机」 |
| 某台服务器 | 已配置 | 本机导入 + 自动上传 + 改服务器书；成功后删本地导入副本（内容已进 `BookCache`） | 写 `records/<bookKey>.json`（初始进度） | 「已导入 N 本到「服务器名」」；刷新后卡片出现 |
| 某台服务器 | 未配置 | 只能留在本机 | 不写 | 「尚未配置服务器，已导入 N 本到本机书库」 |
| 某台服务器 | 上传失败/同名冲突 | 保留本机书，继续处理其余文件 | 不写（上传未成功） | 「…已保留在本机书库，上传服务器失败：原因」 |
| 某台服务器 | 上传成功但记录写失败 | 仍登记为服务器书（文件已在服务器上） | 失败，警告 | 「已上传 N 本，部分阅读记录未创建：原因」 |

## 4. 实现位置

| 文件 | 内容 |
|---|---|
| `Bookself/Services/ServerImportService.swift`（新增） | `LibraryLocation` / `ImportPlacement` / `ServerImportError`；位置判定 `placement(for:serverConfigured:)`；远端路径 `remotePath(folderPath:fileName:)`；初始记录 `initialRecord(...)`；上传 + 回读校验 + `SidecarStore.saveRecord`（`upload` / `performUpload`） |
| `Bookself/Models/LibraryStore.swift` | `upsertImported` 返回最终条目；`serverBook(forImported:remotePath:remoteSize:shelfIdentity:)` 纯改写（复用私有 `stableRemoteID` 公式）；`replaceImportedWithServerBook(localBook:serverBook:)` 数组落地、删本地副本、触发首页同步 |
| `Bookself/Features/Library/LibraryView.swift` | `currentLocation`（`showServer` → `.server`，否则 `.local`）；`importBooks` 重写：先本机导入，再按 `ImportPlacement` 上传/转换/汇总提示；上传成功数 > 0 时 `refreshRemoteLibrary()` |
| `Bookself/Services/ReaderSyncCoordinator.swift` | `identity(for:)` 标为 `nonisolated`（纯函数，上传服务在非主线程 actor 上下文调用） |
| `BookselfTests/ServerImportShelfTests.swift`（新增） | 位置判定、路径拼法、初始记录、book 改写与稳定 id、失败文案 |

## 5. 记录写入证据

- bookKey 与服务器书架同口径：`SidecarStore.bookKey(forRelativePath:)` 对 `SMBClient.normalizedPath(remotePath)` 做 SHA-256 前 12 字节 hex（`SidecarStore.swift:909`）。上传目标由 `remotePath(folderPath:fileName:)` 生成，始终带前导 `/`，与 `SMBClient.list` 的 `RemoteEntry.path` 一致。
- 写入走 `SidecarStore.saveRecord`（`SidecarStore.swift:1018`）：`ensureContainer()` → 读远端合并 → `SMBClient.writeAtomically` 写 `<folderPath>/.bookself/records/<bookKey>.json`（`SidecarStore.swift:1056`）。没有新增第二种记录格式。
- 初始记录字段：`bookKey`、`relativePath`、`title`、`progress = 0`、`page = 0`、空书签/笔记/标注、`updatedAt = now`、`deviceName = SidecarStore.deviceName`。`saveRecord` 写入时会把 `updatedAt` 刷新为写入时刻、`deviceName` 写成本机名（与现有阅读器保存一致）。
- 另一台设备能拉到：它打开/刷新该服务器书时走 `ReaderSyncCoordinator.loadReadingRecord` → `SidecarStore.loadRecord(bookKey:)`，路径与 key 完全同源；记录存在即不会走「远程无记录」分支。

预期落盘形状（示例，日期为 ISO8601 UTC）：

```json
{
  "bookKey": "<sha256('/Books/围城.epub')[0..12]>",
  "relativePath": "/Books/围城.epub",
  "title": "围城",
  "progress": 0,
  "page": 0,
  "bookmarks": [],
  "notes": [],
  "highlights": [],
  "updatedAt": "2026-12-11T02:00:00Z",
  "deviceName": "Leo 的 iPhone"
}
```

> 本次任务要求只构建、不跑 test、不启模拟器，因此没有连接真实 SMB 服务器做端到端落盘取证；以上为代码路径证据 + 单测覆盖的记录形状。

## 6. 关键实现细节

### 6.1 上传链路

1. `settings.isConfigured` 校验 → 未配置抛 `ServerImportError.notConfigured`；
2. 本机文件必须存在（`BookFileLocator.localFileURL`）；
3. `SMBClient(settings:password:)` → `connect` → `createDirectory(folderPath)`（已存在 no-op，缺失则建父级）；
4. `exists(target)` 为真 → 抛 `nameConflict`，**不覆盖**；
5. `write(data, to: target)`；
6. `fileAttributes(target)` 回读字节数，与 `data.count` 不等 → `uploadSizeMismatch`，按失败处理；
7. 构造服务器书 + 写初始记录 + `BookCache.store`（失败只记日志，打开时重下）。

### 6.2 服务器书改写

`LibraryStore.serverBook` 用与 `LibraryStore.remoteBook` 完全相同的 id 公式：

```
stableRemoteID(shelfIdentity + "\0" + remotePath)
= UUID(sha256(...) 前 16 字节)
```

同时写 `origin = .server`、`fileName = nil`、`remotePath`、`remoteSize`、`remoteShelfIdentity`，保留标题/作者/格式/封面/阅读状态。另一台设备刷新同一路径时得到同一个 id。

### 6.3 本地索引 / 首页刷新

- 转换后 `books` 立即更新并 `save()`（卡片立刻出现，不依赖网络返回）；
- `replaceImportedWithServerBook` 末尾 `scheduleHomeSync(delay: 0.5)` 兜底；
- 导入批次结束后 `await library.refreshRemoteLibrary()`：列服务器目录 → 用 `remoteBook(existing:)` 复用 id/状态 → `publishLocalHomeIndexChange()` + `scheduleHomeSync(0.5)` 写 `home.json`。

## 7. 失败处理

| 场景 | 行为 |
|---|---|
| 未配置服务器 | 纯本机导入；alert 明确说明「尚未配置服务器」，不会假装上传成功 |
| 上传失败（连接/权限/超时/半文件） | 本机条目保留；alert 逐条列出文件名 + 原因；其余文件继续导入 |
| 同名文件已存在 | 抛「服务器上已经有同名文件…为避免覆盖没有上传」；本机条目保留 |
| 上传后大小校验不一致 | 按上传失败处理，本机条目保留（服务器上可能留下半文件，报告在风险里） |
| 记录写入失败 | 书仍转为服务器书（文件确实在服务器上）；alert 提示「部分阅读记录未创建」 |
| 单文件导入本身失败（格式/空文件/拷贝失败） | 原行为：跳过该文件，其余继续，alert 汇总 |

没有任何失败分支静默吞掉书或记录。

## 8. 单测（已写，未执行）

新增 `BookselfTests/ServerImportShelfTests.swift`：

- `testAllLocationKeepsLocalOnlyImport`
- `testLocalLocationKeepsLocalOnlyImport`
- `testConfiguredServerLocationUploads`
- `testServerLocationWithoutConfigurationFallsBackToLocal`
- `testRemotePathMatchesShelfListingShape`（根目录、尾斜杠、反斜杠、`..`、空白）
- `testBookKeyUsesSameNormalizedRemotePathAsShelfListing`
- `testInitialRecordIsZeroProgressFirstPageFromThisDevice`
- `testInitialRecordEncodesToSidecarJSONAndRoundTrips`（键名、日期为 ISO8601、解码相等）
- `testServerBookRewriteCarriesMetadataAndServerIdentity`
- `testServerBookIDIsStableAcrossDevicesAndUniquePerShelf`
- `testNameConflictDescriptionMentionsFileName`
- `testUnconfiguredDescriptionIsExplicit`

按任务要求未执行 `xcodebuild test`。另跑过一次 `build-for-testing` 仅用于确认测试目标能编译（**TEST BUILD SUCCEEDED**），未启动/安装模拟器。

## 9. 构建

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-import-shelf
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-import-shelf build
```

结果：**BUILD SUCCEEDED**（新增源文件后已先执行 `xcodegen generate`）。

## 10. 风险与已知限制

1. **未做真机/真实 SMB 端到端验收**：按任务书只构建、不跑 test、不启模拟器。上传、同名检测、记录写入的真实网络行为需在隔离 SMB 目录再验一次（建议用一本合成 EPUB + 两台设备/两端 App）。
2. **同名冲突策略严格**：只要服务器上已存在同名文件就失败并保留本机书，不做自动改名或内容比对。用户重导同一本会被提示冲突，需要先删服务器旧文件再导入。
3. **上传成功但 App 在中途被杀**：服务器已有文件、本机条目可能仍显示为 `.local`（转换尚未执行）。下次 `refreshRemoteLibrary` 会列出服务器书，但本机条目可能残留成重复项。彻底解决需要导入事务台账，超出本次范围。
4. **本地副本删除依赖缓存成功**：转换时删除 `Documents/Books` 导入副本；若 `BookCache.store` 当时失败，之后打开服务器书需要重新从 SMB 下载（不会丢书，只多一次下载）。
5. **逐文件新建 SMB 连接**：多选大量文件时会重复 connect/disconnect。功能正确，但大批量导入耗时高于复用单连接；后续可改为批次级 `SMBClient`。
6. **同步状态图标**：新书没有本机 baseline，转换后到下一次被动/全量同步之间可能短暂显示「未同步」；记录本身已在服务器上，不影响另一台设备读取。
7. **公共 API 微调**：`ReaderSyncCoordinator.identity(for:)` 改为 `nonisolated`（纯函数，语义不变）；`LibraryStore.upsertImported` 改为返回最终条目（原调用点不变）。
8. **Android 未改**：本次任务限定 iOS worktree；Android 需按同一行为矩阵做对应实现与联调。

## 11. 提交

- 分支：`fix/ios-import-shelf`
- commit message：`feat(ios): 服务器书库导入自动上传并创建阅读记录`
- 未 push。
