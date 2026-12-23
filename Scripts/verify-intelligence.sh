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
: > "$VERIFY_DIR/prismshot-intelligence-verification.log"
open -n -W Build/AirCapVerify.app --args --intelligence-self-test --verify-dir "$VERIFY_DIR"
RESULT=$(<"$VERIFY_DIR/prismshot-intelligence-verification.log")
if [[ "$RESULT" != *"OCR 自动验证通过；Translation 双向翻译与复制通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Intelligence automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Intelligence automated verification passed.\n%s\n' "$RESULT"
