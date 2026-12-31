#!/usr/bin/env bash
# v1.9.7: the sign-in answer is really remembered (no subshell), the wait ends when a marker folder changes, and a staged
# build is fetched from the branch the website names (and from nowhere else).
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin $T/data/com.a.one/files/appData/LocalStorage
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
ROOTS=$T/roots; : > $ROOTS
su(){ shift; echo x >> $ROOTS; c=${1//\/data\/data/$T/data}; bash -c "$c" 2>/dev/null; }
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type signed_now >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [$2] want [$3]"; F=$((F+1)); fi; }
roots(){ wc -l < $ROOTS | tr -d ' '; }
# --- sign-in answer
echo '{"Username":"user_one"}' > $T/data/com.a.one/files/appData/LocalStorage/appStorage.json
: > $ROOTS; signed_now com.a.one 20; ok 'signed in is seen' "$SIGNED_R" true; ok 'one question to the phone' "$(roots)" 1
signed_now com.a.one 20; signed_now com.a.one 20; ok 'asked again within 20 s: remembered, no new question' "$SIGNED_R $(roots)" 'true 1'
echo '{"CredentialValue":"x"}' > $T/data/com.a.one/files/appData/LocalStorage/appStorage.json
signed_now com.a.one 20; ok 'still the remembered answer inside the 20 s' "$SIGNED_R" true
SIGNED_T[com.a.one]=$(( $(date +%s) - 21 )); signed_now com.a.one 20; ok 'after 20 s it is asked again: signed out is seen' "$SIGNED_R $(roots)" 'false 2'
SIGNED_T[com.a.one]=0; ok 'clone_signed still prints the answer' "$(clone_signed com.a.one)" false
ok 'the account name was kept for a later sign-in' "$(cat $BASE/.acct/com.a.one 2>/dev/null)" user_one
# --- wake
mkdir -p "$STEPD" "$OFFD" "$RJD" "${C616_CFG%/*}/opened" "${C616_CFG%/*}/cc" "${C616_CFG%/*}/hold"; sleep 1.1; : > $T/mark
wake_now $T/mark; ok 'nothing changed: the wait goes on' $? 1
sleep 1.1; : > "$RJD/com.a.one"; wake_now $T/mark; ok 'a rejoin marker appears: wake' $? 0
: > $T/mark; sleep 1.1; wake_now $T/mark; ok 'after the next round starts: quiet again' $? 1
rm -f "$RJD/com.a.one"; wake_now $T/mark; ok 'the marker is removed (clone is back): wake' $? 0
sleep 1.1; : > $T/mark; sleep 1.1; : > "$STEPD/com.a.one"; wake_now $T/mark; ok 'a step of opening a clone: wake' $? 0
# --- v1.9.9: the wait is short only while a clone is on its way
POLL=5
for st in opening joining rejoining prep cookie clearing; do wait_max '{"list":[{"pkg":"a","state":"ingame"},{"pkg":"b","state":"'$st'"}]}'; ok "a clone that is $st: next report after 1.5 s" "$W_MAX" 6; done
for st in ingame standby idle queue dc captcha facelock banned signout fail; do wait_max '{"list":[{"pkg":"a","state":"'$st'"}]}'; ok "only $st: the full wait" "$W_MAX" 20; done
wait_max ''; ok 'an empty report: the full wait' "$W_MAX" 20
wait_max '{"list":[{"pkg":"joining.app","name":"opening","user":"prep","state":"ingame"}]}'; ok 'a clone or user merely named like a state does not count' "$W_MAX" 20
# --- staged builds: the branch
URLS=$T/urls; : > $URLS
curl(){ local a o=''; for a in "$@"; do case "$a" in http*) echo "$a" | sed 's/?t=[0-9]*//' >> $URLS;; esac; done; while [ $# -gt 0 ]; do [ "$1" = -o ] && o=$2; shift; done; [ -n "$o" ] && printf 'AGENT_VERSION="2099.01.01-1"\n' > "$o"; return 0; }
UPW_R=stage; fetch_newer "$SELF_URL" deng-agent.sh $T/out 's/^AGENT_VERSION="\([0-9.]*-[0-9]*\)"$/\1/p' "2027.01.01-1"
ok 'a staged build is fetched from the stage branch' "$(head -1 $URLS)" 'https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/stage/deng-agent.sh'
: > $URLS; curl(){ local a; for a in "$@"; do case "$a" in http*) echo "$a" | sed 's/?t=[0-9]*//' >> $URLS;; esac; done; return 1; }; sleep(){ :; }
fetch_newer "$SELF_URL" deng-agent.sh $T/out 's/x/x/p' "1"; ok 'stage: GitHub raw and GitHub API at that branch, never the website copy' "$(sort -u $URLS | tr '\n' ' ')" 'https://api.github.com/repos/dengjiangbin/deng-rejoin/contents/deng-agent.sh?ref=stage https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/stage/deng-agent.sh '
: > $URLS; UPW_R=''; fetch_newer "$SELF_URL" deng-agent.sh $T/out 's/x/x/p' "1"; ok 'no branch named: main, with the website copy as before' "$(sort -u $URLS | tr '\n' ' ')" 'https://api.github.com/repos/dengjiangbin/deng-rejoin/contents/deng-agent.sh?ref=main https://dengrejoin.com/dl/deng-agent.sh https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/main/deng-agent.sh '
grep -q 'wr=$(jq -r .\.ref // empty. <<<"$pl"); \[\[ "$wr" =~ ^\[A-Za-z0-9._-\]{1,40}$ \]\] || wr=main' "$A"; ok 'a branch name is letters, digits, . _ - only; anything else means main' $? 0
for bad in '../x' 'a b' 'st;age' ''; do [[ "$bad" =~ ^[A-Za-z0-9._-]{1,40}$ ]] && r=$bad || r=main; [ "$r" = main ] || { F=$((F+1)); echo "FAIL bad ref kept: $bad"; }; done
echo "$P passed, $F failed"; exit $F
