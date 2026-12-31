#!/usr/bin/env bash
# Counting a clone's crashes since a moment must be right across New Year (v2.0.1): Android's crash list carries no year,
# and a text compare counted Dec 31 crashes as after a Jan 1 moment.   usage: agent_wincrash_year_test.sh [agent file]
set -u; A=${1:-"$(dirname "$0")/../deng-agent.sh"}
ok=0 bad=0; t(){ if [ "$2" = "$3" ]; then ok=$((ok+1)); echo "ok   $1"; else bad=$((bad+1)); echo "FAIL $1: got [$2], wanted [$3]"; fi; }
eval "$(sed -n '/^win_crashes(){/,/}\( *#.*\)\?$/p' "$A")"
# the clock is pinned: "now" is FAKE, every other date call is the real one
date(){ case "${1:-}" in -d) command date "$@";; +%s) echo "$FAKE";; *) command date -d "@$FAKE" "$@";; esac; }
L(){ printf '%s 100 100 E AndroidRuntime: Process: %s, PID: 100\n' "$(command date -d "@$1" '+%m-%d %H:%M:%S.000')" "$2"; }
Y=$(command date -d '2027-01-01 00:00:00' +%s)     # New Year, this phone's own time
root(){ L $((Y-7200)) com.a; L $((Y-600)) com.a; L $((Y-300)) com.b; L $((Y+600)) com.a; L $((Y+3000)) com.a; }
FAKE=$((Y+3600))
t 'Jan 1 moment: Dec 31 crashes are not counted'  "$(win_crashes com.a $((Y+60)))" 2
t 'Dec 31 moment: Jan 1 crashes are counted'      "$(win_crashes com.a $((Y-900)))" 3
t 'Dec 31 moment, earlier: all four'              "$(win_crashes com.a $((Y-9000)))" 4
t 'no moment: all of them'                        "$(win_crashes com.a 0)" 4
t 'no moment given at all'                        "$(win_crashes com.a)" 4
t 'another clone'                                 "$(win_crashes com.b $((Y-900)))" 1
t 'a clone that never crashed'                    "$(win_crashes com.c 0)" 0
FAKE=$((Y-60))                                    # still Dec 31
root(){ L $((Y-7200)) com.a; L $((Y-600)) com.a; }
t 'before New Year: since a moment'               "$(win_crashes com.a $((Y-900)))" 1
t 'before New Year: all'                          "$(win_crashes com.a $((Y-90000)))" 2
FAKE=$((Y+86400*180))                             # mid-year, nothing special
root(){ L $((FAKE-900)) com.a; L $((FAKE-100)) com.a; L $((FAKE-10)) com.a; }
t 'mid-year: since a moment'                      "$(win_crashes com.a $((FAKE-300)))" 2
root(){ echo garbage; echo; }
t 'unreadable list'                               "$(win_crashes com.a $((FAKE-300)))" 0
echo "$ok ok, $bad failed"; [ "$bad" = 0 ]
