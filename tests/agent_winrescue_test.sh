#!/usr/bin/env bash
# A clone that cannot open after its window fix gets the build from before the fix back (v1.8.0; straight back since v1.8.1).
# The owner's litesc crashed at Roblox's first screen for five hours on v1.7.9.   usage: agent_winrescue_test.sh [agent file]
set -u; A=${1:-"$(dirname "$0")/../deng-agent.sh"}; T=$(mktemp -d); trap 'rm -r "$T"' EXIT
ok=0 bad=0; t(){ if [ "$2" = "$3" ]; then ok=$((ok+1)); echo "ok   $1"; else bad=$((bad+1)); echo "FAIL $1: got [$2], wanted [$3]"; fi; }
fn(){ sed -n "/^$1(){/,/}\( *#.*\)\?\$/p" "$A"; }
BASE=$T; C616_CFG=$T/cfg/x; OFFD=$T/off; mkdir -p "$T/cfg" "$OFFD" "$T/door/inj"; eval "$(grep -E '^WINS=' "$A")"; mkdir -p "$WINS"; INJECTOR_REV=3; echo "$INJECTOR_REV" > "$WINS/rev"; win_bad(){ return 0; }
APPS=(com.a com.b); P=com.a; NOW=$(date +%s)
dlog(){ echo "$*" >> "$T/log"; }; mon_on(){ echo true; }; allowed(){ return 0; }
for f in win_due win_crashes win_reopen win_rescue win_tick; do eval "$(fn $f)"; done
android_sdk(){ echo 29; }; eval "$(grep -E '^(win_keep|inj_rev)\(\)' "$A")"
ST(){ printf '{"list":[{"pkg":"com.a","state":"%s"},{"pkg":"com.b","state":"ingame"}]}' "$1"; }
# --- how many crashes since a moment
L(){ printf '%s 100 100 E AndroidRuntime: FATAL EXCEPTION: main\n%s 100 100 E AndroidRuntime: Process: %s, PID: 100\n' "$(date -d "@$1" '+%m-%d %H:%M:%S.000')" "$(date -d "@$1" '+%m-%d %H:%M:%S.000')" "$2"; }
root(){ L $((NOW-900)) com.a; L $((NOW-100)) com.a; L $((NOW-90)) com.b; L $((NOW-50)) com.a; L $((NOW-10)) com.a; }
t 'crashes of this clone since the fix' "$(win_crashes com.a $((NOW-300)))" 3
t 'all of its crashes' "$(win_crashes com.a 0)" 4; t 'another clone is not counted' "$(win_crashes com.b $((NOW-300)))" 1
root(){ return 1; }; t 'crash list unreadable' "$(win_crashes com.a 0)" 0
# --- what the heartbeat decides (the rescue itself is replaced by a note of what was asked)
win_bad(){ return 0; }; CR=0; win_crashes(){ echo "$CR"; }; win_auto(){ :; }
real=$(declare -f win_rescue); win_rescue(){ echo back >> "$T/asked"; }
tick(){ rm -f "$T/asked"; win_tick "$(ST "$1")"; wait; cat "$T/asked" 2>/dev/null | tr '\n' ' '; }
echo "$P $((NOW-300))" > "$WINS/pending"
CR=0; t 'opening, no crash yet: left alone' "$(tick opening)" ''
CR=2; t 'two crashes are not enough' "$(tick opening)" ''
CR=5; t 'it keeps crashing: the old build back, no step in between' "$(tick opening)" 'back '
: > "$OFFD/$P"; t 'stopped by hand: not touched' "$(tick opening)" ''; rm "$OFFD/$P"
mkdir "$WINS/lk"; echo $$ > "$WINS/lk/pid"; t 'a rescue is already running' "$(tick opening)" ''
echo 999999 > "$WINS/lk/pid"; t 'a rescue that died does not block the next' "$(tick opening)" 'back '
CR=0; echo "$P $((NOW-2000))" > "$WINS/pending"; t 'no crash seen but half an hour at opening: rescued' "$(tick opening)" 'back '
t 'half an hour in a queue is not that' "$(tick queue)" ''
echo "$P $((NOW-60))" > "$WINS/pending"; CR=9; t 'just fixed: given time to open' "$(tick opening)" ''
echo "$P $((NOW-300))" > "$WINS/pending"; echo 1 > "$WINS/try.$P"; t 'plays again: nothing asked' "$(tick ingame)" ''
t 'and it is proven, the notes are gone' "$([ -f "$WINS/proven" ] && [ ! -e "$WINS/pending" ] && [ ! -e "$WINS/try.$P" ] && echo y)" y
# --- the rescue itself
eval "$real"; rm -f "$WINS/proven"; echo "$P $((NOW-300))" > "$WINS/pending"; echo /data/app/new.apk > "$T/door/inj/$P"
busy_mark(){ :; }; quiet_stop(){ echo stop >> "$T/did"; }; want_url(){ echo ''; }; open_one(){ echo "open $1" >> "$T/did"; }; rejoin_one(){ :; }
root(){ echo "root $*" >> "$T/did"; return 0; }; door_inject(){ echo "inject $1 $2 upd=${WIN_UPD:-} back=${WIN_BACK:-}" >> "$T/did"; }
win_rescue $P; t 'old build: rebuilt in place, the build known to play' "$(grep inject "$T/did")" "inject $P 1 upd=1 back=1"
t 'old build: caches are not touched, clone opened again' "$(grep -c 'code_cache' "$T/did") $(grep -c "open $P" "$T/did")" '0 1'
t 'old build: this phone is not fixed by itself again' "$([ -f "$WINS/failed" ] && [ ! -e "$WINS/pending" ] && [ ! -e "$WINS/try.$P" ] && [ ! -d "$WINS/lk" ] && echo y)" y
t 'old build: this clone is marked as refused' "$(cat "$WINS/no.$P")" '2 /data/app/new.apk'
win_due com.b; t 'no other clone is due any more' $? 1
# --- an agent with a newer fix: one new try, and proof is asked again
t 'this fix is the one the phone knows' "$(cat "$WINS/rev")" "$INJECTOR_REV"
: > "$WINS/proven"; echo 2 > "$WINS/rev"; win_due $P; t 'newer injector: the clone that gave up is due again' $? 0
t 'newer fix: old conclusions are gone' "$(ls "$WINS" | tr '\n' ' ')" 'rev '
rm "$WINS/rev"; : > "$WINS/failed"; win_due $P; t 'a phone that gave up before fixes had a number: due again' $? 0
echo 2 > "$WINS/rev"; : > "$WINS/failed"; echo "$P $NOW" > "$WINS/pending"; win_due com.b; t 'not while a fixed clone is still being watched' "$? $([ -f "$WINS/failed" ] && echo kept)" '1 kept'
rm -f "$WINS/pending" "$WINS/failed"; echo "$INJECTOR_REV" > "$WINS/rev"
t 'the rebuild mode does not leak out' "${WIN_BACK:-none}" none
( set -u; win_tick "$(ST opening)"; win_tick '{}' ) 2> "$T/e"; t 'no strict-mode errors' "$(grep -c 'unbound' "$T/e")" 0
echo "$ok passed, $bad failed"; [ "$bad" = 0 ]
