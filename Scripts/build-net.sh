#!/usr/bin/env bash
set -euo pipefail

# Build cterm-net (ctermNet/, Rust) for the app bundle and for Linux hosts / the relay box.
#   macOS: native host arch by default (pass --universal for arm64 + x86_64), without the
#          relay server (the app never runs one).
#   Linux: static musl ELFs with the relay server. Zig compiles the C dependencies (ring,
#          blake3) and rust-lld links; zig as the linker trips on duplicate crt objects.
#
# Output:
#   .build/net/cterm-net-macos
#   .build/net/cterm-net-linux-x86_64
#   .build/net/cterm-net-linux-arm64
#   .build/net/<binary>.source   (hash of the sources it was built from)
#
# Usage: Scripts/build-net.sh [--fast] [--universal] [macos] [x86_64] [arm64] [ios] [ios-device]
#                                                        (default: macos x86_64 arm64;
#                                                         with --fast: native macos only;
#                                                         ios-device builds arm64 device slice only)
#        Scripts/build-net.sh --source-hash              (print the hash of the current sources)
# Needs: rustup (missing targets are added; auto-detects .build/rust), zig for the Linux targets.

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
common_git_dir="$(git -C "$root_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
if [[ -n "$common_git_dir" ]]; then
  common_root="$(dirname "$common_git_dir")"
else
  common_root="$root_dir"
fi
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

fast=0
universal=0
builds=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --fast) fast=1; shift ;;
    --universal) universal=1; shift ;;
    *) builds+=("$1"); shift ;;
  esac
done
if [[ ${#builds[@]} -eq 0 ]]; then
  if [[ "$fast" == 1 ]]; then
    builds=("macos")
  else
    builds=("macos" "x86_64" "arm64")
  fi
fi

host_rust_arch="$(uname -m)"
[[ "$host_rust_arch" == arm64 ]] && host_rust_arch="aarch64"
macos_native_target="${host_rust_arch}-apple-darwin"

targets=()
linux_builds=()
has_macos=0
has_ios=0
has_ios_device=0
needs_zig=0
for build in "${builds[@]}"; do
  case "$build" in
    macos)
      has_macos=1
      if [[ "$universal" == 1 ]]; then
        targets+=("aarch64-apple-darwin" "x86_64-apple-darwin")
      else
        targets+=("$macos_native_target")
      fi
      ;;
    ios)
      has_ios=1
      targets+=("aarch64-apple-ios" "aarch64-apple-ios-sim")
      ;;
    ios-device)
      has_ios_device=1
      targets+=("aarch64-apple-ios")
      ;;
    x86_64)
      linux_builds+=("x86_64")
      targets+=("x86_64-unknown-linux-musl")
      needs_zig=1
      ;;
    arm64)
      linux_builds+=("arm64")
      targets+=("aarch64-unknown-linux-musl")
      needs_zig=1
      ;;
    *) echo "Unknown build '$build' (expected macos, ios, ios-device, x86_64, arm64)" >&2; exit 1 ;;
  esac
done

if ! command -v rustup >/dev/null 2>&1; then
  rust_dir="$root_dir/.build/rust"
  if [[ ! -x "$rust_dir/cargo/bin/rustup" && "$common_root" != "$root_dir" && -x "$common_root/.build/rust/cargo/bin/rustup" ]]; then
    rust_dir="$common_root/.build/rust"
  fi
  if [[ -x "$rust_dir/cargo/bin/rustup" ]]; then
    export RUSTUP_HOME="$rust_dir/rustup"
    export CARGO_HOME="$rust_dir/cargo"
    export PATH="$rust_dir/cargo/bin:$PATH"
  fi
fi

if ! command -v rustup >/dev/null 2>&1; then
  echo "Missing rustup; install it from https://rustup.rs" >&2
  exit 1
fi
if ! command -v cargo >/dev/null 2>&1; then
  rustup_bin="$(command -v rustup)"
  for dir in \
    "$(dirname "$(realpath "$rustup_bin" 2>/dev/null || echo "$rustup_bin")")" \
    "${CARGO_HOME:-$HOME/.cargo}/bin"; do
    if [[ -x "$dir/cargo" ]]; then
      export PATH="$dir:$PATH"
      break
    fi
  done
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "Missing cargo; add rustup's bin directory to PATH (Homebrew: /opt/homebrew/opt/rustup/bin)" >&2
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
net_version="$(grep 'pub const NET_BUILD_TAG: &str = ' "$crate_dir/src/lib.rs" | cut -d'"' -f2)"
mkdir -p "$out_dir"
if [[ ! -d "$out_dir/target" && "$common_root" != "$root_dir" && -d "$common_root/.build/net/target" ]]; then
  cp -Rc "$common_root/.build/net/target" "$out_dir/target" 2>/dev/null || true
fi

source_stamp="$hash"
cargo_profile="release"

cargo_build() {
  (cd "$crate_dir" && cargo build --profile "$cargo_profile" --locked "$@")
}

if [[ "$has_macos" == 1 ]]; then
  name="cterm-net-macos"
  if [[ "$universal" == 1 ]]; then
    echo "==> cterm-net for macOS (arm64 + x86_64)"
    MACOSX_DEPLOYMENT_TARGET=13.0 cargo_build --bin cterm-net --no-default-features \
      --target aarch64-apple-darwin --target x86_64-apple-darwin
    lipo -create -output "$out_dir/$name" \
      "$CARGO_TARGET_DIR/aarch64-apple-darwin/$cargo_profile/cterm-net" \
      "$CARGO_TARGET_DIR/x86_64-apple-darwin/$cargo_profile/cterm-net"
  else
    echo "==> cterm-net for macOS ($macos_native_target)"
    MACOSX_DEPLOYMENT_TARGET=13.0 cargo_build --bin cterm-net --no-default-features --target "$macos_native_target"
    cp -f "$CARGO_TARGET_DIR/$macos_native_target/$cargo_profile/cterm-net" "$out_dir/$name"
  fi
  chmod 755 "$out_dir/$name"
  echo "$source_stamp" >"$out_dir/$name.source"
  echo "$net_version" >"$out_dir/$name.version"
fi

sync_headers_preserving_mtime() {
  local src_dir="$1" dst_dir="$2"
  mkdir -p "$dst_dir"
  local f base dst
  for f in "$src_dir"/*; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    dst="$dst_dir/$base"
    if [[ ! -f "$dst" ]] || ! cmp -s "$f" "$dst"; then
      cp -f "$f" "$dst"
    fi
  done
}

if [[ "$has_ios" == 1 ]]; then
  echo "==> cterm-net for iOS (CtermNet.xcframework)"
  IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo_build --no-default-features --features ios-ffi --lib \
    --target aarch64-apple-ios --target aarch64-apple-ios-sim
  xcfw="$out_dir/CtermNet.xcframework"
  if [[ -f "$xcfw/Info.plist" && -f "$xcfw/ios-arm64/libcterm_net.a" && -f "$xcfw/ios-arm64-simulator/libcterm_net.a" ]]; then
    cp -f "$CARGO_TARGET_DIR/aarch64-apple-ios/$cargo_profile/libcterm_net.a" "$xcfw/ios-arm64/libcterm_net.a"
    cp -f "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/$cargo_profile/libcterm_net.a" "$xcfw/ios-arm64-simulator/libcterm_net.a"
    sync_headers_preserving_mtime "$crate_dir/include" "$xcfw/ios-arm64/Headers"
    sync_headers_preserving_mtime "$crate_dir/include" "$xcfw/ios-arm64-simulator/Headers"
  else
    rm -rf "$xcfw"
    xcodebuild -create-xcframework \
      -library "$CARGO_TARGET_DIR/aarch64-apple-ios/$cargo_profile/libcterm_net.a" \
      -headers "$crate_dir/include" \
      -library "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/$cargo_profile/libcterm_net.a" \
      -headers "$crate_dir/include" \
      -output "$xcfw"
  fi
  echo "$source_stamp" >"$xcfw.source"
  echo "$source_stamp" >"$xcfw.device.source"
elif [[ "$has_ios_device" == 1 ]]; then
  echo "==> cterm-net for iOS device (aarch64-apple-ios)"
  IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo_build --no-default-features --features ios-ffi --lib \
    --target aarch64-apple-ios
  xcfw="$out_dir/CtermNet.xcframework"
  if [[ -f "$xcfw/Info.plist" && -f "$xcfw/ios-arm64/libcterm_net.a" ]]; then
    cp -f "$CARGO_TARGET_DIR/aarch64-apple-ios/$cargo_profile/libcterm_net.a" "$xcfw/ios-arm64/libcterm_net.a"
    sync_headers_preserving_mtime "$crate_dir/include" "$xcfw/ios-arm64/Headers"
  else
    rm -rf "$xcfw"
    xcodebuild -create-xcframework \
      -library "$CARGO_TARGET_DIR/aarch64-apple-ios/$cargo_profile/libcterm_net.a" \
      -headers "$crate_dir/include" \
      -output "$xcfw"
  fi
  echo "$source_stamp" >"$xcfw.device.source"
fi

if [[ ${#linux_builds[@]} -gt 0 ]]; then
  echo "==> cterm-net for Linux (${linux_builds[*]})"
  mkdir -p "$out_dir/zig"
  printf '#!/bin/sh\nexec zig ar "$@"\n' >"$out_dir/zig/ar"
  chmod 755 "$out_dir/zig/ar"
  linux_target_flags=()
  (
    for build in "${linux_builds[@]}"; do
      rust_arch="$build"
      [[ "$build" == arm64 ]] && rust_arch="aarch64"
      target="${rust_arch}-unknown-linux-musl"
      env_target="$(tr '[:lower:]-' '[:upper:]_' <<<"$target")"
      # zig cc rejects rustc's --target=<rust triple>; the wrapper drops it and passes zig's own.
      wrapper="$out_dir/zig/cc-$rust_arch"
      cat >"$wrapper" <<EOF
#!/usr/bin/env bash
args=()
for arg in "\$@"; do [[ "\$arg" == --target=* ]] || args+=("\$arg"); done
exec zig cc -target ${rust_arch}-linux-musl "\${args[@]}"
EOF
      chmod 755 "$wrapper"
      export "CC_${target//-/_}=$wrapper" "AR_${target//-/_}=$out_dir/zig/ar" \
        "CARGO_TARGET_${env_target}_LINKER=rust-lld"
      linux_target_flags+=(--target "$target")
    done
    cargo_build --bin cterm-net "${linux_target_flags[@]}"
  )
  for build in "${linux_builds[@]}"; do
    rust_arch="$build"
    [[ "$build" == arm64 ]] && rust_arch="aarch64"
    target="${rust_arch}-unknown-linux-musl"
    name="cterm-net-linux-$build"
    cp -f "$CARGO_TARGET_DIR/$target/$cargo_profile/cterm-net" "$out_dir/$name"
    chmod 755 "$out_dir/$name"
    echo "$source_stamp" >"$out_dir/$name.source"
    echo "$net_version" >"$out_dir/$name.version"
  done
fi

echo "==> Done. Built cterm-net in $out_dir"
