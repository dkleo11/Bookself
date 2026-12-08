# Bookself 导入与阅读记录归属（设计定稿）

> 目标：把「书从哪来」变成第一等公民，记录写到哪里跟来源绑定；来源标签对用户不可见，只用于内部区分同名书。
> 现状前提：Local import 入口在本版被当作死按钮删掉了；服务器书与样书混在一个书架；`refreshRemoteLibrary` 会用服务器列表整体替换书架（会清掉本机书）；Reader 正文恒为示例文本；记录目前「本机 UserDefaults + 服务器 sidecar」各写一半。

## 1. 来源模型（用户不可见）

```swift
enum BookOrigin: String, Codable { case local, server }
var origin: BookOrigin? = nil              // 老数据为 nil，向后兼容
var originResolved: BookOrigin { origin ?? (remotePath == nil ? .local : .server) }
```

- **不渲染**：界面上任何地方都不显示「本机/服务器」徽标或文字。分组筛选（见 §4）只是列表组织方式，不是条目标签。
- 同名书：允许并存。区分靠 **id** 与 **origin**，不靠标题。id 生成规则保证不同来源、不同文件永远不同 id：
  - local：`UUID(bytes: SHA256("local|" + 文件名 + "|" + 字节数).prefix(16))` → 同一文件重复导入 = 同 id（更新原条目，不新增）；
  - server：`UUID(bytes: SHA256(relativePath).prefix(16))`（沿用现有 `stableRemoteID`）。
- 同名书的所有派生数据（书签/高亮/笔记/阅读进度）都以 `book.id` 为键，天然隔离。

## 2. 记录归属（核心）

抽象一个后端，Reader 只认「这本书该写哪里」：

```swift
protocol RecordBackend {
    func load(key: String) async throws -> BookRecord?
    func save(_ record: BookRecord) async throws
    func delete(key: String) async throws
}
```

| 来源 | 后端 | 位置 | 说明 |
|------|------|------|------|
| local（文件 App 导入） | `LocalRecordStore` | `Documents/Records/<bookID>.json` | 纯本机；断网可读可写；不碰 SMB |
| server（服务器文件夹里的书） | `ServerRecordStore`（包 `SidecarStore`） | `<图书文件夹>/.bookself/records/<bookKey>.json` | 现有口径不变；多设备共享 |
| server + 已「下载到本机」 | 仍是 `ServerRecordStore` | 同上 | 文件在本地只是离线副本，**记录仍然写服务器**（用户明确要求） |

- `RecordRouter.backend(for: book)` 依据 `originResolved` + `settings.isConfigured` + `remotePath` 选后端；server 但未配置服务器时退回 local 并提示「服务器未配置，进度暂存本机」。
- 迁移：local 书第一次打开时，若本地记录文件不存在，用现有 UserDefaults（`bookself.reader.page.<id>`、`bookself.bookmarks.<id>`）种子化一次，之后以文件为准。
- 副作用：本机书的记录终于可以被「文件」App/备份看到（`Documents/Records/*.json`），服务器书仍然是跨设备权威。

## 3. 导入

### 3.1 从「文件」导入（始终可用，未配置服务器时的主要入口）
- 入口：书库页工具栏 `Menu`（`plus` 图标）→「从「文件」导入」→ `.fileImporter([UTType.epub, UTType.pdf], allowsMultipleSelection: true)`。
- 处理：复制进 `Documents/Books/<id 前 12 位>-<原名>`（避免重名覆盖）；解析元数据（EPUB：OPF `title/creator`；PDF：`PDFDocument` 的 title/author；都失败用文件名）；`origin = .local`、`remotePath = nil`、`fileName` 记复制后的名字；立刻用 `CoverStore.makeCover(for:)` 提封面。
- 失败/损坏/重复：系统 alert；重复=同 id → 更新条目而不是新增。

### 3.2 从服务器「导入到本机」（下载离线副本）
- 语义：服务器书本来就是书架成员（`refreshRemoteLibrary` 列出），「导入」= 下载到 `BookCache` 便于离线/快速打开；**来源仍是 server**，记录写服务器。
- 入口：详情页（server 书且未缓存）显示「下载到本机」；下载中进度/禁用；成功后按钮变「阅读」，封面用缓存文件补提（`CoverStore.makeCover(fromFileAt:bookID:format:)`）。
- 未配置服务器时，书库页那条入口置灰并给出「先在设置里配置服务器」的说明。

## 4. 书架分组
- `LibraryView` 的筛选从「全部/图书/PDF/藏书」扩展为 **全部 / 本机 / 服务器 / PDF**（或把本机/服务器放进现有「藏书」sheet，保持工具栏简洁——二选一，优先就地分段控件）。
- **`refreshRemoteLibrary` 改为合并而非替换**：保留所有 `originResolved == .local` 的条目，只替换 server 来源；服务器暂时为空也不会清掉本机书（配合已有 `lastRemoteFolderPath` 保护）。

## 5. 真实正文（否则导入没有意义）
- Reader 的 `pages` 目前恒为示例文本。改为：能定位到书文件就解析真实内容——
  - 文件定位：local → `Documents/Books/<fileName>`；server → `BookCache` 命中则用之，否则先提示下载（不静默回退示例文本）。
  - EPUB：复用 internal `ZipReader`（`Services/CoverExtractor.swift`，只读，不要改它）→ OPF spine 顺序 → 每章 XHTML 去标签转纯文本 → `pages = [每章]`；页码显示为「第 N / M 章」。
  - PDF：`PDFDocument.page(i).string` → `pages = [每页文本]`。
  - 解析失败 → 回退示例文本，并在页首明确标「示例内容」。
- 解析结果按 `book.id` 缓存在内存（同一本书只解析一次）；解析耗时放后台，进度页先显示「正在排版…」。
- 翻页动画/手势/菜单逻辑一行都不要改（`turnToken`、`settlePendingTurn`、1/6 点击区、slide/fade 都是已验收行为）。

## 6. 边界与验收
- 未配置服务器：可导入、可读、记录在 `Documents/Records/`；**全程不发 SMB 请求**（断网可读完）。
- 已配置：书架同时出现两组书；读服务器书写服务器记录；同名两书各自加书签互不串。
- 重复导入同一文件：条目数不变、阅读进度不丢。
- 服务器刷新（增/删/清空文件夹）：只影响 server 组，本机书原地不动。
- 服务器书未下载就点阅读：明确提示（不显示示例文本冒充）。
- 迁移：升级安装后，原有样书/本地书仍能打开，原有本机进度不丢。

## 7. 分工
本文件是子代理实现的唯一口径；数据层（Book/LibraryStore）、导入服务（新增）、记录后端（新增）、书库/详情/Reader 的接线由该子代理独占；封面（CoverExtractor/BookCover）与设置页外观已完成，只读引用。
