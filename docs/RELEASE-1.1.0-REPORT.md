# Bookself iOS 1.1.0 发布报告

- 日期：2026-12-10（CST）
- 工作区：`/Users/leo/Desktop/Bookself`（`main`）
- 环境：macOS 15.7.5 / Xcode 26.3 / xcodegen（`project.yml` 生成工程）
- 结论：**1.1.0 已发布**——版本号升到 1.1.0 (4)、未签名 Release IPA 已上传 GitHub Release、AltStore 源与 8 张截图已在 Pages 上线并逐项验证可达。

## 1. 版本

| 项 | 值 |
|---|---|
| `project.yml` | `MARKETING_VERSION: "1.1.0"`、`CURRENT_PROJECT_VERSION: "4"` |
| 构建产物 `Info.plist` | `CFBundleShortVersionString=1.1.0`、`CFBundleVersion=4`、`CFBundleIdentifier=com.leo.bookself` |
| IPA 内 `Payload/Bookself.app/Info.plist` | 同上（从 IPA 解出后 PlistBuddy 复读一致） |

`xcodegen generate` 已重写 `Bookself.xcodeproj/project.pbxproj`（预期行为）。

## 2. 构建与打包

```bash
xcodebuild -project Bookself.xcodeproj -scheme Bookself -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath DerivedDataRel110 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

| 项 | 结果 |
|---|---|
| 结果 | `** BUILD SUCCEEDED **`，退出码 0，日志 0 个 `error:`（`/tmp/bookself_rel110_build.log`） |
| 产物 | `DerivedDataRel110/Build/Products/Release-iphoneos/Bookself.app` |
| 主二进制 sha256 | `36ed855e7ab3cb1cd87bb2a92da10b178b0744f68d569ba7566e4cf12cf5d059` |
| IPA | `Bookself-1.1.0.ipa`（`zip -qry`，`Payload/` 根） |
| IPA 字节数 | **17,851,817** |
| IPA sha256 | `e3633842a3f60417932459bd4811c5c383041321fc092c2a624e77e2be87b126` |

### IPA 结构验证

- `unzip -l` 中 `_CodeSignature` 条目数 = **0**；`Bookself.app` 目录下无 `_CodeSignature` → 未签名，符合 AltStore 重签要求。
- `Payload/Bookself.app/Frameworks/AMSMB2.framework/AMSMB2`（1,195,744 B）已嵌入，`Frameworks/` 非空（1.0.1 修过的 dyld 崩溃点不会复发）。
- 19 个条目，含 `Info.plist`、`PkgInfo`、`Assets.car`、字体与图标资源。

## 3. GitHub Release

- Tag / URL：`v1.1.0` → https://github.com/dkleo11/Bookself/releases/tag/v1.1.0
- 标题：`Bookself 1.1.0`，正文来自 `RELEASE_NOTES_1.1.0.md`（`--notes-file`）
- 状态：`isDraft=false`（`gh release create` 一次成功，未走 draft/upload 重试路径）
- 资产核对（`gh release view v1.1.0 --json isDraft,assets`）：

| 资产 | state | size | 本地 `stat -f%z` |
|---|---|---|---|
| `Bookself-1.1.0.ipa` | uploaded | 17,851,817 | 17,851,817 ✅ |

- `curl -sIL` 该 downloadURL：`HTTP 200`，`content-length: 17851817`。

## 4. AltStore 源（`docs/source.json`）

- `apps[0].versions` **最前面**插入 1.1.0 条目：`version=1.1.0`、`buildVersion="4"`、`date=2026-12-10`、`size=17851817`（精确字节）、`minOSVersion="17.0"`、`downloadURL` 指向 v1.1.0 资产。数组顺序 = 最新在前，`UpdateChecker` 与 AltStore 都读 `versions[0]`。
- `apps[0].screenshots` 新增嵌套对象 `{iphone: [4], ipad: [4]}`，每项为 `{imageURL, width, height}`（非裸 URL），路径 `https://dkleo11.github.io/Bookself/screenshots-1.1/`。
- 顶层 `news` 最前面插入 `{title:"Bookself 1.1.0", identifier:"bookself-1-1-release", notify:true, appID:"com.leo.bookself", url:…/tag/v1.1.0}`（`identifier` 唯一，缺了会解析失败）。
- `docs/index.html`：副标题加 `· 1.1.0`，「本次更新」改为 1.1.0 七条，并新增截图区（引用 `screenshots-1.1/`）。

### 上线与验证（Pages）

| 检查 | 结果 |
|---|---|
| `curl -sL .../source.json \| jq '.apps[0].versions[0].version'` | `1.1.0`（轮询到第 6 次，约 75s 后生效） |
| `index.html` | `200`，正文含「本次更新 · 1.1.0」 |
| 8 张截图 URL | 全部 `200`（iphone-00..03、ipad-00..03） |
| 每个 `imageURL` 的 `width/height` vs 远端实际像素（sips） | 8/8 一致：iPhone 1206×2622、iPad 2064×2752 |
| `downloadURL` | `200`，下载字节数 17,851,817 == `source.json.size` == 本地字节数 |
| `gh api .../pages/builds/latest` | `built`（43s） |

> 过程记录：docs 推送后两次 Pages 构建返回 `errored / Page build failed / duration 0`，但内容已可访问；`POST /pages/builds` 手动重建后为 `built`。属 Pages 侧瞬时失败，非仓库内容问题。

## 5. 提交

| commit | 说明 |
|---|---|
| `f12d825` | `Bookself 1.1.0：Apple Pencil 划线高亮、双端同步重构、官方玻璃与阅读器修复`（140 个文件，含源码/测试/报告/截图） |
| `9e0da10` | `docs: 源更新到 1.1.0（新增版本、8 张截图与 news），信息页同步 1.1.0` |

`DerivedDataRel110/` 与 `*.ipa` 由 `.gitignore` 挡住，未入库（`git status` 无二者）。

## 6. 遗留事项

1. **Apple Pencil 真机未验证**：划线判定在模拟器上用合成触摸事件覆盖（单行/反向/多行/跳行/画圈/打勾/越界/翻页中断/图片占位），压感、笔迹延迟、掌托抑制需真机 iPad + Pencil 复核。
2. **iOS 17 / 18 玻璃观感仅编译验证**：官方玻璃材质只在 iOS 26 模拟器上看过效果。
3. **iPad 双页横屏未重新截图核对**：本轮截图套图为竖屏 4 张。
4. **3 分钟被动同步周期未等满一轮实测**：验证了前台启动即时拉取与 180s 循环代码路径，未连续观察第二次定时触发。
5. 首次连服务器的全量同步仍需 2–3 分钟（逐本读 records），属已知行为，已写进更新说明的「建议留意」。
