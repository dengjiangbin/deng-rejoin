#!/usr/bin/env bash
# Audit of Dec 28: each check fails on v1.7.5 and passes on v1.7.6.  usage: agent_audit_test.sh [agent file]
set -u; A=${1:-"$(dirname "$0")/../deng-agent.sh"}; T=$(mktemp -d); trap 'rm -r "$T"' EXIT
ok=0 bad=0; t(){ if [ "$2" = "$3" ]; then ok=$((ok+1)); echo "ok $1"; else bad=$((bad+1)); echo "FAIL $1: got [$2], wanted [$3]"; fi; }
fn(){ sed -n "/^$1(){/,/}\( *#.*\)\?\$/p" "$A"; }
one(){ grep -E "^$1\(\)\{" "$A"; }
BASE=$T; AGENT_VERSION=x; SFAIL_MAX=3; mkdir -p "$T/.sfail"
# telling the server about a stuck clone must not replace the heartbeat's own answer
eval "$(one sfail_n)"; eval "$(one sfail_out)"; eval "$(sed -n '/^sfail_tell(){/,/return 0; }$/p' "$A")"
api(){ HTTP=$ANS; RESP='{}'; }
HTTP=401 RESP=beat ANS=200; echo '3 x 0' > "$T/.sfail/com.a"; sfail_tell
t 'heartbeat answer kept' "$HTTP $RESP" '401 beat'; t 'marked as told' "$(cat "$T/.sfail/com.a")" '3 x 1'
ANS=500; echo '3 x 0' > "$T/.sfail/com.a"; sfail_tell; t 'server busy: asked again later' "$(cat "$T/.sfail/com.a")" '3 x 0'
# Android version: read once, and a failed read is not remembered
eval "$(sed -n '/^android_sdk(){/,/next time$/p' "$A")"
ANDROID_SDK=''; getprop(){ return 1; }; root(){ return 1; }; android_sdk > "$T/o"; t 'unknown is 0' "$(cat "$T/o")" 0
getprop(){ echo 29; }; android_sdk > "$T/o"; t 'asked again after a failure' "$(cat "$T/o")" 29
getprop(){ echo 99; }; t 'then remembered' "$(android_sdk)" 29
# files that vanish or are empty between the look and the read
: > "$T/.wbusy"; eval "$(sed -n '/^worker_guard(){/,/^}/p;' "$A" | head -5) :; }" 2>/dev/null
( worker_guard ) 2> "$T/e"; t 'empty busy file' "$(grep -c unbound "$T/e")" 0
# boot time in the heartbeat (v1.7.9; v1.8.0 adds when Android itself started, so a container phone's restart shows too)
eval "$(fn boot_at)"; BT=$(sed -n 's/^btime //p' /proc/stat)
root(){ echo '4242 (system server) S 1 4242 4242 0 -1 4194560 100 0 0 0 5 6 0 0 20 0 30 0 123456 99 88 77'; }
t 'boot time = kernel boot + Android start' "$(boot_at)" "$((BT + 1234))"
root(){ echo '4242 (system_server) S 1 4242 4242 0 -1 4194560 100 0 0 0 5 6 0 0 20 0 30 0 987654 99 88 77'; }
t 'Android restarted: the reading moves' "$(boot_at)" "$((BT + 9876))"
root(){ return 1; }; ( printf '[%s]' "$(boot_at)" ) > "$T/o" 2> "$T/e"; t 'Android start unreadable: nothing is sent' "$(cat "$T/o")" '[]'; t 'without a strict-mode error' "$(grep -c unbound "$T/e")" 0
( sed(){ return 1; }; printf '[%s]' "$(boot_at)" ) > "$T/o" 2>> "$T/e"; t 'kernel boot unreadable: nothing is sent' "$(cat "$T/o")" '[]'
echo "$ok passed, $bad failed"; [ "$bad" = 0 ]
