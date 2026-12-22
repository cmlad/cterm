#!/usr/bin/env bash
set -euo pipefail

# Download and stage pinned universal2 macOS sherpa-onnx C-API + onnxruntime dylibs
# into Vendor/sherpa-onnx/macos, recording the script hash in sherpa-onnx.source.
# Usage: Scripts/build-sherpa-onnx.sh
#        Scripts/build-sherpa-onnx.sh --source-hash   (print the hash of this script)

version="v2.0.4"
asset="sherpa-onnx-${version}-osx-universal2-shared-no-tts-lib.tar.bz2"
url="https://github.com/k2-fsa/sherpa-onnx/releases/download/${version}/${asset}"
expected_sha256="0f39ddf8f652b8753547c54e649190fdb406feb700e6c65df3ce0b19b30ebaa0"

header_url="https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/${version}/sherpa-onnx/c-api/c-api.h"
expected_header_sha256="584fab7e0a2e5efc2655fcf181f5949bf2fb506fbec0994c042cdf57b3ed277b"

root="$(cd "$(dirname "$0")/.." && pwd)"
cache_dir="$root/.build/sherpa-onnx-cache"
archive="$cache_dir/$asset"
cached_header="$cache_dir/c-api-${version}.h"
install_dir="$root/Vendor/sherpa-onnx/macos"

source_hash() {
  shasum -a 256 "$root/Scripts/build-sherpa-onnx.sh" | cut -d' ' -f1
}

if [[ "${1:-}" == "--source-hash" ]]; then
  source_hash
  exit 0
fi
script_hash="$(source_hash)"

mkdir -p "$cache_dir"
if [[ ! -f "$archive" ]]; then
  tmp_archive="$archive.tmp.$$"
  trap 'rm -f "$tmp_archive"' EXIT
  curl -fL --retry 3 --retry-delay 2 -o "$tmp_archive" "$url"
  mv "$tmp_archive" "$archive"
  trap - EXIT
fi

actual_sha256="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
if [[ "$actual_sha256" != "$expected_sha256" ]]; then
  echo "error: SHA-256 mismatch for $asset" >&2
  echo "  expected: $expected_sha256" >&2
  echo "  actual:   $actual_sha256" >&2
  rm -f "$archive"
  exit 1
fi

staging="$(mktemp -d "$root/.build/sherpa-onnx-staging.XXXXXX")"
cleanup() {
  if [[ -n "${staging:-}" && -d "$staging" ]]; then
    rm -rf "$staging"
  fi
}
trap cleanup EXIT

tar -xjf "$archive" -C "$staging"

extracted_root="$(find "$staging" -mindepth 1 -maxdepth 1 -type d -print -quit)"
if [[ -z "$extracted_root" || ! -f "$extracted_root/lib/libsherpa-onnx-c-api.dylib" ]]; then
  echo "error: extracted archive missing lib/libsherpa-onnx-c-api.dylib" >&2
  exit 1
fi

if [[ ! -f "$extracted_root/include/sherpa-onnx/c-api/c-api.h" ]]; then
  if [[ ! -f "$cached_header" ]]; then
    tmp_header="$cached_header.tmp.$$"
    curl -fL --retry 3 --retry-delay 2 -o "$tmp_header" "$header_url"
    mv "$tmp_header" "$cached_header"
  fi
  actual_header_sha256="$(shasum -a 256 "$cached_header" | cut -d' ' -f1)"
  if [[ "$actual_header_sha256" != "$expected_header_sha256" ]]; then
    echo "error: SHA-256 mismatch for c-api.h" >&2
    echo "  expected: $expected_header_sha256" >&2
    echo "  actual:   $actual_header_sha256" >&2
    rm -f "$cached_header"
    exit 1
  fi
  header_src="$cached_header"
else
  header_src="$extracted_root/include/sherpa-onnx/c-api/c-api.h"
fi

out_staging="$staging/out"
mkdir -p "$out_staging/include/sherpa-onnx/c-api" "$out_staging/lib"

cp "$header_src" "$out_staging/include/sherpa-onnx/c-api/c-api.h"
cp -P "$extracted_root/lib/libsherpa-onnx-c-api.dylib" "$out_staging/lib/"
cp -P "$extracted_root"/lib/libonnxruntime*.dylib "$out_staging/lib/"

# Identify the real versioned libonnxruntime dylib (non-symlink)
onnx_real="$(find "$out_staging/lib" -maxdepth 1 -type f -name 'libonnxruntime*.dylib' -print -quit)"
if [[ -z "$onnx_real" ]]; then
  echo "error: missing libonnxruntime*.dylib in extracted archive" >&2
  exit 1
fi
onnx_name="$(basename "$onnx_real")"

# Normalize install names to @rpath/...
chmod u+w "$out_staging/lib/libsherpa-onnx-c-api.dylib" "$onnx_real"
install_name_tool -id "@rpath/$onnx_name" "$onnx_real"
install_name_tool -id "@rpath/libsherpa-onnx-c-api.dylib" "$out_staging/lib/libsherpa-onnx-c-api.dylib"

# Update any reference to libonnxruntime inside libsherpa-onnx-c-api.dylib to @rpath/$onnx_name
while IFS= read -r dep; do
  if [[ "$dep" == *libonnxruntime*.dylib ]]; then
    install_name_tool -change "$dep" "@rpath/$onnx_name" "$out_staging/lib/libsherpa-onnx-c-api.dylib"
  fi
done < <(otool -L "$out_staging/lib/libsherpa-onnx-c-api.dylib" | tail -n +2 | awk '{print $1}')

# Re-sign ad-hoc after install_name_tool mutations so local builds load cleanly
codesign --force --sign - "$onnx_real"
codesign --force --sign - "$out_staging/lib/libsherpa-onnx-c-api.dylib"

echo "$script_hash" > "$out_staging/sherpa-onnx.source"

mkdir -p "$(dirname "$install_dir")"
rm -rf "$install_dir"
mv "$out_staging" "$install_dir"
echo "Staged sherpa-onnx $version into $install_dir"
