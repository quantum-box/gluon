#!/bin/sh
# Builds the Rust part and the app. Extra arguments go to xcodebuild: `apple/build.sh test`.
set -eu
cd "$(dirname "$0")"
MACOSX_DEPLOYMENT_TARGET=15.0 cargo build --release --locked -p vault-ffi --target-dir ../target/app
xcodegen generate --quiet
xcodebuild -project Gluon.xcodeproj -scheme Gluon -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "${DERIVED_DATA:-build}" -quiet "${@:-build}"
