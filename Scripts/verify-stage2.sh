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

if [ ! -f "$AIRCAP_VERIFY_DIR/prismshot-stage1-fullscreen.png" ]; then
    Scripts/verify-stage1.sh
fi

swift test
Scripts/build-app.sh

: > "$AIRCAP_VERIFY_DIR/prismshot-stage2-verification.log"
: > "$AIRCAP_VERIFY_DIR/prismshot-stage2-ui-verification.log"
Build/AirCap.app/Contents/MacOS/AirCap --editor-self-test --verify-dir "$AIRCAP_VERIFY_DIR" > Build/stage2-editor.log 2>&1
MODEL_RESULT=$(<"$AIRCAP_VERIFY_DIR/prismshot-stage2-verification.log")
if [[ "$MODEL_RESULT" != *"编辑器自动验证："* || "$MODEL_RESULT" == *"失败"* ]]; then
    printf 'Stage 2 model verification failed.\n%s\n' "$MODEL_RESULT" >&2
    exit 1
fi
if [[ ! -s "$AIRCAP_VERIFY_DIR/prismshot-stage2-annotated.png" || ! -s "$AIRCAP_VERIFY_DIR/prismshot-stage2-rotated.png" || ! -s "$AIRCAP_VERIFY_DIR/prismshot-stage2-editor.png" ]]; then
    printf 'Stage 2 model verification failed: missing output image.\n' >&2
    exit 1
fi

open -W Build/AirCap.app --args --editor-ui-test --verify-dir "$AIRCAP_VERIFY_DIR"
UI_RESULT=$(<"$AIRCAP_VERIFY_DIR/prismshot-stage2-ui-verification.log")
if [[ "$UI_RESULT" != *"标注数：1，撤销后：0，重做后：1"* || "$UI_RESULT" == *"失败"* || ! -s "$AIRCAP_VERIFY_DIR/prismshot-stage2-ui-editor.png" ]]; then
    printf 'Stage 2 canvas verification failed.\n%s\n' "$UI_RESULT" >&2
    exit 1
fi
printf 'Stage 2 automated verification passed.\n%s\n' "$UI_RESULT"
