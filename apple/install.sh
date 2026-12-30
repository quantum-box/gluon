#!/bin/bash -p
# Builds the signed app and puts it in the place of the installed one, or installs it for the first time.
#
#   DEVELOPMENT_TEAM=<team ID> apple/install.sh [--leave-trial-vault] [arguments for xcodebuild]
#
# The new app is copied and checked beside the old one, and the two change places in one step. Until the new
# one has been seen running, every way out of here puts the old one back. If this script is killed, its next run
# does that, because the old app stays in our folder with a note about it. The vault, its note in the keychain
# and the login item belong to the agent and to macOS: nothing here touches them.
#
# This script takes nothing but the team from the environment. install-test.sh loads this file instead of running it,
# and only then can it replace the functions under "What touches the Mac".
set -euo pipefail

base=com.quantum-box.gluon-dev
target=/Applications/Gluon.app
support="$HOME/Library/Application Support/$base.agent"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
window=Contents/MacOS/Gluon
agent=Contents/Helpers/GluonAgent.app/Contents/MacOS/GluonAgent
unknown="動いているプログラムを調べられませんでした。今のGluonは変えていません。もう一度実行してください"
# In half seconds. The agent finishes what it is saving before it ends, and a new permission needs the owner.
to_quit=60 to_lock=240 to_open=240 to_answer=1200 to_settle=10

team='' work='' old='' new='' made='' first=no stopping=no was_running=no had_agent=no finished=no

# Not the shell's own echo: when the terminal or a `| tee` is gone, this bash keeps the text and adds it to the
# result of every later $( ).
say() { /bin/echo "$*" || true; }
warn() { /bin/echo "install: $*" >&2 || true; }
stop() { warn "$*"; exit 1; }

# MARK: What touches the Mac

build() { (cd "$here" && PATH=$user_path ./build.sh "$@" 9<&-) | tee /dev/stderr | tail -1; }
check() { "$here/check.sh" "$1" "$team"; }
copy() { cp -Rpc "$1" "$2"; } # shares the space with the first one where the disk can do that
start() { open "$1" 9<&-; }
quit() { "$work/tool" quit "$1"; }
# "<identifier> <team>". Only read, not verified: it is about not replacing somebody else's app, and one of ours
# that has run out must still be replaceable.
signer() {
    local s
    s=$(codesign -d --verbose=2 "$1" 2>&1) || return 0
    echo "$(sed -n 's/^Identifier=//p' <<< "$s") $(sed -n 's/^TeamIdentifier=//p' <<< "$s")"
}
# When the earliest of its profiles runs out. (`security cms` would look into the owner's keychain.)
runs_out() {
    find "$1" -name embedded.provisionprofile -exec sh -c '
        openssl smime -verify -noverify -inform der -in "$1" 2>/dev/null | plutil -extract ExpirationDate raw -o - -' - {} \; | sort | head -1
}

# MARK: Looking, before anything is changed

look_at_target() {
    first=no
    if [ -L "$target" ]; then stop "$target はリンクです。何も変えていません。リンクを外してから、もう一度実行してください"; fi
    if [ ! -e "$target" ]; then first=yes; return; fi
    local who
    who=$(signer "$target")
    case $who in
        "$base $team") ;;
        "$base "*) stop "$target は、別のチームで署名したか、署名していないGluonです。入れ替えると、今の保管庫を開けなくなります。何も変えていません。自分で確かめて、要らなければゴミ箱に入れてから、もう一度実行してください" ;;
        *) stop "$target は、Gluonではないようです。何も変えていません。別の場所に移してから、もう一度実行してください" ;;
    esac
    [ -w "$target" ] || stop "$target を入れ替える権限がありません。何も変えていません。Finderでゴミ箱に入れてから、もう一度実行してください"
}

# Only the version number in the file is read. Which vault is in use is known to the agent alone, so if any is
# from a later version, nothing is said.
look_at_vault() {
    local file version trial=no
    [ -d "$support" ] || return 0
    while IFS= read -r file; do
        version=$(od -An -tu1 -j60 -N4 "$file" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//') || continue
        case $version in
            "0 0 0 1" | "0 0 0 2") trial=yes ;;
            "0 0 0 0" | "") ;;
            *) return 0 ;;
        esac
    done < <(find "$support" -name vault.db -type f 2>/dev/null)
    [ "$trial" = yes ] || return 0
    [ "$1" = yes ] || stop "今の保管庫は、試作版の形（版0）です。新しい版では開けません。ファイルは消さずに残します。要るものがないことを今のGluonで確かめてから、--leave-trial-vault を付けて、もう一度実行してください。何も変えていません"
    say "試作版の保管庫は、消さずに残します。新しい版では、空の保管庫で始めます。"
}

# A folder on the same disk as the app.
make_work() {
    local folder place
    place=$(dirname "$target")
    [ -w "$place" ] || stop "$place に書き込む権限がありません。何も変えていません。管理者のユーザーで実行してください（sudoは使いません）"
    # Keeps a second install.sh out. macOS lets go of it when this script ends, however it ends. What may run longer
    # than this script is started without it: 9<&- at the command itself, because at a function bash keeps a copy open.
    exec 9< "$place"
    /usr/bin/perl -T -e 'open(F, "<&=9") && flock(F, 6) || exit 1' || stop "別のinstall.shが動いています。終わるのを待ってください"
    folder=$place/.Gluon-install
    if [ -e "$folder" ] || [ -L "$folder" ]; then # of a run that was killed
        [ -d "$folder" ] && [ ! -L "$folder" ] && [ -O "$folder" ] || stop "$folder を作れません。何も変えていません。それが何か確かめて、別の場所に移してください"
        work=$folder
        read -r old had_agent 2> /dev/null < "$work/old" || old=''
        if replaced; then finish_last_run; fi
        old='' had_agent=no
        rm -rf "${folder:?}"
    fi
    mkdir "$folder" || stop "$folder を作れません。何も変えていません。ディスクの空きを確かめてください"
    work=$folder
    make_tool
}
make_tool() { cc -fobjc-arc -Wall -Werror -framework AppKit -o "$work/tool" "$here/install-tool.m" || stop "準備ができませんでした。Xcodeとディスクの空きを確かめてください"; }
# The last run was killed after the exchange, or could not go back. So the app in our folder may be the only one that
# works, and nobody has seen the one in its place run.
finish_last_run() {
    say "前回の入れ替えが、途中で終わっていました。今ある版が動くか確かめます。動かなければ前の版に戻して終わるので、もう一度実行してください。"
    first=no stopping=yes was_running=yes
    make_tool
    [ -e "$target" ] || stop "$target がありません"
    end_rest "$work/app" || stop "前の版が終わりませんでした"
    prove
    rm -f "$work/old" || stop "$work/old を消せませんでした"
    stopping=no was_running=no
}

# MARK: Ending and starting

pids() { "$work/tool" running "$@"; }
# app, program, half seconds
gone() {
    local i left
    for ((i = 0; i < $3; i++)); do
        left=$(pids "$1" "$2") || return 1 # not knowing is not "none"
        [ -n "$left" ] || return 0
        sleep 0.5
    done
    return 1
}
end_window() {
    local p
    for p in $(pids "$1" "$window"); do quit "$p" || true; done
    gone "$1" "$window" "$to_quit"
}
# As launchd ends it: it locks the vault, waits until that is done, and is not started again.
end_agent() {
    local p
    for p in $(pids "$1" "$agent"); do kill -TERM "$p" 2>/dev/null || true; done
    gone "$1" "$agent" "$to_lock"
}
# What another program started again meanwhile, and the extension, which holds nothing.
end_rest() {
    local p
    for p in $(pids "$1"); do kill -TERM "$p" 2>/dev/null || true; done
    end_agent "$1" && gone "$1" "$window" "$to_quit"
}
# app, program, half seconds: seen running, and still there after a while.
runs() {
    local i seen=0
    for ((i = 0; i < $3; i++)); do
        if [ -n "$(pids "$1" "$2")" ]; then seen=$((seen + 1)); else seen=0; fi
        [ "$seen" -lt "$to_settle" ] || return 0
        if [ "$2" = "$agent" ]; then
            [ -n "$(pids "$1" "$window")" ] || return 1
            [ "$i" != 60 ] || say "Gluonの常駐を待っています。Gluonの画面に案内が出ていたら、そのとおりに進めてください。前の版に戻すには、Ctrl-Cを押します。"
        fi
        sleep 0.5
    done
    return 1
}
number() { stat -f %i "$1" 2>/dev/null; } # of the folder itself, wherever it is moved
# Asked of the disk, because a signal may come just after the exchange. As long as the old app is in our folder,
# that folder must not be removed.
replaced() {
    if [ -n "$old" ]; then [ "$(number "$work/app")" = "$old" ]
    else [ -n "$new" ] && [ "$(number "$target")" = "$new" ]; fi
}
# That the new app is good and runs, or nothing goes on.
prove() {
    # Once more: until now it lay where any program of this user could change it.
    check "$target" || stop "置いた版が検査に通りませんでした"
    start "$target" || stop "新しい版を開けませんでした"
    runs "$target" "$window" "$to_open" || stop "新しい版が動きませんでした"
    # Only the window can say whether a permission is missing, so a missing agent counts only if there was one.
    [ "$had_agent" = no ] || runs "$target" "$agent" "$to_answer" || stop "新しい版の常駐が動きませんでした"
}

# On every way out, also after Ctrl-C.
leave() {
    local code=$?
    trap '' INT TERM HUP
    set +e
    if [ "$finished" = no ] && replaced; then
        say "うまくいかなかったので、元に戻します。"
        end_window "$target"
        # An agent that goes on still holds the vault, so the old version could not open it. Our folder and the note
        # stay, and the next run goes on from here.
        if ! end_rest "$target"; then
            [ "$first" = yes ] || stop "新しい版の常駐が終わらないので、まだ前の版に戻していません。前のGluonは $work/app に残してあります。Macを再起動してから、もう一度このコマンドを実行してください。動かなければ、前の版に戻します"
            stop "新しい版の常駐が終わらないので、$target を片づけていません。Macを再起動してから、もう一度このコマンドを実行してください"
        fi
        if [ "$first" = yes ]; then "$work/tool" place "$target" "$work/app"
        elif [ -e "$target" ]; then "$work/tool" swap "$work/app" "$target"
        else "$work/tool" place "$work/app" "$target"; fi
        if replaced; then
            # Our folder stays. The next run finds the note in it and tries again.
            [ "$first" = yes ] || stop "元に戻せませんでした。前のGluonは $work/app にあります。$target をゴミ箱に入れて、前のものを $target に移してください"
            warn "新しい版を片づけられませんでした。$target をゴミ箱に入れてください"
        else
            end_rest "$work/app" || warn "新しい版の常駐が、まだ動いています。保管庫を開けなければ、Macを再起動してください"
            [ "$first" = yes ] || say "前の版に戻しました。"
        fi
    fi
    if [ "$finished" = no ] && [ "$stopping" = yes ] && [ "$was_running" = yes ]; then
        start "$target" || warn "前の版を開けませんでした。Finderから開いてください"
    fi
    # The note first: half an app must never be taken for the old one.
    if [ -n "$work" ]; then rm -f "$work/old" && rm -rf "${work:?}" || warn "$work を消せませんでした。Finderで消してください"; fi
    # Or macOS would know two Gluons, and two extensions of one name.
    if [ -n "$made" ]; then rm -rf "${made:?}" || warn "$made を消せませんでした。Finderで消してください"; fi
    exit "$code"
}

main() {
    local leave_trial=no given=() a built left day soon now
    for a in "$@"; do
        case $a in
            --leave-trial-vault) leave_trial=yes ;;
            *) given+=("$a") ;;
        esac
    done
    user_path=$PATH # only the build needs programs from elsewhere
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export EDITION=dev # the other one comes from release.sh, as a file that any Mac can open
    [ "$(id -u)" != 0 ] || stop "sudoを付けずに実行してください"
    team=${DEVELOPMENT_TEAM:-}
    [[ $team =~ ^[A-Z0-9]{10}$ ]] || stop "DEVELOPMENT_TEAMに、10文字のチームIDを入れてください"
    look_at_target
    look_at_vault "$leave_trial"
    trap leave EXIT
    trap : PIPE # `| tee` gets the same Ctrl-C and ends. What is started from here is not affected.
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    make_work

    say "新しい版を作っています。何分かかかります。できたら、Gluonをロックして終了し、入れ替えます。画面に入力中のものがあれば、今のうちに保存してください。"
    built=$(build ${given[@]+"${given[@]}"}) || stop "新しい版を作れませんでした。今のGluonは変えていません"
    built=$(cd "$here" && cd "$(dirname "$built")" 2>/dev/null && pwd)/Gluon.app && [ -d "$built" ] || stop "できたはずの新しい版が見つかりません。今のGluonは変えていません"
    made=$built
    copy "$built" "$work/app" || stop "新しい版をコピーできませんでした。今のGluonは変えていません。ディスクの空きを確かめてください"
    check "$work/app" || stop "新しい版が検査に通りませんでした。今のGluonは変えていません"
    sync # so that a power cut after the exchange finds the whole new app

    day=$(runs_out "$work/app") || day=
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ) soon=$(date -u -v+30d +%Y-%m-%dT%H:%M:%SZ)
    if [ -n "$day" ] && ! [[ $day > $now ]]; then stop "新しい版の署名は、もう期限が切れています。今のGluonは変えていません。最後に -allowProvisioningUpdates build を付けて、もう一度実行してください（Appleに接続します）"; fi

    look_at_target # minutes have passed
    new=$(number "$work/app")
    if [ "$first" = no ]; then
        old=$(number "$target")
        left=$(pids "$target" "$window") && left+=$(pids "$target" "$agent") || stop "$unknown"
        [ -z "$left" ] || was_running=yes
        stopping=yes
        end_window "$target" || stop "Gluonの画面が終わりませんでした。開いている小さな画面を閉じてから、もう一度実行してください"
        left=$(pids "$target" "$agent") || stop "$unknown"
        [ -z "$left" ] || had_agent=yes
        end_agent "$target" || stop "Gluonの常駐が終わりませんでした。保存や鍵の入れ替えの途中かもしれません。少し待ってから、もう一度実行してください"
        # The note for finish_last_run. On the disk before the exchange, also if the power is cut.
        /bin/echo "$old $had_agent" > "$work/old" && sync || stop "$work に書けませんでした。ディスクの空きを確かめてください"
        "$work/tool" swap "$work/app" "$target" || stop "入れ替えられませんでした。Macの設定の「プライバシーとセキュリティ」→「アプリ管理」で、このターミナルを許可してから、もう一度実行してください"
        end_rest "$work/app" || stop "前の版が終わりませんでした"
    else
        "$work/tool" place "$work/app" "$target" || stop "$target に置けませんでした"
    fi
    prove
    finished=yes

    if [ "$first" = yes ]; then say "Gluonを入れました。画面の案内に進んでください。"; else say "Gluonを入れ替えました。保管庫はロックしてあります。画面で開いてください。"; fi
    if [ -z "$day" ]; then say "署名の期限は読めませんでした。"; else
        say "この版は、$(date -j -u -f %Y-%m-%dT%H:%M:%SZ "$day" +%s | xargs -I{} date -r {} '+%Y/%m/%d %H:%M')まで使えます。その前に、もう一度このスクリプトで入れ直してください。"
        [[ $day > $soon ]] || say "期限まで30日もありません。Xcodeが、前のプロファイルを使い回したようです。最後に -allowProvisioningUpdates build を付けて、もう一度実行してください（Appleに接続します）。"
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
