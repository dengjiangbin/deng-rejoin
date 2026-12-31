#!/usr/bin/env bash
# v1.9.6: the upload loop asks for the clones' executors once per clone-list refresh, not on every look; any other
# caller of inv_upload still asks every time.
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin $T/ext/com.a.one/files/gloop/external/Workspace
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
su(){ shift; bash -c "$1" 2>/dev/null; }
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type inv_worker >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [$2] want [$3]"; F=$((F+1)); fi; }
curl(){ echo 200; }; SERVER=http://site; DEVICE_TOKEN=tok; EXT_ROOT=$T/ext; SD_DIR=''; ARX_N=0; ARX_DIR=''; APPS=(com.a.one); declare -A EXE=()
MAPS=0; exec_map(){ MAPS=$((MAPS+1)); EXE=([com.a.one]=delta); }
W=$EXT_ROOT/com.a.one/files/gloop/external/Workspace; printf '{"v":1,"game":"fishit","user":"user1","inv":{"items":[]}}' > $W/deng_inv_user1.json
INVW_MAP=0; for i in 1 2 3 4 5; do inv_upload worker; done
ok 'five looks of the worker: the executors are asked once' "$MAPS" 1
ok 'the file was still found and sent (remembered as seen)' "${#INV_SEEN[@]}" 1
INVW_MAP=0; inv_upload worker; ok 'after the clone list is read again: asked again' "$MAPS" 2
inv_upload worker; ok 'and not on the look after that' "$MAPS" 2
inv_upload; inv_upload; ok 'the main round (no worker) asks every time, as before' "$MAPS" 4
grep -q 'load_conf; load_apps; INVW_MAP=0; fi' "$A"; ok 'the worker resets it when it reads the clone list' $? 0
echo "$P passed, $F failed"; exit $F
