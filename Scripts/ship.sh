#!/usr/bin/env bash
set -euo pipefail

# Commit, rebase, push, Release build, and install into /Applications.
# Usage: Scripts/ship.sh [-m <commit message>]
#   -m  stage every change (`git add -A`) and commit it with this message first.
#       Without -m the working tree must already be clean.
# Rebases onto origin/<branch> when it exists; on a feature branch also onto origin/main
# (feature branches are then force-pushed with lease). Never quits or relaunches the running cTerm.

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
