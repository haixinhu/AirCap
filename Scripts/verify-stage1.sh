#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x PrismShot 2>/dev/null || true
trap 'pkill -x PrismShot 2>/dev/null || true' EXIT

require_result() {
    local expected="$1"
    local file="$2"
    local result
    result=$(</tmp/prismshot-stage1-verification.log)
    if [[ "$result" != *"$expected"* || "$result" == *"失败"* || "$result" == *"取消"* || ! -s "$file" ]]; then
        printf 'Stage 1 verification failed: %s\n%s\n' "$expected" "$result" >&2
        exit 1
    fi
}

swift test
Scripts/build-app.sh
xcrun swiftc Scripts/Verification/MouseDrag.swift -o Build/prismshot-mouse-drag

: > /tmp/prismshot-stage1-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --stage1-self-test > Build/stage1-fullscreen.log 2>&1
require_result "全屏截图：" /tmp/prismshot-stage1-fullscreen.png

: > /tmp/prismshot-stage1-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --area-self-test > Build/stage1-area.log 2>&1 &
AREA_PID=$!
sleep 2
Build/prismshot-mouse-drag 300 250 700 550
wait "$AREA_PID"
require_result "区域截图：800×600 px" /tmp/prismshot-stage1-area.png

: > /tmp/prismshot-stage1-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --window-self-test > Build/stage1-window.log 2>&1 &
WINDOW_PID=$!
sleep 2
Build/prismshot-mouse-drag 700 300 700 300
wait "$WINDOW_PID"
require_result " px" /tmp/prismshot-stage1-window.png

: > /tmp/prismshot-stage1-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --repeat-self-test > Build/stage1-repeat.log 2>&1
require_result "重复上次区域：800×600 px" /tmp/prismshot-stage1-repeat.png

printf 'Stage 1 automated verification passed.\n'
osascript -e 'clipboard info'
