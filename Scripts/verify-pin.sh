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
: > "$VERIFY_DIR/prismshot-pin-verification.log"
Build/AirCapVerify.app/Contents/MacOS/AirCapVerify --pin-self-test --verify-dir "$VERIFY_DIR" > Build/pin-verification.log 2>&1
RESULT=$(<"$VERIFY_DIR/prismshot-pin-verification.log")
if [[ "$RESULT" != *"置顶创建与可见性通过；跨桌面属性通过；缩放上下限通过；透明度与关闭通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Pin automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Pin automated verification passed.\n%s\n' "$RESULT"
