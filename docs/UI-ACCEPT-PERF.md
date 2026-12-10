# iOS 主界面（首页）卡顿复测 · 当前工作树验收

- 日期：2026-12-10
- 范围：只验收，不改源码/测试，不 git commit。
- 代码状态：当前工作树（`HomeView.swift` 12:57、`LibraryStore.swift` 20:45、`BooksTheme.swift` 20:41 为最后修改；构建后确认 app 二进制比全部 `Bookself/**/*.swift` 都新）。
- 构建：`/tmp/DDPerfRecheck`，Debug，`** BUILD SUCCEEDED **`（2026-12-10 21:02:44），安装到主模拟器 `338E8B41-4BDC-413F-AD40-1103763BDC6E`（iPhone 17 Pro，iOS 26.3.1）。
- 数据：安装后复用原数据容器：293 本书（279 服务器 / 14 本机），`Records/Home` 274 条，`Covers` 201 张（与原性能报告同一份书库量级）。
- 未 boot/kill 任何模拟器；期间另有代理在同一模拟器上操作，部分记录被其终止（见「已知干扰」）。

## 一、方法

1. **xctrace 启动采样**（独立于应用内探针）：
   `xcrun xctrace record --template 'Time Profiler' --device 338E8B41… --launch com.leo.bookself --time-limit 25s --output /tmp/perf-recheck-launch2.trace`
   → 时长 25.69s，导出 `potential-hangs`（Hangs 阈值 ≥250ms）。
2. **xctrace 附着采样**：`--attach Bookself` 覆盖首页进入 + 滚动窗口（本次因外部代理终止应用只录到 3.4s，0 hang）。
3. **应用内 DEBUG 探针**（`BOOKSELF_PERF_PROBE=1`，Release 剔除）：
   - `HomeShelfSections.from` 调用计数与耗时（启动后 1.2s 汇总）；
   - `CADisplayLink` 驱动首页纵向 UIScrollView 连续滚动 8s，统计帧数、fps、最大帧间隔、>50ms/>100ms 次数；
   - 4 排横向货架同时横滚 8s；
   - 后台线程每 5ms 向主队列投递空任务，测「入队→执行」延迟 = 主线程阻塞时长（watchdog 最大阻塞）。
   该轮（pid 37220）完整跑完且应用在 38s 后仍存活，数字如下；另跑两轮得到一致量级（59.0fps / 82.9ms、58.8fps / 74.0ms）。

## 二、复测数字（当前工作树）

| 指标 | 原报告（修复前） | 当前工作树复测 |
|---|---|---|
| xctrace `potential-hangs`（25s 启动窗口） | 6 个 ≥250ms，最长 1.54s，合计约 6.05s | **0 个** |
| 启动阶段 `HomeShelfSections.from` | 18 次 / **1127.9ms**（avg 62.66ms） | **2 次 / 23.8ms**（avg 11.9ms） |
| 单次 sections（缓存命中） | 61.9–64.0ms | **0.0ms**（x10 min/median/max = 0/0/0ms） |
| 首页纵向滚动 8s | **28.1 fps** | **59.0 fps**（475 帧），maxFrameGap 63.2ms，hitches>50ms 1，**stalls>100ms 0** |
| 4 排横向货架同时横滚 8s | 未测 | **57.6 fps**（477 帧），maxFrameGap 66.7ms，hitches>50ms 1，**stalls>100ms 0** |
| 主线程 watchdog 最长阻塞 | **2182.1ms** | **82.9ms** |

滚动期 sections 仅重算 4 次 / 28.0ms（avg 7.0ms），未再出现每次 body 反复整库扫描。

## 三、结论

- **仍无 >100ms 主线程阻塞**：最长 82.9ms；8s 纵向滚动与 8s 四货架横滚均为 0 次 >100ms 帧间隔。
- **启动无 hang**：xctrace 25.69s 启动窗口 `potential-hangs` 0 行（≥250ms 阈值），与修复后报告一致，未因后续 Home/LibraryStore/BooksTheme 改动回归。
- 滚动帧率 57.6–59.0fps，达到模拟器 60fps 上限附近；与原修复后报告（59.5fps / 48ms）同量级，差异属测量噪声与并发干扰。

## 四、产物路径

- Trace：`/tmp/perf-recheck-launch2.trace`（25.69s，0 potential-hangs）；`/tmp/perf-recheck-scroll2.trace`（附着 3.4s，被外部终止，0 potential-hangs）
- 截图：`docs/screenshots/perf-recheck-home-scroll.png`（首页货架）、`docs/screenshots/perf-recheck-home-after.png`（滚动后「已读完/本机」）
- 探针原始日志（模拟器统一日志，进程 37220）：`[PERF] startup sections calls=2 total=23.8ms`、`[PERF] scroll frames=475 fps=59.0 maxFrameGap=63.2ms … stalls>100ms=0`、`[PERF] horizontal frames=477 fps=57.6 … stalls>100ms=0`、`[PERF] watchdog maxMainGap=82.9ms`

## 五、已知干扰

- 复测期间有其它代理在同一模拟器反复启动/切换 Bookself（书库 Tab 被切走并重新加载），导致 2 次 xctrace 附着记录提前结束、若干次探针轮次被终止。上表采用的 pid 37220 一轮完整无中断；另两轮完整轮次（pid 25121、26868 启动段）给出 58.8–59.0fps 与 74.0ms 一致结论。截图取自 20:39 的完整轮次（首页 UI 自 12:57 起未改动）。
