#!/usr/bin/env bash
# The whole real report (real jq, strict mode) on simulated phones must never come out blank (Dec 28: v1.7.4 did, on
# Android 10 with a clone that needs the window fix). Without SDK set it runs every combination.
A="${1:-$(dirname "$0")/../deng-agent.sh}"
if [ -z "${SDK:-}" ]; then F=0; for S in 28 29 31 33 35; do for W in 0 1; do o=$(SDK=$S FWC=$W bash "$0" "$A" 2>&1); case "$o" in *'"n":2'*) echo "ok   $o";; *) echo "FAIL $o"; F=1;; esac; done; done; exit $F; fi
T=$(mktemp -d); export HOME=$T; mkdir -p $T/.code616 $T/.deng-rejoin/door/inj $T/.deng-rejoin/door/orig
L=$(grep -n '^loop(){' $A | cut -d: -f1); head -n $((L-1)) $A > $T/a.sh
su(){ shift; case "$1" in *"pm list packages"*) echo package:com.moons.litesd; echo package:com.moons.litesf;; *getprop*sdk*) echo ${SDK:-29};; *"pm path"*) echo package:$T/app.apk;; *) c=${1//\/data\/data/$T/data}; bash -c "$c" 2>/dev/null;; esac; }
export -f su; export T SDK
. $T/a.sh >/dev/null 2>&1 </dev/null || true
type probe_status >/dev/null 2>&1 || { echo "functions not loaded"; exit; }
KEYINFO=${KEYINFO:-null}; SCRX=${SCRX:-null}
if [ "$FWC" = 1 ]; then for p in litesd litesf; do echo $T/app.apk > $BASE/door/inj/com.moons.$p; echo k > $BASE/door/deng.jks
 python3 -c 'import sys,zipfile
for f,b in ((sys.argv[1],"patched"),(sys.argv[2],"clean")):
  z=zipfile.ZipFile(f,"w"); z.writestr("assets/natives_sec_blob.dat",b); z.close()' $T/app.apk $BASE/door/orig/com.moons.$p.apk; done; fi
o=$(probe_status 2>$T/err); echo "SDK=$SDK problem-clone=$FWC -> $(printf '%s' "$o" | jq -c '{v:.verl,n:(.list|length),fw:[.list[].fw],sys:(.sys|type)}' 2>/dev/null || echo BLANK/INVALID) bytes=${#o}"; head -c 600 $T/err
