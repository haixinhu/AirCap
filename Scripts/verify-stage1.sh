#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true

OWNED_VERIFY_DIR=0
if [[ -z "${AIRCAP_VERIFY_DIR:-}" ]]; then
    AIRCAP_VERIFY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aircap-verify.XXXXXX")"
    chmod 0700 "$AIRCAP_VERIFY_DIR"
    export AIRCAP_VERIFY_DIR
    OWNED_VERIFY_DIR=1
fi
cleanup() {
    pkill -x AirCap 2>/dev/null || true
    if [[ "$OWNED_VERIFY_DIR" -eq 1 ]]; then
        rm -rf "$AIRCAP_VERIFY_DIR"
    fi
}
trap cleanup EXIT

require_result() {
    local expected="$1"
    local file="$2"
    local result
    result=$(<"$AIRCAP_VERIFY_DIR/prismshot-stage1-verification.log")
    if [[ "$result" != *"$expected"* || "$result" == *"失败"* || "$result" == *"取消"* || ! -s "$file" ]]; then
        printf 'Stage 1 verification failed: %s\n%s\n' "$expected" "$result" >&2
        exit 1
    fi
}

swift test
Scripts/build-app.sh
xcrun swiftc Scripts/Verification/MouseDrag.swift -o Build/prismshot-mouse-drag

: > "$AIRCAP_VERIFY_DIR/prismshot-stage1-verification.log"
Build/AirCap.app/Contents/MacOS/AirCap --stage1-self-test --verify-dir "$AIRCAP_VERIFY_DIR" > Build/stage1-fullscreen.log 2>&1
require_result "全屏截图：" "$AIRCAP_VERIFY_DIR/prismshot-stage1-fullscreen.png"

: > "$AIRCAP_VERIFY_DIR/prismshot-stage1-verification.log"
Build/AirCap.app/Contents/MacOS/AirCap --area-self-test --verify-dir "$AIRCAP_VERIFY_DIR" > Build/stage1-area.log 2>&1 &
AREA_PID=$!
sleep 2
Build/prismshot-mouse-drag 300 250 700 550
wait "$AREA_PID"
require_result "区域截图：800×600 px" "$AIRCAP_VERIFY_DIR/prismshot-stage1-area.png"

: > "$AIRCAP_VERIFY_DIR/prismshot-stage1-verification.log"
Build/AirCap.app/Contents/MacOS/AirCap --window-self-test --verify-dir "$AIRCAP_VERIFY_DIR" > Build/stage1-window.log 2>&1 &
WINDOW_PID=$!
sleep 2
Build/prismshot-mouse-drag 700 300 700 300
wait "$WINDOW_PID"
require_result " px" "$AIRCAP_VERIFY_DIR/prismshot-stage1-window.png"

: > "$AIRCAP_VERIFY_DIR/prismshot-stage1-verification.log"
Build/AirCap.app/Contents/MacOS/AirCap --repeat-self-test --verify-dir "$AIRCAP_VERIFY_DIR" > Build/stage1-repeat.log 2>&1
require_result "重复上次区域：800×600 px" "$AIRCAP_VERIFY_DIR/prismshot-stage1-repeat.png"

printf 'Stage 1 automated verification passed.\n'
osascript -e 'clipboard info'
