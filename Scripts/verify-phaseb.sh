#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true
trap 'pkill -x AirCap 2>/dev/null || true; rm -f /tmp/prismshot-phaseb-verification.log /tmp/prismshot-phaseb-handoff.png' EXIT

Scripts/build-app.sh --verify
: > /tmp/prismshot-phaseb-verification.log
open -W Build/AirCap.app --args --phaseb-self-test
RESULT=$(</tmp/prismshot-phaseb-verification.log)
if [[ "$RESULT" != *"阶段 B 自动化验收通过"* || "$RESULT" == *"失败"* || ! -s /tmp/prismshot-phaseb-handoff.png ]]; then
    printf 'Phase B automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Phase B automated verification passed.\n%s\n' "$RESULT"
