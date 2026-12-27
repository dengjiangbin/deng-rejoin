#!/usr/bin/env bash
# A signed-in clone is never reinstalled or given another account; a signed-out one gets its own account back.
A="${1:-$(dirname "$0")/../deng-agent.sh}"; BASE=$(mktemp -d); DATA_ROOT=$BASE/data; HOLDD=$BASE/h; F=0
declare -A SIGNED_T SIGNED_V DOORJ_T INJ CK REST
# the real functions, cut out of the agent (each one ends where the next one starts)
cut_fn(){ awk -v a="$1(){" -v b="$2" 'index($0,a)==1{p=1} p&&index($0,b)==1{exit} p{print}' "$A"; }
eval "$(cut_fn clone_signed '# Optimize Device')"
eval "$(cut_fn door_keep 'door_refresh(){')"
eval "$(cut_fn door_refresh 'door_tools(){')"
eval "$(cut_fn door_inject 'door_build(){')"
eval "$(awk '/^cookie_restore_auto\(\)\{/{p=1} p{print} p&&/^}/{exit}' "$A")"
root(){ local c="$1"; case "$c" in *"pm path"*) echo package:/x; return;; *"unzip -l"*) return 0;; esac
  c=${c//\/data\/data/$DATA_ROOT}; [ -z "$ROOTFAIL" ] || return 1; bash -c "$c"; }
cfg_num(){ echo "$2"; }; is_clone(){ :; }; android_sdk(){ echo "$SDK"; }; dlog(){ :; }; load_apps(){ :; }; exec_map(){ :; }; intent_get(){ :; }; sleep(){ :; }
door_injected(){ [ "${INJ[$1]:-}" = 1 ]; }; ps_clone_cookie(){ [ -n "${CK[$1]:-}" ] && printf '%s' "${CK[$1]}"; }
step_off(){ :; }; step_put(){ :; }; bank_live(){ :; }; user_of(){ :; }; sqlite3(){ :; }
STEPD=$BASE; INJECTOR_REV=2; L=$(printf 'c%.0s' {1..80})
cookie_who(){ WHO='{"name":"Hand_Made"}'; case "$1" in dead*) return 2;; quiet*) WHO=; return 4;; esac; return 0; }
door_build(){ echo "$1" >> "$BASE/built"; INJ[$1]=1; }
st(){ local d="$DATA_ROOT/$1/files/appData/LocalStorage"; mkdir -p "$d"; if [ "$2" = none ]; then rm -f "$d/appStorage.json"; else printf '%s' "$2" > "$d/appStorage.json"; fi; }
ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; F=1; fi; }
mkdir -p "$BASE/door/orig" "$BASE/door/inj" "$BASE/.acct"; echo x > "$BASE/door/orig/a.apk"
try(){ rm -f "$BASE/built" "$BASE/door/inj/a.flt0" "$BASE/door/inj/a.rev"; door_refresh a >/dev/null; [ -f "$BASE/built" ] && echo reinstall || echo keep; }
forget(){ rm -f "$BASE/.acct/a" "$BASE/.acct/b" "$BASE/.acct/c"; }
IN='{"Username":"Bob_1"}'; OUT='{"CredentialValue":"x"}'
for SDK in 29 34; do for I in 0 1; do T="A$SDK rebuilt=$I"; CK[a]=; INJ[a]=$I
  st a "$IN";      ok "$T signed in" "$(try)" keep
  st a "$OUT";     ok "$T signed out" "$(try)" reinstall
  st a none;       ok "$T never opened" "$(try)" reinstall
  st a '{"Usern';  ok "$T half-written file" "$(try)" keep
  st a "$OUT"; ROOTFAIL=1; ok "$T root not answering" "$(try)" keep; ROOTFAIL=; done; done
SDK=29; INJ[a]=0; st a none
CK[a]=live$L;  ok "own login, file not written yet" "$(try)" keep
CK[a]=quiet$L; ok "own login, Roblox silent" "$(try)" keep
CK[a]=dead$L;  ok "dead cookie" "$(try)" reinstall
# the bank hands out 2 accounts a time, leaving out the ids already given
BANK=(10:carl 9:Ann 8:dee 7:Bob_1)
api(){ HTTP=200; RESP='{"cookies":[]}'; [ "$2" = /api/device/cookie-bank ] || return 0
  local b n=0 o='' skip; skip=",$(jq -r '.skip|join(",")' <<<"$3"),"
  for b in "${BANK[@]}"; do case "$skip" in *",${b%%:*},"*) continue;; esac
    o+="{\"id\":${b%%:*},\"cookie\":\"c${b%%:*}\",\"name\":\"${b#*:}\"},"; n=$((n+1)); [ $n = 2 ] && break; done
  RESP="{\"cookies\":[${o%,}]}"; }
cookie_restore(){ local b; for b in "${BANK[@]}"; do [ "${b%%:*}" = "$3" ] && CR_NAME=${b#*:}; done; echo "$1=$CR_NAME" >> "$BASE/log"; return "${REST[$CR_NAME]:-0}"; }
fill(){ rm -f "$BASE/log" "$BASE/built"; cookie_restore_auto >/dev/null; tr '\n' ' ' < "$BASE/log" 2>/dev/null; }
APPS=(a b c); CK=(); for x in a b c; do INJ[$x]=1; st $x none; done; forget
printf Bob_1 > "$BASE/.acct/a"; printf Ann > "$BASE/.acct/b"
ok "each clone gets its own account" "$(fill)" "a=Bob_1 b=Ann c=carl "
REST=([Bob_1]=2); ok "own account dead: next one, not another clone's" "$(fill)" "a=Bob_1 a=carl b=Ann c=dee "
REST=([Bob_1]=1); ok "own account fails: next one" "$(fill)" "a=Bob_1 a=carl b=Ann c=dee "
REST=(); forget; ok "nothing remembered: as before" "$(fill)" "a=carl b=Ann c=dee "
printf gone_1 > "$BASE/.acct/a"; ok "own account not in the bank" "$(fill)" "a=carl b=Ann c=dee "
forget; st b "$IN"; ok "signed-in clone is not touched" "$(fill)" "a=carl c=Ann "
ok "its account is remembered" "$(cat "$BASE/.acct/b" 2>/dev/null)" Bob_1
st b none; forget; INJ[a]=0; CK[a]=live$L; ok "own login on a fresh clone is not replaced" "$(fill)" "b=carl c=Ann "
ok "and not reinstalled" "$(cat "$BASE/built" 2>/dev/null)" ""
exit $F
