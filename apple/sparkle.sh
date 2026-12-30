#!/bin/bash
# Fetches Sparkle, which puts new versions of the Gluon for other people in place, and makes it ready for the app.
#
#   apple/sparkle.sh <signing identity, or - for none>
#
# The only code of others in the app, so it is one fixed file: whatever has another sum is not even unpacked. A newer
# version changes both values here and the one in check.sh. Afterwards apple/build/sparkle/ready has
#   link/Sparkle.framework    as it came, for the compiler
#   embed/Sparkle.framework   without what the app does not need, signed by us
#   LICENSE                   goes into the app, as it asks
#   bin                       Sparkle's tools for release.sh
set -euo pipefail
version=2.11.2
sum=0510ce38ba0f7404ea1898c90eb6126990f995fca74e6d0e6145651e5896fa68

identity=${1:?a signing identity, or -}
zip=Sparkle-$version.zip
stop() { echo "sparkle: $*" >&2; exit 1; }
right() { echo "$sum  $zip" | shasum -a 256 -c > /dev/null 2>&1; }

cd "$(dirname "$0")"
mkdir -p build/sparkle
cd build/sparkle
right || curl -fsSL --retry 5 --retry-all-errors -o "$zip" \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-for-Swift-Package-Manager.zip" || stop "Sparkle could not be fetched"
right || stop "this is not the Sparkle that was looked at"

[ ! -e ready ] || rm -r ready
mkdir -p ready/link ready/embed
ditto -x -k "$zip" ready/unpacked
mv ready/unpacked/bin ready/bin
mv ready/unpacked/LICENSE ready/LICENSE
ditto ready/unpacked/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework ready/link/Sparkle.framework
ditto ready/link/Sparkle.framework ready/embed/Sparkle.framework

cd ready/embed/Sparkle.framework
# The services are for apps in a sandbox, which the window is not. The rest is for compilers.
rm XPCServices Headers PrivateHeaders Modules
(cd Versions/B && rm -r XPCServices Headers PrivateHeaders Modules)
cd ..
# From the inside out, and without any rights. Xcode would sign only the outside.
time=--timestamp
[ "$identity" != - ] || time=--timestamp=none
for part in Sparkle.framework/Versions/B/Autoupdate Sparkle.framework/Versions/B/Updater.app Sparkle.framework; do
    codesign --force --sign "$identity" --options runtime "$time" "$part"
done
