#!/bin/bash
# Shows that install.sh never leaves the Mac without a whole, working app.   apple/install-test.sh
# Made-up apps in a temporary folder. What would touch the real Mac or needs a signing team is replaced below;
# the copying, the exchange, the looking for programs and every way back are the real ones.
set -euo pipefail
cd "$(dirname "$0")"
# Everything below is removed at the end, so without a folder of our own nothing may go on.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/gluon-install-test.XXXXXX") || exit 1
tmp=$(realpath "$tmp") || exit 1
[[ $tmp = /*/gluon-install-test.?????? && -d $tmp ]] || exit 1
readonly tmp
cc -fobjc-arc -framework AppKit -o "$tmp/tool" install-tool.m
kill_ours() { local p; for p in $("$tmp/tool" running "$tmp"); do kill -KILL "$p" 2>/dev/null || true; done; }
trap 'kill_ours; chmod -R u+w "${tmp:?}"; rm -rf "${tmp:?}"' EXIT
name=setup
fail() { echo "install-test: $name: $*" >&2; cat "$tmp/out" >&2; exit 1; }

# Both programs of a made-up app: they write down how they start and end. With a file `stuck` the program ends
# only when killed, with `dead` it never runs.
cat > "$tmp/program.c" <<'C'
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int n, char **a) { // log, version
    char file[1200];
    snprintf(file, sizeof file, "%s.dead", a[0]);
    if (n != 3 || access(file, F_OK) == 0) return 1;
    snprintf(file, sizeof file, "%s.stuck", a[0]);
    int stays = access(file, F_OK) == 0, got;
    const char *me = strrchr(a[0], '/') + 1;
    signal(SIGTERM, SIG_DFL); // ignored in what `leave` starts here, but not in what `open` starts
    sigset_t s;
    sigfillset(&s);
    sigprocmask(SIG_BLOCK, &s, NULL);
    FILE *log = fopen(a[1], "a");
    setlinebuf(log);
    fprintf(log, "%s %s starts\n", me, a[2]);
    sigemptyset(&s);
    sigaddset(&s, SIGTERM);
    do sigwait(&s, &got); while (stays);
    fprintf(log, "%s %s ends\n", me, a[2]);
    return 0;
}
C
cc -Wall -Werror -o "$tmp/program" "$tmp/program.c"

apps=$tmp/apps
app=$apps/Gluon.app
built=$tmp/built/Gluon.app
window=Contents/MacOS/Gluon
agent=Contents/Helpers/GluonAgent.app/Contents/MacOS/GluonAgent
ours="com.quantum-box.gluon-dev ABCDE12345"

make_app() { # place, version, who signed it
    mkdir -p "$(dirname "$1/$window")" "$(dirname "$1/$agent")"
    cp "$tmp/program" "$1/$window"
    cp "$tmp/program" "$1/$agent"
    echo "$2" > "$1/Contents/version"
    echo "$3" > "$1/Contents/signer"
    echo whole > "$1/last"
}
version() { cat "$1/Contents/version" 2>/dev/null || echo none; }

# Opens like the real one: the window asks for the agent, and launchd starts it.
launch() {
    local v
    v=$(version "$1")
    ("$1/$window" "$tmp/log" "$v" > /dev/null 2>&1 9<&- &) # 9 is the lock of install.sh, that `open` would not pass on
    ("$1/$agent" "$tmp/log" "$v" > /dev/null 2>&1 9<&- &)
}

install() { install_to "$tmp/out" "$@"; }
install_to() { # where it writes, what else to replace, then arguments
    local out=$1 change=$2
    shift 2
    (
        # Loaded, not run: a normal run has no way to get here.
        source ./install.sh
        target=$app support=$tmp/support
        to_quit=1200 to_lock=1200 to_open=1200 to_answer=1200 to_settle=2
        export DEVELOPMENT_TEAM=ABCDE12345
        build() { echo "build $*" >> "$tmp/calls"; echo "$tmp/built/Gluon.app"; }
        check() { [ -f "$1/last" ]; }
        start() { launch "$1"; }
        quit() { kill -TERM "$1"; }
        signer() { cat "$1/Contents/signer" 2>/dev/null || true; }
        runs_out() { echo 2999-01-01T00:00:00Z; }
        "$change"
        main "$@"
    ) > "$out" 2>&1
}
nothing() { :; }
# Only for what never happens, however long one waits.
brief() { to_quit=4 to_lock=4 to_open=4 to_answer=4; }

begin() { # name, version of the app that is there or none
    name=$1
    kill_ours
    if [ -d "$apps" ]; then chmod -R u+w "${tmp:?}/apps"; fi
    rm -rf "${tmp:?}/apps" "${tmp:?}/built" "${tmp:?}/support" "${tmp:?}/log" "${tmp:?}/calls"
    mkdir "$apps"
    touch "$tmp/log" "$tmp/calls"
    make_app "$built" new "$ours"
    [ "$2" = none ] || make_app "$app" "$2" "$ours"
}
logged() { # line, how often
    local i
    for ((i = 0; i < 3000; i++)); do
        [ "$(grep -cx "$1" "$tmp/log")" -lt "${2:-1}" ] || return 0
        sleep 0.1
    done
    fail "never: $1"
}
open_old() { launch "$app"; logged "Gluon old starts"; logged "GluonAgent old starts"; }
running() { [ -n "$("$tmp/tool" running "$app" "$1")" ]; }
clean() { [ ! -e "$apps/.Gluon-install" ] || fail "left something behind"; }
refused() { # reason, what is there afterwards, what to replace, arguments
    local why=$1 there=$2
    shift 2
    if install "$@"; then fail "went through"; fi
    grep -q -- "$why" "$tmp/out" || fail "another reason than: $why"
    [ "$(version "$app")" = "$there" ] || fail "now there is: $(version "$app")"
}
untouched() {
    ! grep -q ends "$tmp/log" || fail "something was ended"
    running "$window" && running "$agent" || fail "the old one does not run"
    clean
}
# Ended, put back and started again.
old_is_back() { logged "Gluon old starts" 2; logged "GluonAgent old starts" 2; running "$window" && running "$agent" || fail "the old one does not run"; clean; }

# What goes well

begin "first installation" none
install nothing || fail failed
[ "$(version "$app")" = new ] || fail "not installed"
running "$window" || fail "not started"
clean

begin "update" old
open_old
(while [ -f "$app/last" ]; do :; done) & # never a moment without the whole app
watch=$!
install nothing -allowProvisioningUpdates build || fail failed
kill "$watch" 2>/dev/null || fail "there was a moment without the app"
wait "$watch" 2>/dev/null || true
[ "$(version "$app")" = new ] || fail "not replaced"
[ "$(grep ends "$tmp/log" | tr '\n' ,)" = "Gluon old ends,GluonAgent old ends," ] || fail "the wrong order: $(cat "$tmp/log")"
grep -qx "build -allowProvisioningUpdates build" "$tmp/calls" || fail "arguments lost"
running "$window" && running "$agent" || fail "the new one does not run"
[ ! -e "$built" ] || fail "a second Gluon stays"
clean

begin "update while nothing runs" old
install nothing || fail failed
[ "$(version "$app")" = new ] || fail "not replaced"

# Between the end of the old agent and the exchange, git or a browser may have it started again.
begin "old agent started again" old
open_old
started_again() {
    eval "real_$(declare -f end_agent)"
    end_agent() {
        real_end_agent "$1" || return 1
        if [ "$1" = "$target" ]; then
            ("$1/$agent" "$tmp/log" again > /dev/null 2>&1 9<&- &)
            logged "GluonAgent again starts"
        fi
    }
}
install started_again || fail failed
grep -qx "GluonAgent again ends" "$tmp/log" || fail "the old agent runs on"

begin "one that was killed left its folder" old
killed() { copy() { sh -c 'kill -KILL $PPID' 9<&-; }; }
if install killed 2> /dev/null; then fail "was not killed"; fi
[ -e "$apps/.Gluon-install" ] || fail "nothing was left"
[ "$(version "$app")" = old ] || fail "the old one is gone"
install nothing || fail failed
[ "$(version "$app")" = new ] || fail "not replaced"
clean

begin "killed just before the exchange" old
open_old
killed_before() { sync() { [ ! -e "$work/old" ] || sh -c 'kill -KILL $PPID' 9<&-; }; }
if install killed_before 2> /dev/null; then fail "was not killed"; fi
grep -q yes "$apps/.Gluon-install/old" || fail "no note"
[ "$(version "$app") $(version "$apps/.Gluon-install/app")" = "old new" ] || fail "not killed before"
make_app "$built" newer "$ours"
touch "$built/$agent.dead" # allowed: this time no agent ran, so only the window knows what is missing
no_agent() { to_answer=4; }
install no_agent || fail failed
[ "$(version "$app")" = newer ] || fail "not replaced"
clean

# Killed after the exchange: nobody knows whether the new app runs, and the old one is only in our folder.
killed_late() { start() { sh -c 'kill -KILL $PPID' 9<&-; }; }
half_way() { # name of the test
    begin "$1" old
    open_old
    if install killed_late 2> /dev/null; then fail "was not killed"; fi
    [ "$(version "$app") $(version "$apps/.Gluon-install/app")" = "new old" ] || fail "not killed between"
    make_app "$built" newer "$ours"
}
half_way "killed after the exchange, and the new one runs"
install nothing || fail failed
logged "GluonAgent new ends"
[ "$(version "$app")" = newer ] || fail "not replaced"
clean
half_way "killed after the exchange, and then the build fails"
no_build() { build() { return 65; }; }
refused "作れませんでした" new no_build
running "$window" && running "$agent" || fail "the one that was left does not run"
clean
no_window() { to_open=4; }
half_way "killed after the exchange, and the new window dies"
touch "$app/$window.dead"
refused "途中で終わっていました" old no_window
old_is_back
[ "$(grep -c build "$tmp/calls")" = 1 ] || fail "built before the old one was back"
install nothing || fail "not the next time"
[ "$(version "$app")" = newer ] || fail "not replaced"
half_way "killed after the exchange, and the new agent dies"
touch "$app/$agent.dead"
refused "常駐が動きませんでした" old no_agent
old_is_back
half_way "killed after the exchange, and the new one is gone"
rm -rf "${tmp:?}/apps/Gluon.app"
refused "途中で終わっていました" old nothing
old_is_back

begin "way back refused" old
open_old
touch "$built/$window.dead"
no_way_back() {
    to_open=4
    start() {
        mv "$work/tool" "$work/real"
        printf '#!/bin/sh\n[ "$1" != swap ] || exit 1\nexec "%s" "$@"\n' "$work/real" > "$work/tool"
        chmod +x "$work/tool"
        launch "$1"
    }
}
refused "前のGluonは $apps/.Gluon-install/app にあります" new no_way_back
[ "$(version "$apps/.Gluon-install/app")" = old ] || fail "the only good one is gone"
still_none() { no_way_back; no_build; }
refused "前のGluonは $apps/.Gluon-install/app にあります" new still_none
[ "$(version "$apps/.Gluon-install/app")" = old ] || fail "the only good one is gone the second time"
refused "前の版に戻しました" old no_window
old_is_back

# What is refused before anything is changed

begin "somebody else's app" old
echo "com.example.other ABCDE12345" > "$app/Contents/signer"
refused "Gluonではないようです" old nothing
[ ! -s "$tmp/calls" ] || fail "built for nothing"
begin "app without a signature" old
rm "$app/Contents/signer"
refused "Gluonではないようです" old nothing
begin "app of another team" old
echo "com.quantum-box.gluon-dev ZZZZZ99999" > "$app/Contents/signer"
refused "別のチーム" old nothing
begin "unsigned build of ours" old
echo "com.quantum-box.gluon-dev not set" > "$app/Contents/signer"
refused "別のチーム" old nothing
begin "link" none
make_app "$tmp/built/Elsewhere.app" old "$ours"
ln -s "$tmp/built/Elsewhere.app" "$app"
refused "リンクです" old nothing
begin "another app that came meanwhile" none
came() { build() { make_app "$target" other "com.example.other ABCDE12345"; echo "$tmp/built/Gluon.app"; }; }
refused "Gluonではないようです" other came
clean

begin "no permission for the folder" old
open_old
chmod 555 "$apps"
refused "書き込む権限がありません" old nothing
untouched
begin "no permission for the app" old
open_old
chmod 555 "$app"
refused "入れ替える権限がありません" old nothing
untouched

begin "no team" old
no_team() { unset DEVELOPMENT_TEAM; }
refused "チームID" old no_team
# The second one starts as early as it can: when the first one has just made its folder.
begin "two at once" old
second() {
    mkdir() {
        command mkdir "$@"
        unset -f mkdir
        if (exec 9<&-; install_to "$tmp/second" nothing); then echo "both went on" >> "$tmp/calls"; fi
    }
}
install second || fail failed
grep -q "別のinstall.sh" "$tmp/second" || fail "the second one: $(cat "$tmp/second")"
[ "$(cat "$tmp/calls")" = "build " ] || fail "the second one went on: $(cat "$tmp/calls")"
[ "$(version "$app")" = new ] || fail "not replaced"
clean

vault() { mkdir -p "$tmp/support/$1"; cp "../vectors/$2/vault" "$tmp/support/$1/vault.db"; }
begin "vault of the trial" old
open_old
vault place trial
refused "--leave-trial-vault" old nothing
untouched
[ ! -s "$tmp/calls" ] || fail "built for nothing"
install nothing --leave-trial-vault || fail "stopped although told to go on"
[ "$(version "$app")" = new ] || fail "not replaced"
grep -qx "build " "$tmp/calls" || fail "xcodebuild would get our own argument"
cmp "$tmp/support/place/vault.db" ../vectors/trial/vault || fail "the vault was touched"
begin "vault of the trial, already left" old
vault place trial
vault newer v1
install nothing || fail failed

# What fails on the way

begin "build fails" old
open_old
refused "作れませんでした" old no_build
untouched
begin "disk full" old
open_old
full() { copy() { mkdir -p "$2/Contents" && cp "$1/Contents/version" "$2/Contents/" && return 1; }; }
refused "コピーできませんでした" old full
untouched
begin "bad app" old
open_old
rm "$built/last"
refused "検査に通りませんでした" old nothing
untouched
[ ! -e "$built" ] || fail "a second Gluon stays"
begin "app changed after it was checked" old
open_old
spoiled() {
    eval "real_$(declare -f end_window)"
    end_window() { rm -f "$work/app/last"; real_end_window "$1"; }
}
refused "置いた版が検査に通りませんでした" old spoiled
old_is_back
! grep -q "new starts" "$tmp/log" || fail "it was started"
begin "signature that has run out" old
open_old
late() { runs_out() { echo 2020-01-01T00:00:00Z; }; }
refused "期限が切れています" old late
untouched
begin "signature that runs out soon" old
near() { runs_out() { date -u -v+10d +%Y-%m-%dT%H:%M:%SZ; }; }
install near || fail failed
grep -q "30日もありません" "$tmp/out" || fail "not told"

# Not knowing what runs is not the same as nothing running.
blind() { # which of the searches fails, counted from the end of the build
    eval "real_$(declare -f pids)"
    pids() { echo x >> "$tmp/searches"; [ "$(grep -c x "$tmp/searches")" != "$nth" ] && real_pids "$@"; }
}
for nth in 1 2; do
    begin "search for programs fails before anything is ended ($nth)" old
    : > "$tmp/searches"
    open_old
    refused "調べられませんでした" old blind
    untouched
done
begin "search for programs fails while the agent ends" old
open_old
no_search() {
    eval "real_$(declare -f end_agent)"
    end_agent() { if [ "$1" = "$target" ] && [ ! -e "$tmp/searched" ]; then : > "$tmp/searched"; (pids() { return 1; }; real_end_agent "$1"); else real_end_agent "$1"; fi; }
}
rm -f "$tmp/searched"
refused "常駐が終わりませんでした" old no_search
[ -e "$tmp/searched" ] || fail "nothing failed"

begin "window does not end" old
touch "$app/$window.stuck"
open_old
refused "画面が終わりませんでした" old brief
untouched
begin "agent does not end" old
touch "$app/$agent.stuck"
open_old
refused "常駐が終わりませんでした" old brief
logged "Gluon old starts" 2
clean

begin "exchange refused by macOS" old
open_old
no_exchange() {
    eval "real_$(declare -f end_window)"
    end_window() {
        mv "$work/tool" "$work/real"
        printf '#!/bin/sh\n[ "$1" != swap ] || exit 1\nexec "%s" "$@"\n' "$work/real" > "$work/tool"
        chmod +x "$work/tool"
        real_end_window "$1"
    }
}
refused "アプリ管理" old no_exchange
old_is_back

begin "new app cannot be opened" old
open_old
no_open() { start() { [ "$(version "$1")" = old ] && launch "$1"; }; }
refused "開けませんでした" old no_open
old_is_back
begin "new window dies" old
open_old
touch "$built/$window.dead"
refused "新しい版が動きませんでした" old no_window
old_is_back
begin "new agent dies" old
open_old
touch "$built/$agent.dead"
refused "新しい版の常駐が動きませんでした" old no_agent
old_is_back
# It holds the vault, so the old one must not come back beside it.
begin "new window dies and new agent does not end" old
open_old
touch "$built/$window.dead" "$built/$agent.stuck"
refused "まだ前の版に戻していません" new brief
[ "$(version "$apps/.Gluon-install/app")" = old ] || fail "the only good one is gone"
running "$agent" || fail "not stuck"
[ "$(grep -c "old starts" "$tmp/log")" = 2 ] || fail "the old one runs beside it"
kill_ours # as a restart of the Mac does
rm "$app/$agent.stuck"
refused "前の版に戻しました" old no_window
old_is_back
begin "first installation does not run, and its agent does not end" none
touch "$built/$window.dead" "$built/$agent.stuck"
refused "片づけていません" new brief
kill_ours
rm "$app/$window.dead" "$app/$agent.stuck" "$built/$window.dead" "$built/$agent.stuck"
make_app "$built" newer "$ours"
install nothing || fail "not the next time"
[ "$(version "$app")" = newer ] || fail "not replaced"
clean
begin "new app disappears" old
open_old
vanishes() { start() { if [ "$(version "$1")" = old ]; then launch "$1"; else rm -rf "${tmp:?}/apps/Gluon.app"; return 1; fi; }; }
refused "開けませんでした" old vanishes
old_is_back
begin "first installation does not run" none
touch "$built/$window.dead"
refused "新しい版が動きませんでした" none no_window
clean
interrupted() { start() { launch "$1"; [ "$(version "$1")" = old ] || sh -c "kill -$signal \$PPID" 9<&-; }; }
for signal in INT TERM HUP; do
    begin "stopped by $signal while the new one starts" old
    open_old
    refused "元に戻します" old interrupted
    old_is_back
done
# `install.sh | tee log`: Ctrl-C ends tee too. And a terminal window that was closed: nothing can be written any more.
# What this bash could not write, it would add to every later $( ).
mkfifo "$tmp/pipe"
signal=INT
tee_ends() { : < "$tmp/pipe" & exec > "$tmp/pipe" 2>&1; wait $!; }
terminal_goes() { exec > /dev/null 2>&1 1< /dev/null 2< /dev/null; }
silenced() {
    interrupted
    eval "real_$(declare -f start)"
    start() { [ "$(version "$1")" = old ] || { "$gone"; sh -c 'kill -HUP $$' || true; }; real_start "$1"; } # bash tells how a child ended
    eval "real_$(declare -f end_window)"
    end_window() { [ -z "$(:)" ] || { echo x > "$tmp/mixed"; sh -c 'kill -KILL $PPID' 9<&-; }; real_end_window "$1"; }
}
for gone in tee_ends terminal_goes; do
    begin "stopped when nobody reads any more ($gone)" old
    open_old
    if install silenced; then fail "went through"; fi
    [ "$(version "$app")" = old ] || fail "now there is: $(version "$app")"
    old_is_back
done

# What a normal run takes from its surroundings: nothing of the above. Without a team it ends at once.
name="surroundings"
if (
    export target=$app support=$tmp work=$tmp here=$tmp DEVELOPMENT_TEAM=short
    main() { echo picked up; }
    stop() { echo picked up; }
    sed() { echo picked up; }
    export -f main stop sed
    ./install.sh
) > "$tmp/out" 2>&1; then fail "went through"; fi
grep -q "10文字のチームID" "$tmp/out" || fail "another reason"
! grep -q "picked up" "$tmp/out" || fail "listens to its surroundings"
grep -qx 'target=/Applications/Gluon.app' install.sh || fail "another place"

# The date in a profile, which is a signed list. Signed here with a key made for it.
name="date in a profile"
mkdir -p "$tmp/profiles/one" "$tmp/profiles/two"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=test -keyout "$tmp/key" -out "$tmp/cert" 2> /dev/null
for p in "one 2027-12-01T01:02:03Z" "two 2027-11-01T01:02:03Z"; do
    printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>ExpirationDate</key><date>%s</date></dict></plist>' "${p#* }" |
        openssl smime -sign -nodetach -binary -outform der -signer "$tmp/cert" -inkey "$tmp/key" -out "$tmp/profiles/${p%% *}/embedded.provisionprofile" 2> /dev/null
done
day=$(source ./install.sh; runs_out "$tmp/profiles")
[ "$day" = 2027-11-01T01:02:03Z ] || fail "read as: $day"
[ "$(source ./install.sh; signer /bin/ls)" = "com.apple.ls not set" ] || fail "cannot read who signed"
echo "install-test: every way out left a whole app"
