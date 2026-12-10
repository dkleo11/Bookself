# 第四轮审计（iOS 数据层：Services / Models）

范围：`Bookself/Services/**`、`Bookself/Models/**`，重点复核上一轮刚改的三处（
`SMBClient.writeAtomically`、`SidecarStore.loadRecord` 抛 `CorruptSidecarError`、
本机导入 id 公式），再扫剩余未修 P2。
基线：`xcodebuild test` 222 passed / 2 skipped。本轮收工：**235 passed / 0 failed / 2 skipped**（新增 13 个用例）。
`Bookself/Features/**` 只读（另一代理在改）；未提交 git。

---

## 0. 四个怀疑点的结论

| # | 怀疑点 | 结论 | 依据 |
|---|---|---|---|
| 1 | `writeAtomically` 在翻页/退出热路径上写放大 | **部分成立**：翻页不是热路径（服务器书翻页不写 SMB，只写本机文件：`ReaderView.swift:1608-1618`）；**退出/后台保存**与**书签/标注动作**才是热路径，一次保存合计 **10 个 SMB 往返**（`ensureContainer` 2 次 exists + 5 次读 + 3 次写），改动前是 **7 个**（2 + 4 读 + 1 直写）→ **+43% 往返、写入字节约 2 倍**。`.bak` **不无限堆积**（同名覆盖）。`.tmp-*` **会在失败/被杀时残留且无清理器**。失败分支**有真实的静默丢记录路径**（详见 P1-1）。 | `SMBClient.swift:438-475` |
| 2 | `loadRecord` 抛错会让用户打不开书 | **不成立**：4 个调用点全部有兜底，阅读器 catch 后仍继续解析正文并打开书。但**降级不完整**（无 pending 时进度回到第一页、该书永久 pending、每次打开追加一份损坏归档）：见 P1-5。 | `ReaderSyncCoordinator.swift:376/470/644`、`LocalRecordStore.swift:159`、`ReaderView.swift:1159-1166`、`1678` |
| 3 | 本机 id 公式变化让记录/收藏/缓存错位 | **不成立（除了一个真实回归）**：记录 key、页面 key、书签 key、封面、收藏成员、home.json 全按「完整 UUID」或「路径哈希」走，**仓内没有任何地方把 `<前缀 12 位>-<名>` 解析回 id**（只有 `ImportService.swift:97` 写）。旧书 id 留在 `library.json` 里不动，与新的确定性 id 共存安全。真实回归只有一个：**升级后重导同一份文件会多出一条同名、进度 0 的副本 + 磁盘上两份文件** → 已修。 | `RecordRouter`（`LocalRecordStore.swift:234-243`）、`ShelfCollectionStore.swift:8-16`、`LibraryStore.swift:668-690` |
| 4 | 剩余 P2 里有真正影响用户的 | **成立 3 条**：P2-10（空列表清架，最伤）、P2-24（版本不排序）、以及上一轮 id 改动带出的重导副本。P2-4/P2-8/P2-16/P2-17/P2-18/P2-23 逐条结论见 §3。 | 见下 |

---

## 1. 已修（4 条，都有测试）

### 1.1 P2-10 服务器「成功列出 0 本书」会瞬间清空整库 —— 已修
- 位置：`Bookself/Models/LibraryStore.swift:147-172`（`RemoteShelfEmptyListingGuard`）、
  `:521-530`（接线）、`:561-575`（拦截与提示）、`:267-273`（状态字段）。
- 用户后果（修前）：共享正在重挂、权限抖动、或选到一个同名但空的目录时，SMB **成功**返回
  0 条书，`refreshRemoteLibrary` 直接用空数组替换当前服务器的整组书 —— 用户拉一次刷新就看到
  「书全没了」（首页分区同时变空）。虽然记录（按路径哈希）没有真丢，但用户很容易以为丢库，
  去重新导入或删服务器，此时才真的丢。
- 修法：连续两次空列表才采纳。第一次保留上次书架，`remoteState = .failed("服务器这次没有列出
  任何书（上次有 N 本）…再刷新一次即可确认")`，复用现有失败横幅把话说清楚；第二次仍为 0 才
  照实清空。`previousCount == 0`（新目录/换服务器/本来就是空架）时不拦，避免误报。
- 测试：`HomeShelfSectionsTests` 新增 4 例（首次保留 + 第二次采纳 / 非空中断归零 / 空架立即采纳
  / 新文件夹不告警）。

### 1.2 上一轮 id 改动的回归：重导同一文件多出一条副本 —— 已修
- 位置：`Bookself/Models/LibraryStore.swift:832-912`（`upsertImported`、`adoptImport`、
  `storedNameSuffix`、`legacyDuplicateBook`、`removeStoredFile`）、
  `Bookself/Services/ImportService.swift:148-172`（`LocalBookFileSignature` + `signature(ofStoredFile:)`）。
- 用户后果（修前）：旧安装用旧公式（`文件名 + 字节数`）导入过 `三体.epub`。升级后再导入同一个
  文件，新公式算出不同 id → 书架里出现**两条同名书**，新条目进度 0、旧条目的进度/书签/已读完状态
  （记录也按旧 id 存）留在旧条目上；同时 `Documents/Books` 里**同一份文件存两份**（100MB 的 PDF
  就是 200MB）。
- 修法：id 匹配不上时，再按「存储文件名尾缀相同 + 字节数相同 + **内容指纹相同**」认一次旧条目；
  命中则保留旧 `id` 与全部阅读状态，只把 `fileName` 换成新副本，并删掉旧文件。三者必须全中才合并，
  所以旧公式本来分不开的「同名同字节数但内容不同」的两本书**不会**被误并；文件读不到
  （signature 为 nil）时按新书处理。
- 测试：`CoverExtractorTests` 新增 4 例（命中合并 / 同大小异内容不合并 / 跳过服务器书与异尾缀 /
  无签名按新书）。

### 1.3 指纹缺失时 id 退回旧公式（上一轮文档承诺与实际不符） —— 已修
- 位置：`Bookself/Models/Book.swift:55-79`。
- 用户后果（修前）：上一轮注释写「读不到文件时…仍是旧行为而不是新 id」，但实际算的是
  `"local|名|大小|"`（多一个分隔符），**既不是新公式也不是旧公式**。同一份文件在「当时读不到、
  之后读得到」时会算出两个不同 id → 又一条副本。
- 修法：`contentFingerprint` 为空 → 直接走旧公式 `localFileID(fileName:byteCount:)`（同时把这个
  旧公式显式保留成函数，便于识别历史 id）。有指纹时行为不变（同名同字节数的不同书仍然分开）。
- 测试：`CoverExtractorTests` 新增 2 例（旧公式常量锁定 `cb47b7df-…-f796f4`——旧安装
  `library.json` 里就是这个值，改了会让旧书记录/收藏/封面全部对不上；空指纹 == 旧公式）。

### 1.4 P2-24 更新源不排版本，`versions[0]` 当最新 —— 已修
- 位置：`Bookself/Services/UpdateLogic.swift:125-165`。
- 用户后果（修前）：软件源被手工编辑 / 由旧脚本生成 / 第三方托管时，顺序不一定「新在前」。
  取第一条会把**旧版当新版**：用户被提示「升级」到更旧的版本，或者真正的新版被第一条挡住
  永远不提示。`1.0.10` vs `1.0.9` 尤其容易踩。
- 修法：解析 `versions[]` 全部条目后按「版本号 → 构建号」挑最新（与 `isNewer` 同一口径），
  说明文字跟着被选中的那条走；都解析不了时确定性地取第一条。
- 测试：`UpdateCheckerTests` 新增 3 例（乱序取 1.0.10 / 同版本取更大构建号 / 全不可解析时取第一条）。

---

## 2. P1（未修，写清修法；全部卡在「没有 SMB 单测能盖住」这一条）

### P1-1 `writeAtomically` 双 rename 失败分支可能删掉主记录且无备份
`Bookself/Services/SMBClient.swift:461-474`
- 触发链：读旧内容超时（`:443` 把**所有**读错误都吞成 `previous = nil`）→ 写 temp 成功 →
  rename 失败 → 删旧（`:465`）成功 → 第二次 rename 又失败 → `if let previous` 为 nil，什么都不写回
  → `removeFile(temp)` → 抛 `renameError`。结果：**记录文件从服务器上消失**，且这次没有 `.bak`
  （`keepPrevious` 因 previous 为 nil 被跳过）。`loadRecord` 遇到文件不存在返回 nil（不会去读
  `.bak`），下一次保存就用当前页 + 空集合写回 —— 该书在服务器上的书签 / 笔记 / 标注**永久丢失**。
- 用户后果：NAS 休眠唤醒、Wi‑Fi 抖动、切后台被踢时点书签/退出阅读 → 这本书的标注没了，且不会
  有任何提示。
- 修法（3 行）：
  ```swift
  } catch let renameError {
      // 没有旧内容副本时绝不删目标：删掉再改名失败会把主文件直接弄丢。
      guard let previous else { throw renameError }
      do {
          try await removeFile(target)
          try await self.move(temp, to: target)
      } catch {
          try? await writeAtomically(previous, to: target, keepPrevious: false)
          try? await removeFile(temp)
          throw renameError
      }
  }
  ```
- 未修原因：`writeAtomically` 只有 AMSMB2 一条 IO 通道，`IsolatedSMBTests` 默认 skip（无服务器），
  本轮无法给出「能盖住」的测试。需要真实 NAS（或给 SMBClient 抽一层可注入的 transport）。

### P1-2 `.bak` 本身是非原子写，掉线会把「唯一的救命副本」写坏
`Bookself/Services/SMBClient.swift:449`（`try? await write(previous, to: target + ".bak")`）
- 用户后果：`write` 是「先截断再写」。上一次写 `.bak` 途中掉线 → `.bak` 是半份 JSON。之后主文件
  万一损坏，`loadRecord` 的 `.bak` 恢复路径（`SidecarStore.swift:596-604`）也解不出来 → 抛
  `CorruptSidecarError` → P1-5 的永久 pending。**备份在最需要它的时刻最不可靠**。
- 修法：把 `.bak` 也走「temp + rename」；且 `.bak` 只保留**能解码**的内容（现在的 `previous` 是
  原始字节，可能本身就是损坏内容）。可复用同一函数：`writeAtomically(previous, to: target + ".bak",
  keepPrevious: false)`（递归深度 1）。代价是每次保存 +1 往返（见 P2-12 的取舍）。
- 未修原因：同上（无 SMB 单测）。

### P1-3 失败分支的「写回旧内容」也是非原子写
`Bookself/Services/SMBClient.swift:470`
- 用户后果：第二次 rename 失败后写回旧内容时再被中断（同一段网络已经不稳定，概率不低）→ 主文件
  停在半份 JSON。此时 `.bak` 还在（若 P1-2 未修则可能也被写坏），`loadRecord` 会走损坏路径。
- 修法：`try? await writeAtomically(previous, to: target, keepPrevious: false)`（不递归进 `.bak`）。
- 未修原因：同上。

### P1-4 `.tmp-*` 残文件无任何清理器
`Bookself/Services/SMBClient.swift:440`（每次写一个新 UUID 名）、`:453-456`、`:471`
- 用户后果：写入失败且 `removeFile(temp)` 也失败（典型就是掉线），或 App 在写 temp 期间被杀 →
  `.bookself/records/<key>.json.tmp-xxxxxxxx` 永久留在服务器上。每失败一次多一个（几 KB），
  没有任何代码会删它；用户在 NAS 上能看到一堆垃圾文件，而且**没有任何界面能清**。
- 修法：`ensureContainer()` 之后（或每次 `loadRecord` 成功后）顺手扫一次 records 目录，删掉
  `*.json.tmp-*`；或给 `writeAtomically` 加「写前先删同名前缀的旧 tmp」。注意要按前缀过滤，
  不能误删别人的文件。
- 未修原因：同上。

### P1-5 侧车损坏后：降级不完整 + 该书永久 pending、无出口、归档每打开一次多一份
`Bookself/Services/SidecarStore.swift:579-610`（尤其 `:605-608` 归档）、
`Bookself/Services/ReaderSyncCoordinator.swift:451-490`
- **不会打不开书**（`ReaderView.swift:1164` catch 后只弹 toast，继续 `loadContent`）。但用户实际看到：
  1. 没有 pending 时 `loadReadingRecord` 抛错 → `record == nil` → 阅读器按 legacy 页/第一页打开，
     **用户读到第一页、以为进度丢了**。
  2. 之后每次保存都 `stagePending`，每次重试都因 `loadRecord` 抛错而失败 → 该书永久显示「待重试」，
     **没有任何界面入口能让用户「以本机为准覆盖服务器」**，除非手动去 NAS 上修文件。
  3. 归档名是 `<bookKey>-<秒级时间戳>`（`:639-645`），**每次打开、每一秒都写一份**
     `Documents/CorruptSidecars/`，反复打开同一本坏书记录会慢慢堆到几十上百个文件。
- 修法（全在 Services 内可落地）：
  - `loadReadingRecord` 的 catch 里，`pending` 之后再加一档 `metaStore.readBaseline(key)`（最近一次
    成功同步的副本）作为降级内容返回，让用户至少回到上次的位置（仍保留 toast 由 Features 打）；
  - 归档去重：写入前若同名 `.json` 已存在（或按内容的 SHA-256 命名），跳过重复归档；
  - `BookRecordSyncer` 增加一个 `forceOverwriteRemote` 入口（忽略 corrupt 一次、显式覆盖），供「以本机为准」
    按钮背后调用（按钮本身在 Features，需要另一代理接）。
- 未修原因：第 1、3 条可以修，但「降级后是否真的该静默显示 baseline」需要产品口径（Features 侧要
  配合提示）；第 2 条要 Features 按钮。先把结论记录下来，避免我单方面改语义。

---

## 3. P2

### P2-11（新编号）`writeAtomically` 的读放大与重复读
`SMBClient.swift:438-475`、`SidecarStore.swift:676-691`、`ReaderSyncCoordinator.swift:1376-1394`
- 服务器书的一次「退出/后台保存」或「加书签」实际走：`ensureContainer` 2 次 `exists` →
  `performReaderSave` 读远端(1) → `runSync` 读(2) → `guardedSave` 读(3) → `saveRecord` 再读(4) →
  `writeAtomically` 读旧内容(5) + 写 `.bak` + 写 temp + rename = **2 + 5 读 + 3 写 = 10 个往返**。
  改动前是 2 + 4 读 + 1 直写 = **7 个**（`writeAtomically` 本身相对旧的直写贡献 +1 读 +2 写操作）。
- 用户后果：NAS 上 50–80 ms/往返 → 一次保存 0.5–0.8 s。退出阅读后马上划走 App，保存可能被系统
  挂起打断；书签/标注连点时队列会明显滞后（好在 pending 已先落本机，不会丢）。写入字节 ~2 倍
  （旧内容又整份写一遍 `.bak`）。
- 修法（按收益排序）：① `saveRecord`/`guardedSave`/`runSync` 的重复读合并成一次（把读到的
  `BookRecord` 往下传）；② `writeAtomically` 加参数 `previous: Data?`，让「刚读过同一文件」的调用方
  直接传，省掉第 5 次读；③ `.bak` 不在每次写都刷新（`keepPrevious` 只有主文件不存在或上次失败时才写）。
- 未修：无 SMB 单测；需要真实服务器量测后再动。

### P2-4 `ReaderSyncCoordinator.serialized` 的 `chains` 永不清理 —— **成立（低影响）**
`ReaderSyncCoordinator.swift:339-351`
- 现在 `chains[key] = Task { _ = await task.value }` 只增不减：每本碰过的书留一条链尾 Task，直到
  App 退出。按书数（而不是按翻页数）增长，每条约几十字节，10 万本也不可能；影响是可忽略的内存
  与「看起来像泄漏」。iOS 进程本来就会回收。
- 修法（可选）：给链尾加 token，完成时 `if chains[key]?.id == token { chains[key] = nil }`。
- 未修：收益太小，且需要为测试暴露 `chainCount` 这类内部状态（增加测试专用 API 不划算）。

### P2-16 `UpdateChecker` 在弹窗真正显示前就写 `prompted` —— **成立，受白名单阻塞**
`UpdateChecker.swift:134-141`
- 用户后果：检查器写好 `prompted` 后，根视图若因为 App 冷启动被系统杀掉、或当时不在前台/弹窗被
  其他弹窗挡住，这个版本**永久不再提示**（用户只能手动检查）。
- 修法：`prompted` 改成「弹窗被 dismiss/展示成功后」由根视图回调确认；`UpdateChecker` 先记
  「待确认的 key」，下次检查时若发现待确认未完成则重新提示。
- 未修原因：确认时机在 `Features`（根视图），本轮禁改。

### P2-17 `KeychainStore.set` 先删后加，Add 失败会把密码弄丢 —— **成立**
`Models/ServerSettings.swift:317-337`
- 用户后果：改密码时 `SecItemDelete` 成功、`SecItemAdd` 返回 `errSecMissingEntitlement`/`errSecInteractionNotAllowed`
  → 旧密码没了，下次连服务器登录失败（现在只打了 NSLog）。用户得重新输一遍密码，且会以为「密码
  保存失败=App 坏了」。
- 修法：先 `SecItemUpdate`；返回 `errSecItemNotFound` 才 `SecItemAdd`；两步都失败时把旧值写回。
- 未修：单元测试里访问 Keychain 依赖宿主 entitlements，模拟器上不稳定，拿不到可靠绿灯。

### P2-18 `BookCache.serverIdentity` 与 `ReaderSyncCoordinator.identity` 口径不一致 —— **成立（低影响）**
`BookCache.swift:131-140` vs `ReaderSyncCoordinator.swift:179-186`
- 差异：host 是否 `lowercased()`、`port == 0` 是否补 445、folder 是否走 `SMBClient.normalizedPath`
  （反斜杠 / `.` / `..` / 重复斜杠）。对规范输入（小写 IP、有端口、`/Books`）两者**恰好一致**，
  所以现有缓存目录不会失效；只有手输 `NAS.local` vs `nas.local`、或 `folder = ".//Books"` 这类
  情况会产生两套缓存目录（旧缓存变孤儿、离线副本「看起来丢了」需要重下）。
- 修法：`BookCache.serverIdentity` 内部改为调用统一的 `ReaderSyncCoordinator.identity`（或抽一个
  shared 纯函数），保留现有输出格式以免动缓存目录名。
- 未修：影响面窄，改动却会碰到缓存目录命名（一旦格式有任何偏差，全量离线副本失效），收益比不划算。

### P2-23 `ReaderPageCache` 只按 `book.id` 缓存 —— **基本被上一轮 id 改动化解**
`ReaderView.swift:1237-1282`
- 原来「同一 id 的文件被重导替换后仍读旧解析结果」的窗口，因为新公式带内容指纹而消失（改内容 =
  换 id）。**残留**：服务器书同一 `remotePath` 的文件在 NAS 上被换成另一个版本时，`stableRemoteID`
  由路径决定不变 → 本次运行内仍读旧解析（重启即恢复）。
- 修法：key 用 `book.id + remoteSize + 文件修改时间`（本地书用已存文件的大小），或把 `remoteSize`
  纳入 key。
- 未修：影响是「重启前内容不刷新」，且需要一个能解释清楚的 key 口径。

### 其余（本轮确认不修的候选）
| 编号 | 位置 | 用户后果 | 不修原因 |
|---|---|---|---|
| P2-8 | `SMBClient.swift:120-152` | 并发连不同服务器时覆盖 manager | **已在上一轮修掉**（`dropConnection()` + `pendingConnect` 串行化），本轮复核无问题 |
| P2-14 | `SidecarStore.swift:742-754` | 墓碑数组只增不减，记录 JSON 与每次写入体积长期变大 | 剪枝会带来「删除被复活」的正确性风险，需要先定义时间窗（建议 180 天，且两端都超过才剪） |
| P2-11 旧版 | `SidecarStore.swift:166` `prefix(300)` | 300 条以外的旧条目从 home.json 消失 | 可从书架快照重建（`homeIndexFromBooks`），可恢复 |
| 收藏夹 | `ShelfCollectionStore.swift:8-16` | 配了服务器时本机书无法加入收藏夹（`bookKey` 返回 nil） | 行为面在 Features，且涉及跨端 key 契约 |

---

## 4. 交叉核对：id 变化到底碰了哪些 key（逐项）
| key 种类 | 生成方式 | 旧书（旧 id） | 新书（新 id） | 结论 |
|---|---|---|---|---|
| 本机记录 `Records/SyncMeta/…`、`Documents/Records/<id>.json` | `RecordRouter.local` = `book.id.uuidString` | 不变 | 新值 | 安全（按完整 UUID） |
| 阅读页/书签/标注的 UserDefaults key | `bookself.reader.page.<id>` 等 | 不变 | 新值 | 安全 |
| 封面文件 | `CoverStore.<id>.jpg` | 不变 | 新值 | 安全 |
| 收藏夹成员 | `ShelfCollection.bookKey(bookID:remotePath:folder:)` → 本机书用 `book.id.uuidString` | 不变 | 新值 | 安全（成员是完整 UUID 字符串，不是前缀） |
| home.json `bookKey` | `SidecarStore.bookKey(forRelativePath:)` 的路径哈希；`homeIndexFromBooks` 只收 `origin == .server` | — | — | 本机 id 完全不参与 |
| 正文缓存 key | 本机书按 `fileName`；服务器书按 `remotePath + BookCache.serverIdentity` | 不变 | 新值 | 安全 |
| 文件名前缀 `<id 前 12 位>` | `ImportService.swift:97` | — | 新值 | 只写不读（全仓 grep 无解析点） |

唯一需要兼容的是「同一份文件在两种公式下的 id 差异」→ 已由 §1.2 / §1.3 覆盖。

---

## 5. 验证
- 命令（唯一允许）：`xcodebuild test -project Bookself.xcodeproj -scheme Bookself -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' -quiet`
- 结果：**235 passed / 0 failed / 2 skipped**（基线 222/2；新增 13 例：
  `UpdateCheckerTests` 3、`HomeShelfSectionsTests` 4、`CoverExtractorTests` 2 + 4）。
- 未做真机/模拟器点按验收；未提交 git；`Bookself/Features/**`、`project.yml`、`*.xcodeproj` 均未改动。

## 6. 建议下一步（按性价比）
1. 上真实 NAS 验证并修 P1-1/P1-2/P1-3（同一处 3 行 + 1 个复用调用，收益是「不再静默丢标注」）。
2. Features 代理接两处 UI：`prompted` 确认时机（P2-16）、损坏记录的「以本机为准覆盖」（P1-5）。
3. 再动 P2-11 的重复读合并（省 2 个往返，风险低但需要量测）。
