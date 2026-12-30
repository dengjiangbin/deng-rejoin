#!/usr/bin/env bash
# A root command that never answers must not hold the main round (Dec 30: a phone was offline for 21 min while Termux
# stayed open), and a freeze must name what it waited on. usage: agent_freeze_test.sh [agent]
set -u; A="${1:-$(dirname "$0")/../deng-agent.sh}"; T=$(mktemp -d); trap 'kill $M 2>/dev/null; rm -r "$T"' EXIT; F=0; M=0
grep -q '^ROOT_MAX=0' "$A" || { echo 'FAIL: this agent has no limit on root commands in the main round'; exit 1; }
ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; F=1; fi; }
BASE=$T; say(){ printf '%s\n' "$*"; }
printf '#!/bin/bash\n[ "$1" = -c ] && shift; eval "$1"\n' > "$T/su"; chmod +x "$T/su"; PATH="$T:$PATH"
eval "$(sed -n '/^ROOT_MAX=0/,/^  return "\$r"; }/p' "$A")"
ok "no limit set: runs as before" "$(root 'echo hi; exit 3'; echo $?)" "hi
3"
ROOT_MAX=1; s=$(date +%s); out=$(root 'echo part; sleep 20'); r=$?
ok "a stuck command is dropped at the limit" "$r $(( $(date +%s) - s < 8 ))" '124 1'
ok "what it printed is kept, the log line stays out of it" "$out" part
ok "and it is named in the log" "$(grep -c 'did not answer.*sleep 20' "$T/agent.log")" 1
ROOT_MAX=5; ok "a quick command is untouched" "$(root 'echo fine'; echo $?) $(wc -l < "$T/agent.log")" "fine
0 1"
ok "piped input still reaches it" "$(echo data | root 'cat')" data
ok "the worker has no limit, also one the round restarts" "$(sed -n '/^worker(){/,/^  local c id/p' "$A" | grep -c '^  ROOT_MAX=0')" 1
ok "the limit starts after the worker" "$(awk '/worker < "\$FIFO" & WORKER=\$!/{w=NR} /^  ROOT_MAX=300/{r=NR} END{print (w && r > w)}' "$A")" 1
# the watchdog names the command the round hangs on, not the agent's own copies or the worker
bash -c 'sleep 61 & sleep 62 & wait' deng-agent.sh & M=$!; sleep 1; K=$(pgrep -P $M -f 'sleep 62'); me=$M; WORKER=$K
eval "$(sed -n '/^        local w; w=\$(ps -eo/,/printf "%s (%s); "/p' "$A" | sed 's/^        local w; //')"
ok "freeze: names what the round waits on" "$(grep -c 'sleep 61 (' <<<"$w")" 1
ok "freeze: leaves the worker out" "$(grep -c 'sleep 62' <<<"$w")" 0
exit $F
