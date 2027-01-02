#!/usr/bin/env bash
set -euo pipefail

# Commit, rebase, test-gate, push, Release build, and install into /Applications (and optionally iPhone).
# Uses a persistent fixed-path staging worktree ($COMMON_ROOT/.build/ship-stage) and shared
# DerivedData/artifact caches so ships from any worktree are incremental (~10-25s warm).
#
# Usage: Scripts/ship.sh [options] [-m <commit message>]
#   -m <msg>           stage every change (`git add -A`) and commit it with this message first.
#                      Without -m the working tree must already be clean.
#   --ios              also build ctermIOS (Release, incremental) and install onto connected iPhone.
#   --ios-only         only build/install ctermIOS onto connected iPhone (skip macOS & Linux builds).
#   --device <id|name> target physical iOS device UDID or name (default: first available physical iPhone).
#   --fast             local-only install: skip Linux cterm-mux and Linux cterm-net rebuilds.
#   --wmo              build Swift with whole-module optimization and dSYMs (slower; default is incremental + dwarf).
#   --universal        build universal macOS cterm-net and allow non-active archs in Xcode.
#   --skip-tests       bypass the path-aware pre-ship test gate (non-code or emergency ships only).
#   --no-install       skip installing to /Applications and iPhone (for benchmarking / dry builds).
#   --deploy           also deploy the built macOS cTerm.app to remote Macs via Scripts/deploy-mac.sh
#                      (uses CTERM_DEPLOY_PEERS or ~/.config/cterm/deploy-peers).
#   --deploy=<h1,h2>   deploy to specific comma-separated remote Mac host(s).

ship_start=$SECONDS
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
mkdir -p "$ROOT/.build" "$COMMON_ROOT/.build" "$COMMON_ROOT/.build/net" "$COMMON_ROOT/.build/linux-mux"

INSTALL="/Applications/cTerm.app"

message=""
fast=0
wmo=0
universal=0
skip_tests=0
build_ios=0
build_macos=1
ios_device=""
no_install=0
deploy_mac=0
deploy_hosts=""
while [ $# -gt 0 ]; do
  case "$1" in
    -m) message="${2:?commit message required}"; shift 2 ;;
    --ios) build_ios=1; shift ;;
    --ios-only) build_ios=1; build_macos=0; fast=1; shift ;;
    --device) ios_device="${2:?device UDID or name required}"; build_ios=1; shift 2 ;;
    --fast) fast=1; shift ;;
    --wmo) wmo=1; shift ;;
    --universal) universal=1; shift ;;
    --skip-tests) skip_tests=1; shift ;;
    --no-install) no_install=1; shift ;;
    --deploy) deploy_mac=1; shift ;;
    --deploy=*) deploy_mac=1; deploy_hosts="${1#--deploy=}"; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

branch="$(git branch --show-current)"
[ -n "$branch" ] || { echo "Detached HEAD; check out a branch first" >&2; exit 1; }

if [ -n "$message" ]; then
  git add -A
  git diff --cached --quiet || git commit -m "$message"
fi
if [ -n "$(git status --porcelain)" ]; then
  echo "Uncommitted changes; commit them or pass -m" >&2
  exit 1
fi

rebase_start=$SECONDS
echo "==> Rebasing $branch"
if [ "$branch" = main ]; then
  git fetch --no-tags origin main
else
  git fetch --no-tags origin main "$branch" 2>/dev/null || git fetch --no-tags origin main
fi
if git rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null; then
  git rebase "origin/$branch"
fi
if [ "$branch" != main ]; then
  git rebase origin/main
fi
rebase_secs=$((SECONDS - rebase_start))

# Serialize access to shared ship-stage worktree and DerivedData caches.
LOCK_DIR="$COMMON_ROOT/.build/ship.lock"
lock_acquired=0
cleanup_ship() {
  if [ "$lock_acquired" = 1 ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
  fi
}
trap cleanup_ship EXIT

acquire_ship_lock() {
  local waited=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    local holder=""
    holder="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf "$LOCK_DIR" 2>/dev/null || true
      continue
    fi
    if [ "$waited" = 0 ]; then
      echo "==> Waiting for another ship.sh (pid ${holder:-unknown})..."
    fi
    waited=$((waited + 1))
    if [ "$waited" -ge 300 ]; then
      echo "Timed out waiting for $LOCK_DIR" >&2
      exit 1
    fi
    sleep 1
  done
  echo "$$" >"$LOCK_DIR/pid"
  lock_acquired=1
}
acquire_ship_lock

# Prepare persistent fixed-path staging worktree so Xcode incremental builds stay warm
# even when shipping from freshly created feature worktrees.
STAGE="$COMMON_ROOT/.build/ship-stage"
flavor_suffix=""
[ "$wmo" = 1 ] && flavor_suffix="${flavor_suffix}-wmo"
[ "$universal" = 1 ] && flavor_suffix="${flavor_suffix}-universal"
DERIVED_MAC="$COMMON_ROOT/.build/DerivedData-ship-release${flavor_suffix}"
DERIVED_IOS="$COMMON_ROOT/.build/DerivedData-ship-ios${flavor_suffix}"
DERIVED_TEST="$COMMON_ROOT/.build/DerivedData-ship-test"
LOG_DIR="$COMMON_ROOT/.build/ship-logs"
mkdir -p "$LOG_DIR"

resolve_common_file() {
  local rel="$1"
  if [ -f "$COMMON_ROOT/.build/$rel" ]; then
    printf '%s\n' "$COMMON_ROOT/.build/$rel"
  elif [ -f "$ROOT/.build/$rel" ]; then
    printf '%s\n' "$ROOT/.build/$rel"
  else
    printf '%s\n' "$COMMON_ROOT/.build/$rel"
  fi
}

# Check and bump daemon/net build tags on the user's branch BEFORE staging HEAD,
# so any version-bump commit is included in HEAD and pushed cleanly.
mux_hash="$(Scripts/build-linux-mux.sh --source-hash)"
mux_stale=0
if [ "$build_macos" = 1 ]; then
  for arch in x86_64 arm64; do
    binary="$(resolve_common_file "linux-mux/cterm-mux-linux-$arch")"
    if [ ! -f "$binary" ] || [ "$(cat "$binary.source" 2>/dev/null || true)" != "$mux_hash" ]; then
      mux_stale=1
    fi
  done
fi
mux_skipped=0
if [ "$build_macos" = 1 ] && [ "$fast" = 1 ] && [ "$mux_stale" = 1 ]; then
  echo "==> Fast mode; skipping Linux cterm-mux rebuild"
  mux_skipped=1
elif [ "$build_macos" = 1 ] && [ "$mux_stale" = 1 ] && ! "$ROOT/Scripts/build-linux-mux.sh" --can-build; then
  echo "==> Neither swiftly nor Docker is available; continuing without bundled Linux cterm-mux"
  mux_skipped=1
elif [ "$build_macos" = 1 ] && [ "$mux_stale" = 1 ]; then
  protocol="cterm/Mux/MuxProtocol.swift"
  tag="$(grep 'static let daemonBuildTag = ' "$protocol" | cut -d'"' -f2)"
  mux_version_file="$(resolve_common_file "linux-mux/cterm-mux-linux-x86_64.version")"
  if [ "$(cat "$mux_version_file" 2>/dev/null || true)" = "$tag" ]; then
    build="${tag##*.}"
    new_tag="${tag%.*}.$((build + 1))"
    echo "==> Bumping $tag → $new_tag"
    sed -i '' "s/static let daemonBuildTag = \"$tag\"/static let daemonBuildTag = \"$new_tag\"/" "$protocol"
    git commit -m "chore(mux): bump to $new_tag" -- "$protocol"
    mux_hash="$(Scripts/build-linux-mux.sh --source-hash)"
  fi
fi

net_hash="$(Scripts/build-net.sh --source-hash)"
mac_net_targets=()
ios_net_stale=0
net_is_fresh() {
  local bin
  bin="$(resolve_common_file "net/$1")"
  [ -e "$bin" ] && [ "$(cat "$bin.source" 2>/dev/null || true)" = "$net_hash" ]
}
ios_net_is_fresh() {
  local xcfw
  xcfw="$(resolve_common_file "net/CtermNet.xcframework")"
  [ -f "$xcfw/ios-arm64/libcterm_net.a" ] && {
    [ "$(cat "$xcfw.device.source" 2>/dev/null || true)" = "$net_hash" ] ||
    [ "$(cat "$xcfw.source" 2>/dev/null || true)" = "$net_hash" ]
  }
}
if [ "$build_macos" = 1 ]; then
  if [ "$fast" = 1 ]; then
    net_is_fresh cterm-net-macos || mac_net_targets+=(macos)
  else
    net_is_fresh cterm-net-macos || mac_net_targets+=(macos)
    net_is_fresh cterm-net-linux-x86_64 || mac_net_targets+=(x86_64)
    net_is_fresh cterm-net-linux-arm64 || mac_net_targets+=(arm64)
  fi
fi
if [ "$build_ios" = 1 ]; then
  ios_net_is_fresh || ios_net_stale=1
fi
if [ "${#mac_net_targets[@]}" -gt 0 ]; then
  net_lib="ctermNet/src/lib.rs"
  net_tag="$(grep 'pub const NET_BUILD_TAG: &str = ' "$net_lib" | cut -d'"' -f2)"
  net_should_bump=0
  for target in "${mac_net_targets[@]}"; do
    case "$target" in
      macos) ver_rel="net/cterm-net-macos.version" ;;
      x86_64) ver_rel="net/cterm-net-linux-x86_64.version" ;;
      arm64) ver_rel="net/cterm-net-linux-arm64.version" ;;
      *) ver_rel="" ;;
    esac
    if [ -n "$ver_rel" ]; then
      net_version_file="$(resolve_common_file "$ver_rel")"
      if [ -n "$net_tag" ] && [ "$(cat "$net_version_file" 2>/dev/null || true)" = "$net_tag" ]; then
        net_should_bump=1
        break
      fi
    fi
  done
  if [ "$net_should_bump" = 1 ]; then
    net_build="${net_tag##*.}"
    new_net_tag="${net_tag%.*}.$((net_build + 1))"
    echo "==> Bumping $net_tag → $new_net_tag"
    sed -i '' "s/\"$net_tag\"/\"$new_net_tag\"/" "$net_lib"
    git commit -m "chore(net): bump to $new_net_tag" -- "$net_lib"
    net_hash="$(Scripts/build-net.sh --source-hash)"
    mac_net_targets=()
    if [ "$build_macos" = 1 ]; then
      if [ "$fast" = 1 ]; then
        mac_net_targets+=(macos)
      else
        mac_net_targets+=(macos x86_64 arm64)
      fi
    fi
    [ "$build_ios" = 1 ] && ios_net_stale=1
  fi
fi

# Sync fixed-path staging worktree to HEAD, preserving mtimes of unchanged files.
stage_start=$SECONDS
HEAD_SHA="$(git rev-parse HEAD)"
sync_stage() {
  if [ ! -e "$STAGE/.git" ]; then
    rm -rf "$STAGE"
    git worktree add --detach "$STAGE" "$HEAD_SHA" >/dev/null
  else
    local stage_sha=""
    stage_sha="$(git -C "$STAGE" rev-parse HEAD 2>/dev/null || true)"
    if [ "$stage_sha" != "$HEAD_SHA" ] || [ -n "$(git -C "$STAGE" status --porcelain --untracked-files=no 2>/dev/null || true)" ]; then
      git -C "$STAGE" checkout --detach --force "$HEAD_SHA" >/dev/null 2>&1 || {
        git worktree remove --force "$STAGE" 2>/dev/null || rm -rf "$STAGE"
        git worktree add --detach "$STAGE" "$HEAD_SHA" >/dev/null
      }
      git -C "$STAGE" clean -fd -e .build -e Vendor >/dev/null 2>&1 || true
    fi
  fi
  if [ ! -e "$STAGE/Vendor" ] && [ -d "$COMMON_ROOT/Vendor" ]; then
    ln -s "$COMMON_ROOT/Vendor" "$STAGE/Vendor"
  fi
  mkdir -p "$STAGE/.build"
  for shared in net linux-mux linux-mux-pkg linux-mux-spm-cache linux-mux-spm-cache-x86_64 linux-mux-spm-cache-arm64; do
    if [ ! -L "$STAGE/.build/$shared" ]; then
      rm -rf "$STAGE/.build/$shared"
      if [ "$shared" = "net" ] || [ "$shared" = "linux-mux" ] || [ -e "$COMMON_ROOT/.build/$shared" ]; then
        ln -s "$COMMON_ROOT/.build/$shared" "$STAGE/.build/$shared"
      fi
    fi
  done
}
sync_stage
stage_secs=$((SECONDS - stage_start))

# Ensure GhosttyKit is fresh (rarely stale; fast hash check).
ghostty_source="$STAGE/Vendor/ghostty/macos/ghostty.source"
if [ "$(cat "$ghostty_source" 2>/dev/null || true)" != "$("$STAGE/Scripts/build-ghostty.sh" --source-hash)" ]; then
  echo "==> Building GhosttyKit"
  "$STAGE/Scripts/build-ghostty.sh" >"$LOG_DIR/ship-ghostty.log" 2>&1 || {
    tail -20 "$LOG_DIR/ship-ghostty.log" >&2
    echo "GhosttyKit build failed; full log: $LOG_DIR/ship-ghostty.log" >&2
    exit 1
  }
fi

# Determine path-aware pre-ship test suites.
test_targets=()
compute_test_targets() {
  local base=""
  if git rev-parse --verify --quiet "refs/remotes/origin/main" >/dev/null; then
    base="origin/main"
  elif git rev-parse --verify --quiet HEAD~1 >/dev/null; then
    base="HEAD~1"
  fi
  [ -n "$base" ] || return 0

  local changed
  changed="$(git diff --name-only "$base..HEAD" 2>/dev/null || true)"
  [ -n "$changed" ] || return 0

  add_target() {
    local t="$1" existing
    for existing in ${test_targets[@]+"${test_targets[@]}"}; do
      [ "$existing" = "$t" ] && return 0
    done
    test_targets+=("$t")
  }

  if printf '%s\n' "$changed" | grep -Eq '^(cterm/Tsp/|cterm/.*(View|WindowController|Panel|Palette|TabBar|ControlServer).*\.swift|ctermTests/(UiSnapshotTests|VisualInvariantAudit|RequestResponseVerificationSuiteTests)\.swift)'; then
    add_target "-only-testing:ctermTests/UiSnapshotTests"
    add_target "-only-testing:ctermTests/RequestResponseVerificationSuiteTests"
  fi
  if printf '%s\n' "$changed" | grep -Eq '^(cterm/Tsp/|ctermTests/Tsp.*\.swift)'; then
    add_target "-only-testing:ctermTests/TspTests"
    add_target "-only-testing:ctermTests/TspMarkdownTests"
    add_target "-only-testing:ctermTests/TspCodeTests"
    add_target "-only-testing:ctermTests/TspAgentTests"
    add_target "-only-testing:ctermTests/TspToolsTests"
    add_target "-only-testing:ctermTests/TspFindTests"
    add_target "-only-testing:ctermTests/TspInlineCoverTests"
  fi
  if printf '%s\n' "$changed" | grep -Eq '^(ctermMux/|cterm/Mux/|ctermTests/MuxTests\.swift)'; then
    add_target "-only-testing:ctermTests/MuxTests"
  fi
  if printf '%s\n' "$changed" | grep -Eq '^(cterm/PaneTree|cterm/AgentAttention|cterm/OmpFork|cterm/TerminalWindowController|cterm/AppDelegate|ctermTests/(PaneTreeTests|AgentAttentionTests|OmpForkServerTests)\.swift)'; then
    add_target "-only-testing:ctermTests/PaneTreeTests"
    add_target "-only-testing:ctermTests/AgentAttentionTests"
    add_target "-only-testing:ctermTests/OmpForkServerTests"
  fi
}

if [ "$skip_tests" = 0 ]; then
  compute_test_targets
fi

# Resolve connected physical iPhone in the background while builds run.
ios_device_file="$LOG_DIR/ios-device-udid.txt"
rm -f "$ios_device_file"
resolve_ios_device_pid=""
if [ "$build_ios" = 1 ] && [ "$no_install" = 0 ]; then
  (
    if [ -n "$ios_device" ]; then
      # Accept either a direct UDID or match by device name.
      if printf '%s' "$ios_device" | grep -Eq '^[0-9A-Fa-f-]{20,}$'; then
        printf '%s\n' "$ios_device" >"$ios_device_file"
      else
        xcrun devicectl list devices 2>/dev/null \
          | awk -v name="$ios_device" 'tolower($0) ~ tolower(name) && /physical/ {
              for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-Fa-f-]{20,}$/) { print $i; exit }
            }' >"$ios_device_file"
      fi
    else
      xcrun devicectl list devices 2>/dev/null \
        | awk '/physical/ && /(available|connected)/ && /iPhone/ {
            for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-Fa-f-]{20,}$/) { print $i; exit }
          }' >"$ios_device_file"
      if [ ! -s "$ios_device_file" ]; then
        xcrun devicectl list devices 2>/dev/null \
          | awk '/physical/ && /(available|connected)/ {
              for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-Fa-f-]{20,}$/) { print $i; exit }
            }' >"$ios_device_file"
      fi
    fi
  ) &
  resolve_ios_device_pid=$!
fi

# Common fast Xcode build flags.
# Default uses incremental -Onone Swift compilation (GhosttyKit Zig ReleaseFast and cterm-net
# Rust release stay fully optimized); pass --wmo for optimized WMO + dSYMs.
xcode_common=(
  COMPILER_INDEX_STORE_ENABLE=NO
  ENABLE_DEBUG_DYLIB=NO
  ENABLE_PREVIEWS=NO
  ENABLE_CODE_COVERAGE=NO
  VALIDATE_PRODUCT=NO
)
if [ "$wmo" = 1 ]; then
  xcode_common+=(SWIFT_COMPILATION_MODE=wholemodule SWIFT_OPTIMIZATION_LEVEL=-O DEBUG_INFORMATION_FORMAT=dwarf-with-dsym)
else
  xcode_common+=(SWIFT_COMPILATION_MODE=incremental SWIFT_OPTIMIZATION_LEVEL=-Onone DEBUG_INFORMATION_FORMAT=dwarf)
fi
if [ "$universal" = 0 ]; then
  xcode_common+=(ONLY_ACTIVE_ARCH=YES)
fi

# Launch parallel build & test wave!
#   - Pre-ship tests (DerivedData-ship-test)
#   - Linux cterm-mux (if stale)
#   - cterm-net (if stale)
#   - macOS Release (DerivedData-ship-release) — immediately if mux & net are fresh
#   - iOS Release (DerivedData-ship-ios) — immediately if ios net is fresh
test_pid=""
test_time_file="$LOG_DIR/ship-test.secs"
rm -f "$test_time_file"
if [ "$skip_tests" = 0 ] && [ "${#test_targets[@]}" -gt 0 ]; then
  test_snaps="$COMMON_ROOT/.build/snapshots-ship-test"
  mkdir -p "$test_snaps"
  echo "==> Running pre-ship test gate (${#test_targets[@]} suite(s))"
  (
    t0=$SECONDS
    env -u CTERM_MUX_SOCKET -u CTERM_CONTROL_SOCKET -u TERN_PANE_SOCKET -u TERN_BLOCK_ID \
      "TEST_RUNNER_CTERM_SNAPSHOT_DIR=$test_snaps" \
      TEST_RUNNER_CTERM_SKIP_SNAPSHOT_WRITE=1 \
      xcodebuild -project "$STAGE/cterm.xcodeproj" -scheme ctermTests -configuration Debug \
        -derivedDataPath "$DERIVED_TEST" \
        COMPILER_INDEX_STORE_ENABLE=NO ONLY_ACTIVE_ARCH=YES \
        ENABLE_DEBUG_DYLIB=NO ENABLE_PREVIEWS=NO ENABLE_CODE_COVERAGE=NO \
        DEBUG_INFORMATION_FORMAT=dwarf \
        "${test_targets[@]}" \
        test >"$LOG_DIR/ship-test.log" 2>&1
    echo $((SECONDS - t0)) >"$test_time_file"
  ) &
  test_pid=$!
elif [ "$skip_tests" = 1 ]; then
  echo "==> --skip-tests set; bypassing pre-ship test gate"
else
  echo "==> No gated macOS app/mux source changes; skipping pre-ship tests"
fi

mux_pid=""
if [ "$build_macos" = 1 ] && [ "$mux_stale" = 1 ] && [ "$mux_skipped" = 0 ]; then
  echo "==> Building Linux cterm-mux"
  "$STAGE/Scripts/build-linux-mux.sh" >"$LOG_DIR/ship-linux-mux.log" 2>&1 &
  mux_pid=$!
fi

ios_net_pid=""
mac_net_pid=""
net_flags=()
[ "$universal" = 1 ] && net_flags+=(--universal)
if [ "$ios_net_stale" = 1 ]; then
  echo "==> Building cterm-net (ios-device)"
  "$STAGE/Scripts/build-net.sh" ios-device >"$LOG_DIR/ship-net-ios.log" 2>&1 &
  ios_net_pid=$!
fi
if [ "${#mac_net_targets[@]}" -gt 0 ] && [ -z "$ios_net_pid" ]; then
  echo "==> Building cterm-net (${mac_net_targets[*]})"
  "$STAGE/Scripts/build-net.sh" ${net_flags[@]+"${net_flags[@]}"} "${mac_net_targets[@]}" >"$LOG_DIR/ship-net.log" 2>&1 &
  mac_net_pid=$!
fi

start_macos_build() {
  echo "==> Building macOS Release"
  (
    t0=$SECONDS
    rc=0
    CTERM_NET_SOURCE_HASH="$net_hash" xcodebuild \
      -project "$STAGE/cterm.xcodeproj" -scheme cterm -configuration Release \
      -derivedDataPath "$DERIVED_MAC" CTERM_SKIP_LINUX_MUX="$mux_skipped" \
      "${xcode_common[@]}" build >"$LOG_DIR/ship-build-mac.log" 2>&1 || rc=$?
    echo $((SECONDS - t0)) >"$LOG_DIR/ship-build-mac.secs"
    echo "$rc" >"$LOG_DIR/ship-build-mac.rc"
    exit "$rc"
  ) &
  mac_build_pid=$!
}

start_ios_build() {
  echo "==> Building iOS Release"
  (
    t0=$SECONDS
    rc=0
    xcodebuild \
      -project "$STAGE/cterm.xcodeproj" -scheme ctermIOS -configuration Release \
      -destination 'generic/platform=iOS' \
      -derivedDataPath "$DERIVED_IOS" \
      -allowProvisioningUpdates \
      "${xcode_common[@]}" build >"$LOG_DIR/ship-build-ios.log" 2>&1 || rc=$?
    echo $((SECONDS - t0)) >"$LOG_DIR/ship-build-ios.secs"
    echo "$rc" >"$LOG_DIR/ship-build-ios.rc"
    exit "$rc"
  ) &
  ios_build_pid=$!
}

mac_build_pid=""
ios_build_pid=""
rm -f "$LOG_DIR/ship-build-mac.secs" "$LOG_DIR/ship-build-ios.secs" "$LOG_DIR/ship-build-mac.rc" "$LOG_DIR/ship-build-ios.rc"

# Start builds immediately when their own native deps are already fresh!
if [ "$build_macos" = 1 ] && [ -z "$mux_pid" ] && [ "${#mac_net_targets[@]}" -eq 0 ]; then
  start_macos_build
fi
if [ "$build_ios" = 1 ] && [ -z "$ios_net_pid" ]; then
  start_ios_build
fi

# If iOS cterm-net was rebuilt, start iOS Xcode build immediately when it finishes,
# then kick off macOS/Linux cterm-net targets without blocking iOS.
if [ -n "$ios_net_pid" ]; then
  if ! wait "$ios_net_pid"; then
    tail -20 "$LOG_DIR/ship-net-ios.log" >&2
    echo "iOS cterm-net build failed; full log: $LOG_DIR/ship-net-ios.log" >&2
    exit 1
  fi
  if [ "$build_ios" = 1 ] && [ -z "$ios_build_pid" ]; then
    start_ios_build
  fi
  if [ "${#mac_net_targets[@]}" -gt 0 ]; then
    echo "==> Building cterm-net (${mac_net_targets[*]})"
    "$STAGE/Scripts/build-net.sh" ${net_flags[@]+"${net_flags[@]}"} "${mac_net_targets[@]}" >"$LOG_DIR/ship-net.log" 2>&1 &
    mac_net_pid=$!
  fi
fi

# Wait for macOS native deps if they had to rebuild, then start macOS Xcode build.
if [ -n "$mux_pid" ]; then
  if ! wait "$mux_pid"; then
    tail -20 "$LOG_DIR/ship-linux-mux.log" >&2
    echo "Linux cterm-mux build failed; full log: $LOG_DIR/ship-linux-mux.log" >&2
    exit 1
  fi
fi
if [ -n "$mac_net_pid" ]; then
  if ! wait "$mac_net_pid"; then
    tail -20 "$LOG_DIR/ship-net.log" >&2
    echo "cterm-net build failed; full log: $LOG_DIR/ship-net.log" >&2
    exit 1
  fi
fi
if [ "$build_macos" = 1 ] && [ -z "$mac_build_pid" ]; then
  start_macos_build
fi

# Gate push and install on pre-ship tests passing!
test_secs=0
if [ -n "$test_pid" ]; then
  if ! wait "$test_pid"; then
    grep -E "error:|failed \(|XCTAssert|Assertion Failure|VisualInvariantAudit|ViewLayoutAudit" "$LOG_DIR/ship-test.log" | tail -40 >&2 || true
    echo "Pre-ship test gate FAILED; refusing to push or install. Full log: $LOG_DIR/ship-test.log" >&2
    exit 1
  fi
  test_secs="$(cat "$test_time_file" 2>/dev/null || echo 0)"
  echo "==> Pre-ship test gate PASSED in ${test_secs}s"
fi

# Push in parallel with remaining build/install work.
push_log="$LOG_DIR/ship-push.log"
push_pid=""
if [ "$no_install" = 0 ]; then
  echo "==> Pushing $branch"
  if [ "$branch" = main ]; then
    git push origin main >"$push_log" 2>&1 &
  else
    git push --force-with-lease -u origin "$branch" >"$push_log" 2>&1 &
  fi
  push_pid=$!
fi

# Start installing each app the instant its build finishes (bash 3.2-safe).
mac_done=0
ios_done=0
[ -z "$mac_build_pid" ] && mac_done=1
[ -z "$ios_build_pid" ] && ios_done=1
mac_install_pid=""
ios_install_pid=""
build_failed=0
rm -f "$LOG_DIR/ship-install-mac.secs" "$LOG_DIR/ship-install-ios.secs"

while [ "$mac_done" = 0 ] || [ "$ios_done" = 0 ]; do
  if [ "$mac_done" = 0 ] && [ -f "$LOG_DIR/ship-build-mac.rc" ]; then
    mac_done=1
    if ! wait "$mac_build_pid"; then
      grep -E "error:" "$LOG_DIR/ship-build-mac.log" | tail -20 >&2 || true
      echo "macOS Release build failed; full log: $LOG_DIR/ship-build-mac.log" >&2
      build_failed=1
    elif [ "$no_install" = 0 ]; then
      APP="$DERIVED_MAC/Build/Products/Release/cTerm.app"
      echo "==> Installing macOS app to $INSTALL"
      (
        t0=$SECONDS
        rsync -a --delete "$APP/" "$INSTALL/"
        codesign --verify "$INSTALL"
        mkdir -p "$HOME/.local/bin"
        if [ ! -e "$HOME/.local/bin/cterm" ] || [ -L "$HOME/.local/bin/cterm" ]; then
          ln -sf "$INSTALL/Contents/Helpers/cterm" "$HOME/.local/bin/cterm"
        fi
        echo $((SECONDS - t0)) >"$LOG_DIR/ship-install-mac.secs"
      ) &
      mac_install_pid=$!
    fi
  fi
  if [ "$ios_done" = 0 ] && [ -f "$LOG_DIR/ship-build-ios.rc" ]; then
    ios_done=1
    if ! wait "$ios_build_pid"; then
      grep -E "error:" "$LOG_DIR/ship-build-ios.log" | tail -20 >&2 || true
      echo "iOS Release build failed; full log: $LOG_DIR/ship-build-ios.log" >&2
      build_failed=1
    elif [ "$no_install" = 0 ]; then
      [ -n "$resolve_ios_device_pid" ] && wait "$resolve_ios_device_pid" || true
      resolved_udid="$(cat "$ios_device_file" 2>/dev/null || true)"
      if [ -z "$resolved_udid" ]; then
        echo "No paired physical iOS device found (connect iPhone or pass --device <UDID>)" >&2
        build_failed=1
      else
        IOS_APP="$DERIVED_IOS/Build/Products/Release-iphoneos/ctermIOS.app"
        echo "==> Installing iOS app to device $resolved_udid"
        (
          t0=$SECONDS
          xcrun devicectl device install app --device "$resolved_udid" "$IOS_APP" >"$LOG_DIR/ship-install-ios.log" 2>&1
          echo $((SECONDS - t0)) >"$LOG_DIR/ship-install-ios.secs"
        ) &
        ios_install_pid=$!
      fi
    fi
  fi
  if [ "$mac_done" = 0 ] || [ "$ios_done" = 0 ]; then
    sleep 0.1
  fi
done

install_failed=0
if [ -n "$mac_install_pid" ] && ! wait "$mac_install_pid"; then
  echo "macOS install failed" >&2
  install_failed=1
fi
if [ -n "$ios_install_pid" ] && ! wait "$ios_install_pid"; then
  cat "$LOG_DIR/ship-install-ios.log" >&2
  echo "iOS install failed; full log: $LOG_DIR/ship-install-ios.log" >&2
  install_failed=1
fi
[ "$build_failed" = 0 ] && [ "$install_failed" = 0 ] || exit 1
if [ -n "$push_pid" ]; then
  if ! wait "$push_pid"; then
    cat "$push_log" >&2
    echo "git push failed; full log: $push_log" >&2
    exit 1
  fi
fi

deploy_secs=0
if [ "$deploy_mac" = 1 ]; then
  if [ "$build_macos" = 0 ] || [ "$no_install" = 1 ]; then
    echo "==> Skipping --deploy (macOS build/install disabled)"
  else
    deploy_t0=$SECONDS
    deploy_args=(--app "$INSTALL")
    if [ -n "$deploy_hosts" ]; then
      IFS=',' read -r -a split_deploy_hosts <<<"$deploy_hosts"
      for dh in "${split_deploy_hosts[@]+"${split_deploy_hosts[@]}"}"; do
        [ -n "$dh" ] && deploy_args+=("$dh")
      done
    fi
    "$ROOT/Scripts/deploy-mac.sh" "${deploy_args[@]}"
    deploy_secs=$((SECONDS - deploy_t0))
  fi
fi

mac_build_secs="$(cat "$LOG_DIR/ship-build-mac.secs" 2>/dev/null || echo 0)"
ios_build_secs="$(cat "$LOG_DIR/ship-build-ios.secs" 2>/dev/null || echo 0)"
mac_inst_secs="$(cat "$LOG_DIR/ship-install-mac.secs" 2>/dev/null || echo 0)"
ios_inst_secs="$(cat "$LOG_DIR/ship-install-ios.secs" 2>/dev/null || echo 0)"
total_secs=$((SECONDS - ship_start))

deploy_summary=""
[ "$deploy_mac" = 1 ] && deploy_summary=", deploy ${deploy_secs}s"
echo "==> Shipped $(git rev-parse --short HEAD) ($branch) in ${total_secs}s (rebase ${rebase_secs}s, stage ${stage_secs}s, tests ${test_secs}s, mac ${mac_build_secs}s+${mac_inst_secs}s, ios ${ios_build_secs}s+${ios_inst_secs}s${deploy_summary})"
if [ "$build_macos" = 1 ] && [ "$no_install" = 0 ]; then
  echo "==> Relaunch cTerm on macOS to use it"
fi
if [ "$build_macos" = 0 ]; then
  echo "==> iOS-only ship; macOS app and cterm-mux untouched"
elif [ "$mux_skipped" = 1 ]; then
  echo "==> No Linux cterm-mux bundled; Linux hosts need a compatible cterm-mux already installed"
elif [ "$mux_stale" = 1 ]; then
  cat <<EOF

!!! RESTART REQUIRED: cterm-mux changed ($(grep 'static let daemonBuildTag = ' cterm/Mux/MuxProtocol.swift | cut -d'"' -f2)).
!!! Relaunching cTerm does NOT update running servers; they keep the old mux code.
!!! Local: File > Restart Server in a local window (ends all local terminals).
!!! Remote: File > Restart Server in each remote host's window (tab bar shows "host *").
EOF
else
  echo "==> No cterm-mux change; no server restart needed"
fi
