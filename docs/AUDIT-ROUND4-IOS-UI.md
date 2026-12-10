# Bookself iOS — 第四轮审计（Features 屏幕层 + Reader）

- 审计时间：2026-12-10（CST），仓库 `/Users/leo/Desktop/Bookself`（工作区未提交内容即基线，未做任何 git 变更）
- 范围：`Bookself/Features/**`（含 `Features/Reader/**`）+ `Bookself/App/**`；`Services/**`、`Models/**`、`DesignSystem/**`、`BookselfTests/**`、`project.yml` 按白名单只读引用，未改动
- 方法：逐文件读码 + 交叉核对 `LibraryStore` / `BookCache` / `BookFileLocator` / `ShelfCollection` / `ServerSettingsStore` / `ReaderSyncCoordinator` 的公开契约；另外编译并运行了仓库自带的**独立阅读器逻辑回归**（`ReaderLogicVerify`，不依赖模拟器）
- 分级：**P0** 数据丢失/串库/崩溃/契约不一致；**P1** 功能静默失效或难以察觉的错误行为；**P2** 健壮性/性能/细节
- **诚实声明：本轮改动未经测试（未跑 `xcodebuild test`）、未经装机/模拟器点按验证。** 唯一证据是下面的编译与独立逻辑回归结果；所有 SwiftUI 布局/手势行为仍属"读码推断"

## 验证结果

| 项目 | 命令 | 结果 |
| --- | --- | --- |
| 编译 | `xcodebuild build -project Bookself.xcodeproj -scheme Bookself -destination 'generic/platform=iOS Simulator' -derivedDataPath …/dd-ui2 -quiet` | **exit 0 / BUILD SUCCEEDED**（10:56 CST，产物 `Bookself.app/Bookself` 已刷新）。首次尝试时 `Services/ImportService.swift:163` 报错（另一代理正在改），未触碰，等待后重跑通过 |
| 阅读器纯逻辑 | `swiftc -O Features/Reader/ReaderPageLogic.swift Features/Reader/ReaderLocator.swift ReaderLogicVerify/main.swift && ./runner` | **ALL PASS（149 checks）** |

独立逻辑回归覆盖了本轮被怀疑的阅读器坐标类问题：`ReaderPageLayout.Box.violations` 在 iPhone 竖屏 / iPhone SE / iPad 横屏双页 / edge-to-edge（`contentOriginInWindow < 1`）四种版心下均为空 —— 即页眉带不压正文、正文不越页脚带、页码不压进度条、进度拖动命中区（30pt）不侵入正文也不盖按钮。这是"证据级"结论；但它验证的是**纯几何模型**，不是 SwiftUI 里实际套用的结果。

---

## 结论摘要

- **P0：0 条**。屏幕层本轮未发现新增的数据丢失/串库/崩溃路径。上一轮 P0（收藏夹写入竞态）已在 `LibraryView.enqueueCollectionWork`（`LibraryView.swift:538-544`）串行化，读码确认修法落地且 token 双校验仍在；数据层的 P0 类风险（SMB 非原子写、墓碑跨端）不在本轮白名单。
- **P1：5 条**（3 条已修，2 条未修）。
- **P2：14 条**（3 条已修，11 条未修，其中 3 条因白名单/风险不修）。
- 一句话：屏幕层的主要问题是**"看起来能用但其实是死入口/状态残留"**那一类，不是数据正确性；阅读器本体（分页、恢复落页、进度落盘时机、页码/进度条/命中区）经逻辑回归验证是健康的，剩下的偏差都是"差一页"级别。

### 五个疑点的结论（详见文末"疑点逐条裁决"）

| # | 疑点 | 裁决 |
| --- | --- | --- |
| 1 | `LibraryCacheChange` 会不会在滚动/多 cell 时变 O(n²) 重查？重启后会不会误判"已下载"？ | **不是 O(n²)，也不会误判**。通知只有 3 个发布点，滚动不发通知；每屏 cell 各 +1 一次 revision → 成本 O(在屏 cell 数)。真正 O(n²) 在列表模式（P2-2，已修）。见 §疑点1 |
| 2 | `@AppStorage` 初值与 `LibraryStore.sortOrder` 双写会不会排序不一致/首帧闪？ | **会首帧闪（已修）**；与远端刷新**不会**不一致（刷新不碰 sortOrder）。见 §疑点2 |
| 3 | 阅读器页码/进度条/回翻命中区/双页书签/笔记图标/工具栏坐标系 | 坐标与命中区**已被 149 项逻辑断言覆盖**；双页 `pageIndex` 奇数未归一 → 页脚范围/进度条/书签页码可差一页（P2-5，未修）；笔记笔形图标会盖住首字（P2-12，设计如此）。见 §疑点3 |
| 4 | 空态/错态文案与可操作入口 | 三处死入口（书库失败空态、首页失败空态、收藏夹载入失败）**已补重试/重读按钮**；其余（未配置、书被移除）本就有入口。见 §疑点4 |
| 5 | 剩余 UI P2 里挑真 bug | 真 bug = P2-2 O(n²)、P2-3 装饰 ellipsis、P2-1 无障碍（部分已修）；P2-7/P2-13 在白名单外；P2-4/P2-8/P2-9/P2-10 与 P1-4/P1-5 改法确定但超出"最多 5 条"。见 §疑点5 |

---

# P0（0 条）

无新增。唯一接近 P0 的是环境性风险：`Features/Library/LibraryView.swift:104-118` 的 `collectionStore` 仍是**每次求值新建** `ShelfCollectionStore` + `SMBClient`，靠 `enqueueCollectionWork` 串行链兜住正确性。它不再会互相覆盖（读写已串行），但仍存在"每次操作新建 SMB 客户端"的浪费；把 store 缓存到 `@State`（按身份替换）是后续优化，非 bug。

---

# P1（5 条）

### P1-1 冷启动首帧按「最近阅读」排序，再跳回用户上次选的排序 —— **已修**

- **文件:行**：`Features/Library/LibraryView.swift:56`（`@AppStorage("bookself.library.sortOrder")`）、`:153-157`（`restoreSortOrderIfNeeded`）、`:230-234`（只在 `.onAppear` 回读）；根因 `Models/LibraryStore.swift:176`（`@Published var sortOrder = .recentlyRead`）
- **用户后果**：上次选了「书名」排序的用户，冷启动第一次进书库时，网格先按「最近阅读」排好再整体重排一次（几百本书时是一屏明显跳动），「排序方式」选择器也先显示「最近阅读」再跳成「书名」。看起来像设置没保存住。
- **根因**：`LibraryStore` 的内存默认值与 UserDefaults 里的偏好只在 `onAppear`（首帧之后）汇合。
- **修法（已实施）**：
  1. `LibraryView.swift:28-42` 新增 `enum LibrarySortPreference`（唯一 key + `stored()`），`@AppStorage` 改用 `LibrarySortPreference.storageKey`，避免两处写死字符串漂移；
  2. `App/BookselfApp.swift:11-20` 在 `init()` 里先建 `LibraryStore` 并把存下的排序方式写进去，再交给 `@StateObject`，使首帧就是用正确顺序；
  3. `restoreSortOrderIfNeeded()` 保留（幂等；Preview 之类不经 App init 的场景仍靠它）。
- **修复风险**：低。只在启动时多读一次 UserDefaults；`sortOrder` 是 `@Published`，写入发生在观察开始之前。已编译通过。

### P1-2 服务器书库载入失败的空态没有任何可操作入口 —— **已修**

- **文件:行**：`Features/Library/LibraryView.swift:175-190`（空态分支）、`:905-947`（`LibraryEmptyShelf`）；`Features/Home/HomeView.swift:161-169`（`emptyShelf`）、`:509-556`（`HomeEmptyShelf`）
- **用户后果**：服务器休眠/断网时，书库只有一段「无法载入服务器书库 + 到「设置」检查…」；首页只有「无法载入服务器书库」。用户改好网络/设置回来后，**没有任何"现在重试"的按钮**：书库得去点右上「+」菜单里的第二项，首页则完全无处可点（必须切到书库）。
- **修法（已实施）**：两个空态结构体都加可选 `onRetry`，失败分支渲染 44pt 高的「重新载入」按钮，闭包调 `library.refreshRemoteLibrary()`；文案同步改为「…然后重试」。
- **修复风险**：低。失败分支只在 `.failed` 时出现；`refreshRemoteLibrary` 自带在途去重（`isRefreshing/pendingRefresh`）。

### P1-3 收藏夹载入失败后无法就地恢复，只能退出书库再进来 —— **已修**

- **文件:行**：`Features/Library/LibraryView.swift:1010-1021`（`LibraryCollectionsSheet` 的错误行，结构体在 `:951`）；载入入口 `:464-488`
- **用户后果**：进书库时一次 SMB 抖动，藏书表就只剩一行「收藏夹载入失败：…」，所有收藏夹消失；用户没有任何"重读"动作，只能关掉 App 或来回切书库来源让 `reloadCollections` 再跑一次。
- **修法（已实施）**：`LibraryCollectionsSheet` 增加 `onReload`，错误行下挂「重新读取」按钮（调父视图 `reloadCollections()`）。
- **修复风险**：低。重读走原有的 token 校验，晚到结果会被丢弃。

### P1-4 设置页「测试连接」结果跨服务器残留，指向上一台的地址 —— **未修**

- **文件:行**：`Features/Settings/SettingsView.swift:164-168`（`statusText` 展示）、`:176-186`（`activeProfileBinding` 切换服务器）
- **用户后果**：在服务器 A 上「测试连接」成功后，用「当前服务器」选择器切到 B，那行「已连接 smb://A…」仍留在 B 的「服务器」一节下方。用户会以为 B 已验证通过（或反过来：A 的失败原因被当成了 B 的问题）。同理 `readingTimeStatus`（`:303-305`）也不随服务器切换清空。
- **修法**：`activeProfileBinding` 的 `set` 里（或 `Form` 上加 `.onChange(of: store.activeProfileID) { statusText = nil; statusIsError = false; readingTimeStatus = nil }`）。顺带把 `folderMessage` 一并清掉，避免"已选择图书文件夹：<旧目录>"留在新服务器下。
- **修复风险**：低（3 行）。未修原因：超出本轮"最多 5 条"额度，且与已修条目相比用户损失更小。

### P1-5 选择图书文件夹仍是「先落盘、后验证」：失败后书库变空、状态仍是旧目录 —— **未修**

- **文件:行**：`Features/Settings/SettingsView.swift:408-425`（`selectFolder`）
- **用户后果**：在浏览页点「选择此文件夹」后 `store.settings.folderPath` 立即被写入并持久化，随后才 `ensureContainer` + `refreshRemoteLibrary`（数秒）。这段窗口（以及刷新失败时）当前来源的书全部不可见（新目录下没有书），而「图书文件夹」一节仍显示旧目录的「已载入 N 本图书」；`folderMessage` 先显示「已选择…」成功态再被错误态替换，用户分不清到底成没成功。
- **修法**：先在草稿上 `client.list(picked)` 验证可读（或至少先置 `remoteState = .loading`），验证通过再写 `folderPath` 并刷新；失败时给出「改回上一个目录」动作而不是静默保留新路径。
- **修复风险**：中。会改变"离线也能先选目录"的语义，需要产品判断。

---

# P2（14 条）

### P2-1 纯图标按钮缺无障碍标签；逐书 `⋯` 命中区小于 44pt —— **部分已修**

- **文件:行**：已修 —— `Features/Library/LibraryView.swift:355`（排序/显示）、`:363`（藏书）、`:399`（导入+刷新）；`Features/Detail/BookDetailView.swift:197-227`（返回、标记已读完，`circleButton(_:label:tint:action:)`）；`Features/Reader/ReaderView.swift:2202-2222`（关闭、链接回跳、书签，书签标签随状态在「添加/移除本页书签」之间切换）。
- **未修部分**：`LibraryView.swift:745-754`（网格逐书 `⋯` 24×20）、`:845-854`（列表 `⋯` 28×32）仍小于 HIG 44pt；`BookDetailView` 的「已读完」勾、阅读器底部 `⋯` 与 `readerGlassCircle` 回跳钮的可点区域与视觉一致（44pt）但列表逐书菜单仍是 24×20。用户后果：手指点 `⋯` 容易落到整行 `NavigationLink` 上，直接进详情页。
- **修法**：视觉图标保持尺寸，外包 `.frame(minWidth: 44, minHeight: 44)` + `.contentShape(Rectangle())`；注意网格单元高度只有约 20pt，需要 `contentShape` 外扩而非实际增高，避免行高变化。
- **修复风险**：低（仅命中区）。

### P2-2 列表模式每行重算整库（O(n²)）—— **已修**

- **文件:行**：`Features/Library/LibraryView.swift:615-630`（`bookList`），原 `:626` 在 `ForEach` 闭包里取 `visibleBooks.last`；`visibleBooks` 见 `:130-139`（filter + 收藏夹 filter + `library.sorted`）
- **用户后果**：列表模式下每个可见行都要重新过滤+排序整份书库；几百本书时切到列表/刷新明显卡顿（收藏夹筛选还会叠加数组 `contains` 的 O(n*m)）。
- **修法（已实施）**：`let books = visibleBooks / let lastID = books.last?.id` 只算一次，`ForEach` 与分隔线判断都用局部常量。
- **修复风险**：低（纯局部重排，行为不变）。

### P2-3 首页「继续阅读」卡片右上角的 `ellipsis` 是装饰，点它反而进详情 —— **已修**

- **文件:行**：`Features/Home/HomeView.swift:203-241`（`HomeContinueCard`，原 `:231-235`）
- **用户后果**：卡片上画着 Apple Books 的「更多」图标，但它只是 `Image`：点它触发整张卡的 `NavigationLink`，看起来能开菜单实际不能；用户会反复试。
- **修法（已实施）**：删除该图标，并把为它预留的 `.padding(.trailing, 18)` 收回为 4。若要保留 affordance，正确做法是把 `Menu` 放到 `NavigationLink` **外层**的 `ZStack` 里（内层会被 link 吞掉点击），风险更高，本轮不做。
- **修复风险**：低（纯视觉）。

### P2-4 收藏夹筛选用 `bookKeys.contains`（数组），每次 body 求值 O(n*m) —— **未修**

- **文件:行**：`Features/Library/LibraryView.swift:130-139`；`Services/ShelfCollectionStore.swift:6`（`var bookKeys: [String]`）
- **用户后果**：`visibleBooks` 是 computed，body 里被求值 2–3 次；某个收藏夹有 2000 个成员、书库 500 本时，每次求值 ≈ 100 万次字符串比较，滚动/切筛选卡顿。
- **修法**：`visibleBooks` 里 `let keys = Set(selectedCollection.bookKeys)` 再 filter；或把 `ShelfCollection.bookKeys` 改为 `Set<String>`（后者在 Services，超出白名单）。
- **修复风险**：低（视图内一行）。

### P2-5 双页下 `pageIndex` 未归一化到偶数：页脚范围、进度条、书签页码可差一页 —— **未修**

- **文件:行**：`Features/Reader/ReaderView.swift:2097-2107`（`spreadBody` 自己按 `safeIndex - safeIndex % 2` 归一，但 `pageIndex` 不变）、`:1426-1468`（`repaginate` 的 `newIndex` 未归一）、`:2347-2356`（页脚按左页范围）、`:2399-2401`（`progressFraction = (pageIndex+1)/count`）、`:1773-1791`（`toggleBookmark` 记 `pageIndex+1`）
- **用户后果**：单页模式读到第 148 页（index 147）后横屏，双页显示 147–148，页脚写「147–148 / 340」，进度条却是 148/340；此时加书签记的是「第 148 页」并挂在右页，而 `isCurrentPageBookmarked` 用 `pageIndex` 判定 —— 同一跨页里"当前页"到底是哪一页，三处口径不一致（相差一页）。不是数据损坏（记录里存的是 locator，跨排版能纠正），但导出/对照页码时会看到"记录里的页码比页脚范围大 1"。
- **修法**：进入双页排版时把 `pageIndex` 归一到偶数（在 `repaginate` 的 `adoptRestoredPage` 之后按其 `spread` 参数处理），并让 `progressFraction` 与 `footerPageLabelText` 共用同一「跨页首个可见页」口径。
- **修复风险**：中。改的是"当前页"的定义，会影响进度落盘与恢复，必须在模拟器上验证单/双页来回切换。

### P2-6 藏书表「新建收藏夹」用的是 sheet 关闭后的旧状态 —— **未修（观察项）**

- **文件:行**：`Features/Library/LibraryView.swift:1001-1010`
- **现象**：创建时先 `dismiss()` 再 `onCreate(name)`，父视图的 `createCollection` 会 `collectionsToken += 1` 并重置。行为本身正确（新建不自动切筛选），但 `dismiss()` 与写操作的顺序意味着"收藏夹表已关闭、写入仍在后台串行链里排队"，若写失败，用户已在书库页看不到错误（错误走 `importNotice` alert，会弹）。属可接受设计，仅记录。

### P2-7 服务器书的作者统一显示为「家庭服务器」—— **未修（白名单外）**

- **文件:行**：数据源 `Models/LibraryStore.swift:352`（新建远端书 `author: "家庭服务器"`）；渲染处 `LibraryView.swift:815`、`HomeView.swift:219/259`、`SearchView.swift:260`、`BookDetailView.swift:94`
- **用户后果**：所有服务器书的作者行都是「家庭服务器」，看起来像元数据错乱（UI 的 `author.isEmpty ? "未知作者"` 分支永远走不到）。
- **修法**：远端新书 `author: ""`（Models 范围，需另一代理执行），UI 无需改。

### P2-8 端口输入非法时静默保存成 445 —— **未修**

- **文件:行**：`Features/Settings/SettingsView.swift:587`（`settings.port = Int(portText) ?? 445`）、`:760-761`（保存按钮只校验名称非空）
- **用户后果**：把端口清空/填到字母/填 `445 5` 后保存，实际存成 445；用户以为填的是自己的值，之后连接失败会归咎于服务器。
- **修法**：`draft` 里保留 `portText` 原值，保存按钮 `disabled(!portTextIsValid)`，非法时在端口行显示红字。
- **修复风险**：低。

### P2-9 目录浏览没有常驻「回到共享根目录」入口 —— **未修**

- **文件:行**：`Features/Settings/FolderBrowserView.swift:32-53`（正常列表只有「上一级」与子目录）、`:116-119`（回根入口只在错误分支）
- **用户后果**：进到 `/a/b/c/books` 想换到另一个顶层目录，只能连点多次「上一级」；反而是断网报错时才有快捷回根。
- **修法**：Section 顶部常驻一行 `NavigationLink("共享根目录", value: FolderRoute.root)`，`route.isRoot` 时隐藏（`navigationDestination` 已在设置页与编辑 sheet 各注册一次）。
- **修复风险**：低。

### P2-10 应用图标切换会重复调用 `setAlternateIconName`，且 pending 可能残留 —— **未修**

- **文件:行**：`Features/Settings/AppIconPicker.swift:41-47`（`synchronizeAfterForeground` 在 `currentID != target` 时直接 return，不清 `pendingID`）、`:49-75`（`verify` 未落地时再次 `apply` → 再次 `setAlternateIconName`）
- **用户后果**：系统 2 秒内没反映新图标时会重复发起切换（2/13/25 秒三次），可能连续弹系统「已更换图标」提示；若切后台时轮询被挂起，`pendingID` 不清 → 六个图标全部禁用，直到下一次成功轮询。
- **修法**：`apply` 只在第一次调用 `setAlternateIconName`，后续 `verify` 仅轮询；`synchronizeAfterForeground` 在 `currentID != target` 时也清 `pendingID` 并给「未确认更换成功」的提示。
- **修复风险**：低-中（要区分"系统还在处理"与"失败"，靠时间窗判断）。

### P2-11 「最近搜索」与结果列表的 O(n²) 已不存在，但 `results.last` 仍逐行取 —— **观察项**

- **文件:行**：`Features/Search/SearchView.swift:276`
- `results.last` 是数组尾部取值的 O(1)，**不是** O(n²)（上一轮审计的写法在这里不成立）。保留记录以免后续误改。

### P2-12 笔记笔形图标画在首字上，盖住一个字 —— **未修（需重算命中区）**

- **文件:行**：`Features/Reader/ReaderPageLogic.swift:289-299`（`notePenIconRect` 以字形框中心为中心）、`Features/Reader/SelectableReaderText.swift:217-268`（锚点）、`:1028-1061`（`draw` 层绘制 + `:1022-1024` 命中）
- **用户后果**：带笔记的那一行，首字被一个 18pt 的实心圆（白色笔形）整块盖住，读不到那个字。
- **说明**：绘制层设计本身是正确的（不插字符、不改 locator，测试断言 before/after 偏移一致）；遮挡是"画在正文上"的直接后果。
- **修法**：把图标移到首字的**左侧行首余量**（`glyphRect.minX - side - 1`），或在行末留白处；同时把 `notePenAnchor(at:)` 的命中矩形跟着移动，并处理"行首没有余量"（缩进行/居中行）的回退。
- **修复风险**：中（改几何就会影响命中与视觉回归，必须有截图对比）。

### P2-13 封面在主线程同步读文件 —— **未修（白名单外）**

- **文件:行**：`DesignSystem/BooksTheme.swift:70-89`（`CoverImageCache.image` 的 `UIImage(contentsOfFile:)`，由 `BookCover.body` 直接调用）
- **用户后果**：首屏与快速滚动时每个新出现的封面都在主线程做一次磁盘读+解码。
- **修法**：未命中先返回占位，`Task.detached` 解码后回填并发一次轻量刷新；`DesignSystem/` 不在本轮白名单，留给父代理。

### P2-14 启动时在主线程同步注册字体 —— **未修（中风险）**

- **文件:行**：`App/BookselfApp.swift:12-33`（`init()` 里 `BundledFonts.registerAll()` + `ReaderFontLibrary.shared.registerInstalledFonts()`）
- **用户后果**：字体文件多时冷启动白屏变长；本轮在 `init()` 里多加了一次 `LibraryStore()` 的构造（仍在同一线程），影响可忽略但方向相同。
- **修法**：后台注册 + `ReaderFontLibrary.revisionKey` 递增触发重排；但必须保证首次打开阅读页前字体已就绪，属于中风险改动。

---

## 已修清单（5 条，全部为本轮新改）

| # | 条目 | 文件 | 性质 |
| --- | --- | --- | --- |
| 1 | 排序方式首帧回退（P1-1） | `Features/Library/LibraryView.swift:28-42,56` + `App/BookselfApp.swift:11-20` | 行为一致性 |
| 2 | 服务器失败空态无可操作入口（P1-2） | `Features/Library/LibraryView.swift:175-190,905-947` + `Features/Home/HomeView.swift:161-169,509-556` | 死入口 |
| 3 | 收藏夹载入失败无重读入口（P1-3） | `Features/Library/LibraryView.swift:301,951-965,1010-1021` | 死入口 |
| 4 | 列表模式 O(n²)（P2-2） | `Features/Library/LibraryView.swift:615-630` | 性能 |
| 5 | 首页卡片装饰 ellipsis（P2-3）+ 纯图标按钮无障碍标签（P2-1 主体） | `Features/Home/HomeView.swift:203-241`；`LibraryView.swift:355,363,399`；`Detail/BookDetailView.swift:197-227`；`Reader/ReaderView.swift:2202-2222` | 误导性 affordance / 无障碍 |

> 第 5 条把"删除装饰图标"和"补无障碍标签"合并登记，因为两者都是"纯图标元素对用户说了假话"的同一类；若按文件计数则是 4 个文件的小改动。总计改动文件 5 个：`LibraryView.swift`、`HomeView.swift`、`BookDetailView.swift`、`ReaderView.swift`、`BookselfApp.swift`。

未改的白名单外文件：`DesignSystem/BooksTheme.swift`、`Models/LibraryStore.swift`、`Services/*`。

---

# 疑点逐条裁决

## 疑点 1：`LibraryCacheChange` 的成本与脏检查

**结论：不是 O(n²)；进程重启不会误判「已下载」。**

- 发布点只有 3 处：`Features/Detail/BookDetailView.swift:445`（下载成功）、`Features/Settings/SettingsView.swift:349`（改缓存上限 + 淘汰后）、`:369`（清空缓存后）。滚动、翻页、刷新书库都**不**发通知。
- 接收端是每个在屏 cell 的 `CloudAvailabilityIcon`（`LibraryView.swift:674-701`）：`.onReceive` 只把本 cell 的 `cacheRevision += 1`，`.task(id: "\(book.id)-\(scenePhase)-\(cacheRevision)")` 重跑一次 `BookFileLocator.cachedFileURL(touch: false)` → `BookCache.cachedFile(forKey:fileExtension:touch:)`（`Services/BookCache.swift:152-164`：一次 `fileExists` + 一次 `fileSize`）。成本是 **O(在屏 cell 数)**（iPhone 2 列约 8–12 个、iPad 6 列约 18–24 个），不是 O(书数)，更不是 O(n²)。`touch: false` 也确保滚动不会把 LRU 刷热。
- 脏检查**不依赖 UserDefaults**：`needsDownload` 是 cell 的内存 `@State`，每次挂载/通知都重新探一次真实文件；缓存里没有任何"已下载"持久标志，所以重启后不会拿旧结论冒充事实（初值 `false` = 先不显示角标，探完再补上，属一帧延迟而非误判）。
- 已知窄缝（未修，非本轮毛病）：通知是**粗粒度广播**，不区分是哪本书，一次下载会让所有在屏 server 书都重探一遍。要精细就得让 `BookCache` 发布 revision（Services 层，白名单外）。另一个空窗：`BookDetailView.download` 失败时不发通知 —— 但失败路径本来就没写缓存，无状态可刷。

## 疑点 2：`sortOrder` 双写

**结论：会首帧闪（已修）；与远端刷新不会不一致。**

- `LibraryStore.sortOrder` 全仓库只有默认值 `:176` 与 `sorted()` 里的 `switch :354` 两处引用；`refreshRemoteLibrary` 完全不碰它 → **远端/服务器刷新不会改变界面排序**。
- 唯一写入口是 `LibraryView.sortOrderSelection` 的 `set`（同时写内存与 `@AppStorage`），所以不存在"两个 writer 打架"。
- 真正的缺陷是**读的时机**：内存默认值是「最近阅读」，`@AppStorage` 只在 `.onAppear`（首帧之后）回读 → 首帧按旧顺序排一次。这正是疑点里说的"首帧闪一下旧排序"，已按 P1-1 修掉（启动前预置 + key 收敛到 `LibrarySortPreference`）。
- 剩下的理论裂缝：若将来有别处（非 Picker）直接写 `library.sortOrder`，`@AppStorage` 不会跟着变。当前没有这样的调用点；真要防，加 `.onChange(of: library.sortOrder) { storedSortOrder = $0.rawValue }` 即可（本轮未加，避免无谓的写放大）。

## 疑点 3：阅读器

- **页码 / 进度条 / 回翻命中区 / 工具栏与正文坐标系**：单一真源是 `ReaderPageLayout.Box`（`ReaderPageLogic.swift:401-535`），`Box.violations` 把"页眉压正文、正文越页脚、页码压进度条、30pt 拖动层侵入正文/盖按钮、浮层压正文"全部表达成可断言的条件；`ReaderLogicVerify` 在 iPhone 竖屏 / SE / iPad 横屏双页 / edge-to-edge 四种版心下跑了 **149 项断言全过**（本轮实跑）。`footer`（`ReaderView.swift:2234-2296`）里进度条视觉、拖动命中层、页码、按钮带分别落在 `Box` 给的矩形上，命中区与视觉一致，没有"看得见点不着"。
- **回翻入口**：底部 `reactGlassCircle("arrow.uturn.backward")` 是 44pt（`ReaderFooterLayout.buttonSize`），只在不 `chromeVisible` 时仍显示（正常），语义是"回到这一批操作前的位置"。顶部 chrome 里另有一个同形按钮（`jumpBackStack`，语义是"回到链接跳转前"）——两者同图标不同目标，容易混；本轮只补了无障碍标签，没改图形。
- **双页书签落页**：`spreadBody` 渲染时归一化到偶数页（`:2100-2102`），但 `pageIndex` 本身不归一（`repaginate` 的 `newIndex` 也不归一，`:1426-1463`）→ 单页遗留的奇数页号会让页脚范围（左页口径）、进度条（`pageIndex+1`）、书签页码（`pageIndex+1`）三者相差一页。属 P2-5，未修（改"当前页"的定义，需要模拟器验证）。
- **笔记图标绘制层**：纯 `draw` 层（`SelectableBodyTextView.draw` → `drawNotePen`），不插字符、不改 attributed string，测试断言画笔前后 `localRange` 完全一致；风险是它**盖住首字**（P2-12，未修）。
- **会让人"看到的内容与记录对不上"的项**：本轮只找到 P2-5（差一页）。恢复落页那条链路（`restorePosition` 越界不夹到末页、`canWriteProgress` 只认用户翻页、`adoptRestoredPage` 不写记录）是稳的，149 项断言里有专门用例。

## 疑点 4：空态/错态

| 场景 | 现状 | 结论 |
| --- | --- | --- |
| 服务器不可达（书库） | 失败空态 + 原因 + 「重新载入」 | **已修**（原本只有文案） |
| 服务器不可达（首页） | 失败空态 + 原因 + 「重新载入」 | **已修**（原本只有文案） |
| 未配置服务器 | 书库「+」菜单里有说明行「先在「设置」里配置服务器…」，设置页有「填写服务器信息后可在共享里选择…」 | 有入口，OK |
| 服务器书库为空（真 0 本） | 「这里还没有图书」+ 指向 `⋯/藏书` 与 `+` 的文案 | **已修文案**（原来指向一个界面上不存在的「藏书」控件） |
| 载入中 | `LibraryLoadingShelf`「正在读取服务器书库…」；首页「正在载入服务器书库…」 | OK（上一轮已修） |
| 收藏夹载入失败 | 错误行 + 「重新读取」 | **已修** |
| 书被服务器移除 | 详情页打开/标记前 `guard` → alert「这本书已不在书库中 / 返回书库」；搜索里的旧结果点进去也走同一条 | OK |

## 疑点 5：P2 真 bug 取舍

- 真 bug（已修）：P2-2 O(n²)、P2-3 装饰 ellipsis、P2-1 无障碍（主体）。
- 真 bug（未修，改法确定但受 5 条额度限制）：P2-4 收藏夹 O(n*m)、P2-8 端口静默 445、P2-9 无回根入口、P2-10 图标 pending、P1-4 状态残留、P1-5 先落盘后验证。
- 白名单外：P2-7（Models 的作者占位）、P2-13（DesignSystem 的主线程封面）。
- 中风险不做：P2-5（双页页号归一）、P2-12（笔记图标位置）、P2-14（字体注册时序）。

---

## 给下一轮的优先级建议

1. P1-5 选目录先落盘后验证（用户会把书库"变空"，且状态自相矛盾）。
2. P2-5 双页 `pageIndex` 归一（唯一"记录与页面对不上"的残留）。
3. P1-4 + P2-8 + P2-9（三处都是 3–10 行的确定性修复，可一批做完）。
4. P2-10 图标 pending（会连续弹系统提示，且可能把六个图标全禁用）。
5. P2-4 收藏夹 `Set` 化（一行，收益随成员数线性增长）。