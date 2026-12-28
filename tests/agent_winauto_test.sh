#!/usr/bin/env bash
# The window fix without a button: the agent's real code (win_auto, win_tick, win_fix, door_build), strict mode.
set -u; H=$(dirname "$0"); A="$(readlink -f "${1:-$H/../deng-agent.sh}")"
# same fake phone as agent_winfix_test.sh, for two clones
S=$(sed -n '3,/^ok(){/p' "$H/agent_winfix_test.sh"); S=${S//'A="${1:-$(dirname "$0")/../deng-agent.sh}"; '/}; eval "$S"
Q=com.moons.litese; echo "$T/app1.apk" > "$D/inj/$Q"; cp "$D/orig/$P.apk" "$D/orig/$Q.apk"; mkdir -p "$T/data/$Q/files/appData/LocalStorage"; cp "$st/appStorage.json" "$T/data/$Q/files/appData/LocalStorage/"
sed -i 's/\*pidof\*) echo 77/*pidof*) [ -f "$T\/run" ] \&\& echo 77 || exit 1/; s/echo "package:$P";;/printf "package:com.moons.litesd\\npackage:com.moons.litese\\n";;/' "$T/bin/su"
APPS=("$P" "$Q"); quiet_stop(){ echo "stop ${1##*.}" >> "$T/ev"; rm -f "$T/run"; }; rejoin_one(){ echo "open ${1##*.}" >> "$T/ev"; }; mon_on(){ echo true; }; is_clone(){ return 0; }; allowed(){ return 0; }; sleep(){ command sleep 0.05; }
who(){ jq -r .Username "$st/appStorage.json" 2>/dev/null || echo NONE; }; un(){ grep -c 'pm uninstall' "$T/su.log"; }; btn(){ win_bad "$P" && echo show || echo hide; }
ev(){ tr '\n' ' ' < "$T/ev"; : > "$T/ev"; }; ls_(){ ls "$1" 2>/dev/null | tr '\n' ' '; }; : > "$T/su.log"; : > "$T/ev"; exec 2>"$T/err"
stt(){ jq -nc --arg p "$P" --arg s "$1" '{list:[{pkg:$p,state:$s}]}'; }
win_tick "$(stt ingame)"; : > "$T/run"; ok "playing clones: marked, nothing closed or installed" "$(ls_ "$WINB")|$(ev)|$(grep -c 'pm install' "$T/su.log")" "$P $Q ||0"
: > "$T/refuse"; win_auto "$P"; win_auto "$P"; ok "refused twice" "$(cut -d' ' -f1 "$WINS/no.$P") $(un) $(who)" "2 0 Bob_1"; ev >/dev/null
win_auto "$P"; ok "then left alone" "$(ev)" ""; rm -f "$T/refuse" "$WINS/no.$P"
: > "$T/run"; mkdir -p "$WINR"; : > "$WINR/$P"; win_tick "$(stt dead)"; wait
ok "handed over by the monitor: closed, saved, opened" "$(ev)" "stop litesd bank open litesd "; ok "no uninstall, signed in, fixed" "$(un) $(who) $(btn)" "0 Bob_1 hide"
win_tick "$(stt joining)"; win_auto "$Q"; ok "second clone waits for the first" "$(ls_ "$WINB")|$(ev)" "|"
win_tick "$(stt ingame)"; ok "an old in-game sign does not count" "$([ -f "$WINS/proven" ] && echo yes || echo no)" no
printf '%s %s\n' "$P" $(( $(date +%s) - 100 )) > "$WINS/pending"; win_tick "$(stt ingame)"; ok "played: the next may follow" "$([ -f "$WINS/proven" ] && echo yes) $(ls_ "$WINB")" "yes $Q "
mkdir -p "$OFFD"; : > "$OFFD/$Q"; echo "$T/app1.apk" > "$T/cur"; : > "$WINR/$Q"; win_tick "$(stt ingame)"; wait; ok "stopped meanwhile: fixed but stays closed" "$(ev)" "bank "
echo "$T/app1.apk" > "$T/cur"; echo "$T/app1.apk" > "$D/inj/$Q"; rm -f "$D/inj/$Q.rev" "$D/inj/$Q.win" "$WINS/pending"; ( win_auto "$Q" ) & win_auto "$Q"; wait; ok "two at the same moment: installed once" "$(ev)|$(ls_ "$WINS")" "bank |pending proven rev "
ok "no strict-mode errors" "$(grep -c 'unbound\|integer expression\|syntax' "$T/err")" 0; [ $F = 0 ] || cat "$T/err" >&1 | tail -8
exit $F
