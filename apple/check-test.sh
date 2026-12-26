#!/bin/bash
# Shows that check.sh refuses each kind of bad app.   apple/check-test.sh <good Gluon.app>
set -euo pipefail
cd "$(dirname "$0")"
good=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
helper=Contents/Helpers/GluonAgent.app
printf '<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>' > "$tmp/debug.plist"
printf '<plist version="1.0"><dict><key>com.apple.application-identifier</key><string>ABCDE12345.com.quantum-box.gluon-dev.agent</string></dict></plist>' > "$tmp/agent-name.plist"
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
agent_name() { sign --options runtime --entitlements "$tmp/agent-name.plist" "$1"; }
script() { mkdir -p "$1/Contents/Resources"; printf '#!/bin/sh\n' > "$1/Contents/Resources/more"; chmod +x "$1/Contents/Resources/more"; seal "$1"; }
link() { mkdir -p "$1/Contents/Resources"; ln -s ../MacOS/Gluon "$1/Contents/Resources/more"; seal "$1"; }
environment() { plutil -insert EnvironmentVariables -json '{"X":"y"}' "$1/Contents/Library/LaunchAgents/"*.plist; seal "$1"; }
second_agent() { cp "$1/Contents/Library/LaunchAgents/"*.agent.plist "$1/Contents/Library/LaunchAgents/other.plist"; seal "$1"; }
nothing() { :; }

refused "debuggable agent" "other entitlements" debuggable
refused "no hardened runtime" "hardened runtime" soft
refused "wrong identifier" "another identifier" renamed
refused "one more program" "unexpected programs" extra
refused "vault in the window" "window contains the vault" vault_in_window
refused "stripped vault in the window" "window contains the vault" stripped_vault_in_window
refused "agent of another build" "different builds" other_build
refused "another Mach service" "told something else" other_service
refused "notes in files, stripped" "keep its notes in files" notes_in_files
refused "window named like the agent" "claims to be another program" agent_name
refused "window named like the agent, with a team" "claims to be another program" agent_name ABCDE12345
refused "script" "unexpected programs" script
refused "link" "a link" link
refused "launchd sets variables" "told something else" environment
refused "second launchd entry" "more than our agent" second_agent
refused "changed after signing" "signature is not valid" changed
refused "unsigned passed off as signed" "other entitlements\|not signed by the team" nothing ABCDE12345
echo "check-test: every bad app was refused"
