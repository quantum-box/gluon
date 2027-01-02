#!/bin/sh
# Builds the app for the iPhone: a copy of the vault, filling in, and the answers to the Mac's questions.
#
#   apple/phone.sh                            for the simulator, without an Apple account
#   SIMULATOR=<its name> apple/phone.sh test  also runs the tests there
#   DEVELOPMENT_TEAM=<team ID> apple/phone.sh  signed, for a real iPhone
#   IPHONE=<its name> DEVELOPMENT_TEAM=<team ID> apple/phone.sh   also puts it on that iPhone, connected and unlocked
#   SYNC=https://<server> RELAY=https://<server> … apple/phone.sh   with sync, a trial
#
#   EDITION=release … apple/phone.sh          the Gluon for daily use, with the servers in edition.sh. A second app to the
#                                             iPhone, so it never touches the vault of Gluon Dev
#
# Extra arguments go to xcodebuild, as for build.sh. The first time for an iPhone, these contact Apple:
#   -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
set -eu
cd "$(dirname "$0")"
. ./edition.sh
if [ "$EDITION" = dev ]; then data=${DERIVED_DATA:-build/phone} configuration=Debug
else data=${DERIVED_DATA:-build/phone-$EDITION} configuration=Release; fi
export IPHONEOS_DEPLOYMENT_TARGET=18.0
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    kind=iphoneos
    cargo build --release --locked -p vault-ffi --target aarch64-apple-ios --target-dir ../target/phone
    to=generic/platform=iOS
    [ -z "${IPHONE:-}" ] || to="platform=iOS,name=$IPHONE"
    set -- -destination "$to" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
        PHONE_ENTITLEMENTS=Phone/Phone.entitlements PHONE_FILL_ENTITLEMENTS=PhoneFill/PhoneFill.entitlements CURRENT_PROJECT_VERSION="$(($(date +%s) - 1767225600))" "${@:-build}"
else
    kind=iphonesimulator
    # Only here can it keep its notes in files.
    cargo build --release --locked -p vault-ffi --features file-notes --target aarch64-apple-ios-sim --target-dir ../target/phone
    to='generic/platform=iOS Simulator'
    [ -z "${SIMULATOR:-}" ] || to="platform=iOS Simulator,name=$SIMULATOR"
    set -- -destination "$to" PHONE_ENTITLEMENTS=Phone/Simulator.entitlements "${@:-build}"
fi
xcodegen generate --quiet
rm -rf "$data/result.xcresult" # xcodebuild does not replace it
xcodebuild -project Gluon.xcodeproj -scheme GluonPhone RELAY="${RELAY:-$gluon_relay}" SYNC="${SYNC:-$gluon_sync}" -configuration "$configuration" -derivedDataPath "$data" -resultBundlePath "$data/result.xcresult" -quiet \
    GLUON_EDITION="GLUON_$(echo "$EDITION" | tr a-z A-Z)" GLUON_ID="$gluon_id" GLUON_NAME="$gluon_name" GLUON_CHROME="$gluon_chrome" "$@" || {
    # Quiet, it names the tests that failed but not why.
    xcrun xcresulttool get test-results summary --path "$data/result.xcresult" >&2 || :
    exit 1
}
app=$data/Build/Products/$configuration-$kind/GluonPhone.app
# Every name inside belongs to this edition, or it would open the other one's vault.
for p in "$app" "$app/PlugIns/GluonPhoneFill.appex"; do
    said=$(for k in CFBundleIdentifier CFBundleDisplayName gluonGroup gluonKeychain gluonRelay gluonSync; do plutil -extract $k raw "$p/Info.plist"; done | sed 's/^[A-Z0-9]*\.com\./com./')
    id=$gluon_id.phone
    [ "$p" = "$app" ] || id=$id.fill
    wanted=$(printf '%s\n' "$id" "$gluon_name" "$gluon_id.phone" "$gluon_id.phone.vault" "${RELAY:-$gluon_relay}" "${SYNC:-$gluon_sync}")
    [ "$said" = "$wanted" ] || { echo "phone: $p has other names or servers:" "$said" >&2; exit 1; }
done
if [ "$kind" = iphoneos ] && [ -n "${IPHONE:-}" ]; then xcrun devicectl device install app --device "$IPHONE" "$app"; fi
echo "$app"
