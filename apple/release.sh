#!/bin/bash -p
# Makes what other people get: the Gluon for them, signed with the Developer ID and notarized by Apple, and the list
# in which the Gluons that they already have find it, signed with our own key.
#
#   DEVELOPMENT_TEAM=<team ID> NOTARY_PROFILE=<name> apple/release.sh
#
# docs/release.md says what has to be there first. Sends the app to Apple, who looks for malware in it, and to nobody
# else: putting the files where others can get them is left to the owner.
#
# release-test.sh loads this file instead of running it, and only then can it replace the functions under
# "What needs Apple".
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
places=$here/build
tools=$here/build/sparkle/ready/bin
EDITION=release
. "$here/edition.sh"
team='' profile='' work=''

say() { echo "$*"; }
stop() { echo "release: $*" >&2; exit 1; }

# MARK: What needs Apple

# With the servers in edition.sh, whatever the owner last tried out.
build() { RELAY='' SYNC='' DERIVED_DATA='' "$here/build.sh" build | tee /dev/stderr | tail -1; }
check() { "$here/check.sh" "$1" "$team"; }
submit() { xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json; }
log() { xcrun notarytool log "$1" --keychain-profile "$profile"; }
staple() { xcrun stapler staple -q "$1" && xcrun stapler validate -q "$1"; }
sign() { codesign --sign "Developer ID Application" --timestamp "$1"; }
# As the Mac of somebody who has downloaded it.
opens() {
    spctl --assess --type execute "$1/Gluon.app" && spctl --assess --type open --context context:primary-signature "$2"
}

# MARK: What needs our own key, from the keychain

public_key() { "$tools/generate_keys" --account gluon -p; }
list() { "$tools/generate_appcast" --account gluon --maximum-deltas 0 --download-url-prefix "$2/" -o "$1/appcast.xml" "$1"; }
listed() { "$tools/sign_update" --account gluon --verify "$1"; }

# MARK: The steps

clean() { [ -z "$(git -C "$here" status --porcelain)" ]; }

# The answer is read, because the tool can end well although Apple said no.
notarize() {
    local answer id status
    say "Appleの検査に出しています（$(basename "$1")）。ふつうは15分以内です。"
    answer=$(submit "$1") || stop "Appleに送れませんでした。NOTARY_PROFILEの名前とネットワークを確かめてください"
    id=$(field id "$answer") status=$(field status "$answer")
    # Also after a yes: it can hold warnings.
    [ -z "$id" ] || log "$id" >&2 || true
    [ "$status" = Accepted ] || stop "Appleの検査に通りませんでした（${status:-答えを読めません}）。理由は上の記録にあります。配るファイルは作っていません"
}
field() { plutil -extract "$1" raw -o - - <<< "$2" 2> /dev/null || true; }

main() {
    local built app version out commit text
    team=${DEVELOPMENT_TEAM:-} profile=${NOTARY_PROFILE:-}
    [[ $team =~ ^[A-Z0-9]{10}$ ]] || stop "DEVELOPMENT_TEAMに、10文字のチームIDを入れてください"
    [ -n "$profile" ] || stop "NOTARY_PROFILEに、公証用の設定の名前を入れてください（docs/release.md）"
    export DEVELOPMENT_TEAM
    [ -n "$gluon_update_key" ] || stop "更新用の署名の鍵が、まだありません。先に作り、公開鍵をedition.shに書いてください（docs/release.md）"
    clean || stop "コミットしていない変更があります。何から作ったか分からなくなるので、先にコミットしてください"
    commit=$(git -C "$here" rev-parse HEAD)

    work=$(mktemp -d) || exit 1
    trap 'rm -rf "${work:?}"' EXIT
    built=$(build) || stop "作れませんでした"
    built=$here/${built#"$here/"}
    [ -d "$built" ] || stop "できたはずのアプリが見つかりません"
    version=$(plutil -extract CFBundleShortVersionString raw "$built/Contents/Info.plist")
    # Before the long wait for Apple. With another key, nobody who has this version would ever get the next one.
    [ "$(public_key)" = "$gluon_update_key" ] || stop "キーチェーンの更新用の鍵が、edition.shの公開鍵と合いません"
    out=$places/Gluon-$version
    [ ! -e "$out" ] || stop "$out は、もうあります。配った版なら、project.ymlのMARKETING_VERSIONを上げてください。配っていなければ、消してください"

    # Twice: the app keeps its own ticket after it was dragged out of the image, so that it opens without a network.
    mkdir "$work/image"
    app=$work/image/Gluon.app
    ditto "$built" "$app"
    ditto -c -k --keepParent "$app" "$work/Gluon.zip"
    notarize "$work/Gluon.zip"
    staple "$app" || stop "アプリに公証の印を付けられませんでした"
    check "$app" || stop "公証の後のアプリが検査に通りませんでした"

    ln -s /Applications "$work/image/Applications"
    hdiutil create -quiet -volname "$gluon_name" -srcfolder "$work/image" -format UDZO "$work/Gluon.dmg" || stop "配るファイルを作れませんでした"
    sign "$work/Gluon.dmg" || stop "配るファイルに署名できませんでした"
    notarize "$work/Gluon.dmg"
    staple "$work/Gluon.dmg" || stop "配るファイルに公証の印を付けられませんでした"
    opens "$work/image" "$work/Gluon.dmg" || stop "macOSが、できたものを開かせません"

    mkdir "$work/out"
    mv "$work/Gluon.dmg" "$work/out/Gluon-$version.dmg"
    list "$work/out" "$gluon_downloads/v$version" || stop "版の一覧を作れませんでした"
    # The tool can go on without the key, with only a warning.
    listed "$work/out/appcast.xml" || stop "版の一覧に、正しい署名がありません"
    for text in 'sparkle:edSignature="' "$gluon_downloads/v$version/Gluon-$version.dmg" "$gluon_id</sparkle:bundleIdentifier>"; do
        grep -qF "$text" "$work/out/appcast.xml" || stop "版の一覧に、足りないものがあります: $text"
    done

    # Last, so that whatever lies there is whole.
    mkdir -p "$places"
    mv -n "$work/out" "$out"
    say "できました。まだ、どこにも公開していません。"
    say "$out"
    say "SHA-256: $(shasum -a 256 "$out/Gluon-$version.dmg" | cut -d' ' -f1)"
    say "コミット: $commit"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
