#!/usr/bin/env bash
# Agent v2.0.2: a clone whose Roblox account is changed while the upload worker runs. The worker's own copy of the names
# was frozen at its start, so the new account's files were skipped as "a player not on this phone" (owner, Jan 2).
# Real functions from deng-agent.sh, a fake phone (files, su) and a fake website (curl).
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin $T/sd/Workspace
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
su(){ shift; bash -c "$1" 2>/dev/null; }
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type users_reload >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [$2] want [$3]"; F=$((F+1)); fi; }
CALLS=$T/calls; : > $CALLS
curl(){ local file='' a path=''; for a in "$@"; do case "$a" in @*) file=${a#@};; http*) path=${a#http://site};; esac; done
  echo "$path $(gzip -dc "$file" 2>/dev/null | jq -r '.pkg + " " + (.data.user // "")' 2>/dev/null)" >> $CALLS; echo 200; }
SERVER=http://site; DEVICE_TOKEN=tok; EXT_ROOT=$T/ext; SD_DIR=$T/sd; ARX_N=0; ARX_DIR=''; APPS=(com.a.one com.a.two); declare -A EXE=([com.a.one]=sdelta [com.a.two]=sdelta)
exec_map(){ :; }; load_apps(){ APPS=(com.a.one com.a.two); }; load_conf(){ :; }; inv_old_check(){ :; }
C616_CFG=$T/.code616/config; UF=$T/.code616/rbx_users
W=$T/sd/Workspace
printf '{"v":1,"game":"fishit","user":"olduser","inv":{"items":[]}}' > $W/deng_inv_olduser.json
printf '{"v":1,"game":"fishit","user":"stay","inv":{"items":[]}}' > $W/deng_inv_stay.json
# the worker starts while clone one holds "olduser"
RBX=([com.a.one]=olduser [com.a.two]=stay); printf 'com.a.one olduser\ncom.a.two stay\n' > $UF
inv_upload worker
ok 'both clones upload under their accounts' "$(sort $CALLS | tr '\n' ';')" '/api/device/inv com.a.one olduser;/api/device/inv com.a.two stay;'
# the member signs clone one into another account; the main round writes the new name; the new account's file appears
: > $CALLS; printf 'com.a.one newuser\ncom.a.two stay\n' > $UF
printf '{"v":1,"game":"fishit","user":"newuser","inv":{"items":[[1,"",2]]}}' > $W/deng_inv_newuser.json
inv_upload worker
ok 'before the names are read again the new file is skipped (the old behaviour, kept until the half-minute refresh)' "$(cat $CALLS)" ''
users_reload
ok 'the worker now knows the new account' "${RBX[com.a.one]}" newuser
ok 'a changed name makes it forget what it has sent' "${#INV_SEEN[@]}" 0
inv_upload worker
ok 'the new account uploads for its clone although its file has not changed since' "$(grep -c '/api/device/inv com.a.one newuser' $CALLS)" 1
ok 'the old account is no longer sent for that clone' "$(grep -c 'olduser' $CALLS)" 0
ok 'the other clone is sent once more and keeps its account' "$(grep -c '/api/device/inv com.a.two stay' $CALLS)" 1
# nothing changed: nothing is forgotten, nothing is sent again
: > $CALLS; users_reload; inv_upload worker
ok 'an unchanged list forgets nothing' "$(cat $CALLS)" ''
# a missing or unreadable list leaves the names as they are
rm -f $UF; users_reload; ok 'no list file: names kept' "${RBX[com.a.one]}" newuser
# a bad line never becomes a name
printf 'com.a.one bad name!\ncom.a.two ok_name\n' > $UF; users_reload
ok 'a malformed name is not taken' "${RBX[com.a.one]:-none}" none
ok 'a good line beside it is' "${RBX[com.a.two]}" ok_name
echo "passed $P, failed $F"; rm -rf $T; [ $F = 0 ]
