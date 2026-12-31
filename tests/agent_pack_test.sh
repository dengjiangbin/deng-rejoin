#!/usr/bin/env bash
# v1.9.6: all clone entries are packed in one go. Every entry must be byte-for-byte what the per-clone packing of
# v1.9.5 produced, for every mix of fields; a bad clone is left out alone (the others still go).
A="${1:-$(dirname "$0")/../deng-agent.sh}"; F=0; N=0
eval "$(sed -n "/^ITEM_JQ='/p" "$A")"; [ -n "${ITEM_JQ:-}" ] || { echo "FAIL ITEM_JQ not found"; exit 1; }
old(){ # the v1.9.5 command, word for word
  jq -nc --arg pkg "$1" --arg name "$2" --arg user "$3" --argjson run "$([ "$4" = 1 ] && echo true || echo false)" --arg st "$5" --arg ex "$6" --arg exn "$7" --argjson off "$([ "$8" = 1 ] && echo true || echo false)" --argjson hold "$([ "$9" = 1 ] && echo true || echo false)" --argjson signed "${10}" --arg door "${11}" --arg place "${12}" --arg sj "${13}" --arg sn "${14}" --arg sm "${15}" --arg ss "${16}" --arg step "${18}" --argjson own "$([ "${17}" = 1 ] && echo true || echo false)" '{pkg:$pkg,name:$name,user:$user,running:$run,state:$st,ex:$ex,exn:$exn,off:$off,signed:$signed,door:$door} + (if $own then {own:true} else {} end) + (if $hold then {hold:true} else {} end) + (if $place != "" then {place:$place} else {} end) + (if $sj != "" then {job:$sj} else {} end) + (if $sn != "" then {np:($sn|tonumber)} else {} end) + (if $sm != "" then {mp:($sm|tonumber)} else {} end) + (if $ss != "" then {priv:($ss=="1")} else {} end) + (if $step != "" then {step:$step} else {} end)' 2>/dev/null; }
rec(){ local r='' v; for v in "$@"; do v=${v//[$'\n\r\037']/ }; r+="$v"$'\037'; done; printf '%s' "${r%$'\037'}"; }
new_all(){ printf '%s\n' "$@" | jq -Rnc "[inputs | ($ITEM_JQ)]" 2>/dev/null; }
check(){ N=$((N+1)); if [ "$2" = "$3" ]; then :; else echo "FAIL $1"; echo "  old: $2"; echo "  new: $3"; F=1; fi; }
recs=(); olds=''
add(){ local o; o=$(old "$@"); recs+=("$(rec "$@")"); olds+="$o,"; check "one: $1 $5" "[$o]" "$(new_all "$(rec "$@")")"; }
#    pkg               name   user        run st       ex     exn         off hold signed door   place        job                                    np  mp  priv own step
add com.moons.litesd  litesd JBDENG8     1 ingame   delta  Delta       0 0 true  none   121864768012 400cbe3f-1111-2222-3333-444444444444 19 20 1 0 ''
add com.moons.litesf  litesf ''          0 standby  ''     ''          1 0 false none   ''           ''                                   '' '' '' 0 ''
add com.moons.a       a      'we_ird"q'  1 joining  arceus 'Arceus X'  0 1 true  ready  123          ''                                   0  0  0 1 '45%'
add com.roblox.client client 'ünï'       1 prep     delta  'Delta \ x' 0 0 false 'a b'  ''           abcdef12                             '' 20 '' 0 'cookie 2/3'
add com.x.y           y      u           1 idle     delta  Delta       1 1 true  none   999          ''                                   7  '' 1 1 ''
check "all five together, same order" "[${olds%,}]" "$(new_all "${recs[@]}")"
# every on/off mix of the optional fields (2^8 = 256 entries), packed together
recs=(); olds=''
for m in $(seq 0 255); do b(){ [ $(( (m >> $1) & 1 )) = 1 ]; }
  a=(com.p$m p$m "u$m" 1 ingame delta Delta 0 "$(b 0 && echo 1 || echo 0)" true none "$(b 1 && echo 77$m)" "$(b 2 && echo abcdef$m)" "$(b 3 && echo $m)" "$(b 4 && echo 20)" "$(b 5 && echo $((m % 2)))" "$(b 6 && echo 1 || echo 0)" "$(b 7 && echo "step $m")")
  olds+="$(old "${a[@]}"),"; recs+=("$(rec "${a[@]}")"); done
check "256 mixes of optional fields" "[${olds%,}]" "$(new_all "${recs[@]}")"
# a bad clone (its signed value is not true/false/JSON): the old way left that one out; the new way must do the same
good=$(rec com.g g u 1 ingame delta Delta 0 0 true none '' '' '' '' '' 0 ''); bad=$(rec com.b b u 1 ingame delta Delta 0 0 'oops{' none '' '' '' '' '' 0 '')
check "bad clone: packing all at once gives nothing (so the fallback runs)" "" "$(new_all "$good" "$bad")"
list=''; for r in "$good" "$bad" "$good"; do item=$(printf '%s\n' "$r" | jq -Rc "$ITEM_JQ" 2>/dev/null); [ -z "$item" ] || list+="$item,"; done
check "bad clone: one at a time keeps the two good ones" 2 "$(printf '[%s]' "${list%,}" | jq length)"
check "bad clone: the old command also gave nothing for it" "" "$(old com.b b u 1 ingame delta Delta 0 0 'oops{' none '' '' '' '' '' 0 '')"
# the agent itself uses exactly this path
grep -q 'jq -Rnc "\[inputs | (\$ITEM_JQ)\]"' "$A"; check "agent packs with ITEM_JQ" 0 $?
grep -q 'for rec in "${recs\[@\]}"; do item=$(printf' "$A"; check "agent has the one-at-a-time fallback" 0 $?
echo "$N checks, failures: $F"; exit $F
