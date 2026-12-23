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
: > "$VERIFY_DIR/prismshot-advanced-editor-verification.log"
open -n -W Build/AirCapVerify.app --args --advanced-editor-self-test --verify-dir "$VERIFY_DIR"
RESULT=$(<"$VERIFY_DIR/prismshot-advanced-editor-verification.log")
if [[ "$RESULT" != *"文本原位编辑通过；8 向缩放通过；自由画笔通过；步骤编号通过；模糊打码通过；放大镜通过；聚光灯暗度通过；Backdrop 开关与导出通过"* || "$RESULT" == *"失败"* || ! -s "$VERIFY_DIR/prismshot-advanced-editor.png" ]]; then
    printf 'Advanced editor automated verification failed.\n%s\n' "$RESULT" >&2
    exit 1
fi
printf 'Advanced editor automated verification passed.\n%s\n' "$RESULT"
