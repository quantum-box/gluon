#!/bin/bash
# Fails unless the app holds exactly the programs it should, each signed as it should be, and the vault
# is in the agent alone.   apple/check.sh <Gluon.app> [team ID]
set -euo pipefail
app=$1 team=${2:-}
base=com.quantum-box.gluon-dev
fail() { echo "check: $*" >&2; exit 1; }
signature() { codesign -d --verbose=2 "$1" 2>&1; }

window=Contents/MacOS/Gluon
agent=Contents/Helpers/GluonAgent.app/Contents/MacOS/GluonAgent
# Whatever could be run, also a script.
programs=$(cd "$app" && { find . -type f -exec file {} + | sed -n 's/^\.\/\(.*\): *Mach-O.*/\1/p'; find . -type f -perm +111 | sed 's/^\.\///'; } | sort -u)
[ "$programs" = "$(printf '%s\n' "$agent" "$window" | sort)" ] || fail "unexpected programs: $programs"
[ -z "$(find "$app" -type l)" ] || fail "a link could lead to other programs"

codesign --verify --deep --strict "$app" || fail "the signature is not valid"
version=
for p in "$window" "$agent"; do
    name=$base entitled=
    [ "$p" = "$agent" ] && name=$base.agent
    [ "$p" = "$agent" ] && [ -n "$team" ] && entitled=keychain-access-groups
    s=$(signature "$app/$p")
    grep -qx "Identifier=$name" <<< "$s" || fail "$p has another identifier"
    grep -q '^CodeDirectory .*flags=0x[0-9a-f]*([a-z,]*runtime' <<< "$s" || fail "$p runs without the hardened runtime"
    # Unreadable must not pass for none.
    codesign -d --entitlements - --xml "$app/$p" 2>&1 | grep -qi 'invalid entitlements' && fail "the entitlements of $p cannot be read"
    rights=$(codesign -d --entitlements - --xml "$app/$p" 2>/dev/null)
    keys=$( [ -z "$rights" ] || plutil -convert xml1 -o - - <<< "$rights" | sed -n 's/.*<key>\(.*\)<\/key>.*/\1/p')
    # These two may only repeat who it is. The first also opens the keychain group of that name.
    for own in "com.apple.application-identifier=$team.$name" "com.apple.developer.team-identifier=$team"; do
        key=${own%%=*}
        grep -qx "$key" <<< "$keys" || continue
        [ -n "$team" ] && [ "$(plutil -extract "${key//./\\.}" raw -o - - <<< "$rights")" = "${own#*=}" ] || fail "$p claims to be another program"
        keys=$(grep -vx "$key" <<< "$keys" || true)
    done
    [ "$keys" = "$entitled" ] || fail "$p has other entitlements: $keys"
    if [ -n "$team" ]; then
        codesign --verify -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$app/$p" || fail "$p is not signed by the team"
        if [ -n "$entitled" ]; then
            groups=$(plutil -extract keychain-access-groups json -o - - <<< "$rights")
            [ "$groups" = "[\"$team.$name\"]" ] || fail "$p uses other keychain groups: $groups"
        fi
    fi
    v=$(plutil -extract CFBundleVersion raw "$app/${p%/MacOS/*}/Info.plist")
    [ "$v" = "${version:-$v}" ] || fail "the app and the agent are different builds"
    version=$v
done

# Two signs each, because a name can be stripped and a text can be renamed.
holds() { [ "$(nm "$app/$1" 2>/dev/null | grep -c "$2")" != 0 ] || [ "$(grep -a -c "$3" "$app/$1")" != 0 ]; }
holds "$window" ' _gl_call$' gluon-checkpoint && fail "the window contains the vault"
holds "$agent" ' _gl_call$' gluon-checkpoint || fail "the agent does not contain the vault"
holds "$agent" 'FileRegistry\|FileCheckpoint' note-kept-in-a-file && fail "the agent can keep its notes in files"

plist=Contents/Library/LaunchAgents/$base.agent.plist
[ "$(cd "$app" && find Contents/Library -type f)" = "$plist" ] || fail "launchd would find more than our agent"
sed "s/TEAM/${team:-UNSIGNED}/" "$(dirname "$0")/agent.plist" | cmp -s - "$app/$plist" || fail "launchd would be told something else"
