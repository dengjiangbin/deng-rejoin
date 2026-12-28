#!/usr/bin/env bash
# A signed-in clone is never reinstalled or given another account; a signed-out one gets its own account back.
set -u; ROOTFAIL='' HTTP='' WHO=''   # like the agent itself: an unset variable is an error
A="${1:-$(dirname "$0")/../deng-agent.sh}"; BASE=$(mktemp -d); DATA_ROOT=$BASE/data; HOLDD=$BASE/h; C616_CFG=$BASE/c6/config; F=0
declare -A SIGNED_T SIGNED_V DOORJ_T INJ CK REST
# the real functions, cut out of the agent (each one ends where the next one starts)
cut_fn(){ awk -v a="$1(){" -v b="$2" 'index($0,a)==1{p=1} p&&index($0,b)==1{exit} p{print}' "$A"; }
eval "$(cut_fn clone_signed '# Optimize Device')"
eval "$(cut_fn door_keep 'door_refresh(){')"; eval "$(cut_fn door_clean_orig 'door_injected(){')"
eval "$(cut_fn door_refresh 'door_tools(){')"; eval "$(cut_fn is_a12 'FREEFORM_FEAT=')"
eval "$(cut_fn door_inject 'door_build(){')"
AGENT_VERSION=T1; eval "$(cut_fn sfail_n 'sfail_out(){')"; SFAIL_MAX=3; eval "$(cut_fn sfail_out 'SIGNOUT_HEAL_AT=0')"
eval "$(cut_fn signout_heal 'cap_cookie_swap(){')"; SIGNOUT_HEAL_AT=0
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
for SDK in 29 31 32 33 35; do for I in 0 1; do T="A$SDK rebuilt=$I"; CK[a]=; INJ[a]=$I
  OUTW=reinstall; [ $I = 0 ] || is_a12 || OUTW=keep   # already has the sign-in part: only Android 12 is rebuilt for windows
  st a "$IN";      ok "$T signed in" "$(try)" keep
  st a "$OUT";     ok "$T signed out" "$(try)" "$OUTW"
  st a none;       ok "$T never opened" "$(try)" "$OUTW"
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
# 3 failed rounds, then left alone until a Start or a new version; the member is told once, also when the server was away
mon_on(){ echo true; }; start_busy(){ return 1; }; bank_locked(){ return 1; }; OFFD=$BASE/off; bank_signin_bg(){ cookie_restore_auto >/dev/null; }
eval "real_$(declare -f api)"; TOLD=''; SRV=404
api(){ if [ "$2" = /api/device/signin-stuck ]; then HTTP=$SRV; [ "$SRV" != 200 ] || TOLD="$TOLD$(jq -r '.clones|join("+")' <<<"$3") "; return; fi; real_api "$@"; }
round(){ rm -f "$BASE/log"; SIGNOUT_HEAL_AT=0; signout_heal '{"list":[{"pkg":"a","state":"signout"},{"pkg":"b","state":"signout"}]}'; N=$(grep -c '^a=' "$BASE/log" 2>/dev/null); N=${N:-0}; }
APPS=(a b); CK=(); INJ[a]=1; INJ[b]=1; st a none; st b "$IN"; forget; REST=([carl]=1 [Ann]=1 [dee]=1 [Bob_1]=1); T=''
for i in 1 2 3 4 5; do round; T="$T$N "; done; ok "3 rounds of 3 accounts, then stops" "$T" "3 3 3 0 0 "
ok "server away: not marked as told" "$TOLD" ""; SRV=200; round; round; ok "told once" "$TOLD" "a "
sfail_clear a; round; ok "Start tries again" "$N" 3
round; round; round; ok "and stops again" "$N" 0; AGENT_VERSION=T2; round; ok "a new version tries again" "$N" 3
REST=(); round; round; ok "in at last: counter gone" "$(ls "$BASE/.sfail" | tr -d '\n')" ""
BANK=(); sfail_clear a; for i in 1 2 3 4; do round; done; ok "an empty bank is not a failed clone" "$(sfail_n a)" 0
BANK=(10:carl 9:Ann 8:dee 7:Bob_1); REST=([carl]=1 [Ann]=1 [dee]=1 [Bob_1]=1); for i in 1 2 3; do round; done; ok "given up" "$(sfail_n a)" 3
SIGNOUT_HEAL_AT=0; signout_heal '{"list":[{"pkg":"a","state":"ingame"}]}'; ok "signed in by hand and playing: counter gone" "$(sfail_n a)" 0
# the window button: only below Android 12 for a clone cloned WITH floating that an older injector built, and gone once this
# injector's rev is stamped (the new win_bad keys off the clean original's manifest + the injector-rev stamp).
D=$BASE/door; mkz(){ python3 -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("x","1")
if "floating" in sys.argv[2:]: z.writestr("AndroidManifest.xml", b"...com.applisto.appcloner.originalTheme...")' "$@"; }
mkz "$BASE/bad.apk"; mkz "$BASE/good.apk"; mkz "$BASE/plain.apk"; echo k > "$D/deng.jks"
# app bad|good|plain sets the installed path AND the matching clean original + rev stamp; good = already at this injector rev
app(){ echo "$BASE/$1.apk" > "$D/inj/a"; rm -f "$D/inj/a.win" "$D/inj/a.rev"
  case $1 in good) mkz "$D/orig/a.apk" floating; echo "$INJECTOR_REV" > "$D/inj/a.rev";;
               plain) mkz "$D/orig/a.apk";; *) mkz "$D/orig/a.apk" floating;; esac; }
bad(){ win_bad a && echo show || echo hide; }
app bad; for x in 29:show 28:show 31:hide 33:hide 0:hide; do SDK=${x%:*}; ok "button, A$SDK problem clone" "$(bad)" "${x#*:}"; done; SDK=29
app good; ok "button, healthy clone at this injector rev" "$(bad)" hide; app plain; ok "button, clone without floating" "$(bad)" hide
app bad; mv "$D/deng.jks" "$D/k"; ok "button, DENG key gone (no safe update)" "$(bad)" hide; mv "$D/k" "$D/deng.jks"
want_url(){ echo url; }; rejoin_one(){ echo rejoin >> "$BASE/w"; }; open_one(){ echo open >> "$BASE/w"; }
door_build(){ echo "upd=$WIN_UPD" >> "$BASE/w"; [ "$BR" = 0 ] && app good; return $BR; }
st a "$IN"; INJ[a]=1; BR=1; rm -f "$BASE/w"; win_fix a >/dev/null; ok "update refused: reported, button stays" "$? $(bad) $(cat "$BASE/w")" "1 show upd=1"
root(){ case "$1" in *pidof*) echo 5;; *) c=${1//\/data\/data/$DATA_ROOT}; bash -c "$c";; esac; }
BR=0; rm -f "$BASE/w"; win_fix a >/dev/null; ok "fixed: updated in place, back in the game, button gone" "$? $(bad) $(tr '\n' ' ' < "$BASE/w")" "0 hide upd=1 rejoin "
win_fix a >/dev/null; ok "a second press does nothing" "$?" 1
ok "still signed in after it" "$(SIGNED_T=(); clone_signed a)" true
exit $F
