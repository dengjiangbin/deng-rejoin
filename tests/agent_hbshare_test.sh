#!/usr/bin/env bash
# Jan 1 (v2.0.0): two Arceus X clones share ONE autoexec folder. The signed-in clone's reader writes the generic
# code616_hb.txt there; a fresh clone sitting on the login screen must NOT read that file and show the other clone's
# game as its own "in game". It must be judged by its own state (signed out). A single Arceus clone with no user name
# still reads the generic file (that one is its own).
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
pidof(){ echo 20000; }; export -f pidof
su(){ shift; local c=${1//\/data\/data/$T/data}; bash -c "$c" 2>/dev/null; }; export -f su; export T
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type probe_status >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [$2] want [$3]"; F=1; fi; }
# a real shared Arceus folder with heartbeats on disk
ARX=$T/arx; mkdir -p "$ARX/Workspace"
hb(){ printf 'ok %s act 3 p 121864768012064 j 400cbe-1 n 20 m 20 s 1' "$(date +%s)" > "$ARX/Workspace/$1"; }
# litesc is signed in: its reader wrote BOTH its own file and the generic one into the shared folder
hb code616_hb_JBDENG8.txt; hb code616_hb.txt
# the agent's view of the fleet
ARX_DIR=$ARX; ARX_LIST=$ARX; ARX_N=1; KEYINFO=null; SCRX=null
APPS=(com.moons.litesc com.moons.litesd); declare -A EXE=([com.moons.litesc]=arceus [com.moons.litesd]=arceus) RBX=([com.moons.litesc]=JBDENG8)
user_of(){ [ "$1" = com.moons.litesc ] && echo JBDENG8; }      # litesd has no resolvable user (not signed in)
clone_signed(){ [ "$1" = com.moons.litesc ] && echo true || echo false; }
cfg_num(){ case "$1" in HB) echo 1;; *) echo "${2:-0}";; esac; }
exec_map(){ :; }; load_apps(){ :; }; ram_protect_all(){ :; }; PS_PREP=1
# litesd has been open, not signed in, for 4 minutes -> must read as signed out, not in game
mkdir -p "${C616_CFG%/*}/opened"; touch -d '4 minutes ago' "${C616_CFG%/*}/opened/com.moons.litesd"
o=$(probe_status 2>$T/err)
state(){ printf '%s' "$o" | jq -r --arg p "com.moons.$1" '.list[]|select(.pkg==$p)|.state'; }
place(){ printf '%s' "$o" | jq -r --arg p "com.moons.$1" '.list[]|select(.pkg==$p)|.place // "none"'; }
ok 'the signed-in clone reads its own heartbeat: in game' "$(state litesc)" ingame
ok 'the fresh clone does NOT borrow the shared heartbeat: not in game' "$([ "$(state litesd)" = ingame ] && echo BORROWED || echo ok)" ok
ok 'the fresh clone reads as signed out' "$(state litesd)" signout
ok 'and carries no place from the other clone' "$(place litesd)" none
ok 'the signed-in clone keeps its real place' "$(place litesc)" 121864768012064
head -c 400 $T/err >/dev/null

# control: a SINGLE Arceus clone with no user name still reads the generic file (it is its own)
T2=$(mktemp -d); export HOME=$T2; mkdir -p $T2/.code616 $T2/.deng-rejoin; . $T/a.sh >/dev/null 2>&1 </dev/null || true
ARX2=$T2/arx; mkdir -p "$ARX2/Workspace"; printf 'ok %s act 3 p 999 j jjj-1 n 5 m 20 s 0' "$(date +%s)" > "$ARX2/Workspace/code616_hb.txt"
ARX_DIR=$ARX2; ARX_LIST=$ARX2; ARX_N=1; KEYINFO=null; SCRX=null
APPS=(com.moons.only); declare -A EXE=([com.moons.only]=arceus) RBX=()
user_of(){ :; }; clone_signed(){ echo false; }; cfg_num(){ case "$1" in HB) echo 1;; *) echo "${2:-0}";; esac; }
exec_map(){ :; }; load_apps(){ :; }; ram_protect_all(){ :; }; PS_PREP=1
o=$(probe_status 2>/dev/null)
ok 'one Arceus clone, no user name: the generic heartbeat is its own -> in game' "$(printf '%s' "$o" | jq -r '.list[0].state')" ingame
ok 'and it shows that heartbeat'"'"'s place' "$(printf '%s' "$o" | jq -r '.list[0].place')" 999
echo "$P passed, $F failed"; exit $F
