#!/usr/bin/env bash
# Host checks that do not need an Android device.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"

# The incremental cache can live on a filesystem that refuses directory
# deletion; host tests do not need it.
export CARGO_INCREMENTAL=0

cargo fmt --all -- --check
cargo clippy --all-targets -- -D warnings
cargo test

luacheck spotify.lua
luac5.1 -p spotify.lua

# Headless Lua harnesses. They mock the loader APIs and run the real script.
luajit tests/lua/ui_harness.lua
luajit tests/lua/sb_test.lua

# Checks on the shipped libraries. The build itself needs the NDK; these
# checks only read the artifacts so they run on any host.
check_library() {
  local file="$1" machine="$2" alignment="$3"

  if [[ ! -f "$file" ]]; then
    echo "missing native library: $file" >&2
    return 1
  fi

  local header
  header="$(readelf -h "$file")"
  if ! grep -q "Machine:.*$machine" <<<"$header"; then
    echo "$file is not a $machine library" >&2
    return 1
  fi

  local expected actual
  expected="$(cat <<'EOF' | sort
sp_audio_error
sp_audio_get_duration_ms
sp_audio_get_position_ms
sp_audio_pause
sp_audio_play
sp_audio_resume
sp_audio_seek
sp_audio_set_volume
sp_audio_state
sp_audio_stop
sp_http_error
sp_http_get
sp_http_read
sp_http_release
sp_http_request
sp_http_shutdown
sp_http_size
sp_http_state
sp_http_status
sp_open_url
EOF
)"
  actual="$(nm -D --defined-only "$file" | awk '{print $3}' | sort)"
  if [[ "$actual" != "$expected" ]]; then
    echo "unexpected dynamic exports in $file" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    return 1
  fi

  local needed
  for needed in liblog.so libdl.so libc.so; do
    if ! readelf -d "$file" | grep -q "Shared library: \[$needed\]"; then
      echo "$file does not link against $needed" >&2
      return 1
    fi
  done

  if ! readelf -lW "$file" | grep -q 'GNU_RELRO'; then
    echo "$file is missing GNU_RELRO" >&2
    return 1
  fi
  if ! readelf -d "$file" | grep -q 'BIND_NOW'; then
    echo "$file is missing BIND_NOW" >&2
    return 1
  fi

  if readelf -lW "$file" | awk '$1 == "LOAD" { print $NF }' | grep -vqx "$alignment"; then
    echo "$file has a LOAD segment not aligned to $alignment" >&2
    return 1
  fi
}

check_library lib/armeabi-v7a/libspaudio.so ARM 0x1000
check_library lib/arm64-v8a/libspaudio.so AArch64 0x4000
