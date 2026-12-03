#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

Scripts/verify-stage1.sh
Scripts/verify-stage2.sh
Scripts/verify-intelligence.sh
Scripts/verify-delay.sh
Scripts/verify-pin.sh
Scripts/verify-advanced-editor.sh
Scripts/verify-phaseb.sh

printf 'All automated unit and integration checks passed.\n'
