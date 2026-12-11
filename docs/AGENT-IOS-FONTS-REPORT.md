# iOS 宋体 / 圆体改为随包内置 OFL 字体报告

- 日期：2026-12-11
- 分支：`fix/ios-fonts`（基线 `cf8b91e`；本次提交见 `git log -1`）
- 范围：只改白名单文件；未动 `ReaderFontLibrary.swift` / `BookselfApp.swift` / 视图层
- 结论：宋体、圆体不再依赖系统 Songti SC / Yuanti SC，改为随包字体文件（OFL 1.1）；
  `xcodegen generate` 后 `** TEST BUILD SUCCEEDED **`；按任务要求未运行 XCTest（模拟器留给其它任务）

## 1. 字体来源与实测

### 1.1 文件与来源

| 用途 | 随包文件 | 来源 | SHA-256 | 字节数 |
|---|---|---|---|---|
| 宋体 | `NotoSerifCJKsc-Regular.otf` | `https://github.com/notofonts/noto-cjk/raw/main/Serif/OTF/SimplifiedChinese/NotoSerifCJKsc-Regular.otf`（首选 URL，一次下载成功；备选 jsDelivr 未使用） | `2a2eae2628df83556c54018c41e20fa532c1b862c5256ae8b3f23feb918d12ca` | 24,543,080 |
| 圆体 | `ChillRoundGothic-Regular.ttf` | 复用 Android 分支文件：`/Users/leo/Desktop/.bookself-wt/android-fonts/app/src/main/assets/fonts/ChillRoundGothic-Regular.ttf`（Android `ReaderFonts.kt` 注明来自 github.com/Warren2060/ChillRoundGothic v3.750 发布） | `b73776f591bae1b64a949ff9b527614919bfff7c6987367e68e57ad0af6468cc` | 12,700,044 |
| 楷体（既有） | `LXGWWenKai-Regular.ttf` | 仓库既有随包文件，未改动 | （不变） | 25,928,940 |

许可证文本（均随包，构建产物根目录可查）：

- `Bookself/Resources/Fonts/OFL-NotoSerifCJKsc.txt`
  下载自 `https://raw.githubusercontent.com/notofonts/noto-cjk/main/Serif/LICENSE`
  （仓库根 `/LICENSE` 为 404；实际 OFL 原文在 `Serif/LICENSE`），SHA-256
  `6a73f9541c2de74158c0e7cf6b0a58ef774f5a780bf191f2d7ec9cc53efe2bf2`。
- `Bookself/Resources/Fonts/ChillRoundGothic-OFL.txt`（复用 Android 分支同一文件，SHA-256
  `bdefa7c6496762298804550255762c4532124282910e976db960b24d04665ad4`）。
- `Bookself/Resources/Fonts/OFL-LXGWWenKai.txt`（既有）。

### 1.2 name / OS/2 表实测（fontTools 4.69.1）

| 文件 | family（ID 16/1） | PostScript（ID 6） | full name（ID 4） | fsType | usWeightClass | 许可 |
|---|---|---|---|---|---|---|
| `NotoSerifCJKsc-Regular.otf` | `Noto Serif CJK SC` | `NotoSerifCJKsc-Regular` | `Noto Serif CJK SC` | 0（可嵌入） | 400 | name ID 13 = SIL OFL 1.1 |
| `ChillRoundGothic-Regular.ttf` | `Chill Round Gothic` / `寒蝉圆黑体` / `寒蟬圓黑體` | `ChillRoundGothic_Regular`（下划线） | `寒蝉圆黑体Regular` | 0（可嵌入） | 400 | name ID 13 = SIL OFL 1.1 |

注意：寒蝉圆体的 PostScript 名是 **`ChillRoundGothic_Regular`**（下划线），不是文件名里的连字符形式；代码与测试都按实测值写。

## 2. 进包方式

既有 LXGW 楷体的进包路径：`project.yml` 的 `targets.Bookself.sources: - path: Bookself`，XcodeGen
把 `Bookself/Resources/Fonts/` 下的非源码文件自动加入 `PBXResourcesBuildPhase`（中间没有额外的
`resources:` 声明）。本次照同一方式，只把文件放进 `Bookself/Resources/Fonts/`，再执行：

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-fonts
xcodegen generate
```

`project.yml` 本身无需改动；`Bookself.xcodeproj/project.pbxproj` 自动新增 4 个资源
（2 个字体 + 2 个 OFL 文本）。构建产物
`/tmp/dd-ios-fonts-bundled/Build/Products/Debug-iphonesimulator/Bookself.app/` 根目录实测存在：

```
ChillRoundGothic-Regular.ttf
NotoSerifCJKsc-Regular.otf
LXGWWenKai-Regular.ttf
ChillRoundGothic-OFL.txt
OFL-NotoSerifCJKsc.txt
OFL-LXGWWenKai.txt
```

包内字体 SHA-256 与源文件逐字节一致（已用 `shasum -a 256` 对比）。

## 3. 代码改动

### `Bookself/Services/ReaderFontCatalog.swift`

- `songti`：`bundledInBuild = true`；`regularNames` 首选 `NotoSerifCJKsc-Regular`，系统
  `STSongti-SC-Regular` / `SongtiSC-Regular` 仅作额外 fallback；`boldNames` 先系统粗体、
  最后回退随包常规体；`menuLabel` = 「宋体（思源宋体 SC）」，`detail` = 「内置思源宋体 SC（OFL 1.1）」。
- `yuanti`：`bundledInBuild = true`；`regularNames` 首选 `ChillRoundGothic_Regular`，系统
  `STYuanti-SC-Regular` / `YuantiSC-Regular` 仅作额外 fallback；`menuLabel` = 「圆体（寒蝉圆体）」，
  `detail` = 「内置寒蝉圆体（OFL 1.1）」。
- `options` 首次访问时调用 `BundledFontRegistry.ensureRegistered()`：目录是启动扫描
  （`ReaderFontLibrary.registerInstalledFonts → scanLocked`）、字体菜单、测试共同的最早入口，
  保证随包字体在任何渲染之前完成登记。登记幂等，重复调用复用缓存。

### `Bookself/Services/ReaderFontFace.swift`

- 新增 `BundledFontAsset` 与 `BundledFontRegistry`（与 `BookselfApp.BundledFonts` 的 LXGW 登记同一
  `CTFontManagerRegisterFontsForURL(.process)` 口径），覆盖楷体 / 宋体 / 圆体三份资源，名字全部取自
  上面实测的 name 表。
- 单份登记流程：定位包内 URL（兼容根目录与 `Fonts/` 子目录）→ CoreText 注册（容忍 105/305 重复注册）
  → **按 PostScript 名严格核对真字形**，并要求族名严格命中文件声明的族名（占位字体的族名就是被请求的
  PostScript 名，会多出 `Regular` 尾巴，因此能被拆穿）。
- 失败不抛错、不崩：返回 `Registration(isRegistered:false, failureReason:…)` 并写 NSLog；解析链继续用
  `regularNames` 里的系统字体作为 fallback，界面显示回退原因。资源缺失时的原因形如
  「App 包内缺少 X（资源没有打进构建）」（测试已覆盖）。

### `BookselfTests/ReaderFontLibraryTests.swift`

- `testSongtiAndYuantiRemainSelectableBuiltIns` 改为**强断言**：`bundledInBuild == true`、`detail` 与
  PostScript 名正确、随包登记成功、按 PostScript 名可解析、渲染 plan 非 fallback 且 `fontName` 为随包
  字体名、`fontName` 不等于系统默认字体。**删除系统字体探测与 `XCTSkip`**，不再依赖运行环境。
- 新增 `testBundledFontAssetsAndLicensesAreInTheBuild`：两份字体与两份 OFL 文本都在 App 包里；重新解析
  name 表核对 family / PostScript / fsType / OFL 声明。
- 新增 `testBundledFontsRegisterAndRenderPlanIsNotFallback`：三份随包字体登记全部成功；CoreText 与
  `UIFont` 都能按 PostScript 名取到真字体；宋体 / 圆体的 `resolve` 非 fallback。
- 新增 `testMissingBundledFontAssetFallsBackWithReason`：资源缺失时返回明确原因而非崩溃 / 假可用。

## 4. 验证

```bash
cd /Users/leo/Desktop/.bookself-wt/ios-fonts
xcodegen generate
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/dd-ios-fonts-bundled build-for-testing CODE_SIGNING_ALLOWED=NO
```

结果：`** TEST BUILD SUCCEEDED **`；App 与 `BookselfTests` 均编译链接通过，无 warning / error。
按任务约束**未运行 `xcodebuild test`**（模拟器留给其它任务），因此测试只做到编译验证，运行时结果以
其它任务的全量测试为准。

## 5. 体积

- 两份新字体未压缩合计 **37,243,124 字节 ≈ 35.5 MiB**。
- 以 `zip -9` 实测压缩率估算 IPA 增量：Noto 20,011,032 + Chill 6,412,783 =
  **26,423,815 字节 ≈ 25.2 MiB**（IPA 使用 deflate，量级一致）。
- 调试产物 `Bookself.app` 当前 121 MB（含 3 份字体 + XCTest 插件），Release IPA 会明显更小。

## 6. 已知限制

- `ReaderFontLibrary.resolve` 的 `source` 判定在 `ReaderFontLibrary.swift`（不在本次白名单）里按
  `name.hasPrefix("LXGWWenKai")` 区分随包 / 系统字体，因此随包宋体 / 圆体会被标成「系统字体族」。
  字体文件、`detail`、渲染结果都是正确的；如要修正来源文案，需要另开改动修改该文件。
- 未运行 XCTest：`testSongtiAndYuantiRemainSelectableBuiltIns` 已无 `XCTSkip`，若运行时失败即为真实
  回归（而不是环境缺字体），这正是本次改造的目的。
- 登记触发点在 `ReaderFontCatalog.options` 首次访问；`BookselfApp.swift` 未改，启动时
  `ReaderFontLibrary.shared.registerInstalledFonts()` 必然先经过该目录，实际路径已覆盖。
