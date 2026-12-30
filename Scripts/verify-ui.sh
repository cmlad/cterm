#!/usr/bin/env bash
set -euo pipefail

# Canonical fast UI snapshot & visual-invariant audit runner (no app/mux rebuild).
# Runs UiSnapshotTests + RequestResponseVerificationSuiteTests (both invoke ViewLayoutAudit
# and VisualInvariantAudit at 2x and 1x) in an isolated DerivedData & snapshot directory.
#
# Usage: Scripts/verify-ui.sh [--derived-data <dir>] [--snapshots-dir <dir>] [--filter <test-id>] [--quiet]

start_sec=$SECONDS
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

common_git_dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
if [ -n "$common_git_dir" ]; then
  COMMON_ROOT="$(dirname "$common_git_dir")"
else
  COMMON_ROOT="$ROOT"
fi
if [ ! -e "$ROOT/Vendor" ] && [ "$COMMON_ROOT" != "$ROOT" ] && [ -d "$COMMON_ROOT/Vendor" ]; then
  ln -s "$COMMON_ROOT/Vendor" "$ROOT/Vendor"
fi

derived="$ROOT/.build/DerivedData-verify-ui"
snapshots="$ROOT/.build/snapshots-verify-ui"
filters=()
quiet=0

while [ $# -gt 0 ]; do
  case "$1" in
    --derived-data) derived="${2:?derived-data path required}"; shift 2 ;;
    --snapshots-dir) snapshots="${2:?snapshots-dir path required}"; shift 2 ;;
    --filter) filters+=("-only-testing:${2:?test filter required}"); shift 2 ;;
    --quiet) quiet=1; shift ;;
    -h|--help)
      sed -n '3,9p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$ROOT/.build" "$snapshots"
if [ "${#filters[@]}" -eq 0 ]; then
  filters=(
    "-only-testing:ctermTests/UiSnapshotTests"
    "-only-testing:ctermTests/RequestResponseVerificationSuiteTests"
  )
fi

log="$ROOT/.build/verify-ui.log"
echo "==> Running UI snapshot & visual invariant audit (${filters[*]})"

# Scrub live cterm/tern sockets so test runs never touch the user's session.
env -u CTERM_MUX_SOCKET -u CTERM_CONTROL_SOCKET -u TERN_PANE_SOCKET -u TERN_BLOCK_ID \
  "TEST_RUNNER_CTERM_SNAPSHOT_DIR=$snapshots" \
  xcodebuild -project cterm.xcodeproj -scheme ctermTests -configuration Debug \
    -derivedDataPath "$derived" \
    "${filters[@]}" \
    test >"$log" 2>&1 || {
      grep -E "error:|failed \(|XCTAssert|Assertion Failure|VisualInvariantAudit|ViewLayoutAudit" "$log" | tail -40 >&2 || true
      echo "UI verification FAILED in $((SECONDS - start_sec))s; full log: $log" >&2
      exit 1
    }

png_count="$(find "$snapshots" -maxdepth 2 -name '*.png' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$quiet" = 0 ]; then
  grep -E "Executed [0-9]+ tests?" "$log" | tail -5 || true
fi
echo "==> UI audit PASSED in $((SECONDS - start_sec))s ($png_count PNGs in $snapshots)"
