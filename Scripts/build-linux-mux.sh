#!/usr/bin/env bash
set -euo pipefail

# Build static Linux cterm-mux binaries (x86_64 and/or arm64) on macOS using:
#   1. Local Zig 0.17.1 to cross-compile patched libghostty-vt.a (*-linux-musl)
#   2. Docker (swift:6.1 + official Swift Static Linux SDK) to cross-compile static ELF binaries
#
# Output:
#   .build/linux-mux/cterm-mux-linux-x86_64
#   .build/linux-mux/cterm-mux-linux-arm64
#   .build/linux-mux/cterm-mux-linux-<arch>.version  (daemonBuildTag; checked when bundling)
#   .build/linux-mux/cterm-mux-linux-<arch>.source   (hash of the sources it was built from)
#   .build/linux-mux/cterm-linux-x86_64
#   .build/linux-mux/cterm-linux-arm64
#   .build/linux-mux/cterm-linux-<arch>.source       (hash of the CLI sources it was built from)
#
# Usage: Scripts/build-linux-mux.sh [--cli-only] [arch...]
#        Scripts/build-linux-mux.sh --source-hash     (print hash of cterm-mux sources)
#        Scripts/build-linux-mux.sh --cli-source-hash (print hash of cterm CLI sources)

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
ghostty_commit="83fb95624b0439ee660c2679b43b38c8b63769cd"
ghostty_worktree="$root_dir/.build/ghostty-source-${ghostty_commit}-v4"
zig_cache_dir="$root_dir/.build/zig-build-cache-0.17.1"
system_deps="$root_dir/.build/ghostty-system-deps-${ghostty_commit}-0.17.1"
out_dir="$root_dir/.build/linux-mux"
pkg_dir="$root_dir/.build/linux-mux-pkg"
docker_image="cterm-swift-static-linux:6.1"
sdk_version="swift-6.1-RELEASE_static-linux-0.0.1"
sdk_url="https://download.swift.org/swift-6.1-release/static-sdk/swift-6.1-RELEASE/${sdk_version}.artifactbundle.tar.gz"
sdk_checksum="111c6f7d280a651208b8c74c0521dd99365d785c1976a6e23162f55f65379ac6"

mux_swift_sources=(
  ctermMux/main.swift
  ctermMux/MuxServer.swift
  ctermMux/MuxPane.swift
  ctermMux/MuxWorkspaceTransaction.swift
  cterm/Mux/MuxProtocol.swift
  cterm/Mux/MuxTerminalProfile.swift
  cterm/Tsp/TspWire.swift
  cterm/Tsp/TspDocument.swift
  cterm/Tsp/TspSession.swift
)

cli_swift_sources=(
  ctermCli/HostResolver.swift
  ctermCli/PaneAddressing.swift
  ctermCli/ControlConnection.swift
  ctermCli/SkillInstaller.swift
  ctermCli/main.swift
  cterm/Mux/MuxProtocol.swift
  cterm/Mux/MuxPeerTransport.swift
  cterm/Mux/MuxHostStore.swift
  cterm/Mux/SshConfigParser.swift
)

source_hash() {
  (cd "$root_dir" && cat cterm/Mux/MuxProcess.h cterm/Mux/MuxProcess.c "${mux_swift_sources[@]}") \
    | shasum -a 256 | cut -d' ' -f1
}

cli_source_hash() {
  (cd "$root_dir" && cat cterm/Mux/MuxProcess.h cterm/Mux/MuxProcess.c cterm/Mux/MuxStdioProxy.h cterm/Mux/MuxStdioProxy.c "${cli_swift_sources[@]}") \
    | shasum -a 256 | cut -d' ' -f1
}

if [[ "${1:-}" == "--source-hash" ]]; then
  source_hash
  exit 0
fi

if [[ "${1:-}" == "--cli-source-hash" ]]; then
  cli_source_hash
  exit 0
fi

cli_only=0
if [[ "${1:-}" == "--cli-only" ]]; then
  cli_only=1
  shift
fi

mux_version="$(grep 'static let daemonBuildTag = ' "$root_dir/cterm/Mux/MuxProtocol.swift" | cut -d'"' -f2)"
mux_source_hash="$(source_hash)"
cli_hash="$(cli_source_hash)"

archs=("x86_64" "arm64")
if [[ $# -gt 0 ]]; then
  archs=("$@")
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "error: docker is required to build Linux Swift static binaries on macOS" >&2
  exit 1
fi

mkdir -p "$out_dir"

if [[ "$cli_only" == "0" ]]; then
  if [[ ! -d "$ghostty_worktree" || ! -d "$system_deps" ]]; then
    echo "Preparing patched Ghostty worktree via Scripts/build-ghostty.sh..." >&2
    "$root_dir/Scripts/build-ghostty.sh"
  fi

  if ! command -v zig >/dev/null 2>&1; then
    echo "error: zig 0.17.1 is required" >&2
    exit 1
  fi

  # 1. Cross-compile libghostty-vt.a for each target arch via Zig
  for arch in "${archs[@]}"; do
    case "$arch" in
      x86_64|amd64) zig_arch="x86_64"; norm_arch="x86_64" ;;
      arm64|aarch64) zig_arch="aarch64"; norm_arch="arm64" ;;
      *) echo "error: unsupported arch: $arch" >&2; exit 1 ;;
    esac
    vt_prefix="$root_dir/.build/vt-${norm_arch}-linux-musl"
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
    test -f "$vt_prefix/lib/libghostty-vt.a"
  done
fi

# 2. Ensure Docker builder image with Swift 6.1 + Static Linux SDK exists
if ! docker image inspect "$docker_image" >/dev/null 2>&1; then
  echo "==> Building Docker image $docker_image (one-time Static Linux SDK install)..."
  docker_ctx="$root_dir/.build/linux-mux-docker"
  mkdir -p "$docker_ctx"
  cat > "$docker_ctx/Dockerfile" <<EOF
FROM swift:6.1-jammy
RUN swift sdk install "${sdk_url}" --checksum "${sdk_checksum}"
EOF
  docker build -t "$docker_image" "$docker_ctx"
fi

# 3. Stage SwiftPM package in .build/linux-mux-pkg (preserving incremental .build-* caches)
rm -rf "$pkg_dir/Sources"
mkdir -p "$pkg_dir/Sources/CMuxProcess/include" \
         "$pkg_dir/Sources/GhosttyVt" \
         "$pkg_dir/Sources/cterm-mux" \
         "$pkg_dir/Sources/cterm"

cp "$root_dir/cterm/Mux/MuxProcess.h" "$pkg_dir/Sources/CMuxProcess/include/MuxProcess.h"
cp "$root_dir/cterm/Mux/MuxProcess.c" "$pkg_dir/Sources/CMuxProcess/MuxProcess.c"
cp "$root_dir/cterm/Mux/MuxStdioProxy.h" "$pkg_dir/Sources/CMuxProcess/include/MuxStdioProxy.h"
cp "$root_dir/cterm/Mux/MuxStdioProxy.c" "$pkg_dir/Sources/CMuxProcess/MuxStdioProxy.c"

cat > "$pkg_dir/Sources/GhosttyVt/module.modulemap" <<'EOF'
module GhosttyVt [system] {
    header "shim.h"
    link "ghostty-vt"
    export *
}
EOF
cat > "$pkg_dir/Sources/GhosttyVt/shim.h" <<'EOF'
#include <ghostty/vt.h>
EOF

for f in "${mux_swift_sources[@]}"; do
  cp "$root_dir/$f" "$pkg_dir/Sources/cterm-mux/$(basename "$f")"
done

for f in "${cli_swift_sources[@]}"; do
  cp "$root_dir/$f" "$pkg_dir/Sources/cterm/$(basename "$f")"
done

cat > "$pkg_dir/Package.swift" <<'EOF'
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
        .executableTarget(
            name: "cterm",
            dependencies: [
                "CMuxProcess",
            ],
            path: "Sources/cterm"
        ),
    ]
)
EOF

# 4. Cross-compile static Linux ELF binaries via Swift Static Linux SDK in Docker
spm_cache="$root_dir/.build/linux-mux-spm-cache"
mkdir -p "$spm_cache"

for arch in "${archs[@]}"; do
  case "$arch" in
    x86_64|amd64) swift_sdk="x86_64-swift-linux-musl"; norm_arch="x86_64" ;;
    arm64|aarch64) swift_sdk="aarch64-swift-linux-musl"; norm_arch="arm64" ;;
    *) echo "error: unsupported arch: $arch" >&2; exit 1 ;;
  esac

  if [[ "$cli_only" == "0" ]]; then
    vt_prefix="$root_dir/.build/vt-${norm_arch}-linux-musl"
    echo "==> Building static cterm-mux for ${swift_sdk}..."
    docker run --rm \
      -v "$pkg_dir:/work" \
      -v "$vt_prefix:/vt:ro" \
      -v "$spm_cache:/spm-cache" \
      -v "$out_dir:/out" \
      -w /work \
      "$docker_image" \
      bash -ceu "
        swift build -c release \
          --product cterm-mux \
          --cache-path /spm-cache \
          --scratch-path /work/.build-${norm_arch} \
          --swift-sdk ${swift_sdk} \
          -Xcc -I/vt/include \
          -Xlinker -L/vt/lib \
          -Xlinker -lghostty-vt \
          -Xlinker --strip-all
        bin=\$(swift build -c release \
          --product cterm-mux \
          --cache-path /spm-cache \
          --scratch-path /work/.build-${norm_arch} \
          --swift-sdk ${swift_sdk} \
          -Xcc -I/vt/include \
          -Xlinker -L/vt/lib \
          -Xlinker -lghostty-vt \
          -Xlinker --strip-all \
          --show-bin-path)/cterm-mux
        cp \"\$bin\" /out/cterm-mux-linux-${norm_arch}
        chmod 755 /out/cterm-mux-linux-${norm_arch}
      "
    file "$out_dir/cterm-mux-linux-${norm_arch}"
    ls -lh "$out_dir/cterm-mux-linux-${norm_arch}"
    echo "$mux_version" > "$out_dir/cterm-mux-linux-${norm_arch}.version"
    echo "$mux_source_hash" > "$out_dir/cterm-mux-linux-${norm_arch}.source"
  fi

  echo "==> Building static cterm CLI for ${swift_sdk}..."
  docker run --rm \
    -v "$pkg_dir:/work" \
    -v "$spm_cache:/spm-cache" \
    -v "$out_dir:/out" \
    -w /work \
    "$docker_image" \
    bash -ceu "
      swift build -c release \
        --product cterm \
        --cache-path /spm-cache \
        --scratch-path /work/.build-cli-${norm_arch} \
        --swift-sdk ${swift_sdk} \
        -Xlinker --strip-all
      bin=\$(swift build -c release \
        --product cterm \
        --cache-path /spm-cache \
        --scratch-path /work/.build-cli-${norm_arch} \
        --swift-sdk ${swift_sdk} \
        -Xlinker --strip-all \
        --show-bin-path)/cterm
      cp \"\$bin\" /out/cterm-linux-${norm_arch}
      chmod 755 /out/cterm-linux-${norm_arch}
    "
  file "$out_dir/cterm-linux-${norm_arch}"
  ls -lh "$out_dir/cterm-linux-${norm_arch}"
  echo "$cli_hash" > "$out_dir/cterm-linux-${norm_arch}.source"
done

echo "==> Done. Built Linux binaries in $out_dir"
