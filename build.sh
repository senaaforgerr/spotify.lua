#!/usr/bin/env bash
# Build libspaudio.so for the two Android ABIs used by SA-MP Mobile.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
out="$root/build"
lib="$root/lib"

: "${SP_NDK_ARMV7:?set SP_NDK_ARMV7 to the trimmed ARMv7 NDK sysroot}"
: "${SP_NDK_ARM64:?set SP_NDK_ARM64 to the trimmed ARM64 NDK sysroot}"

cargo="${CARGO:-cargo}"
clang="${CC:-clang}"
strip="${LLVM_STRIP:-llvm-strip}"

build_abi() {
  local abi="$1" triple="$2" clang_target="$3" ndk="$4" resource="$5" dest="$6"
  local extra="${7:-}"
  local linker_var flags_var
  linker_var="CARGO_TARGET_$(printf '%s' "$triple" | tr 'a-z-' 'A-Z_')_LINKER"
  flags_var="CARGO_TARGET_$(printf '%s' "$triple" | tr 'a-z-' 'A-Z_')_RUSTFLAGS"

  if [[ ! -d "$ndk/sysroot" || ! -d "$resource" ]]; then
    echo "missing NDK pieces for $abi: $ndk (sysroot) or $resource (clang resource dir)" >&2
    return 1
  fi

  local flags
  flags="-C link-arg=--target=$clang_target"
  flags+=" -C link-arg=--sysroot=$ndk/sysroot"
  flags+=" -C link-arg=-resource-dir=$resource"
  flags+=" -C link-arg=-fuse-ld=lld"
  flags+=" -C link-arg=-Wl,-z,now"
  flags+=" -C link-arg=-Wl,-z,relro"
  flags+=" -C link-arg=-Wl,--no-undefined"
  flags+=" -C link-arg=-Wl,--gc-sections"
  flags+=" -C link-arg=-Wl,-soname,libspaudio.so"
  flags+=" -C link-arg=-llog"
  flags+=" -C link-arg=-ldl"
  if [[ -n "$extra" ]]; then flags+=" $extra"; fi

  mkdir -p "$out/$abi" "$dest"
  echo "==> $abi ($triple)"
  export "$linker_var=$clang"
  export "$flags_var=$flags"
  "$cargo" build --release --locked --target "$triple"

  cp "target/$triple/release/libspaudio.so" "$out/$abi/libspaudio.so"
  if command -v "$strip" >/dev/null 2>&1; then
    "$strip" --strip-unneeded -o "$dest/libspaudio.so" "$out/$abi/libspaudio.so"
  else
    cp "$out/$abi/libspaudio.so" "$dest/libspaudio.so"
  fi
}

build_abi armv7a armv7-linux-androideabi armv7a-linux-androideabi21 \
  "$SP_NDK_ARMV7" "$SP_NDK_ARMV7/clang21" "$lib/armeabi-v7a"
build_abi arm64 aarch64-linux-android aarch64-linux-android21 \
  "$SP_NDK_ARM64" "$SP_NDK_ARM64/clang/21" "$lib/arm64-v8a" \
  "-C link-arg=-Wl,-z,max-page-size=16384"

echo
file "$lib/armeabi-v7a/libspaudio.so" "$lib/arm64-v8a/libspaudio.so"
