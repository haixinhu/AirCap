#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x PrismShot 2>/dev/null || true
trap 'pkill -x PrismShot 2>/dev/null || true' EXIT

Scripts/build-app.sh
: > /tmp/prismshot-pin-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --pin-self-test > Build/pin-verification.log 2>&1
RESULT=$(</tmp/prismshot-pin-verification.log)
if [[ "$RESULT" != *"置顶创建与可见性通过；跨桌面属性通过；缩放上下限通过；透明度与关闭通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Pin automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Pin automated verification passed.\n%s\n' "$RESULT"
