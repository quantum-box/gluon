#!/bin/sh
# Tests the vault, and the keys that the phone's hardware keeps. For an emulator with nothing of worth in it: sets the PIN 1111
# and a finger, if there is none, and touches the sensor whenever the test waits for it.
#
#   android/test-key.sh [emulator-5554 [folder for pictures of the screens]]
set -eu
cd "$(dirname "$0")"
on=${1:-emulator-5554} pictures=${2:-}
case $on in emulator-*) ;; *) echo "only for an emulator" >&2; exit 2 ;; esac
app=com.quantumbox.gluon.dev
adb() { command "${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb" -s "$on" "$@"; }
touch_sensor() {
    adb emu finger touch 1 >/dev/null
    sleep 1
    adb emu finger remove >/dev/null
}
fingers() { adb shell dumpsys fingerprint | grep -oE '"count":[0-9]+' | head -1 | grep -v ':0$'; }

./gradlew --console=plain assembleDebug assembleDebugAndroidTest
adb install -r -t app/build/outputs/apk/debug/app-debug.apk
adb install -r -t app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk

if [ -n "$pictures" ]; then
    mkdir -p "$pictures"
    for language in en ja; do
        adb shell cmd locale set-app-locales $app --locales $language
        for screen in start paired question empty locked items item edit new check codes generator settings sync digits shared person; do
            adb shell am start -S -W -n $app/.MainActivity --es example $screen
            sleep 3
            adb exec-out screencap -p >"$pictures/$screen-$language.png"
        done
    done
    adb shell cmd locale set-app-locales $app # the language of the phone again
    adb shell am force-stop $app
fi

if ! fingers; then
    adb shell locksettings set-pin 1111
    adb shell am start -a android.settings.FINGERPRINT_ENROLL
    tries=0
    until fingers; do
        tries=$((tries + 1))
        [ $tries -lt 40 ] || {
            [ -z "$pictures" ] || adb exec-out screencap -p >"$pictures/stuck.png"
            echo "no finger could be set up" >&2
            exit 1
        }
        sleep 1
        adb shell 'uiautomator dump /sdcard/u.xml >/dev/null 2>&1; cat /sdcard/u.xml' | tr '>' '\n' >"${TMPDIR:-/tmp}/screen.xml"
        if grep -q 'password="true"' "${TMPDIR:-/tmp}/screen.xml"; then
            adb shell input text 1111
            adb shell input keyevent 66
            continue
        fi
        at=$(grep -iE 'text="(More|I agree|Agree|Next|Start|Continue|OK)"' "${TMPDIR:-/tmp}/screen.xml" | tail -1 | sed -E 's/.*bounds="\[([0-9]+),([0-9]+)\]\[([0-9]+),([0-9]+)\]".*/\1 \2 \3 \4/')
        echo "$tries: $(grep -oE 'text="[^"]+"' "${TMPDIR:-/tmp}/screen.xml" | tail -4 | tr '\n' ' ') at $at"
        if [ -n "$at" ]; then
            set -- $at
            adb shell input tap $((($1 + $3) / 2)) $((($2 + $4) / 2))
        elif grep -q 'text="How it works"' "${TMPDIR:-/tmp}/screen.xml"; then
            adb shell input swipe 500 1800 500 400 200 # the button comes at the end of the text
        else touch_sensor; fi
    done
    adb shell input keyevent HOME
fi

out=$(mktemp)
trap 'rm -f "$out"' EXIT
adb shell am instrument -w $app.test/androidx.test.runner.AndroidJUnitRunner >"$out" 2>&1 &
running=$!
while kill -0 $running 2>/dev/null; do
    if adb shell dumpsys window | grep -q "mCurrentFocus.*BiometricPrompt"; then touch_sensor; fi
    sleep 1
done
cat "$out"
grep -q "^OK (" "$out"
