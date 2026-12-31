#!/usr/bin/env bash
# Agent v1.9.1: the inventory upload runs in its own loop beside the main round (inv_worker), packed with gzip and with a
# plain fallback. Real functions from deng-agent.sh, a fake phone (files, su) and a fake website (curl).
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin $T/ext/com.a.one/files/gloop/external/Workspace
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
su(){ shift; bash -c "$1" 2>/dev/null; }
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type inv_worker >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [$2] want [$3]"; F=$((F+1)); fi; }
# the fake website: every call is written down; what it answers is set per test
CALLS=$T/calls; : > $CALLS; echo 200 > $T/gz_code; echo 200 > $T/plain_code
curl(){ local gz=0 file='' a path=''; for a in "$@"; do case "$a" in 'Content-Encoding: gzip') gz=1;; @*) file=${a#@};; http*) path=${a#http://site};; esac; done
  if [ $gz = 1 ]; then gzip -dc "$file" > $T/last_body 2>/dev/null && echo "gz $path" >> $CALLS || echo "gz-broken $path" >> $CALLS; cat $T/gz_code
  else cp "$file" $T/last_body; echo "plain $path" >> $CALLS; cat $T/plain_code; fi; }
n_calls(){ grep -c "${1:-.}" $CALLS; }
SERVER=http://site; DEVICE_TOKEN=tok; EXT_ROOT=$T/ext; SD_DIR=''; ARX_N=0; ARX_DIR=''; APPS=(com.a.one); declare -A EXE=([com.a.one]=delta)
exec_map(){ :; }; load_apps(){ APPS=(com.a.one); }; load_conf(){ :; }
W=$EXT_ROOT/com.a.one/files/gloop/external/Workspace; INV=$W/deng_inv_user1.json
printf '{"v":1,"game":"fishit","user":"user1","inv":{"items":[[1,"",2]]}}' > $INV

# 1) packed upload
printf '{"pkg":"p","data":{"game":"fishit"}}' > $T/b.json
ok 'packed upload is taken' "$(inv_post /api/device/inv $T/b.json)" 200
ok 'the site received the same body, unpacked' "$(cat $T/last_body)" '{"pkg":"p","data":{"game":"fishit"}}'
ok 'one request, packed' "$(cat $CALLS)" 'gz /api/device/inv'
ok 'no temporary file left' "$(ls $T/b.json.z 2>/dev/null)" ''
# 2) packed refused -> plain at once, and plain stays for 10 minutes
: > $CALLS; echo 415 > $T/gz_code
ok 'packed refused: same body goes plain' "$(inv_post /api/device/inv $T/b.json)" 200
ok 'two requests: packed, then plain' "$(tr '\n' ',' < $CALLS)" 'gz /api/device/inv,plain /api/device/inv,'
: > $CALLS; inv_post /api/device/inv $T/b.json >/dev/null
ok 'next upload goes plain directly' "$(tr '\n' ',' < $CALLS)" 'plain /api/device/inv,'
touch -d '11 minutes ago' $BASE/.inv_plain; : > $CALLS; echo 200 > $T/gz_code; inv_post /api/device/inv $T/b.json >/dev/null
ok 'after 10 minutes packed is tried again' "$(tr '\n' ',' < $CALLS)" 'gz /api/device/inv,'
ok 'and the plain mark is gone' "$(ls $BASE/.inv_plain 2>/dev/null)" ''
# 3) answers about the sign-in or the pace are not about packing
for c in 401 403 429; do : > $CALLS; echo $c > $T/gz_code; r=$(inv_post /api/device/inv $T/b.json); ok "$c is passed on, no plain retry, no plain mark" "$r $(n_calls) $(ls $BASE/.inv_plain 2>/dev/null)" "$c 1 "; done
# a site that is down, restarting or failing is not "cannot read packed": no plain retry and no plain mark (v1.9.3)
for c in 000 500 502 503 504 404; do : > $CALLS; rm -f $BASE/.inv_plain; echo $c > $T/gz_code; r=$(inv_post /api/device/inv $T/b.json); ok "$c: passed on, one request, stays packed" "$r $(n_calls) $(ls $BASE/.inv_plain 2>/dev/null)" "$c 1 "; done
: > $CALLS; echo 400 > $T/gz_code; echo 400 > $T/plain_code; ok 'refused packed and plain (bad data): passed on, packing is not blamed' "$(inv_post /api/device/inv $T/b.json) $(n_calls) $(ls $BASE/.inv_plain 2>/dev/null)" '400 2 '
: > $CALLS; echo 400 > $T/gz_code; echo 200 > $T/plain_code; ok '400 (could not read it): plain at once' "$(inv_post /api/device/inv $T/b.json) $(n_calls)" '200 2'
ok 'refused packed, taken plain: plain is remembered' "$([ -f $BASE/.inv_plain ] && echo marked)" marked
rm -f $BASE/.inv_plain; echo 200 > $T/gz_code; echo 200 > $T/plain_code

# 4) the worker
: > $CALLS; inv_worker $$ >/dev/null 2>&1 & WP=$!
for i in $(seq 1 40); do [ "$(n_calls device/inv)" -ge 1 ] && break; sleep 0.2; done
ok 'worker: the inventory file is sent within seconds' "$(n_calls device/inv)" 1
ok 'worker: sent as the phone app expects' "$(jq -c '[.pkg, .data.game, .data.user]' $T/last_body)" '["com.a.one","fishit","user1"]'
sleep 5; ok 'worker: an unchanged file is not sent again' "$(n_calls device/inv)" 1
printf '{"v":1,"game":"fishit","user":"user1","inv":{"items":[[1,"",3]]}}' > $INV; touch -d '+3 seconds' $INV; t0=$(date +%s)
for i in $(seq 1 40); do [ "$(n_calls device/inv)" -ge 2 ] && break; sleep 0.2; done
ok 'worker: a changed file is sent again' "$(n_calls device/inv)" 2
[ $(( $(date +%s) - t0 )) -le 4 ] && ok 'worker: within 4 s of the change' y y || ok 'worker: within 4 s of the change' "$(( $(date +%s) - t0 )) s" '<=4 s'
ok 'worker: it says how long a look took' "$([[ "$(cat $BASE/.invw_ms)" =~ ^[0-9]+$ ]] && echo number)" number
ok 'worker: report value' "$([[ "$(invw_ms)" =~ ^[0-9]+$ ]] && echo number)" number
: > $BASE/.invw_hold; sleep 2.5; touch -d '+9 seconds' $INV; sleep 5
ok 'worker: on hold (no key) nothing is sent' "$(n_calls device/inv)" 2
rm -f $BASE/.invw_hold; for i in $(seq 1 40); do [ "$(n_calls device/inv)" -ge 3 ] && break; sleep 0.2; done
ok 'worker: hold lifted, the waiting change goes out' "$(n_calls device/inv)" 3
# the site refuses once: the file is not marked sent, the next look sends it
echo 500 > $T/gz_code; echo 500 > $T/plain_code; touch -d '+15 seconds' $INV; sleep 5; f0=$(grep -c . $CALLS); sleep 6; ok 'worker: after a refusal it waits before trying again (not every 2 s)' "$(( $(grep -c . $CALLS) - f0 ))" 0; echo 200 > $T/gz_code; echo 200 > $T/plain_code; rm -f $BASE/.inv_plain; c0=$(n_calls 'device/inv')
for i in $(seq 1 80); do [ "$(grep -c . $CALLS)" -gt "$c0" ] && break; sleep 0.2; done; sleep 1
ok 'worker: an upload the site refused is tried again until it is taken' "$(tail -1 $CALLS)" 'gz /api/device/inv'
# a newer worker takes over (the agent updated itself): the old one stops
echo 999999 > $BASE/.invw_id; for i in $(seq 1 30); do kill -0 $WP 2>/dev/null || break; sleep 0.2; done
ok 'worker: stops when another worker is the current one' "$(kill -0 $WP 2>/dev/null && echo alive || echo stopped)" stopped
# the agent is gone: the worker stops
( sleep 300 ) & FAKE=$!; inv_worker $FAKE >/dev/null 2>&1 & WP=$!; sleep 1; kill $FAKE; for i in $(seq 1 30); do kill -0 $WP 2>/dev/null || break; sleep 0.2; done
ok 'worker: stops when the agent is gone' "$(kill -0 $WP 2>/dev/null && echo alive || echo stopped)" stopped

# 5) the guard in the main round
INVW=''; INVW_BAD=0; inv_guard; W1=$INVW; sleep 0.5
ok 'guard: starts a worker' "$(kill -0 $W1 2>/dev/null && echo alive)" alive
inv_guard; ok 'guard: leaves a healthy worker alone' "$INVW" "$W1"
INVW_AT=$(( $(date +%s) - 100 )); kill -9 $W1; sleep 0.3; inv_guard; W2=$INVW; sleep 0.3
ok 'guard: a worker that died is started again' "$([ "$W2" != "$W1" ] && kill -0 $W2 2>/dev/null && echo new)" new
ok 'guard: a worker that died after running a while is not counted as broken' "$INVW_BAD" 0
echo $(( $(date +%s) - 400 )) > $BASE/.invw_at; inv_guard; W3=$INVW; sleep 0.3
ok 'guard: a stuck worker is replaced' "$([ "$W3" != "$W2" ] && ! kill -0 $W2 2>/dev/null && kill -0 $W3 2>/dev/null && echo replaced)" replaced
kill -9 $W3 2>/dev/null; sleep 0.2
inv_worker(){ return 0; }; UP=0; inv_upload(){ UP=$((UP+1)); }      # a phone where the worker cannot run at all
INVW=''; INVW_BAD=0; for i in 1 2 3 4; do inv_guard; sleep 0.3; done
ok 'guard: 3 workers died at once -> the round uploads itself, as before' "$INVW_BAD $UP" '3 0'
inv_guard; inv_guard; ok 'guard: and keeps doing so' "$UP" 2

# 6) the stealanime check stays with the main round
. $T/a.sh >/dev/null 2>&1 </dev/null || true; set +e +u
exec_map(){ :; }; curl(){ echo 200; }; SERVER=http://site; DEVICE_TOKEN=tok; EXT_ROOT=$T/ext; SD_DIR=''; ARX_N=0; ARX_DIR=''; APPS=(com.a.one); declare -A EXE=([com.a.one]=delta); declare -A INV_SEEN=()
printf '{"v":1,"game":"stealanime","user":"user1","inv":{"items":[]}}' > $INV; OC=''; inv_old_check(){ OC="$OC[$1|$2|$(jq -r .game "$3")]"; }
inv_upload worker
ok 'worker leaves a note instead of rejoining a clone' "$OC|$(ls $BASE/.invold | tr '\n' ' ')" '|com.a.one.json com.a.one.path '
inv_old_tick; ok 'the main round does the check with the same file' "$OC" "[com.a.one|$INV|stealanime]"
ok 'and clears the note' "$(ls $BASE/.invold | wc -l)" 0
touch -d '+30 seconds' $INV; OC=''; inv_upload; ok 'outside the worker the check runs at once, as before' "$OC" "[com.a.one|$INV|stealanime]"
# 7) a shared folder that Android lists under two spellings: the file is sent once
N=0; curl(){ N=$((N+1)); echo 200 > /dev/null; echo 200; }; declare -A INV_SEEN=(); EXE=(); SD_DIR=$T/sd; mkdir -p $T/sd/Workspace; ln -s Workspace $T/sd/workspace
printf '{"v":1,"game":"fishit","user":"user1","inv":{"items":[]}}' > $T/sd/Workspace/deng_inv_user1.json; user_of(){ echo user1; }
: > $T/n; curl(){ echo x >> $T/n; echo 200; }; inv_upload; ok 'one file listed under two spellings is uploaded once' "$(grep -c x $T/n)" 1
inv_upload; ok 'and not again while unchanged' "$(grep -c x $T/n)" 1
echo "$P passed, $F failed"; rm -rf $T; [ $F = 0 ]
