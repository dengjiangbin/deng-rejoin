#!/usr/bin/env bash
# Commands survive a restart (Dec 28: Delta keys sent just before a reboot were never saved). usage: agent_cmd_test.sh [agent]
set -u; A="${1:-$(dirname "$0")/../deng-agent.sh}"; T=$(mktemp -d); trap 'rm -r "$T"' EXIT; F=0
grep -q '^cmd_recover(){' "$A" || { echo 'FAIL: this agent loses commands on a restart'; exit 1; }
BASE=$T; say(){ :; }; clone_delay(){ echo 450; }; APPS=(a b c d e f); tree_of(){ echo 999999; }; worker(){ :; }; WORKER=999999; mkfifo "$T/cmd.fifo"
ANS=200; api(){ echo "$3" >> "$T/sent"; HTTP=$ANS; RESP='{}'; }
eval "$(sed -n '/^CMDQ="\$BASE/,/^cmd_open(){/p;/^worker_guard(){/,/^}/p' "$A")"
ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; F=1; fi; }
sent(){ jq -r '"\(.id) \(.ok) \(.result)"' "$T/sent" 2>/dev/null | tr '\n' ';'; : > "$T/sent"; }
exec 2>"$T/err"
cmd_note 5 set_key; cmd_note 6 start_all; echo '1 5 set_key' > "$T/.wbusy"; cmd_recover
ok "key save is taken again, a Start is answered" "$REDO|$(sent)|$(ls "$T/.wbusy" 2>/dev/null)" ' 5 |6 false cut off: the cloud phone restarted during this;|'
cmd_note 5 set_key; REDO=' '; cmd_recover; REDO=' '; cmd_recover; ok "cut off three times: given up" "$REDO|$(sent)" ' |5 false cut off: the cloud phone restarted during this;'
cmd_note 7 set_key; ok "an update waits for a command" "$(cmd_open && echo waits)" waits; touch -d '2 hours ago' "$CMDQ/7"; ok "but not forever" "$(cmd_open || echo go)" go
ANS=000; HTTP=200; ack 7 true 'key "saved"'; ok "website away: answer kept, caller's status untouched" "$(ls "$ACKD") $HTTP" '7 200'; : > "$T/sent"
ANS=200; ack_flush; ok "too young to send again" "$(sent)" ''; touch -d '2 minutes ago' "$ACKD/7"; ack_flush; ok "then sent and dropped" "$(sent)$(ls "$ACKD")" '7 true key "saved";'
n=$(date +%s); echo "$((n-3000)) 8 rejoin_all" > "$T/.wbusy"; worker_guard; ok "50 min Rejoin all, 6 clones, 450 s delay: left running" "$(ls "$T/.wbusy" | wc -l)$(sent)" 1
echo "$((n-3000)) 9 set_key" > "$T/.wbusy"; sleep(){ :; }; worker_guard; ok "50 min key save: ended" "$(sent)" '9 false stopped: took longer than 30 minutes;'
ok "no strict-mode errors" "$(grep -c 'unbound\|integer expression\|syntax' "$T/err")" 0; exit $F
