#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

Scripts/lint-ui-invariants.sh

CACHE_ROOT="${AIRCAP_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/aircap-build-cache-$(id -u)}"
mkdir -p "$CACHE_ROOT/clang-modcache" "$CACHE_ROOT/swift-modcache" "$CACHE_ROOT/spm-cache" "$CACHE_ROOT/tmp"
chmod 0700 "$CACHE_ROOT" "$CACHE_ROOT/clang-modcache" "$CACHE_ROOT/swift-modcache" "$CACHE_ROOT/spm-cache" "$CACHE_ROOT/tmp"

CLANG_MODULE_CACHE_PATH="$CACHE_ROOT/clang-modcache" \
SWIFT_MODULECACHE_PATH="$CACHE_ROOT/swift-modcache" \
TMPDIR="$CACHE_ROOT/tmp" \
swift test --disable-sandbox --no-parallel --cache-path "$CACHE_ROOT/spm-cache" "$@"
