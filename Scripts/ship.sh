#!/usr/bin/env bash
set -euo pipefail

# Commit, rebase, test-gate, push, Release build, and install into /Applications.
# Usage: Scripts/ship.sh [--fast] [--wmo] [--universal] [--skip-tests] [-m <commit message>]
#   -m           stage every change (`git add -A`) and commit it with this message first.
#                Without -m the working tree must already be clean.
#   --fast       local-only install: skip Linux cterm-mux and Linux cterm-net rebuilds.
#   --wmo        build Swift with whole-module optimization (slower; default is incremental -O).
#   --universal  build universal macOS cterm-net and allow non-active archs in Xcode.
#   --skip-tests bypass the path-aware pre-ship test gate (non-code or emergency ships only).
# Rebases onto origin/<branch> when it exists; on a feature branch also onto origin/main
# (feature branches are then force-pushed with lease). Never quits or relaunches the running cTerm.
# Rebuilds GhosttyKit/GhosttyVt (Scripts/build-ghostty.sh) when that script or
# Patches/ghostty-tsp.patch changed since the last build, so Release never links stale ones.
# Rebuilds the bundled Linux cterm-mux when its sources changed since the last build; if
# daemonBuildTag was not bumped since then, bumps it in its own commit so remote hosts update.
# Without Docker, omits Linux cterm-mux if it needs a rebuild.
# Rebuilds cterm-net (ctermNet/, Rust) when its sources changed since the last build.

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
mkdir -p "$ROOT/.build"
DERIVED="$ROOT/.build/DerivedData-release"
APP="$DERIVED/Build/Products/Release/cTerm.app"
INSTALL="/Applications/cTerm.app"

resolve_build_file() {
  local rel="$1"
  if [ -f "$ROOT/.build/$rel" ]; then
    printf '%s\n' "$ROOT/.build/$rel"
  elif [ "$COMMON_ROOT" != "$ROOT" ] && [ -f "$COMMON_ROOT/.build/$rel" ]; then
    printf '%s\n' "$COMMON_ROOT/.build/$rel"
  else
    printf '%s\n' "$ROOT/.build/$rel"
  fi
}

message=""
fast=0
wmo=0
universal=0
skip_tests=0
while [ $# -gt 0 ]; do
  case "$1" in
    -m) message="${2:?commit message required}"; shift 2 ;;
    --fast) fast=1; shift ;;
    --wmo) wmo=1; shift ;;
    --universal) universal=1; shift ;;
    --skip-tests) skip_tests=1; shift ;;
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

echo "==> Rebasing $branch"
git fetch origin
if git rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null; then
  git rebase "origin/$branch"
fi
if [ "$branch" != main ]; then
  git rebase origin/main
fi

run_pre_ship_tests() {
  local base=""
  if git rev-parse --verify --quiet "refs/remotes/origin/main" >/dev/null; then
    base="origin/main"
  elif git rev-parse --verify --quiet HEAD~1 >/dev/null; then
    base="HEAD~1"
  fi
  [ -n "$base" ] || return 0

  local changed
  changed="$(git diff --name-only "$base..HEAD" 2>/dev/null || true)"
  if [ -z "$changed" ]; then
    echo "==> No new commits ahead of $base; skipping pre-ship tests"
    return 0
  fi

  local test_targets=()
  add_target() {
    local t="$1"
    local existing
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

  if [ "${#test_targets[@]}" -eq 0 ]; then
    echo "==> No gated macOS app/mux source changes; skipping pre-ship tests"
    return 0
  fi

  local test_start=$SECONDS
  local test_log="$ROOT/.build/ship-test.log"
  local test_derived="$ROOT/.build/DerivedData-ship-test"
  local test_snaps="$ROOT/.build/snapshots-ship-test"
  mkdir -p "$test_snaps"
  echo "==> Running pre-ship test gate (${#test_targets[@]} suite(s))"
  env -u CTERM_MUX_SOCKET -u CTERM_CONTROL_SOCKET -u TERN_PANE_SOCKET -u TERN_BLOCK_ID \
    "TEST_RUNNER_CTERM_SNAPSHOT_DIR=$test_snaps" \
    xcodebuild -project cterm.xcodeproj -scheme ctermTests -configuration Debug \
      -derivedDataPath "$test_derived" \
      "${test_targets[@]}" \
      test >"$test_log" 2>&1 || {
        grep -E "error:|failed \(|XCTAssert|Assertion Failure|VisualInvariantAudit|ViewLayoutAudit" "$test_log" | tail -40 >&2 || true
        echo "Pre-ship test gate FAILED; refusing to push or install. Full log: $test_log" >&2
        exit 1
      }
  echo "==> Pre-ship test gate PASSED in $((SECONDS - test_start))s"
}

if [ "$skip_tests" = 0 ]; then
  run_pre_ship_tests
else
  echo "==> --skip-tests set; bypassing pre-ship test gate"
fi

ghostty_source="$ROOT/Vendor/ghostty/macos/ghostty.source"
if [ "$(cat "$ghostty_source" 2>/dev/null)" != "$(Scripts/build-ghostty.sh --source-hash)" ]; then
  echo "==> Building GhosttyKit"
  Scripts/build-ghostty.sh >"$ROOT/.build/ship-ghostty.log" 2>&1 || {
    tail -20 "$ROOT/.build/ship-ghostty.log" >&2
    echo "GhosttyKit build failed; full log: $ROOT/.build/ship-ghostty.log" >&2
    exit 1
  }
fi

sherpa_source="$ROOT/Vendor/sherpa-onnx/macos/sherpa-onnx.source"
if [ "$(cat "$sherpa_source" 2>/dev/null)" != "$(Scripts/build-sherpa-onnx.sh --source-hash)" ]; then
  echo "==> Staging sherpa-onnx"
  Scripts/build-sherpa-onnx.sh >"$ROOT/.build/ship-sherpa-onnx.log" 2>&1 || {
    tail -20 "$ROOT/.build/ship-sherpa-onnx.log" >&2
    echo "sherpa-onnx staging failed; full log: $ROOT/.build/ship-sherpa-onnx.log" >&2
    exit 1
  }
fi

mux_hash="$(Scripts/build-linux-mux.sh --source-hash)"
mux_stale=0
for arch in x86_64 arm64; do
  binary="$(resolve_build_file "linux-mux/cterm-mux-linux-$arch")"
  if [ ! -f "$binary" ] || [ "$(cat "$binary.source" 2>/dev/null)" != "$mux_hash" ]; then
    mux_stale=1
  fi
done
mux_skipped=0
mux_pid=""
if [ "$fast" = 1 ] && [ "$mux_stale" = 1 ]; then
  echo "==> Fast mode; skipping Linux cterm-mux rebuild"
  mux_skipped=1
elif [ "$mux_stale" = 1 ] && ! command -v docker >/dev/null 2>&1; then
  echo "==> Docker is unavailable; continuing without bundled Linux cterm-mux"
  mux_skipped=1
elif [ "$mux_stale" = 1 ]; then
  protocol="cterm/Mux/MuxProtocol.swift"
  tag="$(grep 'static let daemonBuildTag = ' "$protocol" | cut -d'"' -f2)"
  mux_version_file="$(resolve_build_file "linux-mux/cterm-mux-linux-x86_64.version")"
  if [ "$(cat "$mux_version_file" 2>/dev/null)" = "$tag" ]; then
    build="${tag##*.}"
    new_tag="${tag%.*}.$((build + 1))"
    echo "==> Bumping $tag → $new_tag"
    sed -i '' "s/static let daemonBuildTag = \"$tag\"/static let daemonBuildTag = \"$new_tag\"/" "$protocol"
    git commit -m "chore(mux): bump to $new_tag" -- "$protocol"
  fi
  echo "==> Building Linux cterm-mux"
  Scripts/build-linux-mux.sh >"$ROOT/.build/ship-linux-mux.log" 2>&1 &
  mux_pid=$!
fi

net_hash="$(Scripts/build-net.sh --source-hash)"
net_pid=""
net_targets=()
net_is_fresh() {
  local bin
  bin="$(resolve_build_file "net/cterm-net-$1")"
  [ -f "$bin" ] && [ "$(cat "$bin.source" 2>/dev/null || true)" = "$net_hash" ]
}
if [ "$fast" = 1 ]; then
  net_is_fresh macos || net_targets+=(macos)
else
  net_is_fresh macos || net_targets+=(macos)
  net_is_fresh linux-x86_64 || net_targets+=(x86_64)
  net_is_fresh linux-arm64 || net_targets+=(arm64)
fi
if [ "${#net_targets[@]}" -gt 0 ]; then
  net_lib="ctermNet/src/lib.rs"
  net_tag="$(grep 'pub const NET_BUILD_TAG: &str = ' "$net_lib" | cut -d'"' -f2)"
  net_should_bump=0
  for target in "${net_targets[@]}"; do
    case "$target" in
      macos) ver_rel="net/cterm-net-macos.version" ;;
      x86_64) ver_rel="net/cterm-net-linux-x86_64.version" ;;
      arm64) ver_rel="net/cterm-net-linux-arm64.version" ;;
      *) ver_rel="" ;;
    esac
    if [ -n "$ver_rel" ]; then
      net_version_file="$(resolve_build_file "$ver_rel")"
      if [ -n "$net_tag" ] && [ "$(cat "$net_version_file" 2>/dev/null)" = "$net_tag" ]; then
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
    if [ "$fast" = 1 ]; then
      net_targets=(macos)
    else
      net_targets=(macos x86_64 arm64)
    fi
  fi
  net_flags=()
  [ "$universal" = 1 ] && net_flags+=(--universal)
  echo "==> Building cterm-net (${net_targets[*]})"
  Scripts/build-net.sh ${net_flags[@]+"${net_flags[@]}"} "${net_targets[@]}" >"$ROOT/.build/ship-net.log" 2>&1 &
  net_pid=$!
fi

push_log="$ROOT/.build/ship-push.log"
echo "==> Pushing $branch"
if [ "$branch" = main ]; then
  git push origin main >"$push_log" 2>&1 &
else
  git push --force-with-lease -u origin "$branch" >"$push_log" 2>&1 &
fi
push_pid=$!

if [ -n "$mux_pid" ]; then
  if ! wait "$mux_pid"; then
    tail -20 "$ROOT/.build/ship-linux-mux.log" >&2
    echo "Linux cterm-mux build failed; full log: $ROOT/.build/ship-linux-mux.log" >&2
    exit 1
  fi
fi
if [ -n "$net_pid" ]; then
  if ! wait "$net_pid"; then
    tail -20 "$ROOT/.build/ship-net.log" >&2
    echo "cterm-net build failed; full log: $ROOT/.build/ship-net.log" >&2
    exit 1
  fi
fi

echo "==> Building Release"
log="$ROOT/.build/ship-build.log"
xcode_extra=()
if [ "$wmo" = 1 ]; then
  xcode_extra+=(SWIFT_COMPILATION_MODE=wholemodule)
else
  xcode_extra+=(SWIFT_COMPILATION_MODE=incremental)
fi
if [ "$universal" = 0 ]; then
  xcode_extra+=(ONLY_ACTIVE_ARCH=YES)
fi
CTERM_NET_SOURCE_HASH="$net_hash" xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Release \
  -derivedDataPath "$DERIVED" CTERM_SKIP_LINUX_MUX="$mux_skipped" \
  ${xcode_extra[@]+"${xcode_extra[@]}"} build >"$log" 2>&1 || {
  grep -E "error:" "$log" | tail -20 >&2
  echo "Build failed; full log: $log" >&2
  exit 1
}

if ! wait "$push_pid"; then
  cat "$push_log" >&2
  echo "git push failed; full log: $push_log" >&2
  exit 1
fi

echo "==> Installing to $INSTALL"
rsync -a --delete "$APP/" "$INSTALL/"
codesign --verify --deep "$INSTALL"
mkdir -p "$HOME/.local/bin"
if [ ! -e "$HOME/.local/bin/cterm" ] || [ -L "$HOME/.local/bin/cterm" ]; then
  ln -sf "$INSTALL/Contents/Helpers/cterm" "$HOME/.local/bin/cterm"
fi
echo "==> Installed $(git rev-parse --short HEAD) ($branch) in $((SECONDS - ship_start))s; relaunch cTerm to use it"
if [ "$mux_skipped" = 1 ]; then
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
