#!/usr/bin/env bash
set -euo pipefail

# Build patched GhosttyKit + GhosttyVt into Vendor/ghostty/macos, recording the hash of the
# sources they were built from in Vendor/ghostty/macos/ghostty.source.
# Usage: Scripts/build-ghostty.sh
#        Scripts/build-ghostty.sh --source-hash   (print the hash of the current sources)

ghostty_repo="https://github.com/ghostty-org/ghostty.git"
expected_commit="83fb95624b0439ee660c2679b43b38c8b63769cd"
expected_zig="0.17.1"
root="$(cd "$(dirname "$0")/.." && pwd)"
vendor_ghostty="$root/Vendor/ghostty"
ghostty="$root/.build/ghostty-source-$expected_commit-v4"
tsp_patch="$root/Patches/ghostty-tsp.patch"

source_hash() {
  cat "$root/Scripts/build-ghostty.sh" "$tsp_patch" | shasum -a 256 | cut -d' ' -f1
}

if [[ "${1:-}" == "--source-hash" ]]; then
  source_hash
  exit 0
fi
ghostty_source_hash="$(source_hash)"

if [[ ! -d "$vendor_ghostty/.git" && ! -f "$vendor_ghostty/.git" ]]; then
  mkdir -p "$(dirname "$vendor_ghostty")"
  git clone --no-checkout "$ghostty_repo" "$vendor_ghostty"
  git -C "$vendor_ghostty" checkout --detach "$expected_commit"
fi

mkdir -p "$root/.build"
if [[ ! -e "$ghostty/.git" ]]; then
  git -C "$vendor_ghostty" worktree add --detach "$ghostty" "$expected_commit"
fi
actual_commit="$(git -C "$ghostty" rev-parse HEAD 2>/dev/null || true)"
if [[ "$actual_commit" != "$expected_commit" ]]; then
  echo "error: Ghostty source is '$actual_commit'; expected '$expected_commit'" >&2
  exit 1
fi


# The worktree keeps the patch applied between builds. A copy of the applied revision lets a
# changed patch replace it instead of failing to apply on top of it.
applied_patch="$ghostty.cterm-applied.patch"
if ! git -C "$ghostty" apply --reverse --check "$tsp_patch" 2>/dev/null; then
  if [[ -f "$applied_patch" ]] && git -C "$ghostty" apply --reverse --check "$applied_patch" 2>/dev/null; then
    git -C "$ghostty" apply --reverse "$applied_patch"
  fi
  if ! git -C "$ghostty" apply --check "$tsp_patch" 2>/dev/null; then
    echo "error: failed to apply $tsp_patch cleanly to $ghostty" >&2
    exit 1
  fi
  git -C "$ghostty" apply "$tsp_patch"
fi
cp "$tsp_patch" "$applied_patch"
actual_zig="$(zig version 2>/dev/null || true)"
if [[ "$actual_zig" != "$expected_zig" ]]; then
  echo "error: Zig version is '$actual_zig'; expected '$expected_zig'" >&2
  exit 1
fi

# Dependencies and compiler caches are kept outside the source worktree.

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

ZIG_GLOBAL_CACHE_DIR="$build_cache" zig build \
  --system "$system_deps" \
  -Dapp-runtime=none \
  -Dsentry=false \
  -Demit-lib-vt=true \
  -Demit-xcframework=true \
  -Demit-macos-app=false \
  -Demit-docs=false \
  -Dxcframework-target=universal \
  -Demit-terminfo=false \
  -Demit-termcap=false \
  -Demit-themes=false \
  -Doptimize=ReleaseFast

ghostty_vt="$ghostty/zig-out/lib/ghostty-vt.xcframework"
ghostty_kit="$ghostty/macos/GhosttyKit.xcframework"
install_dir="$vendor_ghostty/macos"
[[ -d "$ghostty_kit" ]] || {
  echo "error: GhosttyKit.xcframework was not produced" >&2
  exit 1
}
[[ -d "$ghostty_vt" ]] || {
  echo "error: ghostty-vt.xcframework was not produced" >&2
  exit 1
}
mkdir -p "$install_dir"
rm -f "$install_dir/ghostty.source"
rm -rf "$install_dir/GhosttyKit.xcframework" "$install_dir/GhosttyVt.xcframework"
cp -R "$ghostty_kit" "$install_dir/GhosttyKit.xcframework"
cp -R "$ghostty_vt" "$install_dir/GhosttyVt.xcframework"
echo "$ghostty_source_hash" > "$install_dir/ghostty.source"
