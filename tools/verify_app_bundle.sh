#!/bin/bash
# 校验 Release .app 的框架嵌入是否完整：
# binary 通过 @rpath 引用的每个非系统 framework 都必须真实存在于 App.app/Frameworks/。
# 用于防止「模拟器能跑、侧载秒崩（Library missing）」这类打包事故。
#
# 用法: ./tools/verify_app_bundle.sh <path/to/App.app>
set -euo pipefail

APP="${1:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "用法: $0 <path/to/App.app>" >&2
  exit 2
fi

BIN_NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$APP/Info.plist")
BIN="$APP/$BIN_NAME"
FAIL=0

echo "== 检查 $APP"
echo "-- binary: $BIN_NAME"

# 1. @rpath 依赖必须能在 Frameworks/ 里找到
MISSING=$(otool -L "$BIN" | awk '/@rpath\// {print $1}' | sed 's|@rpath/||')
while read -r rel; do
  [ -z "$rel" ] && continue
  if [ ! -f "$APP/Frameworks/$rel" ]; then
    echo "   ✗ 缺失: Frameworks/$rel  (binary 引用 @rpath/$rel)"
    FAIL=1
  else
    echo "   ✓ 已嵌入: Frameworks/$rel"
  fi
done <<< "$MISSING"

# 2. 已嵌入的 framework 必须自身签名有效（码签链完整）。
#    未签名的构建产物（CODE_SIGNING_ALLOWED=NO，用于 AltStore 侧载包）跳过：
#    整个 app 都没签，AltStore 会统一重签。
if codesign -dv "$APP" >/dev/null 2>&1; then
  while IFS= read -r fw; do
    [ -z "$fw" ] && continue
    if codesign -v "$fw" 2>/dev/null; then
      echo "   ✓ 签名有效: $(basename "$fw")"
    else
      echo "   ✗ 签名无效: $(basename "$fw")"
      FAIL=1
    fi
  done < <(find "$APP/Frameworks" -maxdepth 1 -name "*.framework" -o -maxdepth 1 -name "*.dylib")
else
  echo "   – 跳过签名检查（整个 app 未签名，将由 AltStore 统一重签）"
fi

# 3. rpath 必须包含 @executable_path/Frameworks，否则即使嵌入也加载不到
if otool -l "$BIN" | grep -q "@executable_path/Frameworks"; then
  echo "   ✓ rpath 含 @executable_path/Frameworks"
else
  echo "   ✗ rpath 缺 @executable_path/Frameworks"
  FAIL=1
fi

if [ "$FAIL" -ne 0 ]; then
  echo "== 结果: FAIL —— 该 .app 侧载后会因 dyld 'Library missing' 立即闪退"
  exit 1
fi
echo "== 结果: PASS"
