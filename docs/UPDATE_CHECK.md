# 软件更新检查（Bookself iOS / Android）

产品口径与 Lietae 一致：设置里可开关；开启后打开 App 自动检查；发现新版本弹窗提示；
**同一版本只提示一次**；只提示，不下载、不安装。
软件源与发布页地址**硬编码为官方地址**，设置里不提供修改入口。

## 官方地址

| 项 | iOS | Android |
|---|---|---|
| 软件源 | `https://dkleo11.github.io/Bookself/source.json` | `https://dkleo11.github.io/Bookself-Android/source.json` |
| 发布页 | `https://github.com/dkleo11/Bookself/releases/latest` | `https://github.com/dkleo11/Bookself-Android/releases/latest` |

两个源分别托管在各自仓库的 `docs/`（GitHub Pages，`/docs` 目录）：

- iOS 源同时是 AltStore Classic 软件源，可直接在 AltStore 里添加；
- Android 源只需满足 App 自身解析，不要求 AltStore 兼容。

两端的解析逻辑都支持 iOS / Android 条目共存于同一份源（按 `bundleIdentifier` /
`androidPackageName` + `platform` 字段区分渠道，单测覆盖），实际各端只读自己的源，互不误用。

## 实现

- `Bookself/Services/UpdateLogic.swift`：纯逻辑（版本比较、一次性提示键、节流、软件源解析与渠道匹配）。
- `Bookself/Services/UpdateChecker.swift`：检查器（可注入 `UserDefaults` 与 fetch 闭包）+ `UpdateCheckLifecycle` 根视图接线（启动 / 回前台自动检查、弹窗）。官方地址是 `UpdateChecker.officialFeedURL` / `officialReleasePageURL`。
- `Bookself/Features/Settings/UpdateSettingsSection.swift`：设置 › 软件更新 分组（自动检查开关、立即检查、状态行）。
- Android 对应：`services/UpdateChecker.kt`（`UpdateLogic` / `UpdateFeed` / `UpdateChecker`，官方地址是 `OFFICIAL_FEED_URL` / `OFFICIAL_RELEASE_PAGE_URL`）、`App.kt` 的 `UpdateAlert`、`SettingsScreen.kt` 的「关于」分组、`MainActivity.onResume`。

### UserDefaults 键（与 Lietae 同名，便于同一台设备上行为一致）

| 键 | 含义 |
|---|---|
| `autoUpdateCheck` | 自动检查开关，缺省为开 |
| `updateLastCheckAt` | 上次检查时间，2 小时节流 |
| `updatePromptedVersion` | 已提示过的 `"<version>/<build>"` |

## 软件源格式（只要求被用到的字段）

```json
{
  "apps": [
    {
      "name": "Bookself",
      "bundleIdentifier": "com.leo.bookself",
      "platform": "ios",
      "versions": [
        { "version": "1.1", "buildVersion": "2", "localizedDescription": "更新说明" }
      ]
    }
  ]
}
```

- `versions[0]` 是最新版（与 AltStore 一致）。
- `version` / `buildVersion` 可以是字符串也可以是数字。
- 渠道匹配：iOS 只认 `bundleIdentifier` 且不是 Android 条目；Android 只认 `androidPackageName`
  （或显式 `platform: "android"` 的条目）。两端包名相同（都是 `com.leo.bookself`）时不会互相误用版本。
- 本机版本：iOS 用 `CFBundleShortVersionString` + `CFBundleVersion`；Android 用 `versionName` + `versionCode`。
- iOS 源要同时满足 AltStore Classic 的完整字段要求（顶层 `name` / `identifier`，app 条目的
  `developerName` / `versions[].downloadURL` / `size` / `appPermissions` 等）；Android 源只要求上面的字段。

## 判定规则

先比版本号（数值分段，`1.0` 与 `1.0.0` 视为相同），版本号相同再比构建号；
两个版本号都无法解析时才只看构建号；都不可解析一律判「没有新版」——宁可漏提示也不误报。

## 本地 mock 与验证（iOS）

DEBUG 构建可用环境变量把软件源指向本地 mock（`verify/update-mock/`，仅监听 127.0.0.1）：

```bash
cd verify/update-mock && ./serve.sh 8899
SIMCTL_CHILD_UPDATE_CHECK_SOURCE_URL=http://127.0.0.1:8899/source.json \
  xcrun simctl launch --terminate-running-process <UDID> com.leo.bookself
```

- `source.json` 给高版本（触发弹窗），`source-latest.json` 给低版本（验证「已是最新」）。
- iOS 模拟器上 ATS 放行了 `http://127.0.0.1`，不需要额外 plist 改动。
- 重置闸门：先 `simctl terminate`，再用 `/usr/libexec/PlistBuddy`（全路径）删对应键，
  然后 `xcrun simctl spawn <UDID> launchctl kickstart -k system/com.apple.cfprefsd.xpc.daemon`，最后重启 App。
  **只删 `updateLastCheckAt`（保留 `updatePromptedVersion`）验证一次性提示；两个都删只能证明重装语义。**

## 陷阱

- `UserDefaults` 写入不会立刻落到 plist 文件：读证据前先 `simctl terminate`，否则会看到「键不存在」的假象（而请求其实已经发出）。
- 自动检查在**发请求前**就写 `updateLastCheckAt`：断网也会占用 2 小时节流窗口，这是与 Lietae 一致的行为；手动检查不受影响。
- 「立即检查」遇到已提示过的版本只回文案、不再弹窗；弹窗只由根视图发出。
- 发新版本时：先把 IPA 挂上 GitHub Release，再更新 `docs/source.json`（`versions` 新条目插最前、`buildVersion` 递增），否则 AltStore 会看到更新却下载 404。