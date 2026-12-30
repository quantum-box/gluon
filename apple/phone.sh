#!/bin/sh
# Builds the app for the iPhone that answers for `vlt read`.
#
#   apple/phone.sh                            for the simulator, without an Apple account; only shows an example
#   DEVELOPMENT_TEAM=<team ID> apple/phone.sh  signed, for a real iPhone
#   IPHONE=<its name> DEVELOPMENT_TEAM=<team ID> apple/phone.sh   also puts it on that iPhone, connected and unlocked
#
# Extra arguments go to xcodebuild, as for build.sh. The first time for an iPhone, these contact Apple:
#   -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
set -eu
cd "$(dirname "$0")"
data=${DERIVED_DATA:-build/phone}
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    kind=iphoneos
    to=generic/platform=iOS
    [ -z "${IPHONE:-}" ] || to="platform=iOS,name=$IPHONE"
    set -- -destination "$to" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
        PHONE_ENTITLEMENTS=Phone/Phone.entitlements CURRENT_PROJECT_VERSION="$(($(date +%s) - 1767225600))" "${@:-build}"
else
    kind=iphonesimulator
    set -- -destination 'generic/platform=iOS Simulator' "${@:-build}"
fi
xcodegen generate --quiet
xcodebuild -project Gluon.xcodeproj -scheme GluonPhone -configuration Debug -derivedDataPath "$data" -quiet "$@"
app=$data/Build/Products/Debug-$kind/GluonPhone.app
if [ "$kind" = iphoneos ] && [ -n "${IPHONE:-}" ]; then xcrun devicectl device install app --device "$IPHONE" "$app"; fi
echo "$app"
