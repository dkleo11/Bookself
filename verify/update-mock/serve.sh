#!/bin/bash
# 本地 mock 软件源：只监听 127.0.0.1，用于模拟器验证更新检查。
# 用法：./serve.sh [port]   请求日志输出到同目录 server.log
set -euo pipefail
cd "$(dirname "$0")"
PORT="${1:-8899}"
python3 -m http.server "$PORT" --bind 127.0.0.1 > "server.log" 2>&1
