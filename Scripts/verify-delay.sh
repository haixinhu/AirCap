#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true
trap 'pkill -x AirCap 2>/dev/null || true; rm -f /tmp/prismshot-delay-verification.log /tmp/prismshot-delay.png' EXIT

Scripts/build-app.sh --verify
: > /tmp/prismshot-delay-verification.log
Build/AirCap.app/Contents/MacOS/AirCap --delay-self-test > Build/delay-verification.log 2>&1
RESULT=$(</tmp/prismshot-delay-verification.log)
if [[ "$RESULT" != *"到时截图通过；取消截图通过；非法延时拒绝通过"* || "$RESULT" == *"失败"* || ! -s /tmp/prismshot-delay.png ]]; then
    printf 'Delay automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Delay automated verification passed.\n%s\n' "$RESULT"
