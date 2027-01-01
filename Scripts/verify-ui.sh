#!/usr/bin/env bash
set -euo pipefail

# Canonical fast UI snapshot & visual-invariant audit runner (no app/mux rebuild).
# Runs UiSnapshotTests + RequestResponseVerificationSuiteTests (both invoke ViewLayoutAudit
# and VisualInvariantAudit at 2x and 1x) in an isolated DerivedData & snapshot directory,
# invoking `xcrun xctest` directly in parallel shards to avoid `xcodebuild test` / `.xcresult` overhead.
#
# Usage: Scripts/verify-ui.sh [--derived-data <dir>] [--snapshots-dir <dir>] [--filter <test-id>] [--jobs <N>] [--force-build|--no-build] [--quiet]

start_sec=$SECONDS
CALLER_PWD="$(pwd)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

resolve_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *)  printf '%s/%s\n' "$CALLER_PWD" "$1" ;;
  esac
}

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
force_build=0
no_build=0
ncpu="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
jobs=$(( ncpu > 8 ? 8 : (ncpu < 1 ? 1 : ncpu) ))

while [ $# -gt 0 ]; do
  case "$1" in
    --derived-data) derived="$(resolve_path "${2:?derived-data path required}")"; shift 2 ;;
    --snapshots-dir) snapshots="$(resolve_path "${2:?snapshots-dir path required}")"; shift 2 ;;
    --filter) filters+=("${2:?test filter required}"); shift 2 ;;
    --jobs|-j) jobs="${2:?jobs count required}"; shift 2 ;;
    --force-build) force_build=1; shift ;;
    --no-build) no_build=1; shift ;;
    --quiet) quiet=1; shift ;;
    -h|--help)
      sed -n '3,10p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$ROOT/.build" "$snapshots"
xctest_bundle="$derived/Build/Products/Debug/ctermTests.xctest"
xctest_bin="$xctest_bundle/Contents/MacOS/ctermTests"
build_log="$ROOT/.build/verify-ui-build.log"
log="$ROOT/.build/verify-ui.log"

needs_build=0
if [ "$no_build" = 0 ]; then
  if [ "$force_build" = 1 ] || [ ! -x "$xctest_bin" ]; then
    needs_build=1
  elif [ -n "$(find cterm ctermTests cterm.xcodeproj/project.pbxproj -type f -newer "$xctest_bin" -print -quit 2>/dev/null)" ]; then
    needs_build=1
  fi
fi

if [ "$needs_build" = 1 ]; then
  build_start=$SECONDS
  echo "==> Building ctermTests (Debug)"
  xcodebuild -project cterm.xcodeproj -scheme ctermTests -configuration Debug \
    -derivedDataPath "$derived" \
    build-for-testing >"$build_log" 2>&1 || {
      grep -E "error:|fatal error:" "$build_log" | tail -40 >&2 || true
      echo "Build FAILED in $((SECONDS - build_start))s; full log: $build_log" >&2
      exit 1
    }
  echo "==> Built ctermTests in $((SECONDS - build_start))s"
fi

if [ ! -d "$xctest_bundle" ]; then
  echo "ctermTests.xctest not found at $xctest_bundle (re-run without --no-build)" >&2
  exit 1
fi

run_xctest() {
  local spec="$1"
  local out="$2"
  env -u CTERM_MUX_SOCKET -u CTERM_CONTROL_SOCKET -u TERN_PANE_SOCKET -u TERN_BLOCK_ID \
    "CTERM_SNAPSHOT_DIR=$snapshots" \
    xcrun xctest -XCTest "$spec" "$xctest_bundle" >"$out" 2>&1
}

: >"$log"

if [ "${#filters[@]}" -gt 0 ]; then
  # Convert xcodebuild filter syntax (`ctermTests/Class/method`) to xctest syntax (`ctermTests.Class/method`).
  specs=()
  for f in "${filters[@]}"; do
    specs+=("${f/\//.}")
  done
  joined="$(IFS=,; echo "${specs[*]}")"
  echo "==> Running UI snapshot & visual invariant audit ($joined)"
  if ! run_xctest "$joined" "$log"; then
    grep -E "error:|failed \(|XCTAssert|Assertion Failure|VisualInvariantAudit|ViewLayoutAudit" "$log" | tail -40 >&2 || true
    echo "UI verification FAILED in $((SECONDS - start_sec))s; full log: $log" >&2
    exit 1
  fi
else
  # Discover all test methods in both UI suites and shard round-robin across parallel xctest workers.
  all_tests=()
  while IFS= read -r m; do
    [ -n "$m" ] && all_tests+=("ctermTests.RequestResponseVerificationSuiteTests/$m")
  done < <(grep -oE '^[[:space:]]+func test[A-Za-z0-9_]+\(\)' ctermTests/RequestResponseVerificationSuiteTests.swift | sed -E 's/^[[:space:]]+func (test[A-Za-z0-9_]+)\(\)/\1/')
  while IFS= read -r m; do
    [ -n "$m" ] && all_tests+=("ctermTests.UiSnapshotTests/$m")
  done < <(grep -oE '^[[:space:]]+func test[A-Za-z0-9_]+\(\)' ctermTests/UiSnapshotTests.swift | sed -E 's/^[[:space:]]+func (test[A-Za-z0-9_]+)\(\)/\1/')

  total_tests="${#all_tests[@]}"
  if [ "$jobs" -gt "$total_tests" ]; then
    jobs="$total_tests"
  fi
  echo "==> Running $total_tests UI snapshot & visual invariant tests across $jobs parallel workers"

  shard_dir="$ROOT/.build/verify-ui-shards"
  rm -rf "$shard_dir"
  mkdir -p "$shard_dir"

  pids=()
  for ((w = 0; w < jobs; w++)); do
    shard_specs=()
    for ((i = w; i < total_tests; i += jobs)); do
      shard_specs+=("${all_tests[$i]}")
    done
    joined="$(IFS=,; echo "${shard_specs[*]}")"
    run_xctest "$joined" "$shard_dir/worker-$w.log" &
    pids+=($!)
  done

  failed=0
  for ((w = 0; w < jobs; w++)); do
    if ! wait "${pids[$w]}"; then
      failed=1
    fi
    cat "$shard_dir/worker-$w.log" >>"$log"
  done

  if [ "$failed" = 1 ]; then
    grep -E "error:|failed \(|XCTAssert|Assertion Failure|VisualInvariantAudit|ViewLayoutAudit" "$log" | tail -40 >&2 || true
    echo "UI verification FAILED in $((SECONDS - start_sec))s; full log: $log" >&2
    exit 1
  fi
fi

png_count="$(find "$snapshots" -maxdepth 2 -name '*.png' 2>/dev/null | wc -l | tr -d ' ')"
if [ "$quiet" = 0 ]; then
  executed="$(grep -cE "Test Case '.*' passed \(" "$log" || true)"
  skipped="$(grep -cE "Test Case '.*' skipped \(" "$log" || true)"
  echo "Executed $executed passed, $skipped skipped"
fi
echo "==> UI audit PASSED in $((SECONDS - start_sec))s ($png_count PNGs in $snapshots)"
