#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

Scripts/lint-ui-invariants.sh

CLANG_MODULE_CACHE_PATH=/tmp/clang-modcache \
SWIFT_MODULECACHE_PATH=/tmp/swift-modcache \
TMPDIR=/tmp \
swift test --disable-sandbox --cache-path /tmp/spm-cache "$@"
