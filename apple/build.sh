#!/bin/sh
# Builds the Rust part and every program of the app, and checks what came out.
#
#   apple/build.sh build test                 without an Apple account; the tests run, the app opens nothing
#   DEVELOPMENT_TEAM=<team ID> apple/build.sh  signed, the only kind that opens a vault
#
#   EDITION=release apple/build.sh build         the Gluon for daily use, unsigned. release.sh makes the signed one
#
#   RELAY=https://<server> DEVELOPMENT_TEAM=<team ID> apple/build.sh   also with the way to the owner's phone
#   SYNC=https://<server> RELAY=… DEVELOPMENT_TEAM=… apple/build.sh     and with sync, a trial
#
#   PASSKEY=<domain> DEVELOPMENT_TEAM=… apple/build.sh                  and with a passkey that opens Gluon (docs/adr/0016-passkey.md).
#                                         Apple must allow the app ID "Associated Domains", so it is not there unasked
#
# Extra arguments go to xcodebuild. The first signed build on a Mac needs -allowProvisioningUpdates,
# which contacts Apple, so it is never added here.
set -eu
cd "$(dirname "$0")"
. ./edition.sh
if [ "$EDITION" = dev ]; then data=${DERIVED_DATA:-build}; else data=${DERIVED_DATA:-build/$EDITION}; fi
export MACOSX_DEPLOYMENT_TARGET=15.0
cargo build --release --locked -p vault-ffi --target-dir ../target/app
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    configuration=Release
    if [ "$EDITION" = release ]; then
        # By hand, because Xcode by itself signs a build for development only. The profiles are named after the app IDs.
        set -- CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" TIMESTAMP=--timestamp \
            APP_PROFILE="$gluon_id" AGENT_PROFILE="$gluon_id.agent" FILL_PROFILE="$gluon_id.autofill" SAFARI_PROFILE="$gluon_id.safari" "${@:-build}"
    else
        set -- CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" "${@:-build}"
    fi
    # The number is seconds since 2026: it tells the app that a running agent is from another build.
    set -- DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
        AGENT_ENTITLEMENTS=Agent/Agent.entitlements FILL_ENTITLEMENTS=AutoFill/AutoFill.entitlements SAFARI_ENTITLEMENTS=Safari/Safari.entitlements \
        RELAY="${RELAY:-$gluon_relay}" SYNC="${SYNC:-$gluon_sync}" PASSKEY="${PASSKEY:-}" APP_ENTITLEMENTS="AutoFill/App${PASSKEY:+Passkey}.entitlements" \
        CURRENT_PROJECT_VERSION="$(($(date +%s) - 1767225600))" "$@"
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
spec=project.yml
if [ "$EDITION" = release ]; then
    if [ -n "${DEVELOPMENT_TEAM:-}" ]; then ./sparkle.sh "Developer ID Application"; else ./sparkle.sh -; fi
    spec=release.yml
    set -- GLUON_FEED="$gluon_feed" GLUON_UPDATE_KEY="$gluon_update_key" "$@"
fi
xcodegen generate --quiet --spec "$spec"
xcodebuild -project Gluon.xcodeproj -scheme Gluon -destination 'platform=macOS,arch=arm64' \
    -configuration "$configuration" -derivedDataPath "$data" -quiet \
    GLUON_EDITION="GLUON_$(echo "$EDITION" | tr a-z A-Z)" GLUON_ID="$gluon_id" GLUON_NAME="$gluon_name" GLUON_CHROME="$gluon_chrome" "$@" || {
    # -quiet names the tests that failed, but not why.
    for r in "$data"/Logs/Test/*.xcresult; do
        if [ -e "$r" ]; then xcrun xcresulttool get test-results summary --path "$r" >&2 || :; fi
    done
    exit 1
}
./check.sh "$app" "${DEVELOPMENT_TEAM:-}"
if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
    ./check-test.sh "$app"
    if [ "$EDITION" = dev ]; then
        ./install-test.sh
        ./release-test.sh
    fi
fi
echo "$app"
