# Bookself iOS — Features 屏幕层只读 Bug 审计

- 审计时间：2026-12-09（CST）
- 仓库：`/Users/leo/Desktop/Bookself`，以工作区磁盘内容为准（约 4000 行未提交改动）
- 范围：Features 屏幕层 13 个文件，共 4022 行：`HomeView.swift`、`LibraryView.swift`、`SearchView.swift`、`BookDetailView.swift`、`SettingsView.swift`、`FolderBrowserView.swift`、`FolderRoute.swift`、`AppIconPicker.swift`、`AppIconModel.swift`、`UpdateSettingsSection.swift`、`RootView.swift`、`BookselfApp.swift`、`BooksTheme.swift`
- 排除（按要求）：`ReaderView.swift`、`SelectableReaderText.swift`、`ReaderCustomThemeView.swift`、`ReaderPageLogic.swift`、`ReaderLocator.swift`、`BookPaginator.swift`
- 方法：逐文件通读，并交叉核对 `LibraryStore` / `ServerSettingsStore` / `ShelfCollectionStore` / `SMBClient` / `RemoteLibrary` / `BookCache` / `ReaderSyncCoordinator` 的公开契约；只使用 read/grep，不构建、不启动模拟器、未修改任何源码。行号均为当前磁盘文件行号。
- 分级：**P0** 数据丢失/串库/崩溃/契约不一致；**P1** 功能静默失效或难以察觉的错误行为；**P2** 健壮性/性能/细节。

## 结论摘要

- **P0：1 条** —— 收藏夹的「读-改-写」在 UI 层没有串行化：连续加入/新建会以旧文件覆盖新文件，丢成员；并发整文件写同一远端 JSON 还可能写坏 `collections-v1.json`，之后整份收藏夹不可用。
- **P1：8 条** —— 非服务器字段变化被当成「换服务器」（清同步状态、重置收藏夹筛选）、删除当前服务器后不切源不刷新（Home/Search 继续显示已删服务器的书）、服务器书库视图里导入本机书成功却完全不可见、下载完成后「未下载」角标不消失、最近搜索只在键盘提交时记录、搜索防抖期间结果与输入不同步、加载中显示「这里还没有图书」、保存服务器编辑页可能清空已存密码。
- **P2：14 条** —— 无障碍标签与命中区、排序方式不持久化、列表模式 O(n²) 重算、主线程封面 IO/字体注册、目录页缺快捷回根、作者占位符泄漏、文案与实际不符、设置页状态残留、收藏夹无恢复入口、选目录先提交后验证等。
- 契约点核对：刷新归属（settings 快照 + 返回后核对）、保留本机书、失败不覆盖旧书、空目录空态、收藏夹按书库归属、来源切换持久化、「未读完」含在读书、目录父/子级、系统返回与边缘手势、设置页同一 NavigationStack、SMB 路径前导 `/` 规范化、未下载服务器书不冒充正文——**均已在代码中实现**，本次未发现反例。Reader 底栏（契约 6）位于被排除的 `ReaderView.swift`，未审计。

---

# P0（1 条）

### P0-1 收藏夹写入竞态：连续操作互相覆盖，可能写坏服务器上的收藏夹文件

- **文件:行**：
  - `Features/Library/LibraryView.swift:92-97`（`collectionStore` 每次求值都新建 `ShelfCollectionStore`，其内部又新建 `SMBClient`）
  - `Features/Library/LibraryView.swift:409-426`（`createCollection`：`load()` → `save()`）
  - `Features/Library/LibraryView.swift:430-446`（`toggleMembership`：`load()` → `save()`）
  - 根因在非审计文件 `Services/ShelfCollectionStore.swift:51-67`（`create`/`toggle` 都是整份读-改-写）
- **用户可见后果**：
  - 连续把多本书加入同一收藏夹（这是正常用法）时，后一次写入基于前一次写入之前的文件快照，前一次的成员被静默丢弃；菜单勾选与实际文件不一致。
  - 新建收藏夹与「加入收藏夹」交错时，新建会用旧列表覆盖，刚加入的成员消失。
  - 两个并发写同一个远端 `collections-v1.json`（`SMBClient.write` 是整文件截断重写，`Services/SMBClient.swift:321-339`）还可能留下截断/半写内容；之后 `load()` 解码抛错，藏书表显示「收藏夹载入失败：…」（`LibraryView.swift:849-854`），新建、加入、移出全部失败，且没有恢复入口。
- **根因**：UI 层每次操作都从 computed 属性新建 store 和 SMB 客户端，`load()` 与 `save()` 之间没有共享锁、actor 或串行队列。`collectionsToken`（`:54`）只用来丢弃「晚到的界面结果」，不排序写入；两次写的先后顺序完全由 SMB 往返延迟决定。
- **具体修法**：
  1. 以「书库身份（identity）」为 key 持有唯一的 `ShelfCollectionStore`（`@State` 缓存，切换来源时替换），所有 `create`/`toggle` 进入同一条串行 `Task` 链：前一个 `await` 完成后才开始下一个。
  2. 或把 `ShelfCollectionStore` 改成 actor / 内部串行队列，并在文件里加 revision 字段：写入前比对 revision，不匹配则重读重放本次变更，避免整份覆盖。
  3. 对损坏文件在藏书表错误行提供「重置收藏夹文件（需确认）」动作，就地恢复可用状态。
- **修复风险**：中。需要同时保留 identity + token 双校验，避免切换书库后旧队列的结果落到新书库；串行化会让「连点多本」的总耗时变长，但这是正确性的代价。

---

# P1（8 条）

### P1-1 修改「缓存上限」被当成换服务器：清空同步状态与收藏夹筛选

- **文件:行**：`Features/Library/LibraryView.swift:183-188`；触发源 `Features/Settings/SettingsView.swift:325-336`
- **用户可见后果**：用户正在书库里按某个收藏夹筛选，去设置把缓存上限从 300 MB 改成 1 GB，回到书库后筛选被静默清空（回到「全部」）。若此时恰有一个记录冲突提示（`sync.conflict`）或同步告警，`configurationChanged()` 会把它直接清掉（`Services/ReaderSyncCoordinator.swift:135-141`：`alert = nil; conflict = nil; chains = [:]; cachedTarget = nil`），这次冲突提示被丢弃（要等下次同步才可能重新出现）。
- **根因**：`ServerSettings` 的 `Equatable` 包含 `cacheLimitBytes`（`Models/ServerSettings.swift:9-23`），而 `LibraryView` 用 `.onChange(of: server.settings)` 把**任意字段**变化都当作「换了服务器/文件夹」，执行 `sync.configurationChanged()` 和 `reloadCollections(clear: true)`；后者会 `selectedCollectionID = nil`（`LibraryView.swift:386-390`）。
- **具体修法**：改成按来源身份比较：`let identity = ReaderSyncCoordinator.identity(for: server.settings)`，只在 identity 变化时才清理同步状态与收藏夹；缓存上限变化只走 `BookCache.setLimit/evict`。可在 `.onChange` 里保留上一次 identity（`@State`）做比较，或直接监听 identity 字符串。
- **修复风险**：低-中。用户名/密码变化不改变 identity，但连接必须重连；当前 `SMBClient.connect` 会按 ConnectionKey 自动重连，所以不清 `cachedTarget` 也不会读旧连接，但需要在密码变更路径上确认一次。

### P1-2 删除当前服务器后不切源、不刷新：Home/Search 继续显示已删服务器的书

- **文件:行**：`Features/Settings/SettingsView.swift:471-475`（删除动作）、`:516-520`（`activateCurrent()`）
- **用户可见后果**：在「管理服务器」里删除当前服务器后，App 的当前配置已切到下一台，但 `library.activeServerChanged()` 和 `refreshRemoteLibrary()` 都不会执行。于是：
  - Library 的来源地址变成新服务器，但 `library.remoteState` 仍是上一台的 `.loaded(n)`，设置页「图书文件夹」状态继续显示「已载入 n 本图书」；
  - Home 只观察 `LibraryStore`（`Features/Home/HomeView.swift:7-10`），设置变化不会让它重新求值，仍显示**已删服务器**的书架；点开时被 `belongsToOtherServer` 拦截，弹「记录的服务器配置已被删除」（`Features/Detail/BookDetailView.swift:336-343`），书看不了；
  - Search 同理，结果停留在旧服务器的书。
- **根因**：判断顺序错误。`store.deleteProfile(profile.id)` 内部已经把 `activeProfileID` 换成下一台（`Models/ServerSettings.swift:265-270`），之后 `profile.id == store.activeProfileID` 永远为 false。更深一层：`LibraryStore.accessibleBooks`（`Models/LibraryStore.swift:151-153`）读取 `ServerSettingsStore.shared.settings`，但 `LibraryStore` 不观察该对象，只有 `activeServerChanged()` 里的 `books = books` 才会发布变更。
- **具体修法**：删除前先取 `let wasActive = profile.id == store.activeProfileID`，删除后 `if wasActive { activateCurrent() }`；同时让 `LibraryStore` 订阅 `ServerSettingsStore.objectWillChange`（或在其中转发一次 `objectWillChange.send()`），保证任何设置入口都能触发 Home/Search 重新求值。
- **修复风险**：低。`deleteProfile` 在只剩一台时拒绝删除，删除后必有一台可激活；注意不要在删除时顺带清书（现有设计保留各服务器书架）。

### P1-3 服务器书库视图里导入本机文件：成功但完全不可见、无任何反馈

- **文件:行**：`Features/Library/LibraryView.swift:303-315`（导入菜单在两种来源下都可用）、`:356-377`（`importBooks`）、`:84`（`sourceBooks` 只取当前来源）
- **用户可见后果**：用户正在看服务器书架，点「从「文件」导入」选了一本 EPUB，菜单关闭、没有任何提示，网格里也不出现这本书（书被写进本机书库，但当前来源是服务器）。`importBooks` 只在有失败时才弹 alert（`:373` 的 `guard !failures.isEmpty else { return }`），全部成功时完全静默；用户会认为导入失败或书丢了，反复重试。
- **根因**：导入结果没有成功反馈，也没有把界面切到能看见新书的本机来源。
- **具体修法**：导入成功后显示一条就地提示「已导入 N 本到本机书库」并提供「查看本机书库」动作（设置 `showServer = false`）；或在服务器来源下隐藏导入入口，改为提示「请先切到本机书库再导入」。
- **修复风险**：低。自动切源可能打断用户正在浏览的服务器书架，建议用提示 + 可选切换而不是强制切。

### P1-4 下载/清除缓存后「尚未下载」角标不刷新

- **文件:行**：`Features/Library/LibraryView.swift:547-568`（`CloudAvailabilityIcon` 的 `@State needsDownload` 与 `.task(id:)`）、使用处 `:598`、`:698`
- **用户可见后果**：在详情页把服务器书「下载到本机」成功、返回书库后，封面角上的 `icloud`「尚未下载」图标仍在；反向地，在设置里「清除设备缓存」后，已缓存的书不会重新出现该角标。只有重启 App、切后台再回来（`scenePhase` 变化），或把该 cell 滚出屏幕再滚回来（LazyVGrid 重建）才会重查。
- **根因**：`needsDownload` 是 cell 的 @State 缓存，`.task(id: "\(book.id)-\(scenePhase)")` 只在书 id 或 scenePhase 变化时重跑；下载成功/缓存被清都不会改变这两个值，cell 重建也保留 @State。
- **具体修法**：让角标订阅一个全局的缓存版本号（例如 `BookCache` 发布 revision，或下载成功后 post 通知），`.task(id: revision)` 重查；或把探测改为不缓存的即时查询（仍保持 `touch: false`，避免滚动把缓存刷热）。
- **修复风险**：低。注意不要在滚动时每帧打 SMB；现有 `cachedFileURL(touch:false)` 是本地文件检查，代价可接受。

### P1-5 「最近搜索」只在键盘提交时记录，点结果不记录

- **文件:行**：`Features/Search/SearchView.swift:129-134`（唯一入口 `.onSubmit(commitSearch)`）、`:206-233`（点结果直接 `NavigationLink`）、`:235-245`（`commitSearch`）
- **用户可见后果**：用户输入关键词后直接点搜索结果（最常见的路径），该词不会进入「最近搜索」；只有按键盘上的「搜索」键才会记录。多数用户的「最近搜索」会长期为空或缺少刚搜过的词，功能看起来没生效。
- **根因**：`commitSearch()` 只挂在 TextField 的 `.onSubmit` 上，结果行的导航没有任何记录动作。
- **具体修法**：点结果时记录当前 `trimmed`（在结果行加 `.simultaneousGesture(TapGesture().onEnded { commitSearch() })`，或把结果行改成 Button 手动 push 并先记录）；如担心误记，可在结果被点开时记录（Apple Books 的行为）。
- **修复风险**：低。`commitSearch` 已按大小写/全半角去重并限制 6 条（`:238-244`）。

### P1-6 搜索防抖期间结果与输入不同步：先闪「没有找到」，再显示旧查询的结果

- **文件:行**：`Features/Search/SearchView.swift:17`（`results` 初始为空）、`:56-81`（150 ms 防抖任务）、`:95-104`（空态分支）
- **用户可见后果**：输入第一个字符后、防抖任务完成前，界面立刻显示「没有找到与「x」匹配的图书」；继续输入时又显示**上一次查询**的结果（结果与输入框里的词不一致），用户可能点进一本并不匹配的书。
- **根因**：空态判断用 `results.isEmpty`，而 `results` 与 `query`/`trimmed` 没有绑定；没有「正在搜索」状态，也没有记录结果对应的查询词。
- **具体修法**：增加 `@State private var resultsQuery = ""`：任务完成时同时写 `results` 和 `resultsQuery = trimmed`；body 里仅当 `resultsQuery == trimmed` 时才展示结果/「没有找到」，否则显示 `ProgressView` 或保持旧结果但降低不透明度；`scheduleSearch` 开始时把 `resultsQuery` 置空。
- **修复风险**：低。

### P1-7 服务器书库加载中显示「这里还没有图书」空态，没有加载指示

- **文件:行**：`Features/Library/LibraryView.swift:131-133`（`visibleBooks.isEmpty` 分支）、`:503-507`（`remoteFailureMessage` 只处理 `.failed`）、`:759-788`（`LibraryEmptyShelf`）
- **用户可见后果**：刚切到服务器来源、或首次进入还没刷完时，`sourceBooks` 为空且 `remoteState == .loading`，界面显示「这里还没有图书 / 从「藏书」中选择其他分组，或导入新的图书。」，没有任何加载提示。用户会以为服务器书库是空的（尤其在新服务器第一次连接、需要数秒时）。
- **根因**：空态只区分「失败/非失败」，缺 `loading` 分支；`remoteFailureMessage` 只在 `.failed` 时返回文案，`.loading` 返回 nil，被当成真空态。
- **具体修法**：在 `visibleBooks.isEmpty` 分支先判来源与状态：`showServer && library.remoteState == .loading` → `ProgressView` +「正在读取服务器书库…」；`.failed` → 错误空态 + 重试按钮；`.loaded(0)`/`.idle` → 真空态。首页 `HomeEmptyShelf`（`HomeView.swift:28-30`）同理。
- **修复风险**：低。

### P1-8 保存服务器编辑页会无条件回写密码：Keychain 读取失败时会清掉已存密码

- **文件:行**：`Features/Settings/SettingsView.swift:551`（`_password = State(initialValue: ServerSettingsStore.shared.password(for: profile))`）、`:689-712`（`save()` 里无条件 `store.setPassword(password, for: updated)`）
- **用户可见后果**：打开「管理服务器 → 某台服务器」时若 Keychain 读取失败或返回空（设备首次解锁前、条目缺失/迁移异常），密码框显示「未设置」；用户只为改名称或端口点「保存」时，`setPassword("")` 会执行 `SecItemDelete`（`Models/ServerSettings.swift:310-318`），把已保存的密码删掉。之后连接报登录失败，用户必须重新输入密码。重构前的设置页对同一场景有显式防护（只在 `newValue != store.password` 时写），当前实现丢失了该保护。
- **根因**：保存时无条件回写密码字段，没有「用户是否真的改过密码」的判定。
- **具体修法**：加 `@State private var passwordEdited = false`（在 SecureField 的 `.onChange` 里置 true，或用初值比较），只有 edited 时才 `setPassword`；读取失败（`_password` 为空但 store 里也读不到）时给出提示并禁用保存，避免把「读失败」当成「用户清空」。
- **修复风险**：低。

---

# P2（14 条）

### P2-1 无障碍：纯图标按钮缺标签，逐书菜单命中区小于 44pt

- **文件:行**：
  - `Features/Library/LibraryView.swift:276-297`（排序/显示 Menu、藏书 ellipsis 的 label 只有 `Image`，无 `accessibilityLabel`）、`:328-330`（导入 plus）
  - `Features/Library/LibraryView.swift:613-619`（网格逐书 ellipsis，24×20）、`:713-719`（列表逐书 ellipsis，28×32）
  - `Features/Detail/BookDetailView.swift:191-218`（自定义返回、「已读完」勾）
  - `Features/Search/SearchView.swift:135-144`（清除按钮）
- **用户可见后果**：VoiceOver 读不到「排序」「藏书」「导入」「返回」「标记已读完」等含义（只会读符号名或无语义）；逐书 `⋯` 命中区 24×20 / 28×32 小于 HIG 44pt，手指容易点不中或误触整行导航。
- **根因**：这些按钮直接以 `Image(systemName:)` 作为 label，没有补无障碍标签；逐书菜单用了小 `frame`。
- **具体修法**：逐个加 `.accessibilityLabel("…")`；把可点区域补到 44×44（`.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())`），视觉图标保持原尺寸。
- **修复风险**：低。

### P2-2 「排序方式」不持久化，列表/网格模式却持久化

- **文件:行**：`Features/Library/LibraryView.swift:281-285`（选择排序方式）；`Models/LibraryStore.swift:10`（`@Published var sortOrder = .recentlyRead`，全仓库无读写 UserDefaults）
- **用户可见后果**：用户选「书名排序」或「添加日期」，重启 App 后静默回到「最近阅读」；而同一菜单里的「网格/列表」用 `@AppStorage`（`LibraryView.swift:36`）能保留，两个相邻设置行为不一致。
- **根因**：`sortOrder` 只存在内存。
- **具体修法**：给 `sortOrder` 加 `@AppStorage("bookself.library.sortOrder")`（存 rawValue，init 时回读），或让 `LibraryStore` 在 didSet 里写 UserDefaults 并在 init 读回。
- **修复风险**：低。

### P2-3 列表模式每行都重算 `visibleBooks`（O(n²)）

- **文件:行**：`Features/Library/LibraryView.swift:511-529`（`bookList`），其中 `:522` 在 `ForEach` 闭包里访问 `visibleBooks.last?.id`；`visibleBooks` 本身见 `:108-117`（filter + 可选收藏夹 filter + `library.sorted`）
- **用户可见后果**：列表模式下每个行都要重新过滤、重排整份书库；几百本书时打开列表或刷新明显卡顿（收藏夹筛选时还叠加数组 `contains` 的 O(n*m)）。
- **根因**：`visibleBooks` 是 computed 属性，`visibleBooks.last` 在行闭包里被每行求值一次；`ForEach(visibleBooks)` 外层还有 `visibleBooks.isEmpty` 等重复求值。
- **具体修法**：在 `body` 里 `let books = visibleBooks` 只算一次（或抽成一个 `private func visibleBooksOnce()` 的局部常量），把 `lastID` 预先算好；`ForEach(books)` 里用 `book.id != lastID`。
- **修复风险**：低。

### P2-4 封面在主线程同步读文件

- **文件:行**：`DesignSystem/BooksTheme.swift:70-76`（`CoverImageCache.image` 里 `UIImage(contentsOfFile:)`）、`:89`（`BookCover.body` 直接调用）
- **用户可见后果**：首屏和快速滚动时，每个新出现的封面都在主线程做一次磁盘读取/解码；书多或封面文件大时有可感知的滚动卡顿。
- **根因**：缓存未命中时同步 IO，且 body 直接读取。
- **具体修法**：未命中时先返回 nil 让 `GeneratedCover` 占位，同时后台 `Task.detached` 解码并回填缓存、发一次轻量通知触发重绘；或启动时预热最近 N 张。
- **修复风险**：中。改变渲染时序要避免封面闪烁（可加淡入）。

### P2-5 启动时在主线程同步注册字体

- **文件:行**：`App/BookselfApp.swift:11-21`（`init()` 里 `BundledFonts.registerAll()` + `ReaderFontLibrary.shared.registerInstalledFonts()`）
- **用户可见后果**：随包字体 + 所有已导入字体在首帧前同步扫描/注册；字体文件多或设备较慢时，冷启动白屏时间变长。
- **根因**：字体注册放在 `App.init`，同步执行文件扫描与 CoreText 注册。
- **具体修法**：改为后台任务注册，完成后递增一个 revision（`ReaderFontLibrary.revisionKey` 已有），让字体设置页/阅读页在 revision 变化后刷新。
- **修复风险**：低-中。需要保证阅读器首次打开时字体已注册（可在打开前 `await` 注册任务）。

### P2-6 目录浏览除错误分支外没有「回到共享根目录」快捷入口

- **文件:行**：`Features/Settings/FolderBrowserView.swift:106-119`（「回到共享根目录」只在 `errorRow` 里）、`:30-53`（正常列表只有「上一级」和子文件夹）
- **用户可见后果**：进入深层目录（如 `/a/b/c/books`）后想换到另一个顶层目录，只能连点多次「上一级」；反而是断网报错时才有快捷回根，正常时没有。任务书要求目录浏览覆盖「父级、子级和快速切换」，当前缺「快速切换」。
- **根因**：根目录入口被放进错误分支。
- **具体修法**：在 Section 顶部常驻一行 `NavigationLink("共享根目录", value: FolderRoute.root)`（`route.isRoot` 时隐藏），与「上一级」同级。
- **修复风险**：低。

### P2-7 服务器书的作者统一显示为「家庭服务器」

- **文件:行**：渲染处 `Features/Library/LibraryView.swift:683`、`Features/Home/HomeView.swift:167`、`Features/Search/SearchView.swift:214`、`Features/Detail/BookDetailView.swift:91`；数据来源 `Models/LibraryStore.swift:352`（新建远端书时 `author: "家庭服务器"`）
- **用户可见后果**：所有服务器书（列表、首页卡片、搜索结果、详情页、生成封面上的作者行）都显示「家庭服务器」这个占位符，看起来像元数据错乱。
- **根因**：远端没有解析元数据时用了非空占位，界面因此不会走「未知作者」分支。
- **具体修法**：远端新书 `author: ""`，让现有 UI 回退到「未知作者」；后续可从 EPUB OPF 解析作者后再填。
- **修复风险**：低。

### P2-8 文案与实际行为不符（搜索来源、藏书入口名）

- **文件:行**：`Features/Search/SearchView.swift:171`（「搜索书名或作者，结果只来自本地书库。」）；`Features/Library/LibraryView.swift:779`（「从「藏书」中选择其他分组，或导入新的图书。」）
- **用户可见后果**：搜索实际使用 `library.accessibleBooks`（`SearchView.swift:67`，含当前 SMB 服务器的书），文案却说只来自本地；书库页上的入口是一个 `⋯` 圆形按钮，界面没有任何「藏书」字样，空态指引找不到对应控件。
- **根因**：多来源改造后文案未同步；「藏书」只是 sheet 标题。
- **具体修法**：改为「结果来自本机与当前服务器的书库」「点右上角 ⋯ 打开藏书」。
- **修复风险**：低。

### P2-9 首页「继续阅读」卡片右侧的 ellipsis 是装饰，不是菜单

- **文件:行**：`Features/Home/HomeView.swift:180-184`
- **用户可见后果**：卡片右上角画了一个 `ellipsis`（Apple Books 的「更多」入口），但它只是 `Image`，点它实际会触发整张卡的 `NavigationLink` 进入详情——看起来能开菜单，实际不能。
- **根因**：视觉元素直接画在卡片里，没有交互。
- **具体修法**：去掉该图标，或把它换成真正的 `Menu`（与书库逐书菜单一致的「标记已读完/收藏夹」），并阻止冒泡到 NavigationLink。
- **修复风险**：低。

### P2-10 设置页状态残留与无效控件

- **文件:行**：`Features/Settings/SettingsView.swift:157-161`（`statusText` 在切换服务器后不清空）、`:633-637`（「设为当前服务器」关掉无效）、`:559`（`settings.port = Int(portText) ?? 445` 静默回落）
- **用户可见后果**：
  - 「测试连接」成功后切到另一台服务器，旧的成功/失败文案仍留在服务器一节，指向上一台地址；
  - 编辑当前服务器时把「设为当前服务器」开关关掉再保存，什么也不会发生（没有「取消当前」语义），但开关看起来像能取消；
  - 端口输入非法（空/字母）时被悄悄保存成 445，用户以为填的是原值。
- **根因**：状态未随 profile 变化重置；开关只有「激活」没有「去激活」；端口解析用 `?? 445` 兜底。
- **具体修法**：切换 profile 时清空 `statusText`；开关关闭且该 profile 是当前项时提示「请直接切换到另一台服务器」并回弹；端口非法时显示红字并禁用保存。
- **修复风险**：低。

### P2-11 收藏夹加载失败没有恢复入口，且每次进入书库都重读远端

- **文件:行**：`Features/Library/LibraryView.swift:175-178`（`onAppear` 无条件 `reloadCollections()`）、`:849-854`（只显示错误文本）
- **用户可见后果**：每次进入书库、或从详情页返回，都会构造新 client 并读一次远端收藏夹文件（离线时必失败并显示「收藏夹载入失败」）；文件损坏时只能看到错误，无法重建，新建/加入也都会失败。
- **根因**：无节流、无恢复动作。
- **具体修法**：按 identity 记录上次成功加载时间，60 秒内不重复读；错误行增加「重置收藏夹文件（需确认）」并提供成功后的空列表。
- **修复风险**：中。重置是破坏性操作，需要二次确认与明确文案。

### P2-12 选择图书文件夹先持久化、后验证：失败时书库为空且状态仍是旧目录

- **文件:行**：`Features/Settings/SettingsView.swift:391-408`（`selectFolder`）
- **用户可见后果**：在浏览页点「选择此文件夹」后，`store.settings.folderPath` 立即被改写并持久化；随后才 `ensureContainer`（可能数秒）再 `refreshRemoteLibrary`。在这段窗口（以及刷新失败时）当前来源的书全部不可见（新目录 identity 下没有书），而「图书文件夹」状态仍显示旧目录的「已载入 N 本图书」；若刷新失败，用户要重新浏览回旧目录才能恢复。
- **根因**：提交顺序（先写设置、再验证/刷新），且没有把 `remoteState` 先置为 `.loading`/`.idle`。
- **具体修法**：先在草稿上 `ensureContainer`/列目录成功，再写 `folderPath` 并刷新；或写入后立刻 `remoteState = .loading` 并在失败时给出「改回上一个目录」动作。
- **修复风险**：低-中。需要保留「用户明确选了新目录」的语义，避免把失败静默回滚成旧目录。

### P2-13 应用图标切换失败会重复调用 `setAlternateIconName`，pending 状态可能残留

- **文件:行**：`Features/Settings/AppIconPicker.swift:41-47`（`synchronizeAfterForeground`）、`:49-75`（`apply`/`verify` 重复调用 `setAlternateIconName`）
- **用户可见后果**：系统未在 2 秒内反映新图标时，`verify` 会再次调用 `setAlternateIconName`（最多 3 次，间隔 2/13/25 秒），可能连续弹系统「已更换图标」提示；若 App 在此期间被挂起、轮询任务未恢复，`synchronizeAfterForeground()` 在 `currentID != target` 时直接返回（`:41-47`），`pendingID` 不清，所有图标保持禁用直到超时。
- **根因**：用「重新执行切换」代替「只轮询系统状态」；前台恢复只在成功时清 pending。
- **具体修法**：只轮询 `UIApplication.shared.alternateIconName`，不要重复调用 set；前台恢复时若 pending 已超过最后一轮检查时间，清除 pending 并提示「未确认更换成功」。
- **修复风险**：低。

### P2-14 冷启动先显示首页再跳回上次的 Tab

- **文件:行**：`App/RootView.swift:11-12`（`@AppStorage storedTab` + `@State selection = .home`）、`:30-32`（`onAppear` 才回填）
- **用户可见后果**：上次停在「设置/搜索」的用户，冷启动时通常会看到首页先闪一下再切过去（取决于首帧与 onAppear 的时序）。
- **根因**：`selection` 初始值写死 `.home`，持久值在 `onAppear` 才读取。
- **具体修法**：让 `selection` 直接绑定一个从 `storedTab` 解析初值的 `@State`（在 `init` 里用 `UserDefaults` 读一次），或把 TabView 的 selection 改成 `Binding<String>` 直接读写 `@AppStorage`。
- **修复风险**：低。

---

# 契约点逐项核对（本次通读未发现反例）

1. **刷新归属**：`LibraryStore.refreshRemoteLibrary()` 先快照 `settings`，列表返回后 `guard settingsStore.settings == settings` 再发布（`Models/LibraryStore.swift:296-380`）；失败分支不触碰 `books`，本机书与其它服务器组保留。当前来源成功返回空目录时 `remoteState = .loaded(0)`，书库走空态（`LibraryView.swift:131-133`）。
2. **刷新/切换目录保留数据**：`retainedBooks` 只剔除当前身份的书，`books` 落盘；切目录后旧书仍留在 `library.json`，切回可恢复。离线时 `ensureServerCovers`/`syncHomeIndex` 只更新本机镜像（`LibraryStore.swift:416-422`）。
3. **来源切换**：`@AppStorage("bookself.library.showServer")`（`LibraryView.swift:43`）+ 标题旁 Menu（`:245-267`）+ 位置说明行（`:125`，「本机」/`smb://host/share · folder`）。
4. **未读完包含在读书**：`LibraryShelfFilter.unfinished` 为 `!book.isFinished`（`LibraryView.swift:22`），正在读的书包含在内。
5. **收藏夹随书库**：服务器用 `<图书文件夹>/.bookself/collections-v1.json`，本机用 UserDefaults；store/folder 由当前来源派生（`LibraryView.swift:88-97`），切换时 token 清空界面（见 P0-1 的写入竞态）。
6. **搜索折叠**：`searchKey` 折叠大小写/音调/全半角 + `.toLatin` 拼音，并去掉所有空格（`SearchView.swift:42-54`），「zhongguo」「ＡＢＣ」可搜；最近搜索上限 6（`:243`）。
7. **目录浏览**：父级（`上一级` NavigationLink）、子级、系统返回按钮与左边缘手势（未隐藏 nav bar）、断网错误行 +「重新加载」（`FolderBrowserView.swift:66-77`、`:106-122`）；`FolderRoute.normalize` 与 `SMBClient.normalizedPath` 规则一致（`FolderRoute.swift:54-70`），未发现缺前导 `/` 的调用点。
8. **设置页同一 NavigationStack**：`NavigationStack(path: $folderNavigation)` + `.navigationDestination(for: FolderRoute.self)`，`浏览…` append 路由（`SettingsView.swift:46`、`:69-75`、`:193-201`）；服务器编辑 sheet 内另注册一次（`:659-669`）。
9. **不冒充正文**：`Book.samples` 仅用于 `#Preview` 与 `LibraryStore.preview`（`Models/Book.swift:73-92`）；详情页对未缓存服务器书只提示下载（`BookDetailView.swift:294-309`）。
10. **错误就地显示**：Settings 的 `folderMessage`/`remoteStatusText`/`statusText`、Library 的 `serverFailureBanner`、Folder 的 `errorRow`、Detail 的 alert，均无「点了没反应的死入口」。

**未覆盖**：契约 6（阅读器底栏回跳/进度条命中区/无障碍标签）位于被排除的 `Features/Reader/ReaderView.swift`，按要求未审计。

---

# P0 清单（0-8 条）

1. **P0-1 收藏夹写入竞态**：`Features/Library/LibraryView.swift:430-446`、`:409-426`、`:92-97` × `Services/ShelfCollectionStore.swift:51-67` —— 每次操作新建 store/client，`load→save` 无串行化；连续加入/新建互相覆盖丢成员，并发写同一远端 `collections-v1.json` 可能写坏文件，导致收藏夹整体不可用且无恢复入口。

**P0 合计：1 条。**
