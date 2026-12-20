#!/usr/bin/env bash
set -euo pipefail

# Build cterm-net (ctermNet/, Rust) for the app bundle and for Linux hosts / the relay box.
#   macOS: universal arm64 + x86_64, without the relay server (the app never runs one).
#   Linux: static musl ELFs with the relay server. Zig compiles the C dependencies (ring,
#          blake3) and rust-lld links; zig as the linker trips on duplicate crt objects.
#
# Output:
#   .build/net/cterm-net-macos
#   .build/net/cterm-net-linux-x86_64
#   .build/net/cterm-net-linux-arm64
#   .build/net/<binary>.source   (hash of the sources it was built from)
#
# Usage: Scripts/build-net.sh [macos] [x86_64] [arm64]   (default: all three)
#        Scripts/build-net.sh --source-hash              (print the hash of the current sources)
# Needs: rustup (missing targets are added), zig for the Linux targets.

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
crate_dir="$root_dir/ctermNet"
out_dir="$root_dir/.build/net"

source_hash() {
  (
    cd "$root_dir"
    cat Scripts/build-net.sh ctermNet/Cargo.toml ctermNet/Cargo.lock
    find ctermNet/src ctermNet/include -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 cat
  ) | shasum -a 256 | cut -d' ' -f1
}

if [[ "${1:-}" == "--source-hash" ]]; then
  source_hash
  exit 0
fi

builds=("macos" "x86_64" "arm64")
if [[ $# -gt 0 ]]; then
  builds=("$@")
fi

targets=()
needs_zig=0
for build in "${builds[@]}"; do
  case "$build" in
    macos) targets+=("aarch64-apple-darwin" "x86_64-apple-darwin") ;;
    ios) targets+=("aarch64-apple-ios" "aarch64-apple-ios-sim") ;;
    x86_64) targets+=("x86_64-unknown-linux-musl"); needs_zig=1 ;;
    arm64) targets+=("aarch64-unknown-linux-musl"); needs_zig=1 ;;
    *) echo "Unknown build '$build' (expected macos, ios, x86_64, arm64)" >&2; exit 1 ;;
  esac
done

if ! command -v rustup >/dev/null 2>&1; then
  echo "Missing rustup; install it from https://rustup.rs" >&2
  exit 1
fi
if [[ "$needs_zig" == 1 ]] && ! command -v zig >/dev/null 2>&1; then
  echo "Missing zig; it compiles the C dependencies of the Linux builds" >&2
  exit 1
fi
installed="$(rustup target list --installed)"
for target in "${targets[@]}"; do
  grep -qx "$target" <<<"$installed" || rustup target add "$target"
done

export CARGO_TARGET_DIR="$out_dir/target"
hash="$(source_hash)"
# `cterm-net version` reports this, so the app can tell a stale remote copy from a current one.
export CTERM_NET_BUILD="${hash:0:12}"
mkdir -p "$out_dir"

cargo_build() {
  (cd "$crate_dir" && cargo build --release --locked "$@")
}

for build in "${builds[@]}"; do
  if [[ "$build" == macos ]]; then
    echo "==> cterm-net for macOS"
    for target in aarch64-apple-darwin x86_64-apple-darwin; do
      MACOSX_DEPLOYMENT_TARGET=13.0 cargo_build --bin cterm-net --no-default-features --target "$target"
    done
    name="cterm-net-macos"
    lipo -create -output "$out_dir/$name" \
      "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/cterm-net" \
      "$CARGO_TARGET_DIR/x86_64-apple-darwin/release/cterm-net"
  elif [[ "$build" == ios ]]; then
    echo "==> cterm-net for iOS (CtermNet.xcframework)"
    for target in aarch64-apple-ios aarch64-apple-ios-sim; do
      IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo_build --no-default-features --features ios-ffi --lib --target "$target"
    done
    xcfw="$out_dir/CtermNet.xcframework"
    rm -rf "$xcfw"
    xcodebuild -create-xcframework \
      -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libcterm_net.a" \
      -headers "$crate_dir/include" \
      -library "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libcterm_net.a" \
      -headers "$crate_dir/include" \
      -output "$xcfw"
    echo "$hash" >"$xcfw.source"
    continue
  else
    rust_arch="$build"
    [[ "$build" == arm64 ]] && rust_arch="aarch64"
    target="${rust_arch}-unknown-linux-musl"
    env_target="$(tr '[:lower:]-' '[:upper:]_' <<<"$target")"
    echo "==> cterm-net for Linux $build"
    # zig cc rejects rustc's --target=<rust triple>; the wrapper drops it and passes zig's own.
    wrapper="$out_dir/zig/cc-$rust_arch"
    mkdir -p "$out_dir/zig"
    cat >"$wrapper" <<EOF
#!/usr/bin/env bash
args=()
for arg in "\$@"; do [[ "\$arg" == --target=* ]] || args+=("\$arg"); done
exec zig cc -target ${rust_arch}-linux-musl "\${args[@]}"
EOF
    printf '#!/bin/sh\nexec zig ar "$@"\n' >"$out_dir/zig/ar"
    chmod 755 "$wrapper" "$out_dir/zig/ar"
    (
      export "CC_${target//-/_}=$wrapper" "AR_${target//-/_}=$out_dir/zig/ar" \
        "CARGO_TARGET_${env_target}_LINKER=rust-lld"
      cargo_build --bin cterm-net --target "$target"
    )
    name="cterm-net-linux-$build"
    cp -f "$CARGO_TARGET_DIR/$target/release/cterm-net" "$out_dir/$name"
  fi
  chmod 755 "$out_dir/$name"
  echo "$hash" >"$out_dir/$name.source"
done

echo "==> Done. Built cterm-net in $out_dir"
