# AGENT-IOS-WS-D 修复报告（审计波 fix/ios-audit-d）

- 分支：`fix/ios-audit-d`，worktree `/Users/leo/Desktop/.bookself-wt/ios-audit-d`
- 基线：`713f386`（Bookself 1.1.3 build 7）
- 范围：`IOS-P0-01`、`IOS-P0-02`、`IOS-P1-02`、`IOS-P1-03`(ServerImportService 单点)、`IOS-P1-04`、`IOS-P1-05`(BookCache 侧)、`IOS-P1-09`、`IOS-P1-10`(ShelfCollectionStore 侧)、`IOS-P1-12`(LibraryStore 侧)
- 白名单外零改动：`SMBClient.swift` / `SidecarStore.swift` / `ReaderSyncCoordinator.swift` / `LocalRecordStore.swift` / `UpdateLogic.swift` / `Features/` / `BookselfTests/` / `project.pbxproj` 全部未动，未跑 `xcodegen`，未新建源文件。

| # | 提交 | 结论 |
|---|---|---|
| 1 | `fix(ios): IOS-P0-01 …` | 已修 |
| 2 | `fix(ios): IOS-P0-02 …` | 已修 |
| 3 | `fix(ios): IOS-P1-02 …` | 已修 |
| 4 | `fix(ios): IOS-P1-03 …` | 已修 |
| 5 | `fix(ios): IOS-P1-04 …` | 已修 |
| 6 | `fix(ios): IOS-P1-05 …` | 已修 |
| 7 | `fix(ios): IOS-P1-09 …` | 已修 |
| 8 | `fix(ios): IOS-P1-10 …` | 已修 |
| 9 | `fix(ios): IOS-P1-12 …` | 已修 |

---

## IOS-P0-01 大文件导入 / 下载整包读进内存

**改动**
- `Bookself/Services/RemoteLibrary.swift:86-174`：`extension SMBClient`，只用 internal 成员 `withManager(userInitiated:)` + AMSMB2 的流式 API：
  - `func streamDownload(remotePath: String, to localURL: URL, userInitiated: Bool? = nil) async throws`
  - `func streamUpload(localURL: URL, remotePath: String, userInitiated: Bool? = nil) async throws`
  - 两个方法都以 `AMSMB2.ReadProgressHandler`/`WriteProgressHandler` 分块搬运，内存占用与文件大小无关。
- `Bookself/Services/BookCache.swift:260-300`：`storeFromFile(_:key:fileExtension:) async throws -> URL`，staging 文件 `.incoming-<UUID>` + 同卷 rename 原子替换，不再 `Data(contentsOf:)` → `data.write(to:)`。
- `Bookself/Services/ServerImportService.swift:150-169, 194-247`：上传前只取 `resourceValues(forKeys: [.fileSizeKey])` 判空（`byteCount > 0`），把 `localURL`/`byteCount` 交给 `performUpload`；`performUpload` 走 `client.streamUpload(localURL:toPath:)`（`:215`），上传后按 `attributes.byteCount` 校验字节数，本地缓存副本走 `BookCache.storeFromFile`（`:247`）。

**变异证据**：无离线红。理由：需要活的 SMB 服务器 + AMSMB2 连接，`xcodebuild` 编译在回退前后都绿（编译不是本条的验收面）。**未做**，已在下方「未测项」登记。

**未测项**：真实 200 MB PDF 的上传/下载内存峰值未在真机测量（需要 NAS）。
**契约项（交主代理/WS-E）**：`SMBClient` 侧无需改动；若 WS-E 也想复用流式能力，直接用上面两个 `public`-可见的 extension 方法即可，签名不再变。

---

## IOS-P0-02 非正文块正则用了「分组」当「反向引用」

**改动**
- `Bookself/Services/ImportService.swift`：新增 `static func strippingNonContentBlocks(_ html: String) -> String`，对 `["script", "style", "head"]` 三段独立替换，正则 `#"(?is)<\#(tag)\b[^>]*>.*?</\#(tag)\s*>"#`；三处旧的合并正则（`<(script|style|head)…</(script|style|head)>`）全部改为调用它。

**变异证据（真实，新旧实现同源抽取）**
- 探针：`/Users/leo/.hermes/cache/scratch/wsd-probe/build_probe.py`。旧实现文本用 `git show 713f386:Bookself/Services/ImportService.swift` 抽取，新实现从 worktree 抽取，`swift` 直接跑。
- 回退即红（旧实现）：
```
FAIL  P0-02 title 文本不进正文  实际：<html> <title>围城</title><meta name="description" content="钱钟书"> </head><body><p>第一章 方鸿渐回国</p></body></html>
FAIL  P0-02 description 文本不进正文  实际：<html> <title>围城</title>…
RED: 7 项失败
```
- 改回（现实现）：`PASS P0-02 title/description/style/script/正文保留 … ALL GREEN`（EXIT_NEW=0）

**未测项**：无。
**契约项（WS-E 加测试，我不改测试文件）**：
```swift
func testNonContentBlocksStripsHeadEvenWhenScriptClosesEarly() throws {
    let html = """
    <html><head><script>var a=1;</script><title>围城</title>\
    <meta name="description" content="钱钟书"><style>p{color:red}</style></head>\
    <body><p>第一章 方鸿渐回国</p></body></html>
    """
    let stripped = ImportService.strippingNonContentBlocks(html)
    XCTAssertFalse(stripped.contains("围城"))          // 旧合并正则会把书名漏进正文
    XCTAssertFalse(stripped.contains("钱钟书"))
    XCTAssertFalse(stripped.contains("color:red"))
    XCTAssertFalse(stripped.contains("var a=1"))
    XCTAssertTrue(stripped.contains("方鸿渐回国"))
}
```

---

## IOS-P1-02 文本解码 Latin-1 兜底 + 只按扩展名判格式

**改动**
- `Bookself/Services/ImportService.swift`：新增 `private static let gb18030Encoding`（`CFStringEncodings.GB_18030_2000`）与 `static func decodeText(_ data: Data) -> String?`，顺序 `UTF-8 → GB18030 → Latin-1`；5 处 `String(data:encoding:.utf8) ?? …isoLatin1` 全部改走 `decodeText`。
- `Bookself/Services/ImportService.swift`：新增 `headerBytes(at:count:)` + `resolvedFormat(fileName:header:)`，导入先看魔数（`%PDF-` / EPUB zip），扩展名只做兜底与存储名（`fileName(originalName:matching:)`）。

**变异证据（真实）**：同一探针。
- 回退即红（旧实现）：
```
FAIL  P1-02 GB18030 中文解码正确  实际："µÚÒ»ÕÂ"
FAIL  P1-02 无扩展名 PDF 按魔数识别  实际：nil
FAIL  P1-02 误命名 .epub 的 PDF 按魔数纠正  实际：Optional(epub)
```
- 现实现：`PASS P1-02 GB18030 中文解码正确 / UTF-8 不受影响 / 无扩展名 PDF / 误命名纠正 / 正常 EPUB 仍 epub`

**未测项**：真实老 EPUB（GBK 的 XHTML + 无 encoding 声明）未整本导入验证。
**契约项**：`ImportServiceTests` 新用例归 WS-E，建议：
```swift
func testDecodeTextFallsBackToGB18030BeforeLatin1() throws {
    let gbk = Data([0xB5, 0xDA, 0xD2, 0xBB, 0xD5, 0xC2])   // “第一章”
    XCTAssertEqual(ImportService.decodeText(gbk), "第一章")   // 旧实现返回 "µÚÒ»ÕÂ"
    XCTAssertEqual(ImportService.decodeText(Data("第一章".utf8)), "第一章")
}
func testResolvedFormatUsesMagicBytesFirst() throws {
    let pdf = Data("%PDF-1.7\n".utf8)
    XCTAssertEqual(ImportService.resolvedFormat(fileName: "下载的文件", header: pdf)?.rawValue, "pdf")
    XCTAssertEqual(ImportService.resolvedFormat(fileName: "围城.epub", header: pdf)?.rawValue, "pdf")
    XCTAssertEqual(ImportService.resolvedFormat(fileName: "围城.epub",
                                                 header: Data("PK\u{03}\u{04}".utf8))?.rawValue, "epub")
}
```

---

## IOS-P1-03 导入上传被「饱和恢复」闸挡住（ServerImportService.swift:164 单点）

**改动**：`Bookself/Services/ServerImportService.swift:164` 建 client 时显式 `userInitiatedByDefault: true`——导入是用户盯着进度条的操作，不应排在被动同步的恢复冷却后面。

**变异证据**：无离线红（需要 SMBClient 的恢复闸状态，属 WS-E 文件内部状态）。
**未测项**：饱和/恢复期导入是否真的立即放行，需真机 + NAS 复现。
**契约项**：`SMBClient.init(settings:password:userInitiatedByDefault:)` 签名已存在，未动。

---

## IOS-P1-04 导入上传不继承本机进度 + `page` 语义

**改动**：`Bookself/Services/ServerImportService.swift:106-124`：`initialRecord(..., progress: Double = 0, page: Int = 0)` 增加本机进度入参（默认 0 保持兼容），注释写明 `page` 是 **1-based**、`0` = 未知/没读过；`:258-266` 上传路径传 `min(max(book.progress,0),1)` 与 `book.currentPage > 0 ? book.currentPage : 1`，避免另一端从第一页开始。

**变异证据**：无离线红（`initialRecord` 依赖 `Book`/`SidecarStore.deviceName`，且上传链路要 NAS）。现有 `ServerImportShelfTests`（12 例）在修复后全绿，未覆盖「上传侧是否传了本机进度」。
**未测项**：跨端「导入后进度不被清零」端到端未验证。
**契约项**：`initialRecord` 新参数带默认值，WS-E 现有调用点无需改；建议 WS-E 补一条断言「传入 progress 0.42 时记录里不是 0」。

---

## IOS-P1-05 BookCache.serverIdentity 与同步侧口径不一致

**改动**：`Bookself/Services/BookCache.swift`：`serverIdentity(host:port:share:folderPath:)` 归一化对齐 `ReaderSyncCoordinator.identity(for:)`（host 小写、`port == 0 → 445`、folder 走 `SMBClient.normalizedPath`，输出 `smb://host:port/share/folder`）；保留 `legacyServerIdentity(...)` 旧口径做一次性 rename 迁移（`migrateLegacyCacheFile`），并新增 `persistedIdentities()` / `scopedKey(_:identity:)` / `fileURL(forKey:identity:fileExtension:)`。`cachedFile` 顺带清理 0 字节残骸。

**变异证据（真实）**：同一探针。
```
旧实现：FAIL P1-05 大小写/端口默认值/尾斜杠归一化后同一身份  a=smb://NAS.local:0/Books/阅读 b=smb://nas.local:445/Books/阅读
现实现：PASS 同上 + PASS 身份串与 ReaderSyncCoordinator 口径一致（smb://nas.local:445/Books/阅读）
```
**未测项**：旧缓存迁移（rename）未在真机验证。
**契约项**：`SettingsView` 的 `setLimit` 联动归 WS-E，本条未动。

---

## IOS-P1-09 Keychain 先删后加

**改动**：`Bookself/Models/ServerSettings.swift:346-370`：`KeychainStore.set(_:for:)` 改为 `SecItemUpdate` 优先，仅 `errSecItemNotFound` 才 `SecItemAdd`；失败只打日志不再先删旧密码。

**变异证据**：无离线红。`SecItemAdd` 失败（设备未解锁 / Keychain 不可用）在单机 CLI 里无法可靠构造，强行构造等于测我自己写的 mock。
**未测项**：真机锁屏状态下改密码不丢旧密码，未验证。
**契约项**：无。

---

## IOS-P1-10 收藏夹写入闸门

**改动**：`Bookself/Services/ShelfCollectionStore.swift`
- `gateKey` 从「只按 `filePath`」改为完整服务器身份 `smb://host:port/share/folder/.bookself/collections-v1.json`（`ShelfCollectionStore.swift:160-189`），本机书库仍用 `local:<defaultsKey>`；两台 NAS 同名目录不再互相串行。
- `load()`：主文件缺 `.bak` 时回退读 `.bak`；主文件损坏时用 `.bak` 恢复并写回（`ShelfCollectionStore.swift:196-225`，`backupCollections()`）。
- `ShelfCollectionWriteGate`：`TailBox` 引用包装 + 完成后 `if tails[key] === box { tails[key] = nil }`，字典不再只增不减（`:118-146`）。

**变异证据**：无离线红（需要 SMB 服务器制造损坏/缺失文件）。陈旧 Task 泄漏可用 `ShelfCollectionWriteGate` 计数断言，但需要新增测试（归 WS-E）。
**未测项**：`.bak` 恢复路径、闸门字典不增长，均未跑。
**契约项**：建议 WS-E 用本地 defaults 分支（`client == nil`）加：写 N 次后 `gateKey` 对应的 tail 应为空；`.bak` 恢复只能对 SMB 分支生效，可用假 client 断言。

---

## IOS-P1-12 大书库冷启动同步解码

**改动**：`Bookself/Models/LibraryStore.swift`
- `asyncLoadThreshold = 512 * 1024`（`:396`）、`@Published private(set) var isLoadingLibrary`（`:398`）。
- `load()`（`:2276-2330`）：≤ 阈值仍同步解码（首帧有书、行为不变）；超过阈值 `Task.detached(priority: .userInitiated)` 内做 `Data(contentsOf:)` + 解码（`readPayload`，`nonisolated`），回主线程 `applyLoad` 落副作用。
- `save()`（`:2360-2368`）：加载窗口内拒绝落盘，避免用空 `books` 覆盖真实 `library.json`。
- `decodeBooks(from:)` 标 `nonisolated`（纯函数）。

**变异证据**：无离线红（`LibraryStore` 与 SwiftUI/App 生命周期绑定，冷启动耗时需 Instruments/真机测量）。
**未测项**：>512 KB 书库的首帧时长与占位表现未测；`isLoadingLibrary` 目前无人消费（`Features/` 归 WS-E）。
**契约项**：**WS-E 需要在书库界面消费 `isLoadingLibrary`**，否则大书库冷启动会先闪一下空书架——这是本轮唯一的界面联动缺口。

---

## 验证记录（真实输出）

- 编译：`xcodebuild -project Bookself.xcodeproj -scheme Bookself -destination 'generic/platform=iOS Simulator' -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-ios-ws-d build-for-testing CODE_SIGNING_ALLOWED=NO` → `EXIT=0`、`** TEST BUILD SUCCEEDED **`，白名单 7 个文件零新增 warning。
- 定向测试（模拟器 `iPhone 17` / `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`，未触碰另两台）：
```
-only-testing:BookselfTests/ServerImportShelfTests -only-testing:BookselfTests/ShelfCollectionTests
Executed 12 tests, with 0 failures (0 unexpected) in 0.025 (0.033) seconds
Executed 16 tests, with 0 failures (0 unexpected) in 0.404 (0.422) seconds
** TEST SUCCEEDED **
```
- 写盘隔离：跑前备份宿主容器 `Documents/library.json`（sha `82669e66aba2ae…0ab8`，282 本）；跑后新容器同 sha、`books=282`，已核对一致（`xcodebuild test` 会替换 App 数据容器 UUID，属模拟器自身行为，内容未变）。
- 变异探针：`swift probe_new.swift` → `ALL GREEN`（EXIT 0）；`swift probe_old.swift` → `RED: 7 项失败`（EXIT 1）。
