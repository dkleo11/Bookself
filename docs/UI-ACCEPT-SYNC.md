# iOS 同步端到端验收（UI-ACCEPT-SYNC）

日期：2026-12-10
范围：仅验收 `/Users/leo/Desktop/Bookself` 已安装的 iOS 构建，**未改任何源码/测试，未 git commit**。模拟器只用 `338E8B41-4BDC-413F-AD40-1103763BDC6E`（iPhone 17 Pro）。服务器侧车以 NAS 真实目录 `/Volumes/personal_folder/Books/.bookself` 为准。

## 环境与构建

- 使用 `338E8B41` 上 **20:15 安装的 Debug 构建**；`Bookself.app/Bookself` mtime `2026-12-10 20:15:49`，`find Bookself -name '*.swift' -newer` 为空 → 二进制晚于全部源码，无需重新编译；本次未额外 build。
- 测试期间该模拟器被**另一个进程并发重装/重启 App**（data container 在 21:33 与 21:35 两次变化）。这导致部分 UI 点击落在过渡态，详见「未验项」。
- 证据目录：`/tmp/DDAcceptSync5/{shots,evid}`；历史证据复用 `~/.hermes/cache/scratch/bookself-accept-sync/`。

## 结论速览

| # | 项目 | 结论 |
|---|---|---|
| 1 | 设置「立即同步」书库+记录+计划+收藏夹，摘要/时间正确、失败不误报 | **部分验证**。设置页「同步」Section、「立即同步」、上次时间与摘要均正确显示；本次因并发重装导致点击未能可靠触发，按下后的时间/摘要刷新未取到新证据。失败路径未构造。 |
| 2 | 退出阅读几秒内 record updatedAt/progress 变化；进后台也测 | **退出：通过**（服务器 record 在退出后 <1s 更新）。**后台：部分符合**。后台 1s 内把进度写成本机 pending（页面 5、progress 0.00917），但未在后台上传成功；回前台后 21:25:41 补推成功。 |
| 3 | 改服务器 record 与 plan goal ≤4 分钟内拉回；先推后拉不盖 pending | **通过**。服务器 record 改 page400/progress 0.7339 后 **82s** 被拉回（`pull=1 plan=ok home=ok`）；goal 45→50 在 ~87s 内写入本机；pending 页面 5 在回前台时先推后拉，未被服务器 page14 覆盖。 |
| 4 | 刷新书库与立即同步同链路 | **代码链路通过，UI 按压未验**。两入口同调 `ReaderSyncCoordinator.fullSync`；按钮与说明可见。 |
| 5 | 计划双向：本地→服务器、服务器→本地，.bak 不丢文件 | **通过**。服务器 goal 45→50 被本机拉到 50；本机 goal 50→55 推到服务器 `13:54:10Z`，再改回 45 `13:55:03Z`；主文件与 `.bak` 均存在且可解码。 |

## 逐项证据

### 1) 设置「立即同步」全量

- UI 实测截图：`shots/settings-sync-section.png`、`settings-sync-section2.png`
  - 「同步」Section 下可见「立即同步」行；
  - 「上次同步 12月10日 20:00」；
  - 摘要：`书库 279 本 · 记录推送 0 · 拉取 1 · 阅读计划已同步 · 收藏夹 3 个`。
- 该时间/摘要与 prefs 一致：`bookself.sync.lastFullSyncAt = 1796904000.814668`（2026-12-10 20:00 左右）、`bookself.sync.lastFullSyncSummary` 同上。
- 代码对应：`Features/Settings/SettingsView.swift:272-320`（syncSection，按钮 `立即同步` 显示 spinner/「正在同步…」）、`:471-500`（`runFullSync()`）；`Services/ReaderSyncCoordinator.swift:825-916`（`fullSync`：书库 → push pending → plan → home → 全量记录 → collections）。
- **未验**：本次点击「立即同步」未能可靠落在按钮上（模拟器并发重装/过渡动画），没有取到按下后的新 `lastFullSyncAt`/摘要。失败不误报路径（离线/单步失败摘要）也未构造。

### 2) 退出阅读 / 进后台

**退出阅读（通过）**
- 阅读《伦敦蒙难记》，关闭阅读页后 <1s：
  - 服务器 `records/88282cfba5269411014ccb3b.json` mtime `21:21:46`；
  - `page=14`、`progress=0.025688073394495414`、`updatedAt=2026-12-10T13:21:46Z`、`deviceName=macbook-pro.local`。
- 前值：`page=12`、`progress=0.0220183`、`updatedAt=11:55:44Z`。
- UI 截图：`shots/after-reader-close.png`（关闭后书详情进度变 3%）。

**进后台（部分符合）**
- 阅读页翻到 5/545 后按 Simulator Home（App 于 `21:23:57` 进入 background）：
  - 1s 内本机 `SyncMeta/server-350ba44bb44fe154/pending/88282...json` 生成，内容 `page=5, progress=0.009174311926605505, updatedAt=2026-12-10T13:23:57Z`；
  - **服务器 record 未在后台期间变化**（仍为 page14）；
  - 回前台后 `21:25:41` 服务器 record 变为 `page=5, progress=0.00917, updatedAt=13:25:41Z`。
- 代码：`Features/Reader/ReaderView.swift:637-646`（scenePhase == .background → `flushReadingRecord()`）、`1689-1708`（`flushReadingRecord`，`canPersistProgress` 才写）；`Services/ReaderSyncCoordinator.swift:496`（`enqueueReaderSave` 串行队列），失败落 pending。
- 现象：后台 flush 确实执行并把进度写入 pending，但 App 被挂起前没有完成 SMB 上传；因此「进后台几秒内服务器 record 变化」在本环境**未成立**，需回前台补推。

### 3) 服务器改动 ≤4 分钟拉回 / 先推后拉

**record 拉回（82s）**
- 服务器写入 `page=400, progress=400/545=0.7339, updatedAt=2026-12-10T13:46:16Z, deviceName=accept-server`，同时改 `home.json` 对应条目的 progress/lastOpened。
- `21:47:38` 日志：`前台自动同步完成 push=0 pull=1 plan=ok home=ok`；本机 `library.json` 中该书 `progress: 0.7339`、`lastOpened` 更新。
- 证据：`evid/logs/passive-sync.log`；截图 `shots/library-after-pull.png`（书库卡片显示对应进度）。

**plan goal 拉回（~87s）**
- 服务器 goal 45→50（`updatedAt/goalUpdatedAt=13:32:32Z`）后，App prefs `bookself.readingPlan.dailyGoalMinutes` 由 45 变 50；`21:33:59` 日志 `plan=ok`。
- 代码：`ReaderSyncCoordinator.swift:200-330`（读远端 → LWW/每日每设备 max → 写回 → 更新本机）；`SidecarStore.swift:928-960`（写前 `.bak` + 直接覆盖写）。

**先推后拉不盖 pending**
- 服务器 record 为 page14（`updatedAt 13:21:46Z`）时，本机 pending 为 page5（`updatedAt 13:23:57Z`）。回前台后服务器最终为 page5（`13:25:41Z`），证明 pending 先推、pull 没有把本机待推记录覆盖回 page14。
- 代码顺序：`ReaderSyncCoordinator.swift:825-916`（fullSync 内 push pending → plan → home → pull），`958-1018`（`pullRecords` 对 pending 书跳过）。

### 4) 刷新书库与立即同步同链路

- `Features/Settings/SettingsView.swift:227-249`：按钮「从服务器刷新书库」→ `runFullSync()`；`:272-320`「立即同步」→ 同一 `runFullSync()`；`:471-500` 两处共用 `ReaderSyncCoordinator.shared.fullSync(library:)`。
- UI：`shots/settings-sync-section.png` 上方可见「从服务器刷新书库」按钮及其 footer（明确写「和下方『立即同步』走同一条全量链路」）。
- **未验**：按钮按压后 `lastFullSyncAt` 变化未在本次复现（同 §1 的点击问题）。

### 5) 阅读计划双向 + `.bak` 不丢文件

- 服务器→本地：goal 45→50（`13:32:32Z`），本机 prefs 变 `50`。
- 本地→服务器：
  - 本机 goal 50→55（终止 App 后 PlistBuddy 改 `bookself.readingPlan.dailyGoalMinutes` + `cfprefsd` kickstart + 启动，等价于 Stepper 写入）→ 服务器 `13:54:10Z goal=55, goalUpdatedAt=13:54:10Z`；
  - 再改回 45 → 服务器 `13:55:03Z goal=45`。
- `.bak`：
  - `reading-plan.json` 与 `reading-plan.json.bak` 同时存在；55 时 `.bak=50`（上一版）、main=55；改回 45 后 main=45、`.bak` 保留 55/50 历史，二者均可 `json.load`，`days` 4 天完整。
  - `records/88282...json` 与 `records/88282...json.bak` 同时存在；main 完整可解析。
  - 日志多次出现 `rename 覆盖被拒绝，改为直接覆盖写 …STATUS_OBJECT_NAME_COLLISION`，随后直接覆盖写成功，主文件未消失（`evid/logs/smb-write.log`）。
- 证据：`evid/plan-final.json`、`plan-final.bak`、`record-final.json`。

## 不符合项 / 风险（现象 + 文件位置，未改代码）

1. **后台退出未在后台上传完成，改落 pending**
   - 现象：按 Home 后 1s 内 pending 写入（page5/0.00917），服务器 record 保持 page14；回前台 21:25:41 才补推。
   - 位置：`Bookself/Features/Reader/ReaderView.swift:637-646`（background → `flushReadingRecord`）→ `Bookself/Services/ReaderSyncCoordinator.swift:496`（`enqueueReaderSave` 入串行队列）；失败/未完成时 `SyncMeta/.../pending`。
   - 影响：验收要求「进后台也测」的「几秒内服务器变化」在后台态不成立；数据不丢（pending 可重放），但依赖下次前台。

2. **SMB rename 覆盖始终被拒，计划写入依赖直接覆盖 fallback**
   - 现象：每次 plan 写都记录 `rename 覆盖被拒绝 … STATUS_OBJECT_NAME_COLLISION`，随后直接覆盖写成功；当前主文件与 `.bak` 均完整。
   - 位置：`Bookself/Services/SMBClient.swift:510-607`（`writeAtomically` 的 rename→删旧→重试→`directFallback`）；`SidecarStore.swift:928-960`（plan 直接覆盖写）。
   - 风险：若直接覆盖写中断，主文件可能半写；现有 `.bak` 可恢复（本次未构造断网，未验恢复路径）。

## 未验项

- §1「立即同步」按钮实际按压后的 `lastFullSyncAt`/摘要刷新、以及离线/单步失败时「失败不误报」的 UI 文案（因并发重装 + 点击落在过渡态，未能可靠触发）。
- §4「从服务器刷新书库」按钮按压后的同链路时间刷新（同上）。
- 计划 `.bak` 在主文件被写坏时的自动恢复路径（未构造断网/半写）。
- App 被杀后 pending 跨重启重放（本次只验证了后台 pending → 前台重放）。

## 测试后恢复

- goal：服务器与本机均恢复为 **45**（`reading-plan.json` main 45，`.bak` 保留上一版）。
- 进度：服务器 record 与 `home.json`、本机 `library.json` 均恢复为测试前 **page 12 / progress 0.0220183**（`updatedAt` 取恢复写入时刻 `13:55:37Z`，原时间无法回填）。
- 阅读时长：`2026-12-10` 本机设备 `12fc303c-…` 秒数已恢复为测试前 `1975.3989711999893`（脚本回写 plan main；`.bak` 保留写入前内容）。
- 未改源码/测试；未 git commit；未启停任何模拟器。
