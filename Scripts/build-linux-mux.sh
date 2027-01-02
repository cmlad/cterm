#!/usr/bin/env bash
set -euo pipefail

# Build static Linux cterm-mux binaries (x86_64 and/or arm64) on macOS using:
#   1. Local Zig 0.17.1 to cross-compile patched libghostty-vt.a (*-linux-musl)
#   2. Native Swift 6.4.4 (via swiftly) + official Swift Static Linux SDK (preferred, no VM),
#      or Docker (swift:6.1 + Static Linux SDK) as fallback
#
# Output:
#   .build/linux-mux/cterm-mux-linux-x86_64
#   .build/linux-mux/cterm-mux-linux-arm64
#   .build/linux-mux/cterm-mux-linux-<arch>.version  (daemonBuildTag; checked when bundling)
#   .build/linux-mux/cterm-mux-linux-<arch>.source   (hash of the sources it was built from)
#
# Usage: Scripts/build-linux-mux.sh [arch...]
#        Scripts/build-linux-mux.sh --source-hash  (print the hash of the current sources)
#        Scripts/build-linux-mux.sh --can-build    (exit 0 if swiftly or docker is available)

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
common_git_dir="$(git -C "$root_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
if [[ -n "$common_git_dir" ]]; then
  common_root="$(dirname "$common_git_dir")"
else
  common_root="$root_dir"
fi
ghostty_commit="83fb95624b0439ee660c2679b43b38c8b63769cd"
ghostty_worktree="$root_dir/.build/ghostty-source-${ghostty_commit}-v4"
if [[ ! -d "$ghostty_worktree" && "$common_root" != "$root_dir" && -d "$common_root/.build/ghostty-source-${ghostty_commit}-v4" ]]; then
  ghostty_worktree="$common_root/.build/ghostty-source-${ghostty_commit}-v4"
fi
zig_cache_dir="$root_dir/.build/zig-build-cache-0.17.1"
if [[ ! -d "$zig_cache_dir" && "$common_root" != "$root_dir" && -d "$common_root/.build/zig-build-cache-0.17.1" ]]; then
  zig_cache_dir="$common_root/.build/zig-build-cache-0.17.1"
fi
system_deps="$root_dir/.build/ghostty-system-deps-${ghostty_commit}-0.17.1"
if [[ ! -d "$system_deps" && "$common_root" != "$root_dir" && -d "$common_root/.build/ghostty-system-deps-${ghostty_commit}-0.17.1" ]]; then
  system_deps="$common_root/.build/ghostty-system-deps-${ghostty_commit}-0.17.1"
fi
out_dir="$root_dir/.build/linux-mux"
pkg_dir="$root_dir/.build/linux-mux-pkg"
swift_version="6.4.4"
sdk_version="swift-6.4.4-RELEASE_static-linux-0.1.0"
sdk_url="https://download.swift.org/swift-6.4.4-release/static-sdk/swift-6.4.4-RELEASE/${sdk_version}.artifactbundle.tar.gz"
sdk_checksum="3360d7f1266fa76c74dd5ab91faab000486d536b3fcebea7166e36580c398e2c"
docker_image="cterm-swift-static-linux:6.1"
docker_sdk_version="swift-6.1-RELEASE_static-linux-0.0.1"
docker_sdk_url="https://download.swift.org/swift-6.1-release/static-sdk/swift-6.1-RELEASE/${docker_sdk_version}.artifactbundle.tar.gz"
docker_sdk_checksum="111c6f7d280a651208b8c74c0521dd99365d785c1976a6e23162f55f65379ac6"

mux_swift_sources=(
  ctermMux/main.swift
  ctermMux/MuxServer.swift
  ctermMux/MuxServer+Control.swift
  ctermMux/MuxPane.swift
  ctermMux/MuxHolderProtocol.swift
  ctermMux/MuxPaneHolder.swift
  ctermMux/MuxPaneHandle.swift
  ctermMux/MuxWorkspaceTransaction.swift
  cterm/Mux/MuxProtocol.swift
  cterm/Mux/MuxTerminalProfile.swift
  cterm/OmpForkServer.swift
  cterm/Tsp/TspWire.swift
  cterm/Tsp/TspDocument.swift
  cterm/Tsp/TspSession.swift
)

source_hash() {
  (cd "$root_dir" && cat Scripts/build-linux-mux.sh cterm/Mux/MuxProcess.h cterm/Mux/MuxProcess.c "${mux_swift_sources[@]}") \
    | shasum -a 256 | cut -d' ' -f1
}

if [[ "${1:-}" == "--source-hash" ]]; then
  source_hash
  exit 0
fi

backend="${CTERM_LINUX_MUX_BACKEND:-auto}"
if [[ "$backend" == "auto" ]]; then
  if command -v swiftly >/dev/null 2>&1; then
    backend="native"
  elif command -v docker >/dev/null 2>&1; then
    backend="docker"
  else
    backend="none"
  fi
fi

if [[ "${1:-}" == "--can-build" ]]; then
  [[ "$backend" != "none" ]]
  exit $?
fi

mux_version="$(grep 'static let daemonBuildTag = ' "$root_dir/cterm/Mux/MuxProtocol.swift" | cut -d'"' -f2)"
mux_source_hash="$(source_hash)"

archs=("x86_64" "arm64")
if [[ $# -gt 0 ]]; then
  archs=("$@")
fi

if [[ "$backend" == "none" ]]; then
  echo "error: swiftly (recommended: brew install swiftly) or docker is required to build Linux Swift static binaries on macOS" >&2
  exit 1
fi

if [[ ! -d "$ghostty_worktree" || ! -d "$system_deps" ]]; then
  echo "Preparing patched Ghostty worktree via Scripts/build-ghostty.sh..." >&2
  "$root_dir/Scripts/build-ghostty.sh"
fi

if ! command -v zig >/dev/null 2>&1; then
  echo "error: zig 0.17.1 is required" >&2
  exit 1
fi

mkdir -p "$out_dir"

# 1. Cross-compile libghostty-vt.a for each target arch via Zig (skipped when Ghostty is unchanged)
ghostty_hash="$("$root_dir/Scripts/build-ghostty.sh" --source-hash)"
resolve_vt_prefix() {
  local norm_arch="$1"
  local local_prefix="$root_dir/.build/vt-${norm_arch}-linux-musl"
  local common_prefix="$common_root/.build/vt-${norm_arch}-linux-musl"
  if [[ -f "$local_prefix/lib/libghostty-vt.a" && "$(cat "$local_prefix/lib/libghostty-vt.a.source" 2>/dev/null || true)" == "$ghostty_hash" ]]; then
    printf '%s\n' "$local_prefix"
  elif [[ "$common_root" != "$root_dir" && -f "$common_prefix/lib/libghostty-vt.a" && "$(cat "$common_prefix/lib/libghostty-vt.a.source" 2>/dev/null || true)" == "$ghostty_hash" ]]; then
    printf '%s\n' "$common_prefix"
  else
    printf '%s\n' "$local_prefix"
  fi
}
for arch in "${archs[@]}"; do
  case "$arch" in
    x86_64|amd64) zig_arch="x86_64"; norm_arch="x86_64" ;;
    arm64|aarch64) zig_arch="aarch64"; norm_arch="arm64" ;;
    *) echo "error: unsupported arch: $arch" >&2; exit 1 ;;
  esac
  vt_prefix="$(resolve_vt_prefix "$norm_arch")"
  vt_lib="$vt_prefix/lib/libghostty-vt.a"
  if [[ -f "$vt_lib" && "$(cat "$vt_lib.source" 2>/dev/null || true)" == "$ghostty_hash" ]]; then
    continue
  fi
  echo "==> Building libghostty-vt.a for ${zig_arch}-linux-musl..."
  (
    cd "$ghostty_worktree"
    export ZIG_GLOBAL_CACHE_DIR="$zig_cache_dir"
    zig build \
      --cache-dir "$zig_cache_dir" \
      --system "$system_deps" \
      -Demit-lib-vt=true \
      -Dtarget="${zig_arch}-linux-musl" \
      -Doptimize=ReleaseFast \
      --prefix "$vt_prefix"
  )
  test -f "$vt_lib"
  echo "$ghostty_hash" > "$vt_lib.source"
done

# 2. Ensure Swift + Static Linux SDK exists (native via swiftly, or Docker fallback)
if [[ "$backend" == "native" ]]; then
  if ! swiftly run +"$swift_version" swift --version >/dev/null 2>&1; then
    echo "==> Installing Swift $swift_version via swiftly (one-time)..."
    swiftly install "$swift_version" --assume-yes
  fi
  if ! swiftly run +"$swift_version" swift sdk list 2>/dev/null | grep -qxF "$sdk_version"; then
    echo "==> Installing Static Linux SDK $sdk_version (one-time)..."
    swiftly run +"$swift_version" swift sdk install "$sdk_url" --checksum "$sdk_checksum"
  fi
elif [[ "$backend" == "docker" ]]; then
  if ! docker image inspect "$docker_image" >/dev/null 2>&1; then
    echo "==> Building Docker image $docker_image (one-time Static Linux SDK install)..."
    docker_ctx="$root_dir/.build/linux-mux-docker"
    mkdir -p "$docker_ctx"
    cat > "$docker_ctx/Dockerfile" <<EOF
FROM swift:6.1-jammy
RUN swift sdk install "${docker_sdk_url}" --checksum "${docker_sdk_checksum}"
EOF
    docker build -t "$docker_image" "$docker_ctx"
  fi
else
  echo "error: unsupported CTERM_LINUX_MUX_BACKEND=$backend (expected auto, native, or docker)" >&2
  exit 1
fi

# 3. Stage SwiftPM package in .build/linux-mux-pkg incrementally (preserving mtimes for unchanged files)
mkdir -p "$pkg_dir/Sources/CMuxProcess/include" \
         "$pkg_dir/Sources/GhosttyVt" \
         "$pkg_dir/Sources/cterm-mux"

sync_file() {
  local src="$1" dst="$2"
  if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
    cp "$src" "$dst"
  fi
}

sync_content() {
  local dst="$1" tmp="${1}.tmp.$$"
  cat > "$tmp"
  if [[ ! -f "$dst" ]] || ! cmp -s "$tmp" "$dst"; then
    mv "$tmp" "$dst"
  else
    rm -f "$tmp"
  fi
}

sync_file "$root_dir/cterm/Mux/MuxProcess.h" "$pkg_dir/Sources/CMuxProcess/include/MuxProcess.h"
sync_file "$root_dir/cterm/Mux/MuxProcess.c" "$pkg_dir/Sources/CMuxProcess/MuxProcess.c"

sync_content "$pkg_dir/Sources/GhosttyVt/module.modulemap" <<'EOF'
module GhosttyVt [system] {
    header "shim.h"
    link "ghostty-vt"
    export *
}
EOF
sync_content "$pkg_dir/Sources/GhosttyVt/shim.h" <<'EOF'
#include <ghostty/vt.h>
EOF

expected_names=""
for f in "${mux_swift_sources[@]}"; do
  base="$(basename "$f")"
  expected_names="${expected_names}${base}"$'\n'
  sync_file "$root_dir/$f" "$pkg_dir/Sources/cterm-mux/$base"
done
for existing in "$pkg_dir/Sources/cterm-mux"/*.swift; do
  [[ -e "$existing" ]] || continue
  base="$(basename "$existing")"
  if ! printf '%s' "$expected_names" | grep -qxF "$base"; then
    rm -f "$existing"
  fi
done

sync_content "$pkg_dir/Package.swift" <<'EOF'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "cterm-mux-linux",
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
    ],
    targets: [
        .target(
            name: "CMuxProcess",
            path: "Sources/CMuxProcess",
            publicHeadersPath: "include"
        ),
        .systemLibrary(
            name: "GhosttyVt",
            path: "Sources/GhosttyVt"
        ),
        .executableTarget(
            name: "cterm-mux",
            dependencies: [
                "CMuxProcess",
                "GhosttyVt",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/cterm-mux"
        ),
    ]
)
EOF

# 4. Cross-compile static Linux ELF binaries via Swift Static Linux SDK (in parallel)
spm_cache_base="$root_dir/.build/linux-mux-spm-cache"
if [[ ! -d "$spm_cache_base" && "$common_root" != "$root_dir" && -d "$common_root/.build/linux-mux-spm-cache" ]]; then
  mkdir -p "$root_dir/.build"
  cp -Rc "$common_root/.build/linux-mux-spm-cache" "$spm_cache_base" 2>/dev/null || cp -R "$common_root/.build/linux-mux-spm-cache" "$spm_cache_base"
fi
mkdir -p "$spm_cache_base"

pids=()
arch_list=()
for arch in "${archs[@]}"; do
  case "$arch" in
    x86_64|amd64) swift_sdk="x86_64-swift-linux-musl"; norm_arch="x86_64" ;;
    arm64|aarch64) swift_sdk="aarch64-swift-linux-musl"; norm_arch="arm64" ;;
    *) echo "error: unsupported arch: $arch" >&2; exit 1 ;;
  esac

  vt_prefix="$(resolve_vt_prefix "$norm_arch")"
  spm_cache="$root_dir/.build/linux-mux-spm-cache-${norm_arch}"
  if [[ ! -d "$spm_cache" ]]; then
    cp -Rc "$spm_cache_base" "$spm_cache" 2>/dev/null || cp -R "$spm_cache_base" "$spm_cache"
  fi
  echo "==> Building static cterm-mux for ${swift_sdk} (${backend})..."
  (
    if [[ "$backend" == "native" ]]; then
      scratch="$pkg_dir/.build-native-${norm_arch}"
      (
        cd "$pkg_dir"
        swiftly run +"$swift_version" swift build -c release \
          --cache-path "$spm_cache" \
          --scratch-path "$scratch" \
          --swift-sdk "$swift_sdk" \
          -Xcc "-I${vt_prefix}/include" \
          -Xlinker "-L${vt_prefix}/lib" \
          -Xlinker -lghostty-vt \
          -Xlinker --strip-all
        bin="${scratch}/${swift_sdk}/release/cterm-mux"
        if [[ ! -f "$bin" ]]; then
          bin="$(swiftly run +"$swift_version" swift build -c release \
            --cache-path "$spm_cache" \
            --scratch-path "$scratch" \
            --swift-sdk "$swift_sdk" \
            -Xcc "-I${vt_prefix}/include" \
            -Xlinker "-L${vt_prefix}/lib" \
            -Xlinker -lghostty-vt \
            -Xlinker --strip-all \
            --show-bin-path)/cterm-mux"
        fi
        cp "$bin" "$out_dir/cterm-mux-linux-${norm_arch}"
        chmod 755 "$out_dir/cterm-mux-linux-${norm_arch}"
      )
    else
      docker run --rm \
        -v "$pkg_dir:/work" \
        -v "$vt_prefix:/vt:ro" \
        -v "$spm_cache:/spm-cache" \
        -v "$out_dir:/out" \
        -w /work \
        "$docker_image" \
        bash -ceu "
          swift build -c release \
            --cache-path /spm-cache \
            --scratch-path /work/.build-${norm_arch} \
            --swift-sdk ${swift_sdk} \
            -Xcc -I/vt/include \
            -Xlinker -L/vt/lib \
            -Xlinker -lghostty-vt \
            -Xlinker --strip-all
          bin=/work/.build-${norm_arch}/${swift_sdk}/release/cterm-mux
          if [ ! -f \"\$bin\" ]; then
            bin=\$(swift build -c release \
              --cache-path /spm-cache \
              --scratch-path /work/.build-${norm_arch} \
              --swift-sdk ${swift_sdk} \
              -Xcc -I/vt/include \
              -Xlinker -L/vt/lib \
              -Xlinker -lghostty-vt \
              -Xlinker --strip-all \
              --show-bin-path)/cterm-mux
          fi
          cp \"\$bin\" /out/cterm-mux-linux-${norm_arch}
          chmod 755 /out/cterm-mux-linux-${norm_arch}
        "
    fi
    file "$out_dir/cterm-mux-linux-${norm_arch}"
    ls -lh "$out_dir/cterm-mux-linux-${norm_arch}"
    echo "$mux_version" > "$out_dir/cterm-mux-linux-${norm_arch}.version"
    echo "$mux_source_hash" > "$out_dir/cterm-mux-linux-${norm_arch}.source"
  ) &
  pids+=("$!")
  arch_list+=("$norm_arch")
done

failed=0
for i in "${!pids[@]}"; do
  if ! wait "${pids[$i]}"; then
    echo "error: cterm-mux build failed for ${arch_list[$i]}" >&2
    failed=1
  fi
done
[[ "$failed" == 0 ]] || exit 1

echo "==> Done. Built Linux binaries in $out_dir"
