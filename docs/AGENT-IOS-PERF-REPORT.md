# iOS 主界面（首页）卡顿修复报告

- 日期：2026-12-10
- 范围：只改首页、`LibraryStore` 与封面/缓存相关代码；未改 `ReaderSyncCoordinator` / `ReadingTimeSync` / `SidecarStore`（同步代理）与 `Features/Reader`（阅读器代理）；未改 Android；未 git commit。
- 环境：iPhone 17 Pro 模拟器（`338E8B41-4BDC-413F-AD40-1103763BDC6E`，iOS 26.3.1），Debug 构建；模拟器内书库 293 本（279 服务器 / 14 本机），`home.json` 274 条，`Documents/Covers` 198 张（约 38MB），单张最长边 1400px。

## 一、结论（根因）

1. **首页派生被重复计算十次，且每次都是全库扫描 + 每条记录新建 ISO8601 解析器**
   - `HomeView.body` 通过 `sections` 计算属性读了 **10 次** `library.homeSections`（空态判断、每个分区、每个货架各读一次）。
   - `LibraryStore.homeSections` → `HomeShelfSections.from` 对 274 条 `home.json` 记录、每条的两个时间字段各 `new ISO8601DateFormatter()`（约 500+ 次分配/次）→ `HomeShelfSections.from` 单次 **约 62ms**；启动阶段 body 被求值 18 次 = **1127.9ms** 主线程；滚动 8 秒期间又算 36 次 = **2243.7ms**。
   - `finishedStateDate` 每本书都 `UserDefaults.dictionary(forKey:)` 读整份完成状态字典（潜在 O(n²)），`applyHomeIndex` 对每条记录 `books.firstIndex(where:)` 全库扫 + 每条新建 formatter。

2. **`HomeIndex.merged`（SidecarStore）是 850–1400ms 的同步重计算，却在主线程被调用**
   - `reloadHomeIndex`（启动/切服务器）、`publishLocalHomeIndexChange`（翻页/标记已读/刷新书架）、`syncHomeIndex` 都在主线程直接调用 `HomeIndex.merged`。
   - xctrace 实测单次 **842–1376ms**，直接造成 1.5s 级主线程 hang（启动时连续多次调用叠加到 2.1s watchdog 阻塞）。

3. **封面在主线程同步解码整张 1400px JPEG，缓存满 64 张整体清空**
   - `CoverImageCache.image(for:)` 每次 `body` 对每个可见封面先 `FileManager.fileExists`，再 `UIImage(contentsOfFile:)` 主线程解码（单张 10–30ms）；缓存到 64 张就 `removeAll()`，滚动时反复读盘/反复解码。
   - `BookCover` 还把 1400px 原图交给 112pt 的 tile 做 GPU 缩放，内存与解码都浪费。

### 测量证据（修复前）

- `xcrun xctrace record --template 'Time Profiler'`（25s，启动即滚屏）：`potential-hangs` 表 **6 个 ≥250ms 主线程 hang**：697.5ms、1.54s、583ms、994ms、562.8ms、1.48s（合计约 6.05s）。
- 应用内探针（`BOOKSELF_PERF_PROBE=1`，见文末说明）：
  - 启动阶段 `HomeShelfSections.from`：`calls=18 total=1127.9ms avg=62.66ms`
  - 直接测量 sections：`min=61.9 median=62.5 max=64.0ms`
  - 连续纵向滚动 8s：`frames=225 fps=28.1 maxFrameGap=33.2ms hitches>50ms=0`（内容仅 424pt，但期间仍重算 36 次 = 2243.7ms）
  - 主线程 watchdog：**最长阻塞 2182.1ms**

## 二、修改内容（文件:行段）

### 1. `Bookself/Features/Home/HomeView.swift`
- **27–92**：`body` 只在进入 `VStack` 时取一次 `library.homeSections` 快照，新增 `shelfSections(_:)` 承载四个分区；不再在 body / 分区 / 货架里重复读取计算属性。删除原 `sections` 计算属性。
- **152–160**：`coverShelf(_ books:)` 改为接收分区数组；货架 tile 传 `maxPixel: 384`（112pt @3x = 336px，仍为像素级清晰）。
- **259–264**：`HomeShelfTile` 增加 `maxPixel` 参数并传给 `BookCover`。
- **216–222**：继续阅读卡片封面 `maxPixel: 192`（37×56pt @3x = 111×168px）。
- **570–852**：`#if DEBUG` 性能探针（环境变量 `BOOKSELF_PERF_PROBE=1` 才启用，Release 编译剔除；见「已知限制」）。

### 2. `Bookself/Models/LibraryStore.swift`
- **12–37**：新增 `HomeTimestampParser`——共享一个 `ISO8601DateFormatter` + 1024 条解析缓存（NSLock 保护）。替代 `HomeShelfSections.from` 里每条记录新建 formatter 的旧 `isoDate`。
- **71–176**：`HomeShelfSections.from` 改用 `HomeTimestampParser`；保留原有分区判据/排序语义不变。
- **213–226**：`books` / `homeIndex` 加 `willSet` revision（外部赋值、下标改写都能让缓存失效）。
- **381–416**：`homeSections` 结果缓存（key = booksRevision、homeIndexRevision、服务器 identity、finishedRevision）；SwiftUI 一次 body 的 N 次读取只付一次整库派生。
- **543–565**：完成状态时间戳改为内存字典 `finishedStateStore`（一次读取，写入时同步更新并 bump `finishedRevision`），不再每本书读一遍 `UserDefaults`。
- **715–780**：`syncHomeIndex` 的两次 `HomeIndex.merged` 移到后台串行队列（`await mergedHomeIndex(...)`），离线镜像 JSON 解码也移到后台。
- **820–870**：`applyHomeIndex` 先按 `remotePath` 建一次书库索引（原为每条记录 `firstIndex` 全库扫，274×279 ≈ 7.6 万次字符串比较），时间解析走缓存。
- **895–935**：`reloadHomeIndexAsync`——启动 / 切换服务器的离线镜像 + 快照合并在后台完成后再回主线程 `apply/publish`；`applyOfflineHomeIndex` 改用它。
- **973–1015**：`publishLocalHomeIndexChange` 改 async：
  - base 为空 → 直接发布 snapshot（`merged(nil, snapshot)` 只是排序/截断，首页自己会排序，等价）；
  - base 的每条 `relativePath` 都被 snapshot 覆盖 → 直接发布 snapshot（快路径，实测 1385ms → 11.3ms）；
  - 否则才进后台队列合并。
  - 注意：不能用 `bookKey` 判等，Android 写入的 bookKey 与 iOS 当前算法长度不同（见待办）。
- **1121–1230**：`ensureCovers` 保持原有补齐逻辑；`ensureServerCovers` 改为**每抠到 6 张封面才整库 encode + 写盘一次**（原来每张都 `save()`，一次 2–5ms，滚动中连续小卡顿）。封面名仍通过 `@Published` 即时生效。
- **1252–1303**：后台合并基础设施：`homeMergeQueue`（串行、userInitiated）、共享 UTC `homeStampFormatter`、`decodeHomeIndexFile`、`mergedHomeIndex(offlineURL:snapshot:)` / `mergedHomeIndex(_:_:)`。
- **1306–1312**：DEBUG 打点 `perfLog`。

### 3. `Bookself/DesignSystem/BooksTheme.swift`（封面/缓存文件）
- **63–229**：`CoverImageCache` 重写：
  - `ObservableObject` + `@Published revision`，`BookCover` 观察它，缩略图落位后只重绘可见 tile；
  - `thumbnail(for:maxPixel:)` 只查内存（O(1)），命中不读盘；
  - `prefetch(coverName:maxPixel:)` 在 `Task.detached` 用 **ImageIO `CGImageSourceCreateThumbnailAtIndex`** 后台解码成所需像素的缩略图（`kCGImageSourceShouldCacheImmediately`），主线程不再解整张 JPEG；
  - `hasCoverFile` 首次 stat 后缓存存在性，避免每次 body 读盘；`invalidate` 清存在性 + 内存图；
  - 64MB 成本上限 LRU（不再「满 64 张整体清空」），收到内存警告清空。
- **233–271**：`BookCover` 增加 `maxPixel`（默认 1400，与封面文件上限一致，详情/书库大图不降清晰度；首页显式传 384/192），body 用缓存缩略图 + `.task(id:)` 触发 prefetch。

### 4. `Bookself/Services/CoverExtractor.swift`
- **93–99**：`saveCover` 写盘成功后 `CoverImageCache.shared.invalidate(name)`，覆盖旧封面时不会继续显示内存里的旧图。

未改：`RemoteCoverExtractor.swift`、`BookCache.swift`、`LocalRecordStore.swift`（经测量与首页卡顿无直接关系）；同步服务与阅读器文件一行未动。

## 三、前后对比（同一模拟器 / 同一份 293 本书库 / Debug）

| 指标 | 修复前 | 修复后 |
|---|---|---|
| xctrace `potential-hangs`（25s，启动+滚屏） | **6 个 ≥250ms**，最长 **1.54s**，合计 6.05s | **0 个 ≥250ms** |
| 启动阶段 sections 计算 | 18 次 / **1127.9ms**（avg 62.66ms） | 3 次 / **35.1–41.2ms**（avg 11.7–13.7ms，含首次 22ms 解析缓存填充） |
| 单次 sections（缓存命中） | 61.9–64.0ms | **0ms**（缓存命中）；换书/换记录时才重算，重算约 7ms |
| 纵向滚动 8s | **28.1 fps**，watchdog 最长阻塞 **2182.1ms** | **59.5–59.7 fps**，maxFrameGap **33.3ms**，hitches>50ms **0**，stalls>100ms **0** |
| 主页三/四排封面货架同时横向滚动 8s（压力） | 未测（旧实现主线程逐张解码） | **58.4 fps**，maxFrameGap **50ms**，1 次 >50ms，**0 次 >100ms** |
| 主线程 watchdog 最长阻塞（运行期，含启动后） | **2182.1ms** | **48.0ms**（普通滚动）/ **74.4ms**（四排货架同时横滚压力） |
| 服务器封面批量保存 | 每张一次整库 encode+写盘 | 每 6 张一次 |

判定：**首页进入与滚动不再出现 >100ms 主线程阻塞**；xctrace 在 25s 启动+交互窗口内无 ≥250ms hang；封面清晰度未降（首页 384px ≥ 336px 物理像素，详情/书库仍用 1400px 原图）。

## 四、验证命令（均已实际执行）

```bash
# 1) 要求的 Debug 构建
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentPerf \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' build
# → ** BUILD SUCCEEDED **

# 2) 相关单测（首页分区 / 首页记录同步 / 合并收敛 / 记录同步 / 封面）
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /Users/leo/Desktop/Bookself/DerivedDataAgentPerf \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' \
  -only-testing:BookselfTests/HomeShelfSectionsTests \
  -only-testing:BookselfTests/HomeIndexSyncTests \
  -only-testing:BookselfTests/RecordSyncCoreTests \
  -only-testing:BookselfTests/MergeConvergenceTests \
  -only-testing:BookselfTests/CoverExtractorTests test
# → ** TEST SUCCEEDED **

# 3) Release 编译（确认 #if DEBUG 探针不会带进 Release）
xcodebuild -project Bookself.xcodeproj -scheme Bookself \
  -derivedDataPath /tmp/DDReleasePerf \
  -destination 'id=338E8B41-4BDC-413F-AD40-1103763BDC6E' -configuration Release build
# → ** BUILD SUCCEEDED **

# 4) 修复后 hang 采样（普通启动，不设探针环境变量）
xcrun xctrace record --template 'Time Profiler' --device 338E8B41-4BDC-413F-AD40-1103763BDC6E \
  --launch com.leo.bookself --time-limit 25s --output /tmp/perf-final.trace
xcrun xctrace export --input /tmp/perf-final.trace \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="potential-hangs"]'
# → potential-hangs 0 行
```

修复前 baseline 同样命令得到 6 行 hang（见上表）。

## 五、已知限制与待办（按代理边界未动手）

以下都在同步服务 / `SidecarStore` / 阅读器范围，**本代理未改**，按约定给出精确改法：

1. **`SidecarStore.HomeIndex.date/stamp` 每次调用新建 `ISO8601DateFormatter`**，`merged` 的 `combine`/排序比较器里反复解析 → 单次 `merged` 842–1376ms。精确改法：把 formatter 提为 `private static let`（UTC、`.withInternetDateTime`），并给 `HomeIndexEntry` 增加「预解析 Date」侧表（bookKey → (lastOpenedDate, updatedAtDate)），`combine`/`isNewerPosition`/`isNewerState`/排序只用 Date；预期降到 <50ms。当前 LibraryStore 已把这些调用全部挪到后台串行队列，主线程不再被阻塞。
2. **`SidecarStore.bookKey` 与 Android 口径不一致**：iOS 取 `SHA256(relativePath)` 的 **前 12 个 hex 字符**（48 bit），而 Android `home.json` 里的 bookKey 是 **前 12 字节 = 24 hex 字符**（本机实测 274 条全部前缀相同、长度不同）。`HomeIndex.merged` 按 bookKey 去重因此跨端失效，条目可能被放大近一倍（也是 merged 慢的放大因素）。精确改法：iOS 改为 `digest.prefix(12)` 字节再 hex（24 字符），并对已有 `Records/Home/*.json` / 每书 sidecar 做一次 re-key 迁移；或在 `merged` 里增加 `relativePath` 次级去重。属同步代理，未动。
3. `syncHomeIndex` 里两次 `merged` 仍在后台串行队列各约 0.85–0.93s，启动后台 CPU 约 1.7s；修好第 1 条后自然消失。当前不影响主线程。
4. `ensureCovers`/`ensureLocalCovers` 启动时仍有 293 + 279 次 `fileExists` 主线程 stat（实测 ~10ms + ~5ms），低于 100ms 阈值；如要再压可整段挪后台。
5. `LibraryStore.save()` 整库 JSON encode 12–13ms/次；服务器封面已改每 6 张落盘，仍可加 debounce（例如 1s 合并写）。
6. `BookCover` 首次出现会先显示生成封面约 1 帧、后台缩略图解好后切真图（异步加载的占位，不是质量降级）；详情/书库默认 `maxPixel: 1400` 与封面文件一致。
7. 保留了一个 **DEBUG-only 性能探针**（`HomeView.swift` 570–852、`LibraryStore` 中 `#if DEBUG` 打点）：仅在 `BOOKSELF_PERF_PROBE=1` 启动时工作（watchdog + 纵向/横向程序化滚动 + sections 计数），Release 编译完全剔除、日常 Debug 启动不产生额外工作。用于后续回归复测；如产品不允许任何调试代码，可整块删除，不影响本次优化逻辑。
