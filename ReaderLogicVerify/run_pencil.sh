#!/bin/sh
# Apple Pencil 划线高亮的独立回归：直接编译两份生产纯逻辑文件 + 合成轨迹用例。
# 不需要模拟器、不需要 Xcode。改了分类器 / 命中器就先跑这个。
#
#   ./ReaderLogicVerify/run_pencil.sh
set -e
cd "$(dirname "$0")/.."
swiftc -O \
  Bookself/Features/Reader/PencilStrokeClassifier.swift \
  Bookself/Features/Reader/PencilTextHitTester.swift \
  Bookself/Features/Reader/PencilPreviewInvalidation.swift \
  ReaderLogicVerify/PencilRunner/main.swift \
  -o /tmp/bookself-pencil-logic-runner
exec /tmp/bookself-pencil-logic-runner
