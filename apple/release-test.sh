#!/bin/bash
# Shows that release.sh leaves a file to give away only if every step went well.   apple/release-test.sh
# A made-up app in a temporary folder, and made-up answers of Apple. The image is a real one.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/gluon-release-test.XXXXXX") || exit 1
mounted=''
trap '[ -z "$mounted" ] || hdiutil detach -quiet "$mounted" || true; rm -rf "${tmp:?}"' EXIT
name=setup
fail() { echo "release-test: $name: $*" >&2; cat "$tmp/out" >&2; exit 1; }

mkdir -p "$tmp/built/Gluon.app/Contents/MacOS"
printf '<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>9.8</string></dict></plist>' > "$tmp/built/Gluon.app/Contents/Info.plist"
echo program > "$tmp/built/Gluon.app/Contents/MacOS/Gluon"
out=$tmp/places/Gluon-9.8

release() ( # what else to replace
    # Loaded, not run: a normal run has no way to get here.
    source ./release.sh
    here=$tmp places=$tmp/places
    export DEVELOPMENT_TEAM=ABCDE12345 NOTARY_PROFILE=made-up
    git() { echo 0123456789; }
    clean() { :; }
    build() { echo built/Gluon.app; }
    check() { [ -f "$1/Contents/MacOS/Gluon" ]; }
    submit() { echo "submit ${1##*/}" >> "$tmp/calls"; echo '{"id": "1", "status": "Accepted"}'; }
    log() { echo "log $1"; }
    staple() { echo "staple ${1##*/}" >> "$tmp/calls"; }
    sign() { echo "sign ${1##*/}" >> "$tmp/calls"; }
    gluon_update_key=made-up-key
    public_key() { echo made-up-key; }
    list() {
        [ "$2" = https://github.com/quantum-box/gluon/releases/download/v9.8 ] && [ -f "$1/Gluon-9.8.dmg" ] || return 1
        echo "<sparkle:bundleIdentifier>com.quantum-box.gluon</sparkle:bundleIdentifier> url=\"$2/Gluon-9.8.dmg\" sparkle:edSignature=\"x\"" > "$1/appcast.xml"
    }
    listed() { [ -f "$1" ]; }
    opens() { [ -d "$1/Gluon.app" ] && [ -f "$2" ]; }
    "$1"
    main
) > "$tmp/out" 2>&1
begin() { name=$1; rm -rf "${tmp:?}/places" "$tmp/calls"; touch "$tmp/calls"; }
refused() { # name, reason, what to replace
    begin "$1"
    if release "$3"; then fail "went on"; fi
    grep -q "$2" "$tmp/out" || fail "stopped for another reason"
    [ ! -e "$out" ] || fail "left a file"
}
nothing() { :; }
says_no() { submit() { echo '{"id": "1", "status": "Invalid"}'; }; }
says_no_to_the_image() { submit() { case $1 in *.dmg) echo '{"id": "1", "status": "Invalid"}' ;; *) echo '{"id": "1", "status": "Accepted"}' ;; esac; }; }
says_nonsense() { submit() { echo hello; }; }
unreachable() { submit() { return 1; }; }
dirty() { clean() { return 1; }; }
no_team() { DEVELOPMENT_TEAM=; }
no_profile() { NOTARY_PROFILE=; }
not_built() { build() { return 1; }; }
bad_app() { check() { return 1; }; }
no_ticket() { staple() { return 1; }; }
unsigned() { sign() { return 1; }; }
no_key() { gluon_update_key=; }
other_key() { public_key() { echo another; }; }
lost_key() { public_key() { return 1; }; }
no_list() { list() { return 1; }; }
unsigned_list() { listed() { return 1; }; }
list_without() { list() { echo '<sparkle:bundleIdentifier>com.quantum-box.gluon</sparkle:bundleIdentifier>' > "$1/appcast.xml"; }; }
does_not_open() { opens() { return 1; }; }

refused "changes that are not committed" "コミットしていない" dirty
refused "no team" "チームID" no_team
refused "no profile" "NOTARY_PROFILE" no_profile
refused "not built" "作れませんでした" not_built
refused "Apple says no" "Invalid" says_no
grep -q "log 1" "$tmp/out" || fail "does not show why"
refused "Apple says no to the image" "Invalid" says_no_to_the_image
refused "an answer that cannot be read" "答えを読めません" says_nonsense
refused "no way to Apple" "Appleに送れません" unreachable
refused "bad app" "検査に通りません" bad_app
refused "no ticket" "公証の印" no_ticket
refused "no signature" "署名できません" unsigned
refused "macOS would not open it" "開かせません" does_not_open
refused "no key for updates" "まだありません" no_key
refused "another key for updates" "公開鍵と合いません" other_key
refused "a lost key for updates" "公開鍵と合いません" lost_key
[ ! -s "$tmp/calls" ] || fail "asked Apple first"
refused "no list" "一覧を作れません" no_list
refused "a list that is not signed" "正しい署名がありません" unsigned_list
refused "a list without the version" "足りないもの" list_without

begin "all is well"
release nothing || fail "stopped"
[ "$(tr '\n' ' ' < "$tmp/calls")" = "submit Gluon.zip staple Gluon.app sign Gluon.dmg submit Gluon.dmg staple Gluon.dmg " ] || fail "another order: $(cat "$tmp/calls")"
mkdir "$tmp/mount"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$tmp/mount" "$out/Gluon-9.8.dmg" || fail "the image does not open"
mounted=$tmp/mount
diff -r "$tmp/built/Gluon.app" "$mounted/Gluon.app" || fail "another app is inside"
[ "$(readlink "$mounted/Applications")" = /Applications ] || fail "nowhere to drag it to"
hdiutil detach -quiet "$mounted" && mounted=''
[ "$(LC_ALL=C ls "$out")" = "$(printf 'Gluon-9.8.dmg\nappcast.xml')" ] || fail "leaves something else: $(ls "$out")"

name="a version that was made before"
before=$(cat "$out"/* | shasum)
if release nothing; then fail "went on"; fi
grep -q "もうあります" "$tmp/out" || fail "stopped for another reason"
[ "$(cat "$out"/* | shasum)" = "$before" ] || fail "changed the file"
echo "release-test: only a good release leaves a file"
