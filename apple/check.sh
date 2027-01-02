#!/bin/bash
# Fails unless the app holds exactly the programs it should, each signed as it should be, and the vault
# is in the agent alone.   apple/check.sh <Gluon.app> [team ID]
set -euo pipefail
app=$1 team=${2:-}
. "$(dirname "$0")/edition.sh"
base=$gluon_id
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
fail() { echo "check: $*" >&2; exit 1; }
signature() { codesign -d --verbose=2 "$1" 2>&1; }
# The same contents always look the same.
plain() { plutil -convert xml1 -o - -; }

window=Contents/MacOS/Gluon
agent=Contents/Helpers/GluonAgent.app/Contents/MacOS/GluonAgent
host=Contents/Helpers/gluon-chrome-host
cli=Contents/Helpers/vlt
fill=Contents/PlugIns/GluonAutoFill.appex/Contents/MacOS/GluonAutoFill
safari=Contents/PlugIns/GluonSafari.appex/Contents/MacOS/GluonSafari
all=("$window" "$agent" "$host" "$cli" "$fill" "$safari")
# Whatever could be run, also a script.
programs=$(cd "$app" && {
    # One at a time: beside other files, the answer about a program for two kinds of Mac has no clear end of the name.
    find . -type f -exec sh -c 'for f; do case $(file -b "$f") in Mach-O*) echo "$f" ;; esac; done' sh {} +
    find . -type f -perm +111
} | sed 's/^\.\///' | LC_ALL=C sort -u)
# What others wrote. Only the Gluon for other people has it; see sparkle.sh.
sparkle=() links=
if [ "$EDITION" = release ]; then
    framework=Contents/Frameworks/Sparkle.framework
    sparkle=("$framework/Versions/B/Autoupdate" "$framework/Versions/B/Sparkle" "$framework/Versions/B/Updater.app/Contents/MacOS/Updater")
    links="Autoupdate -> Versions/Current/Autoupdate
Resources -> Versions/Current/Resources
Sparkle -> Versions/Current/Sparkle
Updater.app -> Versions/Current/Updater.app
Versions/Current -> B"
    [ "$(plutil -extract CFBundleShortVersionString raw "$app/$framework/Versions/B/Resources/Info.plist" 2>/dev/null)" = 2.11.2 ] || fail "this is not the Sparkle that was looked at"
fi
[ "$programs" = "$(printf '%s\n' "${all[@]}" ${sparkle[@]+"${sparkle[@]}"} | LC_ALL=C sort)" ] || fail "unexpected programs: $programs"
[ "$(find "$app" -type l | while read -r l; do echo "${l#"$app/${framework:-}/"} -> $(readlink "$l")"; done | LC_ALL=C sort)" = "$links" ] || fail "a link could lead to other programs"

codesign --verify --deep --strict "$app" || fail "the signature is not valid"

# A name can be stripped, so each part of the vault also has a text that it cannot work without. `vlt-v1-`
# is in the encryption itself: every program that can open a vault has it, however it was built.
holds() { [ "$(nm "$app/$1" 2>/dev/null | grep -c "$2")" != 0 ] || [ "$(grep -a -c "$3" "$app/$1")" != 0 ]; }
for p in "$window" "$host" "$cli" "$fill" "$safari" ${sparkle[@]+"${sparkle[@]}"}; do
    holds "$p" ' _gl_call$' 'gluon-checkpoint\|note-kept-in-a-file\|vlt-v1-' && fail "$p contains the vault"
done
for text in gluon-checkpoint vlt-v1-; do # or looking for it above would prove nothing
    grep -a -q "$text" "$app/$agent" || fail "the agent does not contain the vault"
done
holds "$agent" 'FileRegistry\|FileCheckpoint' note-kept-in-a-file && fail "the agent can keep its notes in files"

# Every name inside belongs to this edition, or one Gluon would look for the other's agent or vault. Without the
# signature: there a name can be followed by a byte that looks like one more letter of it. What it says is checked below.
for p in "${all[@]}"; do
    cp "$app/$p" "$scratch/bare" && codesign --remove-signature "$scratch/bare" || fail "the signature of $p cannot be taken off"
    names=$(LC_ALL=C grep -a -o 'com\.quantum[-_]box\.gluon[a-z0-9_-]*' "$scratch/bare" | tr _ - | sort -u) || true
    [ -z "$names" ] || [ "$names" = "$base" ] || fail "$p has names of another edition:" $names
done

version=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
autofill='<key>com.apple.developer.authentication-services.autofill-credential-provider</key><true/>'
# The domain of the passkey that opens Gluon. The agent and the right of the window must mean the same one, or neither has any.
passkey=$(plutil -extract GluonPasskey raw "$app/${agent%/MacOS/*}/Info.plist" 2>/dev/null) || fail "the agent does not say which passkey opens it"
domains=
[ -z "$passkey" ] || domains="<key>com.apple.developer.associated-domains</key><array><string>webcredentials:$passkey</string></array>"
for p in "${all[@]}"; do
    case $p in
        "$window") name=$base entitled=$autofill$domains ;;
        "$agent") name=$base.agent entitled="<key>keychain-access-groups</key><array><string>$team.$base.agent</string></array>" ;;
        "$host") name=$base.chrome-host entitled= ;;
        "$cli") name=$base.cli entitled= ;;
        "$fill") name=$base.autofill entitled="$autofill<key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.application-groups</key><array><string>$team.$base</string></array>" ;;
        "$safari") name=$base.safari entitled="<key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.application-groups</key><array><string>$team.$base</string></array>" ;;
    esac
    [ -n "$team" ] || entitled=
    s=$(signature "$app/$p")
    grep -qx "Identifier=$name" <<< "$s" || fail "$p has another identifier"
    grep -q '^CodeDirectory .*flags=0x[0-9a-f]*([a-z,]*runtime' <<< "$s" || fail "$p runs without the hardened runtime"
    # Read by macOS as the agent will ask for it, also from a program without a bundle.
    codesign --verify -R="info[CFBundleVersion] = \"$version\"" "$app/$p" 2>/dev/null || fail "$p is from another build"
    # Unreadable must not pass for none.
    codesign -d --entitlements - --xml "$app/$p" 2>&1 | grep -qi 'invalid entitlements' && fail "the entitlements of $p cannot be read"
    rights=$(codesign -d --entitlements - --xml "$app/$p" 2>/dev/null)
    rights=$(plain <<< "${rights:-<plist version=\"1.0\"><dict/></plist>}")
    # These two may only repeat who it is. The first also opens the keychain group of that name.
    for own in "com.apple.application-identifier=$team.$name" "com.apple.developer.team-identifier=$team"; do
        key=${own%%=*}
        [[ $p != "$host" && $p != "$cli" ]] || break # without a profile, macOS would not even start it
        grep -q "<key>$key</key>" <<< "$rights" || continue
        [ -n "$team" ] && [ "$(plutil -extract "${key//./\\.}" raw -o - - <<< "$rights")" = "${own#*=}" ] || fail "$p claims to be another program"
        rights=$(plutil -remove "${key//./\\.}" -o - - <<< "$rights")
    done
    [ "$(plain <<< "$rights")" = "$(plain <<< "<plist version=\"1.0\"><dict>$entitled</dict></plist>")" ] || fail "$p has other entitlements: $rights"
done
for p in ${sparkle[@]+"${sparkle[@]}"}; do
    grep -q '^CodeDirectory .*flags=0x[0-9a-f]*([a-z,]*runtime' <<< "$(signature "$app/$p")" || fail "$p runs without the hardened runtime"
    [ -z "$(codesign -d --entitlements - --xml "$app/$p" 2>/dev/null)" ] || fail "$p has other entitlements"
done
if [ -n "$team" ]; then
    for p in "${all[@]}" ${sparkle[@]+"${sparkle[@]}"}; do
        codesign --verify -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$app/$p" || fail "$p is not signed by the team"
        [ "$EDITION" = release ] || continue
        codesign --verify -R="$developer_id" "$app/$p" || fail "$p is not signed with a Developer ID"
        # Without it, the signature would end with the certificate, and Apple would not notarize the app.
        grep -q '^Timestamp=' <<< "$(signature "$app/$p")" || fail "$p has no time from Apple in its signature"
    done
fi

# How new versions come. Each of these rules keeps out a false one, so none may be missing.
rules=$(plutil -convert json -o - "$app/Contents/Info.plist" | tr '{,' '\n\n' | sed -n 's/^"\(SU[A-Za-z]*\)":\(.*[^}]\)}*$/\1=\2/p' | sed 's/\\\//\//g' | LC_ALL=C sort)
wanted=
[ "$EDITION" = dev ] || wanted="SUAllowsAutomaticUpdates=false
SUAllowsKeyRotationBeforeExtraction=false
SUAllowsPackageUpdates=false
SUFeedURL=\"$gluon_feed\"
SUPublicEDKey=\"$gluon_update_key\"
SURequireFeedBundleIdentifier=true
SURequireSignedFeed=true
SUShowReleaseNotes=false
SUSignedFeedFailureExpirationInterval=0
SUVerifyUpdateBeforeExtraction=true"
[ "$rules" = "$wanted" ] || fail "new versions would come in another way: $rules"

# The one in daily use asks its own servers, not those for trying things out. Without an Apple account it has none.
if [ "$EDITION" = release ] && [ -n "$team" ]; then
    for server in "GluonRelay=$gluon_relay" "GluonSync=$gluon_sync"; do
        [ "$(plutil -extract "${server%%=*}" raw "$app/${agent%/MacOS/*}/Info.plist")" = "${server#*=}" ] || fail "the agent asks another server: ${server%%=*}"
    done
    [ -z "$passkey" ] || [ "https://$passkey" = "$gluon_relay" ] || fail "the passkey belongs to another server"
fi

# What macOS may ask the extension for. Everything else would end in a dead end.
offers=$(plutil -extract NSExtension xml1 -o - "$app/${fill%/MacOS/*}/Info.plist")
[ "$(plain <<< "$offers")" = "$(plain <<< '<plist version="1.0"><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.authentication-services-credential-provider-ui</string>
    <key>NSExtensionPrincipalClass</key><string>GluonAutoFill.ProviderViewController</string>
    <key>NSExtensionAttributes</key><dict><key>ASCredentialProviderExtensionCapabilities</key><dict>
        <key>ProvidesPasswords</key><true/><key>ProvidesOneTimeCodes</key><true/><key>ProvidesPasskeys</key><true/>
    </dict></dict></dict></plist>')" ] || fail "the extension offers something else to macOS"
# Names kept there can be read without asking us. Only the window gives any, with the owner's switch for it.
for p in "${all[@]}"; do
    [ "$p" = "$window" ] || [ "$(grep -a -c ASCredentialIdentityStore "$app/$p")" = 0 ] || fail "$p can give macOS names to suggest"
done
grep -a -q ASCredentialIdentityStore "$app/$window" || fail "the window cannot take back the names given to macOS" # or looking for it above would prove nothing

# The words of its questions are inside each program, and they are those of the source.
said=$scratch/said
for p in "$window" "$agent" "$cli" "$fill"; do
    segedit "$app/$p" -extract __TEXT __texts "$said" 2>/dev/null && cmp -s "$said" "$(dirname "$0")/Texts.xcstrings" || fail "$p says something else than the source"
done

for p in "$window" "$host"; do
    [ "$(LC_ALL=C grep -a -o 'chrome-extension://[a-p]*/' "$app/$p" | sort -u)" = "chrome-extension://$gluon_extension/" ] || fail "$p lets in another extension of Chrome"
done
# What the owner loads into Chrome runs beside every page, so it is the source and nothing else.
extension=$app/Contents/Resources/ChromeExtension source=$(dirname "$0")/../chrome/extension
grep -qxF "const HOST = '$gluon_chrome';" "$extension/host.js" 2>/dev/null || fail "the extension for Chrome is not the one in the source: it asks another host"
[ -z "$(find "$extension" -name '.*')" ] && diff -r -x .DS_Store -x host.js "$source" "$extension" >&2 &&
    sed "s/com\.quantum_box\.gluon_dev/$gluon_chrome/" "$source/host.js" | cmp -s - "$extension/host.js" || fail "the extension for Chrome is not the one in the source"
# As is the one in Safari. It says what it is in the same place as every extension of macOS.
part=${safari%/MacOS/*}
"$source/../safari/copy.sh" "$scratch/safari"
[ -z "$(find "$app/$part/Resources" -name '.*')" ] && diff -r "$scratch/safari" "$app/$part/Resources" >&2 || fail "the extension for Safari is not the one in the source"
offers=$(plutil -extract NSExtension xml1 -o - "$app/$part/Info.plist")
[ "$(plain <<< "$offers")" = "$(plain <<< '<plist version="1.0"><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.Safari.web-extension</string>
    <key>NSExtensionPrincipalClass</key><string>GluonSafari.SafariWebExtensionHandler</string></dict></plist>')" ] || fail "the extension for Safari is something else to macOS"

plist=Contents/Library/LaunchAgents/$base.agent.plist
[ "$(cd "$app" && find Contents/Library -type f)" = "$plist" ] || fail "launchd would find more than our agent"
sed "s/TEAM/${team:-UNSIGNED}/; s/GLUON_ID/$base/" "$(dirname "$0")/agent.plist" | cmp -s - "$app/$plist" || fail "launchd would be told something else"
