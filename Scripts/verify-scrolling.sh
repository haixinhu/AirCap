#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true
trap 'pkill -x AirCap 2>/dev/null || true; rm -f /tmp/prismshot-scrolling-benchmark.log' EXIT

Scripts/build-app.sh --verify
: > /tmp/prismshot-scrolling-benchmark.log
Build/AirCap.app/Contents/MacOS/AirCap --scrolling-benchmark > Build/scrolling-benchmark.log 2>&1
RESULT=$(</tmp/prismshot-scrolling-benchmark.log)
if [[ "$RESULT" != *"滚动长截图离线压测通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Scrolling benchmark verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Scrolling benchmark verification passed.\n%s\n' "$RESULT"
