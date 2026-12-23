#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCapVerify 2>/dev/null || true
VERIFY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aircap-verify.XXXXXX")"
chmod 0700 "$VERIFY_DIR"
export AIRCAP_VERIFY_DIR="$VERIFY_DIR"
trap 'pkill -x AirCapVerify 2>/dev/null || true; rm -rf "$VERIFY_DIR"' EXIT

if [[ "${AIRCAP_SKIP_VERIFY_BUILD:-0}" != "1" ]]; then
    Scripts/build-app.sh --verify
fi
: > "$VERIFY_DIR/prismshot-delay-verification.log"
Build/AirCapVerify.app/Contents/MacOS/AirCapVerify --delay-self-test --verify-dir "$VERIFY_DIR" > Build/delay-verification.log 2>&1
RESULT=$(<"$VERIFY_DIR/prismshot-delay-verification.log")
if [[ "$RESULT" != *"到时截图通过；取消截图通过；非法延时拒绝通过"* || "$RESULT" == *"失败"* || ! -s "$VERIFY_DIR/prismshot-delay.png" ]]; then
    printf 'Delay automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Delay automated verification passed.\n%s\n' "$RESULT"
