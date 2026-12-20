#!/usr/bin/env bash
set -euo pipefail

# Commit, rebase, push, Release build, and install into /Applications.
# Usage: Scripts/ship.sh [-m <commit message>]
#   -m  stage every change (`git add -A`) and commit it with this message first.
#       Without -m the working tree must already be clean.
# Rebases onto origin/<branch> when it exists; on a feature branch also onto origin/main
# (feature branches are then force-pushed with lease). Never quits or relaunches the running cTerm.
# Rebuilds GhosttyKit/GhosttyVt (Scripts/build-ghostty.sh) when that script or
# Patches/ghostty-tsp.patch changed since the last build, so Release never links stale ones.
# Rebuilds the bundled Linux cterm-mux when its sources changed since the last build; if
# daemonBuildTag was not bumped since then, bumps it in its own commit so remote hosts update.
# Rebuilds cterm-net (ctermNet/, Rust) when its sources changed since the last build.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
DERIVED="$ROOT/.build/DerivedData-release"
APP="$DERIVED/Build/Products/Release/cTerm.app"
INSTALL="/Applications/cTerm.app"

message=""
while [ $# -gt 0 ]; do
  case "$1" in
    -m) message="${2:?commit message required}"; shift 2 ;;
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

ghostty_source="$ROOT/Vendor/ghostty/macos/ghostty.source"
if [ "$(cat "$ghostty_source" 2>/dev/null)" != "$(Scripts/build-ghostty.sh --source-hash)" ]; then
  echo "==> Building GhosttyKit"
  Scripts/build-ghostty.sh >"$ROOT/.build/ship-ghostty.log" 2>&1 || {
    tail -20 "$ROOT/.build/ship-ghostty.log" >&2
    echo "GhosttyKit build failed; full log: $ROOT/.build/ship-ghostty.log" >&2
    exit 1
  }
fi

mux_out="$ROOT/.build/linux-mux"
mux_hash="$(Scripts/build-linux-mux.sh --source-hash)"
mux_stale=0
for arch in x86_64 arm64; do
  [ "$(cat "$mux_out/cterm-mux-linux-$arch.source" 2>/dev/null)" = "$mux_hash" ] || mux_stale=1
done
if [ "$mux_stale" = 1 ]; then
  protocol="cterm/Mux/MuxProtocol.swift"
  tag="$(grep 'static let daemonBuildTag = ' "$protocol" | cut -d'"' -f2)"
  if [ "$(cat "$mux_out/cterm-mux-linux-x86_64.version" 2>/dev/null)" = "$tag" ]; then
    build="${tag##*.}"
    new_tag="${tag%.*}.$((build + 1))"
    echo "==> Bumping $tag → $new_tag"
    sed -i '' "s/static let daemonBuildTag = \"$tag\"/static let daemonBuildTag = \"$new_tag\"/" "$protocol"
    git commit -m "chore(mux): bump to $new_tag" -- "$protocol"
  fi
  echo "==> Building Linux cterm-mux"
  Scripts/build-linux-mux.sh >"$ROOT/.build/ship-linux-mux.log" 2>&1 || {
    tail -20 "$ROOT/.build/ship-linux-mux.log" >&2
    echo "Linux cterm-mux build failed; full log: $ROOT/.build/ship-linux-mux.log" >&2
    exit 1
  }
fi

net_hash="$(Scripts/build-net.sh --source-hash)"
for name in macos linux-x86_64 linux-arm64; do
  if [ "$(cat "$ROOT/.build/net/cterm-net-$name.source" 2>/dev/null)" != "$net_hash" ]; then
    echo "==> Building cterm-net"
    Scripts/build-net.sh >"$ROOT/.build/ship-net.log" 2>&1 || {
      tail -20 "$ROOT/.build/ship-net.log" >&2
      echo "cterm-net build failed; full log: $ROOT/.build/ship-net.log" >&2
      exit 1
    }
    break
  fi
done

echo "==> Pushing $branch"
if [ "$branch" = main ]; then
  git push origin main
else
  git push --force-with-lease -u origin "$branch"
fi

echo "==> Building Release"
log="$ROOT/.build/ship-build.log"
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Release \
  -derivedDataPath "$DERIVED" build >"$log" 2>&1 || {
  grep -E "error:" "$log" | tail -20 >&2
  echo "Build failed; full log: $log" >&2
  exit 1
}

echo "==> Installing to $INSTALL"
rsync -a --delete "$APP/" "$INSTALL/"
codesign --verify --deep "$INSTALL"
echo "==> Installed $(git rev-parse --short HEAD) ($branch); relaunch cTerm to use it"
if [ "$mux_stale" = 1 ]; then
  cat <<EOF

!!! RESTART REQUIRED: cterm-mux changed ($(grep 'static let daemonBuildTag = ' cterm/Mux/MuxProtocol.swift | cut -d'"' -f2)).
!!! Relaunching cTerm does NOT update running servers; they keep the old mux code.
!!! Local: File > Restart Server in a local window (ends all local terminals).
!!! Remote: File > Restart Server in each remote host's window (tab bar shows "host *").
EOF
else
  echo "==> No cterm-mux change; no server restart needed"
fi
