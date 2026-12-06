#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
pkill -x AirCap 2>/dev/null || true
trap 'pkill -x AirCap 2>/dev/null || true; rm -f /tmp/prismshot-advanced-editor-verification.log /tmp/prismshot-advanced-editor.png' EXIT

Scripts/build-app.sh --verify
: > /tmp/prismshot-advanced-editor-verification.log
open -W Build/AirCap.app --args --advanced-editor-self-test
RESULT=$(</tmp/prismshot-advanced-editor-verification.log)
if [[ "$RESULT" != *"文本原位编辑通过；8 向缩放通过；自由画笔通过；步骤编号通过；模糊打码通过；放大镜通过；聚光灯暗度通过；Backdrop 开关与导出通过"* || "$RESULT" == *"失败"* || ! -s /tmp/prismshot-advanced-editor.png ]]; then
    printf 'Advanced editor automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Advanced editor automated verification passed.\n%s\n' "$RESULT"
