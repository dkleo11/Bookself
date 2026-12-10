# Bookself iOS 第一/二波改动审查（只读）

- 日期：2026-12-10
- 审查对象：`git diff HEAD` 的 16 个已跟踪文件 + 4 个新增 Pencil 文件 + PencilRunner/run_pencil.sh + 4 份 Agent 报告。
- 约束：未修改任何源码、测试、报告、工程文件；未 `git commit`；未 boot/kill 模拟器；仅写本文件。
- 说明：`ReaderView.contentsTabBar` 正由另一代理改动，本审查只看其 Pencil 相关 diff，不评价目录 Tab 栏本身。审查时工作区已能编译通过（`xcodebuild test` 全量 251 tests / 2 skipped / 0 failures）。

## 0. 结论摘要

- **P0：未发现**阻塞级崩溃、确定性的书籍正文/标注数据丢失或主线程必现死锁。
- **P1：5 项**。集中在：阅读计划直写覆盖的多端并发窗口、记录增量拉取的 mtime/基线口径、Pencil 预览整块重绘、Pencil 的 TextKit 桥没有可复跑的真机/真实排版测试、Pencil 跳行合并阈值可吞掉极短行。
- **P2：10 项**。主要是封面缓存一致性与残留解码成本、首页异步发布的乱序风险、手动同步的逐本 `save()` 主线程抖动、全量同步“完成”文案与实际失败不一致、180s 轮询未完整验收、图片 alt 过滤规则覆盖不足、标题颜色未复现的证据边界等。
- **用户四项问题的状态**：Pencil 为“部分实现、真机未验收”；图片号为“已解决（逻辑+真实书测试，缺修复后 UI 截图）”；首页卡顿为“报告口径下已改善，未由本审查复跑 xctrace，仍有残留风险”；同步为“功能已实现，但计划并发与轮询验收未闭环”。
- **第五章标题颜色**：在当前构建/当前书/当前主题下未复现；证据充分到可以接受“未复现”的结论，但**不能接受把它当作“已修复”关闭**。详见 §5。

## 1. P0（阻断/确定数据丢失）

无。审查范围内没有发现会导致正文、书签、高亮/笔记永久丢失的确定性路径；阅读计划的并发风险见 P1-1，属于统计类数据且有 `.bak`/pending 兜底，不升为 P0。

## 2. P1（应在本轮修复或补齐验收后再交付）

### P1-1 阅读计划“直接覆盖写”仍有跨设备 lost-update 与半文件读取窗口

- 位置：`Bookself/Services/SidecarStore.swift:928-955`（`saveReadingPlan`），`883-918`（`loadReadingPlan`/`.bak`），`Bookself/Services/ReaderSyncCoordinator.swift:244-263`。
- 证据：
  - 为绕开这台 Samba 的 `STATUS_OBJECT_NAME_COLLISION`，`saveReadingPlan` 不再 temp+rename，而是：读 `latest` → 合并 → 编码 → 写 `.bak` → **直接 `client.write(data, to: readingPlanPath)`**（`:944-955`）。SMB 没有 CAS，也不是原子的 rename。
  - `syncReadingPlanNow` 先在 `:244` 读远端、`:247` 合并，再把合并结果交给 `saveReadingPlan`；`saveReadingPlan` 虽然会在 `:935-938` 再读一次并合并，但从“第二次读”到“`:949` 直接覆盖”仍是网络往返窗口。
  - 两台设备同时同步时：A、B 都从同一份旧 `latest` 合并；B 的第二次读若发生在 A 写主文件的半截，`loadReadingPlan` 解码失败会回退 `.bak`（A 写入前的旧快照），B 的最终结果就可能不含 A 刚写入的当天秒数/目标；后写覆盖前写。`.bak` 只能恢复“上一份”，不能恢复“另一台设备刚写的那一份”。
  - 主文件被直接覆盖写的半截期间，第三台设备/同一轮另一任务读取会看到截断 JSON；`:906-911` 会把坏 JSON 抛成 `CorruptSidecarError`，或从 `.bak` 读到旧计划，进一步放大上面的窗口。
- 影响：多端同时阅读/改目标时，阅读计划的“当天某设备秒数”或一次目标修改可能静默丢失；不会丢书、不会丢标注，但违反“每日每设备 max / 目标 LWW”的收敛承诺。
- 建议：为计划文件增加单写者/服务器锁（例如 `.bookself/reading-plan.lock` 或 Samba 侧锁），或写前用内容哈希/版本做乐观检查并在冲突时重读重试；在不能原子写的服务器上，至少让“读-合并-写”进入同一把跨进程锁。仅在报告中标注“直写 + `.bak`”不足以覆盖多端并发。

### P1-2 记录增量拉取的 mtime/基线比较会永久漏掉一个 2 秒窗口内的服务器更新

- 位置：`Bookself/Services/ReaderSyncCoordinator.swift:958-971`（尤其 `:968-970`），`:992-998`。
- 证据：
  - 先用一次目录列表取服务器文件 mtime `recordModificationDates()`（`:962`），然后：
    `if let baseline, let modified, modified <= baseline.updatedAt.addingTimeInterval(2) { continue }`（`:968-970`）。
  - 这里比较的是**服务器文件 mtime**与**记录内部 `updatedAt`**，不是同一时钟/同一语义；`baseline.updatedAt` 是设备写入记录时的本地时间，`modified` 是 NAS 文件系统时间。设备时钟快于 NAS、SMB 保留旧 mtime、或另一台设备在本地基线后 2 秒内写入，都会被判“服务器更旧”。
  - 一旦被判跳过，下一轮仍然用同一 `baseline` 比较，`modified` 不会变新，**会一直跳过**，直到这本书被打开/本地基线被别的路径改写。打开书时 `loadReadingRecord` 直接读服务器记录，能部分弥补，但书库卡片/被动同步的进度会长期停在旧值。
  - `:994` 的二次检查 `remote.updatedAt < baseline.updatedAt` 是同类“内部时间 vs 内部时间”的比较，至少语义一致；真正危险的是 `:968-970` 的跨时钟比较。
- 影响：跨设备进度/标注的 3 分钟被动拉取可能漏书；用户看到“另一台设备读了但首页进度没变”。不丢服务器数据，但违反“前台每 3 分钟拉记录”的验收语义。
- 建议：用服务器 mtime 与**上次成功拉取时记录的服务器 mtime**比较（在 baseline 旁保存 `serverModifiedAt`），不要拿本地 `updatedAt` 当基线；或者去掉 2 秒容差，改为 `>=` 并在读取后做记录内部 `updatedAt` 决胜。

### P1-3 Pencil 实时预览用“旧矩形并集 ∪ 新矩形并集”触发重绘，跨行划线会退化为整页重绘

- 位置：`Bookself/Features/Reader/SelectableReaderText.swift:1060-1072`；预览调用链 `ApplePencilInput.swift:326-338`、`340-344`。
- 证据：
  - `updatePencilPreview` 先求 `oldUnion` 和 `newUnion`，再 `dirty = oldUnion ∪ newUnion`，最后 `setNeedsDisplay(dirty.insetBy(dx:-2, dy:-2))`（`:1062-1071`）。
  - 一笔多行划线时，union 会包含起点到当前行之间的整个包围盒；每来一批 `coalescedTouches`/预测点都重新标记这块区域为脏。`UITextView.draw(_:)` 收到大 rect 后即使只绘制相交的 preview 矩形，TextKit 仍要为该区域走文本绘制路径。
  - 预览本身是每帧/每批采样更新（`ApplePencilInput.swift:326-338`），`PencilTextHitTester.hitTest` 又对整个轨迹重新命中；本审查用 1200 glyph / 300 点的合成布局实测纯 `hitTest` 约 0.22 ms（`-O`；见 §6），命中计算不是主要瓶颈，**主要风险在脏区放大和 UITextView 重绘**。
  - 报告把“只 setNeedsDisplay 旧/新矩形并集”写成了优化点（`docs/AGENT-PENCIL-REPORT.md:101`），但并集不是增量失效：应分别对 old/new 矩形 `setNeedsDisplay`，或只标记新增段/被移除段，避免跨行笔画时整页脏。
- 影响：真机上多行长划线可能掉帧/笔迹预览滞后；模拟器没有 Pencil，报告未测此项。
- 建议：改为对 old rects 与 new rects 的差集分别失效；对 `draw` 层只画相交矩形；真机用 `CADisplayLink`/Instruments 记录 preview→draw 延迟后调阈值。

### P1-4 Pencil 的 TextKit 桥没有进入可复跑测试；报告引用的“真实排版探针”已删除

- 位置：`Bookself/Features/Reader/PencilTextHitTester.swift:403-466`（`PencilTextLayout.make`）；`ReaderLogicVerify/PencilRunner/main.swift:40-88`（全部是合成 `PencilTextLayout`）；`docs/AGENT-PENCIL-REPORT.md:123-127`。
- 证据：
  - `ReaderLogicVerify` 的 33 项检查全部用手工构造的 `PencilGlyphBox`/`PencilTextLine`（`PencilRunner/main.swift:40-88`），没有调用 `PencilTextLayout.make(in:)`，也没有真实 `NSLayoutManager`、`NSTextAttachment`、line fragment、`textContainerInset` 的集成用例。`rg "PencilTextLayout.make" BookselfTests ReaderLogicVerify` 无结果。
  - 报告称临时 XCTest 真实 TextKit 探针“验证后已删除”，仓库里没有该测试或 golden 数据；因此“真实 TextKit 排版探针通过”只存在于报告叙述，本审查无法复跑。
  - `make(in:)` 是整条链路最容易出错的部分：每 UTF-16 单元 `glyphRange(forCharacterRange:1)` + `boundingRect`（`:433-447`）、附件/换行/inset 偏移（`:435-452`）、平均行高（`:51-55`）。合成布局不能发现这些真实排版差异。
  - 这不是说桥一定错；但按 spec §10.5/§11 DoD 12，Pencil 的“逐行逐字符”核心没有被可复跑测试锁住。若真机出现整体范围偏移/漏字，当前仓库没有回归网。
- 影响：Pencil 验收证据不足；本轮只能把 Pencil 标为“算法纯逻辑已测、真实排版与真机未验”。
- 建议：把至少一个真实 `UITextView` 的 `PencilTextLayout.make` 用例放进 `BookselfTests`（可用固定文本 + 固定字体/宽度，断言行片段与首行字符框；不必依赖 Pencil 注入）；并把 `PencilRunner` 的 jump/ligature/surrogate 用例补到真实桥接层。

### P1-5 Pencil 的全局 gap 合并会把“跳过 1 个字符的整行”吞进高亮，跳行拒绝不完整

- 位置：`Bookself/Features/Reader/PencilTextHitTester.swift:109-114`（`maxGapCharacters=3`、`maxWhitespaceGapCharacters=8`），`:197-228`（合并逻辑）。
- 证据：
  - 合并不是按“行”判断，而是按全局 UTF-16 区间：`gap <= maxGapCharacters` 直接 bridge（`:213-218`），不检查 gap 内是否跨行/是否有非空白字符。
  - 一条“第一行 → 第三行”的轨迹若中间那行只有一个字符（例如诗行、短注、单字段），gap = 换行 + 1 字符 + 换行 = 3 个 UTF-16 单元，`gap <= 3` 成立，于是该被跳过的单字被并入最终 Range；中间若有一行 2 个字符，gap=4 才拒绝。
  - 报告称“跨行只在 gap 为空白或 ≤3 字符时合并；合并后仍有多段 → disjointRuns 拒绝”（`docs/AGENT-PENCIL-REPORT.md:74`）。但“≤3 字符”本身就会吞短行，和“跳行拒绝”的目标不一致。
  - `PencilRunner` 的跳行 fixture 中间行是 7 个字符（`main.swift:147-165`），所以测试能通过，却没有覆盖 1–2 字符短行；此外该轨迹的竖直段穿过中间行，测试并非真正“跳过中间行”，只证明了字符 gap 大于阈值时拒绝（测试质量问题）。
- 影响：极端版式（短诗行、单字注释行、列表短项）会把用户没划到的中间单字纳入高亮；与 spec §5.7“明显跳过整行不应无条件吞入”不符。
- 建议：把合并判据改为“同一行内 gap ≤3；跨行必须 gap 全为空白（或显式软换行）”，并增加“1 字符中间行必须 disjointRuns”的合成用例；同时把 jump fixture 改成真正绕开中间行的轨迹。

## 3. P2（不阻断交付，但应记录/排期）

1. **封面缓存失效不 bump revision，且 in-flight 解码可把旧图写回**：`BooksTheme.swift:147-158` 的 `prefetch` 在 `Task.detached` 完成后直接 `store`；`invalidate`（`:161-166`）只清 `images`/`knownExistence`，没有 `revision &+= 1`，也不取消/标记 in-flight。`CoverStore.saveCover` 覆盖同名 `bookID.jpg` 时（`CoverExtractor.swift:94-97`），旧解码结果可能在新文件之后写回缓存；`BookCover.task(id:)`（`:262-264`）id 不变不会重跑，封面可能长期停在旧图/生成封面。
2. **书库/搜索网格仍按 1400px 解码**：`BookCover` 默认 `maxPixel: 1400`（`BooksTheme.swift:237`），`LibraryView` 网格（`LibraryView.swift:724`）和搜索/详情仍用默认；64MB 上限只够约 8 张 1400px 图，滚动时仍会反复后台解码。首页货架用 384 是对的，但这不是“全部封面缓存问题已解决”。`Task.detached` 没有取消机制（`:147-149`），快速滚动会产生一批不可取消的解码任务。
3. **`publishLocalHomeIndexChange` 异步化引入发布乱序**：`LibraryStore.swift:484/530` 用 `Task` fire-and-forget 调用 `:997-1037`；一次慢路径会 await 后台 `mergedHomeIndex`，另一条快路径可能先发布较新的 snapshot，随后慢任务用旧 base 的结果覆盖 `homeIndex`。首页进度可能短暂回退；下一次 home 合并会修正，但没有版本号/序号守卫。
4. **全量同步的“完成”文案与实际失败不一致**：`SettingsView.swift:478-486` 只把 `report.libraryError` 当失败，其他失败（`planSynced=false`、`homeSynced=false`、`recordFailures>0`、剩余 pending/conflict）仍显示“全量同步完成：…”。`FullSyncReport.succeeded`（`ReaderSyncCoordinator.swift:75-78`）已存在但该入口未用。
5. **`pullRecords` 逐本 `RecordSyncUI.apply` → `LibraryStore.update` → `save()`**：`ReaderSyncCoordinator.swift:1012`、`LibraryStore.swift:467-471`、`save()` `:1419-1431`。首次/全量 274 本都变化时，每本一次整库 JSON encode（报告自测 12–13ms），合计数秒的主线程工作，分布在 await 之间；设置页 spinner 不阻塞，但会产生连续 >8ms 的掉帧。应批量应用后一次 `save()`。
6. **阅读计划应用会覆盖同步期间的用户目标编辑**：`syncReadingPlanNow` 在 `:244` 读远端、`:247` 合并、`:261` 调 `ReadingPlanLocal.apply`；如果用户在远端读取期间改了 Stepper，`apply(merged)` 会把旧目标写回 `ReadingPlan.shared`，0.8s 防抖任务随后读到的是被回退的值。`SettingsView.swift:338-340/491-497` 没有“本地编辑版本号”守卫。建议在 apply 前比较本地 goal 是否仍等于发起时快照，或给 `ReadingPlan` 增加 dirty flag。
7. **180s 轮询的生命周期细节未闭环**：`ReaderSyncCoordinator.swift:763-780` 用 `passiveLoop == nil` 防重入；`configurationChanged`（`:360-366`）在已有 loop 时不会重启（immediate 语义丢失）；loop 因 `attachedLibrary == nil` 自然返回后 `passiveLoop` 仍非 nil，后续 attach 不会重启。报告也承认没有连续观察满 3 分钟（`docs/AGENT-IOS-SYNC-REPORT.md:135`）。代码上后台停止/回前台重启是对的，但没有 `beginBackgroundTask`，后台瞬间的 plan/记录写入依赖 pending 兜底。
8. **Pencil `touchesEnded` 不吸收最后一组 coalescedTouches**：`ApplePencilInput.swift:180-213` 只补主 touch 终点；如果最后一次快速移动的采样只出现在 ended event 的 coalesced 数组里，终点前一小段会漏掉。建议在 ended 同样 `event.coalescedTouches(for:)` 追加，再 `discardPredicted()`。
9. **Pencil 的 `averageLineHeight` 会把图片附件行高算进去**：`PencilTextHitTester.swift:51-55`、`make` `:425-461`。一页有大图时 `lineHeight` 被拉到几百 pt，分类器的 scribble/check 阈值同步放大；画圈/打勾可能不再被拒绝。应只用文本行（`glyphBoxes` 中非 placeholder 的行）计算 `averageLineHeight`，或把图片行排除。
10. **图片 alt 过滤规则仍偏窄**：`ImportService.swift:882` 只覆盖 `img/image/picture/pic/photo/dsc/scan/figure/fig/图片 + 数字`；`图1`、`插图 3`、`图 5-2`、裸 `image`/`photo`（无数字）仍会作为 caption 显示；反之英文书中真正以 `Figure 1` 为图注的 alt 会被误杀。`figcaption` 优先级和自然语言 alt 兜底是正确的（`:869-875`），真实书 `img53…img61` 已被测试锁住（`RecordSyncCoreTests.swift:677/702`，本审查实跑 35/35 通过），但通用规则需要扩充并加“不应误杀 figcaption/短行”的用例。
11. **标题颜色没有代码改动，只有“未复现”证据**：`ImportService` 对无效 `href` 的丢弃是既有逻辑，本波没有新增标题样式/颜色路径；报告用截图与 1–6 章属性测试排除 `.link`，但没有用户现场的原始截图/版本/记录，不能证明用户看到的现象已经修复。见 §5。
12. **性能/同步报告的数字与仓库可复跑性**：首页报告依赖 `BOOKSELF_PERF_PROBE=1` 的 DEBUG 探针与模拟器 293 本书环境（`HomeView.swift:572-852`、`LibraryStore` DEBUG 打点）；xctrace 结果未随仓库保存，审查无法在干净环境复跑。同步报告依赖 NAS 真实侧车，且测试后已恢复服务器数据（`docs/AGENT-IOS-SYNC-REPORT.md:140-145`），只能靠报告叙述，不能由 CI 复跑。

## 4. 逐项验收表

| 用户问题 | 结论 | 证据/理由 |
|---|---|---|
| 1a Pencil 仅在 Pencil 触发，手指不变 | **部分** | `ApplePencilInput.swift:63-68` 只收 `.pencil`，`:380-390` delegate 再校验；手指不经过 recognizer。但 Pencil 一落笔（candidate）就 `setStrokeActivity(true)`（`:286`），会通过 `textInteractionActive` 锁住 SwiftUI 翻页/轻点（`SelectableReaderText.swift:1503-1507`、`ReaderView.swift:2458/2591`）；手指单独使用不变，Pencil 点在左右 1/6 边缘不再翻页。真机未验。 |
| 1b 不改字符/不动 locator | **已实现** | Pencil 预览只走 `draw` 层（`SelectableReaderText.swift:1086-1096`），提交只追加 `BookHighlight`（`:728-751`），无 `attributedText` 修改；locator 仍 `ReaderLocator.encode` `ep:` 章节偏移。未发现字符插入路径。 |
| 1c 左右 1/6、中间点击、竖拖、长按选字、链接/脚注/笔记图标无回归 | **部分** | 手指手势本身未改；Pencil recognizer `cancelsTouchesInView=false` 且并发允许，链接/笔记图标仍由原 UITextView 手势处理。但 Pencil candidate 的 `textInteractionActive` 会在笔迹期间屏蔽整页 Drag/Tap；Pencil 点边缘/中间的行为与旧版不一致。无真机回归记录。 |
| 1d 命中算法：多行/反向/跳行/取消 | **部分** | 纯逻辑 33 checks 通过（本审查实跑）；反向、两行、图片占位、emoji、取消都有断言。缺口：跨行 gap ≤3 会吞 1 字符短行（P1-5）；真实 `PencilTextLayout.make` 无测试（P1-4）；测试的 jump fixture 实际穿过中间行，不是真正跳行；无 ligature/复杂组合字符用例。 |
| 1e 高亮走现有 BookHighlight + sidecar | **已实现** | `handlePencilHighlight` 追加 `BookHighlight(locator:text:colorHex:"#FFD54A")`，`saveHighlights` 用现有 UserDefaults key；`dismissSelection` 触发 `ReaderView.syncAnnotationsIfNeeded()`，再走 `queueRecordUpdate`/`ReaderSyncCoordinator`（`SelectableReaderText.swift:728-751`、`ReaderView.swift:1735-1770`）。未新建标注库。 |
| 1f 每帧性能 | **未验证/有风险** | 纯 `hitTest` 1200 glyph/300 点实测约 0.22ms；但预览脏区是 old∪new 包围盒（P1-3），跨行笔画可能整页重绘；`PencilTextLayout.make` 在主线程按 UTF-16 单元扫描整页（P1-4），首次预览延迟未测。模拟器无法注入 Pencil。 |
| 1g 真机未验是否如实标注 | **是** | `docs/AGENT-PENCIL-REPORT.md:129-133/146` 明确声明当前环境无真机 Pencil、算法只用合成轨迹+（已删除的）临时 TextKit 探针；没有伪称真机通过。 |
| 2 图片下方图片号 | **已解决（逻辑/测试；UI 修复后截图缺）** | `ImportService.swift:518/551` 统一 `effectiveCaption`，`:869-887` 机械 alt 过滤；真实书第五章 9 图 `caption==""` 测试通过（本审查实跑 `testLondonBookImagesDoNotGetMechanicalCaptions`）。修复前 OCR 图确认 `img53`；修复后没有 UI 截图，只有逻辑/属性测试。figcaption 优先、自然语言 alt 保留、noteref 图标不走 ParsedImage caption，未发现对其它书/图标的回归。 |
| 2b 机械 alt 是否误杀真实图注/其它书 | **部分** | `figcaption` 永远优先；`img53 孙中山像` 不被误判（测试）。但 `图1`/`插图3`/裸 `image` 仍显示；`Figure 1` 这类可能是真实图注的 alt 会被删除（P2-10）。真实书 `img53` 场景无此问题。 |
| 3 首页卡顿 | **部分（报告口径已改善，未复跑）** | `HomeView.swift:33-35` 只取一次 `homeSections`；`LibraryStore.swift:381-416` 加 revision 缓存；`homeIndex` 合并移到 `homeMergeQueue`（`:1278-1302`）；封面后台 ImageIO + 64MB LRU（`BooksTheme.swift:63-172`）。报告称 xctrace 6 个 hang→0、滚动 28→59.5fps；本审查未复跑 xctrace（报告数字依赖 DEBUG 探针/293 本书环境），且仍有 P2-1/2/3 残留。 |
| 3b “只是转移开销？” | **部分** | 850ms 级 `HomeIndex.merged` 确实移到后台；但 `homeIndexFromBooks` snapshot 仍在主线程（`LibraryStore.swift:1009`），`HomeIndex.date/stamp` 每次新建 formatter（`SidecarStore.swift:124-139`）在 `passiveCandidates` 里仍会周期性跑主线程；书库/搜索 1400px 解码和逐本 `save()` 也还在主线程。不是零成本。 |
| 3c BooksTheme 改动影响面 | **低风险/有缓存一致性缺陷** | `CoverImageCache` 仍是 `@MainActor`，解码在 `Task.detached`，线程安全本身没问题；`BookCover` 新增 `maxPixel`/`.task`。缺陷是 `invalidate` 不 bump revision、不取消 in-flight（P2-1），以及默认 1400 在 Library/Search 的残留成本（P2-2）。 |
| 4a 手动同步/刷新书库复用 | **已实现** | `SettingsView.swift:224-249/272-309/471-488` 两个入口都走 `ReaderSyncCoordinator.fullSync(library:)`；`fullSync` 串行刷新列表→push pending→plan→home→pull→collections（`ReaderSyncCoordinator.swift:825-905`）。 |
| 4b 退出/进后台立即上传 | **部分** | 进度仍走既有 `flushReadingRecord → enqueueReaderSave`（`ReaderView.swift:647-656/1662-1694`），pending 写盘在网络前，失败可重放；时长在 `ReadingPlan.recordReading` 里 fire-and-forget `syncReadingPlan(force:true)`（`HomeView.swift:405-413`），有 pending 兜底。报告实测 +77s，但若 App 被立即挂起/强杀，计划写入不保证完成（报告已承认）。 |
| 4c 前台 3 分钟轮询生命周期/耗电 | **部分** | `RootView.swift:43-48` attach/scenePhase；`ReaderSyncCoordinator.swift:747-780` 180s loop，后台 stop、回前台 immediate。未连续观察满 3 分钟（报告承认）；loop 防重入细节有缺陷（P2-7）；前台阅读期间每轮固定做 plan+home+最多 10 本记录 SMB，未做低电量/自适应，耗电未测。 |
| 4d 暂停/先推后拉避免覆盖 | **部分** | `runPassivePull` 顺序 push→plan→home→pull（`ReaderSyncCoordinator.swift:799-816`），`pullRecords` 对 pending 书跳过（`:967/985`），方向正确。但 `syncHomeIndexNow` 的 home 合并仍可能把本机 pending 进度在 UI 上覆盖（记录 pending 保留）；mtime gate 会漏拉（P1-2）。 |
| 4e pending/冲突是否丢数据 | **部分** | 阅读器保存先写 pending（`performReaderSave` `:544-570`），自动路径冲突落 pending，不弹面板；`.bak` 兜底计划。计划直写多端并发仍可能丢秒数/目标（P1-1）；`pullRecords` 写 baseline 在 apply 前（P2-5）也有回退缺口。 |
| 4f 阅读计划（Samba rename 失败/多端并发） | **部分** | 直接覆盖+`.bak` 修复了单机 Samba rename 失败；目标 LWW、每日每设备 max 纯逻辑有测试。多端同时写仍是 last-writer-wins 窗口（P1-1）；本地编辑在同步途中可能被回退（P2-6）。 |
| 4g 手动同步是否阻塞 UI | **部分** | `fullSync` 是 async，按钮有 spinner；但 `pullRecords` 每本 `RecordSyncUI.apply → LibraryStore.update → save()` 对 293 本书整库 encode（P2-5），274 本时是数秒主线程工作，分布在 await 之间，仍会有连续帧抖动。 |
| 4h 测试是否覆盖真实同步路径 | **部分** | 纯逻辑 `passiveCandidates`、`FullSyncReport` 有单测（`ReadingTimeTests.swift:206-301`）；`pullRecords`/`pushPending`/`syncHomeIndex`/真实 SMB 直写/180s 循环没有自动化测试。NAS 实测只存在于报告叙述，测试后服务器数据已恢复，无法由 CI 复跑。 |

## 5. “第五章标题颜色未复现”的判断

**可接受作为“未复现”的结论；不可接受作为“已修复/可关闭”的结论。**

- 证据：`docs/AGENT-IOS-BOOK-REPORT.md:66-75` 的四章截图统计为零蓝色像素；本审查用 PIL 对 `london-ch1/2/3/5-title.png` 顶部半页做独立像素统计，四张图蓝色像素均为 0，与报告一致。`RecordSyncCoreTests` 的 1–6 章属性测试（`:726/760`）断言标题 Range 不与 `chapter.links` 相交、无 `.link`、`.foregroundColor == UIColor.label`；本审查实跑 `CriticalFixRegressionTests` 35/35 通过。
- 代码层：`ImportService` 对 `href="XXXX…"` 这类无目标链接整体 `return nil`（报告 `:89-90`）；`SelectableReaderText` 只对传入 links 加 `.link`，`UITextView.linkTextAttributes = systemBlue` 只作用于 `.link`。本波没有新增按章节着色路径；`BooksTheme` diff 只改封面缓存。
- 但用户报告的是“第五章只有标题颜色异常”，报告没有用户原始截图、构建版本、主题、记录文件，也没有复现路径；仅证明“当前构建的 1–6 章没有蓝色”。因此：
  - 如果产品流程允许“无法复现 → 保留观察项”，可接受，建议把报告结论写成“未复现，待用户提供现场”。
  - 如果要把该问题标记为“已修复/关闭”，不可接受：没有代码改动，也没有证明用户看到的颜色来源（可能是旧构建、主题、链接解析差异或另一版本书）。
  - 若用户确认历史上确实看到强调色，正确产品动作是新增 h1 heading 样式能力，而不是用链接色或全局文字色 hack。

## 6. 可复跑验证（本审查实际执行）

| 命令 | 结果 |
|---|---|
| `./ReaderLogicVerify/run_pencil.sh` | `Pencil checks: 33, failures: 0` |
| `./ReaderLogicVerify/run.sh` | `ALL PASS (149 checks)` |
| `xcodebuild test ... -only-testing:BookselfTests/CriticalFixRegressionTests` | `Executed 35 tests, with 0 failures`；含真实书图片/标题 5 条 |
| `... -only-testing:BookselfTests/ReaderPageLogicTests -only-testing:BookselfTests/ReadingTimeTests` | `Executed 61 tests, with 0 failures` |
| `xcodebuild test ...`（全量，`/tmp/DDReviewPencil`，已 boot 的 iPhone 17 Pro） | `251 passed, 2 skipped, 0 failures`（与同步报告一致） |
| 合成命中性能探针（本审查临时脚本，1200 glyph/300 点，`swiftc -O`） | 单次 `hitTest` 约 0.22 ms；仅说明纯逻辑命中不是瓶颈，不代表真机预览/重绘帧率 |
| `tesseract` 修复前局部截图 | 输出 `img53`，确认图片号现场 |
| PIL 像素统计四章标题 | 蓝色像素均 0（与报告一致） |

不可复跑/未复跑：xctrace `potential-hangs` 对比（依赖 `BOOKSELF_PERF_PROBE=1` 与 293 本书模拟器库，trace 未入库）；NAS 真实同步实测（测试后服务器 record/home/plan 已恢复，报告数据无法由本审查重放）；真机 Apple Pencil 交互（无设备）。

## 7. 交付建议（按优先级）

1. 修 P1-1/P1-2：计划文件跨进程单写者或版本校验；记录基线增加 `serverModifiedAt`，去掉跨时钟 2 秒比较。
2. P1-3：预览脏区改为 old/new 差集；真机测 preview→draw 延迟。
3. P1-4/P1-5：把真实 TextKit bridge 测试放进 `BookselfTests`；gap 合并按行判断，补 1 字符短行用例；修正 jump fixture。
4. P2 中优先：封面 `invalidate` bump revision + 取消 in-flight；`pullRecords` 批量 `save()`；全量同步用 `report.succeeded` 显示成功/失败；180s loop 补一次完整观察；图片 alt 规则补中文/裸标签用例。
5. 标题颜色：按“未复现”保留观察项；若用户坚持，收集原始截图/版本后再开新任务，不在本轮伪称修复。

---

审查人：子代理（只读）。本文件是唯一写入产物；未改源码/测试/报告，未 commit。
