#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

fail=0
ban_pattern() {
    local desc="$1"
    local pattern="$2"
    shift 2
    local matches
    matches=$(grep -rnE "$pattern" "$@" 2>/dev/null || true)
    if [[ -n "$matches" ]]; then
        printf '[LINT FAIL] %s:\n%s\n' "$desc" "$matches" >&2
        fail=1
    fi
}

# 1. Unified native / Liquid Glass UI controls (no segmented picker, gray Stepper, bordered bar buttons, raw sliders, HoverMenuRow, or NSColorPanel)
ban_pattern "Disallowed .pickerStyle(.segmented) in Sources" '\.pickerStyle\(\.segmented\)' Sources
ban_pattern "Disallowed gray Stepper( in Sources (use LiquidGlassCounterStepper)" '\bStepper\(' Sources
ban_pattern "Disallowed .buttonStyle(.bordered) in accessory/floating bars" '\.buttonStyle\(\.bordered\)' \
    Sources/AirCapCore/EditorView.swift \
    Sources/AirCapCore/AnnotationAttributesBar.swift \
    Sources/IntelligenceOverlayKit/SharedIntelligenceUI.swift \
    Sources/AirCapCore/InlineSelectionToolbar.swift
ban_pattern "Disallowed raw Slider( outside LiquidGlassStyles.swift (use LiquidGlassCompactSlider)" '\bSlider\(' \
    Sources/AirCapCore/EditorView.swift \
    Sources/AirCapCore/AnnotationAttributesBar.swift \
    Sources/AirCapCore/InlineSelectionToolbar.swift \
    Sources/IntelligenceOverlayKit/SharedIntelligenceUI.swift \
    Sources/OutputAndCloudKit/PinnedWindowManager.swift
ban_pattern "Disallowed HoverMenuRow or NSColorPanel in Sources" 'HoverMenuRow|NSColorPanel' Sources

# 2. Toolbar items must stay independent via ToolbarItemGroup + ToolbarSpacer
if grep -nE 'ToolbarItem\(' Sources/AirCapCore/EditorView.swift | grep -v 'placement: \.confirmationAction' >/dev/null 2>&1; then
    printf '[LINT FAIL] EditorView.swift uses non-confirmation ToolbarItem( instead of ToolbarItemGroup\n' >&2
    fail=1
fi

# 3. Unified Text Intelligence flow (no legacy split/duplicate controls)
ban_pattern "Disallowed legacy intelligence symbols (eye.slash, photo.on.rectangle, finishQuickOCR)" \
    'eye\.slash|photo\.on\.rectangle|finishQuickOCR' \
    Sources/IntelligenceOverlayKit/SharedIntelligenceUI.swift \
    Sources/AirCapCore/EditorView.swift \
    Sources/AirCapCore/InlineSelectionToolbar.swift \
    Sources/AirCapCore/CaptureSessionController.swift

# 4. Menu items must use native keyEquivalent / keyboardShortcut, not glyphs embedded in titles
if grep -rnE '(hotKeyMenuButton|Label|Button)\([^)]*[⌘⌥⌃]' Sources/AirCapCore/AirCapAppRuntime.swift >/dev/null 2>&1; then
    printf '[LINT FAIL] Hardcoded modifier glyphs found in AirCapAppRuntime menu item titles\n' >&2
    fail=1
fi

# 5. Relative links in README.md must resolve to existing files
if [[ -f README.md ]]; then
    while IFS= read -r target; do
        target="${target%%#*}"
        if [[ -n "$target" && "$target" != http* && ! -e "$target" ]]; then
            printf '[LINT FAIL] Broken relative link in README.md: %s\n' "$target" >&2
            fail=1
        fi
    done < <(grep -oE '\]\([^)]+\)' README.md | sed -E 's/^\]\((.*)\)$/\1/' || true)
fi

# 6. Ban duplicated 3-way shape kind predicates (centralize on AnnotationKind instead)
dup_shape=$( (grep -rnE '\.rectangle.*\|\|.*\.ellipse.*\|\|.*\.arrow' Sources 2>/dev/null || true) | wc -l | tr -d ' ' )
if [[ "${dup_shape:-0}" -ge 2 ]]; then
    printf '[LINT FAIL] Duplicated 3-way shape predicate (.rectangle || .ellipse || .arrow) found %s times; centralize on AnnotationKind.\n' "$dup_shape" >&2
    fail=1
fi

# 7. No stray verify_ui or PNG artifacts inside Sources/ or Tests/
stray=$(find Sources Tests -maxdepth 4 \( -name "*.png" -o -name "verify_ui*" \) 2>/dev/null || true)
if [[ -n "$stray" ]]; then
    printf '[LINT FAIL] Stray UI verification artifacts inside Sources/ or Tests/:\n%s\n' "$stray" >&2
    fail=1
fi

# 8. No shared /tmp/prismshot- paths in Sources, Verification, or Scripts (use 0700 isolated AIRCAP_VERIFY_DIR)
tmp_matches=$(grep -rnE '/tmp/prismshot-' Sources Verification Scripts 2>/dev/null | grep -v '^Scripts/lint-ui-invariants\.sh:' || true)
if [[ -n "$tmp_matches" ]]; then
    printf '[LINT FAIL] Disallowed shared /tmp/prismshot- path (use 0700 AIRCAP_VERIFY_DIR):\n%s\n' "$tmp_matches" >&2
    fail=1
fi

# 9. Liquid Glass HIG guardrails: no .glassEffect/.buttonStyle(.glass) in form/onboarding/read-only cards, no nested glass in countdown/crop pills, no verbose delayed hint or window shadow badge
ban_pattern "Disallowed .glassEffect or .buttonStyle(.glass in Settings/Onboarding/Inspector" \
    '\.glassEffect\(|\.buttonStyle\(\.glass' \
    Sources/AirCapCore/PreferencesView.swift \
    Sources/AirCapCore/PermissionOnboardingWindowController.swift \
    Sources/IntelligenceOverlayKit/TranslationInspectorPanelController.swift
ban_pattern "Disallowed nested .buttonStyle(.glass inside CountdownHUD" \
    '\.buttonStyle\(\.glass' \
    Sources/CaptureKitEngine/DelayedCaptureCoordinator.swift
ban_pattern "Disallowed legacy verbose delayed hint or window shadow badge" \
    'DelayedModeHintGlassView|WindowShadowBadgeGlassView' \
    Sources/AirCapCore/CaptureSessionController.swift
if grep -nE '\.buttonStyle\(\.glass' Sources/AirCapCore/EditorView.swift | grep -v '96:' | grep -v 'tint(copyFeedback' >/dev/null 2>&1; then
    # Allow only the standalone top-right confirmationAction button
    if grep -nE '\.buttonStyle\(\.glass\)' Sources/AirCapCore/EditorView.swift >/dev/null 2>&1; then
        printf '[LINT FAIL] Disallowed nested .buttonStyle(.glass) in EditorView.swift\n' >&2
        fail=1
    fi
fi

# 10. Architectural ratchet: Step 0+1 guardrails (no @Published regression in EditorStore, no dead overlay mirrors, cap static caches & test hooks)
ban_pattern "Disallowed @Published in EditorStore.swift (use @Observable slices)" \
    '@Published' \
    Sources/AirCapCore/EditorStore.swift
ban_pattern "Disallowed legacy EditorOverlayUIState or isSyncing re-entrancy guards in Sources" \
    'EditorOverlayUIState|isSyncingOverlayMode|isSyncingSelection' \
    Sources
static_cache_count=$( (grep -rnE 'static (let|var) [A-Za-z0-9_]*(Cache|cache|cacheLock)\b' Sources 2>/dev/null || true) | wc -l | tr -d ' ' )
if [[ "${static_cache_count:-0}" -gt 3 ]]; then
    printf '[LINT FAIL] Global static cache count regressed: %s (ratchet max: 3 — only stateless SessionCacheScope computed accessors allowed)\n' "$static_cache_count" >&2
    fail=1
fi
stored_static_cache_count=$( (grep -rnE 'static (let|var) [A-Za-z0-9_]*(Cache|cache|cacheLock)\b[^\{]*=' Sources 2>/dev/null || true) | wc -l | tr -d ' ' )
if [[ "${stored_static_cache_count:-0}" -gt 0 ]]; then
    printf '[LINT FAIL] Stored global static cache count regressed: %s (ratchet max: 0 — route all caches through SessionCacheScope)\n' "$stored_static_cache_count" >&2
    fail=1
fi
test_hook_count=$( (grep -rnE 'ForTesting|ForVerification|verificationCanvas|--[a-z-]+-test' Sources 2>/dev/null || true) | wc -l | tr -d ' ' )
if [[ "${test_hook_count:-0}" -gt 57 ]]; then
    printf '[LINT FAIL] Production test/verification hook count regressed: %s (ratchet max: 57)\n' "$test_hook_count" >&2
    fail=1
fi

# 11. Step 2 unified canvas ratchet: no duplicated interaction/overlay controllers or helpers in AreaSelectionView/EditorCanvasView
ban_pattern "Disallowed duplicated interaction/overlay controller or helper in AreaSelectionView/EditorCanvasView (use UnifiedAnnotationCanvasController)" \
    'CanvasInteractionEngine\(|InlineTextSession\(|LiveTextOverlayController\(|TranslationInspectorPanelController\(|ImageAnalysisOverlayViewDelegate|TranslationHoverHelper\.|CanvasNudgeKeyHelper\.' \
    Sources/AirCapCore/AreaSelectionView.swift \
    Sources/AirCapCore/EditorCanvasView.swift
area_loc=$(wc -l < Sources/AirCapCore/AreaSelectionView.swift | tr -d ' ')
editor_canvas_loc=$(wc -l < Sources/AirCapCore/EditorCanvasView.swift | tr -d ' ')
if [[ "${area_loc:-0}" -gt 620 ]]; then
    printf '[LINT FAIL] AreaSelectionView.swift LOC regressed: %s (ratchet max: 620)\n' "$area_loc" >&2
    fail=1
fi
if [[ "${editor_canvas_loc:-0}" -gt 620 ]]; then
    printf '[LINT FAIL] EditorCanvasView.swift LOC regressed: %s (ratchet max: 620)\n' "$editor_canvas_loc" >&2
    fail=1
fi

# 12. Step 4 HDRPolicy + module split ratchet: ban HDRFeatureFlags. outside HDRPipelineContracts.swift, keep OutputAndCloudKit free of translation/intelligence files & imports
hdr_flag_refs=$(grep -rnE 'HDRFeatureFlags\.' Sources 2>/dev/null | grep -v '^Sources/CoreFoundationKit/HDRPipelineContracts\.swift:' || true)
if [[ -n "$hdr_flag_refs" ]]; then
    printf '[LINT FAIL] Disallowed HDRFeatureFlags. outside HDRPipelineContracts.swift (use HDRPolicy.current / HDRPolicy.withKillSwitch):\n%s\n' "$hdr_flag_refs" >&2
    fail=1
fi
output_intel_files=$(find Sources/OutputAndCloudKit -maxdepth 2 -type f \( -name '*Translation*' -o -name '*Intelligence*' \) 2>/dev/null || true)
if [[ -n "$output_intel_files" ]]; then
    printf '[LINT FAIL] Translation/Intelligence files must live in Sources/IntelligenceOverlayKit, not Sources/OutputAndCloudKit:\n%s\n' "$output_intel_files" >&2
    fail=1
fi
ban_pattern "Disallowed TranslationKit/VisionIntelKit/IntelligenceOverlayKit import in OutputAndCloudKit" \
    '^import (TranslationKit|VisionIntelKit|IntelligenceOverlayKit)\b' \
    Sources/OutputAndCloudKit

# 13. Step 5 typed-annotation & renderer split ratchet: every .swift file in Sources/AnnotationEditorKit/ <= 650 LOC
for annotation_file in Sources/AnnotationEditorKit/*.swift; do
    annotation_loc=$(wc -l < "$annotation_file" | tr -d ' ')
    if [[ "${annotation_loc:-0}" -gt 650 ]]; then
        printf '[LINT FAIL] %s LOC regressed: %s (ratchet max: 650)\n' "$annotation_file" "$annotation_loc" >&2
        fail=1
    fi
done

if [[ "$fail" -ne 0 ]]; then
    exit 1
fi
printf '[lint] UI and architecture invariants passed.\n'
