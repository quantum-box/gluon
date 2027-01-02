#!/bin/bash
# Makes the Gluon for daily use on Android, signed with the owner's own key. Sends it to nobody.
#
#   KEYSTORE=<file> android/release.sh                  asks for the password of the file
#   PHONE=<name in adb> KEYSTORE=<file> android/release.sh   also puts it on that phone
#
# docs/release.md says how to make the key. Android takes a new version only from the same key: without it, the app has to
# be removed first, and its vault with it.
set -euo pipefail
cd "$(dirname "$0")"
EDITION=release
. ../apple/edition.sh
stop() { echo "release: $*" >&2; exit 1; }
[ -f "${KEYSTORE:-}" ] || stop "KEYSTOREに、署名の鍵のファイルを入れてください（docs/release.md）"
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
tools=$(ls -d "$sdk"/build-tools/* 2>/dev/null | sort -V | tail -1)
[ -n "$tools" ] || stop "AndroidのSDKが見つかりません"

# Seconds since 2026, as for the other apps.
RELAY=$gluon_relay SYNC=$gluon_sync BUILD=$(($(date +%s) - 1767225600)) ./gradlew --console=plain clean assembleRelease
made=app/build/outputs/apk/release/app-release-unsigned.apk out=app/build/Gluon.apk
about=$("$tools/aapt2" dump badging "$made")
grep -q "^package: name='com.quantumbox.gluon' " <<< "$about" || stop "配布版の名前ではありません"
! grep -q '^application-debuggable' <<< "$about" || stop "試験用の作り方になっています"
"$tools/apksigner" sign --ks "$KEYSTORE" --out "$out" "$made" || stop "署名できませんでした"
"$tools/apksigner" verify --print-certs "$out" || stop "署名が正しくありません"
[ -z "${PHONE:-}" ] || "$sdk/platform-tools/adb" -s "$PHONE" install -r "$out"
echo "$PWD/$out"
