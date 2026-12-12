# iOS SMB 崩溃修复 · 第 3 轮报告（fix/ios-bg-crash）

- 提交：`87621fe`（父 `49e0587`，基线 `7432654`）；第 4 轮 P1-N2 三态收尾见 §3 / §4 更新
- 工作树：`/Users/leo/Desktop/.bookself-wt/ios-bg-crash`
- 复审依据：`docs/REVIEW2-IOS-BG-CRASH.md`（41KB，逐条读完）；第 3 轮复审 `docs/REVIEW3-IOS-BG-CRASH.md`
- 测试设备：iPhone 17 `A4F4CDDF-CD5D-420A-B877-D327746AD8CB`（父代理分配、已 boot）
  - 未触碰 338E8B41（iPhone 17 Pro，用户在用）/ B1EA2831（另一代理）
  - 未 push、未合并、未装机、未 boot 其它设备
- 结论：复审 P0（P0-N1）与 P1-1 / P1-2 已修；P2 低成本项已完成；第 3 轮全量 468 例 0 失败，第 4 轮 P1-N2 三态收尾后全量 469 例 0 失败（新增 1 条 dispose 接线测试，见 §4/§5 及最终提交）。

---

## 1. P0（阻塞）：`listShares` 不再把仍连接的 manager 交给 deinit

### 1.1 复审断言的事实核对（AMSMB2 4.0.3，checkout `1726aaaf…`）

| 源码 | 行号 | 事实 |
|---|---|---|
| `AMSMB2/AMSMB2.swift` | 27 | `fileprivate var client: SMB2Client?`（app 侧不可见、不可清） |
| `AMSMB2/AMSMB2.swift` | 1434-1441 | `connect(shareName:)` 中 **`self.client = client`（1436）** |
| `AMSMB2/AMSMB2.swift` | 1483-1497 | `with(shareName:)`：do 块内先 `completionHandler(.success)`，**defer `{ try? client.disconnect() }`（1490）随后执行**；失败路径 defer 先于 catch 完成 |
| `AMSMB2/Context.swift` | 24-32 | `SMB2Client.deinit`：`if isConnected { try? disconnect() }` |
| `AMSMB2/Context.swift` | 177-179 / 181-187 | `isConnected = fileDescriptor != -1`；`fileDescriptor = smb2_get_fd` |
| libsmb2 `lib/libsmb2.c` | 2650-2680 | `smb2_disconnect_share_async` 在 `smb2->fd` 无效时直接 `-EINVAL`（不排队 PDU、不 service） |
| libsmb2 `lib/libsmb2.c` | 2613-2625 | `disconnect_cb_2` 成功后才 `close(fd)` 并置 `SMB2_INVALID_SOCKET` |
| libsmb2 `lib/init.c` | 310-380 | `smb2_destroy_context` **先把 fd 关闭并置无效，之后才回调残留 PDU** |
| `AMSMB2/Context.swift` | 386-397（守卫在 388） | `generic_handler` 第一句 `guard smb2.pointee.fd >= 0 else { return }` → fd 无效时不碰 `CBData` |

结论：`SMB2Manager.client` 并非始终 nil；「释放临时 manager 不会触发二次 disconnect」是错误断言。`49e0587` 把失败路径改成无条件 `.release`，在「connect 成功但 shareEnum 超时」时会把仍持有 fd 的 manager 交给 `SMB2Client.deinit` 再 service 一次。

### 1.2 修法（不是改注释）

- 删除 `ConnectionDisposal.forStatelessManager()`。
- 新增 `ConnectionDisposal.afterStatelessUse(isConnected:)`（`SMBClient.swift:315-317`）：
  - `isConnected == true` → **`.retire`**（进退役箱保活，deinit 永不发生）；
  - `isConnected == false` → `.release`（fd 已关闭，deinit 只走 `smb2_destroy_context`，其残留 PDU 回调被 fd 守卫直接 return）。
- `listShares` 成功路径：`await manager.listShares(...)` 返回后先等 **250ms**（给 AMSMB2 的 defer disconnect 完成；`with(shareName:)` 的 completion 在 defer 之前回调），再 `disposeStatelessManager(manager, error: nil)`（`SMBClient.swift:839-841`）。
- `listShares` 失败路径：catch 里同样实测状态后 dispose（`SMBClient.swift:855-857`），不再按错误类型猜。
- 状态实测：`SMB2Manager.customMirror` 的 `isConnected` 子项（AMSMB2.swift:63-81，67 行）；`reflectionIsConnected` 在 `SMBClient.swift:1635-1640` 实现，**读不到子项时返回 true**（宁可退役，绝不误放）。

### 1.3 为什么这能证明「app 层不会再释放仍连接的 manager」

1. `listShares` 的两个出口（成功 / catch）都只经 `disposeStatelessManager` → `afterStatelessUse(实测)`。
2. 实测为「已连接」的 manager 一律进 `RetiredConnectionBin`，进程级强引用保活，`SMB2Client.deinit` 不会发生。
3. 实测为「已断开」时 fd 已关闭：`SMB2Client.deinit` 跳过 `disconnect()`（Context.swift:24-32）；`smb2_destroy_context` 先置 fd 无效（init.c:310-323），再对剩余 PDU 回调 `generic_handler`，其第一句 fd 守卫（Context.swift:388）直接返回，不解引用失效 `CBData`。
4. 因此 `SMB2Manager.client` 是否 nil 不再重要：判定看 fd，而不是看 AMSMB2 内部字段。

### 1.4 仍然存在的上游残留（不能由 app 层消除）

「connect 成功、`shareEnum` 抛错」时，AMSMB2 的 `defer { try? client.disconnect() }` 会在 `catch` 之前执行；这次 disconnect 本身可能 service 残留 PDU，先于 app 层拿到控制权。同一个上游缺陷还有：

- `SMB2FileHandle.deinit`（FileHandle.swift:118-124）
- `connectShare` 的 echo 回退（AMSMB2.swift:245-253）
- `listShares` 的 `with(shareName:)` defer（AMSMB2.swift:1483-1497）

按任务要求，已把「**显著降低而非彻底消除**（AMSMB2 上游 deinit 仍可能 service 残留 PDU，零闪退需上游 CBData 修复）」写入：
- `SMBClient.swift` 顶部注释（文件开头「本补丁的边界」）
- 提交信息 `87621fe`

---

## 2. P1-1：退役箱上限与自愈（不再「请重启 App」锁死）

### 2.1 为什么退役条目不能事后回收

- 退役条目 = `SMB2Manager` 强引用，`SMB2Client` 持有仍打开的 fd 与含失效 `CBData` 指针的 PDU。
- app 层能观测的安全条件是 `isConnected`（fd 是否有效），而「确认无在飞 PDU」不可观测：`SMB2Manager.client` 是 fileprivate、libsmb2 waitqueue 不暴露。
- 释放条目会触发 deinit disconnect → 对可能已中毒的 context 再次 service → 同型 UAF。所以**退役条目不能 evict**；自愈只能走「安全前置（不进箱）+ 触顶后限速探测恢复」。

### 2.2 已实现策略

1. **上限 16 → 32**（`RetiredConnectionBinPolicy.limit = 32`，`SMBClient.swift:326`）：每条退役会话约 1 个 fd + 1 个 libsmb2 context；32 条远低于 iOS 进程 fd 软上限（实机余量充足）。
2. **进箱前先排除可安全释放的错误**：
   - 连接被拒 / 名解析失败 / `smb2_service` 错误会先销毁 context（fd 已无效）→ `afterFailedConnect` 判 `.release`，不进箱；
   - `listShares` 走 1.2 的实测判定。
   - **实测**（临时诊断用例，运行后已删除、不入库）：`127.0.0.1:1` 连接被拒 0.35s 失败，退役箱 `0 -> 0`；`listShares` 同样 `0 -> 0`。复审「连接被拒 1 分钟内填满 16」的前提在本 AMSMB2 4.0.3 组合下不成立（拒绝路径先 destroy context，抛出的不是传输错误码）。
3. **触顶后不再一律拒绝，也不再说「请重启 App」**：
   - 新增 `admitNewConnection`（`SMBClient.swift:1575-1602`）：
     - 先做 **纯 TCP 可达性探测**（3 秒，`socket()/connect()/close()`，不构造任何 SMB manager，失败不进箱）；
     - TCP 不可达 → 快速报「服务器暂时不可达，已暂停新建连接。NAS 恢复后会自动重试…（无需重启 App）」，零 manager、零退役增长；
     - TCP 可达 → 允许一次恢复建连；自动路径按 **30s→60s→120s→240s→300s** 节流（`RetiredConnectionBinPolicy.autoRecoveryDelays`），累计最多 **16 次**自动恢复尝试（`autoRecoveryBudget = 16`，`SMBClient.swift:330`）；
     - **任何一次成功建连**（`startConnection` 成功后调 `noteConnectionSuccess`，`SMBClient.swift:706`）立即清零预算与节流 → NAS 恢复后自动恢复。
   - 用户显式操作中，只有主设置页「测试连接」（`probe.connect`）与「浏览共享」（`listShares`）走 `userInitiated = true`：**不受自动预算/节流限制**，只做一次 3 秒 TCP 探测保护。注意设置页「保存」（`SidecarStore.ensureContainer` → `withManager`）和 `ServerProfileEditorView` 的列表探测（`client.list`）**不是** `userInitiated`，`budgetExhausted` 时会被拦；因此手动恢复入口是主设置页的「测试连接」（或「浏览共享」），不是「保存」。这不会造成「只能强杀」：主设置页探测仍可用。
4. **「复用最后健康连接」**：饱和只影响「新建 manager」；已有 `manager` 上的读写直接返回（`startConnection` 前的 `if activeKey == key, manager != nil { return }`，`SMBClient.swift:666`；`withManager` 也不在入口查饱和/退避），所以触顶不会中断正在工作的连接。
5. **升级/预警可观测**：`hold` 每次记录 `SMB 隔离连接 N/32` 诊断（达到 16 条时输出预警线日志，达到 32 条输出「改为 TCP 探测 + 限速恢复」）（`SMBClient.swift:413-437`）；`retiredConnectionCount/Diagnostics` 保持公共只读。

### 2.3 可用性时间线（论证，非实测断网）

| 阶段 | 行为 | 时间 |
|---|---|---|
| NAS 拒绝连接（端口关闭/主机拒绝） | `smb2_service` 销毁 context → 安全释放，**不进箱** | 实测 0.35s/次，bin 0→0 |
| NAS 黑洞（SYN 无响应） | 每次 connect 20s 超时 → 退役 +1；被动同步每 30s 一个 client | 最先 32 条 ≈ ≥16 分钟（不是「1 分钟」）；此前 32 条 fd 仍远低于上限 |
| 触顶后、NAS 仍不可达 | 每次自动尝试先 TCP 探测（≤3s 失败），不建 manager | 无新增退役；bin 常量 32 |
| 触顶后、TCP 可达但 SMB 半死 | 允许一次恢复建连（20s 超时则 +1），自动节流 30/60/120/240/300s | 最坏约 16 次 / 1 小时，bin ≤ 32+16；随后自动暂停并提示手动 |
| NAS 恢复（TCP 可达） | 下次自动窗口（≤300s）TCP 探测通过 → 建连成功 → 清零预算/节流 | 自动恢复，无需重启 |
| 预算耗尽 + NAS 恢复 | 自动路径提示「请在设置中手动测试连接」；用户点主设置页「测试连接」或「浏览共享」 | 一次用户操作即恢复，无需重启（「保存」不属 userInitiated，不能作为恢复入口） |

增长上界（准确表述）：**自动路径**的软上界是 `limit 32 + budget 16 = 48` 条会话/fd；32 不是硬上界 —— 用户显式路径（`userInitiated`，如反复点「浏览共享」）不消耗预算、且退役箱没有 evict，因此 bin 可以超过 32 甚至无界增长（每次认证失败的「浏览共享」都可能 +1）。因此正确说法是「自动路径有界 + 用户路径可超额，需要 UI 诊断/硬限制兜底」；目前主设置页「测试连接」仍是可用的手动恢复入口，不存在「必须强杀重启」的状态。

---

## 3. P1-2：失败 disconnect 不再清零退避（第 4 轮：三态化，修主路径）

- `dropConnection()` 改为返回三态 `SMBClient.DropOutcome`（`SMBClient.swift`，见枚举注释）：
  - `.clean`：确实有一条 manager 被 `disconnectShare` 成功断开；
  - `.retiredNow`：`disconnectShare` 失败 → manager 退役保活（+1）；
  - `.none`：没有 manager（例如 `withManager` 传输失败时已先退役为 nil）→ 没有可断开的连接，**不得改动退避**。
- `disconnect()`（`SMBClient.swift`）按三态处理：只有 `.clean` 才 `noteConnectionReachable()`（清零 2s→5s→…→60s 退避）；`.retiredNow` 调 `noteTransportFailure()`（保留并累加）；`.none` 保持原状。
- `SidecarStore` 的两处「写失败 → disconnect → 立即重试」只在 `.clean` 时重试；`.none` / `.retiredNow` 直接抛出原错误，不再绕过退避。`ServerImportService` 读取返回值并在 `.retiredNow` 记录日志；`SettingsView`/`ensureConnection` 忽略返回值（`@discardableResult`）。
- 旧语义「显式 disconnect 一律清零退避」已废弃：旧用例 `testExplicitDisconnectClearsBackoffForImmediateRetry` 固化了错误行为，已改写为 `testDisconnectAfterManagerRetiredKeepsBackoffForImmediateRetry`（传输失败 → manager=nil → disconnect → 退避仍挡住重试，`connectCount` 不变）。
- 效果：SidecarStore 的「失败 → disconnect() → 立即重试」不会再绕过退避；`restoreFile` 的强制重连预算同步收缩为 **1 次**（`AtomicRestorePolicy`，`SMBClient.swift:170-175`、`restoreFile` 在 `SMBClient.swift:1303-1325`），一次失败写入不再放大 4–8 条退役会话。

---

## 4. P2 低成本项

| 项 | 状态 |
|---|---|
| 「显著降低而非彻底消除」写入顶部注释 + 提交信息 | 已做（SMBClient.swift 文件头；87621fe 提交信息） |
| `retiredConnectionDiagnostics` 至少 NSLog 一次 | 已做：每条 `hold` 日志都输出 `SMB 隔离连接 N/32`，并新增 16 条预警线/32 条上限日志（SMBClient.swift:413-437） |
| 为 listShares / 饱和阻塞 / 失败 disconnect 清退避 / force 重试预算补测试 | 已做（见下表） |

新增测试（`BookselfTests/SMBClientConcurrencyTests.swift`）：

- `testConnectionStateReflectionIsFailSafe`（:414）— 镜像判定 + 读不到时 fail-safe
- `testSaturatedBinDegradesInsteadOfPermanentLock`（:342）— 饱和 + 探测失败不建连；探测通过恢复建连
- `testSaturatedAutomaticPathIsThrottledAfterFailedRecovery`（:375）— 自动恢复限速、窗口内不探测、失败仍退役
- `testSaturatedListSharesFailsFastWithoutRestartHint`（:432）— listShares 饱和路径先探测、错误文案不含「请重启 App」
- `testFailedDisconnectKeepsBackoffAndCountsRetirement`（:310）— 失败 disconnect 保留退避 + 退役 +1（断言 `.retiredNow`）
- `testDisconnectAfterManagerRetiredKeepsBackoffForImmediateRetry` — 主路径回归：传输失败 → manager=nil → disconnect → 退避仍生效（替代旧 `testExplicitDisconnectClearsBackoffForImmediateRetry`）
- `testDisposeStatelessManagerRetiresConnectedAndReleasesDisconnected` — dispose 接线：仍连接 → 进箱；已断开 → 释放不进箱
- `testBinPolicyRaisesLimitAndBoundsRecovery`（:201）— 上限 ≥32、恢复延迟序列
- `testAtomicRestoreForceReconnectBudget`（:210）— force 预算 = 1

---

## 5. 真实测试输出（提交 87621fe，iPhone 17 A4F4CDDF）

### 5.1 三组 SMB 测试：21 tests / 0 failures

命令：

```
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=A4F4CDDF-CD5D-420A-B877-D327746AD8CB' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-fix3-smbb \
  test \
  -only-testing:BookselfTests/SMBClientConcurrencyTests \
  -only-testing:BookselfTests/SMBConnectionRetirePolicyTests \
  -only-testing:BookselfTests/SMBConnectionLifecycleTests
```

真实输出（日志 `/Users/leo/.hermes/cache/scratch/fix3-selected-at-87621fe.log`）：

```
Executed 4 tests, with 0 failures (0 unexpected) in 0.291 (0.293) seconds   [SMBClientConcurrencyTests]
Executed 9 tests, with 0 failures (0 unexpected) in 0.136 (0.139) seconds   [SMBConnectionLifecycleTests]
Executed 8 tests, with 0 failures (0 unexpected) in 0.005 (0.007) seconds   [SMBConnectionRetirePolicyTests]
Executed 21 tests, with 0 failures (0 unexpected) in 0.433 (0.440) seconds
** TEST SUCCEEDED **
```

### 5.2 全量：468 tests / 15 skipped / 0 failures

命令（无 `-only-testing`，同一设备与 derivedDataPath）：

```
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'platform=iOS Simulator,id=A4F4CDDF-CD5D-420A-B877-D327746AD8CB' \
  -derivedDataPath /Users/leo/.hermes/cache/scratch/dd-fix3-smbb test
```

真实输出（日志 `/Users/leo/.hermes/cache/scratch/fix3-full-at-87621fe.log`）：

```
Executed 468 tests, with 15 tests skipped and 0 failures (0 unexpected) in 13.181 (13.352) seconds
** TEST SUCCEEDED **
```

注：基线为 461 例；本轮新增 7 个测试（461 + 7 = 468），15 skipped 与基线一致。

### 5.3 提交

```
$ git log -1 --stat
commit 87621fed892f040f11d60f975d185fc6467d9dc1
Author: leo <dkleo11@users.noreply.github.com>
Date:   Sat Dec 12 11:46:21 2026 +0800

    fix(smb): 第3轮修复 —— listShares 按实测连接状态退役，退役箱自愈与退避修正
    ...

 Bookself/Services/SMBClient.swift             | 540 ++++++++++++++++++++++----
 BookselfTests/SMBClientConcurrencyTests.swift | 218 ++++++++++-
 2 files changed, 683 insertions(+), 75 deletions(-)
```

---

## 6. 限制与未做

- `listShares` 的**成功路径**端到端（真实 SMB 服务器：defer disconnect 成功 → 释放不进箱）没有可用 fixture，未实测；已用状态判定单测 + 源码证据覆盖。
- 已实测的「失败路径」仅限 **connect 失败**（`connectShare` 自己抛错、AMSMB2 defer 尚未安装，拒绝端口实测 bin 0→0）；**未实测**「connect 成功 + shareEnum 超时」（AMSMB2 的 defer disconnect 先于 catch 执行，仍属上游 UAF 风险）。另：认证失败时 `listShares` 的 manager 仍 `isConnected` → `.retire`，用户每次用错密码点「浏览共享」都会永久多占 1 条额度（P2-R3-3，已知未修）。
- 未做真机验证（模拟器内完成）；未测试真实 NAS 断网下的完整时间线（表 2.3 为代码推导）。
- 未修改 LibraryStore / SidecarStore / ReaderSyncCoordinator / Book.swift 合并语义（SidecarStore 仅改 disconnect 调用点的三态处理）；未改 SettingsView。
- `project.yml` 与 pbxproj 版本不一致（P2-7 遗留）已处理：`project.yml` 统一为 `MARKETING_VERSION 1.1.1` / `CURRENT_PROJECT_VERSION 5`。

---

## 7. 第 4 轮收尾：P1-N2 三态 + P2（本分支最终状态）

### 7.1 P1-N2 修法

`dropConnection()` 由 `Bool` 改为三态 `SMBClient.DropOutcome`（定义与废弃旧语义见 §3）：

| 调用方 | 位置 | 处理 |
|---|---|---|
| `disconnect()` | `SMBClient.swift` | `.clean` → 清退避；`.retiredNow` → `noteTransportFailure()`；`.none` → 不动退避 |
| `ensureConnection()` | `SMBClient.swift` | `_ =` 忽略；随后必走 `startConnection`，不会误清退避 |
| `SidecarStore` | `SidecarStore.swift` 两处写失败 catch | 只有 `.clean` 才立即重试；`.none` / `.retiredNow` 直接抛原错误 |
| `ServerImportService` | `ServerImportService.swift` 成功/失败出口 | `.retiredNow` 记诊断日志；一次性 client 无重试 |
| `SettingsView` | `SettingsView.swift` probe | `@discardableResult`，行为不变 |

测试：`testExplicitDisconnectClearsBackoffForImmediateRetry` 固化的旧语义已废弃，改写为
`testDisconnectAfterManagerRetiredKeepsBackoffForImmediateRetry`（传输失败 → manager=nil →
`disconnect()` 返回 `.none` → 退避仍生效、`connectCount` 不增加）；`testFailedDisconnectRetiresManagerInsteadOfReleasingIt`
新增 `.retiredNow` / 再次 drop `.none` 断言；`testSuccessfulDisconnectDoesNotRetire` 断言 `.clean`；
新增 `testDisposeStatelessManagerRetiresConnectedAndReleasesDisconnected` 覆盖 P2-R3-8。

### 7.2 P2 状态

| 项 | 状态 |
|---|---|
| P2-R3-9 project.yml 版本 | **已修**：1.1.1 / 5，与 pbxproj 一致 |
| P2-R3-5 退役诊断 NSLog | **已确认**：测试日志出现 `Bookself: SMB 隔离连接 N/32（新增一条隔离会话，原因：…）` |
| P2-R3-8 disposeStatelessManager 覆盖 | **已补**：成功/失败两分支 + 主路径回归（见 7.1） |
| P2-R3-2 250ms 误退役 | **已注明取舍**：`SMBClient.swift` listShares 成功路径注释（宁可退役、绝不误放；二段式回收留待后续） |
| P2-R3-4 报告三处表述 | **已修正**：§2.2（保存不是 userInitiated）、§2.3（32 是软上限）、§6（失败路径实测范围 + 认证失败每次 +1） |

### 7.3 真实测试输出（第 4 轮，iPhone 17 `A4F4CDDF`）

三组 SMB（`SMBClientConcurrencyTests` / `SMBConnectionRetirePolicyTests` / `SMBConnectionLifecycleTests`）：22 tests / 0 failures。

```
Executed 4 tests, with 0 failures (0 unexpected) in 0.302 (0.304) seconds
Executed 10 tests, with 0 failures (0 unexpected) in 0.067 (0.070) seconds
Executed 8 tests, with 0 failures (0 unexpected) in 0.004 (0.006) seconds
Executed 22 tests, with 0 failures (0 unexpected) in 0.373 (0.381) seconds
** TEST SUCCEEDED **
```

全量：469 tests / 15 skipped / 0 failures（第 3 轮 468 + 新增 1 条 dispose 接线测试）。

```
Executed 469 tests, with 15 tests skipped and 0 failures (0 unexpected) in 12.037 (12.267) seconds
** TEST SUCCEEDED **
```

日志：`/Users/leo/.hermes/cache/scratch/fix4-selected.log`、`/Users/leo/.hermes/cache/scratch/fix4-full.log`；
derivedData：`/Users/leo/.hermes/cache/scratch/dd-fix4-smbb`。
