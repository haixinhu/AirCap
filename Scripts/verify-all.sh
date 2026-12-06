#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
trap 'rm -f /tmp/prismshot-*.log /tmp/prismshot-*.png' EXIT

Scripts/lint-ui-invariants.sh
Scripts/test.sh

Scripts/verify-intelligence.sh
sleep 1
Scripts/verify-delay.sh
sleep 1
Scripts/verify-pin.sh
sleep 1
Scripts/verify-advanced-editor.sh
sleep 1
Scripts/verify-phaseb.sh
sleep 1
Scripts/verify-scrolling.sh
sleep 1

# Always rebuild clean non-verify production app and verify strict signature
Scripts/build-app.sh
codesign --verify --deep --strict Build/AirCap.app

printf 'All automated unit, lint, and integration checks passed.\n'
