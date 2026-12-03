#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x PrismShot 2>/dev/null || true
trap 'pkill -x PrismShot 2>/dev/null || true' EXIT

Scripts/build-app.sh
: > /tmp/prismshot-intelligence-verification.log
open -W Build/PrismShot.app --args --intelligence-self-test
RESULT=$(</tmp/prismshot-intelligence-verification.log)
if [[ "$RESULT" != *"OCR 自动验证通过；Translation 双向翻译与复制通过；二维码识别与复制通过"* || "$RESULT" == *"失败"* ]]; then
    printf 'Intelligence automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Intelligence automated verification passed.\n%s\n' "$RESULT"
