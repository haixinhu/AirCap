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
: > "$VERIFY_DIR/prismshot-hdr-verification.log"
AIRCAP_HDR_PIPELINE=1 Build/AirCapVerify.app/Contents/MacOS/AirCapVerify --hdr-self-test --verify-dir "$VERIFY_DIR" > Build/hdr-verification.log 2>&1
RESULT=$(<"$VERIFY_DIR/prismshot-hdr-verification.log")
if [[ "$RESULT" != *"HDR 全管线端到端验证通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'HDR automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'HDR automated verification passed.\n%s\n' "$RESULT"
