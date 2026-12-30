#!/bin/sh
# Builds the Rust part and every program of the app, and checks what came out.
#
#   apple/build.sh build test                 without an Apple account; the tests run, the app opens nothing
#   DEVELOPMENT_TEAM=<team ID> apple/build.sh  signed, the only kind that opens a vault
#
#   RELAY=https://<server> DEVELOPMENT_TEAM=<team ID> apple/build.sh   also with the way to the owner's phone
#
# Extra arguments go to xcodebuild. The first signed build on a Mac needs -allowProvisioningUpdates,
# which contacts Apple, so it is never added here.
set -eu
cd "$(dirname "$0")"
data=${DERIVED_DATA:-build}
export MACOSX_DEPLOYMENT_TARGET=15.0
cargo build --release --locked -p vault-ffi --target-dir ../target/app
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    configuration=Release
    # Seconds since 2026: tells the app that a running agent is from another build.
    set -- DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
        AGENT_ENTITLEMENTS=Agent/Agent.entitlements FILL_ENTITLEMENTS=AutoFill/AutoFill.entitlements \
        RELAY="${RELAY:-}" APP_ENTITLEMENTS=AutoFill/App.entitlements CURRENT_PROJECT_VERSION="$(($(date +%s) - 1767225600))" "${@:-build}"
else
    configuration=Debug
    # A test of a protection that waits for ever must fail, not hang. One run shows the errors of every program.
    set -- "${@:-build}" -IDEBuildingContinueBuildingAfterErrors=YES -test-timeouts-enabled YES -default-test-execution-time-allowance 60
    cargo build --release --locked -p vault-ffi --features file-notes --target-dir ../target/app-tests
    cargo build --release --locked -p vlt-dev --target-dir ../target/app-tests # for check-test.sh
fi
app=$data/Build/Products/$configuration/Gluon.app
# Xcode does not copy a helper again when only its signature changed, nor link one when only Texts.xcstrings did.
rm -rf "$data/Build/Products/$configuration"
xcodegen generate --quiet
xcodebuild -project Gluon.xcodeproj -scheme Gluon -destination 'platform=macOS,arch=arm64' \
    -configuration "$configuration" -derivedDataPath "$data" -quiet "${@:-build}"
./check.sh "$app" "${DEVELOPMENT_TEAM:-}"
if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
    ./check-test.sh "$app"
    ./install-test.sh
fi
echo "$app"
