#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true
trap 'pkill -x AirCap 2>/dev/null || true; rm -f /tmp/prismshot-pin-verification.log' EXIT

Scripts/build-app.sh --verify
: > /tmp/prismshot-pin-verification.log
Build/AirCap.app/Contents/MacOS/AirCap --pin-self-test > Build/pin-verification.log 2>&1
RESULT=$(</tmp/prismshot-pin-verification.log)
if [[ "$RESULT" != *"置顶创建与可见性通过；跨桌面属性通过；缩放上下限通过；透明度与关闭通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Pin automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Pin automated verification passed.\n%s\n' "$RESULT"
