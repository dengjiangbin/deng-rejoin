#!/usr/bin/env bash
# Agent v1.9.5: the report no longer repeats slow work every round (listing clones, their executors, the phone's own
# numbers). The report built the new way must be the same report, field by field, as the one built the old way.
A="${1:-$(dirname "$0")/../deng-agent.sh}"
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin/door/inj $T/.deng-rejoin/door/orig
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
# a fake phone: three clones; every system question is written down
su(){ shift; echo "$1" | head -c 60 | tr '\n' ' ' >> $T/su.log; echo >> $T/su.log
  case "$1" in *"pm list packages"*) echo package:com.moons.litesd; echo package:com.moons.litesf; echo package:com.moons.liteaa;; *getprop*sdk*) echo 33;; *"pm path"*) echo package:$T/app.apk;; *) c=${1//\/data\/data/$T/data}; bash -c "$c" 2>/dev/null;; esac; }
export -f su; export T
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type sys_cached >/dev/null 2>&1 || { echo "FAIL functions not loaded"; exit 1; }
set +e +u
KEYINFO=null; SCRX=null
P=0; F=0; ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; P=$((P+1)); else echo "FAIL $1: got [${2:0:300}] want [${3:0:300}]"; F=$((F+1)); fi; }
norm(){ jq -cS 'del(.sys.cpu, .sys.ram_used, .keyage)'; }   # the only values that move by themselves between two looks
asks(){ grep -c "$1" $T/su.log; }

# 1) the old way (any caller that did not prepare): everything is looked up inside the report
: > $T/su.log; t0=${EPOCHREALTIME/[.,]/}; R0=$(probe_status 2>/dev/null); t1=${EPOCHREALTIME/[.,]/}
ok 'old way: a full report with 3 clones' "$(printf '%s' "$R0" | jq -c '[.clones,(.list|length),(.sys|type)]')" '[3,3,"object"]'
ok 'old way: it lists the apps itself' "$(asks 'pm list packages')" 1
OLD_MS=$(( (t1 - t0) / 1000 ))

# 2) the new way: the round prepares, the report uses it
load_apps; exec_map; PS_PREP=1; sys_refresh; for i in $(seq 1 40); do [ -s $BASE/.sys ] && break; sleep 0.1; done
ok 'the phone numbers were measured in the background' "$(jq -c 'keys' $BASE/.sys 2>/dev/null)" "$(printf '%s' "$R0" | jq -c '.sys|keys')"
: > $T/su.log; t0=${EPOCHREALTIME/[.,]/}; R1=$(probe_status 2>/dev/null); t1=${EPOCHREALTIME/[.,]/}
NEW_MS=$(( (t1 - t0) / 1000 ))
ok 'new way: the same report, field by field' "$(printf '%s' "$R1" | norm)" "$(printf '%s' "$R0" | norm)"
ok 'new way: the apps are not listed again inside the report' "$(asks 'pm list packages')" 0
ok 'new way: the processor is not sampled inside the report' "$(asks 'head -1 /proc/stat')" 0
ok 'new way: the one question about all clones is still asked, once' "$(asks 'BT=')" 1
[ $NEW_MS -lt $((OLD_MS - 900)) ] && ok "new way is quicker here too (old $OLD_MS ms, new $NEW_MS ms)" y y || ok 'new way is quicker' "old $OLD_MS ms, new $NEW_MS ms" 'at least 0.9 s less'

# 3) the phone numbers: last answer when fresh, measured on the spot when missing, old or broken
echo '{"cpu":7,"cores":4,"ram_total":8000,"ram_used":4000,"disk_total":100,"disk_used":50}' > $BASE/.sys
ok 'a fresh answer is used as it is' "$(probe_status 2>/dev/null | jq -c '.sys.cpu')" 7
touch -d '5 minutes ago' $BASE/.sys; ok 'an answer older than 3 minutes is not used' "$(probe_status 2>/dev/null | jq -c '.sys.cpu != 7 and (.sys|type) == "object"')" true
echo 'half a li' > $BASE/.sys; ok 'a broken answer is not used' "$(probe_status 2>/dev/null | jq -c '(.sys|type) == "object" and (.sys.cores != null)')" true
mv $BASE/.sys $BASE/.sys.gone; ok 'no answer yet (first report): measured on the spot' "$(probe_status 2>/dev/null | jq -c '(.sys|type) == "object" and (.sys.cores != null)')" true

# 4) a clone list that changed is seen by the report through the round's own listing
su(){ shift; case "$1" in *"pm list packages"*) echo package:com.moons.litesd;; *getprop*sdk*) echo 33;; *"pm path"*) echo package:$T/app.apk;; *) c=${1//\/data\/data/$T/data}; bash -c "$c" 2>/dev/null;; esac; }
load_apps; exec_map; ok 'after the round lists again, the report has the new clone list' "$(probe_status 2>/dev/null | jq -c '[.clones,(.list|map(.pkg))]')" '[1,["com.moons.litesd"]]'
echo "$P passed, $F failed"; [ $F = 0 ]
