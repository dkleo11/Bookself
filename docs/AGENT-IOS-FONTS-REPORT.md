# iOS 字体列表改造报告（移除仓耳今楷04 固定项）

分支：`fix/ios-fonts`（基于 `6e13ede`；提交 `bd7ff90`）
范围：仅 iOS（Bookself）。未新增源文件，未运行 `xcodegen generate`。

## 1. 改动清单

### `Bookself/Services/ReaderFontCatalog.swift`
- 从 `options` 删除「仓耳今楷04」固定项（原 `label` / `menuLabel` / `importTokens` / `detail` 整条移除）。设置页与「自订主题 → 字体」都直接迭代 `options`，因此两处都不再出现这个固定项及其名字。
- `cangerJinkai04Id` 常量仍保留（值仍是 `tsangerJinKai04`，不能改名），但只用于解析历史存值。
- `legacyAliases` 保留全部旧别名；`normalize(id:)` 现在只返回**仍存在于 `options`** 的别名目标，指向已下线槽位时回退 `system`。
- 新增内部 `retiredSlotTokens` / `retiredTokens(for:)`：把已下线槽位的旧 id（含 Android 别名、大小写差异）映射到字体 name 表特征词，仅供旧值迁移匹配，不进入任何选项或用户文案。
- `importedOption(...)` 改为通用命名：标题固定为「导入字体」；同时有多款时按稳定顺序编号为「导入字体 1」「导入字体 2」…；字体文件里的真实族名只放进 `detail`（说明行），不再作为标题。`menuLabel` 为「导入字体（已导入）」/「导入字体 N（已导入）」。
- `matchesTargetFamily` 保留给将来可能重新启用的固定槽位；当前目录没有 `supportsImport` 选项，对现有选项恒为 `false`。

### `Bookself/Services/ReaderFontLibrary.swift`
- `importedFontOptions()`：按通用「导入字体」命名输出，多款带序号；排序改为按稳定的 generic id，而不是标题（避免标题相同导致顺序抖动）。
- 新增 `normalizeSelection(_:)` 统一迁移入口：
  - 目录内 / 本机导入的 id 原样保留（导入文件被删时保留原 id，界面继续明确提示回退）；
  - 旧固定槽位 id → 先找本机仍安装的同一款导入字体（按字体文件 name 表特征词匹配），找不到再回退系统默认；
  - 其他未知值 / 旧别名 → 目录标准 id 或系统默认。
- 新增私有 `installedFont(matchingTokens:)`，旧槽位迁移与渲染解析共用。
- `resolve(familyKey:)` 增加旧槽位分支：未迁移的旧值（例如 `ReaderView` 直接从 `@AppStorage` 读到的旧 id）如果本机还有对应导入文件，直接按导入字体渲染；没有文件则回退系统默认，并给出通用原因「所选字体已不再提供，已用系统字体显示」，既不崩溃也不在界面上暴露旧字体名。
- 通用导入路径本身不改：`importFont(from:)` 不绑定任何固定字体名，字体名 / 族名 / 字重全部来自文件 name 表，id 由真实 family name 生成；重启重扫仍得到同一个 id。

### `Bookself/Services/ReaderFontFace.swift`
- 仅清理与具体商业字体名绑定的注释，无行为变化。CoreText 注册 / name 表解析 / 字重判定逻辑保持不变。

### `Bookself/Features/Settings/SettingsView.swift`
- 字体管理子页的 `normalizeSelection()` 改为调用 `ReaderFontLibrary.shared.normalizeSelection(...)`，与主题面板共用同一套迁移口径。
- 更新注释；列表结构、导入入口「导入字体文件…」、删除管理与预览均保留。

### `Bookself/Features/Reader/ReaderCustomThemeView.swift`
- 「自订主题 → 字体」菜单继续直接迭代 `options`（已无固定商业字体项），底部保留通用「导入字体文件…」入口。
- 用户导入字体统一用 `option.menuLabel` 展示（「导入字体（已导入）」/「导入字体 N（已导入）」），不再拼接真实族名。
- 面板 `onAppear` 新增 `normalizeFontSelection()`：把旧 Android 别名 / 已下线槽位存值迁移为当前可用 id；只改字体 id，字号 / 行距 / 字距等偏好原样保留。

### `BookselfTests/ReaderFontLibraryTests.swift`
重写/补充覆盖：

1. **目录不含旧固定项**：`options` 中不存在 `cangerJinkai04Id`；所有选项的 `label` / `menuLabel` / `detail` 均不含「仓耳」/`tsanger`；目录里不再有 `supportsImport` 固定槽位。
2. **旧值回退**：`normalize` 对 `tsangerJinKai04`、`TsangerJinKai04`、`tsangerjinkai04-w02`、`tsangerjinkai04-w04`、`cangerJinkai04`、`canger` 全部回退 `system`；`normalizeSelection` 同样回退；`resolve` 不崩溃、回退系统字体，且回退原因里不出现旧字体名。另验证旧槽位特征词能从历史字体名（`TsangerJinKai04 W02` / `仓耳今楷04`）中认出对应文件，且拒绝 05 型号与其他字体。
3. **导入项通用命名**：目录层验证单款「导入字体」、多款「导入字体 1/2」、标题不含族名；真实导入路径（改名 OFL fixture）后 `importedFontOptions()` 的标题同样是「导入字体」，真实族名只在 detail。
4. **宋体 / 圆体仍在**：`songtiId` / `yuantiId` 存在、label 为「宋体」「圆体」、`regularNames` 含 `STSongti-SC-Regular` / `STYuanti-SC-Regular`、`bundledInBuild == false`；`resolve` 返回 `.systemFamily` 且非回退（验证渲染解析链）。
5. 原有导入 → 落盘 → CoreText 注册 → 度量差异 → 删除注销 → 回退系统字体的回归测试保留；定向槽位导入的 `wrongFamily` 路径改用测试槽位覆盖。

## 2. 旧值迁移策略

旧用户 `@AppStorage("bookself.reader.customFont")` 可能仍是 `tsangerJinKai04`（或 Android 别名）。处理分三层：

1. **纯解析层**：`ReaderFontCatalog.normalize` 发现别名目标不在 `options` 时直接回退 `system`，不会返回悬空 id。
2. **UI 进入时迁移**：设置页字体子页与自修主题面板 `onAppear` 调用 `ReaderFontLibrary.normalizeSelection`。若该用户升级前已经导入过对应字体文件，文件仍在 `Application Support/ReaderFonts/`，重扫后会以通用导入字体登记；迁移按 name 表特征词找回它并自动选中（generic id）。没有文件则写入 `system`。
3. **渲染兜底**：`ReaderFontLibrary.resolve` 对尚未迁移的旧 id 同样按特征词找本机文件，找得到就直接用该导入字体渲染，找不到就系统字体 + 明确原因。`ReaderView` 不需要改动，也不会出现「用宋体渲染却显示旧字体名」或崩溃。

迁移只改字体 id；字号、行距、字距、页边等偏好键完全不受影响。

## 3. 验证

### 编译 / 测试构建

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-fonts
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-fonts build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`** TEST BUILD SUCCEEDED **`（App 与 BookselfTests 均编译、链接通过）。

### XCTest 运行时

环境中没有已启动的模拟器（`xcrun simctl list devices | grep Booted` 为空），按任务要求**没有 boot 模拟器**，因此本轮只完成 `build-for-testing` 编译验证，未执行 XCTest 运行时。测试代码已随 `BookselfTests` 目标成功编译。

### 用户可见文案检查

`grep -rn "仓耳今楷|TsangerJinKai|tsangerJinKai|cangerJinkai04" Bookself` 的结果只剩：

- `ReaderFontCatalog` 内部常量 / `legacyAliases` / 迁移特征词（不进入 options，不进入任何 UI 文案）；
- `ReaderFontLibrary` 一条解释迁移的代码注释；
- `BookselfApp.swift` 的 DEBUG 日志与注释（不在本次白名单内，也不是用户可见文案）。

`ReaderFontCatalog.options` 内已无该名称，设置页与主题菜单均迭代 `options`，因此两处字体列表不再出现该固定项。

## 4. 遗留风险

- **测试未运行时执行**：本轮仅 `build-for-testing`。宋体 / 圆体的「非回退」断言依赖 iOS Simulator runtime 自带 Songti SC / Yuanti SC；如果某个裁剪过的 runtime 缺这两款系统字体，该测试会失败（App 本身会按既有逻辑变灰并提示回退，不会崩）。
- **多款导入字体的序号**：按 generic id 稳定排序后编号，不按导入时间。删除中间某一款时后面的序号会前移；标题仍是通用「导入字体 N」，真实族名只在说明行，用户需要看说明行区分。
- **旧文件自动接回依赖 name 表特征词**：若老用户当年导入的文件被第三方工具改过 family / full name，导致不再包含旧槽位特征词，则迁移只能回退系统默认；文件本身仍会作为通用「导入字体」出现在列表里，可手动选择。
- **未纳入本次白名单的调试日志**：`BookselfApp.swift` 启动调试日志仍会打印 `tsanger` 可用性，仅供 DEBUG 排查，不影响用户界面；如需要彻底清理可另开小改动。
- `matchesTargetFamily` 与 `importTokens` 作为将来固定槽位的备用能力保留，当前对现有目录恒为 `false`，不产生用户可见项。

## 5. 审查后修复（对应 `docs/REVIEW-IOS-FONTS.md`）

本节记录审查发现问题后的修复；与上文冲突之处，以本节为准。

### 5.1 P1：测试不再硬假设模拟器自带宋体 / 圆体

`ReaderFontLibraryTests.testSongtiAndYuantiRemainSelectableBuiltIns` 改为探测式：

- 用 `CTFontManagerCopyAvailablePostScriptNames()`（归一化后比较）判断本机 runtime 是否真的有 Songti SC / Yuanti SC；不使用 `UIFont(name:)`，因为 iOS 26 缺字体时会返回占位字体。
- 有字体：保留原正向断言（`source == .systemFamily`、非回退、`resolvedId` 正确）。
- 无字体：断言 `resolve` 必须明确回退（`isFallback == true`、`source == .systemDefault`、`fallbackReason` 含「系统字体」），随后 `throw XCTSkip("本机 runtime 无 Songti SC / Yuanti SC，属环境限制（已验证 resolve 明确回退）")`。不是硬编码 `false` 跳过；有完整字体集的 runtime 仍会跑正向断言。

### 5.2 P2：UI 不再暴露导入字体的真实族名

- `ReaderFontCatalog.importedOption` 删除 `displayName` 参数；`detail` 固定为「本机导入字体文件」/「本机导入字体文件（N 个文件）」，不再拼「本机导入：<族名>」。
- `ReaderFontLibrary.importedFontOptions()` 不再把字体 family / displayName 传进菜单选项；真实族名只保留在导入 / 重扫的 `Logger`（NSLog）日志。
- 设置页：
  - `detail(for:)` 的固定槽位分支不再拼接 `info.displayName`；
  - 预览区状态行新增 `previewStatusText`：`source == .importedFile` 时显示「实际使用：导入字体（已导入）」；
  - 导入成功状态改为「已导入字体文件，已设为当前阅读字体」，不再显示族名 / 文件名。
- 自订主题：
  - 状态行 `statusText` 对 `.importedFile` 固定显示「当前实际使用：导入字体（已导入）」；
  - 导入成功提示改为「已导入字体文件」，不再拼接族名 / 文件名；
  - 删除确认文案改为「之后可重新导入该字体文件」（原「导入字体 的授权文件可以再次导入」）。
- 全仓库 UI 文案已复查：`grep "已导入：" Bookself/Features Bookself/Services` 无命中；`faceName` 仍用于系统字体 / 系统默认的状态行（这些不是用户导入字体），导入字体分支均走通用文案。

### 5.3 P2：删除已确认不可达的死代码

`ReaderFontCatalog.options` 里已无 `supportsImport` 固定槽位，因此：

- `ReaderCustomThemeView`：删除 `importCandidate` / `pendingImportOption` 状态、导入确认 alert、`importExplanation(for:)`（「商业授权字体」说明）、菜单里的固定槽位导入 / 已导入分支、状态行「导入文件」按钮；文件选择器只保留通用 `importFont(from:)` 路径。
- `SettingsView`：`managedImportedOptions` 删除恒空的 `catalogImports` 分支；固定槽位 `detail` 分支保留但改成通用文案（防御性保留，不再可能回显族名）。
- `ReaderFontLibrary.importFont(from:optionId:)` / `ImportTarget` 仍被 DEBUG 钩子与测试使用，保留。

### 5.4 P2：启动回退提示覆盖已下线旧 id

`ReaderView` 启动提示条件新增 `ReaderFontCatalog.retiredTokens(for: customFontRaw) != nil`。旧 id / 旧别名且本机无对应文件时，首次进阅读页会显示通用提示「所选字体已不再提供，已用系统字体显示」（不再附加导入引导，避免让用户去导入一款已下线的固定字体）；有文件时 `resolve` 按导入字体渲染，不提示。文案不含任何具体字体名。

### 5.5 验证

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-fonts
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-fonts-fix build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`** TEST BUILD SUCCEEDED **`（App 与 BookselfTests 均编译链接通过）。按任务约束本轮不跑 `xcodebuild test`（模拟器可能被其它代理占用），因此测试运行时未执行；探测分支的编译已随测试目标验证。

### 5.6 未修项与原因

- **P2-6 测试覆盖缺口**：多款真实导入的编号、旧槽位落盘文件被 `normalizeSelection`/`resolve` 端到端接回，仍只有纯函数 / token 层覆盖；补集成用例需要额外 fixture 编排，本轮未做。
- **P2-7 `BookselfApp.swift:69` DEBUG 日志**：在白名单外，未改；真实族名出现在 DEBUG 日志属于允许范围（需求只禁止 UI 文案）。
- **P2-8 跨 locale 排序**：`localizedStandardCompare` 未改；影响仅为多款导入的编号顺序，不影响选中值。
- **「宋体 / 圆体是否算内置」产品口径**：仍按系统字体族处理（`bundledInBuild == false`）；缺少这两款字体的 runtime 会变灰并明确回退，是否符合「内置」的字面要求需产品确认。
