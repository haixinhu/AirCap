#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x PrismShot 2>/dev/null || true
trap 'pkill -x PrismShot 2>/dev/null || true' EXIT

if [ ! -f /tmp/prismshot-stage1-fullscreen.png ]; then
    Scripts/verify-stage1.sh
fi

swift test
Scripts/build-app.sh

: > /tmp/prismshot-stage2-verification.log
: > /tmp/prismshot-stage2-ui-verification.log
Build/PrismShot.app/Contents/MacOS/PrismShot --editor-self-test > Build/stage2-editor.log 2>&1
MODEL_RESULT=$(</tmp/prismshot-stage2-verification.log)
if [[ "$MODEL_RESULT" != *"编辑器自动验证："* || "$MODEL_RESULT" == *"失败"* ]]; then
    printf 'Stage 2 model verification failed.\n%s\n' "$MODEL_RESULT" >&2
    exit 1
fi
if [[ ! -s /tmp/prismshot-stage2-annotated.png || ! -s /tmp/prismshot-stage2-rotated.png || ! -s /tmp/prismshot-stage2-editor.png ]]; then
    printf 'Stage 2 model verification failed: missing output image.\n' >&2
    exit 1
fi

open -W Build/PrismShot.app --args --editor-ui-test
UI_RESULT=$(</tmp/prismshot-stage2-ui-verification.log)
if [[ "$UI_RESULT" != *"标注数：1，撤销后：0，重做后：1"* || "$UI_RESULT" == *"失败"* || ! -s /tmp/prismshot-stage2-ui-editor.png ]]; then
    printf 'Stage 2 canvas verification failed.\n%s\n' "$UI_RESULT" >&2
    exit 1
fi
printf 'Stage 2 automated verification passed.\n%s\n' "$UI_RESULT"
