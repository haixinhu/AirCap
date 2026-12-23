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
: > "$VERIFY_DIR/prismshot-scrolling-benchmark.log"
Build/AirCapVerify.app/Contents/MacOS/AirCapVerify --scrolling-benchmark --verify-dir "$VERIFY_DIR" > Build/scrolling-benchmark.log 2>&1
RESULT=$(<"$VERIFY_DIR/prismshot-scrolling-benchmark.log")
if [[ "$RESULT" != *"滚动长截图离线压测通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Scrolling benchmark verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Scrolling benchmark verification passed.\n%s\n' "$RESULT"
