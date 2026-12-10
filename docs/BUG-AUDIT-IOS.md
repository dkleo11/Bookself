# Bookself iOS Services / Models Bug 审计（只读）

- 审计对象：`/Users/leo/Desktop/Bookself`，以**工作区磁盘内容**为准（HEAD `91ab2ad`，另有约 4000 行未提交改动）。
- 覆盖文件：`Bookself/Services/{SidecarStore,ReaderSyncCoordinator,LocalRecordStore,BookCache,RemoteLibrary,RemoteCoverExtractor,SMBClient,ImportService,CoverExtractor,ReadingTimeSync,ShelfCollectionStore,UpdateChecker,UpdateLogic}.swift`；`Bookself/Models/{LibraryStore,ServerSettings,Book}.swift`。
  按任务约定略过 `ReaderFontCatalog`、`ReaderFontLibrary`、`BookPaginator`（阅读器由父代理负责）。
- 方法：只读 `grep` / 读文件 + 对照 Android 仓库（`/Users/leo/Desktop/Bookself-Android`）的真实模型与同步实现；未修改源码、未跑 `xcodebuild`/`xcodegen`、未启停模拟器。文中代码片段是**修法示意，未编译**。
- 分级：P0＝数据丢失 / 串库 / 崩溃 / 跨端契约不一致；P1＝功能静默失效或难以察觉的错误行为；P2＝健壮性 / 性能 / 代码质量。

---

## 结论速览

已核查确认**已修好**的历史坑：

| 历史坑 | 结论 | 证据 |
|---|---|---|
| SMB 路径始终带前导 `/`，`bookKey`/缓存 key 对归一化路径哈希 | 已修 | `SMBClient.swift:417-434`、`SidecarStore.swift:267-272`、`BookCache.swift:105-147` |
| 缓存 key 带服务端身份（不含用户名/密码） | 已修 | `BookCache.swift:111-140`（`smb://host:port/share/folder`） |
| 同步绑定发起身份、自建 SMBClient、换配置作废、pending 按身份分区 | 主体已修 | `ReaderSyncCoordinator.swift:94-120,162-201,233-245,251-299,338-387` |
| library.json 用 2001 起秒数，sidecar/首页用 ISO8601 无小数秒 | 已修 | `LibraryStore.swift:717-725`（默认 JSONEncoder 日期策略）；`SidecarStore.swift:311-313,348-350,115-127` |
| 串行写入 + load→merge→save | 主体已修（仍有边角） | `ReaderSyncCoordinator.swift:233-245`、`SidecarStore.swift:337-343` |
| 删除墓碑 | iOS 已做，**Android 端缺字段** → 见 P0-1 | `SidecarStore.swift:19-33,357-412` |
| 刷新结果归属发起请求的书库 | 已修 | `LibraryStore.swift:296-380`（前后各核对 `settings`） |
| 解析/提封面后台 | 已修（正文解析 `Task.detached`，封面 `nonisolated async`） | `ReaderView.swift:780-786`、`CoverExtractor.swift:55-82` |
| 本地原子写 | 已修 | `LibraryStore.swift:719-720`、`LocalRecordStore.swift:96-100`、`BookCache.swift:182-183` |
| EPUB href `%20` 与 zip 条目名不一致 | 正文读取已修；**封面路径未修** → 见 P1-6 | `ImportService.swift:981-1002` vs `RemoteCoverExtractor.swift:123-145` |

**P0 = 4 条**（见下）。

---

# P0（数据丢失 / 崩溃 / 跨端契约）

## P0-1 删除墓碑跨端契约不一致：Android 不认 `deletions`，iOS 删掉的书签/笔记/标注会被 Android 保存时抹掉墓碑并复活

- 位置（iOS）：`Bookself/Services/SidecarStore.swift:19-33`（`BookRecord.deletions` 只存在于 iOS 模型）、`Bookself/Services/SidecarStore.swift:357-412`（iOS 合并按墓碑压掉条目）。
- 位置（Android，契约对照）：`Bookself-Android/app/src/main/java/com/leo/bookself/model/BookRecord.kt:20-31`（`data class BookRecord` 没有 `deletions` 字段）；`Bookself-Android/app/src/main/java/com/leo/bookself/services/SidecarStore.kt:120-126`（`Json { ignoreUnknownKeys = true }`）；`.../SidecarStore.kt:207-224`（`saveRecord` 无条件 `mergeSidecarRecordForSave` 后整条再编码）；`.../SidecarStore.kt:302` 起的 `mergeSidecarRecordForSave` 没有墓碑处理。
- 用户可见后果：在 iPhone 上删掉一个书签/一条笔记/一处高亮，服务器 sidecar 里写入了 `deletions`；Android 端读到该记录后，只要它保存一次（加笔记、同步进度等），`deletions` 字段会被 kotlinx.serialization 直接丢弃，且 Android 的并集合并会把远端已删条目重新并回来。删除永远无法在两端收敛：iOS 第二次合并时又被旧副本“复活”，用户看到“删了又回来”。
- 根因：`BookRecord.deletions` 是 iOS 单端新增的可选字段。Android 的 `ignoreUnknownKeys` 只保证“读不炸”，**不保证未知字段在重写时保留**；而 Android 的 `mergeRecords` 没有任何墓碑逻辑。契约字段只在一端实现。
- 修法：
  1. Android `BookRecord` 增加同名字段，`deletedAt` 用 ISO8601 字符串（与现有 Android Date 序列化一致）：
     ```kotlin
     @Serializable
     data class RecordDeletion(
         var id: String = "",
         var kind: String = "",      // bookmark / note / highlight
         var deletedAt: String = iso8601Now(),
     )
     // BookRecord 内：
     var deletions: List<RecordDeletion>? = null
     ```
  2. Android `mergeRecords` 增加与 `SidecarStore.mergeDeletions` / `applyingDeletions` 等价的并集+压制逻辑；`saveRecord` 合并后**必须保留** `deletions`，`save` 前对 bookmarks/notes/highlights 应用墓碑。
  3. 发布顺序：Android 先升级并兼容旧记录；iOS 在 Android 版本覆盖前不要单方面依赖墓碑（或加服务端 `.bookself/records/<key>.json` 的 `schemaVersion` 并在缺失时提示）。
- 修复风险：动 sidecar 公共 JSON schema，双端必须同步发版；`RecordDeletion.deletedAt` 的时区/格式必须与 iOS `.iso8601` 一致（无小数秒、UTC `Z`）；Android 旧版本仍会丢字段，只能覆盖升级，不能回滚。

## P0-2 离线点「同步阅读记录」/离线退出阅读会把空记录当成最新本机版本暂存，联网自动重试后用进度 0、页码 nil 覆盖服务器记录

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:338-387`（`syncNow`）；其中 `362-368` 在远端读取失败且没有 pending 时构造 **空 `BookRecord(bookKey:relativePath:title:)`**（progress 0、page nil、无书签）；`Bookself/Services/SidecarStore.swift:808-815`（`stagePending` 把空记录盖上 `updatedAt = now` 写成 pending）；`Bookself/Services/SidecarStore.swift:743-772`（`runSync` 把 pending 合并进 local 后交给 planner）；`Bookself/Services/SidecarStore.swift:603-631`（planner 在无 base 时按 `updatedAt` 新者胜，空记录刚被 `now` 盖过）；`Bookself/Services/SidecarStore.swift:846-854`（`isEmptyBody`）。
- 用户可见后果：设备离线时在书库卡片点一次“同步阅读记录”，或离线打开一本服务器书后退出（触发 `syncAnnotationsIfNeeded`），本机就会留下一条“空”的 pending。回到网络后 `LibraryView` 的自动重试（`LibraryView.swift:176/181`、`ReaderView.swift:735`）会把它当成用户最新的本机记录：若服务器记录自 base 后没变，planner 走 `.push`，用空记录的标量（progress 0、page nil、locator nil）覆盖服务器，**用户读到第 80% 的书下次打开回到第 1 页，书架进度归零**；书签/笔记因并集还在，但阅读位置被清空。若服务器端也改过，则被误判为冲突，用户选“本机”同样会归零。
- 根因：把“远端读不到”与“本机确实把进度归零”混为一谈。`syncNow` 在网络失败时伪造了一条内容为空但时间戳最新的“本机权威记录”，`stagePending` 又给它盖了 `now`；`BookRecordSyncPlanner` 只看 `updatedAt` 与 body 差异，没有“这条记录没有任何可信标量”的概念。`enqueueReaderSave` 的同类 fallback（`ReaderSyncCoordinator.swift:268-275`）也构造空记录，只是随后 `mutate` 通常会写入真实页号，所以在“只同步标注”的路径仍会触发同一问题。
- 修法：
  1. `syncNow` 读失败时优先用 pending，其次用 **baseline**，最后才允许空记录；没有可信底稿就直接报错，不进入 `syncer`：
     ```swift
     } catch {
         if let pending = self.metaStore(for: target).readPending(key) {
             local = pending.record
         } else if let baseline = self.metaStore(for: target).readBaseline(key) {
             local = baseline
         } else {
             self.states[key] = .failed
             self.alert = SyncAlert(title: "无法读取服务器上的记录",
                                    message: "本次没有同步，也没有改动服务器上的进度。请联网后重试。\n\(error.localizedDescription)")
             return nil
         }
     }
     ```
  2. `BookRecordSyncer` 加“无标量”保护，放在 `remoteNow` 读取成功之后、`plan` 之前（`SidecarStore.swift:767-769` 附近）：
     ```swift
     static func isScalarless(_ r: BookRecord) -> Bool {
         r.progress == 0 && r.page == nil && r.locator == nil
     }

     // runSync 内：
     let base = meta.readBaseline(bookKey)
     var localForPlan = local
     if Self.isScalarless(localForPlan), let anchor = remoteNow ?? base {
         // 本机没有可信的阅读位置：保留集合改动，标量一律取服务器/基线
         localForPlan = BookRecordSyncPlanner.withScalars(
             SidecarStore.merged(local: localForPlan, remote: anchor),
             scalarFrom: anchor
         )
     }
     let plan = BookRecordSyncPlanner.plan(local: localForPlan, remote: remoteNow, base: base)
     ```
     并把 `300` 行的计划替换成 `plan`，同时 `execute` 的 `remoteNow` 参数不变。
  3. `runSync` 的 `remote.loadRecord` catch 里，如果 `isEmptyBody(local)` 且 `meta.readPending(bookKey)==nil`，返回 `.failed` 而不是 `stagePending`（空记录没有可保留内容，不应制造 pending）：
     ```swift
     } catch {
         if isEmptyBody(local), meta.readPending(bookKey) == nil {
             remember(bookKey, .notSynced)
             return .failed(reason: error.localizedDescription)
         }
         return stagePending(bookKey, local, reason: error.localizedDescription)
     }
     ```
  4. 迁移旧数据：`retryPending` 读到的 pending 如果 `isScalarless` 且无集合内容，直接 `meta.clearPending(bookKey)` 并返回 `.upToDate`（避免历史毒 pending 继续覆盖）。
- 修复风险：用户确实主动把进度拖回 0（当前 UI 没有该入口）会被判为“无标量”；若以后加“重新开始阅读”，需要显式写入 `progress = 0, page = 1`（page 非 nil 即不被判 scalarless）。`syncNow` 读失败改为 alert 而非“暂存本机”，需要同步更新 LibraryView 的提示文案与测试预期。

## P0-3 服务器上的记录/首页/收藏 JSON 是非原子写：SMB 中途断线会截断旧文件，`loadRecord` 又把损坏 JSON 当“没有记录”，下一次保存会把整份书签/笔记覆盖掉

- 位置：`Bookself/Services/SMBClient.swift:321-337`（`write` 对已存在文件走 `append(data:toPath:offset:0)`：`AMSMB2` 的实现先 `truncate(toPath, toLength: 0)` 再写；对不存在的文件走 `O_RDWR|O_CREAT|O_EXCL`。AMSMB2 自己的文档明确写 “Data saved in server maybe truncated when completion handler returns error”，见 `DerivedDataMerge/SourcePackages/checkouts/AMSMB2/AMSMB2/AMSMB2.swift:1048-1090,1700-1725`）。
- 位置：`Bookself/Services/SidecarStore.swift:298-314`（`loadRecord` 用 `try? decoder.decode`：损坏 JSON **返回 nil，不报错、不保留原件**）；`...:322-353`（`saveRecord` 随后直接写新记录）；`...:465-488`（`home.json` 同样的非原子写）；`Bookself/Services/ShelfCollectionStore.swift:70-78`（收藏夹同样非原子写）；`Bookself/Services/ReadingTimeSync.swift:35`（阅读时长同样非原子写）。
- 用户可见后果：家庭 Wi-Fi / NAS 休眠、切后台、SMB socket 被踢时，正在写的 sidecar 只写了一半。之后任意设备 `loadRecord` 得到 nil，把它当“这本书还没有记录”；下一次阅读保存会用当前进度 + 空集合写回去，**原来几十个书签/笔记/高亮永久丢失**（另一台设备手里的旧副本若再合并，也没有墓碑可依托）。`home.json` 被截断时“最近阅读”整份消失（有本机镜像兜底，但另一台新设备读到 nil）；`collections-v1.json` 截断时收藏夹整份报错、无法加载。
- 根因：本地写全部 `.atomic`，但 SMB 写没有任何“临时文件 + 重命名”或“保留上一份备份”的保护；同时 `loadRecord` 把“解析失败”与“文件不存在”合并成 nil，使损坏文件失去恢复入口。
- 修法：
  1. `SMBClient` 增加原子写（AMSMB2 已暴露 `moveItem(atPath:toPath:)`，见 `AMSMB2.swift:845-860`）：
     ```swift
     extension SMBClient {
         func writeAtomically(_ data: Data, to path: String) async throws {
             let target = Self.normalizedPath(path)
             let temp = target + ".tmp-" + String(UUID().uuidString.prefix(8))
             try await write(data, to: temp)
             do {
                 try await withManager { manager in
                     try await manager.moveItem(atPath: temp, toPath: target)
                 }
             } catch {
                 try? await removeFile(temp)
                 throw error
             }
         }
     }
     ```
     如果目标服务器的 rename 不允许覆盖已存在文件（libsmb2 行为需实测），退化为：写 `.tmp` → 读旧文件保留内存 → `removeFile(target)` → rename；rename 失败时把旧内容写回 target，并保留 `.tmp` 供人工恢复。
  2. `SidecarStore.saveRecord` / `saveHomeIndex` / `ShelfCollectionStore.save` / `ReadingTimeSync.run` 全部改用 `writeAtomically`。
  3. `loadRecord` 损坏时不要只返回 nil：先尝试同目录 `<name>.json.bak` / `<name>.json.tmp-*`，能解出就恢复主文件；解不出至少 `NSLog` 并保留 `.broken` 副本（本机 `LocalRecordStore.swift:64-74` 已有这套做法，远端照抄）。
  4. 低频兜底：写前把旧内容写成 `recordPath + ".bak"`（JSON 只有几 KB，代价可接受），`loadRecord` 主文件坏时读 `.bak`。
- 修复风险：SMB rename 的覆盖语义各服务器不同（Samba / Windows / NAS 对 `ReplaceIfExists` 支持不一），需要真实服务器验证；`.tmp` 残留要纳入清理策略；备份文件会让 `.bookself/records` 目录多一倍文件，需要在 `usage`/清理逻辑中排除或定期回收。

## P0-4 ZIP 解压按中央目录声明的 `uncompressedSize` 直接分配内存，恶意/损坏 EPUB 可让 App OOM 被杀

- 位置：`Bookself/Services/CoverExtractor.swift:352-366`（`ZipReader.inflate`：`Data(count: expected)`，`expected` 来自 ZIP 中央目录的 `uncompressedSize`，最大可达 `0xFFFFFFFE`）；`Bookself/Services/CoverExtractor.swift:309-315` / `Bookself/Services/RemoteCoverExtractor.swift:107-113`（只排除 `0xFFFFFFFF` 的 ZIP64，未排除 2–4GB 的普通条目）；`CoverExtractor.swift:328-349`、`RemoteCoverExtractor.swift:123-145` 调用 `inflate`；`ImportService.swift` 的 `ZipReader` 解析章节同样走这里。
- 用户可见后果：导入或打开一本构造过/损坏的 EPUB（例如一个声明 3GB 解压大小的封面条目），后台解析线程直接 `Data(count: 3GB)`，iOS 因内存压力把 App 杀掉——用户看到“闪退”，且下次打开同一本书继续闪退。远端封面抽取也会在内置阅读器/后台触发同样分配。
- 根因：相信 ZIP 头里的 `uncompressedSize`，没有绝对上限与压缩比上限；`compression_decode_buffer` 只在输出缓冲里解压，无法拦截超大的“合法”声明值。`RemoteZipReader` 虽然只读远端几十 KB，但内存分配是本机行为，同样危险。
- 修法：
  1. 在 `ZipReader.inflate` 加硬上限（按单条目，不是整本书）：
     ```swift
     static func inflate(_ data: Data, expected: Int, maxEntryBytes: Int = 64 << 20) -> Data? {
         guard expected > 0, expected <= maxEntryBytes, !data.isEmpty else { return nil }
         var destination = Data(count: expected)
         // ...原有压缩调用...
         guard written == expected else { return nil }
         return destination
     }
     ```
  2. 在 `ZipReader.init` / `RemoteZipReader.loadCentralDirectory` 解析条目时直接丢弃 `uncompressed > maxEntryBytes` 的条目（或保留但 `data(for:)` 返回 nil，以免封面兜底选中它）。章节文本通常 < 2MB、图片单张 < 20MB，`64MB` 上限足够；若担心大画册，给 128MB 并配合 `autoreleasepool` 分章解析。
  3. 压缩比保护（可选）：`expected <= max(data.count * 4096, 1 << 20)`，拦住 1KB→1GB 的经典 zip bomb；不要过滤合法的 100x HTML。
  4. 远端路径同时检查 `book.remoteSize`（`RemoteCoverExtractor.swift:22-27`）与 EOCD 的 CD 边界，异常时直接返回 nil，不进入解压。
- 修复风险：上限会把极少见的超大单页扫描图/整本单 HTML 判为不可解析；需要在阅读器回退路径里提示“文件结构异常”，而不是白屏；`RemoteZipReader` 的条目过滤要与本地保持同一套常量，避免本地能开、远端封面抽不出。

---

# P1（功能静默失效 / 难以察觉的错误行为）

## P1-1 `saveRecord` 只在远端 `updatedAt` **严格大于**本地时才合并；同秒/直写路径会整条覆盖远端新加的书签、笔记

- 位置：`Bookself/Services/SidecarStore.swift:337-343`。
- 后果：iOS 直写路径（`ServerRecordStore.save`，即归属其它 profile 的服务器书；见 `LocalRecordStore.swift:162-164`）不经过 `BookRecordSyncer` 的 `guardedSave`。本地记录在 `updatedAt = Date()`（带亚秒）后写；远端另一台设备在同一秒内先写的新书签/笔记，其 JSON 时间是 `...:00Z`（无亚秒），`remote.updatedAt > record.updatedAt` 为 false → 不合并 → 整个远端集合被本地快照覆盖。Android 的 `saveRecord` 是无条件 merge（`Bookself-Android/app/src/main/java/com/leo/bookself/services/SidecarStore.kt:207-224`），所以两端行为也不一致。
- 根因：冲突判定用“秒级截断的远端时间 vs 亚秒的本地时间”，且把“远端相等/略早”当成“远端旧，可整条覆盖”。
- 修法：只要远端存在且内容不同，就先做集合/墓碑合并；标量按“谁更新”选择，同秒用确定性 tie-break（或保留本地标量但绝不丢远端集合）：
  ```swift
  if let remote = try? await loadRecord(bookKey: record.bookKey), remote != record {
      var merged = SidecarStore.merged(local: record, remote: remote)
      if remote.updatedAt <= record.updatedAt {
          // 标量以本地（本次写入方）为准，但远端集合已并入 merged
          merged = BookRecordSyncPlanner.withScalars(merged, scalarFrom: record)
      }
      record = merged
  }
  ```
- 修复风险：同一设备上一次写过的记录在下次保存时会被“合并”一次，内容相同无影响；若本地确实是“回退进度”的主动操作，`withScalars` 保证本地标量仍胜出。

## P1-2 `saveRecord` 用 `try?` 吞掉远端读取失败，然后在没有读到远端的情况下直接覆盖写

- 位置：`Bookself/Services/SidecarStore.swift:337`（`if let remote = try? await loadRecord(...)`）。
- 后果：读远端因瞬时错误（超时、连接重建、权限抖动）失败时，不进入合并分支，直接写本地记录；若写随后成功（重连后），另一台设备刚写的书签/笔记被整条覆盖，且没有任何提示。
- 根因：把“读取失败”和“远端没有记录”都映射为 nil，写路径又未区分。
- 修法：读失败时中止保存并抛出（让 `BookRecordSyncer` 走 `stagePending`；直写路径给用户 toast）：
  ```swift
  let remote: BookRecord?
  do { remote = try await loadRecord(bookKey: record.bookKey) }
  catch { throw error }   // 不写，交给上层暂存
  ```
  若担心离线直写不可用，可改为“读失败时先写本机 pending，再由自动重试合并”，而不是静默覆盖远端。
- 修复风险：网络差时保存会由“成功但可能丢数据”变成“失败并提示/暂存”，需要确认 UI 的 toast 与 pending 重试路径覆盖所有调用方（`ServerRecordStore` 目前没有 pending）。

## P1-3 串行队列等待期间切换服务器，`enqueueReaderSave` 直接把这次修改丢弃，且没有先落 pending

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:261-264`（进入 `serialized` 后先 `guard matchesCurrentConfiguration`，不匹配就 `return nil`）；pending 写入在 `287-291`，位于该 guard **之后**。
- 后果：用户在书里加了书签/写了笔记，退出阅读器时保存排在一条慢链（SMB 超时 60s）后面；这期间去设置切了服务器，等排队轮到时这次修改被丢，`pending` 从未写入，ReaderView 的 `bookmarks` 也随视图销毁——书签/笔记永久丢失（书架进度可能因 `markOpened` 还在，但记录侧没有）。
- 根因：把“这次保存属于旧配置”理解成“不能写 UI/不能写新服务器”，却连**旧服务器**也不写；`target.store` 本来就是旧配置的独立连接，写回旧服务器是安全且正确的。真正的隔离应只作用于 UI 结果发布。
- 修法：删除该 guard 的早退，让保存继续写 `target`（旧服务器/旧目录）；`handle()` 已有 `matchesCurrentConfiguration` 守卫（`ReaderSyncCoordinator.swift:454-457`）会丢弃旧配置的 UI 更新。若 profile 已被删除且 password 快照仍在 target 中，写旧服务器也安全；若文件已被用户删除，写入目标目录会自然失败并暂存 pending。
  ```swift
  // 不再在 work 开头 return；直接走 loadRecord → mutate → writePending → syncer
  // 结果由 handle() 的身份守卫决定是否更新界面
  ```
- 修复风险：切回旧服务器时可能出现一条“旧配置的同步成功”只更新了 pending/磁盘、不更新图标；这是预期。需要确认删除 profile 时 target 的 password 快照是否仍可用（`RecordSyncTarget.password` 是发起时快照，保留即安全）。

## P1-4 阅读器保存/自动重试的“写远端前先落本机 pending”顺序不完整：先 await 远端读取，再写 pending

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:266-291`（loadRecord 成功/失败后才构造 local 并 `writePending`）；`SidecarStore.swift:808-815`（`stagePending` 只在 syncer 尝试网络之后）。
- 后果：用户翻页退出后，如果 App 在 `loadRecord` 的 SMB 读等待期间被系统挂起/用户上滑杀进程，这次翻页/标注从未进入 pending，下次打开回到上一页；书签/笔记同理。与任务书写的“写远端前先落本机 pending”契约只是部分满足（落 pending 在“读之后、写之前”，不是“改之后立刻”）。
- 根因：local 底稿只能从远端 load（或 pending）；为了合并远端集合，读取被放在最前。没有“先用 baseline/pending 快照做一次本地暂存，再后台 reconcile”的两阶段提交。
- 修法（两阶段）：
  1. `serialized` 的 work 一开始就用 `pending ?? baseline ?? BookRecord(bookKey:..., relativePath:..., title:...)` 构造 `local`，立即 `writePending`；
  2. `mutate` 后更新 pending（再次原子写），然后再 `await target.store.loadRecord` 做正式 merge；远端读取期间进程被杀，至少 pending 里有这次 mutation；
  3. 最终 syncer 成功时 `clearPending`，失败时保留。
  这需要把 mutate 从“远端 record 上执行”改为“pending record 上执行后再与远端合并”，注意 keepLocal 冲突语义不改变。
- 修复风险：pending 会先于远端合并生成，若远端有同 id 冲突，`BookRecordSyncPlanner` 仍会用 base/远端决胜；但要防止 pending 里的旧值把远端新集合盖掉——依赖 P0-2 的合并规则与墓碑。

## P1-5 串行队列被 `configurationChanged()` 无条件清空；改缓存上限/改名等无关设置也会打断“每本书串行”

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:135-141`（`chains = [:]`、`cachedTarget = nil`、`refreshConfiguration()`）；`Bookself/Features/Library/LibraryView.swift:183-187`（`onChange(of: server.settings)` 对任何设置字段变化都调用 `configurationChanged()`）。
- 后果：用户在设置页把缓存上限从 300MB 改成 50MB（`SettingsView.swift:325-336`）或改服务器显示名，会清空正在等待的按 bookKey 串行链；旧任务继续执行，新任务不再 `await` 旧任务，两个 `runSync` 在 `loadRecord → save` 之间交错。虽然 `guardedSave` 的读回比较能兜住一部分（后写者多半变 `.stale`），但仍会出现：本可一次成功的写入变成 stale/需手动重试、状态图标抖动；`ServerRecordStore` 直写路径没有 `guardedSave`，有真实覆盖风险。
- 根因：把“身份变化需要清 UI 状态”和“清空调度链”绑在一起；只应在 `currentIdentity` 变化时重置，且已排队的旧任务应按旧身份完成或丢弃，而不是允许新任务与旧任务并行。
- 修法：
  ```swift
  func configurationChanged() {
      alert = nil
      conflict = nil
      cachedTarget = nil
      let newIdentity = Self.identity(for: ServerSettingsStore.shared.settings)
      if newIdentity != currentIdentity {
          // 身份变了：清掉旧身份的 UI/链；旧任务因身份守卫会自行作废
          chains = [:]
          refreshConfiguration()
      } else {
          refreshConfiguration()   // 只重扫 pending，不动 chains
      }
  }
  ```
  更彻底：`chains` 只按 `(identity, bookKey)` 存储；同 identity 的链绝不因设置字段变化被清。
- 修复风险：身份变化时旧任务仍在跑，`chains=[:]` 后新身份的链可能与旧身份任务并行；它们写的是不同服务器/目录（`target.store` 快照），不会串库，只是浪费连接。若希望严格串行，应等旧链完成（保留 `chains` 项而不是清空）。

## P1-6 EPUB 封面解析没有“归一化条目名”兜底：href 带 `%20`、zip 条目名不同写法时封面静默抽不出来

- 位置：`Bookself/Services/RemoteCoverExtractor.swift:29-31,123-145`（`EPUBCoverExtractor.coverData(names: zip.names) { await zip.data(for: name) }`，`data(for:)` 用精确 `entries[name]`）；`Bookself/Services/CoverExtractor.swift:122-168,178-187`（本地同一套逻辑，`resolve` 只对 href 做 `removingPercentEncoding`，不建归一化索引）；`...:328-349`（`data(for:)` 精确匹配）。
- 后果：正文解析已经在 `EPUBPackage.data(forPath:in:)` 做了“精确 → 解码 → 归一化 → 大小写不敏感”四级兜底（`ImportService.swift:981-1002`），但封面仍只有精确名。OPF 写 `images/cover%201.jpg`、zip 里实际条目是 `images/cover%201.jpg`（或 `images/cover 1.jpg`）时，封面条目命中失败；回退只找名字含“cover”的条目，若封面名是 `image001.jpg` 则彻底失败。用户看到的是生成封面，不会报错。
- 根因：`EPUBCoverExtractor` 的 `read` 闭包只接收 zip 原始名，无路径归一化查找；这项修复只在正文加载路径落地。
- 修法：抽一个共用的“归一化名索引”给 `EPUBCoverExtractor` 使用，或在 `ZipReader`/`RemoteZipReader` 内部实现 `data(forNormalizedName:)`：
  ```swift
  // SidecarStore 同款 normalizedEntryPath（ImportService.swift:6-18 已是 private）
  let wanted = normalizedEntryPath(name)
  if let exact = entries[name] { return exact }
  if let hit = names.first(where: { normalizedEntryPath($0) == wanted }) {
      return data(for: hit)
  }
  if let hit = names.first(where: {
      normalizedEntryPath($0).caseInsensitiveCompare(wanted) == .orderedSame
  }) { return data(for: hit) }
  ```
  注意 `data(for:)` 里已有 30 字节局部头 + 名字长度，查找层只需给出真实条目名。
- 修复风险：归一化后重名（如 `A%20b.jpg` 与 `A b.jpg` 并存）只能取第一条；需按 OPF 声明优先。远端每次查找多一次 O(n) 字符串归一化，封面条目数少，成本可忽略。

## P1-7 收藏夹是整文件 read-modify-write，没有串行/合并：两端同时改或本机连点会静默丢成员

- 位置：`Bookself/Services/ShelfCollectionStore.swift:33-78`（`load()` → 修改 → `save()` 写整份 `collections-v1.json`；`create`/`toggle` 是 struct 方法，无 actor/队列）。
- 后果：两台设备同时把不同的书加入不同收藏夹，后写者用旧列表整份覆盖，先写者的新增收藏/成员消失；本机两个 `toggleMembership` Task 并发（`LibraryView.swift:412-440` 每次都是新 Task）也会互相覆盖。用户只看到“收藏夹里少了一本”，没有任何错误。
- 根因：跨设备共享文件没有 CAS，也没有按 collection id 的并集合并；本机也没有串行化。
- 修法：
  1. 把 `ShelfCollectionStore` 改成 actor（或持有一个 `AsyncSemaphore`/串行队列），同一身份同一时刻只允许一个 load→save；
  2. `save` 前重新 load 远端最新，按 `id` 合并：同 id 的 `bookKeys` 取并集（若产品需要“移出”语义，则必须加 `removedKeys` 墓碑或 `updatedAt`，否则无法区分“另一台没加过”与“用户删了”）；
  3. 本机 `UserDefaults` 同样走 actor。
- 修复风险：仅做并集会让“移出收藏夹”在另一台旧副本合并时复活；若要支持删除，必须扩展 schema（与 Android 同步）。先做串行化 + 并集能解决“丢新增”，不能解决“丢删除”。

## P1-8 阅读时长同步：任一设备 JSON 损坏 → 该设备整个功能永久失败；并发读改写会短时少算

- 位置：`Bookself/Services/ReadingTimeSync.swift:22-41`（`previous` 只捕 `SMBClientError.notFound`，JSON 解码抛错直接向上；`peers` 循环里 `try JSONDecoder().decode` 任一文件坏就整体 throw）；`ReadingTimeSync.swift:34-38`（先写自己再读 peers，两台设备同时同步会互相读到旧快照）。
- 后果：某台设备上次写到一半留下损坏的 `reading-time-v1/<id>.json`，之后每次“同步阅读时长”都报错，用户以为网络问题；该坏文件永远不会自愈（没有 rename/重置逻辑）。同时同步时，双方各自写自己的最大天数再读对方，短时少算另一台当天新增的时长（下次同步会补，但首页环短时偏低）。
- 根因：没有“单个 peer 失败跳过”的容错；争用窗口没有重读/合并。
- 修法：
  ```swift
  var peers: [[String: Double]] = []
  for entry in try await client.list(directory) ... {
      guard entry.name != name else { continue }
      guard let data = try? await client.data(at: entry.path),
            let snapshot = try? JSONDecoder().decode([String: Double].self, from: data)
      else {
          NSLog("Bookself: 跳过损坏的阅读时长文件 \(entry.name)")
          continue
      }
      peers.append(snapshot)
  }
  ```
  `previous` 损坏时也不要 throw：改为视为空并在写前把坏文件改名 `.broken`（或直接覆盖）。写入用 P0-3 的原子写。
- 修复风险：跳过坏 peer 会让那台设备的时长暂时不计入（总比整功能失败好）；把坏文件改名需要额外一次 SMB 写，离线时忽略。

## P1-9 `FileSyncMetaStore` 写 pending/baseline 失败只 NSLog，`stagePending` 却仍返回 `.pending`，UI 告诉用户“已暂存在本机”但实际没有

- 位置：`Bookself/Services/LocalRecordStore.swift:454-464`（`encode` 的 `guard let data` 失败直接 return；写文件失败只 NSLog）；`Bookself/Services/SidecarStore.swift:808-815`（`stagePending` 无论 meta 写入是否成功都 `remember(.pending)` 并返回 `.pending`）。
- 后果：磁盘满、目录不可写、数据保护锁屏等情况下，用户看到“没有同步到服务器……阅读记录已暂存在本机，联网后可重试”（`ReaderSyncCoordinator.swift:496-500`），但本机 pending 文件根本不存在；重启后自动重试找不到记录，这次翻页/书签丢失且无提示。
- 根因：`SyncMetaStore` 协议全是 `Void` 非 throwing，写入结果不可观测。
- 修法：`writePending`/`writeBaseline` 改为返回 `Bool`（或 `throws`），`stagePending` 失败时返回 `.failed(reason: "本机暂存失败：...")` 并在 manual trigger 弹 alert；reader trigger 至少把状态置 `.failed`（图标可见），而不是 `.pending`。
- 修复风险：协议改动影响 `MemMeta` 测试与 Android 同源实现；失败时用户文案要如实说“没有保存”，不能再说已暂存。

## P1-10 `LibraryStore.load` 解析失败直接归档整份 library.json，App 以空书架启动且没有任何恢复入口

- 位置：`Bookself/Models/LibraryStore.swift:701-715`（`books = try JSONDecoder().decode([Book].self, ...)` 失败 → 把整份文件改名 `library.json.broken-<stamp>` → `books` 保持空数组；无重试、无提示、无 UI 入口）。
- 后果：一次磁盘损坏/手动编辑/未来字段不兼容（非 Optional 字段变更）就会让**全部本机导入书和服务器书架**在 App 里消失；文件其实还在 `Documents/library.json.broken-*`，普通用户无法恢复；本机书正文仍在 `Documents/Books`，但因为无索引也看不到。
- 根因：解码是全有或全无，失败后没有“逐条解码 / 备份回退 / 启动提示”。
- 修法：
  1. 增加逐条容错解码：先 `JSONSerialization` 取数组，再对每个元素单独 `JSONDecoder` 解码，坏的条目跳过并记录；至少保住其余书。
  2. 保留一个“上一份良好副本”：`save()` 在替换前把旧 `library.json` 复制为 `library.json.bak`（本地原子写之外再加一层），`load()` 主文件失败时尝试 `.bak`。
  3. 失败时通过 `remoteState`/专门 banner 提示“本地书库损坏，已备份为 …，请从备份恢复”，而不是静默空书架。
- 修复风险：逐条解码需要把 `Book` 解码从 `[Book]` 改为单条循环；备份文件要排除在目录扫描/清理之外；若用户手动修复了 `.broken` 文件，需要重启或加“导入备份”入口。

## P1-11 `BookDetailView.startDownload` 使用全局 `SMBClient.shared` + `RemoteLibrary` 默认 `.shared`：下载途中切换 profile 会从新服务器读同一路径，并写到新身份的缓存

- 位置：`Bookself/Features/Detail/BookDetailView.swift:371-395`（`let settings = ServerSettingsStore.shared.settings` → `SMBClient.shared.connect(settings, password: ...)` → `RemoteLibrary(folderPath: settings.folderPath).download(entry)`）；`Bookself/Services/RemoteLibrary.swift:8`（`init(client: SMBClient = .shared, ...)`）；`Bookself/Services/SMBClient.swift:196-215`（`currentManager` 无 fixedSettings 时**每次操作都重新读 `ServerSettingsStore.shared.settings`**）。
- 后果：下载 Task 在 `connect` 的 await 期间用户切到另一台服务器，`RemoteLibrary` 内部下一次 `data(at:)` 会用**新** settings 的连接读取 path；如果新服务器同路径存在文件，拿到的是新服务器内容。`BookCache.store` 的 scoped key 又按**当前** activation 身份写入，最终旧书的详情页显示“已下载”，缓存实际属于新身份/新内容；封面还会用旧 book id 保存新书的图（`BookDetailView.swift:393` 的 `CoverStore.makeCover(fromFileAt:bookID:)`），造成跨服务器封面串。
- 根因：下载没有像 `refreshRemoteLibrary` / `RecordSyncTarget` 那样绑定“发起时的 settings + 独立 SMBClient + 独立性 cache identity”，而是复用了全局 actor。
- 修法：`startDownload` 创建并使用显式 client，并把 cache identity 固定为发起时身份：
  ```swift
  let settings = ServerSettingsStore.shared.settings
  let password = ServerSettingsStore.shared.password
  let client = SMBClient(settings: settings, password: password)
  let library = RemoteLibrary(client: client, folderPath: settings.folderPath)
  ```
  `RemoteLibrary.download` 增加 `identity:` 参数传给 `BookCache.store(data:key:fileExtension:identity:)`，`BookCache` 的 `scopedKey` 接受显式身份（不再每次读全局 legacy defaults）。下载完成后校验 `ServerSettingsStore.shared.settings == settings`，否则删缓存/提示“配置已改变，请重试”。
- 修复风险：`BookCache` API 增加 identity 参数会改动调用方与测试；跨 profile 的详情页本就被 `belongsToOtherServer` 拦住，正常路径仍用当前身份，回归风险低。

## P1-12 本地导入的 id 只按“文件名 + 字节数”：同名同大小的不同书会合并成一本，重导失败还会先删掉旧文件

- 位置：`Bookself/Models/Book.swift:50-61`（`localFileID(fileName:byteCount:)`）；`Bookself/Services/ImportService.swift:89-95`（`storedName = "<id 前 12 位>-<原名>"`，同一 id → 同一目标文件）；`...:142-149`（`copy(from:to:)` 发现目标已存在先 `try? removeItem`，再 `copyItem`）。
- 后果：
  1. 两个不同来源的 `book.epub` 恰好字节数相同 → 同一个 id、同一个 `Documents/Books/<id>-book.epub`，第二次导入把第一本的文件和元数据覆盖，用户只剩一本。
  2. 同一本书重导时，若 iCloud/文件 provider 的 `copyItem` 失败（或目标写失败），旧文件已先被删除，书架上原来能读的书变成“文件不存在”，Reader 回退示例文本；`upsertImported` 尚未执行时用户也没得到“旧书已丢失”的提示（只看到导入失败）。
- 根因：id 编码没有内容维度；拷贝不是“先写临时文件，成功后替换”。
- 修法：
  1. 拷贝改为同目录临时文件 + `FileManager.replaceItemAt`（或 `moveItem` 到最终名），失败时旧文件原样保留：
     ```swift
     let temp = destination.deletingLastPathComponent()
         .appendingPathComponent(".import-\(UUID().uuidString)")
     try copyTo(temp)
     if fileExists(destination) {
         _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
     } else {
         try FileManager.default.moveItem(at: temp, to: destination)
     }
     ```
  2. id 加入内容指纹（例如 SHA-256 前 16 字节，读取时顺带计算；或至少 `fileName + byteCount + 文件头 1KB 摘要`），并对已有 id 冲突做检测：若同 id 已有 `fileName` 不同/内容摘要不同，则分配新 id 并在条目里保留两本。
- 修复风险：改 id 公式会让旧本机书在重导时产生新条目（需要迁移/复用旧 id 的兼容逻辑）；`replaceItemAt` 在部分文件 provider/文件系统上行为差异，需要真机验证。至少先做“临时文件 + 成功后再替换”，不改 id 即可消除“重导失败毁旧书”。

---

# P2（健壮性 / 性能 / 代码质量）

## P2-1 每次翻页 `markOpened` 都在主线程同步编码 + 原子写整份 library.json

- 位置：`Bookself/Models/LibraryStore.swift:213-223`（`markOpened` 末尾 `save()`）、`717-725`（`JSONEncoder().encode(books)` + `data.write(.atomic)`）。
- 后果：书多时每次翻页/恢复落页都主线程写整份 JSON（几十 KB 到数百 KB），低端设备翻页掉帧、退出阅读器卡顿；这是 Android 端 `DebouncedFileSaver` 已解决、iOS 未对齐的点。
- 修法：像 Android 一样做防抖后台写：`markOpened` 只更新 `books` 并调度 `saveDebounced`（例如 0.5–2s），encode+write 放到 `Task.detached`，用 generation 计数保证最后一次快照落盘；结构性变更（导入、刷新、删除）仍可立即写。
- 风险：App 在被杀前 1–2 秒内的翻页可能还没落盘（可接受，记录侧 pending 兜底）；要保证 `LibraryStore` deinit/后台切换时 flush 一次。

## P2-2 `LibraryStore.syncHomeIndex` 的离线镜像/应用合并全程在主线程做 JSON 编解码与磁盘写

- 位置：`Bookself/Models/LibraryStore.swift:387-430,461-548`（`homeIndexFromBooks`、`applyHomeIndex`、`writeOfflineHomeIndex`、`loadOfflineHomeIndex` 都是同步文件 IO/编码；`@MainActor` 类）。
- 后果：首页合并 300 条记录时主线程做多次 ISO8601 解析 + JSON 编码 + 写文件，冷启动/回前台可见掉帧；不是数据错误。
- 修法：把 `HomeIndex` 的 encode/decode/写盘移到 `Task.detached` 或独立 actor；UI 只接收最终合并结果；`HomeIndex.date` 用共享的 `ISO8601DateFormatter` + 锁，避免每条创建新格式化器。
- 风险：写盘与内存状态要有 generation/身份校验，避免晚到写覆盖新镜像。

## P2-3 `ReaderSyncCoordinator.handle` 每次同步成功都在主线程扫 pending 目录（`scanPending`）

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:446-465`。
- 后果：每次阅读器保存成功都 `contentsOfDirectory` + String 处理；书多/笔记多时主线程小卡顿；`states` 更新与 UI 发布在同一 runloop。
- 修法：扫描放到后台 actor/任务，结果回主线程一次赋值；平时用增量维护 `pendingKeys`（写入/清除 pending 时同步更新），只在启动/换身份时全量扫描。
- 风险：增量维护漏更新会导致图标状态不同步，需要以“启动/换身份全扫 + 运行中增量”双轨。

## P2-4 `ReaderSyncCoordinator.serialized` 的 `chains` 永不清理，按 bookKey 持有已完成 Task 与 target/settings/password

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:233-245`（每次调用覆盖 `chains[key]`，但每个 key 的最后一条 wrapper Task 永远保留）。
- 后果：同一 session 内读过的每本服务器书都留一条已完成 Task（含闭包捕获的 settings/password、BookRecord），换过目录/身份后 `configurationChanged` 不清时内存累积；书多时几十 MB 级别不夸张，但属于无界增长。
- 修法：wrapper 完成时清掉对应条目，且只清“自己”那一代：
  ```swift
  let wrapped = Task { @MainActor in _ = await task.value }
  chains[key] = wrapped
  Task { @MainActor in
      _ = await wrapped.value
      if chains[key] === wrapped { chains.removeValue(forKey: key) }
  }
  ```
  注意 `Task` 不是类，不能 `===`；用递增 generation 或包一层引用类型。
- 风险：清理与后续入队竞争时可能误删新链；需要 generation 或引用比较。

## P2-5 `BookCache.limitBytes` 只在启动和设置页 onChange 时更新；换 profile 时若 Settings 页不在前台则不重新限制

- 位置：`Bookself/Services/BookCache.swift:56-69`（冷启动读 legacy `bookself.serverSettings`）、`73-78`（`setLimit` 仅由 `SettingsView.swift:325-336` 的 onChange 调用）。
- 后果：profile A 上限 500MB，切到 profile B 上限 50MB 时，如果 Settings 页的 `onChange` 没触发（例如切换由 `LibraryView`/外部调用 `activate` 完成），`limitBytes` 仍是 500MB，B 的缓存可以继续涨；用户以为已按新上限清理。
- 修法：在 `ServerSettingsStore.activate` / `settings` 的 `didSet` 里调用 `BookCache.shared.setLimit(settings.cacheLimitBytes)`；或 BookCache 每次 evict 时从 `ServerSettings` 读当前上限（但 actor 访问需 async）。
- 风险：`activate` 与 `cacheLimit` 绑定后，打开服务器就会触发淘汰（可能删掉刚缓存的书），需保留 60s 新文件保护。

## P2-6 `BookCache` 把下载的整本书放在 `Library/Caches`（系统可回收），与“下载到本机离线可读”的产品语义冲突

- 位置：`Bookself/Services/BookCache.swift:49-57`（`FileManager.urls(for: .cachesDirectory)`）；`Bookself/Features/Detail/BookDetailView.swift:230-260`（“下载到本机”是明确的离线副本入口）。
- 后果：iOS 在磁盘压力/“清理 App 缓存”时可能整体清空 `Library/Caches`，用户离线时打开已下载的书发现要重新下载（无网络时不可读）。这不是数据丢失（服务器有源文件），但功能承诺失效。
- 修法：服务器书正文缓存移到 `Documents/BookCache` 或 `Application Support/BookCache`（可被 iCloud 备份，或用 `isExcludedFromBackup` 标记），`Caches` 只放封面/临时文件；清理逻辑与自定义上限保留。
- 风险：目录迁移要一次性移动既有缓存并在 migration 中处理失败回退；`Documents` 会进 iTunes/iCloud 备份，体积可能很大，需要 `isExcludedFromBackup`。

## P2-7 SMB 写没有 `remove` 之外的 rename 封装；`SMBClient.data(at:)` 对整本大 PDF 一次性读入内存

- 位置：`Bookself/Services/SMBClient.swift:275-286`（`contents(atPath:range: 0..<UInt64.max)` 整文件进 Data）；`Bookself/Services/RemoteLibrary.swift:33`（`download` 再整本写缓存）。
- 后果：300MB–1GB 的 PDF 会同时占用“SMB 读取缓冲 + Data + 写临时文件”的内存峰值，老设备可能被 jetsam 杀掉；下载进度也不可取消（`Task.cancel` 无法中断 AMSMB2 回调）。
- 修法：给 `SMBClient` 增加流式下载（`contents(atPath:offset:fetchedData:)` 已有 AMSMB2 API），按块写临时文件，最终 rename；`RemoteLibrary.download` 校验 `entry.size` 与读到的字节数一致，允许取消时清理临时文件。
- 风险：流式写增加失败清理与进度回调复杂度；`RemoteLibrary.download` 的调用方（BookDetailView）需要展示真实进度并处理取消。

## P2-8 `SMBClient.startConnection` 在并发连接不同 key 时会把前一个 manager 覆盖而不先断开

- 位置：`Bookself/Services/SMBClient.swift:121-143`（`pendingConnect` 只对相同 key 归并；不同 key 时等待旧 pending 后直接 `openConnection`，只在 `connect()` 入口先 `dropConnection()`，而 `startConnection` 本身不 drop 现有 manager）。
- 后果：同一 `SMBClient` 实例（主要是 `SMBClient.shared`）同时被两个配置/两个调用方连接时，先建立的连接被覆盖，socket 泄漏到 manager 释放；反复切换会产生多余握手。通常只在设置页测试连接 + 详情下载并发时出现。
- 修法：`startConnection` 在等待完不同 key 的 pending 后，先 `await dropConnection()` 再 `openConnection`；或者用连接池按 key 缓存，不再单 manager 覆盖。
- 风险：drop 会中断另一个调用方正在使用的连接（但那个 key 本来就要被替换）；需要调用方接受重连。

## P2-9 `ServerSettingsStore.deleteProfile` 只删 Keychain 密码，per-identity 的 pending/baseline/home 镜像永久残留

- 位置：`Bookself/Models/ServerSettings.swift:256-271`。
- 后果：每删除一次服务器 profile，`Documents/Records/SyncMeta/server-<hash>/{base,pending}` 与 `Records/Home/server-<hash>.json` 留在磁盘；重新添加同一服务器（同 host/share/folder）时旧 pending 会被自动重放（有时是用户想要的，有时是旧配置的脏数据），空间也持续增长。
- 修法：删除 profile 时同时清理 `SyncMeta/<directoryName>` 与 `Records/Home/<directoryName>.json`；若产品希望保留“删了再加回仍恢复”，则明确 UI 文案并保留但提供“清理该服务器缓存/待重试”入口。
- 风险：清理会丢未同步的 pending；删除应该先提示“该服务器还有 N 条未同步记录，删除后不可恢复”。需要协调 `ReaderSyncCoordinator` 的 `pendingKeys` 扫描。

## P2-10 `LibraryStore.refreshRemoteLibrary` 的成功空列表会立即清空当前服务器书架（无确认/无“上次有书”保护）

- 位置：`Bookself/Models/LibraryStore.swift:36-38`（`lastFolderPathKey` 注释说要判断“0 本书是新文件夹配错还是真的清空”，但代码从未据此做保护）、`329-373`（`currentServerBooks` 全量被 `remote` 替换）。
- 后果：用户在文件夹浏览器误选一个存在的空文件夹，刷新成功返回 0 本，当前服务器书架（以及本机 library.json 里的这些条目）立即消失；切回原文件夹并刷新可凭 `stableRemoteID(identity+path)` 重建，但普通用户会以为书全丢了；若原文件夹的 `home.json` 不存在/损坏，重建后进度显示 0。
- 修法：若 `entries.isEmpty` 且 `currentServerBooks.count > 0` 且 `lastFolderPathKey == 新 folder` 不成立（新目录）→ 弹确认“这个文件夹里没有书，切换会隐藏原来的服务器书架”；或保留旧组并在 UI 标记“服务器返回 0 本（上次 N 本）”。只有用户确认或同一目录再次返回空才应用清空。
- 风险：用户真的清空服务器文件夹时，多一次确认；需把 `lastFolderPathKey` 与 `lastIdentityKey` 的语义拆清楚（目前 `serverBooks(for:)` 已用它做 legacy 归属）。

## P2-11 `HomeIndex.merged` 只保留最近 300 条，超出部分从 home.json 永久消失

- 位置：`Bookself/Services/SidecarStore.swift:150-158`（`.prefix(300)`）。
- 后果：服务器书超过 300 本、且都读过时，第 301 本之后的书不会出现在任何设备的“最近阅读”/home 记录中；它们的 sidecar 进度仍在，书架排序/首页进度回落。产品上通常够用，但属于硬截断。
- 修法：按“最近 300 条 + 其余条目保留但低优先级”或增大上限/按时间淘汰（例如保留 90 天内有 lastOpened 的）；至少在合并时不要把已存在的旧条目裁掉，只在保存时限制新增。
- 风险：home.json 体积增长；跨端要与 Android 同改，否则 Android 300 条会再把 iOS 的扩展部分裁掉。

## P2-12 `HomeIndex.date` / `applyHomeIndex` 每条记录新建 `ISO8601DateFormatter`；排序/应用为 O(n) 次格式化器分配

- 位置：`Bookself/Services/SidecarStore.swift:122-127`；`Bookself/Models/LibraryStore.swift:473,484`。
- 后果：300 条记录合并/应用时创建数百个 formatter，首页同步在主线程（见 P2-2）时额外卡顿；不是正确性问题。
- 修法：用 `nonisolated(unsafe)` 静态 formatter + `NSLock`（或 `Date.ISO8601FormatStyle`，Swift 5.7+ 可用且 Sendable）：
  ```swift
  private static let iso = Date.ISO8601FormatStyle(timeZone: .gmt)
  static func stamp(_ date: Date) -> String { date.formatted(iso) }
  static func date(_ string: String?) -> Date {
      guard let string, let d = try? Date(string, strategy: iso) else { return .distantPast }
      return d
  }
  ```
- 风险：`ISO8601FormatStyle` 对旧格式（无小数秒）兼容性需测试；`Date.ISO8601FormatStyle` 在小数秒解析上默认严格，要显式 `includingFractionalSeconds: false`。

## P2-13 `applyHomeIndex` 用严格 `opened > current` 比较，时钟慢/同秒的设备进度不会应用

- 位置：`Bookself/Models/LibraryStore.swift:472-481`（`if opened > current`）。
- 后果：设备 B 时钟比 A 慢几秒，B 的 `lastOpened` 即使实际更晚也小于 A 已存时间；A 的首页卡片进度不会采用 B 的新进度，直到 B 再次打开（时间戳进一步前进）。表现为跨设备“我明明刚在另一台读到 60%，这边还是 40%”。
- 修法：以 `base`/记录 `updatedAt` 为第二决胜，或把 `opened` 与 `current` 以秒级（与 wire 精度一致）比较；对于差在 2 秒内且 `entry.progress` 有明显变化（>1%）的情况，按“进度变化方向”选择（需要产品确认是否接受“时钟慢但实际新”的启发式）。
- 风险：用启发式会引入“旧设备把进度拉回”的风险；更稳妥是做 service 端同步时间而非依赖设备时钟（记录 `updatedAt` 作为第二排序键）。

## P2-14 墓碑数组无上限，长年使用后每条记录的 `deletions` 只增不减

- 位置：`Bookself/Services/SidecarStore.swift:19-33,29-32`（`addDeletion` 合并进 `deletions`，没有任何裁剪）。
- 后果：一个爱标注的用户反复删改，sidecar JSON 越来越长；每次 load/merge/encode 都解析全部墓碑，SMB 往返传输变大；极端时单条记录达到数百 KB。
- 修法：墓碑保留“最近 N 天”且“比该 id 所有现存条目都新”的；或者按 id 保留最新一条即可（已实现），再加时间窗（例如 90 天）。裁掉前要确认没有离线超过 90 天的设备会复活旧条目——这是产品取舍，可用 `schemaVersion`/最终一致性提示。
- 风险：裁剪后长期离线设备合并会把旧条目复活；若两端都实现了墓碑，可把窗口设长（180 天）并保留按 kind 计数上限。

## P2-15 `EPUBCoverExtractor` 命中 meta cover id 后即使数据不是图片也直接返回，阻断后续 epub3/属性/文件名兜底

- 位置：`Bookself/Services/CoverExtractor.swift:135-144`（`if let data = await read(...) { return data }` 不校验 `UIImage(data:)`）。
- 后果：OPF 的 `<meta name="cover" content="cover-page">` 指向一个 XHTML 封面页（常见于 epub2 转换书）时，返回 XHTML 字节，调用方 `UIImage(data:)` 失败，最终没有封面；后续 `properties="cover-image"` 或 `cover` 文件名兜底根本不会执行。
- 修法：`coverData` 只返回能被 `UIImage` 解码的字节；把图片校验放在 `EPUBCoverExtractor` 内部（需要 UIKit 依赖）或返回第一份 `image/*` 数据；非图片继续尝试下一条策略。
- 风险：`EPUBCoverExtractor` 目前与 UI 解耦（可单测），引入 UIKit 会破坏纯逻辑测试；可改为在 `read` 闭包里只接受后缀图片，或让调用方循环候选。

## P2-16 `UpdateChecker` 在弹窗真正显示前就写入 `prompted` 键；根视图未展示弹窗时该版本永久不再提示

- 位置：`Bookself/Services/UpdateChecker.swift:135-146`（`defaults.set(key, forKey: prompted)` 早于 `prompt = Prompt(...)`；`UpdateCheckLifecycle` 的 alert binding 依赖 `checker.prompt`）。
- 后果：若检查发生在 App 启动早期/另一个 alert 正在展示/场景未激活，SwiftUI 可能没有把 alert 呈现出来；但“已提示”键已经写入，下次检查同一版本返回 `.alreadyNotified`，用户永远看不到更新提示。
- 修法：把 `prompted` 写入放到用户关闭弹窗之后（`promptBinding` set false 时或 alert 的“以后再说”按钮里），或至少记录“attempted/presented”两个状态并在下次启动重新弹。
- 风险：改到关闭后写会导致同一 session 重复弹（可用内存里 `presentedKeys` 去重）；Android 同键行为需对齐。

## P2-17 `KeychainStore.set` 先 `SecItemDelete` 再 `SecItemAdd`，Add 失败会丢掉旧密码

- 位置：`Bookself/Models/ServerSettings.swift:310-327`（`SecItemDelete(query)` → `SecItemAdd`，失败仅 NSLog）。
- 后果：Keychain 写入偶发失败（锁屏/配额/ entitlement）时，旧密码已被删除，新密码没写进去，用户下次连接服务器报登录失败；配置页仍显示“已保存”。
- 修法：先 `SecItemAdd`，若 `errSecDuplicateItem` 再 `SecItemUpdate`；或 `SecItemUpdate` 优先、不存在再 Add；失败时把错误抛给 UI。
- 风险：Keychain 属系统调用，需要真机回归；`kSecAttrAccessibleAfterFirstUnlock` 的语义不变。

## P2-18 `BookCache.serverIdentity` 与 `ReaderSyncCoordinator.identity` 规范不一致（host 大小写、反斜杠/`.`/`..`），同一台服务器可能因输入差异产生两套缓存

- 位置：`Bookself/Services/BookCache.swift:131-140`（host `trim` 后原样、folder 仅裁首尾 `/`）；`Bookself/Services/ReaderSyncCoordinator.swift:94-101`（host 小写、folder 用 `SMBClient.normalizedPath`）。
- 后果：用户把地址从 `nas.local` 改成 `NAS.LOCAL`，或目录写成 `/Books/../Books`，记录身份不变（归一化后）但缓存 key 变了 → 已下载书全部变“未下载”、重新下载；不串库，但浪费流量/磁盘，也让“缓存上限”看起来异常。
- 修法：`BookCache.serverIdentity` 直接复用 `ReaderSyncCoordinator.identity(for: settings)` 或抽一个统一纯函数（host 小写、folder `SMBClient.normalizedPath`、port 0→445）；`serverCacheIdentity(host:port:share:folderPath:)` 保留给测试/Android 对齐，但内部同样归一化。
- 风险：改变已有缓存 key 会让升级后旧缓存失效（可接受，代价是一次重新下载）；需要在迁移时清理旧文件或保留双读。

## P2-19 `ReaderSyncCoordinator.syncNow` 对“归属其它服务器”的书弹出“本机图书不需要同步”的错误文案

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:338-345`（`bookKey` nil 时一律提示“本机图书的阅读记录只保存在本机”）。
- 后果：用户从书库对某本服务器书点手动同步，若该书属于另一个 profile（`remoteShelfIdentity` 不匹配当前），会看到“这本不需要同步 / 本机图书……”的误导提示，不知道需要切回所属服务器；实际上 `RecordRouter` 能读写那台服务器（只是不走 current 队列）。
- 修法：按 `book.originResolved` 与 `book.remoteShelfIdentity` 分支返回不同文案：本机书、未配置服务器、属于另一台（提示切换 profile / 或直接在后台用对方 profile 同步）。
- 风险：文案改动需同步 LibraryView/Detail 的入口过滤，避免“按钮可见但不可用”的困惑。

## P2-20 `ServerRecordStore.store` 每次 `load`/`save` 都新建 `SMBClient`（即一条新 SMB 连接）

- 位置：`Bookself/Services/LocalRecordStore.swift:148-156`（`private var store: SidecarStore` 每次访问都 `SidecarStore(client: SMBClient(settings: settings, password: password))`）；`131-169` 的 `ServerRecordStore` 是 struct，无缓存。
- 后果：归属其它 profile 的服务器书（阅读器 `queueRecordUpdate` 的直写路径）每次保存 = 1 次 load + 1 次 save = 2 次新 SMB 握手；翻页退出、加书签都会触发。NAS 登录慢时明显卡顿，也增加连接数。
- 修法：把 `ServerRecordStore` 改成一个 actor/class，持有 lazy `SMBClient` 与 `SidecarStore`，或让 `RecordSyncTarget` 统一提供 store；后续直写路径复用同一连接。
- 风险：连接生命周期需在 profile 修改/密码变化时重建；与 `ReaderSyncCoordinator.cachedTarget` 的失效策略保持一致。

## P2-21 远端 `data(at:)` 用 `range: 0..<UInt64.max`，对部分 SMB 服务器/超大文件不友好

- 位置：`Bookself/Services/SMBClient.swift:275-286`。
- 后果：AMSMB2 会把 `UInt64.max` 转为 `Int64.max` 范围读取；部分 NAS 对超大 range 返回错误/慢，且无法按文件大小预分配；与 `RemoteLibrary.download` 的整本内存问题叠加（P2-7）。
- 修法：先 `fileSize(path)`（已有 API）再传 `0..<size`；下载路径改流式（P2-7）；读取记录/JSON 这类小文件可直接用无 range 的 `contents(atPath:)`。
- 风险：多一次 SMB 往返（fileSize），对记录文件可忽略；对下载可通过列表的 `remoteSize` 缓存避免。

## P2-22 `CoverExtractor` / `RemoteCoverExtractor` 的 `ZipReader` 把中央目录整体读入内存，超大 EPUB 封面抽取可能占用数 MB–数十 MB

- 位置：`Bookself/Services/CoverExtractor.swift:286-291`（读 CD 数据整块）；`RemoteCoverExtractor.swift:83-88`（同）。
- 后果：正常 EPUB CD 很小（几十 KB），但恶意/异常 EPUB 可声明数 MB CD；远端封面抽取在后台 Task 分配，叠加 P0-4 的条目分配风险。
- 修法：限制 CD 大小（例如 2MB，超出直接放弃封面/解析），或流式解析 CD；与 P0-4 的 `maxEntryBytes` 配套。
- 风险：极少数大目录 EPUB 无法抽封面，回退生成封面；不影响正文（正文解析同样走 ZipReader，需单独决定上限）。

## P2-23 `ReaderPageCache` 只按 book.id 缓存，且只留 3 本；同一 id 文件被重导替换后，本次会话仍读旧解析结果

- 位置：`Bookself/Services/ImportService.swift:1189-1232`；`Bookself/Models/LibraryStore.swift:554-576`（重导同 id 覆盖文件）。
- 后果：用户重导同名同大小的修订版（同 id），Reader 仍用上一次解析的章节/页码，直到重启或缓存被挤出；属于静默旧内容。
- 修法：`LibraryStore.upsertImported` 时调用 `ReaderPageCache.shared.remove(bookID)`（或按文件修改时间/大小做缓存键）；缓存键加 `fileName + 修改时间 + 字节数`。
- 风险：缓存失效会让下次打开重新解析（可接受）；重导后书签/页码可能因内容变化而错位，需要 Reader 侧重新定位。

## P2-24 `UpdateFeed.latest` 直接信任 `versions[0]` 是最新版，不排序/不校验版本号

- 位置：`Bookself/Services/UpdateLogic.swift:121-138`。
- 后果：维护者若把旧版本误放在 `versions` 前面，客户端会把旧版本当“最新”，或把当前版本误判为“已是最新”；版本提示错乱。
- 修法：解析所有 `versions`，按 `isNewer` 的同一比较器排序后取最大；只在该 app 条目内比较，避免跨渠道。
- 风险：AltStore 约定 `versions[0]` 最新，排序后行为对正常源一致；需要测试源含多版本。

## P2-25 `ServerSettingsStore.saveProfiles` 的兼容层把 active 配置写进 `bookself.serverSettings`，服务端身份/缓存都依赖这个“隐式全局状态”，profile 切换与设置编辑容易产生时序耦合

- 位置：`Bookself/Models/ServerSettings.swift:279-306`（`saveProfiles` 同时写 legacy 键）；`Bookself/Services/BookCache.swift:120-128`（读 legacy 键）；`Bookself/Services/BookCache.swift:115-118`（`scopedKey` 读当前 legacy 身份）。
- 后果：任何依赖 `BookCache`/`persistedLimit` 的路径如果发生在 `settings` didSet 的持久化之前（同 runloop 的异步 Task），会读到上一个 active 的身份/上限；虽然大多数调用在 MainActor 顺序执行，但后台 `BookCache` actor 调用与主线程设置写入交错时，缓存 key 归属可能落在旧配置。
- 修法：给 `BookCache` 的 scoped key 传入**显式** identity（由调用方从发起时的 `ServerSettings` 计算），不再在 actor 内部读全局 UserDefaults；legacy 键只作为兼容输出，不作为运行时身份源。
- 风险：API 变更涉及 `RemoteLibrary.download`/`BookFileLocator` 所有调用方；需要保证同一本书在下载与读取时使用同一 identity。

## P2-26 `ReaderSyncCoordinator.loadReadingRecord` 对“所属服务器已被删除”的书返回 nil，但 `ReaderView.prepareBook` 仍继续打开并可能落页

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:303-309`；`Bookself/Features/Reader/ReaderView.swift:690-710,785-800`。
- 后果：`route.isBlocked` 时 Reader 显示“记录不会写入任何服务器”，但 `loadContent` 也返回“属于另一台服务器”占位；用户仍可点开，页码恢复走 legacy UserDefaults，可能把旧页号与本机卡片 `markOpened` 更新，造成“打开一本不能读的书也改了进度”的困惑。
- 修法：`prepareBook` 对 `route.isBlocked` 直接走不可用状态（不加载 legacy 页号、不 `markOpened`、不落页），只展示说明；或在 UI 层禁止进入 Reader。
- 风险：已是现有产品行为，改动会改变“打开被删服务器书”的提示路径；需要与父代理的 Reader UX 对齐。

## P2-27 `HomeIndex.applyHomeIndex` 把空/坏 `updatedAt` 解析成 `.distantPast`：旧格式条目的完成状态静默不生效

- 位置：`Bookself/Services/SidecarStore.swift:122-127`；`Bookself/Models/LibraryStore.swift:483-505`。
- 后果：旧 home.json 没有 `updatedAt` 或 Android 旧版写出空串时，该条目的 `stateStamp` 为 `.distantPast`，而本机 `knownState` 也常常是 `.distantPast`（未读完、无 finishedState），`stateStamp > knownState` 为 false → 这条记录的 `isFinished` 不应用；若本机 knownState 有值，同样不会覆盖。表现为旧格式的完成状态/进度在别的设备上不生效，且没有报错。阅读位置仍可能按 `lastOpened` 应用，两个字段族表现不一致。
- 修法：`HomeIndex.date("")` 返回 `nil` 而不是 `.distantPast`，调用方显式区分“未知时间”；对旧格式回退到 `lastOpened`（与 `homeIndexFromBooks` 写入时的 fallback 一致）；`applyHomeIndex` 对 `updatedAt == ""` 的条目使用 `entry.lastOpened` 解析状态时间。
- 风险：改变 `date` 签名/默认会影响排序与测试（`HomeIndexSyncTests` 期待旧空值行为需同步）；Android 需要同样区分。

---

# 附：逐文件覆盖清单（供复核）

| 文件 | 审计结论摘要 |
|---|---|
| `SidecarStore.swift` | P0-1/P0-2(协同)/P0-3、P1-1/P1-2、P2-11/P2-12/P2-14/P2-27 |
| `ReaderSyncCoordinator.swift` | P0-2、P1-3/P1-4/P1-5、P2-3/P2-4/P2-19 |
| `LocalRecordStore.swift` | P1-9、P2-20；`RecordRouter` 跨 profile 路由与 `isBlocked` 无串库漏洞 |
| `BookCache.swift` | P0-3(写协同)/P1-11(身份协同)、P2-5/P2-6/P2-18/P2-25；key 已带身份 |
| `RemoteLibrary.swift` | P1-11（默认 shared client 的隐患）、P2-7 |
| `RemoteCoverExtractor.swift` | P0-4、P1-6、P2-22 |
| `SMBClient.swift` | P0-3、P1-11、P2-7/P2-8/P2-21；路径归一化已修 |
| `ImportService.swift` | P1-12、P2-7；正文 href 归一化已修 |
| `CoverExtractor.swift` | P0-4、P1-6、P2-15/P2-22 |
| `ReadingTimeSync.swift` | P1-8、P2-12（ISO 解析）、P0-3（写协同） |
| `ShelfCollectionStore.swift` | P1-7、P0-3（写协同） |
| `UpdateChecker.swift` | P2-16 |
| `UpdateLogic.swift` | P2-24 |
| `LibraryStore.swift` | P0-2(前缀)、P1-10、P2-1/P2-2/P2-10/P2-13 |
| `ServerSettings.swift` | P2-9、P2-17、P2-25 |
| `Book.swift` | P1-12；日期/进度 NaN 清洗已修 |

（`ReaderFontCatalog`、`ReaderFontLibrary`、`BookPaginator` 按任务约定未展开；`ReaderView` 仅作为调用方引用，阅读器本身由父代理审计。）

---

# 修复优先级建议

1. 先修 P0-1（跨端墓碑）与 P0-2（空记录覆盖进度）——这两条会直接造成用户可感知的数据丢失/删除复活，且改动集中在 iOS `BookRecordSyncer` 与 Android `BookRecord`，可先用单元测试锁住（`RecordSyncCoreTests` 追加 `testEmptyPendingDoesNotResetRemoteProgress`）。
2. 并行修 P0-3（远端原子写）——所有 SMB JSON 写路径统一 `writeAtomically`，这一步也为 P1-2/P1-8 的可靠性打底。
3. P0-4（ZIP 上限）是安全问题，独立改动、加 fixture 测试即可，不依赖同步逻辑。
4. P1-1/P1-2/P1-3/P1-4 集中在记录写入语义，建议一次重构 `BookRecordSyncer` 的“可信底稿”概念，避免逐条打补丁。
5. P1-5/P1-6/P1-7/P1-8 属于多设备一致性，建议在同一测试轮次里补两端对应测试（Android 侧也需同步修墓碑、收藏夹合并）。 

