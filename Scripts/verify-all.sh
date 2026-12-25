#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

Scripts/lint-ui-invariants.sh
Scripts/test.sh

# Build and sign AirCapVerify.app once, then reuse across all integration scripts
Scripts/build-app.sh --verify
codesign --verify --deep --strict Build/AirCapVerify.app

AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-intelligence.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-delay.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-pin.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-advanced-editor.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-phaseb.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-scrolling.sh
sleep 1
AIRCAP_SKIP_VERIFY_BUILD=1 Scripts/verify-hdr.sh
sleep 1

# Always rebuild clean non-verify production app and verify strict signature
Scripts/build-app.sh
codesign --verify --deep --strict Build/AirCap.app

printf 'All automated unit, lint, and integration checks passed.\n'
