#!/bin/bash
# 跟随 ChatGPT 启动 CodexQuota
# launchd 无法直接监听别的 app 启动，这里轮询 ChatGPT 进程，
# 一旦发现 ChatGPT 在跑且 CodexQuota 未运行，就拉起它。
APP="$HOME/Applications/CodexQuota.app"
BIN="CodexQuota.app/Contents/MacOS/CodexQuota"

while true; do
  if pgrep -x "ChatGPT" >/dev/null 2>&1; then
    if ! pgrep -f "$BIN" >/dev/null 2>&1; then
      open -a "$APP"
    fi
  fi
  sleep 5
done
