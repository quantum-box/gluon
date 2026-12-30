#!/bin/sh
# Builds the vault for Android phones, and for the emulator. Gradle calls this, see app/build.gradle.kts.
#
#   android/rust.sh <folder for the libraries>
set -eu
to=$(mkdir -p "$1" && cd "$1" && pwd)
cd "$(dirname "$0")/.."
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
ndk=${ANDROID_NDK_HOME:-$(ls -d "$sdk"/ndk/* 2>/dev/null | sort -V | tail -1)}
bin=$(ls -d "$ndk"/toolchains/llvm/prebuilt/*/bin 2>/dev/null | head -1)
[ -n "$bin" ] || { echo "error: no Android NDK. Install one with sdkmanager \"ndk;28.2.13676358\"" >&2; exit 1; }
export AR="$bin/llvm-ar"
for kind in "aarch64 arm64-v8a" "x86_64 x86_64"; do
    set -- $kind
    target=$1-linux-android
    export CC="$bin/${target}31-clang"
    export "CARGO_TARGET_$(echo "$target" | tr a-z- A-Z_)_LINKER=$CC"
    # Newer phones have pages of 16 KiB.
    cargo rustc --release --locked -p vault-ffi --crate-type cdylib --target "$target" --target-dir target/phone -- \
        -C link-arg=-Wl,-z,max-page-size=16384 -C strip=symbols
    mkdir -p "$to/$2"
    cp "target/phone/$target/release/libvault_ffi.so" "$to/$2/"
done
