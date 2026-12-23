#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/Scripts/historical-properties.tsv"
MIN_VERIFIED="${AIRCAP_MIN_HISTORICAL_VERIFIED:-20}"

CACHE_ROOT="${AIRCAP_HIST_CACHE_DIR:-${TMPDIR:-/tmp}/aircap-hist-cache-$(id -u)}"
WORK_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/aircap-hist-work.XXXXXX")"
chmod 0700 "$WORK_ROOT"
mkdir -p "$CACHE_ROOT/clang" "$CACHE_ROOT/swift" "$CACHE_ROOT/spm" "$CACHE_ROOT/tmp"
chmod 0700 "$CACHE_ROOT" "$CACHE_ROOT/clang" "$CACHE_ROOT/swift" "$CACHE_ROOT/spm" "$CACHE_ROOT/tmp"

WT_DIR="$WORK_ROOT/wt"
cleanup() {
    git -C "$ROOT" worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    rm -rf "$WORK_ROOT"
}
trap cleanup EXIT

FILTER_COMMITS=("$@")
should_run_commit() {
    local c="$1"
    if [[ "${#FILTER_COMMITS[@]}" -eq 0 ]]; then
        return 0
    fi
    for wanted in "${FILTER_COMMITS[@]}"; do
        if [[ "$wanted" == "$c" ]]; then
            return 0
        fi
    done
    return 1
}

extract_block() {
    local commit="$1"
    local src="$2"
    local imports_csv="$3"
    local dst="$4"
    python3 - "$commit" "$src" "$imports_csv" "$dst" <<'PY'
import sys
commit, src, imports_csv, dst = sys.argv[1:]
begin = f"// BEGIN_HISTORICAL_TEST:{commit}"
end = f"// END_HISTORICAL_TEST:{commit}"
with open(src, encoding="utf-8") as f:
    lines = f.read().splitlines()
start_idx = None
end_idx = None
for i, line in enumerate(lines):
    if begin in line:
        start_idx = i + 1
    elif end in line and start_idx is not None:
        end_idx = i
        break
if start_idx is None or end_idx is None:
    sys.exit(f"Marker missing for {commit} in {src}")

out = []
for imp in imports_csv.split(","):
    imp = imp.strip()
    if imp.startswith("@testable "):
        out.append(f"@testable import {imp[len('@testable '):]}")
    elif imp:
        out.append(f"import {imp}")
out.append("")
out.append(f"struct HistoricalRepro_{commit} {{")
out.extend(lines[start_idx:end_idx])
out.append("}")
with open(dst, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PY
}

run_swift_test() {
    local dir="$1"
    local filter="$2"
    local log="$3"
    set +e
    (
        cd "$dir"
        CLANG_MODULE_CACHE_PATH="$CACHE_ROOT/clang" \
        SWIFT_MODULECACHE_PATH="$CACHE_ROOT/swift" \
        TMPDIR="$CACHE_ROOT/tmp" \
        swift test --disable-sandbox --cache-path "$CACHE_ROOT/spm" --filter "$filter" >"$log" 2>&1
    )
    local rc=$?
    set -e
    return $rc
}

# Create ONE persistent worktree and reuse .build across commits (newest -> oldest)
git -C "$ROOT" worktree add --detach "$WT_DIR" HEAD >/dev/null 2>&1

printf '| Commit | Target | Test | C~1 Compiled | C~1 Assert-Fail | HEAD Pass | Status |\n'
printf '|---|---|---|---|---|---|---|\n'

verified=0
total=0

while IFS=$'\t' read -r commit target filter rel_src imports; do
    [[ -z "$commit" || "$commit" == \#* ]] && continue
    if ! should_run_commit "$commit"; then
        continue
    fi
    total=$((total + 1))

    git -C "$WT_DIR" checkout --detach --force "${commit}~1" >/dev/null 2>&1
    git -C "$WT_DIR" clean -fd Sources/ Tests/ Verification/ Scripts/ >/dev/null 2>&1

    dst="$WT_DIR/Tests/$target/HistoricalRepro_${commit}.swift"
    mkdir -p "$(dirname "$dst")"
    extract_block "$commit" "$ROOT/$rel_src" "$imports" "$dst"

    c1_log="$WORK_ROOT/${commit}_c1.log"
    head_log="$WORK_ROOT/${commit}_head.log"

    c1_rc=0
    run_swift_test "$WT_DIR" "$filter" "$c1_log" || c1_rc=$?
    c1_compiled="NO"
    c1_assert="NO"
    if grep -q "Test run started." "$c1_log"; then
        c1_compiled="YES"
        if [[ "$c1_rc" -ne 0 ]] && grep -qE "✘ Test|Issue recorded|Expectation failed" "$c1_log"; then
            c1_assert="YES"
        fi
    fi

    rm -f "$dst"

    head_rc=0
    run_swift_test "$ROOT" "$filter" "$head_log" || head_rc=$?
    head_pass="NO"
    if [[ "$head_rc" -eq 0 ]] && grep -qE "✔ Test" "$head_log"; then
        head_pass="YES"
    fi

    status="FAIL"
    if [[ "$c1_compiled" == "NO" ]]; then
        status="INVALID_COMPILE_ERROR"
    elif [[ "$c1_assert" == "YES" && "$head_pass" == "YES" ]]; then
        status="PROVEN"
        verified=$((verified + 1))
    elif [[ "$c1_assert" == "NO" ]]; then
        status="C1_DID_NOT_ASSERT_FAIL"
    fi

    printf '| `%s` | `%s` | `%s` | %s | %s | %s | %s |\n' \
        "$commit" "$target" "$filter" "$c1_compiled" "$c1_assert" "$head_pass" "$status"
    if [[ "$status" != "PROVEN" ]]; then
        grep -E "error:|✘ Test|Issue recorded|Expectation failed" "$c1_log" "$head_log" 2>/dev/null | head -n 5 | sed 's/^/  > /' >&2 || true
    fi
done < "$MANIFEST"

printf '\nVerified historical bug property proofs: %d / %d (required >= %d)\n' "$verified" "$total" "$MIN_VERIFIED"
if [[ "${#FILTER_COMMITS[@]}" -eq 0 && "$verified" -lt "$MIN_VERIFIED" ]]; then
    exit 1
fi
