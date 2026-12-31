#!/usr/bin/env bash
# v1.9.8: cfg_get reads the settings file with the shell itself. It must answer exactly as the old sed + tail did.
A="${1:-$(dirname "$0")/../deng-agent.sh}"; T=$(mktemp -d); F=0; N=0
eval "$(sed -n '/^cfg_get(){ \[ -f/,/^  \[ \$f = 1 \]/p' "$A")"; type cfg_get >/dev/null 2>&1 || { echo "FAIL cfg_get not found"; exit 1; }
old(){ [ -f "$C616_CFG" ] && sed -n "s/^$1=//p" "$C616_CFG" | tail -1; }
chk(){ local a b; a=$(old "$1"); a="$a|$?"; b=$(cfg_get "$1"); b="$b|$?";   # as every caller uses it: inside $( )
  N=$((N+1)); [ "$a" = "$b" ] || { echo "FAIL $2 key $1: old [$a] new [$b]"; F=1; }; }
C616_CFG=$T/none; for k in DELAY HB; do chk $k 'no file'; done
C616_CFG=$T/c; printf 'DELAY=450\nHB=1\nKEY_WAIT=20\nEMPTY=\nURL=https://x/y?a=b&c=d\nSP= two  spaces \nBS=a\\b\\n\nDELAY=30\nHBX=7\nXHB=9\n hb=2\nLAST=end' > $C616_CFG
for k in DELAY HB KEY_WAIT EMPTY URL SP BS HBX XHB MISSING LAST INTERVAL hb; do chk $k 'mixed file'; done
printf 'A=1\r\nB=2\r\n' > $C616_CFG; for k in A B; do chk $k 'CR line ends'; done
: > $C616_CFG; chk DELAY 'empty file'
printf '\n\nDELAY=5\n\n' > $C616_CFG; chk DELAY 'blank lines'
[ "$(C616_CFG=$T/c2; printf 'IDLE_RJ=15\n' > $T/c2; cfg_get IDLE_RJ)" = 15 ] || { echo FAIL plain; F=1; }
echo "$N comparisons with the old command, failures: $F"; exit $F
