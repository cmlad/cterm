#!/usr/bin/env bash
set -euo pipefail

ghostty_repo="https://github.com/ghostty-org/ghostty.git"
expected_commit="83fb95624b0439ee660c2679b43b38c8b63769cd"
expected_zig="0.17.1"
root="$(cd "$(dirname "$0")/.." && pwd)"
ghostty="$root/Vendor/ghostty"

if [[ ! -d "$ghostty/.git" && ! -f "$ghostty/.git" ]]; then
  mkdir -p "$(dirname "$ghostty")"
  git clone --no-checkout "$ghostty_repo" "$ghostty"
  git -C "$ghostty" checkout --detach "$expected_commit"
fi

actual_commit="$(git -C "$ghostty" rev-parse HEAD 2>/dev/null || true)"
if [[ "$actual_commit" != "$expected_commit" ]]; then
  echo "error: Ghostty HEAD is '$actual_commit'; expected '$expected_commit'" >&2
  echo "hint: run 'git -C Vendor/ghostty fetch origin && git -C Vendor/ghostty checkout --detach $expected_commit'" >&2
  exit 1
fi

tsp_patch="$root/Patches/ghostty-tsp.patch"
if [[ -f "$tsp_patch" ]]; then
  if git -C "$ghostty" apply --check "$tsp_patch" 2>/dev/null; then
    git -C "$ghostty" apply "$tsp_patch"
  elif ! git -C "$ghostty" apply --reverse --check "$tsp_patch" 2>/dev/null; then
    echo "error: failed to apply $tsp_patch cleanly to Vendor/ghostty" >&2
    exit 1
  fi
fi
actual_zig="$(zig version 2>/dev/null || true)"
if [[ "$actual_zig" != "$expected_zig" ]]; then
  echo "error: Zig version is '$actual_zig'; expected '$expected_zig'" >&2
  exit 1
fi

mkdir -p "$root/.build"

# Zig 0.17.1 cannot safely reuse the normalized package archives it creates
# as its regular global cache. Prepare them as a system package directory
# instead, following Ghostty's packaging workflow.
fetch_cache="$root/.build/zig-fetch-cache-$expected_zig"
build_cache="$root/.build/zig-build-cache-$expected_zig"
system_deps="$root/.build/ghostty-system-deps-$expected_commit-$expected_zig"
system_deps_stamp="$system_deps.cterm-complete"

if [[ ! -f "$system_deps_stamp" ]]; then
  mkdir -p "$fetch_cache"

  if [[ -z "${SSL_CERT_FILE:-}" && -r /etc/ssl/cert.pem ]]; then
    export SSL_CERT_FILE=/etc/ssl/cert.pem
  fi

  ZIG_GLOBAL_CACHE_DIR="$fetch_cache" \
    "$ghostty/nix/build-support/fetch-zig-cache.sh"

  temporary_deps="$(mktemp -d "$root/.build/ghostty-system-deps.XXXXXX")"
  cleanup() {
    if [[ -n "${temporary_deps:-}" && -d "$temporary_deps" ]]; then
      rm -rf "$temporary_deps"
    fi
  }
  trap cleanup EXIT

  archives=("$fetch_cache"/p/*.tar.gz)
  if [[ ! -e "${archives[0]}" ]]; then
    echo "error: Ghostty dependency fetch produced no package archives" >&2
    exit 1
  fi

  for archive in "${archives[@]}"; do
    tar -xzf "$archive" -C "$temporary_deps"
  done

  # Zig 0.17.1's cache archive preserves the source archive's root directory
  # beneath the package hash. `zig build --system` expects package files
  # directly beneath that hash, so remove a sole extra directory level.
  for package in "$temporary_deps"/*; do
    entry_count="$(find "$package" -mindepth 1 -maxdepth 1 -print | awk 'END { print NR }')"
    only_directory="$(find "$package" -mindepth 1 -maxdepth 1 -type d -print -quit)"
    if [[ "$entry_count" == "1" && -n "$only_directory" ]]; then
      normalized="$package.cterm-normalized"
      mv "$only_directory" "$normalized"
      rmdir "$package"
      mv "$normalized" "$package"
    fi
  done

  rm -rf "$system_deps"
  mv "$temporary_deps" "$system_deps"
  temporary_deps=""
  touch "$system_deps_stamp"
  trap - EXIT
fi

mkdir -p "$build_cache"
cd "$ghostty"
ZIG_GLOBAL_CACHE_DIR="$build_cache" zig build \
  --system "$system_deps" \
  -Dapp-runtime=none \
  -Dsentry=false \
  -Demit-xcframework=true \
  -Demit-macos-app=false \
  -Demit-docs=false \
  -Dxcframework-target=universal \
  -Demit-terminfo=false \
  -Demit-termcap=false \
  -Demit-themes=false \
  -Doptimize=ReleaseFast
