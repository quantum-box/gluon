#!/bin/bash
# Shows that check.sh refuses each kind of bad app.   apple/check-test.sh <good Gluon.app>
set -euo pipefail
cd "$(dirname "$0")"
good=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
helper=Contents/Helpers/GluonAgent.app
host=Contents/Helpers/gluon-chrome-host
cli=Contents/Helpers/vlt
fill=Contents/PlugIns/GluonAutoFill.appex
safari=Contents/PlugIns/GluonSafari.appex
. ./edition.sh
base=$gluon_id
rights() { printf '<plist version="1.0"><dict>%s</dict></plist>' "$2" > "$tmp/$1.plist"; }
yes() { printf '<key>%s</key><true/>' "$1"; }
one() { printf '<key>%s</key><array><string>%s</string></array>' "$1" "$2"; }
autofill=$(yes com.apple.developer.authentication-services.autofill-credential-provider)
sandbox=$(yes com.apple.security.app-sandbox)
group=$(one com.apple.security.application-groups "ABCDE12345.$base")
rights debug "$(yes com.apple.security.get-task-allow)"
rights agent-name "<key>com.apple.application-identifier</key><string>ABCDE12345.$base.agent</string>"
rights cli-name "<key>com.apple.application-identifier</key><string>ABCDE12345.$base.cli</string>"
rights host-name "<key>com.apple.application-identifier</key><string>ABCDE12345.$base.chrome-host</string>"
# As in a signed build of a team that nobody here belongs to, with the names that Xcode adds.
own() { printf '<key>com.apple.application-identifier</key><string>ABCDE12345.%s</string><key>com.apple.developer.team-identifier</key><string>ABCDE12345</string>' "$1"; }
rights window "$autofill$(own "$base")"
rights agent "$(one keychain-access-groups "ABCDE12345.$base.agent")$(own "$base.agent")"
rights fill "$autofill$sandbox$group$(own "$base.autofill")"
rights safari "$sandbox$group$(own "$base.safari")"
rights safari-unboxed "$group"
rights fill-nameless "$autofill$sandbox$group"
rights fill-unboxed "$autofill$group"
rights fill-group "$autofill$sandbox$(one com.apple.security.application-groups "ABCDE12345.$base-vault")"
rights fill-keychain "$autofill$sandbox$group$(one keychain-access-groups "ABCDE12345.$base.agent")"
sign() { codesign --force --sign - "$@" 2>/dev/null; }
seal() { sign --options runtime "$1"; }

refused() { # name, the reason that check.sh must give, how to spoil a copy
    local app=$tmp/Gluon.app
    rm -rf "$app"
    cp -R "$good" "$app"
    "$3" "$app"
    if ./check.sh "$app" ${4:-} 2> "$tmp/why"; then echo "check-test: accepted: $1" >&2; exit 1; fi
    grep -q "$2" "$tmp/why" || { echo "check-test: refused for another reason: $1" >&2; cat "$tmp/why" >&2; exit 1; }
}
debuggable() { sign --options runtime --entitlements "$tmp/debug.plist" "$1/$helper"; seal "$1"; }
soft() { sign "$1/$helper"; seal "$1"; }
renamed() { sign --options runtime --identifier com.example.other "$1/$helper"; seal "$1"; }
extra() { cp /usr/bin/true "$1/Contents/Helpers/more"; seal "$1/Contents/Helpers/more"; seal "$1"; }
vault_in_window() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/Contents/MacOS/Gluon"; seal "$1"; }
stripped_vault_in_window() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/Contents/MacOS/Gluon"; strip "$1/Contents/MacOS/Gluon" 2>/dev/null; seal "$1"; }
other_build() { plutil -replace CFBundleVersion -string 999 "$1/$helper/Contents/Info.plist"; seal "$1/$helper"; seal "$1"; }
other_service() { sed -i '' 's/\.admin/.other/' "$1/Contents/Library/LaunchAgents/"*.plist; seal "$1"; }
changed() { echo x >> "$1/$helper/Contents/Info.plist"; }
# Linked with the library for the tests, and without the names that would give it away.
notes_in_files() {
    printf 'int gl_call(); int main(void) { return gl_call(); }' | cc -w -x c - -x none ../target/app-tests/release/libvault_ffi.a \
        -framework Security -framework CoreFoundation -o "$1/$helper/Contents/MacOS/GluonAgent"
    strip "$1/$helper/Contents/MacOS/GluonAgent" 2>/dev/null
    seal "$1/$helper"; seal "$1"
}
agent_without_vault() {
    printf 'int main(void) { return 0; }' | cc -x c - -o "$1/$helper/Contents/MacOS/GluonAgent"
    seal "$1/$helper"; seal "$1"
}
agent_name() { sign --options runtime --entitlements "$tmp/agent-name.plist" "$1"; }
script() { mkdir -p "$1/Contents/Resources"; printf '#!/bin/sh\n' > "$1/Contents/Resources/more"; chmod +x "$1/Contents/Resources/more"; seal "$1"; }
link() { mkdir -p "$1/Contents/Resources"; ln -s ../MacOS/Gluon "$1/Contents/Resources/more"; seal "$1"; }
environment() { plutil -insert EnvironmentVariables -json '{"X":"y"}' "$1/Contents/Library/LaunchAgents/"*.plist; seal "$1"; }
second_agent() { cp "$1/Contents/Library/LaunchAgents/"*.agent.plist "$1/Contents/Library/LaunchAgents/other.plist"; seal "$1"; }
# How a program without a bundle carries its build number, as the real one does.
bare() { # file, build, name
    printf '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string><key>CFBundleVersion</key><string>%s</string></dict></plist>' "$base.$3" "$2" > "$tmp/bare.plist"
    printf 'int main(void) { return 0; }' | cc -x c - -Wl,-sectcreate,__TEXT,__info_plist,"$tmp/bare.plist" -o "$1"
    seal "$1"
}
host_of_another_build() { bare "$1/$host" 999 chrome-host; seal "$1"; }
host_without_a_build() { printf 'int main(void) { return 0; }' | cc -x c - -o "$1/$host"; sign --options runtime --identifier "$base.chrome-host" "$1/$host"; seal "$1"; }
host_renamed() { sign --options runtime --identifier com.example.other "$1/$host"; seal "$1"; }
host_soft() { sign "$1/$host"; seal "$1"; }
host_debuggable() { sign --options runtime --entitlements "$tmp/debug.plist" "$1/$host"; seal "$1"; }
# Changes the type of both forms of the entitlements, and the hashes of them, so that only the entitlements
# are wrong. codesign would not sign such a file.
host_unreadable() {
    host_debuggable "$1"
    perl -0777 -MDigest::SHA=sha256 -i -pe '
        for my $type ("q", "r") {
            /\xfa\xde\x71$type(....)/s or die; my $old = substr($_, $-[0], unpack("N", $1)); my $new = $old;
            substr($new, 3, 1) = "p"; my ($a, $b) = (sha256($old), sha256($new));
            s/\Q$old\E/$new/ && s/\Q$a\E/$b/ or die
        }' "$1/$host"
    seal "$1"
}
host_missing() { rm "$1/$host"; seal "$1"; }
vault_in_host() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/$host"; strip "$1/$host" 2>/dev/null; sign --options runtime --identifier "$base.chrome-host" "$1/$host"; seal "$1"; }
cli_missing() { rm "$1/$cli"; seal "$1"; }
cli_renamed() { sign --options runtime --identifier com.example.other "$1/$cli"; seal "$1"; }
cli_soft() { sign "$1/$cli"; seal "$1"; }
cli_debuggable() { sign --options runtime --entitlements "$tmp/debug.plist" "$1/$cli"; seal "$1"; }
cli_of_another_build() { bare "$1/$cli" 999 cli; seal "$1"; }
vault_in_cli() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/$cli"; strip "$1/$cli" 2>/dev/null; sign --options runtime --identifier "$base.cli" "$1/$cli"; seal "$1"; }
# The tool for developers opens vaults by itself, without the library that the agent uses.
tool_as_cli() { cp ../target/app-tests/release/vlt-dev "$1/$cli"; strip "$1/$cli" 2>/dev/null; sign --options runtime --identifier "$base.cli" "$1/$cli"; seal "$1"; }
tool_as_window() { cp ../target/app-tests/release/vlt-dev "$1/Contents/MacOS/Gluon"; strip "$1/Contents/MacOS/Gluon" 2>/dev/null; seal "$1"; }
tool_as_host() { cp ../target/app-tests/release/vlt-dev "$1/$host"; strip "$1/$host" 2>/dev/null; sign --options runtime --identifier "$base.chrome-host" "$1/$host"; seal "$1"; }
tool_as_fill() { cp ../target/app-tests/release/vlt-dev "$1/$fill/Contents/MacOS/GluonAutoFill"; strip "$1/$fill/Contents/MacOS/GluonAutoFill" 2>/dev/null; seal "$1/$fill"; seal "$1"; }
fill_renamed() { sign --options runtime --identifier com.example.other "$1/$fill"; seal "$1"; }
fill_soft() { sign "$1/$fill"; seal "$1"; }
fill_of_another_build() { plutil -replace CFBundleVersion -string 999 "$1/$fill/Contents/Info.plist"; seal "$1/$fill"; seal "$1"; }
vault_in_fill() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/$fill/Contents/MacOS/GluonAutoFill"; strip "$1/$fill/Contents/MacOS/GluonAutoFill" 2>/dev/null; seal "$1/$fill"; seal "$1"; }
more_offers() { plutil -insert NSExtension.NSExtensionAttributes.ASCredentialProviderExtensionCapabilities.SupportsConditionalPasskeyRegistration -bool YES "$1/$fill/Contents/Info.plist"; seal "$1/$fill"; seal "$1"; }
fewer_offers() { plutil -remove NSExtension.NSExtensionAttributes.ASCredentialProviderExtensionCapabilities.ProvidesPasskeys "$1/$fill/Contents/Info.plist"; seal "$1/$fill"; seal "$1"; }
suggesting() {
    printf '#import <AuthenticationServices/AuthenticationServices.h>\nint main(void) { return ASCredentialIdentityStore.sharedStore == nil; }' |
        cc -x objective-c - -framework AuthenticationServices -framework Foundation -o "$1/$2"
}
fill_suggesting() { suggesting "$1" "$fill/Contents/MacOS/GluonAutoFill"; seal "$1/$fill"; seal "$1"; }
window_not_suggesting() { printf 'int main(void) { return 0; }' | cc -x c - -o "$1/Contents/MacOS/Gluon"; seal "$1"; }
extension=Contents/Resources/ChromeExtension
extension_changed() { echo '//' >> "$1/$extension/content.js"; seal "$1"; }
extension_more() { echo '//' > "$1/$extension/more.js"; seal "$1"; }
extension_hidden() { echo '//' > "$1/$extension/.DS_Store"; seal "$1"; }
extension_less() { rm "$1/$extension/policy.js"; seal "$1"; }
extension_of_another_edition() { sed -i '' "s/$gluon_chrome/com.quantum_box.gluon/" "$1/$extension/host.js"; seal "$1"; }
extension_missing() { rm -r "$1/$extension"; seal "$1"; }
safari_changed() { echo '//' >> "$1/$safari/Contents/Resources/content.js"; seal "$1/$safari"; seal "$1"; }
safari_more() { echo '//' > "$1/$safari/Contents/Resources/more.js"; seal "$1/$safari"; seal "$1"; }
safari_less() { rm "$1/$safari/Contents/Resources/policy.js"; seal "$1/$safari"; seal "$1"; }
safari_missing() { rm -r "${1:?}/$safari"; seal "$1"; }
safari_renamed() { sign --options runtime --identifier com.example.other "$1/$safari"; seal "$1"; }
vault_in_safari() { cp "$1/$helper/Contents/MacOS/GluonAgent" "$1/$safari/Contents/MacOS/GluonSafari"; strip "$1/$safari/Contents/MacOS/GluonSafari" 2>/dev/null; seal "$1/$safari"; seal "$1"; }
safari_as_another() { plutil -replace NSExtension.NSExtensionPointIdentifier -string com.apple.Safari.extension "$1/$safari/Contents/Info.plist"; seal "$1/$safari"; seal "$1"; }
# Every program with the rights it should have, except that one of them gets others.
entitled() { # app, program, rights
    local p
    for p in "$helper agent" "$fill fill" "$safari safari" "$host" "$cli" " window"; do
        local place=${p%% *} own=${p#* }
        [[ $place = "$host" || $place = "$cli" ]] && own=
        [ "$place" = "${2:-none}" ] && own=$3
        sign --options runtime ${own:+--entitlements "$tmp/$own.plist"} "$1/$place"
    done
}
right_rights() { entitled "$1"; }
fill_unboxed() { entitled "$1" "$fill" fill-unboxed; }
fill_group() { entitled "$1" "$fill" fill-group; }
fill_keychain() { entitled "$1" "$fill" fill-keychain; }
fill_named_agent() { entitled "$1" "$fill" agent-name; }
safari_unboxed() { entitled "$1" "$safari" safari-unboxed; }
safari_filling() { entitled "$1" "$safari" fill-nameless; }
host_keychain() { entitled "$1" "$host" agent; }
cli_keychain() { entitled "$1" "$cli" agent; }
cli_name() { entitled "$1" "$cli" cli-name; }
host_name() { entitled "$1" "$host" host-name; }
host_group() { entitled "$1" "$host" fill; }
agent_group() { entitled "$1" "$helper" fill-nameless; }
agent_says_more() { perl -pi -e 's/unlock the vault to sign in/UNLOCK THE VAULT TO SIGN IN/' "$1/$helper/Contents/MacOS/GluonAgent"; seal "$1/$helper"; seal "$1"; }
cli_silent() { bare "$1/$cli" "$(plutil -extract CFBundleVersion raw "$1/Contents/Info.plist")" cli; seal "$1"; }
names_of_another_edition() { perl -pi -e "s/\Q$base\E\./${base}x/g" "$1/$host"; sign --options runtime --identifier "$base.chrome-host" "$1/$host"; seal "$1"; }
nothing() { :; }
comes_from_elsewhere() { plutil -replace SUFeedURL -string https://example.com/ "$1/Contents/Info.plist"; seal "$1"; }
host_of_another_extension() { perl -pi -e "s/$gluon_extension/${gluon_extension//[a-p]/a}/g" "$1/$host"; sign --options runtime --identifier "$base.chrome-host" "$1/$host"; seal "$1"; }

if [ "$EDITION" = release ]; then
    # Only what this edition has more than the other one.
    sparkle=Contents/Frameworks/Sparkle.framework
    seal_all() { seal "$1/$sparkle/Versions/B"; seal "$1"; }
    unsigned_list() { plutil -remove SURequireSignedFeed "$1/Contents/Info.plist"; seal "$1"; }
    other_key() { plutil -replace SUPublicEDKey -string AAAA "$1/Contents/Info.plist"; seal "$1"; }
    sparkle_missing() { rm -r "${1:?}/$sparkle"; seal "$1"; }
    sparkle_more() { cp /usr/bin/true "$1/$sparkle/Versions/B/more"; seal "$1/$sparkle/Versions/B/more"; seal_all "$1"; }
    sparkle_soft() { sign "$1/$sparkle/Versions/B/Autoupdate"; seal_all "$1"; }
    sparkle_debuggable() { sign --options runtime --entitlements "$tmp/debug.plist" "$1/$sparkle/Versions/B/Autoupdate"; seal_all "$1"; }
    sparkle_of_another_version() { plutil -replace CFBundleShortVersionString -string 2.9.0 "$1/$sparkle/Versions/B/Resources/Info.plist"; seal_all "$1"; }

    refused "right in everything but the certificate" "not signed by the team" right_rights ABCDE12345
    refused "names of another edition" "chrome-host has names of another edition" names_of_another_edition
    refused "versions from elsewhere" "come in another way" comes_from_elsewhere
    refused "a list that nobody signed" "come in another way" unsigned_list
    refused "versions signed with another key" "come in another way" other_key
    refused "no Sparkle" "not the Sparkle" sparkle_missing
    refused "another version of Sparkle" "not the Sparkle" sparkle_of_another_version
    refused "one more program in Sparkle" "unexpected programs" sparkle_more
    refused "Sparkle without hardened runtime" "Autoupdate runs without the hardened runtime" sparkle_soft
    refused "debuggable Sparkle" "Autoupdate has other entitlements" sparkle_debuggable
    refused "link" "a link" link
    echo "check-test: every bad app for other people was refused"
    exit
fi

refused "debuggable agent" "other entitlements" debuggable
refused "no hardened runtime" "hardened runtime" soft
refused "wrong identifier" "another identifier" renamed
refused "one more program" "unexpected programs" extra
refused "vault in the window" "MacOS/Gluon contains the vault" vault_in_window
refused "stripped vault in the window" "MacOS/Gluon contains the vault" stripped_vault_in_window
refused "agent without the vault" "agent does not contain the vault" agent_without_vault
refused "agent of another build" "from another build" other_build
refused "another Mach service" "told something else" other_service
refused "notes in files, stripped" "keep its notes in files" notes_in_files
refused "window named like the agent" "claims to be another program" agent_name
refused "window named like the agent, with a team" "claims to be another program" agent_name ABCDE12345
refused "script" "unexpected programs" script
refused "link" "a link" link
refused "launchd sets variables" "told something else" environment
refused "second launchd entry" "more than our agent" second_agent
refused "changed after signing" "signature is not valid" changed
refused "unsigned passed off as signed" "other entitlements" nothing ABCDE12345
refused "right in everything but the certificate" "not signed by the team" right_rights ABCDE12345

refused "host missing" "unexpected programs" host_missing
refused "host with another identifier" "chrome-host has another identifier" host_renamed
refused "host without hardened runtime" "chrome-host runs without the hardened runtime" host_soft
refused "debuggable host" "chrome-host has other entitlements" host_debuggable
refused "host with unreadable entitlements" "chrome-host cannot be read" host_unreadable
refused "host of another build" "chrome-host is from another build" host_of_another_build
refused "host without a build number" "chrome-host is from another build" host_without_a_build
refused "vault in the host" "chrome-host contains the vault" vault_in_host
refused "host with the agent's keychain" "chrome-host has other entitlements" host_keychain ABCDE12345
refused "host with a right that needs a profile" "chrome-host has other entitlements" host_name ABCDE12345
refused "host in our group" "chrome-host has other entitlements" host_group ABCDE12345

refused "command missing" "unexpected programs" cli_missing
refused "command with another identifier" "vlt has another identifier" cli_renamed
refused "command without hardened runtime" "vlt runs without the hardened runtime" cli_soft
refused "debuggable command" "vlt has other entitlements" cli_debuggable
refused "command of another build" "vlt is from another build" cli_of_another_build
refused "vault in the command" "vlt contains the vault" vault_in_cli
refused "developer tool as the command" "vlt contains the vault" tool_as_cli
refused "developer tool as the window" "MacOS/Gluon contains the vault" tool_as_window
refused "developer tool as the host" "chrome-host contains the vault" tool_as_host
refused "developer tool as the extension" "AutoFill contains the vault" tool_as_fill
refused "command with the agent's keychain" "vlt has other entitlements" cli_keychain ABCDE12345
refused "command with a right that needs a profile" "vlt has other entitlements" cli_name ABCDE12345

refused "extension with another identifier" "AutoFill has another identifier" fill_renamed
refused "extension without hardened runtime" "AutoFill runs without the hardened runtime" fill_soft
refused "extension of another build" "AutoFill is from another build" fill_of_another_build
refused "vault in the extension" "AutoFill contains the vault" vault_in_fill
refused "extension without a sandbox" "AutoFill has other entitlements" fill_unboxed ABCDE12345
refused "extension in another group" "AutoFill has other entitlements" fill_group ABCDE12345
refused "extension with the agent's keychain" "AutoFill has other entitlements" fill_keychain ABCDE12345
refused "extension named like the agent" "AutoFill claims to be another program" fill_named_agent ABCDE12345
refused "agent with the extension's rights" "GluonAgent has other entitlements" agent_group ABCDE12345
refused "passkeys made without the owner" "offers something else" more_offers
refused "passkeys not offered" "offers something else" fewer_offers
refused "names given to macOS by the extension" "AutoFill can give macOS names to suggest" fill_suggesting
refused "a window that cannot take names back" "cannot take back the names" window_not_suggesting
refused "question of the agent changed" "GluonAgent says something else" agent_says_more
refused "command without its texts" "vlt says something else" cli_silent
refused "names of another edition" "chrome-host has names of another edition" names_of_another_edition
refused "new versions for the one to try things out" "come in another way" comes_from_elsewhere
refused "host for another extension" "lets in another extension" host_of_another_extension
refused "extension that asks another Gluon" "asks another host" extension_of_another_edition
for how in changed more hidden less missing; do refused "Chrome extension: $how" "not the one in the source" "extension_$how"; done
for how in changed more less; do refused "Safari extension: $how" "Safari is not the one in the source" "safari_$how"; done
refused "Safari extension missing" "unexpected programs" safari_missing
refused "Safari extension with another identifier" "GluonSafari has another identifier" safari_renamed
refused "vault in the Safari extension" "GluonSafari contains the vault" vault_in_safari
refused "Safari extension of another kind" "something else to macOS" safari_as_another
refused "Safari extension without a sandbox" "GluonSafari has other entitlements" safari_unboxed ABCDE12345
refused "Safari extension with the rights to fill in" "GluonSafari has other entitlements" safari_filling ABCDE12345
echo "check-test: every bad app was refused"
