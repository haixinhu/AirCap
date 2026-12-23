#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SUITE="all"
INCLUDE_STREAMING=0
SAVE_NAME=""
COMPARE_PATH=""
SKIP_BUILD=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --suite)
            SUITE="$2"
            shift 2
            ;;
        --include-streaming)
            INCLUDE_STREAMING=1
            shift
            ;;
        --save)
            SAVE_NAME="$2"
            shift 2
            ;;
        --compare)
            COMPARE_PATH="$2"
            shift 2
            ;;
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        *)
            printf 'Usage: %s [--suite all|translation|scrolling|real-corpus|memory-audit] [--include-streaming] [--save <name>] [--compare <baseline.json>] [--skip-build]\n' "$0" >&2
            exit 2
            ;;
    esac
done

mkdir -p Build/Benchmarks
if [[ -n "$SAVE_NAME" ]]; then
    OUTPUT_JSON="$ROOT/Build/Benchmarks/${SAVE_NAME}.json"
else
    OUTPUT_JSON="$ROOT/Build/Benchmarks/latest.json"
fi

if [[ "$SKIP_BUILD" -ne 1 ]]; then
    Scripts/build-app.sh --verify
fi

pkill -x AirCapVerify 2>/dev/null || true
ARGS=(--perf-benchmark --suite "$SUITE" --output-json "$OUTPUT_JSON")
if [[ "$INCLUDE_STREAMING" -eq 1 ]]; then
    ARGS+=(--include-streaming)
fi

Build/AirCapVerify.app/Contents/MacOS/AirCapVerify "${ARGS[@]}"

if [[ -n "$COMPARE_PATH" ]]; then
    python3 - "$COMPARE_PATH" "$OUTPUT_JSON" <<'PY'
import json, sys
before_p, after_p = sys.argv[1], sys.argv[2]
with open(before_p) as f: b = json.load(f)
with open(after_p) as f: a = json.load(f)

rows = []
def add(label, bv, av, unit=""):
    if bv is None or av is None:
        return
    if isinstance(bv, (int, float)) and isinstance(av, (int, float)):
        delta = av - bv
        pct = f"{(delta/bv)*100:+.1f}%" if bv != 0 else "n/a"
        rows.append((label, f"{bv:.2f}{unit}", f"{av:.2f}{unit}", f"{delta:+.2f}{unit} ({pct})"))
    else:
        rows.append((label, str(bv), str(av), "changed" if bv != av else "same"))

if b.get("translation") and a.get("translation"):
    bt, at = b["translation"], a["translation"]
    add("Translation Outside Collateral", bt.get("totalOutsideOCRCollateralPx"), at.get("totalOutsideOCRCollateralPx"), " px")
    add("Translation Protected Damage", bt.get("totalProtectedElementDamagePx"), at.get("totalProtectedElementDamagePx"), " px")
    add("Translation Icon Damage", bt.get("totalIconDamagePx"), at.get("totalIconDamagePx"), " px")
    add("Translation Unexpected Frosted", bt.get("totalUnexpectedFrostedBlocks"), at.get("totalUnexpectedFrostedBlocks"))
    add("case_02 Blocks", bt.get("case02RenderedBlocks"), at.get("case02RenderedBlocks"))
    if bt.get("benchmark4K96") and at.get("benchmark4K96"):
        add("4K96 Render Total", bt["benchmark4K96"]["renderTotalMs"], at["benchmark4K96"]["renderTotalMs"], " ms")
        add("4K96 Sampling", bt["benchmark4K96"]["samplingMs"], at["benchmark4K96"]["samplingMs"], " ms")
        add("4K96 Layout", bt["benchmark4K96"]["layoutMs"], at["benchmark4K96"]["layoutMs"], " ms")

if b.get("scrolling") and a.get("scrolling"):
    bs = {m["width"]: m for m in b["scrolling"].get("continuous", [])}
    as_ = {m["width"]: m for m in a["scrolling"].get("continuous", [])}
    for w in sorted(set(bs) & set(as_)):
        add(f"Scroll {w}px P50 Frame", bs[w]["frameP50Ms"], as_[w]["frameP50Ms"], " ms")
        add(f"Scroll {w}px Finalize Delta", bs[w]["finalizeDeltaFootprintMiB"], as_[w]["finalizeDeltaFootprintMiB"], " MiB")
    bm = {m["operation"]: m for m in b["scrolling"].get("diskSpilledMutations", [])}
    am = {m["operation"]: m for m in a["scrolling"].get("diskSpilledMutations", [])}
    for op in sorted(set(bm) & set(am)):
        add(f"Mutation {op} P50", bm[op]["p50Ms"], am[op]["p50Ms"], " ms")

if b.get("realScrolling") and a.get("realScrolling"):
    br, ar = b["realScrolling"], a["realScrolling"]
    add("Real Scroll Success Rate", br.get("successRate", 0)*100, ar.get("successRate", 0)*100, "%")
    add("Real Scroll Cap Hits", br.get("capHits"), ar.get("capHits"))
    add("Real Scroll Sticky Dups", br.get("totalStickyDuplicates"), ar.get("totalStickyDuplicates"))
    add("Real Scroll P95 Fin Delta", br.get("p95FinalizeDeltaFootprintMiB"), ar.get("p95FinalizeDeltaFootprintMiB"), " MiB")

print("\n| Metric | Before | After | Delta |")
print("|---|---:|---:|---:|")
for label, bv, av, d in rows:
    print(f"| {label} | {bv} | {av} | {d} |")
PY
fi
