#!/bin/sh
# 独立回归测试：直接编译真实生产文件 Bookself/Features/Settings/AppIconModel.swift，
# 不需要 Xcode、不需要模拟器。改了那个文件就先跑这个。
set -e
cd "$(dirname "$0")/.."
swiftc -O Bookself/Features/Settings/AppIconModel.swift \
  AppIconLogicVerify/main.swift \
  -o /tmp/bookself-app-icon-logic-runner
exec /tmp/bookself-app-icon-logic-runner
