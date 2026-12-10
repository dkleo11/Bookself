# iOS 同步改造报告（AGENT-IOS-SYNC）

日期：2026-12-10
范围：仅 iOS（/Users/leo/Desktop/Bookself）。未改 Android、未改 `Features/Reader/ReaderView.swift` / `SelectableReaderText.swift`、未 git commit。
验收以 NAS 真实侧车 `/Volumes/personal_folder/Books/.bookself` 为准。测试完成后已把 record / home / reading-plan 的测试改动恢复为测试前内容（见文末「测试数据清理」）。

## 结论速览

| # | 需求 | 结论 |
|---|---|---|
| 1 | 首页设置（齿轮）加「立即同步」，全量=书库刷新+记录+计划+收藏夹，并显示上次时间/结果 | 已实现。设置页新增「同步」Section；`立即同步` 与 `从服务器刷新书库` 共用 `ReaderSyncCoordinator.fullSync(library:)`。上次同步时间/摘要持久化到 UserDefaults，重启后仍显示。 |
| 2 | 退出阅读/进后台立即上传当次进度与阅读时长；复用串行队列、失败落 pending | 已实现。进度仍走 ReaderView 既有的 `flushReadingRecord → enqueueReaderSave` 串行队列；阅读时长在 `ReadingPlan.recordReading(seconds:)` 末尾触发 `syncReadingPlan(force: true)`。实测后台后 `reading-plan.json` 当天秒数 +77.06s、`updatedAt` 变化，记录 `updatedAt` 同步变化。**无需改 ReaderView**。 |
| 3 | App 前台每约 3 分钟被动拉记录+计划+home.json；本机未同步改动先推后拉 | 已实现。`RootView` 注册 `attach(library:)`，前台立即一次、之后 180s 循环；`runPassivePull` 顺序为 push pending → plan → home → 记录候选拉取。实测启动即时 `push=0 pull=2 plan=ok home=ok`，首页进度从 1.5% 拉到 60%。 |
| 4 | 「从服务器刷新书库」按钮复用同一链路 | 已实现。按钮改为 `runFullSync()`，与「立即同步」同一函数；实测点击后状态「正在同步…」、`lastFullSyncAt` 更新。 |
| 5 | 修复阅读计划同步失败（reading-plan.json 读写、身份绑定、LWW/每日每设备 max、失败重试） | 已修复。根因有两层：(a) 计划同步只被 LibraryView 的 retry 间接触发，设置页「同步阅读时长」走的是旧 `reading-time-v1`，目标值从未上传；(b) 这台 Samba 对 rename 覆盖已存在文件稳定返回 `STATUS_OBJECT_NAME_COLLISION`，原子写回滚后会把 `reading-plan.json` 主文件删掉、只剩 `.bak`，计划永久失败。现改为计划文件「写前 `.bak` + 直接覆盖写，失败重连再写」，`loadReadingPlan` 主文件缺失/为空/损坏时回退 `.bak`。实测 goal 45→50→45 多次写入文件均存在，goalUpdatedAt 正确；反向改服务器 goal 60，App 一轮内拉到 60。 |
| 6 | 自动路径冲突不弹面板（pending+状态图标）；删除墓碑行为不变 | 保持。`pushPending` 使用 `.retry` 触发，冲突仍由既有 `handle` 落 pending + 卡片图标；拉取路径只更新进度，不产生冲突。未改 `BookRecord`/删除墓碑任何逻辑。 |

## 文件与关键行段

### 1) `Bookself/Services/ReaderSyncCoordinator.swift`
- `47-121`：`ReadingPlanSyncResult` / `FullSyncReport`（全量结果 + 摘要）。
- `176-195`：启动时读取持久化的 `lastFullSyncAt` / `lastFullSyncSummary`。
- `200-320`：`syncReadingPlanNow(force:)` awaitable 版本（plan 串行链、先写 plan/pending、LWW/每日每设备 max、成功/失败返回结果）；`syncReadingPlan(force:)` 保留 fire-and-forget 包装。
- `748-780`：`attach(library:)` / `setForegroundActive(_:)` / `startPassiveLoop`（180s、前台启动立即一次、后台停止）。
- `825-916`：`fullSync(library:)`（书库列表 → push pending → plan → home.json → 全量记录拉取 → collections）。
- `922-956`：`pushPending(books:)`（.retry 触发，自动路径不弹面板）。
- `958-1018`：`pullRecords(books:library:)`（pending 跳过；baseline 比服务器 mtime 新则跳过；写 baseline + 更新书架进度）。
- `1020-1048`：`passiveCandidates(books:serverHome:limit:)` 纯函数（home.json lastOpened 更新或进度差 → 候选，最多 10 本）。
- `1430-1438`：`LibrarySyncChange` 通知（收藏夹重读）。

### 2) `Bookself/Services/SidecarStore.swift`
- `530-548`：`recordModificationDates()` 一次列 `records/`，返回 bookKey → 服务器 mtime（全量同步跳过未变记录）。
- `883-925`：`loadReadingPlan()`：主文件 notFound / 空 / 坏 JSON 都先读 `.bak`（避免「主文件在原子写删除窗口被删后当成服务器没有计划」）。
- `928-960`：`saveReadingPlan()`：写前合并最新 → 写 `.bak` → **直接覆盖写主文件**（不走 rename）→ 失败 `client.disconnect()` 重连再写一次。注释说明了 Samba `STATUS_OBJECT_NAME_COLLISION` 的实测原因。

### 3) `Bookself/Services/SMBClient.swift`
- `510-607`：`writeAtomically` 增加 `directFallback`、rename 3 次重试、删除后等待 150ms、回滚写入重试。
- `610-628`：`moveWithRetry`（200ms × 3；Samba 删除/句柄释放窗口）。
- `630-646`：`restoreFile`（旧内容写回 3 次 + 最后用 `.bak` 兜底，避免主文件永久消失）。

### 4) `Bookself/Models/LibraryStore.swift`
- `718`：`scheduleHomeSync` 的 Task 改为 `_ = await syncHomeIndex...`（适配新的返回值）。
- `726-752`：新增 `syncHomeIndexNow()`：取消 3s 防抖，立即执行 home 推送+拉取，返回 `(server: HomeIndex?, completed: Bool)`，供全量/被动同步判断 home.json 是否真的读到。
- `737-805`：`syncHomeIndex(...) async -> (HomeIndex?, Bool)`：离线/配置变化返回 `(nil,false)`，成功返回服务器原始 home。

### 5) `Bookself/Features/Settings/SettingsView.swift`
- `27`：`@ObservedObject sync = ReaderSyncCoordinator.shared`。
- `56`：Form 增加 `syncSection`。
- `227-249`：「从服务器刷新书库」按钮改为 `runFullSync()`，spinner/禁用与全量同步联动；footer 说明与「立即同步」同链路。
- `272-320`：新增「同步」Section：`立即同步`、上次同步时间、上次结果摘要、foreground 3 分钟说明。
- `330-380`：阅读计划 Section：Stepper 改动 0.8s 防抖后调 `syncReadingPlanNow(force:)`；按钮改为「立即同步阅读计划」，使用新链路并显示成功/失败；footer 说明 `.bookself/reading-plan.json`。
- `471-500`：`runFullSync()`（设置页两个入口共用）；`schedulePlanSyncAfterGoalEdit()`。

### 6) `Bookself/Features/Home/HomeView.swift`
- `405-414`：`ReadingPlan.addReading` 末尾 `Task { @MainActor in syncReadingPlan(force: true) }`。阅读器退出/进后台的 `recordReading` 调用会立即把本次时长并入服务器计划；失败由协调器写 `plan/pending.json`。

### 7) `Bookself/App/RootView.swift`
- `45-48`：`.task { attach(library: library) }`；`scenePhase` active/background → `setForegroundActive`。App 启动即注册被动同步。

### 8) `Bookself/Features/Library/LibraryView.swift`
- `253-256`：收到 `LibrarySyncChange` 后 `reloadCollections()`。设置页全量同步后收藏夹 UI 立即重读。

### 9) `BookselfTests/ReadingTimeTests.swift`
- `211-301`：新增 `passiveCandidates` 筛选/上限/本机书排除、`FullSyncReport` 摘要覆盖各阶段；原有 plan LWW / 每设备 max / 缺失字段 / pending meta round-trip 测试保留。

## 实测证据（NAS 真侧车）

### A. 「立即同步」全量（设置页点击）
- App prefs `bookself.sync.lastFullSyncAt`：`1796879433.520646` → `2026-12-10 13:10:33`；摘要：
  `书库 279 本 · 记录推送 0 · 拉取 274 · 阅读计划已同步 · 收藏夹 3 个`
- 同一入口在 13:43:21 再跑一次：摘要相同，证明按钮→全量链路稳定。
- 增量优化后 13:48:11 点击，13:48:29 完成（约 18s），摘要 `拉取 269`；`lastFullSyncAt=1796881709.381474`。
- 设置页 UI 实测显示：
  - 「同步」Section、按钮「立即同步」
  - 「上次同步 12月10日 13:43」
  - 摘要一行（书库 279 本 · 记录推送 0 · 拉取 274 · 阅读计划已同步 · 收藏夹 3 个）
  - 「从服务器刷新书库」点击后按钮变「正在同步…」并写回新的 `lastFullSyncAt`（同一链路）。

### B. 退出阅读 / 进后台立即上传
- 阅读器打开《伦敦蒙难记》后关闭（onDisappear）：
  - `records/88282cfba5269411014ccb3b.json` 的 `updatedAt` 从测试前值变为 `2026-12-10T05:15:27Z`，`progress=0.30458715596330277`、`page=166`、`deviceName=macbook-pro.local`。
  - 说明进度经 `enqueueReaderSave` 串行队列在退出时上传成功。
- 进后台（Simulator Home 键，ReaderView `scenePhase == .background`）：
  - `reading-plan.json` 当天设备 `12fc303c-...` 秒数：`462.75635504722595` → `539.8119560480118`（+77.0556s）
  - `updatedAt`：`2026-12-10T05:34:41Z` → `2026-12-10T05:38:13Z`
  - 文件 mtime `13:38:13`，主文件存在（证明「后台立即上传时长 + 计划写入」同时成立）。

### C. 前台被动拉取（反向改服务器）
- 测试前先备份服务器 `records/88282...json` 与 `home.json`。
- 直接把服务器 record 改成 `progress=0.60 / page=326 / updatedAt=2026-12-10T05:20:10Z / deviceName=android-test`，并把 `home.json` 对应条目改为 `progress=0.60 / lastOpened=2026-12-10T05:20:10Z`。
- 终止并重启 App（启动即触发一次被动同步）：
  - 日志：`2026-12-10 13:20:29 Bookself: 前台自动同步完成 push=0 pull=2 plan=ok home=ok`
  - 本地 `library.json` 该书 `progress`：`0.014678899082568808` → `0.6`
  - 首页 UI 实测「伦敦蒙难记 · 60%」，home.json 被拉回（证明记录 + home 都拉）。
- 顺序保证：每轮先 `pushPending`，本机有 pending 的书 `pullRecords` 直接跳过；home 的合并本身也是「先写本机镜像再读服务器合并」。

### D. 阅读计划修复（失败复现与成功）
- 失败复现：旧代码点击同步后日志
  `Bookself: 阅读计划同步失败（已暂存本机）：Error code 17: Open failed with (0xc0000035) STATUS_OBJECT_NAME_COLLISION.`
  随后服务器 `reading-plan.json` 主文件消失，只剩 `.bak`；`loadReadingPlan` 旧实现把 notFound 当「服务器没有计划」。
- 修复后：
  - 设备目标 45→50 后一轮被动同步：服务器 `goal=50`、`goalUpdatedAt=2026-12-10T05:33:51Z`、`updatedAt=05:33:51`，主文件存在（mtime 13:33:51）。
  - 目标 50→45 再一轮：`goal=45`、`goalUpdatedAt=05:34:41`、`updatedAt=05:34:41`，主文件仍在（mtime 13:34:41）。
  - 反向改服务器 `goal=60`、`goalUpdatedAt` 加 10s，重启 App：App prefs `bookself.readingPlan.dailyGoalMinutes` 变为 `60`（LWW 拉取生效）。
  - 主文件缺失时日志 `阅读计划主文件缺失，已从 .bak 读取：/Books/.bookself/reading-plan.json`（恢复路径生效，不再把服务器计划当空）。
  - plan pending / baseline 单测 `testPlanPendingMetaRoundTrips`、LWW/每设备 max 单测全部通过。
- 测试后已把 `reading-plan.json` / `.bak` / `home.json` / record 恢复为测试前内容；恢复后 plan 为 `dailyGoalMinutes=45`、`updatedAt=2026-12-10T03:52:31Z`、当天设备秒数 `268.43196403980255`。

## 验证命令

```bash
cd /Users/leo/Desktop/Bookself

# 构建（通过）
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentSync \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
# ** BUILD SUCCEEDED **

# 全量单测（通过）
xcodebuild test -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentSync \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E'
# Executed 251 tests, with 2 tests skipped and 0 failures
# ** TEST SUCCEEDED **
```

构建产物：`DerivedDataAgentSync/Build/Products/Debug-iphonesimulator/Bookself.app`；已安装到指定模拟器（未 boot/kill 模拟器）。

## 已知限制

1. **阅读计划写入改为直接覆盖（带 `.bak`）**：这台 Samba 的 rename 覆盖不可用，继续 temp+rename 会把主文件删掉。计划只有几百字节，写前 `.bak` + 覆盖写的窗口很小；`loadReadingPlan` 从 `.bak` 恢复。其它记录 / home / collections 仍走 `writeAtomically`（本次也增加了 rename 重试和回滚兜底）。
2. **首次全量同步仍可能 2–3 分钟**：首次没有 baseline 时要逐本读 274 份 records。之后用 `recordModificationDates` + baseline mtime 跳过未变文件，实测一轮约 18s。逐本串行是为了不与阅读器保存争同一 SMB 会话。
3. **被动拉取每轮最多 10 本候选**：只拉 home.json 里 `lastOpened` 更新或进度有差的书；未变更 home 的纯标注改动会在打开书时通过 `loadReadingRecord` 读到，不保证 3 分钟内出现在书库。
4. **3 分钟周期未等满一整轮实测**：已验证启动即时一次、13:20:29 的被动同步日志和 180s 循环代码；没有连续观察 3 分钟后的第二次定时触发（模拟器测试期间多次重启 App，定时器被重置）。
5. **App 被强杀时阅读时长可能丢**：时长在 `ReadingPlan.recordReading`（退出/进后台）写入；被系统强杀时不会触发。进度本身在 `performReaderSave` 已先落 pending，不受影响。
6. **未测自动冲突面板**：代码路径 `pushPending` 用 `.retry`，按既有 `handle` 逻辑只落 pending + 图标；没有构造真实的两端同时改同一本书的冲突场景做 UI 点验。
7. **未改 ReaderView**：现有 `scenePhase == .background` / `onDisappear` 已调用 `stopReadingSession`、`syncAnnotationsIfNeeded`、`flushReadingRecord`，本次只在 `ReadingPlan.recordReading` 增加计划同步触发，因此没有「待办修改 ReaderView」项。

## 测试数据清理

- 服务器 record / home / reading-plan 已恢复为测试前文件（备份在 `/Users/leo/.hermes/cache/scratch/bookself-sync-verify/`）。
- 服务器 `reading-plan.json.bak` 也复制回与主文件一致的测试前内容。
- 模拟器 App 本地目标 45、当天秒数 268.43、London 书的本地进度/lastOpened 恢复为测试前值；删除本次测试新增的 plan/record baseline 与 home 离线镜像，避免下一次启动把测试值推回服务器。
- 模拟器 App 当前处于终止状态（未 boot/kill 模拟器）。
