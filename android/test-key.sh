#!/bin/sh
# Tests the key that the phone's hardware keeps, on an emulator with a finger set up (Settings → Security).
#
#   android/test-key.sh [emulator-5554]
#
# Touches the emulator's sensor with finger 1 whenever the test is waiting for it.
set -eu
cd "$(dirname "$0")"
on=${1:-emulator-5554}
adb="${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb"
./gradlew --quiet assembleDebug assembleDebugAndroidTest
"$adb" -s "$on" install -r -t app/build/outputs/apk/debug/app-debug.apk
"$adb" -s "$on" install -r -t app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
out=$(mktemp)
trap 'rm -f "$out"' EXIT
"$adb" -s "$on" shell am instrument -w com.quantumbox.gluon.dev.test/androidx.test.runner.AndroidJUnitRunner >"$out" 2>&1 &
running=$!
while kill -0 $running 2>/dev/null; do
    if "$adb" -s "$on" shell dumpsys window | grep -q "mCurrentFocus.*BiometricPrompt"; then
        "$adb" -s "$on" emu finger touch 1 >/dev/null
        sleep 1
        "$adb" -s "$on" emu finger remove >/dev/null
    fi
    sleep 1
done
cat "$out"
grep -q "^OK (" "$out"
