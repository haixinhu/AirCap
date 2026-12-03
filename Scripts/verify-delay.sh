#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x PrismShot 2>/dev/null || true
trap 'pkill -x PrismShot 2>/dev/null || true' EXIT

Scripts/build-app.sh
: > /tmp/prismshot-delay-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --delay-self-test > Build/delay-verification.log 2>&1
RESULT=$(</tmp/prismshot-delay-verification.log)
if [[ "$RESULT" != *"到时截图通过；取消截图通过；非法延时拒绝通过"* || "$RESULT" == *"失败"* || ! -s /tmp/prismshot-delay.png ]]; then
    printf 'Delay automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Delay automated verification passed.\n%s\n' "$RESULT"
