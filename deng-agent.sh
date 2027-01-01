#!/data/data/com.termux/files/usr/bin/bash
# DENG Rejoin — phone agent. Joins this cloud phone to the account you signed in with
# in `start deng` (no extra login, no prompts), names the phone from the device itself,
# reports clone status, and runs commands from the website (start / rejoin / scripts /
# target / Delta key). Started in the background by `start deng`. Needs: root (su), curl, jq.
set -u

BASE="$HOME/.deng-rejoin"
CONF="$BASE/agent.conf"
mkdir -p "$BASE"; chmod 700 "$BASE"
LAUNCH_DIR="$HOME/.deng"
LAUNCH_AUTH="$LAUNCH_DIR/auth"
DEFAULT_SERVER="https://deng-rejoin.discloud.dev"
launcher_server(){ local s="$DEFAULT_SERVER"; [ -f "$LAUNCH_DIR/server" ] && s="$(cat "$LAUNCH_DIR/server" 2>/dev/null)"; printf '%s' "${s%/}"; }
PIDFILE="$BASE/agent.pid"
# AGENT_VERSION: internal build id for auto-update (sort -V), not shown to users.
# AGENT_LABEL: version shown to users; bump each release.
AGENT_VERSION="2027.01.02-1"
AGENT_LABEL="v2.0.2"
# Injector revision: bump ONLY when dengject's clone-build output changes (not on every agent release). A clone records
# the rev it was built at ($BASE/door/inj/<pkg>.rev); any Start rebuilds a clone whose rev is behind, so an injector fix
# rolls out on the next Start with no manual re-inject. rev 2 = floating A12 fix (FloatingApp$2 arg-scan).
INJECTOR_REV=3
SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
SELF_URL="https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/main/deng-agent.sh"
POLL=5

SERVER=""; DEVICE_TOKEN=""; DEVICE_ID=""; NAME=""
TARGET_URL=""; TARGET_PLACE=""; TARGET_JOB=""; DELAY=20

say(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*"; }   # every log line with its time (Control Panel > Log)
# why the phone is not on the website yet, shown in the DENG menu next to "offline"/"waiting" (one line, cleared when linked)
why(){ printf '%s\n' "$*" > "$BASE/.why" 2>/dev/null; }
# a missing package is installed on the spot (a fresh Termux); only if that fails the agent stops, with the reason saved
need(){ command -v "$1" >/dev/null 2>&1 && return 0
  say "Missing $1 — installing $2…"; { yes '' | pkg install -y "$2"; } >/dev/null 2>&1
  command -v "$1" >/dev/null 2>&1 && return 0
  why "Missing $1. Run: pkg install $2"; say "Missing $1 — run: pkg install $2"; exit 1; }
need curl curl; need jq jq

load_conf(){ [ -f "$CONF" ] || return 0; . "$CONF" 2>/dev/null || true; }
save_conf(){
  umask 077
  { printf 'SERVER=%q\n' "$SERVER"
    printf 'DEVICE_TOKEN=%q\n' "$DEVICE_TOKEN"
    printf 'DEVICE_ID=%q\n' "$DEVICE_ID"
    printf 'NAME=%q\n' "$NAME"
    printf 'TARGET_URL=%q\n' "$TARGET_URL"
    printf 'TARGET_PLACE=%q\n' "$TARGET_PLACE"
    printf 'TARGET_JOB=%q\n' "$TARGET_JOB"
    printf 'DELAY=%q\n' "$DELAY"
  } > "$CONF"; chmod 600 "$CONF"
}

allowed(){ [ ${#1} -le 100 ] && [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; }
# The official Roblox package name (com.roblox.client) cannot run DENG's in-game scripts, so it is watched by its app
# alone ("normal monitor"): no heartbeat, no Delta key gate, no key or script pushes. Stopping it only touches the copy
# DENG opens (the current Android user), so a second copy of the same app (dual app) keeps running.
nolua(){ [ "$1" = com.roblox.client ]; }
fsu(){ nolua "$1" && printf -- '--user current '; return 0; }

# ---------- shared settings with the code616 Termux menu ----------
# The private link and delay live in code616's own config, so the Termux menu, the
# code616 monitor and this agent always use the same values.
C616_CFG="$HOME/.code616/config"
# v1.9.8: read with the shell itself. It was sed + tail (two programs) for every setting looked up, and one status report
# looks up about twenty; starting a program is the slow thing on a phone (measured: about 40 ms each). Same answer as
# before: the last line "KEY=value" of the settings file, nothing when the key or the file is missing.
cfg_get(){ [ -f "$C616_CFG" ] || return 1; local l v='' f=0
  while IFS= read -r l || [ -n "$l" ]; do case "$l" in "$1="*) v=${l#"$1="}; f=1;; esac; done < "$C616_CFG" 2>/dev/null
  [ $f = 1 ] && printf '%s\n' "$v"; return 0; }
cfg_set(){ # KEY VALUE ...   (rewrites only these keys, keeps everything else)
  mkdir -p "${C616_CFG%/*}"; chmod 700 "${C616_CFG%/*}" 2>/dev/null
  local tmp="$C616_CFG.agent.$$" k v
  if [ -f "$C616_CFG" ]; then cp "$C616_CFG" "$tmp"; else printf 'CONFIG_SCHEMA=2\n' > "$tmp"; fi
  while [ $# -ge 2 ]; do k=$1 v=$2; shift 2
    if grep -q "^$k=" "$tmp"; then awk -v k="$k" -v v="$v" 'BEGIN{FS=OFS="="} $1==k{print k"="v; next} {print}' "$tmp" > "$tmp.n" && mv "$tmp.n" "$tmp"
    else printf '%s=%s\n' "$k" "$v" >> "$tmp"; fi
  done
  chmod 600 "$tmp"; mv "$tmp" "$C616_CFG"
}
ps_valid(){ [[ "$1" =~ ^roblox://placeId=[0-9]{1,20}\&linkCode=[A-Za-z0-9_-]{1,128}$ ||
               "$1" =~ ^roblox://navigation/share_links\?code=[A-Za-z0-9_-]{1,128}\&type=Server$ ||
               "$1" =~ ^https://www\.roblox\.com/games/[0-9]{1,20}\?privateServerLinkCode=[A-Za-z0-9_-]{1,128}$ ]]; }
# Any Roblox private-server link (old or new style, or an app deep link) -> deep link.
to_deeplink(){ local in="$1" id code
  if ps_valid "$in"; then printf '%s' "$in"; return 0; fi
  if [[ "$in" =~ privateServerLinkCode=([A-Za-z0-9_-]{1,128}) ]]; then code=${BASH_REMATCH[1]}
    [[ "$in" =~ /games/([0-9]{1,20}) || "$in" =~ [?\&]placeId=([0-9]{1,20}) ]] || return 1
    printf 'roblox://placeId=%s&linkCode=%s' "${BASH_REMATCH[1]}" "$code"; return 0; fi
  if [[ "$in" =~ [?\&]code=([A-Za-z0-9_-]{1,128}) && "$in" =~ type=Server ]]; then
    [[ "$in" =~ [?\&]code=([A-Za-z0-9_-]{1,128}) ]]; printf 'roblox://navigation/share_links?code=%s&type=Server' "${BASH_REMATCH[1]}"; return 0; fi
  return 1
}
# Deep link -> normal https link for the website.
to_weblink(){
  if [[ "$1" =~ ^roblox://placeId=([0-9]+)\&linkCode=(.+)$ ]]; then printf 'https://www.roblox.com/games/%s?privateServerLinkCode=%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  elif [[ "$1" =~ ^roblox://navigation/share_links\?code=([^&]+) ]]; then printf 'https://www.roblox.com/share?code=%s&type=Server' "${BASH_REMATCH[1]}"; fi
}
# Canonical form: "ps|<deeplink>", "pj|<place>|<job>" ("pj|<place>|" = any public server of that game) or "" (not set).
local_target(){ local u p j; u=$(cfg_get PS_URL); p=$(cfg_get PLACE_ID); j=$(cfg_get JOB_ID)
  if ps_valid "$u"; then printf 'ps|%s' "$u"
  elif [[ "$p" =~ ^[0-9]{1,20}$ && ( -z "$j" || "$j" =~ ^[a-fA-F0-9-]{8,64}$ ) ]]; then printf 'pj|%s|%s' "$p" "$j"; fi; }
remote_target(){ local u p j d; u=$(jq -r '.target.url // empty' <<<"$1"); p=$(jq -r '.target.place // empty' <<<"$1"); j=$(jq -r '.target.job // empty' <<<"$1")
  if [ -n "$u" ]; then d=$(to_deeplink "$u") && printf 'ps|%s' "$d"
  elif [[ "$p" =~ ^[0-9]{1,20}$ && ( -z "$j" || "$j" =~ ^[a-fA-F0-9-]{8,64}$ ) ]]; then printf 'pj|%s|%s' "$p" "$j"; fi; }
apply_target(){ case "$1" in
    ps\|*) cfg_set PS_URL "${1#ps|}";;
    pj\|*) local r=${1#pj|}; cfg_set PS_URL '' PLACE_ID "${r%%|*}" JOB_ID "${r#*|}";;
    *) cfg_set PS_URL '' PLACE_ID '' JOB_ID '';;
  esac; }
target_json(){ case "$1" in
    ps\|*) jq -nc --arg u "$(to_weblink "${1#ps|}")" '{url:$u}';;
    pj\|*) local r=${1#pj|}; jq -nc --arg p "${r%%|*}" --arg j "${r#*|}" '{place:$p,job:$j}';;
    *) printf '{}';;
  esac; }
clone_delay(){ local d; d=$(cfg_get DELAY); if [[ "$d" =~ ^[0-9]{1,4}$ ]]; then d=$((10#$d)); ((d>3600)) && d=3600; printf '%s' "$d"; else printf '25'; fi; }
# Dec 30: on an overloaded cloud phone one root command never came back; the main round stood still with it, so the
# phone showed offline for 20 min until the watchdog. In the main round (ROOT_MAX set by loop) a root command now gets
# 5 minutes, then it is dropped and named in the log. Commands sent by the member (the worker) keep no limit.
ROOT_MAX=0
root(){ [[ "${ROOT_MAX:-0}" =~ ^[1-9][0-9]*$ ]] || { su -c "$1"; return; }
  local r; timeout -k 5 "$ROOT_MAX" su -c "$1"; r=$?
  if [ "$r" = 124 ] || [ "$r" = 137 ]; then say "A system command did not answer for $((ROOT_MAX / 60)) min and was dropped: ${1:0:90}" >> "$BASE/agent.log" 2>/dev/null; fi
  return "$r"; }
need_root(){ root id 2>/dev/null | grep -q 'uid=0' || { say 'Root not active — allow Termux in Magisk/SU.'; return 1; }; }

declare -a APPS=()
# Packages: with no selection every Roblox clone is used (automatic): com.moons / com.luarm and any renamed clone
# (found by Roblox's own launch screen); the official app only when there is no clone. A selection made in
# Configuration > Package (Termux or website) lives in ~/.code616/packages, one package per line.
PKGF="$HOME/.code616/packages"
declare -a ALLPK=() PICKED=() INST=() HANDLERS=() RBXL=() AUTOPK=()
HAND_AT=0
# Roblox apps by what they are, not by their name: a renamed clone keeps Roblox's own launch screen (its class starts
# with com.roblox.), whatever its package is called. Prints those packages, one per line (the official app included).
rbx_launchers(){ root "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null" | tr -d '\r' |
  sed -n 's#^[[:space:]]*\([A-Za-z][A-Za-z0-9_.]*\)/\([A-Za-z0-9_.$]*\).*#\1 \2#p' |
  awk '{c=$2; if (substr(c,1,1)==".") c=$1 c; if (c ~ /^com\.roblox\./) print $1}' | LC_ALL=C sort -u; }
is_clone(){ [[ "$1" =~ ^com\.(moons|luarm)(\.|$) ]] && return 0; local w; for w in "${RBXL[@]}"; do [ "$w" = "$1" ] && ! nolua "$1" && return 0; done; return 1; }
# Every Roblox package on this cloud phone, whatever it is called: known names plus any app that can
# open a roblox:// link. The link check is repeated at most every 5 minutes.
load_apps(){ APPS=(); ALLPK=(); PICKED=(); INST=(); AUTOPK=(); local p w now
  while IFS= read -r p; do p=${p//$'\r'/}; allowed "$p" && INST+=("$p"); done \
    < <({ root 'pm list packages' | sed -n 's/^package://p'; step_prepping; } | LC_ALL=C sort -u)
  now=$(date +%s)
  if [ $((now-HAND_AT)) -ge 300 ]; then HAND_AT=$now; HANDLERS=(); RBXL=()
    while IFS= read -r p; do allowed "$p" && HANDLERS+=("$p"); done \
      < <(root "cmd package query-activities --brief -a android.intent.action.VIEW -d 'roblox://navigation' 2>/dev/null" | tr -d '\r' | sed -n 's#^[[:space:]]*\([A-Za-z][A-Za-z0-9_.]*\)/.*#\1#p' | LC_ALL=C sort -u)
    while IFS= read -r p; do allowed "$p" && RBXL+=("$p"); done < <(rbx_launchers)
  fi
  for p in "${INST[@]}"; do
    if [[ "$p" =~ ^com\.(moons|luarm|roblox)(\.|$) ]]; then ALLPK+=("$p"); continue; fi
    for w in "${HANDLERS[@]}" "${RBXL[@]}"; do [ "$w" = "$p" ] && { ALLPK+=("$p"); break; }; done
  done
  if [ -f "$PKGF" ]; then while IFS= read -r p; do p=${p//$'\r'/}; allowed "$p" && PICKED+=("$p"); done < "$PKGF"; fi
  for p in "${INST[@]}"; do
    if [ ${#PICKED[@]} -gt 0 ]; then for w in "${PICKED[@]}"; do [ "$w" = "$p" ] && { APPS+=("$p"); break; }; done
    elif is_clone "$p"; then APPS+=("$p"); fi   # every clone, whatever it is called
    is_clone "$p" && AUTOPK+=("$p")   # what automatic would use (the website shows it on Packages)
  done
  # automatic with no clone at all: the official Roblox app is used (watched by its app only). A phone that has clones
  # keeps using only them, so an unused Roblox app next to them is never opened by Start.
  if [ ${#PICKED[@]} -eq 0 ] && [ ${#APPS[@]} -eq 0 ]; then for p in "${INST[@]}"; do nolua "$p" && APPS+=("$p"); done; fi
  if [ ${#AUTOPK[@]} -eq 0 ]; then for p in "${INST[@]}"; do nolua "$p" && AUTOPK+=("$p"); done; fi
  return 0
}
pk_json(){ local a='[]' s='[]' u='[]'
  [ ${#ALLPK[@]} -gt 0 ] && a=$(printf '%s\n' "${ALLPK[@]}" | jq -Rnc '[inputs]')
  [ ${#PICKED[@]} -gt 0 ] && s=$(printf '%s\n' "${PICKED[@]}" | jq -Rnc '[inputs]')
  [ ${#AUTOPK[@]} -gt 0 ] && u=$(printf '%s\n' "${AUTOPK[@]}" | jq -Rnc '[inputs]')
  printf '{"all":%s,"sel":%s,"auto":%s}' "$a" "$s" "$u"; }
# Save the selection sent by the website. Only installed, supported packages are kept; none = automatic again.
set_packages(){ local p n=0 asked=0 miss='' tmp="$PKGF.tmp"; mkdir -p "${PKGF%/*}"; : > "$tmp"
  HAND_AT=0; load_apps                     # fresh scan, so an app installed a moment ago is known
  while IFS= read -r p; do allowed "$p" || continue; asked=$((asked+1))
    local q ok=0; for q in "${ALLPK[@]}" "${APPS[@]}" "${INST[@]}"; do [ "$q" = "$p" ] && { printf '%s\n' "$p" >> "$tmp"; n=$((n+1)); ok=1; break; }; done   # installed on this phone
    [ $ok = 1 ] || miss+="$p "
  done < <(jq -r '.pkgs[]? // empty' <<<"$1" 2>/dev/null | head -100)
  if [ "$asked" -gt 0 ] && [ "$n" = 0 ]; then rm -f "$tmp"; echo "not installed on this phone: ${miss% }"; return 1; fi
  if [ "$n" -gt 0 ]; then LC_ALL=C sort -u "$tmp" > "$PKGF"; chmod 600 "$PKGF"; rm -f "$tmp"; load_apps; echo "$n package$([ $n = 1 ] || echo s) on${miss:+, not installed: ${miss% }}"
  else rm -f "$tmp" "$PKGF"; load_apps; echo 'back to automatic'; fi; }

# ---------- auth ----------
HTTP=0; RESP=""
api(){ # api METHOD PATH [json]  -> sets globals RESP (body) and HTTP (status)
  # Always time-limited: with no limit, a connection dropped on the far side without a close (server restart, cloud
  # phone network blip) left curl waiting forever — the agent froze silently (process alive, no heartbeat, no commands).
  local m="$1" path="$2" data="${3:-}"; local -a a=(-sS --connect-timeout 15 -m 60 -X "$m" -w '\n%{http_code}')
  [ -n "$DEVICE_TOKEN" ] && a+=(-H "Authorization: Bearer $DEVICE_TOKEN")
  [ -n "$data" ] && a+=(-H 'Content-Type: application/json' --data-binary "$data")
  local out; out=$(curl "${a[@]}" "$SERVER$path" 2>/dev/null) || out=$'\n000'
  HTTP=${out##*$'\n'}; RESP=${out%$'\n'*}
  # A server restart / proxy error answers with a page that is not JSON ("error code: 502", an HTML page). Every
  # caller feeds RESP to jq, which then printed "jq: parse error: Invalid numeric literal" into the log. Such a
  # reply is now an empty JSON object, and a 2xx with it counts as a failed call (502) so nothing acts on it.
  if [ -n "$RESP" ] && ! jq -e . >/dev/null 2>&1 <<<"$RESP"; then RESP='{}'; [[ "$HTTP" == 2* ]] && HTTP=502; fi
}
# ---------- second address (api.dengrejoin.com, Dec 23) ----------
# Same server under DENG's own name. The phone tries it quietly in the background (once a few minutes after the start,
# then every 3 h) and reports the result with its heartbeat. The usual address stays in use until the website answers
# door:"api" for this phone AND this phone's own last try worked. Two failed heartbeats in a row = back to the usual
# address at once, and the second one is left alone for 30 min. Only this loop changes; Start/Stop work keeps the usual one.
API2="https://api.dengrejoin.com"; DOOR_F="$BASE/.door"; HOME_SRV=""; DOOR_NEXT=0; DOOR_HOLD=0; DOOR_BAD=0
door_try(){ local o rc ms
  o=$(curl -sS --connect-timeout 10 -m 20 -w '\n%{http_code} %{time_total}' "$API2/api/health" 2>/dev/null </dev/null); rc=$?
  ms=$(awk '{printf "%d",$2*1000}' <<<"${o##*$'\n'}"); [ $rc = 0 ] && ! grep -q '"ok":true' <<<"$o" && rc=999
  printf '{"rc":%d,"code":%d,"ms":%d,"at":%d}\n' "$rc" "$(awk '{print $1+0}' <<<"${o##*$'\n'}")" "${ms:-0}" "$(date +%s)" > "$DOOR_F.t" && mv -f "$DOOR_F.t" "$DOOR_F"; }
door_json(){ local j; j=$(jq -c --arg s "$SERVER" --arg a "$API2" 'select(type=="object")|.on=($s==$a)' "$DOOR_F" 2>/dev/null | head -1); printf '%s' "${j:-null}"; }
door_tick(){ local n; n=$(date +%s)   # $1 = heartbeat answer; HTTP = its status
  [ -n "$HOME_SRV" ] || { HOME_SRV="$SERVER"; DOOR_NEXT=$((n + 120 + RANDOM % 300)); }
  if [ "$n" -ge "$DOOR_NEXT" ]; then DOOR_NEXT=$((n + 10800)); ( exec 3>&-; door_try ) >/dev/null 2>&1 & fi
  if [ "$SERVER" = "$API2" ]; then
    case "$HTTP" in 200|401) DOOR_BAD=0;; *) DOOR_BAD=$((DOOR_BAD+1));; esac
    if [ "$DOOR_BAD" -ge 2 ]; then SERVER="$HOME_SRV"; DOOR_BAD=0; DOOR_HOLD=$((n + 1800)); say "Second address stopped answering: back to the usual one."
    elif [ "$HTTP" = 200 ] && [ "$(jq -r '.door // ""' <<<"$1" 2>/dev/null)" != api ]; then SERVER="$HOME_SRV"; fi
  elif [ "$HTTP" = 200 ] && [ "$n" -ge "$DOOR_HOLD" ] && [ "$(jq -r '.door // ""' <<<"$1" 2>/dev/null)" = api ] && [ "$(jq -r '.rc' "$DOOR_F" 2>/dev/null)" = 0 ]; then
    SERVER="$API2"; DOOR_BAD=0; fi
  return 0; }
# Phone name from the device itself (root): cloud-phone ID if the provider sets one,
# else the device name, else model; plus 4 chars of android_id so phones never collide.
# Hardware ID of this cloud phone (needs root). A hash of identifiers that stay the same
# across reboots and Termux reinstalls; the raw values never leave the device.
deng_hwid(){
  local idf=/data/local/.deng_hwid seed parts pin
  # pinned: the ID this phone joined with, written back by the server. Recalculating can come out different when
  # Android is short on memory (settings get fails), and then the monitor's key check would say "no key".
  pin=$(su -c "cat /data/local/.deng_hwid_pin 2>/dev/null" 2>/dev/null | tr -cd 'a-f0-9' | head -c 64)
  [ ${#pin} -eq 64 ] && { printf '%s' "$pin"; return 0; }
  seed=$(su -c "cat $idf 2>/dev/null" 2>/dev/null | tr -cd 'a-f0-9' | head -c 32)
  if [ ${#seed} -ne 32 ]; then
    seed=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
    su -c "printf %s $seed > $idf && chmod 600 $idf" >/dev/null 2>&1
    seed=$(su -c "cat $idf 2>/dev/null" 2>/dev/null | tr -cd 'a-f0-9' | head -c 32)
  fi
  [ ${#seed} -eq 32 ] || return 1
  parts=$(su -c "settings get secure android_id; getprop ro.serialno; getprop ro.boot.serialno; getprop ro.product.model; getprop ro.build.fingerprint; getprop | grep -iE 'pad[._]?code|instance[._]?id|vm[._]?id' | sort" 2>/dev/null | tr -d '\r')
  printf 'deng1|%s|%s' "$seed" "$parts" | sha256sum | cut -c1-64
}
# keep the server's ID for this phone in a root file, so the agent and the monitor always send the same one
hw_pin(){
  local h; [ "$HTTP" = 200 ] || return 0
  h=$(jq -r '.hwid // empty' <<<"$1" 2>/dev/null | tr -cd 'a-f0-9'); [ ${#h} -eq 64 ] || return 0
  [ "$h" = "${HW_PIN:-}" ] && return 0
  if [ "$(su -c 'cat /data/local/.deng_hwid_pin 2>/dev/null' 2>/dev/null | tr -cd 'a-f0-9')" != "$h" ]; then
    su -c "printf %s $h > /data/local/.deng_hwid_pin && chmod 600 /data/local/.deng_hwid_pin" >/dev/null 2>&1 && say "Phone ID pinned (${h:0:10})"
  fi
  HW_PIN=$h
}
device_name(){
  local cand id4 n
  cand=$(root "getprop" 2>/dev/null | grep -iE '\[[^]]*(pad[._]?code|padcode|instance[._]?id|cloud[._]?(phone|id)|vm[._]?id)[^]]*\]: \[[^]]+\]' \
         | head -1 | sed -E 's/.*\]: \[([^]]*)\].*/\1/')
  [ -n "$cand" ] || cand=$(root "settings get global device_name" 2>/dev/null | tr -d '\r')
  [ "$cand" = null ] && cand=''
  [ -n "$cand" ] || cand=$(getprop ro.product.model 2>/dev/null)
  [ -n "$cand" ] || cand=phone
  id4=$(root "settings get secure android_id" 2>/dev/null | tr -d '\r' | tail -c 5)
  n=$(printf '%s' "$cand" | tr -c 'A-Za-z0-9._:-' '-' | sed -E 's/-+/-/g; s/^-|-$//g' | cut -c1-30)
  [ -n "$id4" ] && [ "$id4" != null ] && n="$n-$id4"
  printf '%s' "${n:-phone}"
}
# Join the account signed in via `start deng`. No prompts.
auto_link(){
  local tok out code b
  [ -f "$LAUNCH_AUTH" ] && tok=$(cat "$LAUNCH_AUTH" 2>/dev/null) || tok=''
  if [ -z "$tok" ]; then say 'Not signed in. Run: start deng'; why 'Not signed in: open DENG and sign in'; return 1; fi
  [ -n "$NAME" ] || NAME=$(device_name)
  out=$(curl -sS -m 20 -w '\n%{http_code}' -X POST -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' \
        --data-binary "$(jq -nc --arg n "$NAME" --arg h "$(deng_hwid)" '{name:$n,hwid:$h}')" "$SERVER/api/device/claim" 2>/dev/null) || out=$'\n000'
  code=${out##*$'\n'}; b=${out%$'\n'*}
  if [ "$code" = 200 ]; then
    DEVICE_TOKEN=$(printf '%s' "$b" | jq -r '.device_token'); DEVICE_ID=$(printf '%s' "$b" | jq -r '.device_id')
    NAME=$(printf '%s' "$b" | jq -r '.name'); save_conf; say "Phone joined the account as $NAME."
    return 0
  fi
  case "$code" in
    000) say 'Cannot reach the server; retrying.'; why 'Cannot reach the website: check the internet';;
    401) say 'Account session ended. Run: start deng and sign in again.'; why 'Signed out: choose Log out, then sign in again';;
    *)   say "Could not join the account (HTTP $code)."; why "Could not join the account (error $code); retrying";;
  esac
  return 1
}
ensure_linked(){
  while [ -z "$DEVICE_TOKEN" ]; do date +%s > "$BASE/.loop_at"; auto_link || sleep 30; done
}
# Watchdog (Dec 13: a member's agent stayed "online" in the DENG menu for 15 h while its main loop sent no heartbeat, so
# the phone vanished from the website and no update could reach it). The loop stamps .loop_at every round; when the
# stamp is 20 min old the agent is frozen: kill it (and what it waits on) and start a fresh one.
agent_watchdog(){ local me=$$ self="$0"
  ( trap '' HUP; while kill -0 "$me" 2>/dev/null; do sleep 60; local a n; a=$(cat "$BASE/.loop_at" 2>/dev/null); n=$(date +%s)
      [[ "$a" =~ ^[0-9]+$ ]] || continue
      if [ $((n - a)) -gt 1200 ]; then
        # what the round was waiting on (its own copies and the worker left out), so the cause is in the report
        local w; w=$(ps -eo pid=,ppid=,etime=,args= 2>/dev/null | awk -v m="$me" -v b="$BASHPID" -v k="${WORKER:-0}" '{ pid[NR]=$1; pp[NR]=$2; et[NR]=$3; $1=$2=$3=""; cmd[NR]=substr($0,4) }
          END { d[m]=1; for (i=0;i<8;i++) for (n=1;n<=NR;n++) if (d[pp[n]] && pid[n]!=b && pid[n]!=k) d[pid[n]]=1
                for (n=1;n<=NR;n++) if (d[pid[n]] && pid[n]!=m && cmd[n] !~ /deng-agent\.sh/ && cmd[n] !~ /^(ps|awk) /) printf "%s (%s); ", substr(cmd[n],1,110), et[n] }')
        say "Agent froze ($(( (n - a) / 60 )) min without a round); waiting on: ${w:-nothing it started}; starting it again"
        local c; for c in $(pgrep -P "$me" 2>/dev/null); do [ "$c" = "$BASHPID" ] || kill -9 "$c" 2>/dev/null; done; kill -9 "$me" 2>/dev/null; sleep 2; rm -f "$PIDFILE" "$BASE/cmd.fifo"
        date +%s > "$BASE/.loop_at"; nohup bash "$self" < /dev/null >> "$BASE/agent.log" 2>&1 & exit 0
      fi; done ) & WDOG=$!
}
WDOG=''

# ---------- staying alive on Android 12+ ----------
# Android 12 kills "phantom" processes: background programs started by apps, when all apps together have more than 32.
# Termux's shell, the menu and this agent died that way in the middle of a Start. Two things prevent it: the limit is
# lifted, and the agent and the monitor are moved out of Termux's process group, which is where Android looks for them.
# Repeated now and then: Google's settings sync can put the limit back.
stay_alive(){ local pids="$$ $(cat "${C616_CFG%/*}/monitor.lock/pid" 2>/dev/null | tr -cd '0-9')"
  root "for d in /sys/fs/cgroup /acct; do [ -f \$d/cgroup.procs ] && for p in $pids; do echo \$p > \$d/cgroup.procs; done; done
    [ \"\$(getprop ro.build.version.sdk)\" -ge 31 ] && { device_config put activity_manager max_phantom_processes 2147483647; settings put global settings_enable_monitor_phantom_procs false; }; true" >/dev/null 2>&1; }
# The guard: a small root loop outside Termux. The menu's own keep-alive lives inside Termux and dies with it. When the
# agent is gone without having been closed (its pid file is still there) for 90 s, the guard starts it again in the
# background, so no window is covered; only if that is impossible on this phone it reopens Termux, which opens DENG.
guard_up(){ local G="$BASE/.guard.sh" V="$BASE/.guard-run.sh" v
  { echo "#!${PREFIX:-/data/data/com.termux/files/usr}/bin/bash"
    for v in HOME PREFIX PATH TMPDIR LANG LD_PRELOAD; do [ -n "${!v:-}" ] && printf 'export %s=%q\n' "$v" "${!v}"; done
    printf 'cd "$HOME" || exit 1\n[ "${1:-}" = test ] && { su -c id 2>/dev/null </dev/null | grep -q uid=0 && curl -sS -m 15 -o /dev/null %q 2>/dev/null && echo ok; exit; }\n' "$SERVER/api/health"
    printf 'nohup bash %q >> %q 2>&1 < /dev/null &\n' "$SELF" "$BASE/agent.log"; } > "$V"
  cat > "$G" <<'EOS'
#!/system/bin/sh
# DENG guard (root): U = Termux user, B = agent folder, P = Termux prefix
U=$1; B=$2; P=$3
for d in /sys/fs/cgroup /acct; do [ -f $d/cgroup.procs ] && echo $$ > $d/cgroup.procs; done 2>/dev/null
echo -1000 > /proc/$$/oom_score_adj 2>/dev/null
echo $$ > "$B/.guard.pid"
up() { p=$(cat "$B/agent.pid" 2>/dev/null); [ -n "$p" ] && grep -q deng-agent "/proc/$p/cmdline" 2>/dev/null; }
note() { echo "[$(date '+%m-%d %H:%M:%S')] guard: $1" >> "$B/agent.log"; }
n=0
while sleep "${T:-30}"; do
  [ "$(cat "$B/.guard.pid" 2>/dev/null)" = $$ ] || exit 0      # a newer guard took over, or DENG was removed
  [ -s "$B/agent.pid" ] || { n=0; continue; }                   # closed on purpose: stays closed
  up && { n=0; continue; }
  n=$((n+1)); [ $n -ge 3 ] || continue
  n=0; now=$(date +%s); c=0
  for t in $(cat "$B/.guard.n" 2>/dev/null); do [ $((now-t)) -lt 3600 ] && c=$((c+1)); done
  [ $c -lt 5 ] || continue                                      # 5 restarts in an hour: something else is wrong
  [ $c -gt 0 ] || : > "$B/.guard.n"; echo $now >> "$B/.guard.n"
  how=''
  for s in "su $U -c" "su $U sh -c"; do
    [ "$($s 'id -u' </dev/null 2>/dev/null)" = "$U" ] || continue
    [ "$($s "$P/bin/bash $B/.guard-run.sh test" </dev/null 2>/dev/null)" = ok ] || continue
    how=$s; break; done
  if [ -n "$how" ]; then note 'Termux was closed by Android; the agent is started again'
    $how "$P/bin/bash $B/.guard-run.sh" </dev/null >/dev/null 2>&1 &
    sleep "${W:-40}"; up && continue; fi
  [ -f "$P/etc/profile.d/deng-auto.sh" ] && [ ! -f "$B/../.deng/noauto" ] || continue
  note 'Termux was closed by Android; Termux is opened again'
  am force-stop com.termux; sleep 2; am start -n com.termux/com.termux.app.TermuxActivity >/dev/null 2>&1; sleep "${W:-40}"
done
EOS
  root "S=''; command -v setsid >/dev/null 2>&1 && S=setsid; \$S nohup /system/bin/sh '$G' '$(id -u)' '$BASE' '${PREFIX:-/data/data/com.termux/files/usr}' </dev/null >/dev/null 2>&1 &" >/dev/null 2>&1; }

# ---------- status ----------
# Reports phone totals AND a per-clone list so the site can control each clone.
# Per clone: ingame / idle / joining / rejoining / dc / standby (same six words as the website). "ingame" comes from the heartbeat file
# the code616 Lua writes every 5s while the clone is really inside a server.
HB_REL='files/gloop/external/Workspace/code616_hb.txt'
# Timing settings as they are on this cloud phone right now (shown and edited on the website too).
cfg_num(){ local v; v=$(cfg_get "$1"); [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v" || printf '%s' "$2"; }
# "Open DENG when Termux opens": the Termux hook is installed and not switched off (same switch as in the DENG menu)
open_deng_on(){ [ -f "${PREFIX:-/data/data/com.termux/files/usr}/etc/profile.d/deng-auto.sh" ] && [ ! -f "$HOME/.deng/noauto" ] && echo 1 || echo 0; }
probe_cfg(){ printf '{"delay":%s,"interval":%s,"cols":%s,"key_wait":%s,"hb":%s,"hb_stale":%s,"mindp":%s,"autostart":%s,"opendeng":%s,"orient":%s,"idle_rj":%s,"lite":%s,"lite3d":%s,"inv":%s,"autops":%s,"autokey":%s,"float":%s}' \
  "$(cfg_num DELAY 25)" "$(cfg_num INTERVAL 20)" "$(cfg_num COLS 0)" "$(cfg_num KEY_WAIT 20)" "$(cfg_num HB 1)" "$(cfg_num HB_STALE 120)" "$(cfg_num MINDP 96)" "$(cfg_num AUTOSTART 0)" "$(open_deng_on)" "$(cfg_num ORIENT 0)" "$(cfg_num IDLE_RJ 0)" "$(cfg_num LITE 1)" "$(cfg_num LITE3D 0)" "$(cfg_num INV 1)" "$(cfg_num AUTOPS 0)" "$(cfg_num AUTOKEY 1)" "$(float_on && echo 1 || echo 0)"; }
set_num(){ # payload key CFGKEY min max
  local v; v=$(jq -r --arg k "$2" '.[$k] // empty' <<<"$1"); [[ "$v" =~ ^[0-9]{1,4}$ ]] && [ "$v" -ge "$4" ] && [ "$v" -le "$5" ] && cfg_set "$3" "$v"; return 0; }
# true while the code616 rejoin monitor runs (Auto-Rejoin on); the website counts uptime only while it does
mon_on(){ local p; p=$(cat "$HOME/.code616/monitor.lock/pid" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null && echo true || echo false; }
SQL_TRIED=""; declare -A SIGNED_V=() SIGNED_T=() DOORJ_V=() DOORJ_T=()
# v1.9.7: signed_now sets SIGNED_R and does the work; clone_signed prints it. The status report calls signed_now itself:
# inside $( ) the remembered answer was thrown away each time, so every report asked every clone again (one root call
# and one jq per clone per round, most of the per-clone time measured on 34 phones). $2 = how old an answer may be.
clone_signed(){ signed_now "$1"; echo "$SIGNED_R"; }
signed_now(){ # true only if this clone is NATIVELY logged in — the app decides that from appStorage (a real
  # Username), NOT the WebView cookie jar, which can keep a stale .ROBLOSECURITY after logout. A logged-out
  # clone has CredentialValue and no Username, so it correctly reads as empty (a valid Quick Sign-in target). ~90s cache.
  # Never use WebViewCookieHandlerNativeStorage.xml as proof: cookie_restore writes it itself before launch (v1.7.0 did, and
  # called every failed sign-in a success).
  local p="$1" nowt=''; printf -v nowt '%(%s)T' -1 2>/dev/null; [[ "$nowt" =~ ^[0-9]+$ ]] || nowt=$(date +%s)   # the shell's own clock (v1.9.8)
  [ -n "${SIGNED_T[$p]:-}" ] && [ $((nowt - SIGNED_T[$p])) -lt "${2:-90}" ] && { SIGNED_R=${SIGNED_V[$p]:-false}; return; }
  local f="/data/data/$p/files/appData/LocalStorage/appStorage.json" r=false un
  un=$(root "cat '$f' 2>/dev/null" 2>/dev/null | jq -r '.Username // empty' 2>/dev/null)
  [ -n "$un" ] && r=true
  # the account this clone has, so a sign-in after a reinstall puts the same one back
  if [[ "$un" =~ ^[A-Za-z0-9_]{3,20}$ ]] && [ "$(cat "$BASE/.acct/$p" 2>/dev/null)" != "$un" ]; then mkdir -p "$BASE/.acct"; printf '%s' "$un" > "$BASE/.acct/$p"; fi
  SIGNED_V[$p]=$r; SIGNED_T[$p]=$nowt; SIGNED_R=$r
}
# Optimize Device + RAM Protection. Two modes via cfg RAMX (1 = extreme, default; 0 = normal):
#   normal  — animations off, kill cached background apps; clones pinned at oom_score_adj -800 (strongly protected, but the
#             system can still reclaim in a true emergency). Keeps the phone healthy.
#   extreme — all of the above, plus drop the page cache on Start to free RAM, and pin clones at -1000 (the kernel kills
#             everything else before a clone). Max clones-alive for a dedicated farming phone; tighter on the system.
# Lynx is non-root and can only hint (onTrimMemory/importance) — we set oom directly, so our protection is real, not a wish.
optimize_device(){ local x; x=$(cfg_num RAMX 1)
  # Kill background apps to free RAM, but SPARE Termux and the selected clones (plain 'am kill-all' kills the clones too,
  # since they sit in the background). We only touch third-party apps (pm -3), never system services.
  local p keep=" com.termux "
  for p in "${APPS[@]}" "${PICKED[@]}"; do [ -n "$p" ] && keep+="$p "; done
  root "settings put global window_animation_scale 0 2>/dev/null; settings put global transition_animation_scale 0 2>/dev/null; settings put global animator_duration_scale 0 2>/dev/null
        for p in \$(cmd package list packages -3 2>/dev/null | sed 's/^package://'); do case \"$keep\" in *\" \$p \"*) continue;; esac; pidof \"\$p\" >/dev/null 2>&1 && am kill \"\$p\" 2>/dev/null; done
        $([ "$x" = 1 ] && echo 'sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null;') true" >/dev/null 2>&1; }
ram_protect_all(){ local now p pid oom stamp="$BASE/.ramprot"; now=$(date +%s)
  # Only protect clones that are MEANT to be alive. With the monitor off (after a Stop) nothing should be running, so we
  # protect nothing and let the low-memory killer reclaim any leftover a background service respawned — that stray clone
  # was being pinned un-killable before, which is the "Stop, but apps still in RAM" bug.
  [ "$(mon_on)" = true ] || return 0
  [ -f "$stamp" ] && [ $((now - $(cat "$stamp" 2>/dev/null || echo 0))) -lt 60 ] && return 0
  printf '%s' "$now" > "$stamp" 2>/dev/null
  [ "$(cfg_num RAMX 1)" = 1 ] && oom=-1000 || oom=-800
  for p in "${APPS[@]}"; do nolua "$p" && continue; [ -f "$OFFD/$p" ] && continue   # stopped by hand: leave it reclaimable
    for pid in $(root "pidof '$p'" 2>/dev/null); do [[ "$pid" =~ ^[0-9]+$ ]] && root "echo $oom > /proc/$pid/oom_score_adj 2>/dev/null; true" >/dev/null 2>&1; done
  done; }
# Stop pressed: hand the RAM back now instead of waiting for the system. Un-pin the clones we protected, kill any
# background copy a persistent service left behind, and drop the page cache. $1 = one clone, empty = all.
ram_release(){ local list=() p pid; if [ -n "${1:-}" ]; then list=("$1"); else list=("${APPS[@]}"); fi
  for p in "${list[@]}"; do nolua "$p" && continue
    for pid in $(root "pidof '$p'" 2>/dev/null); do [[ "$pid" =~ ^[0-9]+$ ]] && root "echo 200 > /proc/$pid/oom_score_adj 2>/dev/null; true" >/dev/null 2>&1; done
    root "am kill $(fsu "$p")'$p' 2>/dev/null; true" >/dev/null 2>&1   # background-only kill: a mop-up after force-stop
  done
  rm -f "$BASE/.ramprot" 2>/dev/null
  root "sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; true" >/dev/null 2>&1; }
# one clone's values (one line, 18 fields split by the unit separator) -> its entry in the report; same keys in the same
# order as the per-clone packing it replaces (v1.9.6)
ITEM_JQ='split("\u001f") as $r | {pkg:$r[0],name:$r[1],user:$r[2],running:($r[3]=="1"),state:$r[4],ex:$r[5],exn:$r[6],off:($r[7]=="1"),signed:($r[9]|fromjson),door:$r[10]} + (if $r[16]=="1" then {own:true} else {} end) + (if $r[8]=="1" then {hold:true} else {} end) + (if ($r[11]//"") != "" then {place:$r[11]} else {} end) + (if ($r[12]//"") != "" then {job:$r[12]} else {} end) + (if ($r[13]//"") != "" then {np:($r[13]|tonumber)} else {} end) + (if ($r[14]//"") != "" then {mp:($r[14]|tonumber)} else {} end) + (if ($r[15]//"") != "" then {priv:($r[15]=="1")} else {} end) + (if ($r[17]//"") != "" then {step:$r[17]} else {} end)'
probe_status(){
  local hl=''
  # v1.9.4: where the time of building this report goes (ms), written to .pt for the main round to send along:
  # preparing, listing what to ask, the one system question, the per-clone work (and inside it: packing each clone's
  # entry), the phone's own numbers, the rest. Marks from the shell's clock only, so measuring costs nothing.
  local PT0=${EPOCHREALTIME/[.,]/} PT1='' PT2='' PT3='' PT4='' PT5='' PT6='' PTA='' PTJ=0
  # v1.9.5: the main round has just listed the clones and knows their executors (it sets PS_PREP=1), so that is not done
  # again here: measured on 35 phones it was 2.2 s of every report. Any other caller still gets both.
  [ "${PS_PREP:-0}" = 1 ] || { load_apps; exec_map; }
  ram_protect_all   # keep the clones safe from the low-memory killer; self-throttles, so calling it each heartbeat is fine
  PT1=${EPOCHREALTIME/[.,]/}
  local total=${#APPS[@]} run=0 list='' item='' now pkg r mt w x y st age raw ui oom kb of ot ps idl
  local rec v b_run b_off b_hold b_own sgn dor hbon; local -a recs=()
  hbon=$(cfg_num HB 1)   # v1.9.7: read once, not once per clone
  # when the phone last started: a clone whose last sign of life is older than that was never opened since,
  # even if Android started its process in the background after the reboot
  now=$(date +%s); ui=$(( now - $(cut -d. -f1 /proc/uptime 2>/dev/null || echo "$now") ))
  # per clone: running? Android's ranking of it (oom_score_adj: 0-200 shown on screen, 900+ cached in the background)
  # and its heartbeat file '<ok|dc> <time> [start]'
  # Delta keeps the heartbeat inside each clone; Arceus X clones share one folder, so each writes code616_hb_<user>.txt there.
  local rs one='' u
  rs='BT=$(sed -n "s/^btime //p" /proc/stat)
one(){ f=$F; [ -n "$A" ] && f=$(IFS="|"; for a in $A; do find "$a" "$a/Workspace" "$a/workspace" -maxdepth 1 -iname "$N" 2>/dev/null; done | while IFS= read -r x; do echo "$(stat -c %Y "$x") $x"; done | sort -rn | head -1 | cut -d" " -f2-); r=0; o=-; k=-; s=-
  i=$(pidof $P 2>/dev/null | cut -d" " -f1)
  [ -n "$i" ] && { r=1; o=$(cat /proc/$i/oom_score_adj 2>/dev/null || echo -); k=$(sed -n "s/^VmRSS:[^0-9]*\([0-9]*\).*/\1/p" /proc/$i/status 2>/dev/null)
    t=$(sed "s/^.*) //" /proc/$i/stat 2>/dev/null | cut -d" " -f20); [ -n "$BT" ] && [ -n "$t" ] && s=$((BT + t / 100)); }   # real start: boot time + start ticks (the /proc folder time is not the start)
  if [ -n "$f" ] && [ -f "$f" ]; then echo "$P $r $o ${k:--} ${s:--} $(stat -c %Y "$f") $(head -c 240 "$f" | tr -d "\n")"; else echo "$P $r $o ${k:--} ${s:--} - -"; fi; }
'
  local sdir arxc=0 sdc=0 pk2
  for pk2 in "${APPS[@]}"; do case "${EXE[$pk2]:-}" in arceus) arxc=$((arxc+1));; sdelta) sdc=$((sdc+1));; esac; done
  for pkg in "${APPS[@]}"; do u=${RBX[$pkg]:-}; [ -n "$u" ] || u=$(user_of "$pkg"); sdir=''
    # shared folders: one file per Roblox user. Arceus X: every folder it has (one shared, or one per clone)
    case "${EXE[$pkg]:-}" in arceus) sdir=${ARX_LIST:-$ARX_DIR};; sdelta) sdir=$SD_DIR;; esac
    if [ -n "$sdir" ] && [[ "$u" =~ ^[A-Za-z0-9_]{3,20}$ ]]; then one+="P=$pkg F= A='$sdir' N=code616_hb_$u.txt; one
"
    elif [ -n "$sdir" ] && { [ "$ARX_N" -gt 1 ] || { [ "${EXE[$pkg]}" = arceus ] && [ "$arxc" -gt 1 ]; } || { [ "${EXE[$pkg]}" = sdelta ] && [ "$sdc" -gt 1 ]; }; }; then one+="P=$pkg F=/nonexistent A= N=; one
"   # a shared folder (Arceus X or shared Delta) with no user name yet and more than one clone on it: the generic
    # code616_hb.txt is written by whichever clone's reader runs, so it can't be told from another clone's — none is used,
    # and the clone is judged by its own state (one sitting on the login screen then reads as joining then signed-out)
    elif [ -n "$sdir" ]; then one+="P=$pkg F= A='$sdir' N=code616_hb.txt; one
"   # username unknown: the shared file (exact when one clone uses that folder)
    else one+="P=$pkg F=/storage/emulated/0/Android/data/$pkg/$HB_REL A= N=; one
"; fi
  done
  PT2=${EPOCHREALTIME/[.,]/}
  raw=$(root "$rs$one" 2>/dev/null)
  PT3=${EPOCHREALTIME/[.,]/}
  # idle shows after the same minutes the tool rejoins at, or 15 minutes when that is off
  idl=$(cfg_num IDLE_RJ 0); [ "$idl" -gt 0 ] && idl=$((idl*60)) || idl=300
  local mon; mon=$(mon_on)
  while read -r pkg r oom kb ps mt w _t x y pk pv rest; do
    [ -n "$pkg" ] || continue
    # A heartbeat written before this process started belongs to an older session (the clone was closed since): ignore it.
    [[ "$mt" =~ ^[0-9]+$ && "$ps" =~ ^[0-9]+$ ]] && [ "$mt" -lt "$ps" ] && mt=- w=-
    # No (current) heartbeat: a process cached in the background (900+) and small (Roblox not loaded, under 250 MB) is a
    # closed clone that Android restarted on its own, unless DENG opened this very process (a minimised clone stays running).
    if [ "$r" = 1 ] && [ "$mt" = - ] && [[ "$oom" =~ ^[0-9]+$ && "$kb" =~ ^[0-9]+$ ]] && [ "$oom" -ge 900 ] && [ "$kb" -lt 256000 ]; then
      of="${C616_CFG%/*}/opened/$pkg"; ot=$(stat -c %Y "$of" 2>/dev/null || echo 0)
      { [ "$ot" -ge "$ui" ] && { ! [[ "$ps" =~ ^[0-9]+$ ]] || [ "$ot" -ge $((ps-120)) ]; }; } || r=0
    fi
    [ "$r" = 1 ] && [[ "$mt" =~ ^[0-9]+$ ]] && [ "$mt" -lt "$ui" ] && r=0   # last sign of life is from before the reboot
    # The five states, same words as the website: ingame / idle / joining / dc / standby. No guessing: with the heartbeat
    # on, an open clone is "joining" until its own heartbeat (Delta: in its folder; Arceus X: code616_hb_<user>.txt) confirms.
    if [ "$r" != 1 ]; then st=standby
    # no guessing: with the heartbeat on, an open clone (Delta or Arceus X) is "joining" until its own heartbeat says
    # it is in the game; only with the heartbeat turned off (no game signal at all) does an open clone count as "ingame"
    else run=$((run+1)); [ "$hbon" = 1 ] && st=joining || st=ingame
      if [[ "$mt" =~ ^[0-9]+$ ]]; then age=$((now-mt))
        if [ "$w" = dc ]; then st=dc
        elif [ "${x:-}" = start ]; then [ $age -lt 600 ] && st=joining
        elif [ "$w" = load ]; then [ $age -lt 600 ] && st=joining || st=dc   # inside the game's loading screen; 10 min there = stuck
        elif [ "$w" = tp ]; then [ $age -lt 600 ] && st=joining || st=dc     # moving to another server
        elif [ "$w" = ok ] && [ $age -le 120 ]; then st=ingame
          [ "${x:-}" = act ] && [[ "${y:-}" =~ ^[0-9]+$ ]] && [ "$y" -ge "$idl" ] && st=idle   # in the game, no sign of activity
        elif [ "$w" = ok ]; then st=dc; fi   # heartbeat stopped: frozen / not responding
      else
        # Running but NO heartbeat file at all. The executor has not attached (not installed, not logged in, or not
        # injecting). For the first few minutes this is normal loading (keep "joining"); after 5 minutes with zero game
        # signal the clone is stuck, so show Disconnected instead of a hopeful "Joining" that never becomes In game.
        # A clone with NO executor DENG knows (no Delta / Arceus X folder) can never write a heartbeat, so a missing one
        # says nothing about the game: it is shown by its process, like with the heartbeat off (users saw "Disconnected"
        # on com.roblox.* clones that were playing fine with an executor DENG does not support).
        if [ -z "${EXE[$pkg]:-}" ]; then st=ingame
        else [[ "$ps" =~ ^[0-9]+$ ]] && [ $((now-ps)) -gt 300 ] && st=dc; fi
      fi
    fi
    # Captcha: a running clone that never gets into the game may be sitting on a Roblox captcha. Only checked while it is
    # NOT in game (joining / disconnected), at most once a minute; a clone in game is never marked.
    if [ "$r" = 1 ] && { [ "$st" = joining ] || [ "$st" = dc ]; }; then
      if cap_check "$pkg" "$ps"; then st=captcha; fi
    elif [ -e "$CAPD/$pkg" ]; then rm -f "$CAPD/$pkg" "$CAPD/$pkg.ev" 2>/dev/null; fi   # in game / closed: forget it
    # Facelock: a running clone stuck out of the game (joining / disconnected) may be held at the age-verification wall.
    # Checked only while NOT in game and only if it was not a captcha; an in-game clone is never marked.
    if [ "$r" = 1 ] && [ "$st" != captcha ] && { [ "$st" = joining ] || [ "$st" = dc ]; }; then
      if face_check "$pkg" "$ps"; then st=facelock; [ "$(cat "$FACED/$pkg.kind" 2>/dev/null)" = ban ] && st=banned; fi
    elif [ -e "$FACED/$pkg" ]; then rm -f "$FACED/$pkg" "$FACED/$pkg.ev" "$FACED/$pkg.kind" "$FACED/$pkg.ask" 2>/dev/null; fi
    # Signed out (honesty): a running clone that never got a native login can't join — it's sitting on Roblox's sign-in
    # screen. Don't keep calling that "Joining" (which never becomes "In game") and misleading the dashboard. Once it's
    # been open long enough that a real sign-in would already show (150s) and it's still not signed in, and it isn't a
    # captcha/facelock wall, mark it signed-out so the website matches what's on the phone. In-game clones are signed in,
    # so this only ever fires on joining/disconnected.
    if [ "$r" = 1 ] && { [ "$st" = joining ] || [ "$st" = dc ] || { [ "$st" = ingame ] && ! [[ "$mt" =~ ^[0-9]+$ ]]; }; }; then
      # the last case: "In game" came only from the no-heartbeat default, so confirm a real native login before trusting it
      of="${C616_CFG%/*}/opened/$pkg"; ot=$(stat -c %Y "$of" 2>/dev/null || echo 0)
      [ "$ot" -gt 0 ] && [ $((now-ot)) -gt 150 ] && { signed_now "$pkg" 20; [ "$SIGNED_R" != true ]; } && st=signout
    fi
    # Opening: the Roblox app itself is still launching — its process started moments ago. This is a distinct phase from
    # Joining, which is loading INTO the map once the app is already up. The first ~30s of a fresh process, while it's
    # still "joining". During a rejoin the app also relaunches, so it reads Opening for ~30s, then Rejoining (below).
    if [ "$r" = 1 ] && [ "$st" = joining ] && [[ "$ps" =~ ^[0-9]+$ ]] && [ $((now-ps)) -lt 30 ]; then st=opening; fi
    # Rejoining: the monitor (or the website's rejoin button) is bringing back a clone that was in the game and dropped,
    # crashed or was closed. Its marker ~/.code616/rj/<pkg> is written when it decides to rejoin and cleared once back in game.
    of="$RJD/$pkg"
    if [ -f "$of" ]; then ot=$(stat -c %Y "$of" 2>/dev/null || echo 0)
      # Clear the marker only once the clone is genuinely back: stopped by hand, stuck too long (15 min), or in game for
      # a while. A fresh marker (<25s) is kept even if the heartbeat still reads in-game, because the monitor writes it a
      # few seconds BEFORE it closes the clone (it waits a moment to be sure); otherwise the bring-back would flash
      # "Joining" instead of "Rejoining" for an in-game clone that is being rejoined (e.g. after being idle).
      if [ -f "$OFFD/$pkg" ] || [ $((now-ot)) -gt 900 ] || { [ $((now-ot)) -gt 25 ] && { [ "$st" = ingame ] || [ "$st" = idle ]; }; }; then rm -f "$of"
      elif [ "$st" = joining ] || [ "$st" = ingame ] || [ "$st" = idle ] || { [ "$st" = standby ] && [ "$mon" = true ]; }; then st=rejoining; fi
    fi
    # Clearing cache: DENG closed this clone and is emptying Roblox's cache before it opens again (marker ~/.code616/cc/<pkg>)
    of="${C616_CFG%/*}/cc/$pkg"; [ -f "$of" ] && [ $((now - $(stat -c %Y "$of" 2>/dev/null || echo 0))) -lt 120 ] && st=clearing
    # preparing / waiting its turn / cookie going in: only for the website, the rest of the agent keeps the plain state
    local bst=$st; step_of "$pkg" "$st" "$r" "$ps"; [ -z "$STEP_ST" ] || st=$STEP_ST
    # the map the clone is in (its heartbeat says so while in the game); kept while it loads or moves server
    if [ "$r" != 1 ]; then unset "PLACE[$pkg]"; elif [ "$pk" = p ] && [[ "$pv" =~ ^[0-9]{3,20}$ ]]; then PLACE[$pkg]=$pv; fi
    # which server instance it is in (j), players there (n), server max (m), private server (s): tool v0.2.8+ heartbeat.
    # Only from a live in-game heartbeat; anything else clears them so a closed clone never reports an old server.
    local sj='' sn='' sm='' ss=''
    if [ "$r" = 1 ] && [ "$w" = ok ] && [ "$st" != dc ]; then
      local -a hv; read -r -a hv <<<"${rest:-}"; local hi
      for ((hi=0; hi+1<${#hv[@]}; hi+=2)); do case "${hv[hi]}" in j) sj=${hv[hi+1]};; n) sn=${hv[hi+1]};; m) sm=${hv[hi+1]};; s) ss=${hv[hi+1]};; esac; done
      [[ "$sj" =~ ^[A-Fa-f0-9-]{8,64}$ ]] || sj=''; [[ "$sn" =~ ^[0-9]{1,4}$ ]] || sn=''; [[ "$sm" =~ ^[0-9]{1,4}$ ]] || sm=''; [[ "$ss" =~ ^[01]$ ]] || ss=''
    fi
    local exn='' exr="${EXE[$pkg]:-}"; case "$exr" in delta) exn='Delta';; sdelta) exn="${SD_NAME:-Delta}"; exr=delta;; arceus) exn="${ARX_NAME:-Arceus X}";; esac
    nolua "$pkg" && exn='Roblox'   # the plain Roblox app: watched by its app only   # name on the sticker (the real executor); shared Delta reports as delta
    hl+="$pkg $bst $r ${ps:--} ${mt:--}"$'\n'   # health file: read by Get-key / key push (other processes)
    # v1.9.6: the entry is no longer packed here (one program start per clone: 0.3 s each, measured on 34 phones). Its
    # values are kept as one line and all clones are packed together after the loop.
    b_run=0; [ "$r" = 1 ] && b_run=1; b_off=0; [ -f "$OFFD/$pkg" ] && b_off=1
    b_hold=0; [ -f "${C616_CFG%/*}/hold/$pkg" ] && [ "$mon" = true ] && b_hold=1
    b_own=0; [ "$exr" = arceus ] && [ "$ARX_N" -gt 1 ] && b_own=1
    signed_now "$pkg" 20; sgn=$SIGNED_R
    if [ -f "$BASE/door/orig/$pkg.apk" ] || [ -f "$BASE/door/ready/$pkg" ]; then dor=$(door_field "$pkg"); else dor=none; fi   # door_field's own first answer, without starting a process for it
    rec=''; for v in "$pkg" "${pkg##*.}" "${RBX[$pkg]:-}" "$b_run" "$st" "$exr" "$exn" "$b_off" "$b_hold" "$sgn" "$dor" "${PLACE[$pkg]:-}" "$sj" "$sn" "$sm" "$ss" "$b_own" "$STEP_X"; do
      v=${v//[$'\n\r\037']/ }; rec+="$v"$'\037'; done
    recs+=("${rec%$'\037'}")
  done <<< "$raw"
  # every clone's entry in one go; if that fails for any reason, one at a time, so one bad clone is left out and never
  # the whole report (as before v1.9.6)
  PTA=${EPOCHREALTIME/[.,]/}
  if [ ${#recs[@]} -gt 0 ]; then
    item=$(printf '%s\n' "${recs[@]}" | jq -Rnc "[inputs | ($ITEM_JQ)]" 2>/dev/null)   # any bad clone makes this come out empty
    if [ "${item:0:2}" = '[{' ] && [ "${item: -2}" = '}]' ]; then list=${item#[}; list=${list%]}
    else list=''; for rec in "${recs[@]}"; do item=$(printf '%s\n' "$rec" | jq -Rc "$ITEM_JQ" 2>/dev/null); [ -z "$item" ] || list+="$item,"; done; fi
  fi
  case "$PTA${EPOCHREALTIME/[.,]/}" in ''|*[!0-9]*) ;; *) PTJ=$(( ${EPOCHREALTIME/[.,]/} - PTA ));; esac
  PT4=${EPOCHREALTIME/[.,]/}
  printf '%s' "${hl:-}" > "$BASE/.health.$$" 2>/dev/null && mv -f "$BASE/.health.$$" "$BASE/.health" 2>/dev/null
  [ -n "${BOOT_AT:-}" ] || BOOT_AT=$(boot_at)   # read once: it cannot change while this agent runs
  local psys; psys=$(sys_cached); PT5=${EPOCHREALTIME/[.,]/}
  jq -nc --argjson c "$total" --argjson r "$run" --argjson d "$((total-run))" \
    --argjson list "[${list%,}]" --argjson sys "$psys" --argjson key "$KEYINFO" --arg ver "$AGENT_VERSION" --arg verl "${AGENT_LABEL:-}" --arg tooll "$(tool_label)" --argjson cfg "$(probe_cfg)" --argjson pk "$(pk_json)" --argjson scr "$SCRX" --arg tool "$(tool_ver)" --argjson arev "${APPLIED_REV:--1}" --argjson mon "$mon" --argjson trips "$(trips_json)" --argjson rjs "$(rjs_json)" --arg keyage "$(key_age)" --arg boot "${BOOT_AT:-}" '{clones:$c,running:$r,dead:$d,list:$list,sys:$sys,key:$key,ver:$ver,verl:$verl,tool:$tool,tooll:$tooll,cfg:$cfg,pk:$pk,scr:$scr,arev:$arev,mon:$mon,trips:$trips,rjs:$rjs} + (if $keyage != "" then {keyage:($keyage|tonumber)} else {} end) + (if ($boot|test("^[0-9]+$")) then {boot:($boot|tonumber),bootv:2} else {} end)'
  PT6=${EPOCHREALTIME/[.,]/}
  case "$PT0$PT1$PT2$PT3$PT4$PT5$PT6" in ''|*[!0-9]*) ;; *) [ -n "$PT0" ] && [ -n "$PT1" ] && [ -n "$PT2" ] && [ -n "$PT3" ] && [ -n "$PT4" ] && [ -n "$PT5" ] && [ -n "$PT6" ] &&
    printf '%s' "$(( (PT1-PT0)/1000 )),$(( (PT2-PT1)/1000 )),$(( (PT3-PT2)/1000 )),$(( (PT4-PT3)/1000 )),$(( PTJ/1000 )),$(( (PT5-PT4)/1000 )),$(( (PT6-PT5)/1000 )),$total" > "$BASE/.pt" 2>/dev/null;; esac
  return 0
}
# Safety-net stops written by the monitor (~/.code616/trip/*.json): sent with every heartbeat for 2 hours, the website
# tells the owner once (it remembers which ones it has seen).
# every rejoin of the last hour, for "Rejoins today": the monitor's own list (~/.code616/rjlog/<pkg>: time|why) and the ones
# asked for with the website's Rejoin button. The website keeps each (clone, time) once.
rj_note(){ local f="$BASE/.rjman"; { [ -f "$f" ] && awk -v t=$(( $(date +%s) - 3600 )) '$2>=t' "$f"; printf '%s %s\n' "$1" "$(date +%s)"; } > "$f.$BASHPID" 2>/dev/null && mv -f "$f.$BASHPID" "$f" 2>/dev/null; true; }
rjs_json(){ local t=$(( $(date +%s) - 3600 )) f
  { for f in "${C616_CFG%/*}"/rjlog/*; do case "$f" in *.tmp|*'*') continue;; esac; [ -f "$f" ] && awk -F'|' -v p="${f##*/}" '{print p, $1}' "$f"; done; [ -f "$BASE/.rjman" ] && cat "$BASE/.rjman"; } 2>/dev/null \
    | awk -v t="$t" 'NF==2 && $1 ~ /^[A-Za-z0-9._]+$/ && $2 ~ /^[0-9]+$/ && $2>=t {printf "%s[\"%s\",%s]", (n++?",":"["), $1, $2; if (n>=200) exit} END{print (n?"]":"[]")}'; }
trips_json(){ local d="${C616_CFG%/*}/trip" f out='' now; now=$(date +%s); [ -d "$d" ] || { echo '[]'; return; }
  for f in "$d"/*.json; do [ -f "$f" ] || continue
    if [ $((now - $(stat -c %Y "$f" 2>/dev/null || echo 0))) -gt 7200 ]; then rm -f "$f"; continue; fi
    jq -ce . "$f" >/dev/null 2>&1 && out+="$(jq -c . "$f"),"; done; echo "[${out%,}]"; }
# When this phone last started (seconds, by the phone's own clock), sent with every heartbeat: the website tells a phone
# that restarted (its runs ended) from one whose reports only stopped for a while (its clones kept running: their runs go
# on). Many cloud phones are containers: the kernel's boot time is their host's and never moves when the phone itself
# restarts (the owner's, Dec 28: "phone up 479h" right after a restart). So the reading is the kernel's boot time plus
# how long after it Android's system_server started (ticks, 100 a second): that moves on a real restart, a container
# restart and an Android restart alike, and every one of those closes all clones. Empty when either part cannot be read:
# the website then goes without it, never with half a reading.
boot_at(){ local nb='' st=''
  nb=$(sed -n 's/^btime //p' /proc/stat 2>/dev/null); [[ "$nb" =~ ^[0-9]+$ ]] || return 0
  st=$(root 'cat /proc/$(pidof system_server | cut -d" " -f1)/stat' 2>/dev/null | sed 's/.*) //' | awk '{print $20}')
  [[ "$st" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$(( nb + st / 100 ))"; }
# CPU % (1-second sample of /proc/stat), RAM and /data storage in MB. Any value that
# can't be read is sent as null so the site shows "—" instead of a wrong number.
# The phone's own numbers (processor, memory, storage) are slow data: they took 1.7 s of every report, 1 s of it the
# pause that samples the processor. Since v1.9.5 the main round has them measured in the background about every half
# minute (sys_refresh) and the report reads the last answer (sys_cached). With no answer under 3 minutes old, e.g. on the
# very first report, they are measured on the spot as before.
sys_refresh(){ ( local t="$BASE/.sys.${BASHPID:-$$}" o; o=$(probe_sys 2>/dev/null); case "$o" in '{"cpu"'*) printf '%s' "$o" > "$t" 2>/dev/null && mv -f "$t" "$BASE/.sys" 2>/dev/null;; esac ) >/dev/null 2>&1 & }
sys_cached(){ local f="$BASE/.sys" o=''
  if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )) -lt 180 ]; then o=$(cat "$f" 2>/dev/null); fi
  case "$o" in '{"cpu"'*'}') printf '%s' "$o";; *) probe_sys;; esac; }
probe_sys(){
  local a b cpu=null cores ram_t=null ram_a=null dk=null
  a=$(root 'head -1 /proc/stat' 2>/dev/null); sleep 1; b=$(root 'head -1 /proc/stat' 2>/dev/null)
  if [ -n "$a" ] && [ -n "$b" ]; then
    cpu=$(printf '%s\n%s\n' "$a" "$b" | awk '{i=$5+$6; t=0; for(k=2;k<=NF;k++) t+=$k; if(NR==1){i1=i;t1=t}else{dt=t-t1; if(dt>0) printf "%d", (dt-(i-i1))*100/dt; else print "null"}}')
    [ -n "$cpu" ] || cpu=null
  fi
  cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null); [ "${cores:-0}" -gt 0 ] 2>/dev/null || cores=null
  ram_t=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null); [ -n "$ram_t" ] || ram_t=null
  ram_a=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null); [ -n "$ram_a" ] || ram_a=null
  dk=$(root 'df -kP /data 2>/dev/null || df -k /data' 2>/dev/null | awk 'NR>1 && $2 ~ /^[0-9]+$/ {printf "[%d,%d]", $2/1024, $3/1024; exit}'); [ -n "$dk" ] || dk='[null,null]'
  [ -n "${OS_VER:-}" ] || OS_VER=$(getprop ro.build.version.release 2>/dev/null)   # Android version, e.g. "12" — never changes, read once
  jq -nc --argjson cpu "$cpu" --argjson cores "$cores" --argjson rt "$ram_t" --argjson ra "$ram_a" --argjson dk "$dk" --arg os "${OS_VER:-}" \
    '{cpu:$cpu,cores:$cores,ram_total:$rt,ram_used:(if $rt!=null and $ra!=null then $rt-$ra else null end),disk_total:$dk[0],disk_used:$dk[1]} + (if $os != "" then {os:$os} else {} end)' 2>/dev/null \
    || printf '{}'
}

# ---------- what a Start is doing with each clone ----------
# The long steps before a clone opens are written to small files, so the website shows them instead of a stuck "Starting":
#   step/<pkg>   "prep <pid> <since> <from%> <to%> <seconds expected>" | "cookie <pid>" | "fail <time>"
#   step/q/<pkg> "<pid> <2/3>" (its place in this Start)
# A step only counts while the process that wrote it lives, so a killed Start never leaves one behind.
STEPD="$BASE/step"
step_put(){ local p="$1"; shift; mkdir -p "$STEPD" && printf '%s\n' "$*" > "$STEPD/.$p.t" && mv -f "$STEPD/.$p.t" "$STEPD/$p"; }
step_off(){ rm -f "$STEPD/$1" "$STEPD/ps/$1"; }
# pkg name from to seconds: the next part of preparing a clone. How long each part took is kept, so the % fits this phone.
step_prep(){ local now d; now=$(date +%s)
  # learn how long a steady step took, for a better total next time (NOT "tools": that is a one-time package install,
  # not a cost every clone pays, so folding it in would make later estimates far too slow)
  if [ -n "${STEP_K:-}" ] && [ "$STEP_K" != tools ]; then d=$((now - STEP_T)); [ "$d" -ge 0 ] || d=0; [ "$d" -le 120 ] || d=120; mkdir -p "$STEPD/t" && printf '%s' "$d" > "$STEPD/t/$STEP_K"; fi
  # the first part of a new prepare: remember when it started and how long the whole thing should take, so the % is one
  # smooth climb across every part (each part still records its own time above, just for the estimate)
  if [ -z "${STEP_K:-}" ] && [ -n "$2" ]; then local tot=0 x st dd lt
    for x in tools:6 copy:3 build:14 sign:5 install:6; do st=${x%%:*}; dd=${x#*:}
      [ "$st" != tools ] && { lt=$(cat "$STEPD/t/$st" 2>/dev/null); [[ "$lt" =~ ^[0-9]+$ ]] && dd=$lt; }; tot=$((tot+dd)); done
    command -v apksigner >/dev/null 2>&1 && command -v keytool >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || tot=$((tot+90))   # first clone ever: the package install is slow
    mkdir -p "$STEPD/ps"; printf '%s %s' "$now" "$tot" > "$STEPD/ps/$1"; fi
  STEP_K="$2"; STEP_T=$now; [ -n "$2" ] || { rm -f "$STEPD/ps/$1" 2>/dev/null; return 0; }
  step_put "$1" prep "$BASHPID" "$now"; }
# a smooth, always-moving 1..99% for "Preparing": elapsed vs the expected total, easing toward 99 and never stalling on
# one number for long (an overrunning step keeps nudging it up instead of freezing it at a band ceiling)
prep_pct(){ local ps start tot e; ps=$(cat "$STEPD/ps/$1" 2>/dev/null); start=${ps% *}; tot=${ps#* }
  [[ "$start" =~ ^[0-9]+$ ]] || { echo 1; return; }; [[ "$tot" =~ ^[0-9]+$ ]] && [ "$tot" -gt 0 ] || tot=30
  e=$(( $(date +%s) - start )); [ "$e" -ge 0 ] || e=0
  local pct=$(( 1 + 98 * (e * 4) / (e * 4 + tot) )); [ "$pct" -lt 99 ] || pct=99; echo "$pct"; }
# a clone being prepared is uninstalled for a few seconds: it stays in the list meanwhile
step_prepping(){ local f k='' a=''; for f in "$BASE/step"/com.*; do [ -f "$f" ] || continue; read -r k a _ < "$f" 2>/dev/null; [ "$k" = prep ] && kill -0 "$a" 2>/dev/null && printf '%s\n' "${f##*/}"; done; true; }
# pkg, state so far, running -> sets STEP_ST (prep / cookie / queue / fail, or empty) and STEP_X ("45", "2/3")
step_of(){ local k='' a='' b='' c='' d='' e=''; STEP_ST=''; STEP_X=''
  [ -f "$STEPD/$1" ] && read -r k a b c d e < "$STEPD/$1" 2>/dev/null
  case "$k" in
    prep) kill -0 "$a" 2>/dev/null && { STEP_ST=prep; STEP_X=$(prep_pct "$1"); return 0; };;
    cookie) case "$2" in ingame|idle|captcha|facelock|banned) ;; *) kill -0 "$a" 2>/dev/null && { STEP_ST=cookie; return 0; };; esac;;
    fail) if [ "$3" = 1 ]; then step_off "$1"; fi;;
  esac
  [ "$2" = standby ] || { # opened by this Start (not one still open from before): its turn is over
    [ "$3" = 1 ] && start_busy && [[ "${4:-}" =~ ^[0-9]+$ ]] && [ "$4" -ge "$(stat -c %Y "$STEPD/q/$1" 2>/dev/null || echo 9999999999)" ] && rm -f "$STEPD/q/$1"; return 0; }
  if [ -f "$STEPD/q/$1" ]; then read -r a b < "$STEPD/q/$1" 2>/dev/null
    { kill -0 "$a" 2>/dev/null || start_busy; } && { STEP_ST=queue; STEP_X=$b; return 0; }; fi
  [ "$k" = fail ] && [ ! -f "$OFFD/$1" ] && STEP_ST=fail; return 0; }
q_begin(){ local p i=0 n=0 l=(); rm -rf "$STEPD/q"; mkdir -p "$STEPD/q"   # $1=1: clones that are open are closed and opened again too
  for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; [ "$1" = 1 ] || ! root "pidof '$p'" >/dev/null 2>&1 || continue; l+=("$p"); done
  n=${#l[@]}; for p in "${l[@]}"; do i=$((i+1)); printf '%s %s\n' "$BASHPID" "$i/$n" > "$STEPD/q/$p"; done; }
q_out(){ [ -f "$OFFD/$1" ] && [ ! -f "$STEPD/q/$1" ]; }   # stopped with its own ■ while it was waiting

# ---------- command execution ----------
# Before a stopped clone is (re)launched, put it back in its grid slot (same math as
# code616 Start All), so a clone the user resized doesn't come back at that size.
grid_slot(){ root "pidof '$1'" >/dev/null 2>&1 && return 0
  [ -f "$FULLD/$1" ] && { full_bounds "$1"; return 0; }   # the key-check probe opens FULL SCREEN (Delta's key screen fits)
  [ -f "$HOME/code616.sh" ] || return 0
  timeout 20 bash "$HOME/code616.sh" --grid-slot "$1" </dev/null >/dev/null 2>&1 || true; }
# Full screen for the Delta key-check probe: in a small grid tile Delta's "Welcome back" panel is clipped and the Get key
# button is off-screen, so OCR can never find it. A clone's window size is the left/top/right/bottom in its own
# <pkg>_preferences.xml, read when it opens (the same file the grid writes), so the probe gets full-screen bounds before
# it opens. Once the key is confirmed the probe is reopened into its grid slot.
FULLD="$BASE/.fullslot"
full_wh(){ local sz w h t; sz=$(root 'wm size' 2>/dev/null | grep -oE '[0-9]+x[0-9]+' | tail -1); [[ "$sz" =~ ^[0-9]+x[0-9]+$ ]] || return 1
  w=${sz%x*}; h=${sz#*x}
  case "$(cfg_num ORIENT 0)" in 1) [ "$w" -gt "$h" ] && { t=$w; w=$h; h=$t; };; 2) [ "$w" -lt "$h" ] && { t=$w; w=$h; h=$t; };; esac
  printf '%s %s' "$w" "$h"; }
full_bounds(){ local wh w h xml="/data/data/$1/shared_prefs/$1_preferences.xml"; allowed "$1" || return 1
  wh=$(full_wh) || return 1; w=${wh% *}; h=${wh#* }
  root "f='$xml'; [ -f \"\$f\" ] && grep -q 'left\" value=' \"\$f\" || exit 1; o=\$(stat -c %u:%g \"\$f\"); m=\$(stat -c %a \"\$f\")
    sed -i -e 's/left\" value=\"[^\"]*\"/left\" value=\"0\"/g' -e 's/top\" value=\"[^\"]*\"/top\" value=\"0\"/g' -e 's/right\" value=\"[^\"]*\"/right\" value=\"$w\"/g' -e 's/bottom\" value=\"[^\"]*\"/bottom\" value=\"$h\"/g' \"\$f\" && chown \$o \"\$f\" && chmod \$m \"\$f\"; restorecon \"\$f\" 2>/dev/null; true" >/dev/null 2>&1; }
# does the clone keep its own window bounds? (no file / no left-top-right-bottom: the clone always opens full screen)
has_wprefs(){ root "f='/data/data/$1/shared_prefs/$1_preferences.xml'; [ -f \"\$f\" ] && grep -q 'left\" value=' \"\$f\" && grep -q 'bottom\" value=' \"\$f\"" >/dev/null 2>&1; }
# is the clone set to open full screen? (its window prefs hold the full-screen bounds)
is_full(){ local wh w h b; wh=$(full_wh) || return 1; w=${wh% *}; h=${wh#* }
  b=$(root "grep -oE '(left|top|right|bottom)\" value=\"[0-9]+' '/data/data/$1/shared_prefs/$1_preferences.xml'" 2>/dev/null | tr -d '"' | sed 's/ value=/=/' | tr '\n' ' ')
  [ -z "$b" ] && return 0   # no window prefs at all: nothing to resize, treat as full screen
  [[ " $b" == *" left=0 "* && " $b" == *" top=0 "* && " $b" == *" right=$w "* && " $b" == *" bottom=$h "* ]]; }
# Fresh "starting" heartbeat: code616's auto-rejoin would otherwise read the previous
# session's file (old/"dc") and kill the clone while it is still loading. Keeps the
# file's owner so the game can keep writing it.
mark_starting(){ local f="$EXT_ROOT/$1/$HB_REL" d; d="${f%/*}"
  root "[ -d '$d' ] || exit 0; if [ -f '$f' ]; then printf 'ok %s start' \$(date +%s) > '$f'; else printf 'ok %s start' \$(date +%s) > '$f' && chown \$(stat -c %u:%g '$d') '$f'; fi" >/dev/null 2>&1; }
# One launch at a time across the whole phone: the monitor, the DENG agent (Start, key check, Get-key) and the menu all
# use this file, so the Launch Delay set by the user is the real gap between any two clone launches. Before, each part
# only spaced its own launches, so a clone the agent opened and one the monitor opened came a minute apart (EVO1).
# A clone that is already running (a resize, a reopen in place) is not a new launch and does not wait.
launch_gate() { # pkg
  local f="${C616_CFG%/*}/launch.last" d now last w t0; d=$(clone_delay)
  root "pidof '$1'" >/dev/null 2>&1 && return 0
  now=$(date +%s)
  [[ "${GATED_P:-}" == "$1" ]] && ((now - ${GATED_T:-0} < 90)) && return 0   # same launch, second way in (link failed -> plain open)
  t0=$now
  while :; do
    if mkdir "$f.lk" 2>/dev/null; then
      last=$(cat "$f" 2>/dev/null); [[ "$last" =~ ^[0-9]+$ ]] || last=0; now=$(date +%s)
      ((last > now)) && last=$now   # clock moved back
      w=$((last + d - now))
      if ((w <= 0 || ${NOGATE:-0} == 1 || now - t0 > d + 60)); then printf '%s' "$now" > "$f"; rmdir "$f.lk" 2>/dev/null; GATED_P=$1; GATED_T=$now; return 0; fi
      rmdir "$f.lk" 2>/dev/null; sleep $((w < 15 ? w : 15))
    else
      (( $(date +%s) - $(stat -c %Y "$f.lk" 2>/dev/null || echo 0) > 30 )) && rmdir "$f.lk" 2>/dev/null
      sleep 1
    fi
  done
}
open_one(){ allowed "$1" || return 1; launch_gate "$1"; busy_mark "$1"; hb_install "$1"; grid_slot "$1"; mark_starting "$1"; front_if_alone "$1"; cc_done "$1"
  app_open "$1" || return 1; { [ "$FRONTED" = 1 ] || home_on_top; } && raise_others "$1"; true; }
# Rejoin = close the clone, put it back in its grid slot, then open it into the server.
# Opening a link in a clone that is still running skips the grid and the window lands anywhere.
# The busy mark tells code616's monitor to leave this clone alone meanwhile (no double launch).
# A package stopped by hand (■ on the website) is marked "off": the monitor leaves it closed and its uptime pauses.
OFFD="${C616_CFG%/*}/off"
off_mark(){ mkdir -p "$OFFD" && : > "$OFFD/$1"; }
off_clear(){ rm -f "$OFFD/$1" "$RJD/$1" "$BASE/.dgkpause/$1" 2>/dev/null; true; }
RJD="${C616_CFG%/*}/rj"
rj_mark(){ mkdir -p "$RJD" && : > "$RJD/$1"; }
# every package stopped by hand: nothing left for the monitor to look after, so it is switched off (the mirror of ▶ switching it on)
all_off(){ local p; [ ${#APPS[@]} -gt 0 ] || return 1; for p in "${APPS[@]}"; do [ -f "$OFFD/$p" ] || return 1; done; return 0; }
mon_off(){ local p; rm -f "${C616_CFG%/*}/mon_want"; p=$(cat "$HOME/.code616/monitor.lock/pid" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] || return 0
  kill -TERM "$p" 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$p" 2>/dev/null || break; sleep 1; done; true; }
any_running(){ local p; for p in "${APPS[@]}"; do root "pidof '$p'" >/dev/null 2>&1 && return 0; done; return 1; }
# The monitor should be running (mon_want is set by Start and cleared by Stop) but it is gone: Android killed Termux,
# the phone restarted, or an update cut it off. Clones stay in game without it, so nothing would rejoin them. Bring it back.
# One time, for phones from before mon_want: a clone open and not stopped by hand means the monitor was meant to be on.
mon_heal(){ local w="${C616_CFG%/*}/mon_want" m="${C616_CFG%/*}/.mon_want_v1" p
  [ -f "$TOOL" ] || return 0
  # A real reboot is a fresh start: the "monitor wanted" memory from before the reboot is dropped (unless Auto Start is on),
  # so clones stay closed until the user starts them, and starting one package then watches only that one. A background
  # Termux kill is the SAME boot, not a reboot, so it still recovers below exactly as before.
  local bf="${C616_CFG%/*}/mon_boot" nb ob up
  nb=$(sed -n 's/^btime //p' /proc/stat 2>/dev/null)
  [[ "$nb" =~ ^[0-9]+$ ]] || { up=$(cut -d. -f1 /proc/uptime 2>/dev/null); [[ "$up" =~ ^[0-9]+$ ]] && nb=$(( $(date +%s) - up )); }
  if [[ "$nb" =~ ^[0-9]+$ ]]; then
    ob=$(cat "$bf" 2>/dev/null)
    if [[ ! "$ob" =~ ^[0-9]+$ ]]; then printf '%s' "$nb" > "$bf"
    elif [ "$(( nb > ob ? nb - ob : ob - nb ))" -gt 30 ]; then
      printf '%s' "$nb" > "$bf"
      if [ "$(cfg_num AUTOSTART 0)" != 1 ]; then
        rm -f "$w"; rm -rf "${C616_CFG%/*}/busy" "${C616_CFG%/*}/opened" "${C616_CFG%/*}/rj"
        MON_DEAD=0; return 0
      fi
    fi
  fi
  if [ ! -f "$m" ]; then : > "$m"
    [ -f "$w" ] || for p in "${APPS[@]}"; do [ -f "$OFFD/$p" ] && continue; root "pidof '$p'" >/dev/null 2>&1 && { : > "$w"; break; }; done; fi
  [ -f "$w" ] || { MON_DEAD=0; return 0; }
  [ "$(mon_on)" = true ] && { MON_DEAD=0; return 0; }
  start_busy && { MON_DEAD=0; return 0; }                                    # a Start is opening clones: it turns the monitor on itself
  [ -f "$BASE/.cmd_at" ] && [ $(( $(date +%s) - $(stat -c %Y "$BASE/.cmd_at" 2>/dev/null || echo 0) )) -lt 120 ] && { MON_DEAD=0; return 0; }
  [ "${NOKEY:-0}" = 1 ] && return 0                     # no key: nothing to run yet
  MON_DEAD=$(( ${MON_DEAD:-0} + 1 )); [ "$MON_DEAD" -ge 2 ] || return 0   # gone on two checks in a row
  MON_DEAD=0; say 'The monitor stopped without a Stop; starting it again'
  timeout 30 bash "$TOOL" --resume-quiet </dev/null >/dev/null 2>&1; true; }
# ▶ on one package: make sure the monitor runs, looking after that package and those already open; closed ones stay closed
mon_for(){ local p; [ "$(mon_on)" = true ] && return 0; [ -f "$TOOL" ] || return 0
  for p in "${APPS[@]}"; do [ "$p" = "$1" ] && continue; root "pidof '$p'" >/dev/null 2>&1 || off_mark "$p"; done
  timeout 30 bash "$TOOL" --resume-quiet </dev/null >/dev/null 2>&1; true; }
busy_mark(){ mkdir -p "${C616_CFG%/*}/busy" "${C616_CFG%/*}/opened" && : > "${C616_CFG%/*}/busy/$1" && : > "${C616_CFG%/*}/opened/$1"; }
# same as the Termux tool: only Roblox's cache folders (the login, account and scripts stay); the website shows "Clearing cache"
clear_cache(){ local d="${C616_CFG%/*}/cc"; allowed "$1" || return 0; mkdir -p "$d" && : > "$d/$1"
  root "rm -rf /data/data/$1/cache/* /data/data/$1/code_cache/* /storage/emulated/0/Android/data/$1/cache/* 2>/dev/null; true" >/dev/null 2>&1
  CC_SINCE=$(date +%s); return 0; }   # the mark stays until the clone is opened again (cc_done), so the website shows it
cc_done(){ local d="${C616_CFG%/*}/cc" w; [ -f "$d/$1" ] || return 0; w=$(( 8 - ($(date +%s) - ${CC_SINCE:-0}) )); [ -f "$FULLD/$1" ] && w=0; [ $w -gt 0 ] && sleep $w; rm -f "$d/$1"; }   # the key-check probe skips the badge wait
rejoin_one(){ allowed "$1" || return 1; local url="$2"; launch_gate "$1"; busy_mark "$1"; hb_install "$1"
  quiet_stop "$1"; sleep 1; clear_cache "$1"
  grid_slot "$1"; mark_starting "$1"; front_if_alone "$1"   # Termux up first only when no other clone is open
  # open it the normal way first so it takes its grid slot (a link launch skips the window settings), then hand it the link
  cc_done "$1"
  app_open "$1" || return 1
  local i; for i in $(seq 1 20); do root "pidof '$1'" >/dev/null 2>&1 && break; sleep 1; done; sleep 5
  root "am start $FFM -a android.intent.action.VIEW -d '$url' -p '$1'" >/dev/null 2>&1; local ok=$?; { [ "$FRONTED" = 1 ] || home_on_top; } && raise_others "$1"; return $ok; }
# Bring Termux up before a clone opens: the clone then lands on top and Termux stays open right behind it.
# Closing a clone without disturbing the others: another running clone gets the focus first, so the window that
# closes is not the top one and Android has no reason to bring the Home screen up. Only if Home still came up are the
# running clones lifted back.
top_other(){ local p i a k; for p in "${APPS[@]}"; do [ "$p" = "$1" ] && continue; [ -f "$OFFD/$p" ] && continue
    i=$(root "pidof '$p'" 2>/dev/null | cut -d' ' -f1); [ -n "$i" ] || continue
    a=$(root "cat /proc/$i/oom_score_adj" 2>/dev/null); k=$(root "sed -n 's/^VmRSS:[^0-9]*\([0-9]*\).*/\1/p' /proc/$i/status" 2>/dev/null)
    [ "${a:-0}" -ge 900 ] && [ "${k:-0}" -lt 256000 ] && continue; printf '%s' "$p"; return 0; done; return 1; }
home_on_top(){ root "dumpsys window windows 2>/dev/null | grep -m1 mCurrentFocus" 2>/dev/null | grep -qi 'launcher'; }
quiet_stop(){ local o; o=$(top_other "$1")
  # bring the other clone forward WITHOUT a launcher intent (that would send Roblox back to the lobby): reorder its existing task to front
  [ -n "$o" ] && { local comp; comp=$(root "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER '$o' 2>/dev/null | tail -1")
    if [ -n "$comp" ] && [[ "$comp" == */* ]]; then root "am start -n '$comp' -f 0x10020000" >/dev/null 2>&1; else root "monkey -p '$o' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; fi; sleep 1; }
  root "am force-stop $(fsu "$1")'$1'" >/dev/null 2>&1 || true
  [ -n "$o" ] && { sleep 1; home_on_top && raise_others "$1"; }; return 0; }
termux_front(){ root "am start -n com.termux/com.termux.app.TermuxActivity" >/dev/null 2>&1 || true; }
# Termux is kept alive by Android's memory rules (never picked to be closed), not by bringing its window up:
# bringing Termux up while other clones run pushes them back, and Android may then close a healthy one.
termux_guard(){ local u; u=$(id -u)
  root "for p in /proc/[0-9]*; do [ \"\$(stat -c %u \$p 2>/dev/null)\" = $u ] && echo -1000 > \$p/oom_score_adj 2>/dev/null; done; true" >/dev/null 2>&1 || true; }
others_up(){ local p; for p in "${APPS[@]}"; do [ "$p" = "${1:-}" ] && continue; [ -f "$OFFD/$p" ] && continue
    root "pidof '$p'" >/dev/null 2>&1 && return 0; done; return 1; }
# Termux comes up only when no other clone is open (nothing to push back); otherwise it is just protected
FRONTED=0
# Closing a clone can bring Android's home screen up over the others: they are lifted back right away (nothing restarts)
front_if_alone(){ termux_guard; FRONTED=0; others_up "$1" && return 0; termux_front; FRONTED=1; sleep 1; }
# Termux stays visible behind the clones: after Termux is brought up, lift every other running clone back on top
# (a launcher tap on a running app only brings its window forward, nothing restarts).
raise_others(){ local p list=''; for p in "${APPS[@]}"; do [ "$p" = "${1:-}" ] && continue; [ -f "$OFFD/$p" ] && continue; list+="$p "; done
  # only clones really open: not stopped by hand (off), not a closed clone Android restarted in the background (cached, tiny)
  [ -n "$list" ] && root "for p in $list; do i=\$(pidof \$p 2>/dev/null | cut -d' ' -f1); [ -n \"\$i\" ] || continue; a=\$(cat /proc/\$i/oom_score_adj 2>/dev/null || echo 0); k=\$(sed -n 's/^VmRSS:[^0-9]*\([0-9]*\).*/\1/p' /proc/\$i/status 2>/dev/null); [ \"\$a\" -ge 900 ] && [ \"\${k:-0}\" -lt 256000 ] && continue; monkey -p \$p -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; done" >/dev/null 2>&1; return 0; }
# The heartbeat script is installed by the Termux tool; ask it to (re)install it in every clone (Delta and Arceus X),
# so it does not depend on which Start was pressed. Only tools that know --hb-sync (caps hbsync:1) are asked.
# Fresh clone has no executor folder yet, so the tool's folder scan can't place the heartbeat Lua before first launch.
# We already know the type from the APK (exec_fingerprint), so create the right Autoexec folder now — shared Arceus X,
# or the per-clone Delta folder. It's shared storage (/sdcard), so a plain root mkdir is enough for the clone + tool to
# read it, and --hb-sync (right after) then drops code616_hb.lua in place for run #1. Only creates what's missing.
exec_prep_one(){
  local p="${1:-}" t st base; [ -n "$p" ] || return 0; nolua "$p" && return 0
  t=$(exec_fingerprint "$p" 2>/dev/null)
  if [ "$t" = arceus ]; then st=$(exec_storage "$p" 2>/dev/null)
    case "$st" in
      sep:*) base="/storage/emulated/0/${st#sep:}"; root "[ -e '$base/Arceus X' ] || mkdir -p '$base/Arceus X/Autoexec'" >/dev/null 2>&1 ;;
      shared) root "ls -d '/storage/emulated/0/Arceus X' /storage/emulated/0/*/'Arceus X' 2>/dev/null | grep -q . || mkdir -p '/storage/emulated/0/Arceus X/Autoexec'" >/dev/null 2>&1 ;;
    esac; fi
  door_grant "$p"   # every clone needs All Files Access for its executor to reach /sdcard; grant it each launch (idempotent)
}
hb_install(){ [ -f "$TOOL" ] || return 0
  # disconnect detection off: the low memory script is still installed, once per tool version
  if [ "$(cfg_num HB 1)" != 1 ]; then local l; l=$(cksum < "$TOOL" 2>/dev/null)
    [ "$l" != "${LITE_SUM:-}" ] && { LITE_SUM=$l; timeout 60 bash "$TOOL" --lite-sync </dev/null >/dev/null 2>&1; }; return 0; fi
  local s; s=$(cksum < "$TOOL" 2>/dev/null)
  if [ "$s" != "${HBC_SUM:-}" ]; then HBC_SUM=$s; HBC_OK=0; timeout 15 bash "$TOOL" --caps </dev/null 2>/dev/null | grep -q '^hbsync:1' && HBC_OK=1; fi
  [ "$HBC_OK" = 1 ] || return 0
  exec_prep_one "${1:-}"   # make sure a fresh clone's executor folder exists (from its APK type) before the sync below
  # The full re-sync decrypts the tool and rewrites every clone's scripts: seconds on a busy phone, before EVERY launch.
  # Skip it when the tool, the settings that shape those scripts and the clone list are unchanged since a sync under
  # 10 min ago and this clone's heartbeat script is really there. State lives in a file (callers run in subshells).
  local fp now f='' old; now=$(date +%s); fp="$s|$(cfg_num HB 1)|$(cfg_num LITE 1)|$(cfg_num LITE3D 0)|$(cfg_num INV 1)|${APPS[*]}"
  old=$(cat "$BASE/.hbsync" 2>/dev/null)
  if [ -n "${1:-}" ] && [ "${old#*|}" = "$fp" ] && [[ "${old%%|*}" =~ ^[0-9]+$ ]] && [ $((now - ${old%%|*})) -lt 600 ]; then
    case "${EXE[$1]:-}" in sdelta) f="$SD_AUTO";; delta) f="$EXT_ROOT/$1/files/gloop/external/Autoexecute";; esac
    # tool v0.6.4 names the file deng_hb.lua; an older tool still writes code616_hb.lua
    [ -n "$f" ] && root "test -s '$f/deng_hb.lua' || test -s '$f/code616_hb.lua'" >/dev/null 2>&1 && return 0
  fi
  timeout 120 bash "$TOOL" --hb-sync </dev/null >/dev/null 2>&1 && printf '%s|%s' "$now" "$fp" > "$BASE/.hbsync"; return 0; }
canon_url(){ case "$1" in ps\|*) printf '%s' "${1#ps|}";; pj\|*) local r=${1#pj|}; if [ -n "${r#*|}" ]; then printf 'roblox://experiences/start?placeId=%s&gameInstanceId=%s' "${r%%|*}" "${r#*|}"; else printf 'roblox://experiences/start?placeId=%s' "${r%%|*}"; fi;; esac; }
target_url(){ canon_url "$(local_target)"; }
# Links set per package on the website ("<pkg> <canonical target>" per line), shared with code616.
PKG_LINKS="${C616_CFG%/*}/pkg_links"
PKG_WEB="$PKG_LINKS.web"   # what the website set; PKG_LINKS = that + each clone's own Auto private server (the monitor rejoins with it)
pkg_target(){ local f="$PKG_WEB"; [ -f "$f" ] || f="$PKG_LINKS"; [ -f "$f" ] && awk -v p="$1" '$1==p{print $2; exit}' "$f"; }
want_target(){ local t; t=$(pkg_target "$1"); [ -n "$t" ] && printf '%s' "$t" || local_target; }   # package link, else the phone's link
# AUTO PRIVATE SERVER: when a clone has no private-server target and the toggle is on, make the clone create its OWN
# free private server on the game it's set to and farm there alone. 1 package = 1 private server, cached & reused.
PS_CACHE="${C616_CFG%/*}/ps_cache"
pslog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$BASE/.pslast"; }
ps_clone_cookie(){ local pkg="$1"; local T="/data/data/$pkg/app_webview/Default/Cookies" me W v SQ
  SQ=$(command -v sqlite3 2>/dev/null); [ -n "$SQ" ] || return 1
  root "[ -e '$T' ]" 2>/dev/null || return 1
  me=$(id -u); W="$HOME/.pswork.db"; rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  root "cp '$T' '$W' 2>/dev/null; cp '$T-wal' '$W-wal' 2>/dev/null; chown $me:$me '$W' '$W-wal' 2>/dev/null; chmod 600 '$W' '$W-wal' 2>/dev/null" 2>/dev/null
  v=$("$SQ" "$W" "select value from cookies where host_key='.roblox.com' and name='.ROBLOSECURITY' limit 1" 2>/dev/null)
  rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  [ -n "$v" ] && printf '%s' "$v"; }
# Join link of a private server the clone's account owns (the id from create or from my-private-servers).
# Roblox's create and list answers carry no link: PATCH /v1/vip-servers/{id} returns it (switching the server on if it
# was off); a server that has no join code yet gets one with newJoinCode. Prints the clone deep link, or nothing.
# The only link the app opens is the share link (/share?code=…&type=Server) and the PATCH answer already carries it in .link:
# use that code as it is. (v1.3.0-1.3.5 dropped it and built an old-style link from joinCode, which Roblox ignores -> public.)
ps_share(){ [[ "$1" =~ ^roblox://navigation/share_links\?code= ]] && ps_valid "$1"; }
ps_link_for(){ local id="$1" ck="$2" csrf="$3" r link dl
  r=$(curl -sS -m 20 -X PATCH -H "Cookie: .ROBLOSECURITY=$ck" -H "x-csrf-token: $csrf" -H 'Content-Type: application/json' -d '{"active":true,"newJoinCode":true}' "https://games.roblox.com/v1/vip-servers/$id" 2>/dev/null)
  link=$(jq -r '.link // empty' <<<"$r" 2>/dev/null); dl=$(to_deeplink "$link" 2>/dev/null)
  if ps_share "$dl"; then pslog "server $id: share link ok"; printf '%s' "$dl"; return 0; fi
  pslog "server $id: no share link (.link=$(printf '%s' "${link:-<none>}" | sed -E 's/([Cc]ode=)[A-Za-z0-9_-]+/\1<hidden>/g' | cut -c1-90)) resp=$(printf '%s' "$r" | tr -d '\n' | sed -E 's/([A-Za-z0-9_-]{6})[A-Za-z0-9_-]{10,}/\1…/g' | cut -c1-140)"
  return 1; }
# The Termux monitor does most rejoins and only knows PKG_LINKS: without the clone's own server in it, every crash or
# disconnect put the clone back in public. A private server the member set (website or phone) always stays as it is.
ps_links_sync(){ local tmp="$PKG_LINKS.agent.$BASHPID" on cf b p pl t c; : > "$tmp"
  on=$(cfg_num AUTOPS 0); [ -f "$PKG_WEB" ] && cat "$PKG_WEB" >> "$tmp"
  [ "$on" = 1 ] && for cf in "$PS_CACHE"/*; do b=${cf##*/}; case "$b" in *.nofree2.*|'*') continue;; esac
    p=${b%.*}; pl=${b##*.}; c=$(cat "$cf" 2>/dev/null); ps_share "$c" || continue
    t=$(want_target "$p"); case "$t" in "pj|$pl|"*) ;; *) continue;; esac
    awk -v p="$p" '$1!=p' "$tmp" > "$tmp.n"; printf '%s ps|%s\n' "$p" "$c" >> "$tmp.n"; mv "$tmp.n" "$tmp"; done
  if [ ! -s "$tmp" ]; then rm -f "$tmp" "$PKG_LINKS"; else chmod 600 "$tmp"; cmp -s "$tmp" "$PKG_LINKS" && rm -f "$tmp" || mv "$tmp" "$PKG_LINKS"; fi; }
auto_ps(){ local pkg="$1" place="$2"
  [[ "$place" =~ ^[0-9]{1,20}$ ]] || return 0
  mkdir -p "$PS_CACHE" 2>/dev/null; local cf="$PS_CACHE/$pkg.$place" c   # one link per clone AND map
  if [ -f "$cf" ]; then c=$(cat "$cf" 2>/dev/null); ps_share "$c" && { pslog "${pkg##*.}: reusing cached private-server link"; printf '%s' "$c"; return 0; }; fi
  # this map was already found to give no free private server (and the account owns none): public, never asked again
  # (switching Auto private server off and on clears it, e.g. after the account got a server)
  local nf="$PS_CACHE/$pkg.nofree2.$place"
  [ -f "$nf" ] && return 0
  local ck; ck=$(ps_clone_cookie "$pkg") || { pslog "${pkg##*.}: no clone cookie (sign it in first)"; return 0; }
  [ -n "$ck" ] || { pslog "${pkg##*.}: not signed in"; return 0; }
  local uni; uni=$(curl -sS -m 15 "https://apis.roblox.com/universes/v1/places/$place/universe" 2>/dev/null | jq -r '.universeId // empty' 2>/dev/null)
  [[ "$uni" =~ ^[0-9]+$ ]] || { pslog "${pkg##*.}: place $place -> no universe"; return 0; }
  local ep="https://games.roblox.com/v1/games/vip-servers/$uni" csrf
  csrf=$(curl -sS -m 15 -o /dev/null -D - -X POST -H "Cookie: .ROBLOSECURITY=$ck" -H 'Content-Type: application/json' -d '{}' "$ep" 2>/dev/null | tr -d '\r' | awk -F': ' 'tolower($1)=="x-csrf-token"{print $2}')
  [ -n "$csrf" ] || { pslog "${pkg##*.}: no csrf (cookie dead?)"; return 0; }
  local pr id dl
  # 1) the account already owns a private server on this map (ours first, then any): reuse it, no new server needed
  pr=$(curl -sS -m 20 -H "Cookie: .ROBLOSECURITY=$ck" "https://games.roblox.com/v1/private-servers/my-private-servers?universeId=$uni&itemsPerPage=25" 2>/dev/null)
  id=$(jq -r --arg u "$uni" --arg n "deng-${pkg##*.}" 'try ([.data[]? | select((.universeId|tostring)==$u)] | (map(select(.name==$n)) + map(select(.active==true)) + .) | .[0].privateServerId // empty) catch ""' <<<"$pr" 2>/dev/null)
  if [[ "$id" =~ ^[0-9]+$ ]] && dl=$(ps_link_for "$id" "$ck" "$csrf"); then
    printf '%s\n' "$dl" > "$cf"; chmod 600 "$cf"; ps_links_sync; pslog "${pkg##*.}: using its own private server $id"; printf '%s' "$dl"; return 0; fi
  # 2) none yet: create one (free where the map allows it), then ask for its join link
  local resp; resp=$(curl -sS -m 20 -H "Cookie: .ROBLOSECURITY=$ck" -H "x-csrf-token: $csrf" -H 'Content-Type: application/json' -d "{\"name\":\"deng-${pkg##*.}\"}" "$ep" 2>/dev/null)
  id=$(jq -r '.vipServerId // empty' <<<"$resp" 2>/dev/null)
  if [[ "$id" =~ ^[0-9]+$ ]] && dl=$(ps_link_for "$id" "$ck" "$csrf"); then
    printf '%s\n' "$dl" > "$cf"; chmod 600 "$cf"; ps_links_sync; pslog "${pkg##*.}: created private server $id on universe $uni"; printf '%s' "$dl"; return 0; fi
  : > "$nf"; pslog "${pkg##*.}: no private server (create: $(printf '%s' "$resp" | tr -d '\n' | cut -c1-140)) -> random public server"; return 0; }
want_url(){ local pkg="$1" t; t=$(want_target "$pkg")
  [ "$(cfg_num AUTOPS 0)" = 1 ] || rm -f "$PS_CACHE"/*.nofree2.* 2>/dev/null   # off: forget 'no free server', next time on asks again
  # With Auto-PS on, EVERY clone gets its OWN private server — never a single link shared across clones (that's the
  # error-524 bug: only the owner can join one private server, so the other clones are refused). So auto_ps wins here, and
  # if it can't make one we fall back to a random PUBLIC server, never to a shared assigned link. Turn Auto-PS off to use
  # one assigned link instead.
  if [ "$(cfg_num AUTOPS 0)" = 1 ] && [ "${t#ps|}" = "$t" ]; then   # on, and target is not already a private server
    local place=""; case "$t" in pj\|*) place=${t#pj|}; place=${place%%|*};; esac
    [ -n "$place" ] || place=$(cfg_get PLACE_ID)
    local ap; ap=$(auto_ps "$pkg" "$place")
    if [ -n "$ap" ]; then t="ps|$ap"
    elif [[ "$place" =~ ^[0-9]{1,20}$ ]]; then t="pj|$place|"; fi   # auto_ps couldn't make one → random public, NOT a shared link
  fi
  canon_url "$t"; }
write_pkg_links(){ local cfg="$1" tmp="$PKG_WEB.$BASHPID" p one t
  mkdir -p "${PKG_LINKS%/*}"; : > "$tmp"
  while IFS= read -r p; do allowed "$p" || continue
    one=$(jq -c --arg p "$p" '{target:.pkg_targets[$p]}' <<<"$cfg"); t=$(remote_target "$one")
    [ -n "$t" ] && { printf '%s %s\n' "$p" "$t" >> "$tmp"; }
  done < <(jq -r '.pkg_targets // {} | keys[]' <<<"$cfg" 2>/dev/null)
  chmod 600 "$tmp"; mv "$tmp" "$PKG_WEB"; ps_links_sync
  # the saved link bank, so the Termux menu can pick one: "<canonical target> <name>" per line
  local bk="${C616_CFG%/*}/link_bank" i cnt nm; : > "$bk.$$"; cnt=$(jq '.links // [] | length' <<<"$cfg" 2>/dev/null || echo 0)
  for ((i=0;i<cnt;i++)); do nm=$(jq -r ".links[$i].name" <<<"$cfg" | tr -cd 'A-Za-z0-9 _.-' | cut -c1-24); t=$(remote_target "$(jq -c ".links[$i]" <<<"$cfg")")
    [ -n "$t" ] && [ -n "$nm" ] && printf '%s %s\n' "$t" "$nm" >> "$bk.$$"; done
  chmod 600 "$bk.$$"; mv "$bk.$$" "$bk"; }
# ---------- scripts (synced with the code616 Script menu) ----------
EXT_ROOT=/storage/emulated/0/Android/data
# Executors. Delta keeps its files inside each clone's own folder (files/gloop/external).
# Arceus X leaves that folder empty and keeps one shared folder on the phone for all its clones.
ARX_DIR='/storage/emulated/0/Arceus X'; ARX_NAME='Arceus X'; ARX_AUTO="$ARX_DIR/Autoexec"
# Shared-folder executors (one folder on /sdcard for all clones, like Arceus X). The first one present wins; its
# name is shown on the sticker and its own Autoexec folder gets the heartbeat. Delta is handled on its own: per clone
# (gloop/external) or shared (/sdcard/Delta, "Delta Shared"), which both count as Delta for keys and scripts. Order = how DENG prefers them when several exist.
SX_FOLDERS='"Arceus X" Fluxus Hydrogen Codex Cryptic Evon Krnl Trigon Vega Solara Wave Swift Nihon Electron Potassium'
# Per-clone executor folders: some Arceus X builds give EVERY clone its own /sdcard folder (ArceusNodeXClone001,
# ArceusNodeXClone002, ... each with its own Autoexec + Workspace) instead of one shared folder. Any /sdcard folder
# holding an Autoexec folder counts, also one level deeper: App Cloner clones with "redirect storage" move each clone's
# /sdcard into /sdcard/<name> (ArceusNodeXClone001), so its Arceus X folder is /sdcard/ArceusNodeXClone001/Arceus X. They all work like the shared folder: the heartbeat goes into
# every Autoexec, and each clone writes code616_hb_<user>.txt into its own folder, so the user name finds the clone's
# folder with no guessing. ARX_LIST = every such folder (shared one first), '|' between them ("Arceus X" has a space).
ARX_LIST=''; ARX_AUTOS=''; ARX_N=0
SX_RS='S=; for d in $SXF; do D="/storage/emulated/0/$d"; [ -d "$D" ] && { a=$(find "$D" -maxdepth 1 -type d -iname "autoexec*" 2>/dev/null | head -1); printf "S|%s|%s\n" "$D" "${a:-$D/Autoexec}"; S=$D; break; }; done
for D in /storage/emulated/0/*/; do D=${D%/}; [ -d "$D" ] && [ ! -L "$D" ] || continue; case "${D##*/}" in Android|Delta) continue;; esac; [ "$D" = "$S" ] && continue
  find "$D" -mindepth 1 -maxdepth 2 -type d -iname "autoexec*" 2>/dev/null | while read -r a; do printf "M|%s|%s\n" "${a%/*}" "$a"; done; done'
resolve_sx(){ local raw k d a s=0 n
  ARX_DIR='/storage/emulated/0/Arceus X'; ARX_NAME='Arceus X'; ARX_AUTO="$ARX_DIR/Autoexec"; ARX_LIST=''; ARX_AUTOS=''; ARX_N=0
  raw=$(root "SXF='$SX_FOLDERS'; eval \"set -- \$SXF\"; SXF=''; for x in \"\$@\"; do SXF=\"\$SXF\${SXF:+|}\$x\"; done; IFS='|'; $SX_RS" 2>/dev/null)
  while IFS='|' read -r k d a; do [ -n "$d" ] && [ -n "$a" ] || continue
    case "$k" in S) s=1; ARX_DIR=$d; ARX_NAME=${d##*/}; ARX_AUTO=$a;;
      M) if [ $s = 0 ] && [ $ARX_N = 0 ]; then ARX_DIR=$d; ARX_AUTO=$a; n=${d##*/}
           case "$n" in [Aa]rceus*) ARX_NAME='Arceus X';; *) n=${n%%[Cc]lone[0-9]*}; ARX_NAME=${n:-Executor};; esac; fi;;
      *) continue;; esac
    ARX_LIST+="${ARX_LIST:+|}$d"; ARX_AUTOS+="$a"$'\n'; ARX_N=$((ARX_N+1))
  done <<< "$raw"; return 0; }
arx_autos(){ printf '%s' "$ARX_AUTOS"; }
arx_dirs(){ local IFS='|' d; for d in $ARX_LIST; do printf '%s\n' "$d"; done; }
is_arx_auto(){ grep -qxF -- "$1" <<<"$ARX_AUTOS"; }
# the Autoexec folder of ONE Arceus clone: the shared one, or (per-clone folders) the folder its own heartbeat
# code616_hb_<user>.txt is in. Empty while that is not known yet (never a guess: a per-package script would run elsewhere).
arx_auto_of(){ local u d f
  [ "$ARX_N" -le 1 ] && { printf '%s' "$ARX_AUTO"; return; }
  u=$(user_of "$1"); [[ "$u" =~ ^[A-Za-z0-9_]{3,20}$ ]] || return 0
  f=$(root "X='$ARX_LIST'; IFS='|'; for a in \$X; do find \"\$a\" \"\$a/Workspace\" \"\$a/workspace\" -maxdepth 1 -iname 'code616_hb_$u.txt' 2>/dev/null; done | while IFS= read -r x; do echo \"\$(stat -c %Y \"\$x\") \$x\"; done | sort -rn | head -1 | cut -d' ' -f2-" 2>/dev/null)
  [ -n "$f" ] || return 0
  while IFS= read -r d; do case "$f" in "$d"/*) paste -d'|' <(arx_dirs) <(arx_autos) | awk -F'|' -v d="$d" '$1==d{print $2; exit}'; return;; esac; done < <(arx_dirs); }
# Shared Delta: some Delta builds keep ONE folder on the phone for every clone, /sdcard/Delta, with the same
# inside as a per-clone Delta (Autoexecute, Workspace, Internals). It counts as real only when Delta itself made
# Autoexecute or Workspace there (the Delta Key menu's shared cache creates just Internals/Cache, which is not proof).
SD_DIR='/storage/emulated/0/Delta'; SD_NAME='Delta'; SD_AUTO="$SD_DIR/Autoexecute"; SD_ON=0
resolve_sd() { local a
  a=$(root "[ -d '$SD_DIR' ] && [ ! -L '$SD_DIR' ] && find '$SD_DIR' -maxdepth 1 -type d \( -iname 'autoexec*' -o -iname workspace -o -iname scripts \) 2>/dev/null" 2>/dev/null)
  SD_ON=0; [ -n "$a" ] && SD_ON=1
  SD_AUTO=$(printf '%s\n' "$a" | grep -i '/autoexec[^/]*$' | head -1); SD_AUTO=${SD_AUTO:-$SD_DIR/Autoexecute}; return 0; }
# Which executor each clone really uses: delta (own folder), sdelta (shared /sdcard/Delta) or arceus (other shared
# folder). The freshest heartbeat decides (each clone writes code616_hb_<user>.txt); with none yet, the folders do:
# a non-empty own folder = Delta, else shared Delta, else the other shared executor. One root call for all clones.
# the executor each clone's last heartbeat showed ($HOME/.code616/exe_last, shared by agent and monitor): a clone that
# is restarting has no heartbeat for a while and must keep its executor meanwhile
exe_rem(){ tr '\n' ' ' 2>/dev/null < "$HOME/.code616/exe_last" | tr -cd 'A-Za-z0-9._: '; }
exe_rem_save(){ [ $# -gt 0 ] || return 0; local f="$HOME/.code616/exe_last" x p; mkdir -p "${f%/*}" 2>/dev/null
  { for x in "$@"; do echo "$x"; done; grep -v -e '^$' $(for x in "$@"; do p=${x%%:*}; printf -- "-e ^%s: " "$p"; done) "$f" 2>/dev/null; } | head -200 > "$f.$$" && mv -f "$f.$$" "$f"; return 0; }
EXEC_RS='mt(){ for f in "$1/Workspace/$2" "$1/workspace/$2" "$1/$2"; do [ -f "$f" ] && { stat -c %Y "$f"; return; }; done; echo 0; }
lt(){ n=0; for f in "$1"/Workspace/code616_hb*.txt "$1"/workspace/code616_hb*.txt; do [ -f "$f" ] && { t=$(stat -c %Y "$f"); [ "$t" -gt $n ] && n=$t; }; done; echo $n; }
ax=0; axl=0; IF0=$IFS; IFS="|"; for a in $AX; do IFS=$IF0; [ -d "$a" ] && { ax=1; t=$(lt "$a"); [ "$t" -gt $axl ] && axl=$t; }; done; IFS=$IF0
sdl=0; [ "$SDON" = 1 ] && sdl=$(lt "$SD")
for pu in $PAIRS; do p=${pu%%:*}; u=${pu#*:}; e="$EXT/$p/files/gloop/external"
  sep=0; [ -d "$e" ] && [ ! -L "$e" ] && [ -n "$(ls -A "$e" 2>/dev/null)" ] && sep=1
  best=; bt=0
  if [ $sep = 1 ]; then t=$(mt "$e" code616_hb.txt); [ "$t" -gt $bt ] && { best=delta; bt=$t; }; fi
  if [ "$u" != - ]; then
    if [ "$SDON" = 1 ]; then t=$(mt "$SD" "code616_hb_$u.txt"); [ "$t" -gt $bt ] && { best=sdelta; bt=$t; }; fi
    if [ $ax = 1 ]; then IFS="|"; for a in $AX; do IFS=$IF0; t=$(mt "$a" "code616_hb_$u.txt"); [ "$t" -gt $bt ] && { best=arceus; bt=$t; }; done; IFS=$IF0; fi
  fi
  src=h
  if [ -z "$best" ]; then src=g
    # no heartbeat of this clone right now (it is restarting, its file was cleared): keep what its last heartbeat showed.
    # (Dec 11: a phone with BOTH /sdcard/Delta and /sdcard/Arceus X saw every restarting Arceus clone as Delta, which
    # started the Delta key check on it and threw the grid around)
    r=; for x in $REM; do [ "${x%%:*}" = "$p" ] && r=${x#*:}; done
    case "$r" in delta) [ $sep = 1 ] && best=delta;; sdelta) [ "$SDON" = 1 ] && best=sdelta;; arceus) [ $ax = 1 ] && best=arceus;; esac
    if [ -z "$best" ]; then if [ $sep = 1 ]; then best=delta
      elif [ "$SDON" = 1 ] && [ $ax = 1 ]; then if [ $axl -gt $sdl ]; then best=arceus; else best=sdelta; fi   # both shared folders: the one written to lately
      elif [ "$SDON" = 1 ]; then best=sdelta; elif [ $ax = 1 ]; then best=arceus; fi; fi
  fi
  [ -n "$best" ] && echo "$p $best $src"
done'
declare -A EXE=()
user_of(){ local u="${RBX[$1]:-}"; [ -n "$u" ] || u=$(awk -v p="$1" '$1==p{print $2; exit}' "${C616_CFG%/*}/rbx_users" 2>/dev/null); printf '%s' "$u"; }
# Read the installed clone APK ONCE to learn two things the folder scan can't know before first launch:
#  (a) executor TYPE baked in — Delta ships libhydrogen.so; Arceus X ships ArceusX/ArceusOverlay classes.
#  (b) external storage SHARED vs per-clone ISOLATED — appcloner seeds externalStorageEncapsulationName with a 50-slash
#      placeholder; left all-slashes = sandbox OFF = SHARED /sdcard; patched with a name = isolated to /sdcard/<name>,
#      and that name is the real base the clone sees. So we know the exact executor folder path before the clone runs.
# Both cached per package (cleared when door_inject reinstalls). Heavy once (reads the APK), then cached.
# Results are kept per installed APK (its path changes with every install, so a new download is read again). Before v1.5.0
# they were saved under the wrong name and never found: every check read the whole APK again and then fell back to folders.
exec_apk(){ local a; a=$(root "ls -d /data/app/$1-*/base.apk /data/app/*/$1-*/base.apk 2>/dev/null | head -1" 2>/dev/null)
  [ -n "$a" ] || a=$(root "pm path '$1'" 2>/dev/null | sed -n 's/^package://p' | head -1); printf '%s' "$a"; }
exec_probe(){ # <pkg> <apk path>: writes "type|store|apk path"; type is empty for an app without a known executor
  local pkg="$1" ap="$2" f t='' run name='' store=shared tmp='' marks
  mkdir -p "$BASE/exec" 2>/dev/null; f=$ap
  if [ ! -r "$f" ]; then tmp="$BASE/exec/t.$BASHPID.apk"; f=$tmp
    root "cp '$ap' '$tmp' 2>/dev/null; chmod 644 '$tmp' 2>/dev/null; true" >/dev/null 2>&1; fi
  unzip -l "$f" >/dev/null 2>&1 || { [ -z "$tmp" ] || rm -f "$tmp"; return 1; }   # not readable now: nothing is remembered
  marks=$(unzip -p "$f" 'classes*.dex' 2>/dev/null | LC_ALL=C grep -aoE 'ArceusX|ArceusOverlay|getArceusFolder|Hydrogen|DeltaExecutor|deltaexploits|/{30,}[A-Za-z0-9_. -]*' | LC_ALL=C sort -u)
  if unzip -l "$f" 2>/dev/null | grep -qiE 'lib/.*/libhydrogen\.so'; then t=delta
  elif grep -qE 'ArceusX|ArceusOverlay|getArceusFolder' <<<"$marks"; then t=arceus
  elif grep -qE 'Hydrogen|DeltaExecutor|deltaexploits' <<<"$marks"; then t=delta; fi
  while IFS= read -r run; do [ ${#run} = 50 ] || continue; name=${run##*/}; [[ "$name" =~ ^[A-Za-z0-9_.-]{2,20}$ ]] && { store="sep:$name"; break; }; done < <(grep '^/' <<<"$marks")
  [ -z "$tmp" ] || rm -f "$tmp"
  printf '%s|%s|%s\n' "$t" "$store" "$ap" > "$BASE/exec/$pkg.v2.$BASHPID" && mv -f "$BASE/exec/$pkg.v2.$BASHPID" "$BASE/exec/$pkg.v2"
}
exec_read(){ local pkg="$1" ap t st old=''; ap=$(exec_apk "$pkg"); [ -n "$ap" ] || return 1
  IFS='|' read -r t st old 2>/dev/null < "$BASE/exec/$pkg.v2"; [ "${old:-}" = "$ap" ] || exec_probe "$pkg" "$ap" || return 1
  cat "$BASE/exec/$pkg.v2" 2>/dev/null; }
exec_fingerprint(){ exec_read "$1" 2>/dev/null | cut -d'|' -f1; }
exec_storage(){ exec_read "$1" 2>/dev/null | cut -d'|' -f2; }
exec_map(){ local p e s u raw pairs='' h='' need='' t; EXE=(); [ ${#APPS[@]} -gt 0 ] || return 0; resolve_sx; resolve_sd
  # The executor TYPE comes from the installed APK, never from folders another clone may have made. Folders and heartbeats
  # only answer what the APK cannot: whether a Delta clone uses its own folder or the shared /sdcard/Delta. An app without a
  # known executor inside, or one that cannot be read, keeps the heartbeat / folder answer.
  local -A TY=()
  for p in "${APPS[@]}"; do
    nolua "$p" && { EXE[$p]=''; continue; }
    t=$(exec_fingerprint "$p"); TY[$p]=$t
    case "$t" in arceus) EXE[$p]=arceus ;; delta) EXE[$p]=delta; need+="$p " ;; *) EXE[$p]=''; need+="$p " ;; esac
  done
  if [ -n "$need" ]; then
    for p in "${APPS[@]}"; do u=$(user_of "$p"); [[ "$u" =~ ^[A-Za-z0-9_]{3,20}$ ]] || u=-; pairs+="$p:$u "; done
    raw=$(root "SD='$SD_DIR'; SDON=$SD_ON; AX='${ARX_LIST:-$ARX_DIR}'; EXT='$EXT_ROOT'; PAIRS='$pairs'; REM='$(exe_rem)'; $EXEC_RS" 2>/dev/null)
    while read -r p e s; do [ -n "$p" ] || continue; [[ " $need " == *" $p "* ]] || continue; nolua "$p" && continue
      if [ "${TY[$p]}" = delta ]; then [ "$e" != arceus ] || { e=delta; [ "$SD_ON" = 1 ] && ! root "ls -A '$EXT_ROOT/$p/files/gloop/external' 2>/dev/null | grep -q ." >/dev/null 2>&1 && e=sdelta; s=g; }; fi
      EXE[$p]=$e; [ "$s" = h ] && h+="$p:$e "; done <<< "$raw"
    exe_rem_save $h
  fi; }
script_dirs(){ # prints every script folder: one per own-folder Delta clone, the shared Delta folder once, the shared Arceus X folder once
  exec_map
  local p ext dir owner arx=0 sdl=0
  # a freshly downloaded Arceus X clone has no folder yet: make it now, so its scripts are there before the first start
  if [ "$ARX_N" = 0 ]; then for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = arceus ] && { exec_prep_one "$p"; arx=1; }; done; [ $arx = 0 ] || resolve_sx; arx=0; fi
  for p in "${APPS[@]}"; do
    case "${EXE[$p]:-}" in sdelta) sdl=1; continue;; arceus) arx=1; continue;; delta) ;; *) continue;; esac
    ext="$EXT_ROOT/$p/files/gloop/external"; dir="$ext/Autoexecute"
    if root "test -d '$dir' && test ! -L '$dir'" >/dev/null 2>&1; then printf '%s\n' "$dir"
    elif root "test -d '$ext' && test ! -L '$ext' && mkdir '$dir'" >/dev/null 2>&1; then
      owner=$(root "stat -c '%u:%g' '$ext'" 2>/dev/null); [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] && root "chown '$owner' '$dir'" >/dev/null 2>&1
      printf '%s\n' "$dir"
    fi
  done
  [ "$sdl" = 1 ] && root "test -d '$SD_AUTO' || mkdir '$SD_AUTO'" >/dev/null 2>&1 && printf '%s\n' "$SD_AUTO"
  if [ "$arx" = 1 ]; then local a; while IFS= read -r a; do [ -n "$a" ] && root "test -d '$a' || mkdir '$a'" >/dev/null 2>&1 && printf '%s\n' "$a"; done < <(arx_autos)
    [ "$ARX_N" = 0 ] && root "test -d '$ARX_AUTO' || mkdir '$ARX_AUTO'" >/dev/null 2>&1 && printf '%s\n' "$ARX_AUTO"; fi
  return 0; }
script_dirs_ex(){ local d; while IFS= read -r d; do [ -n "$d" ] || continue
    case "${1:-}" in delta) { [ "$d" = "$ARX_AUTO" ] || is_arx_auto "$d"; } || printf '%s\n' "$d";; arceus) { [ "$d" = "$ARX_AUTO" ] || is_arx_auto "$d"; } && printf '%s\n' "$d";; *) printf '%s\n' "$d";; esac
  done < <(script_dirs); }
# where a script lives on this phone -> executor: d = Delta only, a = Arceus X only, da = both
ex_of_groups(){ case "$1" in d) echo delta;; a) echo arceus;; *) echo '';; esac; }
script_ok(){ [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,39}$ && "$1" != code616_hb && "$1" != code616_lite && "$1" != deng_hb && "$1" != deng_lite && "$1" != deng_srv && "$1" != deng_inv ]]; }
# Website: Script › Scripts per package › Remove: a phone or all-phones script switched OFF for single clones.
# PSKIPD["name<TAB>folder"]=1 for each own-folder Delta clone it is off on (shared folders cannot be split per clone).
declare -A PSKIPD=() PSKIPN=()
load_pskip(){ local cfg="$1" name pkg dir; PSKIPD=(); PSKIPN=(); exec_map
  while IFS=$'\t' read -r name pkg; do [ -n "$pkg" ] && script_ok "$name" || continue
    [ "${EXE[$pkg]:-}" = delta ] || continue; dir="$EXT_ROOT/$pkg/files/gloop/external/Autoexecute"
    PSKIPD["$name"$'\t'"$dir"]=1; PSKIPN[$name]=$(( ${PSKIPN[$name]:-0} + 1 )); done < <(jq -r '(.pkg_skip // {}) | to_entries[] | .key as $n | .value[]? | [$n, .] | @tsv' <<<"$cfg" 2>/dev/null); }
write_script_file(){ # name file [delta|arceus|'']   (byte-exact copy into that executor's folders)
  local name="${1%.lua}" src="$2" dir n=0
  script_ok "$name" || return 1
  while IFS= read -r dir; do [ -n "$dir" ] || continue
    [ -n "${PSKIPD["$name"$'\t'"$dir"]:-}" ] && { root "rm -f '$dir/$name.lua'" >/dev/null 2>&1; continue; }   # switched off for this clone
    root "cat > '$dir/$name.lua'" < "$src" >/dev/null 2>&1 && n=$((n+1)); done < <(script_dirs_ex "${3:-}")
  [ "$n" -gt 0 ]
}
write_script(){ local tmp="$BASE/.push.$$.$RANDOM" rc; printf '%s' "$2" > "$tmp"; write_script_file "$1" "$tmp" "${3:-}"; rc=$?; rm -f "$tmp"; return $rc; }
# Arceus X copies what is in Autoexec into its own "Script Hub" folder and keeps running it from there: a script removed
# from Autoexec alone was still executed (owner's DEV, Dec 28). So a removal also takes the copy in Script Hub, and
# hub_tidy clears the copies of scripts DENG synced on this phone before and that are gone from Autoexec now. Only names
# DENG itself put there ($BASE/scr.known, seeded once from the agent log): a member's own Script Hub files are never touched.
arx_hubs(){ local a; { printf '%s\n' "$ARX_AUTO"; arx_autos; } | while IFS= read -r a; do [ -n "$a" ] && printf '%s\n' "${a%/*}/Script Hub"; done | sort -u; }
remove_script(){ local name="${1%.lua}" dir; script_ok "$name" || return 1
  while IFS= read -r dir; do [ -n "$dir" ] && root "rm -f '$dir/$name.lua'" >/dev/null 2>&1; done < <(script_dirs; arx_hubs); true; }
hub_tidy(){ # $1 = names in Autoexec or wanted now, one per line
  local K="$BASE/scr.known" name h cmd='' gone=''
  [ -f "$K" ] || { grep -oE '[↓↑] script [A-Za-z0-9_][A-Za-z0-9._-]{0,39}' "$BASE/agent.log" 2>/dev/null | awk '{print $3}' | sort -u > "$K"; }
  printf '%s\n' "$1" | grep . >> "$K"; sort -u -o "$K" "$K" 2>/dev/null
  gone=$(grep -vxF -f <(printf '%s\n' "$1" | grep .; echo .) "$K" 2>/dev/null) || true
  [ -n "$gone" ] || return 0
  while IFS= read -r name; do script_ok "$name" || continue
    while IFS= read -r h; do [ -n "$h" ] && cmd+="rm -f '$h/$name.lua'; "; done < <(arx_hubs); done <<< "$gone"
  [ -z "$cmd" ] || root "$cmd" >/dev/null 2>&1
  printf '%s\n' "$1" | grep . | sort -u > "$K"; return 0; }
# "name md5" for every script on this cloud phone (union of all clones).
local_scripts(){ local cmd='' d t   # each folder quoted on its own: "Arceus X" has a space in it
  while IFS= read -r d; do [ -n "$d" ] || continue; t=d; { [ "$d" = "$ARX_AUTO" ] || is_arx_auto "$d"; } && t=a
    cmd+="(cd '$d' && md5sum *.lua | sed 's/^/$t /') 2>/dev/null; "; done < <(script_dirs); [ -n "$cmd" ] || return 0
  root "$cmd" 2>/dev/null \
    | awk '{t=$1; f=$3; sub(/^\*/,"",f); sub(/\.lua$/,"",f); if(f=="code616_hb"||f=="code616_lite"||f=="deng_hb"||f=="deng_lite"||f=="deng_srv"||f=="deng_inv") next; c[f]++; if(t=="d") nd[f]++; g[f]=g[f] t; if(!(f in s)) s[f]=$2}
           END{for(f in s){x=""; if(index(g[f],"d")) x=x "d"; if(index(g[f],"a")) x=x "a"; print f, s[f], c[f], x, nd[f]+0}}'; }
local_script_file(){ # name outfile
  local name="$1" out="$2" dir
  while IFS= read -r dir; do [ -n "$dir" ] || continue
    root "test -f '$dir/$name.lua' && cat '$dir/$name.lua'" > "$out" 2>/dev/null && return 0; done < <(script_dirs); return 1; }

# Same safe method as the code616 Delta Key menu: stop the clones (a running Delta keeps
# its old key and can write it back), replace every key file that clone uses while
# keeping the file's owner/permissions, read it back to verify, then start the clones
# that were running again.
key_files(){ # pkg -> plain/JSON key files Delta already uses for this clone (besides our cache file)
  # -iname so we catch whatever case this Delta build uses (license/License, in cache/ or Cache/)
  root "find '$EXT_ROOT/$1/files' '/data/data/$1/files' -maxdepth 6 -type f \( -iname license -o -iname .license -o -iname 'license.*' -o -iname key \) ! -name '*.deng.*.tmp' 2>/dev/null | head -12" 2>/dev/null; }
# Delete the Delta key (the license file) of one clone, or of every Delta clone when no clone is given. Shared Delta
# clones all read ONE license file, so deleting it for one deletes it for all of them. DENG's own copy (.keyput) goes too,
# or the key heal would write it straight back. Clones already running keep the key Delta loaded until they restart.
del_key(){ local only="${1:-}" p f n=0 sd=0 SDD=/storage/emulated/0/Delta/Internals; local -a targets=()
  exec_map
  [ -n "$only" ] && [ "${EXE[$only]:-}" = sdelta ] && only=@sdelta
  for p in "${APPS[@]}"; do case "${EXE[$p]:-}" in delta|sdelta) ;; *) continue;; esac
    case "$only" in '') targets+=("$p");; @sdelta) [ "${EXE[$p]}" = sdelta ] && targets+=("$p");; *) [ "$p" = "$only" ] && targets+=("$p");; esac; done
  [ ${#targets[@]} -gt 0 ] || { echo 'no Delta clone to delete a key from'; return 1; }
  for p in "${targets[@]}"; do
    if [ "${EXE[$p]}" = sdelta ]; then
      [ $sd = 1 ] || { root "for f in '$SDD/Cache/license' '$SDD/cache/license'; do [ -e \"\$f\" ] && rm -f \"\$f\" && echo x; done" 2>/dev/null | grep -q x && n=$((n+1)); sd=1; }
    else
      root "for f in '$EXT_ROOT/$p/files/gloop/external/Internals/Cache/license' '$EXT_ROOT/$p/files/gloop/external/Internals/cache/license'; do [ -e \"\$f\" ] && rm -f \"\$f\" && echo x; done" 2>/dev/null | grep -q x && n=$((n+1))
      while IFS= read -r f; do [ -n "$f" ] || continue; case "${f##*/}" in license|License|LICENSE|.license) root "rm -f '$f'" >/dev/null 2>&1;; esac; done < <(key_files "$p")
    fi
    rm -f "$BASE/.keyput/$p" 2>/dev/null
  done
  [ -z "$only" ] && rm -f "$BASE/.keypushed" "$BASE/.dgk.lastlink" 2>/dev/null
  root sync >/dev/null 2>&1; scan_key
  say "Delta key deleted on ${#targets[@]} clone(s)$([ $sd = 1 ] && echo ' (shared key file)')."
  echo "Delta key deleted on ${#targets[@]} clone$([ ${#targets[@]} = 1 ] || echo s)$([ $sd = 1 ] && echo ' (one shared key file for all shared-Delta clones)'). Running clones keep their key until they restart."; }
ktrace(){ printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >> "$BASE/.keytrace" 2>/dev/null; }   # key push trace (never the key itself)
put_key_file(){ # path keyfile key [create]
  local f="$1" kt="$2" key="$3" create="${4:-}" old new t="$1.deng.$$.tmp" check
  if root "test -f '$f' && test ! -L '$f'" >/dev/null 2>&1; then
    old=$(root "head -c 4096 '$f' | tr -d '\\000'" 2>/dev/null)   # binary files (Delta's .license) hold NUL bytes
    if [[ "$old" =~ ^[A-Za-z0-9._=-]*$ ]]; then new="$key"                    # plain key file: replace whole content
    elif [[ "$old" =~ ([\"\']?(license|key)[\"\']?[[:space:]]*[:=>][[:space:]]*[\"\']?)([A-Za-z0-9._=-]{8,}) ]]; then
      new=${old/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}$key"}                # JSON/XML: swap only the key value
    else ktrace "  skip $f: existing content is not a plain key (len ${#old})"; return 1; fi
    # Feed the new content via STDIN (Termux reads it; su only writes). Reading a Termux-private file
    # AS root is unreliable here (Magisk+SELinux) and silently produced EMPTY key files — the real bug.
    printf '%s' "$new" | root "(cp -p '$f' '$t' 2>/dev/null || cp '$f' '$t'); cat > '$t' && mv -f '$t' '$f'" >/dev/null 2>&1
    root "rm -f '$t'" >/dev/null 2>&1; check=$(root "cat '$f'" 2>/dev/null)
    ktrace "  replace $f -> readback_len=${#check} want_len=${#new} match=$([ "$check" = "$new" ] && echo yes || echo no)"
    [ "$check" = "$new" ]
  elif [ -n "$create" ]; then
    # same proven method as script push: su only writes, Termux supplies the bytes on stdin
    local e; e=$(root "mkdir -p '${f%/*}' && test ! -L '${f%/*}' && cat > '$f'" < "$kt" 2>&1); local rc=$?
    check=$(root "cat '$f'" 2>/dev/null)
    ktrace "  create $f -> su rc=$rc err=[${e:0:160}] readback_len=${#check} want_len=${#key} match=$([ "$check" = "$key" ] && echo yes || echo no)"
    [ "$check" = "$key" ]
  else return 1; fi
}
# One Delta layout per phone. Delta reads either the shared /sdcard/Delta or the clone's own folder, and having both
# on one phone confuses it. When any clone already has its own Delta cache, the clones are separated: the shared
# folder is removed for good (a Delta Key menu or an old setup can leave one behind).
sd_cleanup(){ local p n=0
  root "[ -d '$SD_DIR' ] && [ ! -L '$SD_DIR' ]" >/dev/null 2>&1 || return 0
  for p in "${ALLPK[@]}"; do
    root "[ -d '$EXT_ROOT/$p/files/gloop/external/Internals/Cache' ] || [ -d '$EXT_ROOT/$p/files/gloop/external/Internals/cache' ]" >/dev/null 2>&1 && { n=1; break; }
  done
  [ $n = 1 ] || return 0
  root "rm -rf '$SD_DIR'" >/dev/null 2>&1
  root "[ -e '$SD_DIR' ]" >/dev/null 2>&1 && return 1
  SD_ON=0; ktrace "removed shared Delta folder $SD_DIR (clones use their own Delta folders)"
  say "Removed the shared Delta folder (/sdcard/Delta): the clones on this phone use their own Delta folders."; }
# Delta sometimes throws a pushed key away (deletes its key files) and then asks for a key at every launch.
# The last key pushed to each clone is kept in .keyput; when that clone's Delta folder has no key file left,
# it is written back (never over a key that is there, so a key typed into Delta by hand stays).
declare -A KHEAL_AT=() KHEAL_N=() KHEAL_WIN=() DGK_AT=()
declare -A DGKFAIL=() DGKFAIL_AT=()   # consecutive OCR-not-found per clone, and when we last mailed about it (rule F)
declare -A DGK_SENT=()   # when a link was last sent for a clone (rule B: refresh an unanswered link)
# ---- Delta key gate: never open every Delta clone when there is no Delta key ----
# A Delta clone with no key file only sits on Delta's key screen. So: one clone (the "probe") opens alone and DENG taps
# Get key on it and sends the link (panel + Discord); every other keyless Delta clone is HELD closed. The Termux tool
# leaves held clones out of Start, autostart and the monitor. Pushing the key (write_key) lifts the hold and opens them.
HOLDD="${C616_CFG%/*}/hold"
# Per-clone health from the last status pass (~5 s old): "pkg state running procstart hbmtime"
hstate(){ awk -v p="$1" '$1==p{print $2; exit}' "$BASE/.health" 2>/dev/null; }
hfield(){ awk -v p="$1" -v n="$2" '$1==p{print $n; exit}' "$BASE/.health" 2>/dev/null; }
healthy(){ case "$(hstate "$1")" in ingame|idle) return 0;; esac; return 1; }   # its heartbeat proves Delta runs = key accepted
# One Get-key at a time per phone: shared-key clones all fail together, but a single fetch gets one link for all of
# them, so never run two at once. Stale after 5 min if a run dies (delta_getkey refreshes it while it works).
DGK_LOCK="$BASE/.dgk.lock"
# How long ago the current key was pushed (seconds); empty if unknown. Used to show key age and to treat a >24h key as expiring.
key_age(){ local t; t=$(cat "$BASE/.keypushed" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && printf '%s' "$(( $(date +%s) - t ))" || printf ''; }
key_old(){ local a; a=$(key_age); [ -n "$a" ] && [ "$a" -ge 86400 ]; }   # pushed more than 24h ago
dgk_busy(){ [ -f "$DGK_LOCK" ] && [ $(( $(date +%s) - $(stat -c %Y "$DGK_LOCK" 2>/dev/null || echo 0) )) -lt 300 ]; }
delta_key_ok(){ case "${EXE[$1]:-}" in
    delta) root "for f in '$EXT_ROOT/$1/files/gloop/external/Internals/Cache/license' '$EXT_ROOT/$1/files/gloop/external/Internals/cache/license'; do [ -s \"\$f\" ] && exit 0; done; exit 1" >/dev/null 2>&1;;
    sdelta) root "[ -s /storage/emulated/0/Delta/Internals/Cache/license ] || [ -s /storage/emulated/0/Delta/Internals/cache/license ]" >/dev/null 2>&1;;
    *) return 0;; esac; }
# ---- Delta KEY WATCHER: the one start rule (agent v0.2.8) ----
# Delta clones that share one key pass or fail together. So while the key is NOT confirmed, exactly ONE Delta clone
# (the probe) is worked and every other Delta clone is held (the Termux tool's Start and monitor skip held clones):
#   probe : the probe opens straight into the game. Every ~10 s, for up to 5 min:
#             a fresh heartbeat from a clone opened after the key went unconfirmed -> CONFIRMED: holds lifted, the
#               monitor opens the rest one by one
#             Delta's "Get key" screen read twice in a row -> Get-key flow (link to the panel/Discord)
#             Roblox home screen (lobby) -> sent into the game again (at most twice per launch)
#             probe closed/crashed -> opened again
#           5 min with neither heartbeat nor key screen -> reopened once; if that fails too the owner is mailed and the
#           probe is retried every 10 min. Never a silent freeze: the probe is always being worked.
#   wait  : a link was sent and the probe is parked. The key push brings the probe back first (it re-checks the new key);
#           if no key comes back in 25 min the probe reopens to fetch a FRESH link.
#   ok    : confirmed, nothing held. Back to probe when every Delta clone has closed (the next Start re-checks the key),
#           when the shared key file is gone and a clone is not in game, or when a >24h-old key has a clone that cannot
#           get back in game (rule 4). Healthy clones in game are never closed or held (rule 5).
# All state is one file ($KW), so nothing leaks between the agent loop, the command worker and a Get-key run.
KW="$BASE/.kw"; KWLOG="$BASE/.kwlog"; KWL="$BASE/.kw.look"; UNIT=''
kw_get(){ sed -n "s/^$1=//p" "$KW" 2>/dev/null | tail -1; }
kw_num(){ local v; v=$(kw_get "$1"); [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v" || printf 0; }
kw_set(){ local kv k t="$KW.$$.$RANDOM"; cp "$KW" "$t" 2>/dev/null || : > "$t"
  for kv in "$@"; do k=${kv%%=*}; sed -i "/^$k=/d" "$t" 2>/dev/null; printf '%s\n' "$kv" >> "$t"; done; mv -f "$t" "$KW"; }
kwlog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$KWLOG"
  [ "$(wc -l < "$KWLOG" 2>/dev/null || echo 0)" -gt 300 ] && { tail -200 "$KWLOG" > "$KWLOG.t" && mv -f "$KWLOG.t" "$KWLOG"; }; true; }
# Auto bypass Delta key (Settings, on by default). Off = the key watcher has no clones to manage: nothing is held, no
# probe goes first, no Get-key runs by itself — every clone opens straight away, the way it did before auto bypass.
autokey_on(){ [ "$(cfg_num AUTOKEY 1)" = 1 ]; }
kw_unit(){ autokey_on || return 0; local p o=''; for p in "${APPS[@]}"; do case "${EXE[$p]:-}" in delta|sdelta) o+="$p ";; esac; done; printf '%s' "${o% }"; }
kw_alive(){ root "pidof '$1'" >/dev/null 2>&1; }
# hold exactly the given clones; every other clone is released
kw_holds(){ local want=" $* " p f; mkdir -p "$HOLDD" 2>/dev/null
  for p in $UNIT; do if [[ "$want" == *" $p "* ]]; then [ -f "$HOLDD/$p" ] || : > "$HOLDD/$p"; else rm -f "$HOLDD/$p" 2>/dev/null; fi; done
  for f in "$HOLDD"/*; do [ -f "$f" ] || continue; [[ " $UNIT " == *" ${f##*/} "* ]] || rm -f "$f"; done; true; }
# a Delta clone whose process started at/after $1 is in game with a fresh heartbeat -> prints it (proof the key works)
kw_confirmed(){ local p ps; for p in $UNIT; do healthy "$p" || continue; ps=$(hfield "$p" 4); [[ "$ps" =~ ^[0-9]+$ ]] || continue
    [ $((ps + 5)) -ge "$1" ] && { printf '%s' "$p"; return 0; }; done; return 1; }
# start probing. $1 why, $2 preferred probe (optional), $3 since (proof must come from a clone opened after this; 0 = any)
kw_enter_probe(){ local why="$1" P="${2:-}" since="${3:-$(date +%s)}" p old
  if [ -z "$P" ]; then for p in $UNIT; do kw_alive "$p" && ! healthy "$p" && { P=$p; break; }; done   # already open, not in game
    old=$(kw_get probe); [ -n "$P" ] || { [[ " $UNIT " == *" $old "* ]] && P=$old; }
    [ -n "$P" ] || P=${UNIT%% *}; fi
  kw_set phase=probe probe="$P" since="$since" pstart="$(date +%s)" opened=0 restarts=0 gk=0 nudges=0 nudgeps=0 nudgeat=0 fulltries=0
  rm -rf "$FULLD" 2>/dev/null; mkdir -p "$FULLD" 2>/dev/null; : > "$FULLD/$P"   # the probe opens full screen
  rm -f "$KWL" 2>/dev/null
  kwlog "probe ${P##*.}: $why"
  say "Delta key check: ${P##*.} goes first, the other Delta clones wait until it is in game ($why)."; }
# open the probe into the game (background: a rejoin takes ~30 s)
kw_open(){ local p="$1" u; busy_mark "$p"; rm -f "$HOLDD/$p" "$BASE/.dgkpause/$p" 2>/dev/null; off_clear "$p"; u=$(want_url "$p")
  if [ -n "$u" ]; then rejoin_one "$p" "$u"; else open_one "$p"; fi; }
# read the screen: key (Delta's Get key screen) / joining / lobby (Roblox home) / other
kw_classify(){ printf '%s' "$1" | awk -F'\t' '
  NF>=12 && $12!="" { t=tolower($12); gsub(/[^a-z]/,"",t); if(t=="") next; n++; w[n]=t; x[n]=$7; y[n]=$8+$10/2 }
  END{ key=0; j=0; l=0
    for(i=1;i<=n;i++){ t=w[i]
      if(t=="getkey" || t=="receivekey") key=1
      if(t=="get") for(k=1;k<=n;k++) if(w[k]=="key" && x[k]>x[i] && x[k]-x[i]<400 && y[k]-y[i]<40 && y[i]-y[k]<40) key=1
      if(t=="receive") for(k=1;k<=n;k++) if(w[k]=="key" && ((y[k]>y[i] && y[k]-y[i]<160 && x[k]-x[i]<250 && x[i]-x[k]<250) || (x[k]>x[i] && x[k]-x[i]<400 && y[k]-y[i]<40 && y[i]-y[k]<40))) key=1   # old Delta: Receive / Key
      if(t ~ /^(joining|teleporting|connecting|loading)$/) j=1
      if(t ~ /^(home|charts|discover|avatar|communities|marketplace|friends|party|search|recommended|favorites|continue)$/) l++ }
    if(key) print "key"; else if(j) print "joining"; else if(l>=3) print "lobby"; else print "other" }'; }
focus_other(){ root "dumpsys window 2>/dev/null | grep -m1 mCurrentFocus" 2>/dev/null | grep -qiE 'com\.termux|launcher'; }
# one look at the screen (background; OCR is slow on a loaded phone). Writes "<time> <verdict> <words>" to $KWL.
kw_look(){ local P="$1" t shot="$BASE/.kw.png" tsv v me words
  t=$(command -v tesseract 2>/dev/null); [ -n "$t" ] || { printf '%s noocr\n' "$(date +%s)" > "$KWL"; return 0; }
  # only when Termux or the Home screen is on top is the probe brought up; a clone on top is never re-launched
  # (re-launching a clone that is on top drags it to its Roblox lobby)
  local fg; fg=$(fg_clone)
  if [ -n "$fg" ] && [ "$fg" != "$P" ]; then   # another clone is on top: bring the probe up, look again next round
    root "monkey -p '$P' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; printf '%s other %s on top\n' "$(date +%s)" "${fg##*.}" > "$KWL"; return 0; fi
  [ -z "$fg" ] && focus_other && { root "monkey -p '$P' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; sleep 3; }
  me=$(id -u); rm -f "$shot" 2>/dev/null
  root "screencap -p > '$shot' 2>/dev/null; chown $me:$me '$shot' 2>/dev/null; chmod 600 '$shot' 2>/dev/null" 2>/dev/null
  tsv=$("$t" "$shot" stdout --psm 11 tsv 2>/dev/null); rm -f "$shot" 2>/dev/null
  v=$(kw_classify "$tsv"); [ "$v" = key ] && ocr_is_termux "$tsv" && v=other;   # our Termux menu says "Receive Key" too
  words=$(printf '%s' "$tsv" | awk -F'\t' 'NF>=12&&$12!=""{print $12}' | tr '\n' ' ' | cut -c1-160)
  # Delta's key screen: tap Get key right away, with the button position read just now (Get-key does not OCR again)
  local xy; [ "$v" = key ] && xy=$(ocr_tap_getkey "$tsv")
  if [ -n "$xy" ] && ! dgk_busy; then printf '%s keyfired %s\n' "$(date +%s)" "$words" > "$KWL.t" && mv -f "$KWL.t" "$KWL"
    kwlog "Delta key screen on ${P##*.} -> Get-key at once"; KW_TSV=$tsv delta_getkey "$P" "at:$xy" >/dev/null 2>&1; return 0; fi
  printf '%s %s %s\n' "$(date +%s)" "${v:-other}" "$words" > "$KWL.t" && mv -f "$KWL.t" "$KWL"; }
# Get-key moved to another clone (the server rotates to the next Delta clone after "Bypass failed"): the watcher must
# look at THAT clone, not wait on the old one's link — otherwise nobody taps the new key screen.
kw_follow(){ local p="$1" now; now=$(date +%s); [ "$(kw_get probe)" = "$p" ] && [ "$(kw_get phase)" = probe ] && return 0
  rm -f "$HOLDD/$p" "$BASE/.dgkpause/$p" 2>/dev/null; off_clear "$p"
  # the old clone's link is dead (its bypass failed): drop its "waiting for the key" mark, or the next watcher tick sees
  # it, goes back to waiting on that clone and the new clone is never tapped (EVO3 Dec 10: always back to litesd)
  local q; [ ${#EXE[@]} -gt 0 ] || exec_map
  for q in $(kw_unit); do [ "$q" = "$p" ] && continue; rm -f "$BASE/.dgkpause/$q" 2>/dev/null
    healthy "$q" || { kw_alive "$q" && root "am force-stop $(fsu "$q")'$q'" >/dev/null 2>&1; }; done   # a clone left on a dead key screen is closed
  kw_set phase=probe probe="$p" since="$now" pstart="$now" opened="$now" restarts=0 gk=0 nudges=0 nudgeps=0 nudgeat=0 fulltries=0
  kwlog "Get-key moved to ${p##*.} -> the key watcher now looks at ${p##*.}"; }
kw_look_bg(){ local lp; lp=$(cat "$KWL.pid" 2>/dev/null); [[ "$lp" =~ ^[0-9]+$ ]] && kill -0 "$lp" 2>/dev/null && return 0
  ( kw_look "$1" ) >/dev/null 2>&1 & echo $! > "$KWL.pid"; }
# Stop (worker): the run is over. Every park is released (a pending link no longer holds anything), no full-screen
# request is left, and the key is unconfirmed again, so the next Start re-checks it with one clone (a fresh link if needed).
kw_stopped(){ local p now; now=$(date +%s); [ ${#EXE[@]} -gt 0 ] || exec_map; UNIT=$(kw_unit); [ -n "$UNIT" ] || return 0
  for p in $UNIT; do rm -f "$BASE/.dgkpause/$p" 2>/dev/null; done; rm -rf "$FULLD" "$KWL" 2>/dev/null
  kw_set phase=probe since="$now" pstart="$now" opened=0 restarts=0 gk=0 nudges=0 nudgeps=0 nudgeat=0 fulltries=0 strict=0
  kwlog "Stop: run ended, every clone on standby; the next Start checks the Delta key first"; }
# key pushed (write_key, in the worker): the probe comes back first and re-checks the NEW key; the rest stay held
kw_keypushed(){ local P now; now=$(date +%s); [ ${#EXE[@]} -gt 0 ] || exec_map; UNIT=$(kw_unit); [ -n "$UNIT" ] || return 0
  P=$(kw_get probe); [[ " $UNIT " == *" $P "* ]] || P=${UNIT%% *}
  rm -f "$BASE/.dgkpause/$P" "$HOLDD/$P" 2>/dev/null; off_clear "$P"; mkdir -p "$FULLD" 2>/dev/null; : > "$FULLD/$P"
  kw_set phase=probe probe="$P" since="$now" pstart="$now" opened="$now" restarts=0 gk=0 nudges=0 nudgeps=0 nudgeat=0 fulltries=0
  kwlog "key pushed -> ${P##*.} re-checks the new key first"; printf '%s' "$P"; }
kw_tick(){ local now ph P since p q ps age o R gk vt v rest u hold='' any='' sd=''; now=$(date +%s)
  [ ${#APPS[@]} -gt 0 ] || return 0
  [ ${#EXE[@]} -gt 0 ] || exec_map
  UNIT=$(kw_unit); mkdir -p "$HOLDD" "$BASE/.dgkpause" 2>/dev/null
  [ -n "$UNIT" ] || { rm -f "$HOLDD"/* 2>/dev/null; return 0; }
  ph=$(kw_get phase); P=$(kw_get probe); since=$(kw_get since); [[ "$since" =~ ^[0-9]+$ ]] || since=0
  [[ " $UNIT " == *" $P "* ]] || P=''
  # no state yet (first run): a Delta clone already in game proves the key; otherwise check it with one clone.
  # since=0 here — nothing about the key changed, so a clone that was already joining may prove it.
  if [ -z "$ph" ] || { [ "$ph" != ok ] && [ -z "$P" ]; }; then
    if q=$(kw_confirmed 0); then kw_set phase=ok; kw_holds; kwlog "start: ${q##*.} is in game -> key confirmed"; return 0; fi
    kw_enter_probe "no Delta clone in game yet" "" 0; ph=probe; P=$(kw_get probe); since=0
  fi
  # a parked clone (Get-key sent its link) = we are waiting for the key
  for p in $UNIT; do [ -f "$BASE/.dgkpause/$p" ] || continue
    if [ "$ph" != wait ] || [ "$P" != "$p" ]; then kw_set phase=wait probe="$p" sent="$now"; ph=wait; P=$p
      kwlog "link sent for ${p##*.} -> waiting for the key"; fi
    break; done
  case "$ph" in
  ok)
    kw_holds; rm -rf "$FULLD" 2>/dev/null
    for p in $UNIT; do kw_alive "$p" && { any=1; break; }; done
    if [ -z "$any" ]; then start_busy || kw_enter_probe "every Delta clone is closed; the next start checks the key first" "" "$now"; return 0; fi
    for p in $UNIT; do [ "${EXE[$p]}" = sdelta ] && { sd=$p; break; }; done
    for p in $UNIT; do kw_alive "$p" || continue; healthy "$p" && continue
      ps=$(hfield "$p" 4); [[ "$ps" =~ ^[0-9]+$ ]] || ps=$now
      if [ -n "$sd" ] && [ "${EXE[$p]}" = sdelta ] && ! delta_key_ok "$sd"; then kw_enter_probe "the shared Delta key file is gone" "$p" "$now"; return 0; fi
      if [ "${EXE[$p]}" = delta ] && ! delta_key_ok "$p"; then kw_enter_probe "no Delta key file" "$p" "$now"; return 0; fi
      if key_old && [ $((now - ps)) -ge 180 ]; then kw_enter_probe "key is over 24h old and ${p##*.} cannot get in game" "$p" "$now"; return 0; fi
    done; return 0;;
  wait)
    for p in $UNIT; do kw_alive "$p" && healthy "$p" && continue; hold+="$p "; done; kw_holds $hold   # clones in game keep farming
    if [ ! -f "$BASE/.dgkpause/$P" ]; then kw_enter_probe "the parked clone was released" "$P" "$now"; return 0; fi
    o=$(kw_get sent); [[ "$o" =~ ^[0-9]+$ ]] || o=$now
    if [ $((now - o)) -ge 1500 ]; then rm -f "$BASE/.dgkpause/$P" 2>/dev/null; off_clear "$P"
      kw_enter_probe "no key came back in 25 min; fetching a fresh link" "$P" "$now"; fi
    return 0;;
  esac
  # ---- probe ----
  for p in $UNIT; do [ "$p" = "$P" ] && continue; [ "$(kw_num strict)" -lt "$now" ] && kw_alive "$p" && healthy "$p" && continue; hold+="$p "; done
  kw_holds $hold
  if q=$(kw_confirmed "$since"); then kw_set phase=ok; kw_holds; rm -f "$KWL" 2>/dev/null
    kwlog "confirmed: ${q##*.} is in game"; say "Delta key works (${q##*.} is in game) — the other Delta clones open one by one."
    if [ -f "$FULLD/$P" ]; then rm -f "$FULLD/$P" 2>/dev/null
      # only when the grid is on and the clone really keeps window bounds: otherwise reopening cannot move it anywhere and
      # just restarts a clone that is already in game (seen on an Android 12 phone: the probe was reopened after every check)
      [ "$(cfg_num GRID_ON 0)" = 1 ] && has_wprefs "$P" && kw_alive "$P" && is_full "$P" && { kwlog "${P##*.} back from full screen to its grid slot"; ( kw_open "$P" ) >/dev/null 2>&1 & }; fi
    return 0; fi
  [ "$(mon_on)" = true ] || return 0           # not started: keep the holds for the next Start, open nothing
  busy_mark "$P"                               # the monitor leaves the probe to us
  dgk_busy && return 0                         # a Get-key run is working the screen
  if ! kw_alive "$P"; then o=$(kw_get opened); [[ "$o" =~ ^[0-9]+$ ]] || o=0
    if [ $((now - o)) -ge 75 ]; then kw_set opened="$now" gk=0; kwlog "${P##*.} is closed -> opening it into the game"
      ( kw_open "$P" ) >/dev/null 2>&1 & fi
    return 0; fi
  # age = how long THIS launch has been the probe (a clone already running when it became the probe starts at 0)
  [ -f "$FULLD/$P" ] || { mkdir -p "$FULLD" 2>/dev/null; : > "$FULLD/$P"; }
  if [ "$(kw_num fulltries)" -lt 2 ] && ! is_full "$P"; then o=$(kw_num opened)
    if [ $((now - o)) -ge 75 ]; then kw_set opened="$now" gk=0 fulltries=$(( $(kw_num fulltries) + 1 ))
      kwlog "${P##*.} is in a small window -> reopening it full screen so the Get key button is visible (try $(kw_num fulltries))"
      ( kw_open "$P" ) >/dev/null 2>&1 & fi
    return 0; fi
  ps=$(hfield "$P" 4); [[ "$ps" =~ ^[0-9]+$ ]] || ps=$now; o=$(kw_num pstart); [ "$o" -gt "$ps" ] && age=$((now - o)) || age=$((now - ps))
  [ "$(kw_get nudgeps)" = "$ps" ] || kw_set nudgeps="$ps" nudges=0
  if [ -f "$KWL" ]; then vt='' v='' rest=''; read -r vt v rest 2>/dev/null < "$KWL"
    if [[ "$vt" =~ ^[0-9]+$ ]] && [ "$vt" -gt "$(kw_num lookseen)" ]; then kw_set lookseen="$vt"
      gk=$(kw_num gk)
      if [ "$v" = key ]; then gk=$((gk+1)); else gk=0; fi; kw_set gk="$gk"
      if [ "$gk" -ge 1 ]; then kw_set gk=0; DGK_AT[$P]=$now
        kwlog "Delta key screen on ${P##*.} -> Get-key"; say "No working Delta key on ${P##*.} — grabbing a Get-key link."
        ( delta_getkey "$P" >/dev/null 2>&1 ) & return 0; fi
      if [ "$v" = lobby ] && [ $age -ge 45 ] && [ "$(kw_num nudges)" -lt 2 ] && [ $((now - $(kw_num nudgeat))) -ge 60 ]; then
        u=$(want_url "$P")
        if [ -n "$u" ]; then kw_set nudges=$(( $(kw_num nudges) + 1 )) nudgeat="$now"; busy_mark "$P"
          root "am start -a android.intent.action.VIEW -d '$u' -p '$P'" >/dev/null 2>&1; kwlog "${P##*.} is on the Roblox home screen -> sent into the game"
        else kwlog "${P##*.} is on the Roblox home screen and no game link is set"; fi
      fi
    fi
  fi
  if [ $age -ge 300 ]; then R=$(kw_get restarts); [[ "$R" =~ ^[0-9]+$ ]] || R=0
    if [ "$R" -lt 1 ] || [ $age -ge 600 ]; then
      kw_set restarts=$((R+1)) opened="$now" gk=0; kwlog "${P##*.}: $((age/60)) min with no heartbeat and no key screen -> reopening it (try $((R+1)))"
      ( kw_open "$P" ) >/dev/null 2>&1 & return 0; fi
    # no owner mail on stuck: the watcher auto-recovers via the reopen tries above; the report was just noise
  fi
  [ $age -ge 20 ] && kw_look_bg "$P"
  return 0; }
key_heal(){ local p list='' miss key kc now; now=$(date +%s)
  for p in "${APPS[@]}"; do [ -s "$BASE/.keyput/$p" ] && list+="$p "; done; [ -n "$list" ] || return 0
  miss=$(root "for p in $list; do d='$EXT_ROOT'/\$p/files/gloop/external/Internals; [ -d \"\$d\" ] || continue; [ -f \"\$d/Cache/license\" ] || [ -f \"\$d/cache/license\" ] || echo \$p; done" 2>/dev/null)
  for p in $miss; do allowed "$p" || continue
    [ $(( now - ${KHEAL_AT[$p]:-0} )) -ge 300 ] || continue; KHEAL_AT[$p]=$now
    key=$(cat "$BASE/.keyput/$p" 2>/dev/null); [[ "$key" =~ ^[A-Za-z0-9._=-]+$ ]] || continue
    for kc in Cache cache; do put_key_file "$EXT_ROOT/$p/files/gloop/external/Internals/$kc/license" "$BASE/.keyput/$p" "$key" create >/dev/null 2>&1; done
    say "Delta removed the key of ${p##*.}; DENG put it back."
    # A removed key means Delta just rejected it and put its "Welcome back / Get key" screen up. Fire the Get-key grab
    # IMMEDIATELY on the first removal (no counting) so the ad link is fetched the instant the screen appears. Re-fetch
    # at most every 4 min per clone, so a captured link has time to be used before a fresh one replaces it.
    # clones the key watcher manages are left to it: a Get-key started here on the old clone pulled the watcher back
    # to that clone after the server had moved on to the next one (EVO3 Dec 10, "always litesd")
    if [[ " $(kw_unit) " == *" $p "* ]]; then :
    elif [ $(( now - ${DGK_AT[$p]:-0} )) -ge 240 ] && ! dgk_busy; then
      DGK_AT[$p]=$now; say "Delta rejected ${p##*.}'s key — grabbing a new Get-key link now."
      ( delta_getkey "$p" >/dev/null 2>&1 ) &
    fi
  done; }
# Clones not selected in DENG stay asleep: Roblox's own background jobs kept starting them, and they crashed within
# seconds (segfault) about every hour. Android's background restriction stops that; selecting a clone again lifts it.
bg_policy(){ local p want mark; mkdir -p "$BASE/.bgoff" 2>/dev/null
  for p in "${ALLPK[@]}"; do want=allow
    [ ${#PICKED[@]} -gt 0 ] && [[ " ${APPS[*]} " != *" $p "* ]] && want=ignore
    mark=allow; [ -f "$BASE/.bgoff/$p" ] && mark=ignore
    [ "$mark" = "$want" ] && continue
    root "cmd appops set '$p' RUN_ANY_IN_BACKGROUND $want; cmd appops set '$p' RUN_IN_BACKGROUND $want" >/dev/null 2>&1
    if [ "$want" = ignore ]; then : > "$BASE/.bgoff/$p"; say "${p##*.} is not selected: it no longer starts in the background."
    else rm -f "$BASE/.bgoff/$p"; fi
  done
  for mark in "$BASE"/.bgoff/*; do [ -f "$mark" ] || continue; p=${mark##*/}   # uninstalled since: forget it
    [[ " ${ALLPK[*]} " == *" $p "* ]] || rm -f "$mark"; done; return 0; }
write_key(){ # key mode [pkg]   (mode is ignored now: every clone gets the key where its own Delta reads it)
  local key="$1" only="${3:-}" p f kt ok=0 bad=0 okc sdk=0 SDK=/storage/emulated/0/Delta/Internals/Cache/license
  local -a targets=() was=()
  # length checked separately: Android's regex engine caps {m,n} at 255, so {1,512} was ALWAYS invalid there
  # and every website push was rejected here (glibc allows it, which is why it passed off-phone)
  [ ${#key} -ge 1 ] && [ ${#key} -le 512 ] && [[ "$key" =~ ^[A-Za-z0-9._=-]+$ ]] || { echo 'invalid key'; return 1; }
  sd_cleanup >&2
  exec_map
  # one Delta Shared clone chosen = all of them (they read the same key file, and a running one could write its old key back)
  [ -n "$only" ] && [ "${EXE[$only]:-}" = sdelta ] && only=@sdelta
  for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = arceus ] && continue; nolua "$p" && continue   # the official app has no Delta to give a key to
    case "$only" in '') targets+=("$p");; @sdelta) [ "${EXE[$p]:-}" = sdelta ] && targets+=("$p");; *) [ "$p" = "$only" ] && targets+=("$p");; esac; done
  : > "$BASE/.keytrace"; ktrace "push: key_len=${#key} only=[${only}] apps=[${APPS[*]}] exec=[$(for p in "${APPS[@]}"; do printf '%s=%s ' "${p##*.}" "${EXE[$p]:-?}"; done)] targets=[${targets[*]}]"
  [ ${#targets[@]} -gt 0 ] || { ktrace "  no targets"; echo "no Delta clones ($ARX_NAME needs no key)"; return 1; }
  kt="$BASE/.key.$$"; ( umask 077; printf '%s' "$key" > "$kt" ); mkdir -p "$BASE/.keyput" 2>/dev/null
  for p in "${targets[@]}"; do root "pidof '$p'" >/dev/null 2>&1 && { root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; was+=("$p"); }; done
  [ ${#was[@]} -gt 0 ] && sleep 2
  for p in "${targets[@]}"; do
    # Delta Shared: one key file in /sdcard/Delta for all of them (written once; never create a per-clone folder for
    # them, that would make the clone look like a per-clone Delta)
    if [ "${EXE[$p]:-}" = sdelta ]; then
      [ $sdk = 0 ] && root "rm -f '${SDK%/*}/'license.deng.*.tmp" >/dev/null 2>&1
      [ $sdk = 0 ] && { put_key_file "$SDK" "$kt" "$key" create && sdk=1 || sdk=2; }
      if [ $sdk = 1 ]; then ok=$((ok+1)); printf '%s' "$key" > "$BASE/.keyput/$p"; else bad=$((bad+1)); rm -f "$BASE/.keyput/$p"; fi; continue
    fi
    # leftovers of a push that was cut off (agent restarted mid-write) hold a key copy: remove them first
    root "rm -f '$EXT_ROOT/$p/files/gloop/external/Internals/cache/'license.deng.*.tmp '$EXT_ROOT/$p/files/gloop/external/Internals/Cache/'license.deng.*.tmp" >/dev/null 2>&1
    okc=0   # Delta in its own folder: its own key file(s). Write BOTH case variants of the cache dir —
    # Android paths are case-sensitive and different Delta builds read cache/ vs Cache/, so cover both.
    local kc; for kc in cache Cache; do
      put_key_file "$EXT_ROOT/$p/files/gloop/external/Internals/$kc/license" "$kt" "$key" create && okc=1
    done
    while IFS= read -r f; do [ -n "$f" ] || continue
      case "$f" in "$EXT_ROOT/$p/files/gloop/external/Internals/cache/license"|"$EXT_ROOT/$p/files/gloop/external/Internals/Cache/license") continue;; esac
      put_key_file "$f" "$kt" "$key" && okc=1
    done < <(key_files "$p")
    if [ $okc = 1 ]; then ok=$((ok+1)); printf '%s' "$key" > "$BASE/.keyput/$p"; else bad=$((bad+1)); rm -f "$BASE/.keyput/$p"; fi
  done
  for p in "${targets[@]}"; do ktrace "  after $p: $(root "ls -la '$EXT_ROOT/$p/files/gloop/external/Internals/' '$EXT_ROOT/$p/files/gloop/external/Internals/cache/' 2>&1" | tr '\n' '|' | cut -c1-600)"; done
  ktrace "  keyfile kt=$kt exists=$([ -f "$kt" ] && echo yes || echo no) size=$(wc -c < "$kt" 2>/dev/null) | root sees: $(root "wc -c < '$kt'" 2>&1 | head -1)"
  rm -f "$kt"; root sync >/dev/null 2>&1
  # Remember WHEN this key went on, and force a re-test: the new key is unproven until a clone heartbeats in game with it.
  local kwp=''; [ $ok -gt 0 ] && { date +%s > "$BASE/.keypushed" 2>/dev/null; kwp=$(kw_keypushed); }
  DELAY=$(clone_delay)
  # Resume: clones that were running when the key was pushed, plus the key-check probe (parked while its link waited).
  # The other Delta clones stay held: they open only after the probe is in game on the NEW key (the key watcher).
  local -a resume=(); for p in "${was[@]}"; do resume+=("$p"); done
  [ -n "$kwp" ] && [ "$(mon_on)" = true ] && { printf '%s\n' "${resume[@]:-}" | grep -qxF "$kwp" || resume+=("$kwp"); }
  for p in "${resume[@]}"; do local u2; u2=$(want_url "$p"); if [ -n "$u2" ]; then rejoin_one "$p" "$u2"; else open_one "$p"; fi; [ "$p" = "${resume[-1]:-}" ] || sleep "$DELAY"; done
  scan_key
  ktrace "result ok=$ok bad=$bad restarted=${#was[@]}"
  echo "key saved on $ok clone(s)$([ $bad -gt 0 ] && echo ", failed on $bad")$([ ${#was[@]} -gt 0 ] && echo ", restarted ${#was[@]}")"
  [ $ok -gt 0 ] && [ $bad = 0 ]
}
one_pkg(){ # validate payload.pkg is one of our clones; echoes it or fails
  local want; want=$(jq -r '.pkg // empty' <<<"$1"); [ -n "$want" ] || return 1
  allowed "$want" || return 1
  local p; for p in "${APPS[@]}"; do [ "$p" = "$want" ] && { printf '%s' "$want"; return 0; }; done
  return 1
}
# ── EXPERIMENTAL, off the live fleet (dormant: reached only by a --restore/--uirejoin test flag or by a server
# command the website does not send yet, so the normal agent loop never runs any of this) ──
# #1 Cookie restore: seed a banked .ROBLOSECURITY into an empty clone so it boots already signed in, using Roblox's
# own webview->native cookie-migration store (the format the app reads now; the key names are how a non-root rival
# does it). With root we write the file straight in — no injected provider, no signing certificate. Then we launch and
# let Roblox hydrate, and clone_signed tells us whether a REAL native login took (the wall the old cookie path hit).
cr_xmlesc(){ printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
# When a seed+launch ends still signed out, this says WHY — so we stop blaming "hydration" blindly. The root seed only
# writes two prefs files and never touches the WebView cookie DB, so each signal below is independent evidence:
#   appStorage.json Username — the native login clone_signed looks for (the goal)
#   native-handler .ROBLOSECURITY after boot — did Roblox KEEP our seed, or wipe it during its own webview->native migration
#   webview cookie-DB rows — the Door's in-app CookieManager.setCookie (root can't write the DB, so a row = the Door ran ok)
#   coreinit ck + app auth log — was the Door even handed a cookie, and what did Roblox's auth layer say
signin_autopsy(){
  local pkg="$1"; local dd="/data/data/$pkg"
  echo "${pkg##*.}: — sign-in autopsy —"
  local as="$dd/files/appData/LocalStorage/appStorage.json" asz keys un
  asz=$(root "stat -c %s '$as' 2>/dev/null" 2>/dev/null)
  if [ -n "$asz" ]; then
    keys=$(root "cat '$as' 2>/dev/null" 2>/dev/null | jq -rc '[keys[]]' 2>/dev/null)
    un=$(root "cat '$as' 2>/dev/null" 2>/dev/null | jq -r '.Username // empty' 2>/dev/null)
    echo "    appStorage.json: ${asz}B keys=$keys Username=$([ -n "$un" ] && echo yes || echo NONE)"
  else
    echo "    appStorage.json: MISSING (app wrote no native session)"
  fi
  local nhx="$dd/shared_prefs/WebViewCookieHandlerNativeStorage.xml" nlen
  nlen=$(root "cat '$nhx' 2>/dev/null" 2>/dev/null | sed -n 's/.*name="\.ROBLOSECURITY">\(.*\)<\/string>.*/\1/p' | head -1 | tr -d '\n' | wc -c)
  echo "    native-handler .ROBLOSECURITY after boot: $([ "${nlen:-0}" -gt 50 ] && echo "present (${nlen}c)" || echo "GONE/empty — Roblox wiped our seed on boot")"
  local SQ W me rows; SQ=$(command -v sqlite3 2>/dev/null); me=$(id -u); W="$HOME/.autopsy.db"
  rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  root "cp '$dd/app_webview/Default/Cookies' '$W' 2>/dev/null; cp '$dd/app_webview/Default/Cookies-wal' '$W-wal' 2>/dev/null; chown $me:$me '$W' '$W-wal' 2>/dev/null; chmod 600 '$W' '$W-wal' 2>/dev/null" 2>/dev/null
  rows=$([ -n "$SQ" ] && "$SQ" "$W" "select count(*) from cookies where host_key like '%roblox.com' and name='.ROBLOSECURITY'" 2>/dev/null)
  rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  echo "    webview cookie-DB .ROBLOSECURITY rows: ${rows:-?}  (>0 = Door's in-app setCookie worked; 0 = Door no-op/threw)"
  echo "    coreinit ck seeded: $(root "grep -q 'name=\"ck\"' '$dd/shared_prefs/coreinit.xml' 2>/dev/null && echo yes || echo no" 2>/dev/null)"
  echo "    --- clone auth/login log (tokens blanked) ---"
  root "logcat -d 2>/dev/null" 2>/dev/null | grep -iE "$pkg|coreinit|com\.moons\.core\.InitProvider" | grep -iE "auth|login|logout|session|cookie|roblosecurity|signed|credential|account|unauthorized|401" | tail -20 | sed -E 's/\.ROBLOSECURITY[^ ;"<]*/.ROBLOSECURITY=<hidden>/g; s/[A-Za-z0-9_+\/=.-]{40,}/<long>/g' | sed 's/^/    /'
  echo "${pkg##*.}: — end autopsy —"
}
# Who does Roblox say this cookie is? 0 = alive (WHO = its answer), 2 = Roblox itself said signed out / banned, 4 = no
# answer (offline, rate limit, Roblox down), 5 = the account is locked or punished ("User is moderated": facelock, ban) but
# still signed in: it can come back, so it is never marked dead (dead ones are deleted after a day). Only 2 is dead: a lost connection must never mark a good cookie dead.
WHO=""
cookie_who(){ local r code i
  for i in 0 5 15 40; do [ "$i" = 0 ] || sleep "$i"
    r=$(curl -sS -m 20 -w '\n%{http_code}' -H "Cookie: .ROBLOSECURITY=$1" 'https://users.roblox.com/v1/users/authenticated' 2>/dev/null)
    code=${r##*$'\n'}; WHO=${r%$'\n'*}
    [ "$code" = 200 ] && jq -e '.id' <<<"$WHO" >/dev/null 2>&1 && return 0
    [ "$code" = 403 ] && grep -qi moderated <<<"$WHO" && return 5
    case "$code" in 401|403) jq -e '.errors' <<<"$WHO" >/dev/null 2>&1 && return 2;; esac
  done; return 4; }
# ---- scan a fresh upload fast ----
# Uploaded cookies arrive in the bank as 'new' (the server can't check them — wrong region resets them). The owner's
# phone checks them from its OWN connection: one lightweight Roblox call each, many at once, report live/dead + name back
# through cookie-result (same endpoint the sign-in uses). Runs in the background so it never holds up the heartbeat.
COOKIE_SCAN_AT=12   # cookies checked at the same time
cookie_scan_one(){ local id="$1" ck="$2" rr code body
  rr=$(curl -sS -m 15 -w '\n%{http_code}' -H "Cookie: .ROBLOSECURITY=$ck" 'https://users.roblox.com/v1/users/authenticated' 2>/dev/null)
  code=${rr##*$'\n'}; body=${rr%$'\n'*}
  if [ "$code" = 200 ] && jq -e '.id' <<<"$body" >/dev/null 2>&1; then
    jq -nc --argjson id "$id" --argjson u "$(jq '.id' <<<"$body")" --arg n "$(jq -r '.name // ""' <<<"$body")" --arg d "$(jq -r '.displayName // ""' <<<"$body")" '{id:$id,ok:true,rb_id:$u,name:$n,display:$d}'
  elif [ "$code" = 403 ] && grep -qi moderated <<<"$body"; then jq -nc --argjson id "$id" '{id:$id,code:403,dbg:"locked"}'
  elif [ "$code" = 401 ] || [ "$code" = 403 ]; then jq -nc --argjson id "$id" '{id:$id,dead:true}'   # Roblox says signed out
  else jq -nc --argjson id "$id" --argjson c "${code:-0}" '{id:$id,code:$c}'; fi; }   # couldn't verify (throttle/network): kept 'new', retried later
cookie_scan_run(){ local dir end total=0 nc n id ck
  dir=$(mktemp -d); end=$(( $(date +%s) + 240 ))   # a run is capped at 4 min / 1200 cookies so it can never run away
  while [ "$(date +%s)" -lt "$end" ] && [ "$total" -lt 1200 ]; do
    api GET /api/device/cookie-scan?n=30; [ "$HTTP" = 200 ] || break
    nc=$(jq '.cookies | length' <<<"$RESP" 2>/dev/null); [ "${nc:-0}" -gt 0 ] 2>/dev/null || break
    rm -f "$dir"/r.* 2>/dev/null; n=0
    while IFS=$'\t' read -r id ck; do [ -n "$id" ] || continue
      ( cookie_scan_one "$id" "$ck" > "$dir/r.$id" ) &
      n=$((n+1)); [ $((n % COOKIE_SCAN_AT)) = 0 ] && wait
    done < <(jq -r '.cookies[] | [(.id|tostring), .cookie] | @tsv' <<<"$RESP" 2>/dev/null)
    wait
    cat "$dir"/r.* 2>/dev/null | jq -sc '{results: .}' > "$dir/rep" 2>/dev/null
    [ -s "$dir/rep" ] && api POST /api/device/cookie-result "$(cat "$dir/rep")"
    total=$((total + n)); [ "${nc:-0}" -lt 30 ] && break   # last (partial) batch: nothing more to pull
  done
  rm -rf "$dir"; }
cookie_scan_tick(){ [ "$(cfg_num AUTOSCAN 1)" = 1 ] || return 0
  [ -f "$BASE/.wbusy" ] && return 0   # a command (e.g. a Start, which also talks to Roblox) is running: don't add load
  local lf="$BASE/.scan.pid" p; p=$(cat "$lf" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null && return 0
  ( echo $BASHPID > "$lf"; cookie_scan_run; rm -f "$lf" ) >/dev/null 2>&1 & }
# The hook inside an injected clone reads the handed-over cookie (coreinit.xml) at EVERY app start, wipes the clone's cookies
# and puts that one back. So the file may only live for the one sign-in it was written for: left behind, each reopen threw
# out the account the member had signed in by hand.
DATA_ROOT=/data/data
seed_clear(){ root "rm -f '$DATA_ROOT/$1/shared_prefs/coreinit.xml'" >/dev/null 2>&1; true; }
# every clone on the phone, picked or not; a file younger than 3 min can belong to a sign-in still under way
seed_sweep(){ local n; n=$(root "find $DATA_ROOT/*/shared_prefs -maxdepth 1 -name coreinit.xml -mmin +3 2>/dev/null | while IFS= read -r f; do grep -q 'name=\"ck\"' \"\$f\" && rm -f \"\$f\" && echo x; done | wc -l" 2>/dev/null | tr -cd '0-9')
  [ "${n:-0}" -gt 0 ] && say "Removed an old sign-in cookie left in $n clone(s): reopening no longer replaces the account signed in there"; return 0; }
cookie_restore(){ local rc; allowed "$1" && step_put "$1" cookie "$BASHPID"; cookie_seed "$@"; rc=$?; [ "$rc" = 0 ] || { rm -f "$ASD/$1" 2>/dev/null; : > "$BASE/.rescan"; }; allowed "$1" && seed_clear "$1"; step_off "$1"; return $rc; }
cookie_seed(){
  local pkg="$1" ck="$2"
  allowed "$pkg" || { echo 'unknown clone'; return 1; }
  is_clone "$pkg" || { echo "${pkg##*.}: not one of our clones"; return 1; }
  [ "${#ck}" -gt 50 ] || { echo "${pkg##*.}: cookie empty/too short"; return 3; }
  # Validate the cookie BEFORE spending 60s launching: an expired cookie can never hydrate, and the old flow blamed
  # "hydration" for it. If it's dead, say so plainly (the account needs a refresh/re-bank) and don't launch.
  local who uid uname
  cookie_who "$ck"; local wrc=$?; who="$WHO"
  # 2 = Roblox rejected the cookie (the auto sign-in marks it Dead in the bank), 4 = no answer (nothing is marked)
  [ "$wrc" != 2 ] || { echo "${pkg##*.}: ✗ cookie is expired/invalid ($(jq -r '.errors[0].message // "no auth"' <<<"$who" 2>/dev/null)) — Roblox says this account is signed out"; return 2; }
  [ "$wrc" != 5 ] || { [[ "${3:-}" =~ ^[0-9]+$ ]] && api POST /api/device/cookie-result "{\"results\":[{\"id\":$3,\"code\":403,\"dbg\":\"locked\"}]}"; echo "${pkg##*.}: this account is locked by Roblox (facelock or ban), trying the next one"; return 3; }
  [ "$wrc" = 0 ] || { echo "${pkg##*.}: Roblox did not answer, cookie not checked"; return 4; }
  uid=$(jq -r '.id // empty' <<<"$who" 2>/dev/null); uname=$(jq -r '.name // empty' <<<"$who" 2>/dev/null)
  # the bank learns which account this is (cookies are only checked here, when one is about to be used); $3 = its id in the
  # bank, $4 = accounts already on other clones of this phone: an unnamed cookie of one of those is skipped, not doubled
  CR_NAME="$uname"
  [[ "${3:-}" =~ ^[0-9]+$ ]] && api POST /api/device/cookie-result "$(jq -nc --argjson id "$3" --argjson u "$uid" --arg n "$uname" --arg d "$(jq -r '.displayName // empty' <<<"$who")" \
    --arg a "$(curl -sS -m 10 "https://thumbnails.roblox.com/v1/users/avatar-headshot?userIds=$uid&size=150x150&format=Png&isCircular=false" 2>/dev/null | jq -r '.data[0].imageUrl // empty' 2>/dev/null)" '{results:[{id:$id,ok:true,rb_id:$u,name:$n,display:$d,avatar:$a}]}')"
  [ -n "${4:-}" ] && [[ "$4" == *" ${uname,,} "* ]] && { echo "${pkg##*.}: skipping @$uname (already signed in on another clone)"; return 3; }
  echo "${pkg##*.}: cookie valid → @$uname ($uid); seeding…"
  mkdir -p "$ASD" 2>/dev/null; printf '%s %s\n' "$uname" "$(date +%s)" > "$ASD/$pkg"; : > "$BASE/.rescan"
  root "am force-stop $(fsu "$pkg")'$pkg'" >/dev/null 2>&1; sleep 1       # so it reads the seed fresh on next launch
  local dd="/data/data/$pkg" pf="/data/data/$pkg/shared_prefs/WebViewCookieHandlerNativeStorage.xml" now owner wrote
  now=$(( $(date +%s) * 1000 ))
  # the native cookie handler value + the "already migrated" markers, so the app trusts the cookie as its own session
  local xml="<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name=\".ROBLOSECURITY\">$(cr_xmlesc "$ck")</string>
    <long name=\".ROBLOSECURITY__write_time\" value=\"$now\" />
    <string name=\".ROBLOSECURITY__write_source\">MIGRATION</string>
    <boolean name=\"__migrated_from_webview_v5__\" value=\"true\" />
</map>"
  # su only WRITES; Termux feeds the bytes on stdin (reading a Termux-private file AS root is unreliable under Magisk —
  # the same proven method as the key/script push)
  printf '%s' "$xml" | root "mkdir -p '$dd/shared_prefs' && cat > '$pf'" >/dev/null 2>&1
  owner=$(root "stat -c '%u:%g' '$dd'" 2>/dev/null)
  [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] && root "chown '$owner' '$pf'; chmod 660 '$pf'; restorecon '$pf' 2>/dev/null; true" >/dev/null 2>&1
  # copy a sibling pref's SELinux label so the app is allowed to read this new file
  root "s=\$(ls '$dd/shared_prefs/'*.xml 2>/dev/null | grep -v WebViewCookieHandlerNativeStorage | head -1); [ -n \"\$s\" ] && chcon --reference \"\$s\" '$pf' 2>/dev/null; true" >/dev/null 2>&1
  wrote=$(root "cat '$pf' 2>/dev/null" 2>/dev/null); [ "${#wrote}" -gt 50 ] || { echo "${pkg##*.}: prefs write failed"; return 1; }
  # shortcut: we do NOT touch the webview Cookies sqlite — recent Chromium encrypts the value with an OS-keystore key, so
  # a plaintext insert would not be read back; the native handler above is where Roblox keeps its session. (webview DB skipped)
  # Hand the cookie to the in-clone Door provider (baked into the GL00M-door clone build). It runs on boot and installs the
  # session through the WebView CookieManager API from INSIDE the app — the one step root can't do from outside, which is
  # why the prefs/native-storage write alone never hydrated. Clones without the provider just ignore this file.
  local dpf="$dd/shared_prefs/coreinit.xml"
  local dxml="<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name=\"ck\">$(cr_xmlesc "$ck")</string>
</map>"
  printf '%s' "$dxml" | root "mkdir -p '$dd/shared_prefs' && cat > '$dpf'" >/dev/null 2>&1
  [[ "$owner" =~ ^[0-9]+:[0-9]+$ ]] && root "chown '$owner' '$dpf'; chmod 660 '$dpf'; restorecon '$dpf' 2>/dev/null; true" >/dev/null 2>&1
  root "s=\$(ls '$dd/shared_prefs/'*.xml 2>/dev/null | grep -vE 'coreinit|WebViewCookieHandlerNativeStorage' | head -1); [ -n \"\$s\" ] && chcon --reference \"\$s\" '$dpf' 2>/dev/null; true" >/dev/null 2>&1
  echo "${pkg##*.}: seeded session — launching to verify…"
  open_one "$pkg" >/dev/null 2>&1
  local i signed=false
  for i in $(seq 1 12); do sleep 5; SIGNED_T[$pkg]=0; [ "$(clone_signed "$pkg")" = true ] && { signed=true; break; }; done
  if [ "$signed" = true ]; then seed_clear "$pkg"; step_off "$pkg"   # signed in: from here it is opening and joining like any clone
    echo "${pkg##*.}: ✓ signed in natively — restore works"
    # Last mile of the Lynx goal: it's signed in but sitting at the Roblox lobby. Send it into the configured game now
    # (same deep-link join the monitor uses) so it goes lobby → map instead of idling at home. If no place/server is set,
    # leave it at the lobby (nothing to join). The monitor keeps it in game from here.
    local ju; ju=$(want_url "$pkg" 2>/dev/null)
    if [ -n "$ju" ]; then echo "${pkg##*.}: joining the game…"; rejoin_one "$pkg" "$ju" >/dev/null 2>&1
    else echo "${pkg##*.}: signed in, but no place/server is set — set the map to auto-join"; fi
    return 0
  fi
  echo "${pkg##*.}: ✗ still signed out after 60s (Roblox did not hydrate a native session from the cookie)"
  signin_autopsy "$pkg"
  return 1
}
# #2 UI rejoin fallback: if a clone is stuck on Roblox's own disconnect/reconnect dialog, tap Reconnect with root input
# instead of a full relaunch — game-agnostic, needs no Delta. A safety net for when the heartbeat relaunch is slow or
# Delta is down. Does nothing unless a reconnect button is actually on screen. Reuses ui_dump/ui_bounds/ui_tap.
ui_reconnect(){
  local pkg="$1"; allowed "$pkg" || { echo 'unknown clone'; return 1; }
  root "pidof '$pkg'" >/dev/null 2>&1 || { echo "${pkg##*.}: not running"; return 1; }
  root "monkey -p '$pkg' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; sleep 2    # bring its dialog to the front
  local xml b; xml=$(ui_dump)
  b=$(ui_bounds "$xml" "Reconnect|Rejoin|Try Again|Coba Lagi|Sambung lagi|Retry")
  [ -n "$b" ] && { ui_tap "$b" && { echo "${pkg##*.}: tapped reconnect"; return 0; }; }
  echo "${pkg##*.}: no reconnect button on screen"; return 1
}
# test input for the two above: a cookie/pkg straight from the command line, or @file to avoid pasting a long cookie
_arg_or_file(){ case "$1" in @*) cat "${1#@}" 2>/dev/null;; *) printf '%s' "$1";; esac; }

# #1a On-phone clone injector. Turns an installed clone into a provider-injected, signed clone so the baked Door provider
# can sign it in natively from INSIDE the app (the WebView CookieManager step root cannot do from outside). Self-provisions
# the Termux tools, fetches dengject.py + the generic Door dex from the repo, patches the clone's OWN apk (no resource
# recompile — appcloner's custom resources break aapt), re-signs and reinstalls. Heavy (pulls the ~100MB clone apk) but
# runs once per clone; door_injected() is true afterwards so it is skipped.
DOOR_RAW="https://raw.githubusercontent.com/dengjiangbin/deng-tool-rejoin/main"
dlog(){ printf '[%s]   door: %s\n' "$(date '+%m-%d %H:%M:%S')" "$1" >> "$BASE/agent.log" 2>/dev/null; }
# Hook mode leaves the manifest byte-identical to the original, so there's nothing in dumpsys to grep. We instead keep a
# marker holding the injected clone's apk path; a reinstall (clean apk) changes that path, so the marker self-invalidates
# and the clone is correctly seen as un-injected. Written on a successful inject (below).
# A kept "clean original" that itself carries DENG's build is not one (an earlier agent kept the pulled apk of a clone whose
# mark was lost). Checked once per file, the answer kept beside it.
door_clean_orig(){ local f="$BASE/door/orig/$1.apk" k="$BASE/door/orig/$1.ok" sz was='' v=''
  [ -s "$f" ] || return 1; sz=$(stat -c '%s.%Y' "$f" 2>/dev/null); { read -r was; read -r v; } 2>/dev/null < "$k"
  if [ "$was" != "$sz" ]; then
    v=$(python3 -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1]); print(int(not any(x.endswith(".dex") and b"Lcom/moons/core/InitProvider;" in z.read(x) for x in z.namelist())))' "$f" 2>/dev/null); [ "$v" = 1 ] || v=0
    printf '%s\n%s\n' "$sz" "$v" > "$k"; fi
  [ "$v" = 1 ]; }
door_injected(){ local p="${1:-}" mk cur
  [ -n "$p" ] || return 1
  mk="$BASE/door/inj/$p"; [ -s "$mk" ] || return 1
  cur=$(root "pm path '$p'" 2>/dev/null | sed -n 's/^package://p' | head -1)
  [ -n "$cur" ] && [ "$cur" = "$(cat "$mk" 2>/dev/null)" ] && return 0
  rm -f "$mk" 2>/dev/null; return 1; }
# Door readiness for the dashboard: none (not injected) → injected (door in, boot not yet verified) → ready (booted clean).
# door_injected is a dumpsys grep, so cache it ~60s — probe_status asks per clone every heartbeat.
door_injected_cached(){ local p="$1" nowt; nowt=$(date +%s)
  [ -n "${DOORJ_T[$p]:-}" ] && [ $((nowt - DOORJ_T[p])) -lt 60 ] && { echo "${DOORJ_V[$p]:-false}"; return; }
  local r=false; door_injected "$p" && r=true; DOORJ_V[$p]=$r; DOORJ_T[$p]=$nowt; echo "$r"; }
# "ready" marker is written by door_test ONLY after a clean boot (no FATAL crash); door_inject clears it on every (re)build.
door_field(){ local p="$1"
  # Fast path: a clone we've never injected has no cached clean original and no ready marker — it's 'none', and we skip
  # the dumpsys entirely (keeps probe_status cheap: only ever-injected clones pay for the injected-check).
  [ -f "$BASE/door/orig/$p.apk" ] || [ -f "$BASE/door/ready/$p" ] || { echo none; return; }
  [ "$(door_injected_cached "$p")" = true ] || { echo none; return; }
  [ -f "$BASE/door/ready/$p" ] && echo ready || echo injected; }
# Stale = this clone's door was built by an OLDER injector than the one in this agent (INJECTOR_REV), AND we have a cached
# clean original to rebuild it from. We never rebuild a clone we can't rebuild cleanly (no cached original → not stale), so
# Start can't log a clone out that it couldn't bring back.
door_stale(){ local p="$1" r
  door_injected "$p" || return 1
  [ -s "$BASE/door/orig/$p.apk" ] || return 1
  r=$(cat "$BASE/door/inj/$p.rev" 2>/dev/null); [ "${r:-0}" -lt "$INJECTOR_REV" ] 2>/dev/null; }
# Called at the top of every Start path: if the clone's door is behind, force-rebuild it with the current injector BEFORE
# it launches, so an injector fix rolls out on the next Start. A rebuild reinstalls the clone (its session resets), so the
# normal Start auto-sign-in brings it back from the bank. No-op unless auto-inject is on and the clone is actually stale.
# A rebuild (pm uninstall + reinstall for the floating fix) wipes the clone's native session, so a clone that the member
# signed in by hand would come back empty. Bank its own live cookie first (the account's own cookie, read from this
# clone's cookie store on disk), so the auto sign-in can put the SAME account straight back after the rebuild. Idempotent
# on the server (same cookie is re-tagged, not duplicated); only for a clone that really is signed in right now.
bank_live(){ [ "$(cfg_num AUTOBANK 1)" = 1 ] || return 0; is_clone "$1" || return 0
  [ "$(clone_signed "$1")" = true ] || return 0; local r; r=$(capture_one "$1" 2>/dev/null | tr '\n' ' ' | cut -c1-120)
  dlog "pre-rebuild bank ${1##*.}: ${r:-no cookie}"; }
# A reinstall wipes the clone's login (owner, Dec 28: a signed-in account is never disturbed, on a fresh download or later).
# True = do not reinstall: an account is signed in, or it cannot be told right now (nothing readable, Roblox not answering).
door_keep(){ local p="$1" f="/data/data/$1" t ck rc; WHO=''
  SIGNED_T[$p]=0; [ "$(clone_signed "$p")" = true ] && return 0
  t=$(root "[ -d '$f' ] && { [ -s '$f/files/appData/LocalStorage/appStorage.json' ] && cat '$f/files/appData/LocalStorage/appStorage.json' || echo none; }" 2>/dev/null)
  [ "$t" = none ] || jq -e 'type=="object" and ((.Username // "")=="")' <<<"$t" >/dev/null 2>&1 || return 0
  # never injected: a cookie in there is the member's own sign-in, not one DENG handed over. A dead one is no sign-in
  door_injected "$p" && return 1
  command -v sqlite3 >/dev/null 2>&1 || pkg install -y sqlite >/dev/null 2>&1
  ck=$(ps_clone_cookie "$p") || return 1
  [ "${#ck}" -gt 50 ] || return 1
  cookie_who "$ck"; rc=$?; [ "$rc" != 2 ]; }
door_refresh(){ local p="$1" rev ap carries
  [ "$(cfg_num INJECT 1)" = 1 ] || return 0
  is_clone "$p" || return 0
  door_keep "$p" && { door_injected "$p" || dlog "${p##*.}: an account is signed in, clone left as it is"; return 0; }
  # Missing Door → inject it (needed for sign-in on EVERY Android version — this part never changes). Only case where we
  # touch a clone that isn't already injected.
  door_injected "$p" || { bank_live "$p"; door_inject "$p" >/dev/null 2>&1; return 0; }
  # A rebuild for the windows: Android 12 only (owner, Dec 28). 13 and newer open clones in Android's own windows, 11 and
  # older need nothing; both are never reinstalled for it.
  is_a12 || return 0
  # Does the installed clone actually carry AppCloner's floating runtime (assets/natives_sec_blob.dat)? A clone cloned
  # without "Floating app" has nothing to change, so it is never reinstalled for nothing.
  ap=$(root "pm path '$p'" 2>/dev/null | sed -n 's/^package://p' | head -1); carries=0
  [ -n "$ap" ] && root "unzip -l '$ap' 2>/dev/null | grep -q 'natives_sec_blob\.dat'" 2>/dev/null && carries=1
  # rebuild only when THIS agent's injector is newer than the clone's door
  rev=$(cat "$BASE/door/inj/$p.rev" 2>/dev/null); [ "${rev:-0}" -ge "$INJECTOR_REV" ] 2>/dev/null && return 0
  { [ "$carries" = 1 ] && [ -s "$BASE/door/orig/$p.apk" ]; } || { printf '%s' "$INJECTOR_REV" > "$BASE/door/inj/$p.rev" 2>/dev/null; return 0; }
  dlog "${p##*.}: A12 floating clone — rebuilding to injector rev $INJECTOR_REV before launch…"
  echo "${p##*.}: updating clone to the floating build (a few min), then signing back in…"
  bank_live "$p"; door_inject "$p" 1 >/dev/null 2>&1; return 0; }
# Below Android 12 a clone must carry AppCloner's floating files exactly as its original has them. Two DENG builds did not:
#  - Dec 25-27 (v1.1.1-v1.5.8): the Android 12 patch went into the floating file on every Android; there the window cannot be
#    selected and ignores the portrait lock.
#  - Dec 27-28 (v1.5.9-v1.8.0): floating was skipped altogether. In a clone AppCloner built WITH floating, only the floating
#    code puts each screen's real theme back (the manifest holds Theme.Dialog), so Roblox crashed at its first screen on
#    every launch: "You need to use a Theme.AppCompat theme" (the owner's litesc, Dec 28).
# "Bad" = below Android 12, the clone was built by an OLDER injector than this agent's (INJECTOR_REV) AND it was cloned WITH
# AppCloner floating. Both older-injector eras produced a wrong below-A12 build of a floating clone (window unusable, or the
# theme crash above); the current injector's off build (neuter + themes restored) is correct, so once a clone carries this
# agent's injector rev it is never bad again — no churn loop. A clone cloned WITHOUT floating was always fine below A12.
# The floating-built answer is read once from the cached clean original and kept per installed app.
# v1.8.2: the right build below Android 12 is floating exactly as AppCloner cloned it (dengject "keep"): "off" plays but
# opens full screen (owner's litesc, Dec 28 23:42). Two wrong builds went to every phone at once before, so this one is
# switched on per phone by the website (heartbeat answer .wk, kept in $BASE/.winkeep): the owner's phone first. With it on
# the injector rev is 4 there, so every floating clone built before gets the keep build in place, one clone first, with the
# same rescue. Without it this agent behaves exactly like v1.8.1.
# v1.8.5 (owner, Dec 29, after DEV proved it): the same on Android 13 and newer. Floating is the clone maker's work on every
# version but Android 12 (31, 32), where it still gets the crash patch; everywhere else DENG only adds the door.
win_keep(){ local s; s=$(android_sdk); [ "$s" -gt 0 ] 2>/dev/null || return 1; case "$s" in 31|32) return 1;; esac; [ "$(cat "$BASE/.winkeep" 2>/dev/null)" = 1 ]; }
inj_rev(){ if win_keep; then echo 4; else echo "$INJECTOR_REV"; fi; }
# v1.8.4, the cause at last (owner's DEV report, Dec 29): the Android 12 patch reused a register that the floating code needs
# further down as a window type, so every main window of a patched clone became an OVERLAY. Overlays ignore task order: a
# tapped clone never came to the front and the keyboard went to whichever clone's overlay lay on top. A clone built that way
# with no clean original kept (its mark was lost, the dashboard calls it "original") is repaired as it is installed
# (dengject "keep" on a clone that already carries DENG's build); win_bad_now finds those. Only with the website's go.
win_bad_now(){ local p="$1" D="$BASE/door" ap was='' v='' rev   # no clean original: does the installed clone carry DENG's build?
  win_keep && [ -s "$D/deng.jks" ] || return 1
  rev=$(cat "$D/inj/$p.rev" 2>/dev/null); [ "${rev:-0}" -lt "$(inj_rev)" ] 2>/dev/null || return 1
  { read -r was; read -r v; } 2>/dev/null < "$D/inj/$p.pat"
  # the answer is kept 10 minutes before the installed file is looked at again (this runs with every status report)
  if [ -n "$was" ] && [ $(( $(date +%s) - $(stat -c %Y "$D/inj/$p.pat" 2>/dev/null || echo 0) )) -lt 600 ]; then [ "$v" = 1 ]; return; fi
  ap=$(root "pm path '$p'" 2>/dev/null | sed -n 's/^package://p' | head -1); [ -n "$ap" ] || return 1
  if [ "$was" = "$ap" ]; then touch "$D/inj/$p.pat" 2>/dev/null
  else local rd="$ap"; [ -r "$ap" ] || { rd="$D/w-pat.apk"; root "cat '$ap'" > "$rd" 2>/dev/null; }   # the app file is not readable everywhere without root
    v=$(python3 -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1]); n=z.namelist()
print(int("assets/natives_sec_blob.dat" in n and any(x.endswith(".dex") and b"Lcom/moons/core/InitProvider;" in z.read(x) for x in n)))' "$rd" 2>/dev/null); [ "$v" = 1 ] || v=0
    [ "$rd" = "$ap" ] || rm -f "$rd"
    mkdir -p "$D/inj"; printf '%s\n%s\n' "$ap" "$v" > "$D/inj/$p.pat"; fi
  [ "$v" = 1 ]; }
win_bad(){ local p="$1" D="$BASE/door" ap was='' v='' rev sdk
  sdk=$(android_sdk); [ "$sdk" -gt 0 ] && { [ "$sdk" -lt 31 ] || win_keep; } || return 1   # v1.8.5: Android 13 and newer too, once the website says keep (never 12)
  [ -s "$D/inj/$p" ] && [ -s "$D/orig/$p.apk" ] && door_clean_orig "$p" || { win_bad_now "$p"; return; }
  [ -s "$D/deng.jks" ] || return 1
  rev=$(cat "$D/inj/$p.rev" 2>/dev/null); [ "${rev:-0}" -lt "$(inj_rev)" ] 2>/dev/null || return 1   # current injector → ok
  ap=$(cat "$D/inj/$p"); { read -r was; read -r v; } 2>/dev/null < "$D/inj/$p.win"
  if [ "$was" != "$ap" ]; then
    v=$(python3 -c 'import sys,zipfile
K="com.applisto.appcloner.originalTheme"; m=zipfile.ZipFile(sys.argv[1]).read("AndroidManifest.xml")
print(int(K.encode() in m or K.encode("utf-16-le") in m))' "$D/orig/$p.apk" 2>/dev/null); [ "$v" = 1 ] || v=0
    printf '%s\n%s\n' "$ap" "$v" > "$D/inj/$p.win"; fi
  [ "$v" = 1 ]; }
# The clone is updated in place (same package, same DENG signature), which keeps its login. Nothing is
# uninstalled: if Android refuses the update, the clone stays as it was.
win_fix(){ local pkg="$1" up url WIN_UPD=1
  win_bad "$pkg" && { door_injected "$pkg" || win_keep; } || { echo 'nothing to fix on this clone'; return 1; }
  up=$(root "pidof '$pkg'" 2>/dev/null); bank_live "$pkg"
  door_inject "$pkg" 1 >/dev/null 2>&1 || { echo 'the fix could not be installed, the clone is unchanged'; return 1; }
  if [ -n "$up" ]; then url=$(want_url "$pkg"); if [ -n "$url" ]; then rejoin_one "$pkg" "$url"; else open_one "$pkg"; fi >/dev/null 2>&1; fi
  dlog "${pkg##*.}: window fixed by an update in place"; echo "window fixed: $pkg"; return 0; }
# The same fix without a button (owner, Dec 28): done when a clone is about to open anyway (Start, Rejoin, the monitor), never
# on one that is playing. The first fixed clone of a phone must be seen back in the game before another one is touched, and a
# clone that refused twice is left alone. The Termux monitor hands a clone over through winbad/ (may be fixed) and winreq/.
# A phone that gave up (a fixed clone could not open) gets one fresh try whenever a newer injector arrives: the agent stamps
# $WINS/rev with INJECTOR_REV, and a change there clears the old give-up/proven state so the fix is attempted again. Again
# the first fixed clone of the phone must be seen playing before another is touched.
WINS="$BASE/door/winauto"; WINB="${C616_CFG%/*}/winbad"; WINR="${C616_CFG%/*}/winreq"
win_due(){ local n='' ap=''
  read -r n 2>/dev/null < "$WINS/rev"
  local ir; ir=$(inj_rev); if [ "${n:-0}" != "$ir" ] && [ ! -s "$WINS/pending" ]; then mkdir -p "$WINS"; rm -f "$WINS/failed" "$WINS/proven" "$WINS"/no.*; echo "$ir" > "$WINS/rev"; fi; n=''
  [ ! -f "$WINS/failed" ] || return 1; win_bad "$1" || return 1; [ ! -s "$WINS/pending" ] || [ -f "$WINS/proven" ] || return 1
  read -r n ap 2>/dev/null < "$WINS/no.$1"; [ "$ap" != "$(cat "$BASE/door/inj/$1" 2>/dev/null)" ] || [ "${n:-0}" -lt 2 ]; }
win_auto(){ local p="$1" n='' ap='' t; allowed "$p" && win_due "$p" || return 0; mkdir -p "$WINS"
  # one at a time: a Start pressed while the hand-over is already fixing waits, then finds nothing left to do
  until mkdir "$WINS/lk" 2>/dev/null; do t=$(cat "$WINS/lk/pid" 2>/dev/null)
    if [[ "$t" =~ ^[0-9]+$ ]]; then kill -0 "$t" 2>/dev/null || rm -rf "$WINS/lk"
    elif [ $(( $(date +%s) - $(stat -c %Y "$WINS/lk" 2>/dev/null || date +%s) )) -gt 10 ]; then rm -rf "$WINS/lk"; fi; sleep 1; done
  echo "$BASHPID" > "$WINS/lk/pid"; win_due "$p" || { rm -rf "$WINS/lk"; return 0; }; rm -f "$WINB/$p"
  dlog "${p##*.}: fixing its window before it opens"
  ( while sleep 20; do busy_mark "$p"; done ) >/dev/null 2>&1 & t=$!; busy_mark "$p"   # the monitor leaves it alone meanwhile
  if root "pidof '$p'" >/dev/null 2>&1; then quiet_stop "$p"; sleep 1; fi
  ap=$(cat "$BASE/door/inj/$p" 2>/dev/null)
  if win_fix "$p" >/dev/null 2>&1; then rm -f "$WINS/no.$p"; printf '%s %s\n' "$p" "$(date +%s)" > "$WINS/pending"
  else read -r n _ 2>/dev/null < "$WINS/no.$p"; [[ "$n" =~ ^[0-9]+$ ]] || n=0; printf '%s %s\n' "$((n+1))" "$ap" > "$WINS/no.$p"; step_off "$p"; dlog "${p##*.}: window not fixed, opened as it was"; fi
  kill "$t" 2>/dev/null; wait "$t" 2>/dev/null; rm -rf "$WINS/lk"; return 0; }
# A fixed clone that cannot open any more (v1.8.0; the owner's litesc crashed at Roblox's first screen for five hours after
# its fix, Dec 28). How many times it crashed since a moment: Android's own crash list, read with root.
win_crashes(){ local p="$1" c=''
  # v2.0.1: the crash list carries no year, so around New Year a plain text compare counted Dec 31 crashes as "after" a
  # Jan 1 moment and missed Jan 1 crashes after a Dec 31 one. A line later than now is last year's; no moment = all.
  local n=''; n=$(date -d "@$(( $(date +%s) + 60 ))" '+%m-%d %H:%M:%S' 2>/dev/null) || n=''
  if [ "${2:-0}" -gt 0 ] 2>/dev/null; then c=$(date -d "@$2" '+%m-%d %H:%M:%S' 2>/dev/null) || c=''; fi
  root "logcat -b crash -d 2>/dev/null" 2>/dev/null | tail -n 4000 | awk -v c="$c" -v n="$n" -v p="Process: $p," 'index($0, p) { t = substr($1 " " $2, 1, 14)
    if (c == "" || n == "") ok = (c == "" || t >= c); else if (c <= n) ok = (t >= c && t <= n); else ok = (t >= c || t <= n)
    if (ok) k++ } END { print k + 0 }'; }
win_reopen(){ local u=''; [ -f "$OFFD/$1" ] || [ "$(mon_on)" != true ] || { u=$(want_url "$1"); if [ -n "$u" ]; then rejoin_one "$1" "$u"; else open_one "$1"; fi; }; }
# The build it had before the fix is put back, in place and signed in as it was, and this phone is not fixed by itself again
# until an agent with a newer injector arrives (INJECTOR_REV). Emptying caches first was tried on the owner's phone and changed nothing.
win_rescue(){ local p="$1" t='' ap=''
  mkdir "$WINS/lk" 2>/dev/null || return 0; echo "$BASHPID" > "$WINS/lk/pid"
  ( while sleep 20; do busy_mark "$p"; done ) >/dev/null 2>&1 & t=$!; busy_mark "$p"
  if root "pidof '$p'" >/dev/null 2>&1; then quiet_stop "$p"; sleep 1; fi
  dlog "${p##*.}: does not open after the window fix, putting back the build from before it"
  local WIN_UPD=1 WIN_BACK=1
  if door_inject "$p" 1 >/dev/null 2>&1; then dlog "${p##*.}: the build from before the fix is back"; else dlog "${p##*.}: the build from before the fix could not be installed"; fi
  ap=$(cat "$BASE/door/inj/$p" 2>/dev/null); printf '2 %s\n' "$ap" > "$WINS/no.$p"
  : > "$WINS/failed"; rm -f "$WINS/pending" "$WINS/try.$p" "$WINB/$p"
  kill "$t" 2>/dev/null; wait "$t" 2>/dev/null; rm -rf "$WINS/lk"; win_reopen "$p"; return 0; }
# every heartbeat: the fixed clone plays again -> the others may follow; then the hand-over with the Termux monitor
win_tick(){ local p='' t='' s f u now
  if read -r p t 2>/dev/null < "$WINS/pending"; then now=$(date +%s); [[ "${t:-}" =~ ^[0-9]+$ ]] || t=0
    s=$(jq -r --arg p "$p" '.list[]? | select(.pkg==$p) | .state' <<<"$1" 2>/dev/null)
    case "$s" in ingame|idle) [ $(( now - t )) -lt 90 ] || { : > "$WINS/proven"; rm -f "$WINS/pending" "$WINS/try.$p"; dlog "${p##*.}: plays again after the window fix";  };;
      '') [[ " ${APPS[*]} " == *" $p "* ]] || rm -f "$WINS/pending" "$WINS/try.$p";;
      *) u=$(cat "$WINS/lk/pid" 2>/dev/null); if [[ "$u" =~ ^[0-9]+$ ]] && ! kill -0 "$u" 2>/dev/null; then rm -rf "$WINS/lk"; fi   # a rescue that died
        if [ $(( now - t )) -ge 150 ] && [ ! -f "$OFFD/$p" ] && [ ! -d "$WINS/lk" ]; then
          if [ "$(win_crashes "$p" "$t")" -ge 3 ] || { [ $(( now - t )) -ge 1800 ] && [ "$s" = opening ]; }; then ( win_rescue "$p" ) >/dev/null 2>&1 & fi; fi;; esac; fi
  for p in "${APPS[@]}"; do if win_due "$p"; then [ -f "$WINB/$p" ] || { mkdir -p "$WINB"; : > "$WINB/$p"; }; else rm -f "$WINB/$p"; fi; done
  for f in "$WINR"/*; do [ -f "$f" ] || continue; p=${f##*/}; rm -f "$f"; [[ " ${APPS[*]} " == *" $p "* ]] || continue
    ( win_auto "$p"; [ -f "$OFFD/$p" ] || [ "$(mon_on)" != true ] || { u=$(want_url "$p"); if [ -n "$u" ]; then rejoin_one "$p" "$u"; else open_one "$p"; fi; } ) >/dev/null 2>&1 &
    break; done; return 0; }   # one at a time

door_tools(){   # manifest patch is pure-python stdlib now (no pyaxml/lxml); still need keytool+apksigner to sign
  command -v python3 >/dev/null 2>&1 || pkg install -y python >/dev/null 2>&1
  command -v keytool >/dev/null 2>&1 || pkg install -y openjdk-17 >/dev/null 2>&1
  command -v apksigner >/dev/null 2>&1 || pkg install -y apksigner >/dev/null 2>&1
  command -v python3 >/dev/null 2>&1 && command -v apksigner >/dev/null 2>&1 && command -v keytool >/dev/null 2>&1
}
# The re-signed injected clone is a fresh app identity, so it starts with no permissions. pm install -g grants runtime
# permissions, but All Files Access (MANAGE_EXTERNAL_STORAGE) is a special app-op that -g does NOT cover — and the
# executor (Arceus X / Delta) needs it to reach its /sdcard script folder. Root grants it with appops, so the user never
# has to toggle it by hand. Idempotent; safe to call every time.
# v1.8.3, "display over other apps": AppCloner's floating turns every dialog and pop-up of the clone into an overlay window
# (FloatingApp\$2: window type 2 -> 2038), the text box Roblox opens for the keyboard included, keeps its rotation lock with
# an overlay, and asks for this permission when it starts. A clone DENG re-signed is a new app to Android and has lost it:
# no keyboard, portrait lock ignored (owner's DEV, Dec 29, with floating exactly as cloned). Given back with the rest;
# for now only on the phones the website switched the keep build on for.
door_overlay(){ local p="$1"; win_keep || return 0
  case "$(root "appops get '$p' SYSTEM_ALERT_WINDOW 2>/dev/null" 2>/dev/null)" in *allow*) return 0;; esac
  root "appops set '$p' SYSTEM_ALERT_WINDOW allow 2>/dev/null; cmd appops set '$p' SYSTEM_ALERT_WINDOW allow 2>/dev/null; true" >/dev/null 2>&1
  dlog "${p##*.}: display over other apps → $(root "appops get '$p' SYSTEM_ALERT_WINDOW 2>/dev/null" 2>/dev/null | grep -oiE 'allow|ignore|deny|default' | head -1 || echo '?')"; }
door_grant(){ local p="$1" cur; door_overlay "$p"
  cur=$(root "appops get '$p' MANAGE_EXTERNAL_STORAGE 2>/dev/null; cmd appops get '$p' MANAGE_EXTERNAL_STORAGE 2>/dev/null" 2>/dev/null)
  case "$cur" in *allow*) return 0;; esac   # already granted — nothing to do, no log noise
  root "appops set --user 0 '$p' MANAGE_EXTERNAL_STORAGE allow 2>/dev/null; appops set '$p' MANAGE_EXTERNAL_STORAGE allow 2>/dev/null; cmd appops set '$p' MANAGE_EXTERNAL_STORAGE allow 2>/dev/null; pm grant '$p' android.permission.READ_EXTERNAL_STORAGE 2>/dev/null; pm grant '$p' android.permission.WRITE_EXTERNAL_STORAGE 2>/dev/null; true" >/dev/null 2>&1
  cur=$(root "appops get '$p' MANAGE_EXTERNAL_STORAGE 2>/dev/null; cmd appops get '$p' MANAGE_EXTERNAL_STORAGE 2>/dev/null" 2>/dev/null)
  dlog "${p##*.}: all-files access → $(printf '%s' "$cur" | grep -oiE 'allow|ignore|deny|default' | head -1 || echo '?')"; }
# One build at a time: Start and the auto sign-in both prepare clones, in the same scratch folder. The second one waits,
# and finds the clone ready.
door_inject(){ local lk="$BASE/door/inj.lk" h rc k=''; mkdir -p "$BASE/door"
  [ "${WIN_UPD:-}" = 1 ] || ! door_keep "$1" || { dlog "${1##*.}: an account is signed in, not reinstalled"; echo 'an account is signed in, clone left as it is'; return 4; }
  until mkdir "$lk" 2>/dev/null; do h=$(cat "$lk/pid" 2>/dev/null)
    if [[ "$h" =~ ^[0-9]+$ ]]; then kill -0 "$h" 2>/dev/null || rm -rf "$lk"
    elif [ $(( $(date +%s) - $(stat -c %Y "$lk" 2>/dev/null || date +%s) )) -gt 10 ]; then rm -rf "$lk"; fi; sleep 1; done
  echo "$BASHPID" > "$lk/pid"; STEP_K=''
  door_build "$@"; rc=$?
  rm -rf "$lk"; STEP_K=''; read -r k _ 2>/dev/null < "$STEPD/$1"
  if [ "$k" = prep ]; then if [ $rc = 0 ]; then step_off "$1"; else step_put "$1" fail "$(date +%s)"; fi; fi
  return $rc; }
door_build(){
  local pkg="$1" force="${2:-0}" D="$BASE/door" W="$BASE/door/w-inj" uid fmode; uid=$(id -u)
  fmode=off; is_a12 && fmode=fix; win_keep && fmode=keep   # A12: floating on with its crash patched; below A12 with the website's go: floating exactly as cloned; else off with the real themes
  [ "${WIN_BACK:-}" = 1 ] && fmode=fix   # win_rescue: the build a clone had before its window fix (it is known to play)
  allowed "$pkg" || { echo 'unknown clone'; return 1; }
  is_clone "$pkg" || { echo "${pkg##*.}: not one of our clones"; return 1; }
  # W = this function's OWN scratch dir for the volatile in/out/signed apks, separate from door_bake's, so the two can
  # never clobber each other's build (the shared door/in.apk once let a background bake wipe a live inject mid-flight).
  mkdir -p "$D" "$D/orig" "$W"
  # Already injected: normally there's nothing to do. With force=1 (the dev TEST loop) we rebuild it fresh from the cached
  # CLEAN original so the CURRENT dengject runs — needed after a dengject fix, since the installed clone was built by the
  # old (buggy) one. Without a cached clean original we can't rebuild (the installed apk is the re-signed injected one, and
  # re-injecting it is a no-op), so we leave it alone and report it (rc 3) rather than silently testing the stale clone.
  if door_injected "$pkg"; then
    if [ "$force" = 1 ] && [ -s "$D/orig/$pkg.apk" ]; then
      dlog "${pkg##*.}: force rebuild from cached clean original"
    elif [ "$force" = 1 ] && [ "$fmode" != keep ]; then   # keep repairs the installed clone itself (v1.8.4)
      dlog "${pkg##*.}: injected but no cached clean original — can't rebuild cleanly"; echo 'need clean copy'; return 3
    elif [ "$force" = 1 ]; then dlog "${pkg##*.}: no clean original kept, repairing the clone as it is installed"
    else
      door_grant "$pkg"; echo "${pkg##*.}: already injected"; return 0
    fi
  fi
  mkdir -p "$D/ready" 2>/dev/null; rm -f "$D/ready/$pkg"; DOORJ_T[$pkg]=0   # fresh (re)build → boot not yet verified
  dlog "${pkg##*.}: injecting provider (pulling the clone apk, a few min)…"
  step_prep "$pkg" tools 0 10 4
  door_tools || { dlog "${pkg##*.}: tool setup failed (need keytool, apksigner)"; echo 'tools missing'; return 1; }
  curl -fsSL -m 180 "$DOOR_RAW/tools/dengject.py" -o "$D/dengject.py" 2>/dev/null || { dlog 'fetch dengject.py failed'; echo fail; return 1; }
  # an older copy of the build tool (a download cache that lags) reads "keep" as the Android 12 patch: never build with it
  [ "$fmode" != keep ] || grep -q 'REFLOATED' "$D/dengject.py" 2>/dev/null || { dlog "${pkg##*.}: the build tool on the download server is not the new one yet, clone left as it is"; echo fail; return 1; }
  curl -fsSL -m 180 "$DOOR_RAW/tools/door-classes.dex" -o "$D/door.dex" 2>/dev/null || { dlog 'fetch door dex failed'; echo fail; return 1; }
  # smali/baksmali (self-contained, ~2MB each) for the in-dex onCreate hook — cached after the first fetch, run with the phone's java
  [ -s "$D/baksmali.jar" ] || curl -fsSL -m 180 "$DOOR_RAW/tools/baksmali.jar" -o "$D/baksmali.jar" 2>/dev/null || { dlog 'fetch baksmali failed'; echo fail; return 1; }
  [ -s "$D/smali.jar" ]   || curl -fsSL -m 180 "$DOOR_RAW/tools/smali.jar"   -o "$D/smali.jar"   2>/dev/null || { dlog 'fetch smali failed'; echo fail; return 1; }
  step_prep "$pkg" copy 10 20 3
  # Source apk: the cached CLEAN original when rebuilding an injected clone; otherwise pull the installed clone — and if
  # that pulled clone is not yet injected it IS the clean original, so cache it for a future rebuild.
  local pulled=0 drc=0
  if [ -s "$D/orig/$pkg.apk" ] && door_clean_orig "$pkg" && { [ "$force" = 1 ] || door_injected "$pkg"; }; then
    cp "$D/orig/$pkg.apk" "$W/in.apk" 2>/dev/null   # force rebuild (or rebuild of an injected clone) always starts from the CLEAN original
  else pulled=1
    local ap; ap=$(root "pm path '$pkg'" 2>/dev/null | sed -n 's/^package://p' | head -1)
    [ -n "$ap" ] || { dlog "${pkg##*.}: apk path not found"; echo fail; return 1; }
    root "cp '$ap' '$W/in.apk'; chown $uid:$uid '$W/in.apk' 2>/dev/null; chmod 644 '$W/in.apk'; restorecon '$W/in.apk' 2>/dev/null; true" >/dev/null 2>&1
    [ -s "$W/in.apk" ] && cp "$W/in.apk" "$D/orig/$pkg.apk" 2>/dev/null   # clean original (not yet injected) → cache it
  fi
  [ -s "$W/in.apk" ] || { dlog "${pkg##*.}: apk pull failed"; echo fail; return 1; }
  step_prep "$pkg" build 20 60 12
  python3 "$D/dengject.py" "$W/in.apk" "$W/out.apk" "$D/door.dex" "$pkg" "$D" "$fmode" >"$W/dj.out" 2>&1 || drc=$?
  cat "$W/dj.out" >>"$BASE/agent.log" 2>/dev/null
  # what was pulled already carried DENG's build: it is not a clean original, never keep it as one
  if [ "$pulled" = 1 ] && grep -qE '^(REFLOATED|NOTHING_TO_REFLOAT|ALREADY_INJECTED)' "$W/dj.out" 2>/dev/null; then rm -f "$D/orig/$pkg.apk"; fi
  if [ "$drc" = 3 ]; then   # keep: this clone's floating is already as cloned, nothing to install
    mkdir -p "$D/inj"; root "pm path '$pkg'" 2>/dev/null | sed -n 's/^package://p' | head -1 > "$D/inj/$pkg"; printf '%s' "$(inj_rev)" > "$D/inj/$pkg.rev"
    rm -f "$W/in.apk" "$W/out.apk"; step_prep "$pkg" ''; DOORJ_T[$pkg]=0; door_grant "$pkg"; dlog "${pkg##*.}: its floating is as cloned already, nothing to repair"; echo injected; return 0; fi
  # v2.0.0: carry the injector's own reason into the log (why a particular clone's build failed — e.g. a newer Roblox
  # build whose AppAssetsContentProvider.onCreate has a shape the hook does not know yet), so the report shows it
  [ "$drc" = 0 ] || { local djr; djr=$(grep -m1 '^FAIL' "$W/dj.out" 2>/dev/null); djr=${djr#FAIL: }; dlog "${pkg##*.}: dengject failed${djr:+ — ${djr:0:180}}"; echo fail; return 1; }
  [ -s "$W/out.apk" ] || { dlog "${pkg##*.}: injected apk missing"; echo fail; return 1; }
  if [ ! -f "$D/deng.jks" ]; then
    keytool -genkeypair -keystore "$D/deng.jks" -storepass dengrejoin -keypass dengrejoin -alias deng -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=DENG' >>"$BASE/agent.log" 2>&1
    [ -f "$D/deng.jks" ] || { dlog "${pkg##*.}: keytool could not create the keystore"; echo fail; return 1; }
  fi
  step_prep "$pkg" sign 60 78 5
  rm -f "$W/signed.apk"
  apksigner sign --ks "$D/deng.jks" --ks-pass pass:dengrejoin --key-pass pass:dengrejoin --out "$W/signed.apk" "$W/out.apk" >>"$BASE/agent.log" 2>&1
  [ -s "$W/signed.apk" ] || { dlog "${pkg##*.}: apksigner failed"; echo fail; return 1; }
  step_prep "$pkg" install 78 100 6
  [ "${WIN_UPD:-}" = 1 ] || root "pm uninstall '$pkg'" >/dev/null 2>&1   # win_fix updates in place: the login stays
  local t="/data/local/tmp/deng_door_$$.apk" out
  out=$(root "cp '$W/signed.apk' '$t' && chmod 644 '$t' && pm install -r -d -g '$t' 2>&1; rm -f '$t'" 2>&1)
  rm -f "$W/in.apk" "$W/out.apk" "$W/signed.apk"
  # it did not install and the old one is already removed: put the original back, so the clone is never lost
  if ! grep -q '^Success' <<<"$out" && ! root "pm path '$pkg'" 2>/dev/null | grep -q '^package:' && [ -s "$D/orig/$pkg.apk" ]; then
    root "cp '$D/orig/$pkg.apk' '$t' && chmod 644 '$t' && pm install -d -g '$t' 2>&1; rm -f '$t'" 2>&1 | grep -q '^Success' && dlog "${pkg##*.}: original apk put back" || dlog "${pkg##*.}: the original apk did not install either"; fi
  if grep -q '^Success' <<<"$out"; then step_prep "$pkg" ''; rm -f "$BASE/exec/$pkg".* 2>/dev/null; DOORJ_T[$pkg]=0
    mkdir -p "$BASE/door/inj"; root "pm path '$pkg'" 2>/dev/null | sed -n 's/^package://p' | head -1 > "$BASE/door/inj/$pkg"   # mark injected (path self-invalidates on reinstall)
    printf '%s' "$(inj_rev)" > "$BASE/door/inj/$pkg.rev"   # stamp the injector rev this door was built at (for stale-rebuild on Start)
    door_grant "$pkg"; dlog "${pkg##*.}: ✓ injected clone installed (+ all-files access granted)"; echo injected; return 0; fi
  dlog "${pkg##*.}: install failed — $(grep -o 'INSTALL_[A-Z_]*' <<<"$out" | head -1)"; echo 'install failed'; return 1
}

# TEST loop: inject one clone on-device (Lynx-style re-sign) then capture exactly how Byfron/Roblox reacts, so each run
# tells us what to fix. Pulls the real crash buffer + anti-cheat / sign-in log lines + whether it hydrated a session.
door_test(){
  [ ${#APPS[@]} -gt 0 ] || load_apps 2>/dev/null
  local list=(); if [ ${#PICKED[@]} -gt 0 ]; then list=("${PICKED[@]}"); else list=("${APPS[@]}"); fi
  local pkg='' p; for p in "${list[@]}"; do is_clone "$p" && { pkg="$p"; break; }; done
  [ -n "$pkg" ] || { echo 'no clone to test'; return 1; }
  dlog "TEST ${pkg##*.}: inject + launch + capture (monitor held off this clone so a crash can't loop)…"
  local rc; door_inject "$pkg" 1 >/dev/null 2>&1; rc=$?   # force a fresh rebuild so the test uses the CURRENT dengject
  [ "$rc" != 4 ] || { echo "can't test ${pkg##*.}: an account is signed in there and the test would wipe it"; return 1; }
  if [ "$rc" = 3 ]; then
    dlog "TEST ${pkg##*.}: injected by an older build, no clean copy cached to rebuild from — reinstall this clone once, then test again."
    echo "can't test ${pkg##*.}: it was injected by an older build and there's no clean copy to rebuild from. Reinstall this clone once (then the next test injects it fresh)."
    return 1
  fi
  door_injected "$pkg" || { dlog "TEST ${pkg##*.}: inject itself failed (see lines above)"; echo 'inject failed'; return 1; }
  door_grant "$pkg"
  # The monitor must NOT rejoin this clone during the test: a crash-looping test clone relaunched over and over thrashed
  # the phone until Android SIGKILLed Termux ("[Process completed (signal 9)]"). off_mark keeps the monitor's hands off;
  # busy_mark says this clone is ours. We launch it ONCE by hand and force-stop it after the capture.
  off_mark "$pkg"; busy_mark "$pkg"
  root "logcat -b crash -c 2>/dev/null; logcat -c 2>/dev/null; true" >/dev/null 2>&1
  root "am force-stop '$pkg' 2>/dev/null; monkey -p '$pkg' -c android.intent.category.LAUNCHER 1 2>/dev/null; true" >/dev/null 2>&1
  sleep 45
  local pid; pid=$(root "pidof '$pkg'" 2>/dev/null | awk '{print $1}')
  {
    printf '[%s] TEST %s: running=%s signed=%s\n' "$(date '+%m-%d %H:%M:%S')" "${pkg##*.}" "$([ -n "$pid" ] && echo yes || echo no)" "$(clone_signed "$pkg")"
    echo "  --- crash buffer (FULL — only crashes land here, so the whole stack incl. the cause line is shown) ---"
    root "logcat -b crash -d 2>/dev/null" 2>/dev/null | tail -80
    echo "  --- boot progress (reaching FlagCache/chromium = booted past the splash; door = our provider ran) ---"
    root "logcat -d 2>/dev/null" 2>/dev/null | grep -iE "ActivitySplash|AppCompat|RobloxApplication|FlagCache|ProfileInstaller|chromium|coreinit|com\.moons\.core\.InitProvider|Unable to get provider" | tail -25
    echo "  --- anti-cheat / sign-in lines ---"
    root "logcat -d 2>/dev/null" 2>/dev/null | grep -iE "hyperion|byfron|signature|certificate|tamper|integrit|roblosecurity|authenticated|install_fail|${pkg}" | tail -30
    echo "  --- end TEST ${pkg##*.} ---"
  } >> "$BASE/agent.log" 2>&1
  # Dashboard readiness: booted clean = launched AND no FATAL in the crash buffer (cleared just before launch, so any
  # FATAL here is from this run). Clean → mark 'ready to sign in'; a crash leaves it un-ready (shows 'injected', not 'ready').
  local crashed=0 ready=no
  root "logcat -b crash -d 2>/dev/null" 2>/dev/null | grep -q 'FATAL EXCEPTION' && crashed=1
  mkdir -p "$BASE/door/ready" 2>/dev/null
  if [ -n "$pid" ] && [ "$crashed" = 0 ]; then : > "$BASE/door/ready/$pkg"; ready=yes; else rm -f "$BASE/door/ready/$pkg"; fi
  DOORJ_T[$pkg]=0
  dlog "TEST ${pkg##*.}: boot $([ "$ready" = yes ] && echo 'clean → ready to sign in' || echo "had a crash → not ready (fatal=$crashed)")"
  # stop the test clone and leave it 'off' so nothing relaunches it (the website ▶ brings it back when the user wants)
  root "am force-stop '$pkg' 2>/dev/null; true" >/dev/null 2>&1
  echo "test done on ${pkg##*.} (launched=$([ -n "$pid" ] && echo yes || echo no), booted clean=$ready, signed=$(clone_signed "$pkg")) — clone stopped & left off; full capture in Control Panel → Log / diagnostic"
}

# Just the tools baking needs (no signing — AppCloner signs the clone). Manifest patch is pure-python stdlib now: python only.
door_tools_lite(){   # hook mode needs python + java (to run smali/baksmali); no signing here (AppCloner signs the bake)
  command -v python3 >/dev/null 2>&1 || pkg install -y python >/dev/null 2>&1
  command -v java >/dev/null 2>&1 || pkg install -y openjdk-17 >/dev/null 2>&1
  command -v python3 >/dev/null 2>&1 && command -v java >/dev/null 2>&1; }

# Bake the Door provider into the packages the user selected that don't have it yet, and drop each result in Download.
# The agent does the injection on-device for however many are non-baked; the AppCloner step (clone from the baked apk)
# is a separate thing the user does later. No re-sign here — AppCloner signs, so Byfron keeps trusting the clone.
door_bake(){
  [ ${#APPS[@]} -gt 0 ] || load_apps 2>/dev/null   # reuse the already-loaded set when called from Start/Rejoin
  local list=(); if [ ${#PICKED[@]} -gt 0 ]; then list=("${PICKED[@]}"); else list=("${APPS[@]}"); fi
  [ ${#list[@]} -gt 0 ] || { echo 'no packages to bake'; return 0; }
  # cleanup: once a selected package is a finished door clone (AppCloner installed the signed version with the door),
  # its baked APK in Download has done its job — delete it so only the finished product is left behind.
  local cp; for cp in "${list[@]}"; do door_injected "$cp" && root "rm -f '/storage/emulated/0/Download/${cp##*.}-door.apk'" >/dev/null 2>&1; done
  # anything non-baked and not already prepared?
  local p dest need=0
  for p in "${list[@]}"; do door_injected "$p" && continue; dest="/storage/emulated/0/Download/${p##*.}-door.apk"; root "[ -e '$dest' ]" 2>/dev/null && continue; need=1; break; done
  [ "$need" = 1 ] || { echo 'all selected packages already baked or prepared'; return 0; }
  door_tools_lite || { echo 'tool setup failed (need python)'; return 1; }
  local D="$BASE/door" W="$BASE/door/w-bake" uid fmode; uid=$(id -u); mkdir -p "$D" "$W"   # W: bake's own scratch dir (see door_inject)
  fmode=off; is_a12 && fmode=fix; win_keep && fmode=keep   # the same in baked clones
  curl -fsSL -m 180 "$DOOR_RAW/tools/dengject.py" -o "$D/dengject.py" 2>/dev/null || { echo 'fetch dengject.py failed'; return 1; }
  [ "$fmode" != keep ] || grep -q 'floating == "keep"' "$D/dengject.py" 2>/dev/null || { echo 'the build tool on the download server is not the new one yet'; return 1; }
  curl -fsSL -m 180 "$DOOR_RAW/tools/door-classes.dex" -o "$D/door.dex" 2>/dev/null || { echo 'fetch door dex failed'; return 1; }
  [ -s "$D/baksmali.jar" ] || curl -fsSL -m 180 "$DOOR_RAW/tools/baksmali.jar" -o "$D/baksmali.jar" 2>/dev/null || { echo 'fetch baksmali failed'; return 1; }
  [ -s "$D/smali.jar" ]   || curl -fsSL -m 180 "$DOOR_RAW/tools/smali.jar"   -o "$D/smali.jar"   2>/dev/null || { echo 'fetch smali failed'; return 1; }
  root "mkdir -p /storage/emulated/0/Download" >/dev/null 2>&1
  local n=0 skip=0 fail=0 ap
  for p in "${list[@]}"; do
    door_injected "$p" && { skip=$((skip+1)); continue; }        # already baked (door present in the installed clone)
    dest="/storage/emulated/0/Download/${p##*.}-door.apk"
    root "[ -e '$dest' ]" 2>/dev/null && { skip=$((skip+1)); continue; }   # baked apk already waiting in Download — don't redo it every Start
    ap=$(root "pm path '$p'" 2>/dev/null | sed -n 's/^package://p' | head -1); [ -n "$ap" ] || { fail=$((fail+1)); continue; }
    root "cp '$ap' '$W/in.apk'; chown $uid:$uid '$W/in.apk' 2>/dev/null; chmod 644 '$W/in.apk'; restorecon '$W/in.apk' 2>/dev/null; true" >/dev/null 2>&1
    [ -s "$W/in.apk" ] || { fail=$((fail+1)); continue; }
    python3 -I "$D/dengject.py" "$W/in.apk" "$W/out.apk" "$D/door.dex" "$p" "$D" "$fmode" >>"$BASE/agent.log" 2>&1 && [ -s "$W/out.apk" ] || { fail=$((fail+1)); rm -f "$W/in.apk" "$W/out.apk"; continue; }
    dest="/storage/emulated/0/Download/${p##*.}-door.apk"
    root "cp '$W/out.apk' '$dest'; chmod 644 '$dest'; am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file://$dest' >/dev/null 2>&1; true" >/dev/null 2>&1
    rm -f "$W/in.apk" "$W/out.apk"; n=$((n+1))
  done
  dlog "baked $n package(s) to Download (skipped $skip already-baked, $fail failed)"
  echo "baked $n package(s) → Download/$([ $skip -gt 0 ] && echo " · $skip already baked")$([ $fail -gt 0 ] && echo " · $fail failed"). AppCloner (separate) clones them next."
}

# #1b Auto cookie sign-in: find every signed-out clone on this phone and sign each into a DIFFERENT banked account
# (one account per clone — two clones on one account trip Roblox error 276). This is the "search empty package, then
# go in there" flow: clone_signed finds the empty ones, the account bank fills them. Reuses cookie_restore per clone.
# A dead account can be swapped for a fresh one from the bank at any time, not just on Start:
#  - signout_heal: a clone came back signed out (e.g. after a rejoin when its cookie died) -> sign a new account in
#  - cap_cookie_swap: a clone is stuck on a CAPTCHA and the member turned "swap on CAPTCHA" on -> sign it out and swap
# Both reuse cookie_restore_auto (the tested Start flow) under one lock so they never run two sign-in sweeps at once.
clone_signout(){ local p="$1"; allowed "$p" || return 0; root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; sleep 1
  # wipe the native session so the clone reads as empty; a fresh account is then injected and signed in
  root "rm -f '/data/data/$p/files/appData/LocalStorage/appStorage.json' '/data/data/$p/shared_prefs/WebViewCookieHandlerNativeStorage.xml' '/data/data/$p/shared_prefs/coreinit.xml'; rm -rf '/data/data/$p/app_webview/Default/Cookies' '/data/data/$p/app_webview/Default/Cookies-journal' 2>/dev/null; true" >/dev/null 2>&1
  rm -f "$BASE/.acct/$p"   # this account is swapped out on purpose: it is not put back
  sfail_clear "$p"; SIGNED_T[$p]=0; }
bank_locked(){ local lf="$BASE/.autosignin.lk" h; h=$(cat "$lf" 2>/dev/null); [[ "$h" =~ ^[0-9]+$ ]] && kill -0 "$h" 2>/dev/null; }
bank_signin_bg(){ local reason="$1"; bank_locked && return 0
  ( echo $BASHPID > "$BASE/.autosignin.lk"; say "$reason"
    cookie_restore_auto 2>&1 | while IFS= read -r l; do printf '[%s]   %s\n' "$(date '+%m-%d %H:%M:%S')" "$l"; done
    rm -f "$BASE/.autosignin.lk" ) >> "$BASE/agent.log" 2>&1 & }
# A clone that no account gets into is not tried forever (owner, Dec 28): after 3 failed rounds it is left alone and the
# member is told once. A Start or a new agent version tries again. .sfail/<pkg> = "<failed rounds> <agent version> <told>"
SFAIL_MAX=3
sfail_n(){ local n='' v=''; read -r n v _ 2>/dev/null < "$BASE/.sfail/$1"; [ "$v" = "$AGENT_VERSION" ] && [[ "$n" =~ ^[0-9]+$ ]] || n=0; echo "$n"; }
sfail_out(){ [ "$(sfail_n "$1")" -ge "$SFAIL_MAX" ]; }
sfail_add(){ local n; n=$(($(sfail_n "$1") + 1)); mkdir -p "$BASE/.sfail"; printf '%s %s 0\n' "$n" "$AGENT_VERSION" > "$BASE/.sfail/$1"
  [ "$n" -lt "$SFAIL_MAX" ] || echo "${1##*.}: no account got in after $n rounds, not tried again until the next Start"; }
sfail_clear(){ rm -f "$BASE/.sfail/$1"; }
sfail_tell(){ local HTTP='' RESP='' f n='' v='' t='' l='' fs=(); for f in "$BASE"/.sfail/*; do [ -f "$f" ] || continue; read -r n v t < "$f"
    sfail_out "${f##*/}" && [ "$t" = 0 ] && { fs+=("$f"); l="$l ${f##*/}"; }; done
  [ -n "$l" ] || return 1
  api POST /api/device/signin-stuck "$(jq -nc --arg l "${l# }" '{clones:($l|split(" "))}')"   # not taken (server busy or older): asked again next time
  [ "$HTTP" != 200 ] || for f in "${fs[@]}"; do read -r n v t < "$f"; printf '%s %s 1\n' "$n" "$v" > "$f"; done; return 0; }
SIGNOUT_HEAL_AT=0
signout_heal(){ local st="$1" now p state any=0
  [ "$(mon_on)" = true ] || return 0; [ -f "$BASE/.wbusy" ] && return 0; start_busy && return 0; bank_locked && return 0
  now=$(date +%s); [ $((now - SIGNOUT_HEAL_AT)) -ge 180 ] || return 0   # at most every 3 min
  while IFS=$'\t' read -r p state; do [ -n "$p" ] || continue
    case "$state" in ingame|idle) [ ! -f "$BASE/.sfail/$p" ] || sfail_clear "$p";; esac   # playing again, e.g. signed in by hand
    [ "$state" = signout ] && [ ! -f "$OFFD/$p" ] && [ ! -f "$HOLDD/$p" ] && ! sfail_out "$p" && { any=1; break; }
  done < <(jq -r '.list[]? | [.pkg, .state] | @tsv' <<<"$st" 2>/dev/null)
  sfail_tell && SIGNOUT_HEAL_AT=$now
  [ "$any" = 1 ] || return 0; SIGNOUT_HEAL_AT=$now
  bank_signin_bg "a clone is signed out (its account dropped) — swapping a fresh account from the bank"; }
cap_cookie_swap(){ local p="$1" m now; m="$BASE/.capswap/$p"; now=$(date +%s); mkdir -p "$BASE/.capswap"
  [ -f "$m" ] && [ $((now - $(stat -c %Y "$m" 2>/dev/null || echo 0))) -lt 300 ] && return 0   # at most once / 5 min per clone
  bank_locked && return 0; : > "$m"
  ( echo $BASHPID > "$BASE/.autosignin.lk"
    say "${p##*.}: CAPTCHA — signing this account out and swapping a fresh one from the bank"
    off_clear "$p"; clone_signout "$p"; rm -f "$CAPD/$p" "$CAPD/$p.ev" "$CAPSEENP/$p" 2>/dev/null
    cookie_restore_auto 2>&1 | while IFS= read -r l; do printf '[%s]   capswap: %s\n' "$(date '+%m-%d %H:%M:%S')" "$l"; done
    rm -f "$BASE/.autosignin.lk" ) >> "$BASE/agent.log" 2>&1 & }
cookie_restore_auto(){ local BANK_OUT=0
  load_apps 2>/dev/null; exec_map 2>/dev/null
  [ ${#APPS[@]} -gt 0 ] || { echo 'no clones on this phone'; return 1; }
  local p empties=() left=0
  for p in "${APPS[@]}"; do is_clone "$p" || continue; SIGNED_T[$p]=0; [ "$(clone_signed "$p")" = true ] && { sfail_clear "$p"; continue; }
    sfail_out "$p" && { left=1; echo "${p##*.}: no account got in before, waiting for the next Start"; continue; }; empties+=("$p"); done
  [ ${#empties[@]} -gt 0 ] || { [ "$left" = 1 ] || echo 'every clone is already signed in — nothing to fill'; return 0; }
  # The bank comes in batches. When one runs out the next is asked for, leaving out the ids already tried, so the walk
  # only ends when a live cookie is in or the whole bank has been tried.
  local ids=() cks=() nms=() tried="" at=0
  bank_more(){ local i c m x=0; api POST /api/device/cookie-bank "{\"skip\":[${tried#,}]}"; [ "$HTTP" = 200 ] || return 1
    while IFS=$'\t' read -r i c m; do [[ "$i" =~ ^[0-9]+$ ]] || continue; ids+=("$i"); cks+=("$c"); nms+=("$m"); tried="$tried,$i"; x=1; done < <(jq -r '.cookies[] | [.id,.cookie,.name] | @tsv' <<<"$RESP" 2>/dev/null)
    [ "$x" = 1 ]; }
  bank_more || { if [ "$HTTP" = 200 ]; then echo 'account bank is empty'; api POST /api/device/no-cookie "{}" >/dev/null 2>&1; else echo 'could not read the account bank'; fi; return 1; }
  echo "${#empties[@]} empty clone(s)"
  # Don't put one account on two clones. Seed 'taken' with the usernames already signed into the OTHER clones on this
  # phone, and add each account we assign — so a clone never grabs an account another clone is using (the litesb+litesd
  # both-NNoitraa23347 bug). Usernames compared lowercase; a blank name (never verified) can't be matched, so it falls
  # through to the normal validate.
  local ok=0 cid ck p got injected taken=" " q qu rc miss again
  for q in "${APPS[@]}"; do is_clone "$q" || continue; case " ${empties[*]} " in *" $q "*) continue;; esac
    qu=$(user_of "$q" 2>/dev/null); [ -n "$qu" ] && taken="$taken${qu,,} "; done
  # Each clone gets the account it had, if the bank has it. It is looked for in the newest batches (accounts saved from a
  # clone come first); while a clone waits its turn, its account is not given to another one.
  local -A want=() used=(); local own i n=0 resv=" "
  for p in "${empties[@]}"; do want[$p]=$(cat "$BASE/.acct/$p" 2>/dev/null); want[$p]=${want[$p],,}; [ -z "${want[$p]}" ] || resv="$resv${want[$p]} "; done
  own_at(){ local j; for j in "${!nms[@]}"; do [ "${nms[$j],,}" = "$1" ] && [ -z "${used[$j]:-}" ] && { printf '%s' "$j"; return 0; }; done; return 1; }
  for p in "${empties[@]}"; do [ -z "${want[$p]}" ] || until own_at "${want[$p]}" >/dev/null; do [ "$n" -lt 4 ] && bank_more || break; n=$((n+1)); done; done
  for p in "${empties[@]}"; do
    [ -z "${CR_SI:-}" ] || [ "$(intent_get all)" = "$CR_SI" ] || { echo 'auto sign-in stopped: Stop was pressed'; return 1; }
    got=0; injected=0; miss=0; again=(); own=''
    [ -z "${want[$p]}" ] || { own=$(own_at "${want[$p]}"); resv=${resv/" ${want[$p]} "/ }; }
    # signed in by the member, only not seen as such yet: neither reinstalled nor given another account
    if [ "$(cfg_num INJECT 1)" = 1 ] && ! door_injected "$p" && door_keep "$p"; then
      echo "${p##*.}: an account is signed in, left as it is"; qu=$(jq -r '.name // empty' <<<"$WHO" 2>/dev/null); [ -z "$qu" ] || taken="$taken${qu,,} "; continue; fi
    # A dead cookie costs one quick check and the next one is tried, with no limit. A LIVE cookie that will not go in
    # 3 times means the clone is the problem: stop there and leave those accounts for the other clones.
    while :; do
      [ -z "${CR_SI:-}" ] || [ "$(intent_get all)" = "$CR_SI" ] || { echo 'auto sign-in stopped: Stop was pressed'; return 1; }
      if [ -n "$own" ]; then i=$own; own=''; used[$i]=1
      else [ "$at" -lt "${#ids[@]}" ] || bank_more || break
        i=$at; at=$((at+1)); [ -z "${used[$i]:-}" ] || continue; fi
      cid=${ids[$i]}; ck=${cks[$i]}; local anm=${nms[$i]} alo; alo=${anm,,}
      if [ -n "$alo" ]; then case "$taken" in *" $alo "*) echo "— ${p##*.}: skipping @$anm (already signed in on another clone)"; continue;; esac
        case "$resv" in *" $alo "*) again+=("$i"); continue;; esac; fi
      echo "— ${p##*.} <- account #$cid"
      # empty clone + not yet carrying our Door → build the injected clone first, so the Door is present to install the
      # cookie in-process on launch. One-time per clone (then door_injected is true and this is skipped). Proven on A12:
      # the injected clone boots clean and signs in natively (Start injects + signs in by itself — the Lynx goal). Only
      # inject once per clone even if we try several accounts. Set INJECT=0 to turn auto-inject off; Test door still works.
      [ "$injected" = 1 ] || { [ "$(cfg_num INJECT 1)" = 1 ] && { door_injected "$p" || { echo "${p##*.}: building injected clone (first time, a few min)…"; door_inject "$p" >/dev/null 2>&1; }; }; injected=1; }
      cookie_restore "$p" "$ck" "$cid" "$taken"; rc=$?
      case $rc in
        0) taken="$taken${CR_NAME,,} "; ok=$((ok+1)); got=1; break;;
        2) api POST /api/device/cookie-dead "{\"id\":$cid}" >/dev/null 2>&1; echo "${p##*.}: account #$cid is signed out — marked Dead in the bank, trying the next account";;
        3) ;;
        4) echo "auto sign-in stopped: Roblox is not answering (signed in $ok of ${#empties[@]})"; return 1;;
        *) again+=("$i"); miss=$((miss+1)); echo "${p##*.}: account #$cid didn't take ($miss of 3)"
           [ "$miss" -lt 3 ] || { echo "${p##*.}: 3 live accounts did not go in — this clone has a problem, moving on"; break; };;
      esac
    done
    [ "$got" = 1 ] || [ "$miss" -ge 3 ] || { [ "$HTTP" = 200 ] && { echo "${p##*.}: no working account left in the bank"; BANK_OUT=1; } || { echo "auto sign-in stopped: could not read the account bank"; return 1; }; }
    if [ "$got" = 1 ]; then sfail_clear "$p"; elif [ "$miss" -gt 0 ]; then sfail_add "$p"; fi
    for q in "${again[@]}"; do ids+=("${ids[$q]}"); cks+=("${cks[$q]}"); nms+=("${nms[$q]}"); done
  done
  # shortcut: distinct-within-this-run only; the lasting clone<->account map (so a clone keeps its account across
  # runs, like a non-root rival's account provider) belongs on the server and is wired once the method is proven.
  [ "$BANK_OUT" = 1 ] && [ "$ok" -lt "${#empties[@]}" ] && api POST /api/device/no-cookie "{}" >/dev/null 2>&1
  echo "auto sign-in: signed in $ok of ${#empties[@]} empty clone(s)"
}

# ---- Floating windows ----
# A clone with no window file of its own (Android 12) is opened as a real Android window (windowing mode 5) in its grid
# slot, the same way the Termux Start does it; code616 --grid-slot sizes it (am task resize <id> L T R B). Every open and
# rejoin goes through app_open: the plain launcher way (monkey) always comes back full screen.
flog(){ printf '[%s] [float] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$BASE/agent.log" 2>/dev/null; }
ANDROID_SDK=""
android_sdk(){ [ -n "$ANDROID_SDK" ] && { printf '%s' "$ANDROID_SDK"; return; }
  local v; v=$(getprop ro.build.version.sdk 2>/dev/null | tr -cd '0-9'); [ -n "$v" ] || v=$(root "getprop ro.build.version.sdk" 2>/dev/null </dev/null | tr -cd '0-9')
  ANDROID_SDK=$v; printf '%s' "${v:-0}"; }   # not known: 0 this time, asked again next time
is_a12(){ case "$(android_sdk)" in 31|32) return 0;; esac; return 1; }   # 12.0 and 12L
FREEFORM_FEAT=""
has_freeform_feature(){ # the ROM ships the freeform feature (without it, enable_freeform_support=1 at boot is enough: seen on the S21 cloud phones)
  [ -n "$FREEFORM_FEAT" ] && { [ "$FREEFORM_FEAT" = 1 ]; return; }
  if root "pm list features 2>/dev/null" 2>/dev/null | grep -q 'freeform_window_management'; then FREEFORM_FEAT=1; else FREEFORM_FEAT=0; fi
  [ "$FREEFORM_FEAT" = 1 ]; }
# v1.5.6 / tool v0.5.7 (out for a few minutes on Dec 27) wrongly switched off Android's own window settings on phones below
# Android 12. Put them back there, once: only where that release left its mark and the phone itself supports windows
# (every such phone we have a report from had both on). The mark stays, so an old monitor still running never repeats it.
ff_undo(){ local d m=''; for d in "$BASE" "${C616_CFG%/*}"; do [ -f "$d/.fftidy" ] && [ ! -f "$d/.ffback" ] && m+="$d "; done
  [ -n "$m" ] && [ "$(android_sdk)" -gt 0 ] 2>/dev/null || return 0
  if [ "$(android_sdk)" -lt 31 ] && has_freeform_feature; then
    root "settings put global enable_freeform_support 1; settings put global force_resizable_activities 1" >/dev/null 2>&1 || return 0
    flog "Android's window settings put back"; fi
  for d in $m; do : > "$d/.ffback"; done; return 0; }
float_on(){ local f; f=$(cfg_get FLOAT 2>/dev/null)
  [ "$f" = 0 ] && return 1
  [ "$f" = 1 ] && return 0
  # auto ON only where it can actually render: Android 12+ AND the ROM ships the freeform feature. A ROM/launcher that adds
  # PC-style multi-window flips feature to 1, so this turns on by itself once that's in place. cfg FLOAT=1 forces it for tests.
  [ "$(android_sdk)" -ge 31 ] 2>/dev/null && has_freeform_feature; }
FF_SUP=''
ff_win(){ # should this clone open as an Android window? Android 12+ ONLY — on 10/11 a window lets the game ignore the portrait lock
  [ "$(android_sdk)" -ge 31 ] 2>/dev/null || return 1
  [ ! -f "$FULLD/$1" ] || return 1
  if [ -z "$FF_SUP" ]; then
    if [ "$(root 'settings get global enable_freeform_support' 2>/dev/null | tr -d '\r')" = 1 ] || has_freeform_feature; then FF_SUP=1
    else FF_SUP=0; root "settings put global enable_freeform_support 1; settings put global force_resizable_activities 1" >/dev/null 2>&1
      flog "windows switched on in Android: they work after this cloud phone is restarted once"
    fi; fi
  [ "$FF_SUP" = 1 ] && ! root "grep -q 'left\" value=' '/data/data/$1/shared_prefs/$1_preferences.xml'" >/dev/null 2>&1; }
FFM=''   # what the last app_open used: the server link has to be opened the same way, or it brings the game back full screen
app_open(){ FFM=''; if ff_win "$1"; then FFM='--windowingMode 5'
    # Opened full screen on purpose. Android 12.0 never shows a clone that is created as a window (it says "visible", the
    # screen stays empty). Once shown, the server link and the tool turn it into its window, which stays shown.
    ( sleep 8; [ -f "$TOOL" ] && timeout 170 bash "$TOOL" --ff-keep "$1" </dev/null ) >/dev/null 2>&1 & fi
  root "monkey -p '$1' -c android.intent.category.LAUNCHER 1" 2>&1 | grep -q 'Events injected: 1'; }

# An Android window lies behind whatever is opened full screen: opening Termux (or going Home) hid every clone, and Roblox
# leaves the game about 40 s after it is hidden. Lift the clones back on top, at most once in 5 minutes so Termux stays usable.
FFC_AT=0
ff_cover(){ ff_undo; local now p; now=$(date +%s); [ $((now - FFC_AT)) -ge 300 ] && [ "$(android_sdk)" -ge 31 ] || return 0
  local up; up=$(awk '$3==1{print $1}' "$BASE/.health" 2>/dev/null); [ -n "$up" ] || return 0
  start_busy && return 0; [ "$(kw_get phase)" = ok ] || [ -z "$(kw_get phase)" ] || return 0
  root "dumpsys activity activities | grep -m1 -E 'topResumedActivity|mResumedActivity'" 2>/dev/null | grep -qiE ' com\.termux/|launcher' || return 0
  for p in $up; do [ -f "$OFFD/$p" ] && continue; ff_win "$p" || continue; FFC_AT=$now
    root "c=\$(cmd package resolve-activity --brief -c android.intent.category.LAUNCHER '$p' | tail -1); am start --windowingMode 5 -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n \"\$c\"" >/dev/null 2>&1; done
  [ "$FFC_AT" = "$now" ] && flog "clones were covered by Termux or Home: lifted back on top"; return 0; }

run_command(){ # action payload_json  -> echoes result, returns 0/1
  local action="$1" pl="$2" p ok=1 url pkg out n od
  case "$action" in
    start_all) # the same Start as the Termux menu: grid for every clone, each opened into its private server, monitor on
               # Auto-bake: any selected package that doesn't have the Door yet gets a baked apk in Download (for AppCloner),
               # in the background so it never holds up the launch. Skips packages already baked or already prepared, so it's
               # a no-op on normal Starts. ONLY when auto-inject is OFF: with INJECT on, the auto-sign-in injects the Door
               # straight into the clone, and running the bake at the same moment made the two race on the same door/in.apk
               # and door/out.apk — the bake wiped the inject's build before it installed, so the clone launched WITHOUT the
               # Door and no account could sign in. The bake (AppCloner path) is pointless when we inject directly.
               if [ "$(cfg_num INJECT 1)" != 1 ]; then ( door_bake 2>&1 | while IFS= read -r l; do printf '[%s]   bake: %s\n' "$(date '+%m-%d %H:%M:%S')" "$l"; done ) >> "$BASE/agent.log" 2>&1 & fi
               # A long preparation can be cut by a Stop (or a newer Start): $si is the order this Start was given in.
               local si rs=0; si=$(intent_get all); load_apps
               { [ "$(jq -r '.restart // 0' <<<"$pl")" = 1 ] || [ "$(mon_on)" != true ]; } && rs=1
               for p in "${APPS[@]}"; do sfail_clear "$p"; done   # pressed by the member: every clone gets a fresh try
               q_begin $rs; mkdir -p "$STEPD"; echo "$BASHPID" > "$STEPD/.preparing"
               # EXPERIMENTAL real-flow test: when the payload carries autosignin (the server sets it only for the
               # superadmin's Start), wait for the clones to boot, then sign every still-empty clone in from the bank.
               # Everything is logged to agent.log, so the result shows on the website Log and in the diagnostic.
               if [ "$(jq -r '.autosignin // 0' <<<"$pl")" = 1 ]; then
                 printf '[%s] auto sign-in: ON — empty clones will be signed in from the cookie bank shortly\n' "$(date '+%m-%d %H:%M:%S')" >> "$BASE/agent.log" 2>/dev/null
                 # Poll instead of a flat 60s: proceed as soon as a clone Start opened is up (cookie_restore_auto re-launches
                 # and verifies each clone itself, so it needs them installed, not fully booted). Cap at 30s so a slow boot
                 # still proceeds. A clone that needs injecting is uninstalled+rebuilt anyway, so a long pre-wait is wasted.
                 ( waited=0
                   # not while clones are still being prepared: the Start opens them after that
                   while [ -f "$STEPD/.preparing" ] && kill -0 "$(cat "$STEPD/.preparing" 2>/dev/null)" 2>/dev/null; do sleep 2; done
                   [ "$(intent_get all)" = "$si" ] || exit 0; CR_SI=$si
                   while [ "$waited" -lt 30 ]; do sleep 5; waited=$((waited+5))
                     [ "$waited" -ge 10 ] && [ -n "$(root "pidof com.moons.litesb com.moons.litesc com.moons.litesd 2>/dev/null" 2>/dev/null)" ] && break
                   done
                   { printf '[%s] auto sign-in: scanning for empty clones (after %ss)…\n' "$(date '+%m-%d %H:%M:%S')" "$waited"
                     cookie_restore_auto 2>&1 | while IFS= read -r l; do printf '[%s]   %s\n' "$(date '+%m-%d %H:%M:%S')" "$l"; done
                   } >> "$BASE/agent.log" 2>/dev/null
                 ) >/dev/null 2>&1 &
               fi
               load_apps; exec_map
               # Roll out an injector update: rebuild any clone whose door is behind THIS agent's INJECTOR_REV before it
               # launches (no-op once every clone is current). Held clones are left alone. Synchronous on purpose — the
               # rebuilt clones must be in place before the launch + auto-sign-in below.
               for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; q_out "$p" && continue
                 [ "$(intent_get all)" = "$si" ] || break; is_clone "$p" && door_refresh "$p"; done
               # windows: only clones this Start opens (a running one only when it is closed anyway), 3 min at most, the rest next time
               local wt; wt=$(date +%s); for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; q_out "$p" && continue
                 [ "$(intent_get all)" = "$si" ] && [ $(( $(date +%s) - wt )) -lt 180 ] || break
                 win_due "$p" || continue; [ "$rs" = 1 ] || ! root "pidof '$p'" >/dev/null 2>&1 || continue; win_auto "$p"; done
               [ "$(intent_get all)" = "$si" ] || { rm -f "$STEPD/.preparing"; echo 'stopped by a newer Start/Stop'; return 1; }
               # After an agent update, give Auto private server one fresh try per version: clear the "no free PS → public"
               # block an earlier bad join link set, so this version's link logic is retried instead of staying on public.
               [ "$(cat "$BASE/.psreset.ver" 2>/dev/null)" = "$AGENT_VERSION" ] || { printf '%s' "$AGENT_VERSION" > "$BASE/.psreset.ver" 2>/dev/null; rm -f "$PS_CACHE"/* 2>/dev/null; }   # also drops stale cached links so a fresh one is minted
               # Auto private server: get every clone's own link BEFORE anything opens, so the Termux Start opens it straight in
               # there (cached afterwards: only the first Start pays these few seconds). Empty clones are skipped by auto_ps.
               [ "$(cfg_num AUTOPS 0)" = 1 ] && for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] || { is_clone "$p" && want_url "$p" >/dev/null 2>&1; }; done
               root "pkill -f '[c]om.deng.rejoin.Mirror'" >/dev/null 2>&1   # idle helper left by v1.3.2-1.3.5 (~125 MB)
               rm -f "$STEPD/.preparing"
               [ "$(intent_get all)" = "$si" ] || { echo 'stopped by a newer Start/Stop'; return 1; }
               optimize_device   # free RAM/CPU for the clones (animations off + kill cached background apps) on every Start
               start_busy && start_cut   # a Start already opening clones in the background: cut it, this press starts fresh
               # A Start that closes everything (a restart, or the Termux Start when the monitor is off) is a fresh start:
               # the key is re-checked with one clone. For 2 min every other Delta clone is held even if it was in game a
               # moment ago (it is about to be closed). A link already waiting for its key is left alone.
               UNIT=$(kw_unit); local kp=''
               if [ -n "$UNIT" ] && [ "$(kw_get phase)" = wait ]; then   # a Start while a link waits = a new run, with a fresh link
                 kp=$(kw_get probe); rm -f "$BASE/.dgkpause/$kp" 2>/dev/null; off_clear "$kp"
                 kw_enter_probe "Start: new run, fetching a fresh Get-key link" "$kp" "$(date +%s)"; kw_set strict=$(( $(date +%s) + 120 ))
               elif [ -n "$UNIT" ] && { [ "$(mon_on)" != true ] || [ "$(jq -r '.restart // 0' <<<"$pl" 2>/dev/null)" = 1 ]; }; then
                 kw_enter_probe "Start" "" "$(date +%s)"; kw_set strict=$(( $(date +%s) + 120 )); fi
               kw_tick   # key watcher: with the Delta key not confirmed only the probe opens, the rest are held
               # everything held = a Get-key link is waiting for its key: keep the monitor on so the key push can reopen them
               local nh=0; for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] || nh=$((nh+1)); done
               if [ "$nh" = 0 ]; then [ "$(mon_on)" = true ] || timeout 30 bash "$TOOL" --resume-quiet </dev/null >/dev/null 2>&1
                 echo "waiting for the Delta key (a Get-key link is out) — the clones open by themselves when it arrives"; return 0; fi
               # Only the key-check probe can open (the rest are held): open it ourselves straight into the game FULL
               # SCREEN. The Termux Start would put it in a grid tile first and it would have to be reopened (~1 min lost).
               kp=$(kw_get probe)
               if [ "$(kw_get phase)" = probe ] && [ -n "$kp" ] && [ "$nh" = 1 ] && [ ! -f "$HOLDD/$kp" ]; then
                 if [ "$(jq -r '.restart // 0' <<<"$pl" 2>/dev/null)" = 1 ]; then   # a restart closes what is running first
                   for p in "${APPS[@]}"; do kw_alive "$p" && root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; done; sleep 2; fi
               fi
               if [ "$(kw_get phase)" = probe ] && [ -n "$kp" ] && [ "$nh" = 1 ] && [ ! -f "$HOLDD/$kp" ] && ! kw_alive "$kp"; then
                 busy_mark "$kp"; kw_set opened="$(date +%s)"
                 [ "$(mon_on)" = true ] || timeout 30 bash "$TOOL" --resume-quiet </dev/null >/dev/null 2>&1   # monitor on: it opens the rest once the key is confirmed
                 rm -f "${C616_CFG%/*}/rjlog/$kp"; kw_open "$kp" >/dev/null 2>&1
                 echo "started 1 clone (${kp##*.} checks the Delta key full screen; the others open when it is in game)"; return 0; fi
               # only when the website asked to restart: close clones already running first so they open fresh; otherwise leave running clones alone
               # the monitor already looks after clones started one by one (▶ on a clone): open the clones that are not
               # running yet, one after another like the Termux Start, and leave the running ones alone (a restart closes them first)
               local qo=''; for p in "${APPS[@]}"; do q_out "$p" && qo="$qo $p"; done   # stopped one by one meanwhile: these stay closed
               if [ "$(mon_on)" = true ]; then
                 local t0; rm -f "$BASE/.start.cut" "$BASE/.start.n"
                 if [ "$(jq -r '.restart // 0' <<<"$pl" 2>/dev/null)" = 1 ]; then   # off marks first, so the monitor does not rejoin them
                   for p in "${APPS[@]}"; do off_mark "$p"; root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; done; sleep 2
                 fi
                 t0=$(date +%s); sleep 1
                 local nop=0 DELAY mins
                 for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; [[ "$qo " == *" $p "* ]] && continue; root "pidof '$p'" >/dev/null 2>&1 && continue; nop=$((nop+1)); done
                 DELAY=$(clone_delay)
                 # Opens the clones that are not running yet, one per launch delay. Runs on its own (the batch can
                 # outlast any single command), so we answer right away; a self-deadline ends it if it ever stalls.
                 ( dl=$(( $(date +%s) + 240 + nop * (DELAY + 90) )); n=0; first=1
                   for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; [[ "$qo " == *" $p "* ]] && continue; root "pidof '$p'" >/dev/null 2>&1 && continue
                     [ "$(date +%s)" -ge "$dl" ] && break
                     [ $first = 1 ] || sleep "$DELAY"; first=0
                     # stopped with its own ■ while this Start was opening the others: stays closed
                     [ -f "$OFFD/$p" ] && [ "$(stat -c %Y "$OFFD/$p" 2>/dev/null || echo 0)" -gt "$t0" ] && continue
                     off_clear "$p"; rm -f "${C616_CFG%/*}/rjlog/$p"; url=$(want_url "$p")
                     [ -n "$url" ] || { busy_mark "$p"; clear_cache "$p"; }
                     if [ -n "$url" ]; then rejoin_one "$p" "$url"; else open_one "$p"; fi && { n=$((n+1)); echo "$n" > "$BASE/.start.n"; }
                   done ) >/dev/null 2>&1 &
                 echo $! > "$BASE/.start.pid"
                 for _ in 1 2 3 4 5 6 7 8; do start_busy || break; sleep 1; done
                 if start_busy; then
                   mins=$(( (nop * (DELAY + 90) + 59) / 60 ))
                   echo "opening $nop clone$([ "$nop" = 1 ] || echo s), one every ${DELAY}s — all up in about ${mins} min; the monitor keeps them in game"; return 0
                 fi
                 rm -f "$BASE/.start.pid"
                 [ -f "$BASE/.start.cut" ] && { rm -f "$BASE/.start.cut"; echo 'stopped by Stop'; return 1; }
                 n=$(cat "$BASE/.start.n" 2>/dev/null || echo 0); rm -f "$BASE/.start.n"
                 [ "$n" -gt 0 ] 2>/dev/null && { echo "started $n clone$([ "$n" = 1 ] || echo s)"; return 0; }
                 echo 'all clones already running'; return 0
               fi
               if [ "$(jq -r '.restart // 0' <<<"$pl" 2>/dev/null)" = 1 ]; then
                 local sp=0; for p in "${APPS[@]}"; do root "pidof '$p'" >/dev/null 2>&1 && { root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; sp=1; }; done; [ "$sp" = 1 ] && sleep 2
               fi
               if [ -f "$HOME/code616.sh" ] && timeout 20 bash "$HOME/code616.sh" --caps 2>/dev/null </dev/null | grep -q '^start:1'; then
                 local nop=0 DELAY budget mins
                 for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; nop=$((nop+1)); busy_mark "$p"; done
                 DELAY=$(clone_delay); budget=$(( 240 + nop * (DELAY + 90) ))
                 [ "$budget" -lt 900 ] && budget=900   # grows with the clone count: no fixed ceiling cuts a big phone short
                 rm -f "$BASE/.start.cut" "$BASE/.start.out"
                 # The staggered open can run far longer than any single command (a big launch delay x many clones kept
                 # Start cut off at a few clones). So it runs on its own and we answer right away; the monitor keeps
                 # every clone up afterwards. stdout/stderr go to a file, so this child does not hold the reply open.
                 timeout "$budget" bash "$HOME/code616.sh" --start-quiet </dev/null > "$BASE/.start.out" 2>&1 & echo $! > "$BASE/.start.pid"
                 # the tool's Start forgets every "stopped" mark first: put back those of clones stopped while they waited
                 [ -z "$qo" ] || ( for _ in $(seq 1 60); do for p in $qo; do [ -f "$OFFD/$p" ] || { for p in $qo; do off_mark "$p"; done; exit 0; }; done; sleep 0.5; done ) >/dev/null 2>&1 &
                 for _ in 1 2 3 4 5 6 7 8; do start_busy || break; sleep 1; done
                 if start_busy; then
                   mins=$(( (nop * (DELAY + 90) + 59) / 60 ))
                   echo "opening $nop clone$([ "$nop" = 1 ] || echo s), one every ${DELAY}s — all up in about ${mins} min; the monitor keeps them in game"; return 0
                 fi
                 rm -f "$BASE/.start.pid"
                 [ -f "$BASE/.start.cut" ] && { rm -f "$BASE/.start.cut"; echo 'stopped by Stop'; return 1; }
                 out=$(sed 's/\x1b\[[0-9;]*[A-Za-z]//g' "$BASE/.start.out" 2>/dev/null | tr -d '\r')
                 n=$(grep -c 'Dibuka' <<<"$out"); [ "$n" -gt 0 ] && { echo "started $n clone$([ "$n" = 1 ] || echo s)"; return 0; }
                 echo "$(grep -v '^ *$' <<<"$out" | tail -1)"; return 1
               fi
               DELAY=$(clone_delay); for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; root "pidof '$p'" >/dev/null 2>&1 && continue
                 url=$(want_url "$p"); if [ -n "$url" ]; then rejoin_one "$p" "$url" || ok=0; else open_one "$p" || ok=0; fi; sleep "$DELAY"; done; echo "opened ${#APPS[@]}";;
    stop_all)  rm -rf "$STEPD/q"; for p in "${APPS[@]}"; do grep -q '^cookie' "$STEPD/$p" 2>/dev/null && step_off "$p"; done
               # the website Stop: monitor off first (or it would rejoin them), then every clone closed
               # A Stop always ENDS the run, even when nothing is open (every Delta clone waiting for its key): monitor
               # off, every clone closed and on standby, the key check reset so the next Start begins a fresh run.
               if [ -f "$HOME/code616.sh" ] && timeout 20 bash "$HOME/code616.sh" --caps 2>/dev/null </dev/null | grep -q '^stop:1'; then
                 out=$(timeout 60 bash "$HOME/code616.sh" --stop-quiet </dev/null 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | tr -d '\r')
                 n=$(grep -oE 'Dihentikan [0-9]+' <<<"$out" | grep -oE '[0-9]+')
                 if [ -n "$n" ]; then [ "$(mon_on)" = true ] && mon_off; kw_stopped; ram_release; sleep 1; termux_front; echo "stopped $n clone$([ "$n" = 1 ] || echo s), monitor off"; return 0; fi
               fi
               [ "$(mon_on)" = true ] && mon_off
               n=0; for p in "${APPS[@]}"; do kw_alive "$p" && n=$((n+1)); root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; done
               kw_stopped; ram_release; termux_front; echo "stopped $n clone$([ "$n" = 1 ] || echo s), monitor off — every clone on standby";;
    rejoin_all) ( door_bake 2>&1 | while IFS= read -r l; do printf '[%s]   bake: %s\n' "$(date '+%m-%d %H:%M:%S')" "$l"; done ) >> "$BASE/agent.log" 2>&1 &   # auto-bake non-baked packages, background
                DELAY=$(clone_delay); local n=0
               local o=0; for p in "${APPS[@]}"; do [ -f "$HOLDD/$p" ] && continue; win_auto "$p"; url=$(want_url "$p")
                 if [ -n "$url" ]; then rejoin_one "$p" "$url" && rj_note "$p" || ok=0; n=$((n+1))
                 else root "am force-stop $(fsu "$p")'$p'" >/dev/null 2>&1; sleep 1; open_one "$p" && o=$((o+1)); fi; sleep "$DELAY"; done
               [ $((n+o)) -gt 0 ] || { echo 'failed'; return 1; }
               [ "$o" -gt 0 ] && { echo "rejoined $n, opened $o (no private link set)"; return 0; }; echo "rejoined $n";;
    cookie_capture) pkg=$(jq -r '.pkg // empty' <<<"$pl"); cookie_capture "$pkg"; return $?;;
    cookie_refresh) cookie_refresh "$(jq -r '.cid // empty' <<<"$pl")"; return $?;;
    cookie_restore) local rpkg rcid rck; rpkg=$(jq -r '.pkg // empty' <<<"$pl"); rcid=$(jq -r '.cid // empty' <<<"$pl")   # EXPERIMENTAL, website does not send this yet
               [[ "$rcid" =~ ^[0-9]+$ ]] || { echo 'bad cookie id'; return 1; }
               rck=$(curl -sS -m 25 -H "Authorization: Bearer $DEVICE_TOKEN" "$SERVER/api/device/cookie-fetch?id=$rcid" 2>/dev/null | jq -r '.cookie // empty' 2>/dev/null)
               [ -n "$rck" ] || { echo 'cookie not found'; return 1; }
               cookie_restore "$rpkg" "$rck" "$rcid"; return $?;;
    ui_rejoin_clone) ui_reconnect "$(jq -r '.pkg // empty' <<<"$pl")"; return $?;;   # EXPERIMENTAL, website does not send this yet
    cookie_restore_auto) cookie_restore_auto; return $?;;                            # EXPERIMENTAL, website does not send this yet
    door_inject) door_inject "$(jq -r '.pkg // empty' <<<"$pl")"; return $?;;          # EXPERIMENTAL: build+install the injected clone for one package
    door_bake) door_bake "$(jq -r '.pkg // "com.roblox.client"' <<<"$pl")"; return $?;;  # bake the Door into base Roblox → Download, for the user to clone in AppCloner
    door_test) door_test; return $?;;  # TEST: inject one clone + capture Byfron reaction
    delta_getkey) delta_getkey "$(jq -r '.pkg // empty' <<<"$pl")"; return $?;;
    install_apk) ( apk_job "$pl" ) >/dev/null 2>&1 & echo 'install started'; return 0;;
    start_clone) local NOGATE=1; pkg=$(one_pkg "$pl") || { echo 'unknown clone'; return 1; }; local si="$(intent_get all) $(intent_get "$pkg")"
               sfail_clear "$pkg"
               is_clone "$pkg" && door_refresh "$pkg"   # rebuild if the injector is newer than this clone's door
               win_auto "$pkg"
               [ "$(intent_get all) $(intent_get "$pkg")" = "$si" ] || { echo 'stopped by a newer Start/Stop'; return 1; }
               url=$(want_url "$pkg"); off_clear "$pkg"; rm -f "${C616_CFG%/*}/rjlog/$pkg"
               [ -n "$url" ] || { busy_mark "$pkg"; quiet_stop "$pkg"; sleep 1; clear_cache "$pkg"; }   # rejoin_one closes and clears by itself
               if [ -n "$url" ]; then rejoin_one "$pkg" "$url"; else open_one "$pkg"; fi || { echo 'failed'; return 1; }
               mon_for "$pkg"; echo "started $pkg, monitor on";;
    stop_clone)  pkg=$(one_pkg "$pl") || { echo 'unknown clone'; return 1; }; off_mark "$pkg"; rm -f "$STEPD/q/$pkg"; quiet_stop "$pkg"; ram_release "$pkg"
               termux_guard; others_up "$pkg" || termux_front   # other clones running: nothing else on screen moves
               if all_off; then mon_off; echo "stopped $pkg, monitor off (no package left to look after)"; else echo "stopped $pkg"; fi;;   # Termux back, the other running clones on top of it
    fix_window) pkg=$(one_pkg "$pl") || { echo 'unknown clone'; return 1; }; win_fix "$pkg"; return $?;;
    rejoin_clone) local NOGATE=1; pkg=$(one_pkg "$pl") || { echo 'unknown clone'; return 1; }; win_auto "$pkg"; url=$(want_url "$pkg"); off_clear "$pkg"
               # no private link on this phone: still bring the clone back (opened normally) and say why it is not in the server
               if [ -z "$url" ]; then root "am force-stop $(fsu "$pkg")'$pkg'" >/dev/null 2>&1; sleep 1; open_one "$pkg" && { echo "opened $pkg (no private link set)"; return 0; }; echo 'failed'; return 1; fi
               rj_mark "$pkg"; rejoin_one "$pkg" "$url" && { rj_note "$pkg"; echo "rejoined $pkg"; } || { echo 'failed'; return 1; };;
    set_clone_auto) echo 'noted';;  # per-clone auto handled by on-phone monitor; acked for now
    push_script) write_script "$(jq -r '.name' <<<"$pl")" "$(jq -r '.body' <<<"$pl")" "$(jq -r '.ex // empty' <<<"$pl")" && echo pushed || { echo 'push failed'; return 1; };;
    remove_script) remove_script "$(jq -r '.name' <<<"$pl")"; echo removed;;
    set_target) local t; t=$(remote_target "$(jq -c '{target:.}' <<<"$pl")"); apply_target "$t"; echo 'target saved';;
    set_settings) set_num "$pl" delay DELAY 0 3600; set_num "$pl" interval INTERVAL 1 3600; set_num "$pl" cols COLS 0 8
                  set_num "$pl" key_wait KEY_WAIT 1 180; set_num "$pl" hb HB 0 1; set_num "$pl" hb_stale HB_STALE 30 3600; set_num "$pl" mindp MINDP 40 400; set_num "$pl" autostart AUTOSTART 0 1; set_num "$pl" orient ORIENT 0 2; set_num "$pl" idle_rj IDLE_RJ 0 240
                  set_num "$pl" lite LITE 0 1; set_num "$pl" lite3d LITE3D 0 1; set_num "$pl" inv INV 0 1; set_num "$pl" autops AUTOPS 0 1; set_num "$pl" autokey AUTOKEY 0 1; set_num "$pl" capswap CAPSWAP 0 1; set_num "$pl" float FLOAT 0 1
                  # trade capture (the website sends it only to the owner's phones): put the marker in every clone now
                  if [ -n "$(jq -r '.tcap // empty' <<<"$pl")" ]; then set_num "$pl" tcap TCAP 0 1; ( hb_install ) >/dev/null 2>&1; fi
                  # Auto bypass Delta key switched off: let go of every clone the key check was holding back, right away
                  autokey_on || { rm -f "$HOLDD"/* "$BASE/.dgkpause"/* 2>/dev/null; kw_set phase=ok; }
                  # low memory mode: write the new choice into every clone now (their script reads it every 5 s)
                  [ -f "$TOOL" ] && timeout 60 bash "$TOOL" --lite-sync </dev/null >/dev/null 2>&1
                  # Auto Start needs DENG to open with Termux: make sure that is on as well
                  od=$(jq -r '.opendeng // empty' <<<"$pl"); [ "$(cfg_num AUTOSTART 0)" = 1 ] && od=1
                  if [ "$od" = 1 ]; then rm -f "$HOME/.deng/noauto"; [ -f "$HOME/.deng/deng-launch.sh" ] && bash "$HOME/.deng/deng-launch.sh" --autostart-install >/dev/null 2>&1 </dev/null
                  elif [ "$od" = 0 ]; then mkdir -p "$HOME/.deng"; : > "$HOME/.deng/noauto"; fi
                  echo 'settings saved';;
    set_key) local only=''; only=$(jq -r '.pkg // empty' <<<"$pl"); [ -n "$only" ] && { allowed "$only" || { echo 'unknown clone'; return 1; }; }
             write_key "$(jq -r '.key' <<<"$pl")" "$(jq -r '.mode' <<<"$pl")" "$only" || ok=0;;   # a failed push must not ack as success
    del_key) local only=''; only=$(jq -r '.pkg // empty' <<<"$pl"); [ -n "$only" ] && { allowed "$only" || { echo 'unknown clone'; return 1; }; }
             del_key "$only";;
    set_packages) set_packages "$pl"; local rcp=$?; bg_policy >&2; return $rcp;;
    update_agent) # the website says which versions are current: keep trying until both are in (up to 5 minutes)
                  local wa wt; wa=$(jq -r '.agent // empty' <<<"$pl"); wt=$(jq -r '.tool // empty' <<<"$pl")
                  [[ "$wa" =~ ^[0-9.]+-[0-9]+$ ]] || wa=-; [[ "$wt" =~ ^[0-9.]+-[0-9]+$ ]] || wt=-
                  # v1.9.7: a build still being tried is on the GitHub branch the website names ("stage"); "main" is only ever what is released
                  local wr; wr=$(jq -r '.ref // empty' <<<"$pl"); [[ "$wr" =~ ^[A-Za-z0-9._-]{1,40}$ ]] || wr=main
                  printf '%s %s %s\n' "$wa" "$wt" "$wr" > "$BASE/.update"; echo "update requested (running $AGENT_VERSION)";;
    get_logs) # a full diagnostic report for the website (Control Panel > Log); sent from a file: too big for one argument
              n=$(jq -r '.req // 0' <<<"$pl"); out="$BASE/.diag.$$"
              diag_report 2>&1 | tr -d '\r' | diag_mask | head -c 340000 > "$out"
              jq -Rs --argjson r "${n:-0}" '{req:$r,text:.}' < "$out" > "$out.json"
              n=$(curl -sS --connect-timeout 15 -m 120 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $DEVICE_TOKEN" -H 'Content-Type: application/json' --data-binary @"$out.json" "$SERVER/api/device/logs" 2>/dev/null)
              p=$(wc -c < "$out" 2>/dev/null); rm -f "$out" "$out.json"
              if [ "$n" = 200 ]; then echo "report sent (${p:-0} bytes)"; else echo "report upload failed (HTTP ${n:-000})"; ok=0; fi;;
    *) echo "unknown action"; return 1;;
  esac
  [ "$ok" = 1 ]
}

# ---------- Delta key status (shown on the website; the key itself never leaves) ----------
KEYINFO='{}'
# One key per clone, wherever Delta keeps it: the cache file our tools write, any
# license/.license file Delta itself saved (key typed in the Delta app), or the shared
# file all clones read. Only the last 4 characters are reported.
scan_key(){
  local pkgs="${APPS[*]}" raw shared
  [ -n "$pkgs" ] || { KEYINFO='{}'; return; }
  raw=$(root "for p in $pkgs; do
      for f in \$(find /storage/emulated/0/Android/data/\$p/files /data/data/\$p/files /data/data/\$p/shared_prefs -maxdepth 6 -type f \\( -iname license -o -iname .license -o -iname 'license.*' -o -iname '*license*.xml' \\) 2>/dev/null | head -20); do
        printf '%s\t%s\t' \"\$p\" \"\$f\"; head -c 2048 \"\$f\" 2>/dev/null | tr -d '\r\n\t\000'; echo
      done
    done" 2>/dev/null)
  shared=$(root "head -c 2048 /storage/emulated/0/Delta/Internals/Cache/license" 2>/dev/null | tr -d '\r\n\t\000')
  # fallback: what we pushed per clone (a fresh Delta may move/consume the license file on restart,
  # so remember the pushed key; a live license file still wins over this record when present)
  local p pk; for p in "${APPS[@]}"; do [ -f "$BASE/.keyput/$p" ] || continue
    pk=$(head -c 2048 "$BASE/.keyput/$p" 2>/dev/null | tr -d '\r\n\t\000'); [ -n "$pk" ] || continue
    raw+=$'\n'"$p"$'\t'"PUSHED:$p"$'\t'"$pk"; done
  exec_map; local arx='' sdl=''; for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = arceus ] && arx+="$p "; [ "${EXE[$p]:-}" = sdelta ] && sdl+="$p "; done
  KEYINFO=$(jq -Rnc --arg raw "$raw" --arg shared "$shared" --arg pkgs "$pkgs" --arg arx "$arx" --arg sdl "$sdl" '
    def keyof: if test("^[A-Za-z0-9._=-]{4,512}$") then .
               else ((capture("(?i)\"?(license|key)\"?\\s*[:=>]\\s*\"?(?<k>[A-Za-z0-9._=-]{8,512})") // {}).k) end;
    def tail4: if . == null then null else .[-4:] end;
    def rank: if startswith("PUSHED:") then 4 elif test("/gloop/external/Internals/cache/license$") then 0 elif startswith("/storage") then 1 else 2 end;
    ($shared | keyof) as $sk
    | ($raw | split("\n") | map(select(length>0) | split("\t") | {pkg:.[0], path:.[1], k:((.[2] // "") | keyof)}) | map(select(.k != null))) as $found
    | ($arx | split(" ") | map(select(length>0))) as $ax
    | ($sdl | split(" ") | map(select(length>0))) as $sd
    | ($pkgs | split(" ") | map(select(length>0))) as $all
    | [ $all[] as $p | select(($ax | index([$p])) == null) | ($found | map(select(.pkg == $p)) | sort_by(.path|rank) | first) as $f
        | if ($sd | index([$p])) != null then {name: ($p | split(".") | last), pkg: $p, tail: ($sk|tail4), src: "shared"}
          else {name: ($p | split(".") | last), pkg: $p,
           tail: (if $f then ($f.k|tail4) else null end),
           src: (if $f then (if ($f.path|startswith("PUSHED:")) then "pushed" elif ($f.path|rank) == 0 then "cache" else "delta" end) else null end)} end ] as $list
    | {shared: ($sk|tail4), list: $list, clones: ($list|map(select(.tail))|length), total: ($list|length),
       arceus: [ $ax[] | {name: (split(".") | last), pkg: .} ],
       tails: ($list|map(.tail)|map(select(.))|unique|.[:3]), same: (($list|map(.tail)|map(select(.))|unique|length) <= 1)}' 2>/dev/null) || KEYINFO='{}'
}

# ---------- Roblox account per clone ----------
# The Roblox app keeps the signed-in username in its shared_prefs. Read-only; cookies
# and tokens are never touched. Empty when no account is signed in.
declare -A RBX=() PLACE=()
ASD="$BASE/.asuser"
scan_users(){ local raw pkg u
  RBX=(); [ ${#APPS[@]} -gt 0 ] || return 0
  raw=$(root "for p in ${APPS[*]}; do d=/data/data/\$p/shared_prefs; [ -d \$d ] || continue
      u=\$(grep -hoE '<string name=\"(username|userName|UserName|user_name|LastUsername|lastLoggedInUsername)\">[^<]{3,20}<' \$d/*.xml 2>/dev/null | head -1 | sed -E 's/.*\">([^<]*)<$/\\1/')
      [ -n \"\$u\" ] && echo \"\$p \$u\"; done" 2>/dev/null)
  while read -r pkg u; do [[ -n "$pkg" && "$u" =~ ^[A-Za-z0-9_]{3,20}$ ]] && RBX[$pkg]=$u; done <<< "$raw"
  # an account is being signed in: Roblox's files still name the old one until the new sign-in is through, so the card shows
  # the new account from the start (15 min at most, dropped as soon as the app names it itself)
  local a an='' at=''; for a in "$ASD"/*; do [ -f "$a" ] || continue; pkg=${a##*/}; read -r an at < "$a" 2>/dev/null
    if [[ ! "$an" =~ ^[A-Za-z0-9_]{3,20}$ || ! "$at" =~ ^[0-9]+$ ]] || [ $(( $(date +%s) - at )) -gt 900 ] || [ "${RBX[$pkg]:-}" = "$an" ]; then rm -f "$a"; else RBX[$pkg]=$an; fi; done
  local f="${C616_CFG%/*}/rbx_users"; mkdir -p "${f%/*}"
  { for pkg in "${!RBX[@]}"; do printf '%s %s\n' "$pkg" "${RBX[$pkg]}"; done; } > "$f.$$" && { cmp -s "$f.$$" "$f" && rm -f "$f.$$" || mv -f "$f.$$" "$f"; }
}

# Old DENG files that no longer do anything are removed from every clone (checked again now and then, so a file that
# comes back, e.g. with an imported setup, goes too): the "different server" reporter (removed, it caused chaos) and the
# heartbeat of the very first agent. Only these exact DENG file names; nothing of the user is touched.
remove_reporter(){ local dir cmd='' p
  while IFS= read -r dir; do [ -n "$dir" ] || continue
    cmd+="rm -f '$dir/deng_srv.lua' '${dir%/*}/Workspace/deng_srv.txt' '${dir%/*}/workspace/deng_srv.txt' '$dir/deng_heartbeat.lua'; "; done < <(script_dirs)
  for p in "${APPS[@]}"; do
    cmd+="rm -f '/data/data/$p/files/autoexec/deng_heartbeat.lua' '/data/data/$p/files/workspace/autoexec/deng_heartbeat.lua' '$EXT_ROOT/$p/files/gloop/external/Autoexecute/deng_srv.lua' '$EXT_ROOT/$p/files/gloop/external/Workspace/deng_srv.txt'; "; done
  local sx; while IFS= read -r sx; do [ -n "$sx" ] || continue; cmd+="rm -f '$sx/deng_srv.lua' '$sx/deng_heartbeat.lua' '${sx%/*}/Workspace/deng_srv.txt' '${sx%/*}/workspace/deng_srv.txt'; "; done < <(printf '%s\n' "$ARX_AUTO" "$SD_AUTO"; arx_autos)
  [ -n "$cmd" ] && root "$cmd" >/dev/null 2>&1; return 0; }
# ---------- inventory (website Inventory menu) ----------
# deng_inv.lua (installed by the Termux tool) writes deng_inv_<user>.json and deng_cat_<game>.json into the executor
# Workspace. Each file is uploaded once per change (its time), mapped to its clone by folder (own Delta) or by the
# Roblox username in its name (shared folders: Delta Shared, Arceus X...). Files of players not on this phone are skipped.
declare -A INV_SEEN=()
INV_FAIL=0
inv_pkg_of(){ # path -> pkg
  local f="$1" p u
  case "$f" in "$EXT_ROOT"/*) p=${f#"$EXT_ROOT"/}; p=${p%%/*}; allowed "$p" && { printf '%s' "$p"; return 0; };; esac
  u=${f##*/}; u=${u#deng_inv_}; u=${u#deng_mon_}; u=${u%.json}
  for p in "${APPS[@]}"; do [ "$(user_of "$p")" = "$u" ] && { printf '%s' "$p"; return 0; }; done
  return 1; }
# The body goes packed (gzip: a bag is many times smaller, and since v1.9.1 it is sent far more often). Only when the
# site answers that it could not read the packed body (400 or 415) does the same body go plain right away, and plain
# then stays for 10 minutes (the mark is a file: this runs inside $( ), which forgets). Any other answer is passed on and
# the upload is simply tried again later, packed. (v1.9.2 fell back on any failure: Dec 31 a 20 s site restart put every
# phone on plain for 10 minutes, 364 MB instead of about 30.)
inv_post(){ local code='' pc=''
  if [ -f "$BASE/.inv_plain" ] && [ $(( $(date +%s) - $(stat -c %Y "$BASE/.inv_plain" 2>/dev/null || echo 0) )) -ge 600 ]; then rm -f "$BASE/.inv_plain"; fi
  if [ ! -f "$BASE/.inv_plain" ] && gzip -c "$2" > "$2.z" 2>/dev/null && [ -s "$2.z" ]; then
    code=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $DEVICE_TOKEN" -H 'Content-Type: application/json' -H 'Content-Encoding: gzip' --data-binary @"$2.z" "$SERVER$1" 2>/dev/null)
    rm -f "$2.z"
    case "$code" in 400|415) ;; *) printf '%s' "${code:-000}"; return 0;; esac
  fi
  rm -f "$2.z"
  pc=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $DEVICE_TOKEN" -H 'Content-Type: application/json' --data-binary @"$2" "$SERVER$1" 2>/dev/null)
  # plain stays only when the very same body was refused packed and then taken plain: that proves packing is what this
  # site or network cannot do. A body refused both ways is bad data, and the next upload goes packed again.
  if [ -n "$code" ] && [ "$pc" = 200 ]; then : > "$BASE/.inv_plain"; fi
  printf '%s' "${pc:-000}"; }
# --- UI helpers for hands-free Quick Sign-in (read the on-screen one-time code) ---
# dump the foreground window's view tree (the clone must be on top) and hand back the XML
ui_dump(){ root "uiautomator dump /data/local/tmp/wd.xml >/dev/null 2>&1; cat /data/local/tmp/wd.xml 2>/dev/null; rm -f /data/local/tmp/wd.xml 2>/dev/null"; }
# Delta "Get key": when Delta keeps rejecting a clone's key, its overlay shows "Welcome back / Get key". That overlay is
# a real Android view (NOT Roblox's GL surface), so uiautomator can read it. We bring the clone up, tap Get key, read the
# ad link (auth.platorelay.com/...) that Delta hands to the browser straight from logcat, kill the browser, and send the
# link to the website's Key Panel so it can be finished there. One tap, no OCR.
DGK_LOG="$BASE/.deltalast"
dgk(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$DGK_LOG"; }
# find the bounds of the first node whose text/content-desc matches a pattern; prints "cx cy" or nothing
ui_tap_xy(){ local xml="$1" pat="$2" b
  b=$(printf '%s' "$xml" | sed 's/>/>\n/g' | grep -iE "$pat" | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -1)
  [ -n "$b" ] || return 1
  local n; n=$(printf '%s' "$b" | grep -oE '[0-9]+' | tr '\n' ' '); set -- $n
  [ $# -ge 4 ] || return 1; printf '%s %s' $(( ($1+$3)/2 )) $(( ($2+$4)/2 )); }
# From OCR tsv (cols: 7=left 8=top 9=width 10=height 12=text), find Delta's key button and print its tap centre.
# New Delta: "Get key" on one row. Old Delta: "Receive Key" on two lines, "Key" right under "Receive".
# Prefer the pair (tap the midpoint); else a lone "get"/"receive". Never a lone "key" — that word also appears in
# "Enter key" and "complete the key system", which are NOT the button.
# OCR words of the DENG menu in Termux (it has a "Receive Key" item too) — not Delta's key screen
ocr_is_termux(){ printf '%s' "$1" | awk -F'\t' 'NF>=12{print tolower($12)}' | tr -d '\n ' | grep -qE 'rejoin\.deng|bindkey|configuration|logout|pgup|pgdn'; }
ocr_tap_getkey(){ printf '%s' "$1" | awk -F'\t' '
  NF>=12 { t=tolower($12); gsub(/[^a-z]/,"",t); cx=$7+$9/2; cy=$8+$10/2;
    if(t=="getkey" || t=="receivekey"){printf "%d %d\n",cx,cy; exit}   # OCR often merges the two words
    if(t=="get" || t=="receive"){gx=cx; gy=cy; gf=1; gr=(t=="receive"); next}
    if(t=="key" && gf){ dx=cx-gx; dy=cy-gy
      if(!gr && dy<40 && dy>-40 && dx>0){printf "%d %d\n",(gx+cx)/2,(gy+cy)/2; found=1; exit}             # Get key (same row)
      if(gr && ((dy>0 && dy<160 && dx<250 && dx>-250) || (dy<40 && dy>-40 && dx>0))){printf "%d %d\n",(gx+cx)/2,(gy+cy)/2; found=1; exit} } }   # Receive / Key (stacked or one row)
  END{ if(!found && gf) printf "%d %d\n",gx,gy }'; }
# Delta copies the Get-key link to the clipboard when Get key is tapped. Read it with a root binder call to the clipboard
# service (getPrimaryClip is call 3 on Android 9-10; 2/4 tried too) and decode the reply (UTF-16 text in little-endian
# 32-bit words). Android 10+ may refuse a reader that is not the app on screen: then this prints nothing.
clip_get(){ local c raw u
  for c in 3 2 4; do
    raw=$(root "service call clipboard $c s16 com.android.shell i32 0" 2>/dev/null) || continue
    u=$(printf '%s\n' "$raw" | awk '{ for(i=1;i<=NF;i++) if($i ~ /^[0-9a-f]{8}$/) for(j=7;j>=1;j-=2) print substr($i,j,2) }' |
      awk 'function h(x,  i,v){v=0; for(i=1;i<=2;i++) v=v*16+index("0123456789abcdef",substr(x,i,1))-1; return v}
           { b[n++]=h($1) } END{ for(i=0;i+1<n;i+=2){ c=b[i]+256*b[i+1]; if(c>=32&&c<127) printf "%c",c; else printf "\n" } }' |
      grep -oE "https?://[A-Za-z0-9.-]*platorelay\.com/a\?d=[A-Za-z0-9_-]+" | awk '{ if(length($0)>m){m=length($0);u=$0} } END{ print u }')
    [ -n "$u" ] && { printf '%s' "$u"; return 0; }
  done; return 1; }
clip_clear(){ root "service call clipboard 2 s16 com.android.shell i32 0" >/dev/null 2>&1; true; }
# ================= Download (website: Configuration › Download) =================
# The website sends {job, items:[{name,url,auth,size}]}. Each APK is downloaded (Gofile's token goes along; if Gofile
# refuses this phone, the server streams that same Gofile file instead), checked to really be an APK, installed with
# root (-r replace, -d allow an older version, -g grant every permission) and deleted again. One install at a time.
APKD="$BASE/apk"
# returns 3 when the user pressed Cancel on the website (the server answers {cancel:true})
# APK_FI / APK_FS / APK_FM (when set) say which file this is about and where it stands: dl, in, ok, bad (+ why)
apk_say(){ api POST /api/device/apk-progress "$(jq -nc --argjson job "$1" --arg st "$2" --argjson pct "${3:-0}" --arg msg "${4:-}" --arg fi "${APK_FI:-}" --arg fs "${APK_FS:-}" --arg fm "${APK_FM:-}" --arg fp "${APK_FP:-}" \
    '{job:$job,state:$st,pct:$pct,msg:$msg} + (if $fi != "" then {fi:($fi|tonumber),fs:$fs,fmsg:$fm,fpkg:$fp} else {} end)')" >/dev/null 2>&1
  [[ "$RESP" == *'"cancel":true'* ]] && return 3; return 0; }
apk_fbad(){ APK_FS=bad APK_FM="${why#"$name: "}"; apk_say "$job" downloading 0 "$name"; true; }   # this file failed; the next one goes on
apk_get(){ # apk_get JOB FILE SIZE NAME curl-args... URL -> 0 when FILE is an APK (zip), progress reported while it runs
  local job="$1" f="$2" size="$3" name="$4" pid cur pct last=0; shift 4; rm -f "$f"
  curl -L -sS --connect-timeout 20 -m 3600 -A 'Mozilla/5.0' -o "$f" "$@" 2>/dev/null & pid=$!
  while kill -0 "$pid" 2>/dev/null; do sleep 3
    if [ $(( $(date +%s) - last )) -ge 6 ]; then cur=$(stat -c %s "$f" 2>/dev/null || echo 0); pct=0
      [ "$size" -gt 0 ] && { pct=$(( cur * 100 / size )); [ $pct -gt 99 ] && pct=99; }
      apk_say "$job" downloading "$pct" "$name ($(( cur / 1048576 )) MB)" || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rm -f "$f"; return 3; }
      last=$(date +%s); fi
  done
  wait "$pid" && [ "$(head -c 2 "$f" 2>/dev/null)" = PK ]; }
apk_job(){ local pl="$1" job n i name url auth size f t out free need ok=0 bad=0 why='' w=0 rc cancel=0 un
  job=$(jq -r '.job // empty' <<<"$pl"); [[ "$job" =~ ^[0-9]+$ ]] || return 1
  mkdir -p "$APKD"
  while ! mkdir "$APKD/.lock" 2>/dev/null; do   # one install at a time; a lock older than 2 h is from a run that died
    [ -n "$(find "$APKD/.lock" -maxdepth 0 -mmin +120 2>/dev/null)" ] && rmdir "$APKD/.lock" 2>/dev/null
    if [ $w = 0 ] || [ $((w % 6)) = 0 ]; then apk_say "$job" downloading 0 "Waiting for the install before it" || return 0; fi; w=$((w+1)); sleep 5; done
  n=$(jq -r '.items | length' <<<"$pl" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
  for ((i = 0; i < n; i++)); do APK_FI=$i
    name=$(jq -r ".items[$i].name // \"app.apk\"" <<<"$pl" | tr -cd 'A-Za-z0-9._ ()+[]-' | cut -c1-80); [ -n "$name" ] || name=app.apk
    url=$(jq -r ".items[$i].url // empty" <<<"$pl"); auth=$(jq -r ".items[$i].auth // empty" <<<"$pl"); size=$(jq -r ".items[$i].size // 0" <<<"$pl")
    # a file the user uploaded on the website: it waits on the DENG server, fetched with this phone's own login
    [ "$(jq -r ".items[$i].via // empty" <<<"$pl")" = server ] && [[ "$url" =~ ^/api/device/apk-up\?id=[0-9a-f]{8,64}$ ]] && url="$SERVER$url&job=$job" && auth="$DEVICE_TOKEN"
    [[ "$url" =~ ^https?://[^[:space:]\"\'\`\\]+$ ]] || { bad=$((bad+1)); why="$name: the link is not valid"; apk_fbad; continue; }
    [[ "$auth" =~ ^[A-Za-z0-9._-]*$ ]] || auth=''; [[ "$size" =~ ^[0-9]+$ ]] || size=0
    # room for the download, the copy Android reads and the installed app: about 3x the APK, plus a margin
    free=$(df -k "$APKD" 2>/dev/null | awk 'NR==2{print $4}'); need=$(( size * 3 / 1024 + 102400 ))
    if [[ "$free" =~ ^[0-9]+$ ]] && [ "$free" -lt "$need" ]; then bad=$((bad+1)); why="$name: not enough free space on the cloud phone (needs about $(( need / 1024 )) MB, $(( free / 1024 )) MB free)"; apk_fbad; continue; fi
    f="$APKD/$job.$i.apk"; APK_FS=dl APK_FM='' APK_FP=''
    local -a ca=(); [ -n "$auth" ] && ca=(-H "Authorization: Bearer $auth"); [[ -n "$auth" && "$url" == https://*gofile.io/* ]] && ca+=(-b "accountToken=$auth")
    apk_get "$job" "$f" "$size" "$name" "${ca[@]}" "$url"; rc=$?
    [ $rc = 3 ] && { cancel=1; break; }
    if [ $rc != 0 ]; then
      if [[ "$url" == https://*gofile.io/* ]]; then   # Gofile refused this phone: let the server stream the same file
        apk_get "$job" "$f" "$size" "$name" -H "Authorization: Bearer $DEVICE_TOKEN" "$SERVER/api/device/apk-file?job=$job&i=$i"; rc=$?
        [ $rc = 3 ] && { cancel=1; break; }
        [ $rc = 0 ] || { rm -f "$f"; bad=$((bad+1)); why="$name: download failed (Gofile refused it)"; apk_fbad; continue; }
      else rm -f "$f"; bad=$((bad+1)); why="$name: download failed or the link is not an APK file"; apk_fbad; continue; fi
    fi
    APK_FS=in; apk_say "$job" installing 100 "$name" || { rm -f "$f"; cancel=1; break; }
    t="/data/local/tmp/deng_apk_${job}_$i.apk"
    un=$(jq -r ".items[$i].uninstall // empty" <<<"$pl")
    [[ "$un" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]] && root "pm uninstall '$un'" >/dev/null 2>&1
    out=$(root "cp '$f' '$t' && chmod 644 '$t' && pm install -r -d -g '$t' 2>&1; rm -f '$t'" 2>&1)
    if ! grep -q '^Success' <<<"$out" && grep -q 'INSTALL_FAILED_UPDATE_INCOMPATIBLE' <<<"$out"; then
      # Same package, different signature. For our OWN clones (com.moons.*) only, replace it in place: uninstall the old
      # one and install the new build. Nothing of value is lost — the clone signs back in from the cookie bank. This is how
      # a re-signed clone build (e.g. the one carrying the Door provider) rolls out with ZERO action on the phone.
      local repp; repp=$(grep -oE '[Pp]ackage [A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+' <<<"$out" | head -1 | awk '{print $2}')
      if [[ "$repp" == com.moons.* ]]; then
        root "pm uninstall '$repp'" >/dev/null 2>&1
        out=$(root "cp '$f' '$t' && chmod 644 '$t' && pm install -r -d -g '$t' 2>&1; rm -f '$t'" 2>&1)
      fi
    fi
    rm -f "$f"
    if grep -q '^Success' <<<"$out"; then ok=$((ok+1)); APK_FS=ok; apk_say "$job" installing 100 "$name" || { cancel=1; break; }
    else bad=$((bad+1)); APK_FP=$(grep -oE '[Pp]ackage [A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+' <<<"$out" | head -1 | awk '{print $2}')
      out=$(grep -o 'INSTALL_[A-Z_]*' <<<"$out" | head -1)
      case "$out" in
        INSTALL_FAILED_UPDATE_INCOMPATIBLE) why="$name: an app with the same name but a different signature is installed — uninstall it first";;
        INSTALL_FAILED_INSUFFICIENT_STORAGE) why="$name: not enough free space on the cloud phone";;
        INSTALL_FAILED_NO_MATCHING_ABIS) why="$name: this APK does not fit this phone (32/64-bit)";;
        INSTALL_PARSE_FAILED*|INSTALL_FAILED_INVALID_APK) why="$name: the file is damaged or not a full APK";;
        *) why="$name: install failed${out:+ ($out)}";;
      esac; APK_FS=bad APK_FM="${why#"$name: "}"; apk_say "$job" installing 100 "$name" || { cancel=1; break; }; fi
  done
  rmdir "$APKD/.lock" 2>/dev/null; : > "$BASE/.rescan"   # a new package shows up in Package right away
  APK_FI=''; if [ $cancel = 1 ]; then say "Download: cancelled on the website."; return 0; fi
  if [ $bad = 0 ] && [ $ok -gt 0 ]; then apk_say "$job" done 100 "Installed $ok APK$([ $ok = 1 ] || echo s)"; say "Download: installed $ok APK(s)."
  else apk_say "$job" failed 0 "${why:-nothing to install}$([ $ok -gt 0 ] && echo " · $ok other installed")"; say "Download: $why"; fi; }
delta_getkey(){ local pkg="$1"; allowed "$pkg" || { echo 'unknown clone'; return 1; }
  : > "$DGK_LOG"; dgk "start ${pkg##*.}"
  : > "$DGK_LOCK"; busy_mark "$pkg"   # per-phone Get-key lock + tell the monitor not to rejoin-count this clone while we work it
  exec_map
  # Other Delta clones are never closed or parked here (the key watcher holds the ones that must wait). HEALTHY ones
  # (in game) keep farming; the target comes to the front and covers them while we OCR, so we bring them back after.
  # .dgkpause marks ONLY the worked clone, and only once its link was really sent (= waiting for the key).
  mkdir -p "$BASE/.dgkpause" 2>/dev/null
  local dp; local -a KEEP=()
  for dp in "${APPS[@]}"; do case "${EXE[$dp]:-}" in delta|sdelta) ;; *) continue;; esac
    [ "$dp" = "$pkg" ] && continue
    healthy "$dp" && { KEEP+=("$dp"); dgk "keep ${dp##*.} running (healthy, still in game)"; }
  done
  dgk "other clones checked (${#KEEP[@]} kept in game)"
  # Bring the target to the front ONLY if something else is on top. A clone that is joining the game or already
  # showing Delta's overlay is on top already — re-launching it opens its Roblox HOME activity and drags it to the
  # lobby (that is exactly how a fresh clone got stuck at the lobby). So never LAUNCHER a clone that is already on top.
  # A fresh link needs a clean cache: Delta's key screen in an app that kept its cache hands out an old ad link that the
  # bypass refuses. So once per launch: close the clone, clear ONLY its cache (login, Delta files and farm data stay),
  # reopen it and wait for the key screen again. The pid is remembered, so the same launch is never cleared twice.
  local ccd="$BASE/.dgkcc" cur; mkdir -p "$ccd" 2>/dev/null; cur=$(root "pidof '$pkg'" 2>/dev/null | awk '{print $1}')
  if [ -z "$cur" ] || [ "$(cat "$ccd/$pkg" 2>/dev/null)" != "$cur" ]; then
    dgk "clearing ${pkg##*.}'s cache first so Delta makes a fresh Get-key link"
    root "am force-stop $(fsu "$pkg")'$pkg'; for d in '/data/data/$pkg/cache' '/data/data/$pkg/code_cache' '$EXT_ROOT/$pkg/cache'; do [ -d \"\$d\" ] && rm -rf \"\$d\"/* \"\$d\"/.[!.]* 2>/dev/null; done" >/dev/null 2>&1
    # reopen it INTO THE GAME (Delta shows its key screen only in game; a plain launch stops at the Roblox home screen):
    # launch it full screen, then hand it the game link — the same way a rejoin does, but without putting Termux up first
    sleep 1; off_clear "$pkg"; local gu i; gu=$(want_url "$pkg")
    root "monkey -p '$pkg' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1
    for i in $(seq 1 20); do root "pidof '$pkg'" >/dev/null 2>&1 && break; sleep 1; done; sleep 5
    if [ -n "$gu" ]; then root "am start -a android.intent.action.VIEW -d '$gu' -p '$pkg'" >/dev/null 2>&1; dgk "reopened ${pkg##*.} into the game"
    else dgk "no game link set for ${pkg##*.} (Private Link / place) — it may stop at the Roblox home screen"; fi
    sleep 5; : > "$DGK_LOCK"; busy_mark "$pkg"
    cur=$(root "pidof '$pkg'" 2>/dev/null | awk '{print $1}'); [ -n "$cur" ] && printf '%s' "$cur" > "$ccd/$pkg"
    # hand over to the key watcher: it reads the screen every minute and, once Delta's key screen is back, calls this
    # again with the button position ("at:") — same launch, so no second cache clear, it taps at once. (Waiting here
    # with our own OCR loop hung on busy phones and blocked the watcher for 20+ minutes.)
    kw_follow "$pkg" 2>/dev/null
    dgk "fresh launch of ${pkg##*.} — the key watcher taps Get key as soon as the key screen is back"
    rm -f "$DGK_LOCK" 2>/dev/null; echo "delta getkey ${pkg##*.}: cache cleared, reopened"; return 0
  fi
  # "at:" = the key watcher saw the key screen on top a moment ago: tap at once (the on-top / OCR checks below hung on
  # busy phones for minutes, and the key screen does not wait)
  # Otherwise this launch already got its fresh cache: leave the tap to the key watcher (our own on-top check + OCR
  # loop here hung for 5+ minutes on busy phones and held the lock, so the watcher could not tap either).
  case "${2:-}" in at:*) dgk "key screen seen by the key watcher — going straight to the tap";;
    *) kw_follow "$pkg" 2>/dev/null; dgk "${pkg##*.} already has a fresh launch — the key watcher taps Get key when the key screen shows"
       rm -f "$DGK_LOCK" 2>/dev/null; echo "delta getkey ${pkg##*.}: handed to the key watcher"; return 0;; esac
  # Delta draws its key overlay on a GL/canvas surface — uiautomator reads ZERO text off it (proven live). So we
  # screenshot the rendered pixels and OCR them to locate the "Get key" button, then tap its coordinates.
  local t; t=$(command -v tesseract 2>/dev/null)
  if [ -z "$t" ] || { [ "${2#at:}" = "${2:-}" ] && ! timeout 20 "$t" --version >/dev/null 2>&1; }; then dgk "tesseract not usable — run Quick Sign-in once to heal OCR, then retry"; echo "OCR not ready on ${pkg##*.}"; rm -f "$DGK_LOG.last" "$DGK_LOCK" 2>/dev/null; return 1; fi
  # wait mode: the clone must JOIN the game first, then Delta shows its "Get key" overlay, then OCR can see it. A
  # cold join + Delta init takes a while, so watch up to ~3 min while the clone is alive. Non-wait takes one shot.
  local me shot="$BASE/.dgk.png" tsv sz xy try=1 tries=1 dl; me=$(id -u); [ "${2:-}" = wait ] && tries=30; dl=$(( $(date +%s) + 300 ))   # wait mode: at most 5 min (OCR is slow on a busy phone; 30 looks took 20+ min and blocked the key watcher)
  case "${2:-}" in at:*) xy=${2#at:}; tries=0; tsv="$KW_TSV"; dgk "Get key found by the key watcher @ ${xy// /,} — tapping it now";; esac
  [ -n "$xy" ] || while :; do rm -f "$shot" 2>/dev/null
    root "screencap -p > '$shot' 2>/dev/null; chown $me:$me '$shot' 2>/dev/null; chmod 600 '$shot' 2>/dev/null" 2>/dev/null
    sz=$(wc -c < "$shot" 2>/dev/null); tsv=$(timeout 90 "$t" "$shot" stdout --psm 11 tsv 2>/dev/null); xy=$(ocr_tap_getkey "$tsv")
    # our own Termux menu also says "Receive Key": never tap it — bring the clone up and look again
    if [ -n "$xy" ] && ocr_is_termux "$tsv"; then xy=''; [ $try -eq 1 ] && dgk "Termux is covering ${pkg##*.} -> bringing the clone to the front"
      root "monkey -p '$pkg' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; fi
    [ -n "$xy" ] && break
    dgk "look $try: $(printf '%s' "$tsv" | awk -F'\t' 'NF>=12&&$12!=""{print $12}' | tr '\n' ' ' | cut -c1-90)"
    [ $try -ge $tries ] && break
    [ "$(date +%s)" -ge "$dl" ] && { dgk "no Get key button within 5 min — giving the clone back to the key watcher"; break; }
    [ "${2:-}" = wait ] && ! root "pidof '$pkg'" >/dev/null 2>&1 && { dgk "clone closed while waiting for the key overlay"; break; }
    : > "$DGK_LOCK"; busy_mark "$pkg"; try=$((try+1)); sleep 6
    { [ "$(fg_clone)" != "$pkg" ] || focus_other; } && { root "monkey -p '$pkg' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; sleep 1; }   # only if something else took the front; never drag an in-game clone to its lobby
  done
  dgk "screencap ${sz:-0}B (look $try/$tries)"
  dgk "OCR words: $(printf '%s' "$tsv" | awk -F'\t' 'NF>=12&&$12!=""{print $12}' | tr '\n' ' ' | cut -c1-240)"
  # clean slate so we NEVER return a stale/expired link: clear logcat and kill any browser left from a previous run,
  # then stamp the tap time — we only accept a Chrome-History row visited AFTER this moment (a fresh link, not a cached one).
  root "logcat -c" >/dev/null 2>&1
  for b in com.android.chrome com.chrome.beta com.chrome.dev org.chromium.chrome com.sec.android.app.sbrowser com.opera.browser com.brave.browser; do root "am force-stop $b" >/dev/null 2>&1; done
  local tapT; tapT=$(date +%s); clip_clear
  if [ -n "$xy" ]; then root "input tap $xy" >/dev/null 2>&1; dgk "tapped Get key @ ${xy// /,}"
  else
    local osd; osd=$("$t" "$shot" stdout --psm 0 2>/dev/null | tr '\n' ' ' | grep -oE 'Orientation in degrees: [0-9]+|Rotate: [0-9]+' | tr '\n' ' ')
    dgk "Get key NOT found by OCR (orientation: ${osd:-n/a}). If the words above look scrambled the overlay is rotated and OCR must rotate first."
  fi
  # The ad link opens in Chrome. Android's VIEW-intent log AND Chrome's address bar both CLIP long URLs (and the bar
  # drops the "auth." subdomain), so neither has the whole thing. The only complete copy is the exact URL Chrome
  # recorded in its History DB. Give Chrome a few seconds to load + commit the page, then read it from History.
  has_token(){ printf '%s' "$1" | grep -qE '\?d=|/a\?|[?&][A-Za-z0-9_]+='; }
  local url='' cand durl me2 bp pkg_b rel hdb="/data/local/tmp/.hist.db"; me2=$(id -u)
  local SQL3; SQL3=$(command -v sqlite3 2>/dev/null)
  # Poll every 1.5 s for up to ~30 s (Chrome needs a moment to open the page and write it to History):
  # 1) the longest non-truncated platorelay URL in logcat (sometimes printed whole) — cheap
  # 2) Chrome's History DB — the full, untruncated, correct-subdomain URL. Copied out (+wal/+shm); only a row visited
  #    AFTER this tap (Chrome time = (unix+11644473600)*1e6), so an old/expired link is never returned.
  # The full Get-key link is LONG (~500 chars). Shorter forms of it show up too (a ~136-char /a?d= form in logcat, a
  # redirect row in Chrome History), and a short form taken first is what went out instead of the full link. So every
  # source is read and the LONGEST link wins: the clipboard (Delta copies the link there on the tap), logcat, and every
  # Chrome History row visited after the tap (Chrome time = (unix+11644473600)*1e6, so an old link is never returned).
  # A link of 300+ chars is the full one: we stop as soon as we have it; a short one gets ~8 s for the long one to appear.
  local best='' src='' ci last c_clip=0 c_log=0 c_hist=0 firstT=0; last=$(cat "$BASE/.dgk.lastlink" 2>/dev/null)
  if [ -n "$xy" ]; then for ci in 1 2 3 4 5; do sleep 0.6; cand=$(clip_get)
      if has_token "$cand" && [ "$cand" != "$last" ]; then c_clip=${#cand}; best=$cand; src=clipboard; break; fi; done
    [ "$c_clip" -gt 0 ] || dgk "clipboard: no new link (Android may not let DENG read it)"; fi
  local ctmin=$(( (tapT - 5 + 11644473600) * 1000000 )) try
  if [ ${#best} -lt 300 ]; then for try in $(seq 1 20); do sleep 1.5
    cand=$(root "logcat -d 2>/dev/null" | grep -oE "https?://[^ \"']*platorelay\.com[^ \"']*" | grep -v '\.\.\.' | awk '{ if(length($0)>m){m=length($0);u=$0} } END{ print u }')
    if has_token "$cand"; then [ ${#cand} -gt $c_log ] && c_log=${#cand}; [ ${#cand} -gt ${#best} ] && { best=$cand; src=logcat; }; fi
    if [ -n "$SQL3" ]; then
      for bp in "com.android.chrome|app_chrome/Default" "com.android.chrome|app_chrome" "com.sec.android.app.sbrowser|app_sbrowser/Default"; do
        pkg_b=${bp%%|*}; rel=${bp##*|}
        root "d=/data/data/$pkg_b/$rel/History; [ -f \"\$d\" ] && { cp \"\$d\" '$hdb'; cp \"\$d\"-wal '$hdb-wal' 2>/dev/null; cp \"\$d\"-shm '$hdb-shm' 2>/dev/null; chown $me2 '$hdb' '$hdb-wal' '$hdb-shm' 2>/dev/null; chmod 600 '$hdb' 2>/dev/null; }" >/dev/null 2>&1
        [ -s "$hdb" ] || continue
        cand=$("$SQL3" "$hdb" "SELECT url FROM urls WHERE url LIKE '%platorelay.com/%' AND last_visit_time > $ctmin ORDER BY length(url) DESC LIMIT 1;" 2>/dev/null)
        rm -f "$hdb" "$hdb-wal" "$hdb-shm" 2>/dev/null
        if has_token "$cand"; then [ ${#cand} -gt $c_hist ] && c_hist=${#cand}; [ ${#cand} -gt ${#best} ] && { best=$cand; src="Chrome History (${pkg_b##*.})"; }; fi
      done
    fi
    [ ${#best} -ge 300 ] && break                                     # the full link: done
    # a short form only: keep looking for the full link the whole ~30 s — a short form is never sent (it fails as an expired link)
  done; fi
  url=$best
  [ -n "$url" ] && dgk "link sources (chars): clipboard=$c_clip logcat=$c_log history=$c_hist -> took the longest, from $src"
  if [ "$src" = clipboard ] && [ ${#url} -ge 300 ]; then
    for b in com.android.chrome com.chrome.beta com.chrome.dev org.chromium.chrome com.sec.android.app.sbrowser com.opera.browser com.brave.browser; do root "am force-stop $b" >/dev/null 2>&1; done
    dgk "full link from the clipboard — browser closed at once"; fi
  # 3) last resort: Chrome's on-screen address bar (clipped; may drop the subdomain, so normalise the host)
  if ! has_token "$url"; then
    durl=$(ui_dump | grep -oE "([A-Za-z0-9-]+\.)*platorelay\.com[A-Za-z0-9?=&._~%/-]+" | awk '{ if(length($0)>m){m=length($0);u=$0} } END{ print u }')
    [ -n "$durl" ] && case "$durl" in *.platorelay.com*) url="https://$durl";; *) url="https://auth.$durl";; esac
  fi
  [ -n "$url" ] && dgk "link(${#url}c): ${url:0:120}" || dgk "no platorelay link found"
  # kill whatever browser opened it (Chrome and the Samsung/other common ones)
  for b in com.android.chrome com.chrome.beta com.chrome.dev org.chromium.chrome com.sec.android.app.sbrowser com.opera.browser com.brave.browser; do root "am force-stop $b" >/dev/null 2>&1; done
  dgk "browser killed"
  # Restore the healthy clones we left running: they were covered when the target came to the front, so bring each back
  # to its grid slot. Done BEFORE closing the target, so closing it does not flash the Home screen.
  if [ ${#KEEP[@]} -gt 0 ]; then dgk "restoring ${#KEEP[@]} healthy clone(s): ${KEEP[*]##*.}"
    for dp in "${KEEP[@]}"; do
      [ -f "$HOME/code616.sh" ] && timeout 20 bash "$HOME/code616.sh" --grid-slot "$dp" </dev/null >/dev/null 2>&1 || true
      root "monkey -p '$dp' -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1; sleep 1
    done
  fi
  # Park the worked clone in standby ONLY when a COMPLETE link was captured — then a key is genuinely on its way and the
  # clone should wait for it. If NO link was captured (OCR missed the button, overlay not up yet), parking it would make
  # hold_sync think "a link is waiting" and stop opening ANY clone — that deadlocked the whole farm. So on a miss we do
  # NOT park: we leave the clone running to try again next cycle.
  if has_token "$url" && [ ${#url} -ge 300 ]; then
    off_mark "$pkg"; : > "$BASE/.dgkpause/$pkg"; root "am force-stop $(fsu "$pkg")'$pkg'" >/dev/null 2>&1
    dgk "clone ${pkg##*.} on standby (waiting for a new key); ${#KEEP[@]} healthy clone(s) kept farming"
    api POST /api/device/delta-link "$(jq -nc --arg pkg "$pkg" --arg url "$url" '{pkg:$pkg,url:$url}')" >/dev/null 2>&1
    dgk "sent to Key Panel (HTTP ${HTTP:-?})"
    say "Delta key for ${pkg##*.} expired — a new Get-key link is in your Key Panel."
    echo "delta getkey ${pkg##*.}: link sent to Key Panel"
    DGKFAIL[$pkg]=0; DGK_SENT[$pkg]=$(date +%s); printf '%s' "$url" > "$BASE/.dgk.lastlink" 2>/dev/null
  elif [ -n "$url" ]; then
    rm -f "$BASE/.dgkpause/$pkg" 2>/dev/null; off_clear "$pkg"   # not a real wait: don't park
    dgk "link INCOMPLETE (${#url} chars, the full one is ~500) — not sending, left ${pkg##*.} to retry"
    echo "delta getkey ${pkg##*.}: only a truncated link — not sent (see diagnostic)"
  else
    rm -f "$BASE/.dgkpause/$pkg" 2>/dev/null; off_clear "$pkg"   # no link = don't park (never deadlock the farm)
    echo "delta getkey ${pkg##*.}: no link (button=$([ -n "$xy" ] && echo tapped || echo 'not found by OCR'))"
    # Rule F: after 3 Get-key tries in a row where OCR could not find the button, mail a heads-up with what OCR DID read,
    # so the owner knows the auto-fetch is stuck and what the screen looks like. Resets on the next success.
    if [ -z "$xy" ]; then DGKFAIL[$pkg]=$(( ${DGKFAIL[$pkg]:-0} + 1 ))
      if [ "${DGKFAIL[$pkg]}" -ge 3 ] && [ $(( $(date +%s) - ${DGKFAIL_AT[$pkg]:-0} )) -ge 3600 ]; then DGKFAIL_AT[$pkg]=$(date +%s)
        local words; words=$(printf '%s' "$tsv" | awk -F'\t' 'NF>=12&&$12!=""{print $12}' | tr '\n' ' ' | cut -c1-200)
        api POST /api/device/getkey-fail "$(jq -nc --arg pkg "$pkg" --argjson tries "${DGKFAIL[$pkg]}" --arg ocr "$words" '{pkg:$pkg,tries:$tries,ocr:$ocr}')" >/dev/null 2>&1
        dgk "mailed Get-key-stuck heads-up (${DGKFAIL[$pkg]} tries)"
      fi
    fi
  fi
  rm -f "$DGK_LOG.last" "$DGK_LOCK" 2>/dev/null; return 0; }
# --- Delta reject WATCHER (the real trigger) ---
# When Delta rejects a key it does NOT delete the license file — it leaves the file there and throws up a
# "Welcome back! / Access Delta by completing the key system / Get key" overlay (the exact screen in the Key Panel).
# So counting key-file restores (the old trigger) never fired: the file was never missing. That overlay IS a real
# Android view, so we watch the foreground clone for it and, when it is up, fetch a fresh Get-key link automatically.
declare -A DW_AT=()
DW_LOG="$BASE/.deltawatch"
# keep a short rolling trace of every watch tick, so the diagnostic shows WHY it did or didn't fire
dw_trace(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$DW_LOG"; tail -n 24 "$DW_LOG" > "$DW_LOG.t" 2>/dev/null && mv "$DW_LOG.t" "$DW_LOG" 2>/dev/null; }
# the package of the clone that is currently on top (empty if the launcher/Termux/a browser is on top)
fg_clone(){ local line
  line=$(root "dumpsys activity activities 2>/dev/null | grep -m1 ResumedActivity" 2>/dev/null)
  [ -n "$line" ] || line=$(root "dumpsys activity top 2>/dev/null | grep -m1 ACTIVITY" 2>/dev/null)
  [ -n "$line" ] || line=$(root "dumpsys window 2>/dev/null | grep -m1 -E 'mCurrentFocus|mFocusedApp'" 2>/dev/null)
  local p; p=$(printf '%s' "$line" | grep -oE ' u[0-9]+ [A-Za-z][A-Za-z0-9_.]*/' | head -1 | awk '{print $2}' | tr -d /)
  [ -n "$p" ] || return 0; [ ${#APPS[@]} -gt 0 ] || load_apps
  local q; for q in "${APPS[@]}"; do [ "$q" = "$p" ] && { printf '%s' "$p"; return 0; }; done; return 0; }   # any clone DENG runs, whatever its name
# count how many independent Delta-key markers uiautomator can see in the dump
delta_hits(){ printf '%s' "$1" | grep -oiE 'key system|access delta|welcome back|get ?key|enter key' | tr 'A-Z' 'a-z' | sort -u | wc -l; }
delta_watch(){ local p now xml sz hits; now=$(date +%s)
  autokey_on || return 0   # Auto bypass Delta key is off: never fetch a Get-key link by itself
  dgk_busy && { dw_trace "skip: a Get-key is already running"; return 0; }
  p=$(fg_clone)
  if [ -z "$p" ] || ! allowed "$p"; then dw_trace "fg=none (no clone on top)"; return 0; fi
  nolua "$p" && { dw_trace "fg=${p##*.} skip: the official Roblox app (no Delta key)"; return 0; }
  [ $(( now - ${DGK_AT[$p]:-0} )) -ge 900 ] || { dw_trace "fg=${p##*.} skip: fetched <15m ago"; return 0; }
  [ $(( now - ${DW_AT[$p]:-0} )) -ge 25 ] || return 0     # don't dump the same clone more than ~every 25s
  DW_AT[$p]=$now
  xml=$(ui_dump); sz=${#xml}; hits=$(delta_hits "$xml")
  dw_trace "fg=${p##*.} dumpB=$sz hits=$hits $([ "$hits" -lt 2 ] && printf 'seen:%s' "$(ui_texts "$xml" | tr '\n' '|' | cut -c1-120)")"
  [ "${hits:-0}" -ge 2 ] || return 0
  DGK_AT[$p]=$now
  logx "delta_watch: key overlay up on ${p##*.} -> fetching a Get-key link"
  say "Delta is making ${p##*.} redo the key — fetching a new Get-key link."
  ( delta_getkey "$p" >/dev/null 2>&1 ) & }
# every visible text / content-desc string, one per line
ui_texts(){ printf '%s' "$1" | grep -oE '(text|content-desc)="[^"]*"' | sed -E 's/^[^"]*"//; s/"$//' | grep -v '^$'; }
# pull a one-time code: a 5-8 char UPPERCASE alnum token containing at least one digit (skip obvious words)
ui_code(){ ui_texts "$1" | grep -oE '[A-Z0-9]{5,8}' | grep -E '[0-9]' | grep -Eiv '^(ROBLOX|ROBUX|LOGIN|SIGNUP|SIGNIN)$' | head -1; }
# bounds (4 ints, newline-separated) of the first node whose text/desc matches the regex ($2), case-insensitive
ui_bounds(){ printf '%s' "$1" | tr '>' '\n' | grep -iE "(text|content-desc)=\"[^\"]*($2)[^\"]*\"" | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -1 | grep -oE '[0-9]+'; }
# tap the centre of a bounds box (4 ints in $1)
ui_tap(){ local n=($1); [ ${#n[@]} -ge 4 ] || return 1; local x=$(( (${n[0]}+${n[2]})/2 )) y=$(( (${n[1]}+${n[3]})/2 )); root "input tap $x $y" >/dev/null 2>&1; }
# every CLICKABLE node's label (for diagnostics — tells us what the login screen actually offers)
ui_clicks(){ printf '%s' "$1" | tr '>' '\n' | grep -i 'clickable="true"' | grep -oE '(text|content-desc)="[^"]+"' | sed -E 's/^[^"]*"//; s/"$//' | grep -v '^$' | sort -u | tr '\n' '|' | cut -c1-320; }
# log to stderr so it lands in the agent log (the echoed result is captured for the panel and doesn't persist)
logx(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >&2; }

# Read the clone's OWN quick-login code from its on-disk log files (the screen is a GL surface uiautomator can't read).
# When the Roblox client requests a cross-device code it talks to auth-token-service; the code can surface in its logs.
# Returns the newest code-looking token, and (via qcode_dump) leaves raw candidates in .quicklast for diagnosis.
clone_qcode(){ local pkg="$1"; local d="/data/data/$pkg/files/appData/logs" files raw
  files=$(root "ls -t $d/*.log $d/*.txt 2>/dev/null | head -6" 2>/dev/null); [ -n "$files" ] || return 0
  raw=$(root "grep -rhoE '\"code\"[[:space:]]*:[[:space:]]*\"[A-Za-z0-9]{5,8}\"|auth-token-service[^ ]*|login/(create|enterCode|status)[^ ]*' $files 2>/dev/null | tail -60" 2>/dev/null)
  QCODE_RAW=$(printf '%s' "$raw" | tr -d '\r' | tail -8)
  printf '%s' "$raw" | grep -oE '"code"[[:space:]]*:[[:space:]]*"[A-Za-z0-9]{5,8}"' | grep -oE '[A-Za-z0-9]{5,8}"$' | tr -d '"' | tail -1; }
# Option B capture: read a clone's LIVE on-device cookie (born from a real login on this phone) and bank it.
# That cookie rotates back into any clone on this same phone with no password, because the device matches.
# capture ONE clone's on-device cookie into the bank. Prints a one-line result; returns 0 only when a cookie is banked.
capture_one(){
  local pkg="$1"; allowed "$pkg" || { echo "${pkg##*.}: unknown clone"; return 1; }
  local SQ; SQ=$(command -v sqlite3 2>/dev/null); [ -n "$SQ" ] || { pkg install -y sqlite >/dev/null 2>&1; SQ=$(command -v sqlite3 2>/dev/null); }
  [ -n "$SQ" ] || { echo "${pkg##*.}: need sqlite3"; return 1; }
  local T="/data/data/$pkg/app_webview/Default/Cookies"
  root "[ -e '$T' ]" 2>/dev/null || { echo "${pkg##*.}: not logged in (no cookie store)"; return 1; }
  local me W ck; me=$(id -u); W="$HOME/.ckcap.db"
  rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  root "cp '$T' '$W' 2>/dev/null; cp '$T-wal' '$W-wal' 2>/dev/null; cp '$T-journal' '$W-journal' 2>/dev/null; chown $me:$me '$W' '$W-wal' '$W-journal' 2>/dev/null; chmod 600 '$W' '$W-wal' '$W-journal' 2>/dev/null" 2>/dev/null
  ck=$("$SQ" "$W" "select value from cookies where host_key='.roblox.com' and name='.ROBLOSECURITY' order by length(value) desc limit 1" 2>/dev/null)
  rm -f "$W" "$W-wal" "$W-journal" "$W-shm" 2>/dev/null
  [ "${#ck}" -gt 50 ] || { echo "${pkg##*.}: not logged in (no account cookie)"; return 1; }
  local who uid uname udisp
  who=$(curl -sS -m 20 -H "Cookie: .ROBLOSECURITY=$ck" 'https://users.roblox.com/v1/users/authenticated' 2>/dev/null)
  uid=$(jq -r '.id // empty' <<<"$who" 2>/dev/null); uname=$(jq -r '.name // empty' <<<"$who" 2>/dev/null); udisp=$(jq -r '.displayName // empty' <<<"$who" 2>/dev/null)
  [ -n "$uid" ] || { echo "${pkg##*.}: cookie not valid ($(jq -r '.errors[0].message // "no auth"' <<<"$who" 2>/dev/null))"; return 1; }
  local resp; resp=$(curl -sS -m 20 -H "Authorization: Bearer $DEVICE_TOKEN" -H 'Content-Type: application/json' \
    -d "$(jq -nc --arg c "$ck" --argjson i "${uid:-null}" --arg n "$uname" --arg d "${udisp:-$uname}" '{cookie:$c,id:$i,name:$n,display:$d}')" \
    "$SERVER/api/device/cookie-capture" 2>/dev/null)
  if jq -e '.ok' <<<"$resp" >/dev/null 2>&1; then
    echo "${pkg##*.}: banked $uname ($uid)$(jq -e '.dup' <<<"$resp" >/dev/null 2>&1 && echo ' (already had it, re-tagged)')"; return 0
  fi
  echo "${pkg##*.}: save failed: $(jq -r '.error // "?"' <<<"$resp" 2>/dev/null)"; return 1
}
# Capture cookies into the bank. One clone (pkg = a package), or EVERY logged-in clone on this phone (pkg empty or "all").
# The website fires "all" at one phone (whole phone) or at every phone of the account (all accounts); each phone sweeps
# itself here. A clone that is not logged in is skipped, never counted as banked; only real cookies go to the bank.
cookie_capture(){
  local pkg="$1"
  if [ -z "$pkg" ] || [ "$pkg" = all ]; then
    load_apps
    [ ${#ALLPK[@]} -gt 0 ] || { echo 'no Roblox clones on this phone'; return 1; }
    local p ok=0 n=0 seen=" " out="" r
    for p in "${ALLPK[@]}"; do
      case "$seen" in *" $p "*) continue;; esac; seen="$seen$p "; n=$((n+1))
      r=$(capture_one "$p"); [ $? = 0 ] && ok=$((ok+1))
      out="$out$r"$'\n'
    done
    printf '%s' "$out"; echo "banked $ok of $n clone(s) on this phone"
    return 0
  fi
  capture_one "$pkg"
}
# Refresh / un-expire a banked cookie: mint a brand-new .ROBLOSECURITY for the SAME account via the auth-ticket
# redeem (the clone/phone's own region). Extends the cookie's life and recovers one that is close to expiring.
# Read-only toward the account (no password, no settings change); the fresh value is banked, the old one retired.
cookie_refresh(){
  local cid="$1"; [[ "$cid" =~ ^[0-9]+$ ]] || { echo 'bad cookie id'; return 1; }
  local body ck; body=$(curl -sS -m 25 -H "Authorization: Bearer $DEVICE_TOKEN" "$SERVER/api/device/cookie-fetch?id=$cid" 2>/dev/null)
  ck=$(jq -r '.cookie // empty' <<<"$body" 2>/dev/null); [ -n "$ck" ] || { echo 'cookie not found'; return 1; }
  local fail; fail(){ api POST /api/device/cookie-refreshed "$(jq -nc --argjson id "$cid" '{id:$id,ok:false}')"; }
  # 1) CSRF, 2) mint an authentication ticket, 3) redeem it -> Roblox returns a fresh cookie in Set-Cookie
  local csrf; csrf=$(curl -sS -m 15 -o /dev/null -D - -X POST -H "Cookie: .ROBLOSECURITY=$ck" -H 'Content-Type: application/json' 'https://auth.roblox.com/v1/authentication-ticket/' 2>/dev/null | tr -d '\r' | awk -F': ' 'tolower($1)=="x-csrf-token"{print $2}')
  # No CSRF token at all = Roblox won't authenticate this cookie for any action: it's dead/flagged (e.g. the account was
  # logged out). Mark it Dead in the bank so the badge tells the truth, instead of leaving it looking Alive.
  [ -n "$csrf" ] || { cookie_who "$ck"; if [ $? = 2 ]; then api POST /api/device/cookie-dead "$(jq -nc --argjson id "$cid" '{id:$id}')"; echo 'refresh: Roblox says signed out, marked Dead'; else fail; echo 'refresh: no csrf'; fi; return 1; }
  local tk; tk=$(curl -sS -m 20 -o /dev/null -D - -X POST -H "Cookie: .ROBLOSECURITY=$ck" -H "x-csrf-token: $csrf" -H 'Referer: https://www.roblox.com/' 'https://auth.roblox.com/v1/authentication-ticket/' 2>/dev/null | tr -d '\r' | awk -F': ' 'tolower($1)=="rbx-authentication-ticket"{print $2}')
  [ -n "$tk" ] || { fail; echo 'refresh: no ticket'; return 1; }
  local hdrs newck; hdrs=$(curl -sS -m 20 -D - -o /dev/null -X POST -H 'RBXAuthenticationNegotiation: 1' -H 'Content-Type: application/json' -d "{\"authenticationTicket\":\"$tk\"}" 'https://auth.roblox.com/v1/authentication-ticket/redeem' 2>/dev/null | tr -d '\r')
  newck=$(printf '%s' "$hdrs" | sed -n 's/.*\.ROBLOSECURITY=\([^;]*\).*/\1/p' | tail -1)
  if [ "${#newck}" -gt 50 ]; then
    api POST /api/device/cookie-refreshed "$(jq -nc --argjson id "$cid" --arg c "$newck" '{id:$id,ok:true,cookie:$c}')"; echo 'refreshed'
  else
    fail; echo 'refresh: no new cookie'; return 1
  fi
}
# A clone still running the reader from before live updates existed (it cannot load a newer one itself) is rejoined
# once, so it starts the new one; from then on reader updates load inside the running game. One clone at a time,
# only Steal An Anime Pack (the game whose reader changed), only when the new reader is already on disk, and at most
# once per reader version per clone.
INV_RJ_AT=0
inv_old_check(){ # pkg file tmpcopy
  local pkg="$1" f="$2" t="$3" ver mark="$BASE/.invrj/$1" now
  [ "$(jq -r '.game // empty' "$t" 2>/dev/null)" = stealanime ] || return 0
  jq -r '.inv.probe // ""' "$t" 2>/dev/null | grep -q '^\[sap\]' && return 0      # already the new reader
  ver=$(root "cat '${f%/*}/deng_inv.ver'" 2>/dev/null | tr -cd '0-9A-Za-z.-'); [ -n "$ver" ] || return 0   # new reader not installed yet
  [ "$(cat "$mark" 2>/dev/null)" = "$ver" ] && return 0
  now=$(date +%s); [ $((now - INV_RJ_AT)) -ge 240 ] || return 0                   # one clone at a time
  healthy "$pkg" || return 0                                                      # only a clone that is in the game
  INV_RJ_AT=$now; mkdir -p "$BASE/.invrj"; printf '%s' "$ver" > "$mark"
  local url; url=$(want_url "$pkg")
  say "${pkg##*.}: rejoining once so the new inventory reader starts"
  if [ -n "$url" ]; then ( rj_mark "$pkg"; rejoin_one "$pkg" "$url" >/dev/null 2>&1 ) &
  else ( root "am force-stop $(fsu "$pkg")'$pkg'" >/dev/null 2>&1; sleep 1; open_one "$pkg" >/dev/null 2>&1 ) & fi
  return 0; }
inv_upload(){
  [ ${#APPS[@]} -gt 0 ] || return 0
  # v1.9.6: the worker learns each clone's executor when it reads the clone list (every half minute), not on every look:
  # that question was most of a look's 4 s (34 phones), and a clone's executor does not change between two lists.
  # Anyone else calling this still asks every time.
  if [ "${1:-}" != worker ] || [ "${INVW_MAP:-0}" != 1 ]; then exec_map; INVW_MAP=1; fi
  local cmd='' d p line mt f k tmp="$BASE/.inv.${BASHPID:-$$}" pkg code
  for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = delta ] && cmd+="stat -c '%Y|%n' '$EXT_ROOT/$p/files/gloop/external/Workspace'/deng_inv_*.json '$EXT_ROOT/$p/files/gloop/external/Workspace'/deng_cat_*.json '$EXT_ROOT/$p/files/gloop/external/Workspace'/deng_mon_*.json 2>/dev/null; "; done
  while IFS= read -r d; do [ -n "$d" ] || continue; cmd+="for w in '$d/Workspace' '$d/workspace'; do [ -d \"\$w\" ] && stat -c '%Y|%n' \"\$w\"/deng_inv_*.json \"\$w\"/deng_cat_*.json \"\$w\"/deng_mon_*.json 2>/dev/null; done; "; done < <(printf '%s\n' "$SD_DIR"; [ "$ARX_N" -gt 0 ] && arx_dirs || printf '%s\n' "$ARX_DIR")
  while IFS= read -r line; do
    mt=${line%%|*}; f=${line#*|}; [[ "$mt" =~ ^[0-9]+$ ]] || continue
    # Android's shared storage does not tell upper from lower case, so "Workspace" and "workspace" are one folder there and
    # the same file is listed twice: it is remembered under one name (v1.9.2; before, such a file was uploaded twice)
    k=${f,,}; [ "${INV_SEEN[$k]:-}" = "$mt" ] && continue
    root "head -c 600000 '$f'" > "$tmp" 2>/dev/null; jq -e '.game' "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; continue; }
    case "$f" in
      */deng_cat_*) jq -c '{data: .}' "$tmp" > "$tmp.b" 2>/dev/null && code=$(inv_post /api/device/inv-cat "$tmp.b");;
      # Monitor (Dec 20): who is in this account's game server and where, written every 30 s by the reader
      */deng_mon_*) if pkg=$(inv_pkg_of "$f"); then jq -c --arg pkg "$pkg" '{pkg: $pkg, data: .}' "$tmp" > "$tmp.b" 2>/dev/null && code=$(inv_post /api/device/mon "$tmp.b"); else code=200; fi;;
      *) if pkg=$(inv_pkg_of "$f"); then jq -c --arg pkg "$pkg" '{pkg: $pkg, data: .}' "$tmp" > "$tmp.b" 2>/dev/null && code=$(inv_post /api/device/inv "$tmp.b")
           # the worker never rejoins a clone itself (its copy of the settings can be a moment old): it leaves a note and
           # the main round does the check
           if [ "${1:-}" = worker ]; then grep -q '"game":"stealanime"' "$tmp" 2>/dev/null && { mkdir -p "$BASE/.invold"; cp "$tmp" "$BASE/.invold/$pkg.json" 2>/dev/null && printf '%s' "$f" > "$BASE/.invold/$pkg.path"; }
           else inv_old_check "$pkg" "$f" "$tmp"; fi
         else code=200; fi;;   # a player not on this phone: nothing to send
    esac
    rm -f "$tmp" "$tmp.b"
    if [ "$code" = 200 ]; then INV_SEEN[$k]=$mt; else INV_FAIL=1; fi
  done < <([ -n "$cmd" ] && root "$cmd" 2>/dev/null)
  return 0; }
# ---------- inventory worker (v1.9.1) ----------
# Measured on 36 phones (Dec 31): one round of the main loop takes 14 s of work, 5 s of it uploading inventory, so a
# catch reached the website 14-18 s after the game wrote it. The upload now runs beside the round in its own loop: every
# 2 s it looks for files a clone has written and sends them. The main round only keeps it alive.
#   .invw_id    which worker is the current one (a worker that is not, e.g. left over from before an update, stops)
#   .invw_at    when the worker last started a look (the guard restarts one that is stuck)
#   .invw_ms    how long its last look took (sent with the report)
#   .invw_hold  the main round says: send nothing now (no key on this phone, or it is signing in again)
invw_ms(){ local m; m=$(cat "$BASE/.invw_ms" 2>/dev/null); [[ "$m" =~ ^[0-9]+$ ]] && printf '%s' "$m" || printf 0; }
# the report builder's own timings (probe_status writes .pt: 8 numbers), added to the round's as ",a,b,…"; nothing if absent
pt_ms(){ local m; m=$(cat "$BASE/.pt" 2>/dev/null); [[ "$m" =~ ^[0-9]+(,[0-9]+){7}$ ]] && printf ',%s' "$m"; return 0; }
# v2.0.2: the worker is a copy of the agent made when it started, so its list of which account is in which clone (RBX) was
# that moment's, for as long as it ran. A clone whose account was changed afterwards kept its OLD name there: the new
# account's files looked like "a player not on this phone" and were never sent, so the clone had no inventory and no
# Monitor row on the website (owner's phone, Jan 2: litesd megaluck313 -> thankyou1821). The main round writes the names
# to rbx_users every round; the worker reads that file again every half minute, and when a name changed it forgets what
# it has sent, so the new account's files go out on the next look even if they have not changed since.
users_reload(){ local f="${C616_CFG%/*}/rbx_users" pkg u was now=''
  [ -r "$f" ] || return 0
  was=$(for pkg in "${!RBX[@]}"; do printf '%s %s\n' "$pkg" "${RBX[$pkg]}"; done | LC_ALL=C sort)
  RBX=(); while read -r pkg u; do [[ -n "$pkg" && "$u" =~ ^[A-Za-z0-9_]{3,20}$ ]] && RBX[$pkg]=$u; done < "$f"
  now=$(for pkg in "${!RBX[@]}"; do printf '%s %s\n' "$pkg" "${RBX[$pkg]}"; done | LC_ALL=C sort)
  [ "$was" = "$now" ] || INV_SEEN=()
  return 0; }
inv_worker(){ local me="$1" id="${BASHPID:-$$}" n=0 t0 t1
  trap '' HUP; printf '%s' "$id" > "$BASE/.invw_id"
  while kill -0 "$me" 2>/dev/null && [ "$(cat "$BASE/.invw_id" 2>/dev/null)" = "$id" ]; do
    date +%s > "$BASE/.invw_at"
    if [ $((n % 15)) = 0 ]; then users_reload; load_conf; load_apps; INVW_MAP=0; fi      # settings, the site's address and the clone list, fresh every half minute
    n=$((n+1))
    if [ -n "$DEVICE_TOKEN" ] && [ ! -f "$BASE/.invw_hold" ]; then
      INV_FAIL=0; t0=${EPOCHREALTIME/[.,]/}; inv_upload worker; t1=${EPOCHREALTIME/[.,]/}
      case "$t0$t1" in ''|*[!0-9]*) ;; *) printf '%s' "$(( (t1 - t0) / 1000 ))" > "$BASE/.invw_ms";; esac
    fi
    if [ "${INV_FAIL:-0}" = 1 ]; then sleep 10; else sleep 2; fi   # the site did not take an upload: it is tried again, but not every 2 s
  done; }
INVW=''
# keeps exactly one worker running; if one cannot be kept (3 starts in a row died at once) the round uploads as before
inv_guard(){ local at now
  if [ "${INVW_BAD:-0}" -ge 3 ]; then inv_upload; return 0; fi
  now=$(date +%s); at=$(cat "$BASE/.invw_at" 2>/dev/null); [[ "$at" =~ ^[0-9]+$ ]] || at=$now
  if [ -n "$INVW" ] && kill -0 "$INVW" 2>/dev/null; then
    [ $((now - at)) -le 300 ] && { INVW_BAD=0; return 0; }
    kill -9 "$INVW" 2>/dev/null; say 'Inventory worker was stuck: restarted.' >> "$BASE/agent.log" 2>/dev/null   # a system command that never answered
  elif [ -n "$INVW" ] && [ $((now - ${INVW_AT:-0})) -lt 20 ]; then INVW_BAD=$(( ${INVW_BAD:-0} + 1 )); fi
  date +%s > "$BASE/.invw_at"; inv_worker "$$" >/dev/null 2>&1 & INVW=$!; INVW_AT=$now; return 0; }
# the stealanime reader check the worker left for the main round
inv_old_tick(){ local m pkg f
  for m in "$BASE"/.invold/*.path; do [ -f "$m" ] || continue; pkg=${m##*/}; pkg=${pkg%.path}; f=$(cat "$m" 2>/dev/null)
    [ -f "$BASE/.invold/$pkg.json" ] && [ -n "$f" ] && allowed "$pkg" && inv_old_check "$pkg" "$f" "$BASE/.invold/$pkg.json"
    rm -f "$m" "$BASE/.invold/$pkg.json"; done; return 0; }
# ---------- captcha detection ----------
# Roblox puts a captcha (Arkose Labs FunCaptcha) in front of an account it suspects, and the Roblox client writes that
# challenge in its own log for this launch. The markers below are captcha-only words; plain "challenge" is not used.
# probe_status runs in a subshell every few seconds, so the once-a-minute memory lives in small files: $CAPD/<pkg> holds
# "<checked at> <found 0/1> <clone start>" and $CAPD/<pkg>.ev the last proof written (so the report is not flooded).
CAP_RE='captcha|arkose|funcaptcha|rblx-challenge'
CAP_EV="$BASE/.captcha_ev"; CAPD="$BASE/.cap"
cap_check(){
  local pkg="$1" since="$2" now hit c='' found='' s0='' f; now=$(date +%s)
  allowed "$pkg" || return 1
  [[ "$since" =~ ^[0-9]+$ ]] || since=$((now - 1800))   # no process start time: only a log written in the last 30 min counts
  f="$CAPD/$pkg"
  if [ -f "$f" ]; then read -r c found s0 < "$f" 2>/dev/null
    # same launch of the clone and checked under a minute ago: reuse the answer
    if [[ "$c" =~ ^[0-9]+$ ]] && [ "${s0:-}" = "$since" ] && [ $((now - c)) -lt 60 ]; then [ "${found:-0}" = 1 ]; return; fi
  fi
  mkdir -p "$CAPD" 2>/dev/null
  # this launch only: the clone's newest log file, and only if it was written after the clone started
  # A challenge that the clone already CLEARED (challengeCompleted) or that Roblox dismissed (challengeInvalidated/Abandoned)
  # is not an active captcha — those lines still contain the captcha words, so exclude them or a solved captcha lingers as
  # a false CAPTCHA state (the litesc "CAPTCHA with no captcha" bug).
  hit=$(root "f=\$(ls -t /data/data/$pkg/files/appData/logs/*.log /data/data/$pkg/files/appData/logs/*.txt 2>/dev/null | head -1); [ -n \"\$f\" ] && [ \"\$(stat -c %Y \"\$f\" 2>/dev/null || echo 0)\" -ge $since ] && grep -iE '$CAP_RE' \"\$f\" 2>/dev/null | grep -ivE 'challenge(Completed|Invalidated|Abandoned|Dismissed|Cancelled|Canceled)' | tail -n 2" 2>/dev/null)
  if [ -z "$hit" ]; then printf '%s 0 %s\n' "$now" "$since" > "$f" 2>/dev/null; return 1; fi
  printf '%s 1 %s\n' "$now" "$since" > "$f" 2>/dev/null
  # proof for the report: the matching log lines, cut short, with anything token-like blanked out (never a cookie)
  local ev; ev=$(printf '%s' "$hit" | tr -d '\r' | sed -E 's/\.ROBLOSECURITY[^ ;]*/.ROBLOSECURITY=<hidden>/g; s/[A-Za-z0-9_+\/=.-]{40,}/<long>/g' | cut -c1-220)
  if [ "$(cat "$f.ev" 2>/dev/null)" != "$ev" ]; then printf '%s' "$ev" > "$f.ev" 2>/dev/null
    { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$pkg"; printf '%s\n' "$ev" | sed 's/^/    /'; } >> "$CAP_EV" 2>/dev/null
    tail -n 60 "$CAP_EV" > "$CAP_EV.t" 2>/dev/null && mv -f "$CAP_EV.t" "$CAP_EV" 2>/dev/null
  fi
  return 0
}
# ---------- captcha / stuck-join auto-recovery (monitor-driven) ----------
# Two things a per-clone STATE can't fix on its own, so the agent acts while Auto-Rejoin (the monitor) is on:
#   1) a captcha the member never solves would sit "CAPTCHA" forever (the marker lives in the clone's log, so it doesn't
#      clear until the clone reaches the game). After CAP_MAX we stop the clone (Standby) and log why — not stuck, and the
#      member knows to solve it or swap the account.
#   2) a join that fails with an HTTP/server error (e.g. 529 "Eror saat Bergabung") leaves the Roblox dialog on screen with
#      a "Coba Lagi" (Try Again) button and no heartbeat, so nothing brings it back. We tap that button (ui_reconnect) to
#      retry the join without a full relaunch. This is also what clears the 529 a member hits right AFTER solving a captcha
#      (the captcha label lingers from the log, but the real blocker is now the 529), getting the clone into the map.
# Throttled per clone (the uiautomator dump is heavy) and only pokes a clone that is actually stuck — never a normal join.
CAPSEENP="$BASE/.capseen"; CMNT="$BASE/.cmnt"; CAP_MAX=240
maint_reconnect(){ local p="$1" now last tf; now=$(date +%s); mkdir -p "$CMNT"; tf="$CMNT/$p.rc"
  [ -s "$tf" ] && { last=$(cat "$tf" 2>/dev/null); [[ "$last" =~ ^[0-9]+$ ]] && [ $((now-last)) -lt 45 ] && return 0; }
  printf '%s' "$now" > "$tf"; ui_reconnect "$p" >/dev/null 2>&1 || true; }
# Auto private-server self-heal: a private server we create on a game that doesn't give FREE ones (or with a R$0 account)
# comes back with a share link Roblox then rejects at join time ("Tautan Tidak Valid / link doesn't exist"), so the clone
# sits at the lobby forever. When a clone that has a cached private-server link has been stuck out of the game long enough,
# drop that link, mark the map "no free private server" (so Auto PS stops recreating it → public), and rejoin to a public
# server. A clone with no private-server link (already public) is left alone, so this never touches a normal join.
ps_fallback(){ local p="$1" now="$2" cf place sf since
  cf=$(ls "$PS_CACHE/$p".* 2>/dev/null | grep -v '\.nofree2\.' | head -1)
  [ -n "$cf" ] || { rm -f "$CMNT/$p.stuck" 2>/dev/null; return 0; }
  sf="$CMNT/$p.stuck"; mkdir -p "$CMNT"
  if [ -s "$sf" ]; then since=$(cat "$sf" 2>/dev/null); [[ "$since" =~ ^[0-9]+$ ]] || { since=$now; printf '%s' "$now" > "$sf"; }
  else since=$now; printf '%s' "$now" > "$sf"; fi
  [ $((now-since)) -ge 180 ] || return 0   # a normal load on a full phone takes 1-2 min: 80s threw good links away
  place=${cf##*.}
  rm -f "$PS_CACHE/$p".* 2>/dev/null
  rm -f "$sf" 2>/dev/null
  if [ ! -f "$CMNT/$p.psfail" ]; then : > "$CMNT/$p.psfail"
    say "${p##*.}: not in its private server after 3 min — trying once more with a fresh link."
  else rm -f "$CMNT/$p.psfail"; [[ "$place" =~ ^[0-9]+$ ]] && : > "$PS_CACHE/$p.nofree2.$place"
    say "${p##*.}: private server didn't open twice — switched to a public server and rejoined."; fi
  ps_links_sync
  local u; u=$(want_url "$p" 2>/dev/null); [ -n "$u" ] && rejoin_one "$p" "$u" >/dev/null 2>&1; }
clone_maint(){ local st="$1" now p state seen f; [ "$(mon_on)" = true ] || return 0
  now=$(date +%s); mkdir -p "$CAPSEENP"
  while IFS=$'\t' read -r p state; do [ -n "$p" ] || continue
    case "$state" in
      captcha) f="$CAPSEENP/$p"
        if [ -s "$f" ]; then seen=$(cat "$f" 2>/dev/null); [[ "$seen" =~ ^[0-9]+$ ]] || { seen=$now; printf '%s' "$now" > "$f"; }
        else seen=$now; printf '%s' "$now" > "$f"; fi
        if [ $((now-seen)) -ge "$CAP_MAX" ]; then
          off_mark "$p"; quiet_stop "$p" >/dev/null 2>&1; rm -f "$f" "$CAPD/$p" "$CAPD/$p.ev" 2>/dev/null
          say "${p##*.}: captcha not solved for $((CAP_MAX/60)) min — put on Standby. Solve it on the clone (or swap the account), then Start again."
        elif [ "$(cfg_num CAPSWAP 0)" = 1 ] && [ $((now-seen)) -ge 45 ]; then cap_cookie_swap "$p"   # member opted in: sign out + swap a fresh account from the bank
        elif [ $((now-seen)) -ge 60 ]; then maint_reconnect "$p"   # past the first minute: clear any 529/HTTP dialog sitting behind a solved captcha
        fi ;;
      dc)      rm -f "$CAPSEENP/$p" 2>/dev/null; maint_reconnect "$p"; ps_fallback "$p" "$now" ;;   # disconnected / join-error → tap Coba Lagi, and self-heal a dead private-server link
      joining) rm -f "$CAPSEENP/$p" 2>/dev/null; ps_fallback "$p" "$now" ;;                          # stuck "Joining Map" with a bad private-server link → public (never pokes a normal/public join)
      ingame|idle) rm -f "$CAPSEENP/$p" "$CMNT/$p.stuck" "$CMNT/$p.psfail" 2>/dev/null ;;
      *)       rm -f "$CAPSEENP/$p" "$CMNT/$p.stuck" 2>/dev/null ;;                                   # in game / opening / rejoining → reset both timers
    esac
  done < <(jq -r '.list[]? | select(.running==true) | [.pkg,.state] | @tsv' <<<"$st" 2>/dev/null)
}
# ---- Facelock: Roblox's age / face verification wall ----
# When an account is blocked from joining any experience until it verifies its age, the clone stays running and signed in
# but never reaches the game. We DETECT and report that state ("facelock") so the clone is labelled and the monitor stops
# rejoining it — a pointless churn that only flags the account more. We never attempt the verification itself; the member
# does that manually (e.g. in a browser). Detection reads the clone's own client log for the verification wording, exactly
# like the captcha check, and records the matched lines (tokens blanked) for the report so the wording can be confirmed.
FACE_RE='age[ _-]?(verif|estimat)|verif[a-z]*[ _-]?(age|identity)|facial[ _-]?age|verify[ _-]?your[ _-]?age|id[ _-]?verification|identity[ _-]?verification|age[ _-]?(check|gate|restrict)'
# The "Akun terkunci" / confirm-you're-human account lock. This one is NOT in the client log (it's a WebView dialog), so
# face_check reads it off the screen as a fallback. Phrases straight from the dialog (ID + EN), kept specific so a normal
# home screen never matches: "Akun terkunci", "aktivitas mencurigakan", "membuka kunci", "mengonfirmasi bahwa kamu adalah manusia".
LOCK_RE='akun terkunci|account locked|aktivitas( yang)? mencurigakan|suspicious activity|membuka kunci akun|mengonfirmasi bahwa kamu|adalah manusia|confirm.{0,12}human|you are (a )?human|verify.{0,8}human'
FACE_EV="$BASE/.facelock_ev"; FACED="${C616_CFG%/*}/face"   # shared dir so the Termux monitor can read it and skip rejoin
# Roblox itself refuses a locked or punished account: every request answers 403 "User is moderated" (Dec 27: a facelocked
# clone was kicked, then failed every join with 529 and nothing in its log said why). Asked from this phone, for a clone
# that cannot get in, at most every 10 minutes. ACCT = 'ok' | 'lock' (no punishment on record: verification / security
# lock) | 'ban|<what>|<until>' | '' (no answer). ACCT_RAW = Roblox's own words, for the report.
ACCT=''; ACCT_RAW=''
acct_ask(){ local ck r code body m mc what till; ACCT=''; ACCT_RAW=''
  ck=$(ps_clone_cookie "$1") || { ACCT_RAW='no sign-in found'; return 1; }
  r=$(curl -sS -m 15 -w '\n%{http_code}' -H "Cookie: .ROBLOSECURITY=$ck" 'https://users.roblox.com/v1/users/authenticated' 2>/dev/null); code=${r##*$'\n'}; body=${r%$'\n'*}
  ACCT_RAW="$code ${body:0:160}"
  [ "$code" = 200 ] && { ACCT=ok; return 0; }
  [ "$code" = 403 ] && grep -qi 'moderated' <<<"$body" || return 1
  m=$(curl -sS -m 15 -w '\n%{http_code}' -H "Cookie: .ROBLOSECURITY=$ck" 'https://usermoderation.roblox.com/v1/not-approved' 2>/dev/null); mc=${m##*$'\n'}; m=${m%$'\n'*}
  ACCT_RAW+=" / $mc $(tr -d '\r\n' <<<"$m" | cut -c1-600)"
  [ "$mc" = 200 ] || return 1
  what=$(jq -r '.punishmentTypeDescription // empty' <<<"$m" 2>/dev/null | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40); till=$(jq -r '.endDate // empty' <<<"$m" 2>/dev/null | tr -cd '0-9TZ:.-' | cut -c1-30)
  [ -n "$what" ] && ACCT="ban|$what|$till" || ACCT=lock; return 0; }
face_check(){
  local pkg="$1" since="$2" now hit c='' found='' s0='' f; now=$(date +%s)
  allowed "$pkg" || return 1
  [[ "$since" =~ ^[0-9]+$ ]] || since=$((now - 1800))
  f="$FACED/$pkg"
  if [ -f "$f" ]; then read -r c found s0 < "$f" 2>/dev/null
    if [[ "$c" =~ ^[0-9]+$ ]] && [ "${s0:-}" = "$since" ] && [ $((now - c)) -lt 60 ]; then [ "${found:-0}" = 1 ]; return; fi
  fi
  mkdir -p "$FACED" 2>/dev/null
  # (1) age / face verification — the client writes this wall to its own log
  hit=$(root "f=\$(ls -t /data/data/$pkg/files/appData/logs/*.log /data/data/$pkg/files/appData/logs/*.txt 2>/dev/null | head -1); [ -n \"\$f\" ] && [ \"\$(stat -c %Y \"\$f\" 2>/dev/null || echo 0)\" -ge $since ] && grep -iE '$FACE_RE' \"\$f\" 2>/dev/null | tail -n 4" 2>/dev/null)
  # (2) the "Akun terkunci" account lock — a WebView dialog the log never records, so read it off the SCREEN. Filtered to
  # THIS clone's window by package= so another visible clone's lock is never misattributed. Only when the log check missed,
  # and the 60s result cache above means this heavy uiautomator dump runs at most once a minute per stuck clone.
  if [ -z "$hit" ]; then
    hit=$(ui_dump 2>/dev/null | tr '>' '\n' | grep -i "package=\"$pkg\"" | grep -oiE 'text="[^"]*"' | grep -iE "$LOCK_RE" | head -2)
  fi
  # (3) Roblox's own answer. Only when this session was refused again and again (403), so a slow load asks nothing
  local kind=lock q="$f.ask" qa='' qk='' n
  if [ -z "$hit" ]; then
    n=$(root "f=\$(ls -t /data/data/$pkg/files/appData/logs/*.log /data/data/$pkg/files/appData/logs/*.txt 2>/dev/null | head -1); [ -n \"\$f\" ] && tail -c 3000000 \"\$f\" | grep -ac 'status:403.*bodySize:5[0-9]'" 2>/dev/null | tr -cd '0-9')
    if [ "${n:-0}" -ge 3 ]; then
      [ -f "$q" ] && IFS=' ' read -r qa qk < "$q"
      if ! [[ "$qa" =~ ^[0-9]+$ ]] || [ $((now-qa)) -ge 600 ]; then acct_ask "$pkg"; qk=$ACCT; printf '%s %s\n' "$now" "$qk" > "$q" 2>/dev/null; fi
      case "$qk" in lock) hit='Roblox: User is moderated, no punishment listed (account lock)';; ban*) kind=ban; hit="Roblox: $qk";; esac
    fi
  fi
  if [ -z "$hit" ]; then printf '%s 0 %s\n' "$now" "$since" > "$f" 2>/dev/null; return 1; fi
  printf '%s 1 %s\n' "$now" "$since" > "$f" 2>/dev/null; printf '%s' "$kind" > "$f.kind" 2>/dev/null
  local ev; ev=$(printf '%s' "$hit" | tr -d '\r' | sed -E 's/\.ROBLOSECURITY[^ ;]*/.ROBLOSECURITY=<hidden>/g; s/[A-Za-z0-9_+\/=.-]{40,}/<long>/g' | cut -c1-220)
  if [ "$(cat "$f.ev" 2>/dev/null)" != "$ev" ]; then printf '%s' "$ev" > "$f.ev" 2>/dev/null
    { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$pkg"; printf '%s\n' "$ev" | sed 's/^/    /'; } >> "$FACE_EV" 2>/dev/null
    tail -n 60 "$FACE_EV" > "$FACE_EV.t" 2>/dev/null && mv -f "$FACE_EV.t" "$FACE_EV" 2>/dev/null
  fi
  return 0
}
SCRX='{}'
scan_scripts(){ SCRX=$(local_scripts | awk '{printf "%s\t%s\n", $1, $4}' | jq -Rnc '[inputs | split("\t") | {(.[0]): .[1]}] | add // {}' 2>/dev/null) || SCRX='{}'; [ -n "$SCRX" ] || SCRX='{}'; }

# ---------- settings sync: website <-> Termux menu (3-way merge) ----------
# Last agreed state lives in sync.state. If only one side changed since then, that side
# wins; if both changed, the website wins. Runs when the website's rev changes and
# every 30 seconds to catch edits made in the Termux menu.
STATE="$BASE/sync.state"; REMOTE="$BASE/remote.json"; LAST_REV=-1
md5(){ md5sum | cut -d' ' -f1; }
# Per-package scripts (website: Script › Choose packages). They come from the website only and land only in the
# folders of the chosen clones: an own-folder Delta clone gets it in its own Autoexecute; a clone on shared Delta or
# Arceus X shares one folder with its siblings, so there it runs on all of them (the website says so). What was
# written is remembered in pkgscr.state ("name<TAB>folder<TAB>md5"), so a clone that is unticked or a script that is
# removed is cleaned up again — and only files DENG wrote are ever removed.
PKSTATE="$BASE/pkgscr.state"
write_pkg_scripts(){ local cfg="$1" n i j name ex body p dir f h
  n=$(jq '(.pkg_scripts // []) | length' <<<"$cfg" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [ "$n" = 0 ] && [ ! -s "$PKSTATE" ] && return 0
  script_dirs >/dev/null   # exec_map + make sure every Autoexecute folder exists
  local -A WANT=() SRC=() OLD=()
  local pdir="$BASE/ps"; rm -rf "$pdir"; mkdir -p "$pdir"
  for ((i=0;i<n;i++)); do name=$(jq -r ".pkg_scripts[$i].name" <<<"$cfg"); script_ok "$name" || continue
    ex=$(jq -r ".pkg_scripts[$i].ex // empty" <<<"$cfg"); jq -j ".pkg_scripts[$i].body" <<<"$cfg" > "$pdir/$name"; h=$(md5 < "$pdir/$name")
    while IFS= read -r p; do [ -n "$p" ] || continue
      case "${EXE[$p]:-}" in
        delta) [ "$ex" = arceus ] && continue; dir="$EXT_ROOT/$p/files/gloop/external/Autoexecute";;
        sdelta) [ "$ex" = arceus ] && continue; dir="$SD_AUTO";;
        arceus) [ "$ex" = delta ] && continue; dir=$(arx_auto_of "$p");;
        *) continue;; esac
      [ -n "$dir" ] && { WANT["$name"$'\t'"$dir"]=$h; SRC["$name"$'\t'"$dir"]="$pdir/$name"; }
    done < <(jq -r ".pkg_scripts[$i].pkgs[]? // empty" <<<"$cfg" | grep -xF -f <(printf '%s\n' "${APPS[@]}"))
  done
  [ -f "$PKSTATE" ] && while IFS=$'\t' read -r name dir h; do [ -n "$name" ] && OLD["$name"$'\t'"$dir"]=$h; done < "$PKSTATE"
  # remove what DENG wrote before and is no longer wanted there
  for f in "${!OLD[@]}"; do [ -n "${WANT[$f]:-}" ] && continue; name=${f%%$'\t'*}; dir=${f#*$'\t'}
    script_ok "$name" && root "rm -f '$dir/$name.lua'" >/dev/null 2>&1 && say "- script $name (package)"; done
  # write (only when the folder's copy differs)
  : > "$PKSTATE.n"; local -A HAVE=(); local mc=''
  for f in "${!WANT[@]}"; do name=${f%%$'\t'*}; dir=${f#*$'\t'}; mc+="md5sum '$dir/$name.lua'; "; done
  # one root call reads every copy's checksum (this runs every 30 s): "md5  /path/name.lua"
  [ -n "$mc" ] && while read -r h f; do [ -n "$f" ] && HAVE[$f]=$h; done < <(root "$mc" 2>/dev/null)
  for f in "${!WANT[@]}"; do name=${f%%$'\t'*}; dir=${f#*$'\t'}
    h=${HAVE["$dir/$name.lua"]:-}
    if [ "$h" != "${WANT[$f]}" ]; then root "cat > '$dir/$name.lua'" < "${SRC[$f]}" >/dev/null 2>&1 && say "↓ script $name (package)"; fi
    printf '%s\t%s\t%s\n' "$name" "$dir" "${WANT[$f]}" >> "$PKSTATE.n"; done
  mv "$PKSTATE.n" "$PKSTATE"; }
sync_now(){
  local cfg="$1" lt rt bt nt push='{}' name l r b
  [ -n "$cfg" ] || return 0
  write_pkg_links "$cfg"   # per-package links come from the website only
  write_pkg_scripts "$cfg"   # per-package scripts too: they never take part in the two-way sync below
  load_pskip "$cfg"          # scripts switched off for single clones
  local f rmc=''; for f in "${!PSKIPD[@]}"; do rmc+="rm -f '${f#*$'\t'}/${f%%$'\t'*}.lua'; "; done; [ -n "$rmc" ] && root "$rmc" >/dev/null 2>&1
  local -A PKN=(); while IFS= read -r name; do [ -n "$name" ] && PKN[$name]=1; done < <(jq -r '(.pkg_scripts // [])[].name' <<<"$cfg" 2>/dev/null)
  lt=$(local_target); rt=$(remote_target "$cfg"); bt=$(sed -n 's/^T //p' "$STATE" 2>/dev/null)
  if [ "$lt" = "$rt" ]; then nt=$lt
  elif [ "$lt" = "$bt" ]; then apply_target "$rt"; nt=$rt; say "↓ private link from website"
  elif [ "$rt" = "$bt" ]; then push=$(jq -c --argjson t "$(target_json "$lt")" '.target=$t' <<<"$push"); nt=$lt; say "↑ private link to website"
  else apply_target "$rt"; nt=$rt; fi

  declare -A L=() R=() B=() N=() C=()
  local ndd cn gx dn; ndd=$(script_dirs_ex delta | grep -c .); declare -A G=() RX=()
  while read -r name l cn gx dn; do [ -n "$name" ] && { L[$name]=$l; C[$name]=${dn:-0}; G[$name]=$gx; }; done < <(local_scripts)
  local rdir="$BASE/rs"; rm -rf "$rdir"; mkdir -p "$rdir"; local i cnt
  cnt=$(jq '.scripts|length' <<<"$cfg" 2>/dev/null || echo 0)
  for ((i=0;i<cnt;i++)); do name=$(jq -r ".scripts[$i].name" <<<"$cfg"); script_ok "$name" || continue
    jq -j ".scripts[$i].body" <<<"$cfg" > "$rdir/$name"; R[$name]=$(md5 < "$rdir/$name"); RX[$name]=$(jq -r ".scripts[$i].ex // empty" <<<"$cfg"); done
  while read -r name b; do [ -n "$name" ] && B[$name]=$b; done < <(sed -n 's/^S //p' "$STATE" 2>/dev/null)
  # which script folders exist now vs at the last sync: after clones were added/removed, a script that is on the
  # website but on none of the current clones must be COPIED to them, not read as "deleted on the phone"
  local dsig dold dchg=0 sdl; sdl=$(script_dirs); dsig=$(sort <<<"$sdl" | md5); dold=$(sed -n 's/^D //p' "$STATE" 2>/dev/null)
  # no executor folder on this phone: nowhere to put a script, so nothing is compared (before, it wrote "↓ script prem"
  # every minute and nothing landed); the scripts are copied once a Delta / Arceus X folder is there
  if [ -z "$sdl" ]; then L=(); R=(); B=(); [ -f "$BASE/.noexec_said" ] || { say "No Delta or Arceus X folder on this phone: scripts are copied once one is there"; : > "$BASE/.noexec_said"; }
  else rm -f "$BASE/.noexec_said"; fi
  [ "$dsig" = "$dold" ] || dchg=1
  local -a puts=() dels=()
  for name in $(printf '%s\n' "${!L[@]}" "${!R[@]}" "${!B[@]}" | sort -u); do
    [ -n "${PKN[$name]:-}" ] && continue   # a per-package script: handled by write_pkg_scripts
    l=${L[$name]:-}; r=${R[$name]:-}; b=${B[$name]:-}
    if [ "$l" = "$r" ]; then [ -n "$l" ] && N[$name]=$l
      # some Delta clones are missing a Delta script: copy it to them (never across Delta and Arceus X)
      if [ -n "$l" ] && [[ "${G[$name]:-}" == *d* ]] && [ "${C[$name]:-0}" -lt $(( ndd - ${PSKIPN[$name]:-0} )) ] && [ -f "$rdir/$name" ]; then write_script_file "$name" "$rdir/$name" delta; fi
    elif [ "$l" = "$b" ] || { [ "$r" != "$b" ] && [ -n "$r" ]; } || { [ "$dchg" = 1 ] && [ -z "$l" ] && [ -n "$r" ]; }; then   # take the website's version
      if [ -n "$r" ]; then local wx; if [ -n "${G[$name]:-}" ]; then wx=$(ex_of_groups "${G[$name]}"); else wx=${RX[$name]:-}; fi
        write_script_file "$name" "$rdir/$name" "$wx" && N[$name]=$r; else remove_script "$name"; fi
      say "↓ script $name"
    else                                                                  # take the cloud phone's version
      if [ -z "$l" ] && [ -n "$r" ] && [ -n "${PSKIPN[$name]:-}" ]; then N[$name]=$r; continue; fi   # off on every clone here by choice: not a delete
      if [ -n "$l" ]; then puts+=("$name"); N[$name]=$l; else dels+=("$name"); fi
      say "↑ script $name"
    fi
  done
  [ -z "$sdl" ] || hub_tidy "$(printf '%s\n' "${!N[@]}" "${!PKN[@]}" "${!R[@]}")"   # Arceus X: copies of scripts that are gone leave its Script Hub too
  if [ ${#puts[@]} -gt 0 ] || [ ${#dels[@]} -gt 0 ]; then
    local pj='[]' f="$BASE/.up.$$"
    for name in "${puts[@]}"; do local_script_file "$name" "$f" || continue
      pj=$(jq -c --arg n "$name" --rawfile b "$f" --arg x "$(ex_of_groups "${G[$name]:-da}")" '.+[{name:$n,body:$b,ex:$x}]' <<<"$pj"); done; rm -f "$f"
    push=$(jq -c --argjson p "$pj" --argjson d "$(printf '%s\n' "${dels[@]}" | jq -Rsc 'split("\n")|map(select(length>0))')" '.scripts_put=$p|.scripts_del=$d' <<<"$push")
  fi
  if [ "$push" != '{}' ]; then
    api POST /api/device/sync "$push"
    [ "$HTTP" = 200 ] && { printf '%s' "$RESP" > "$REMOTE"; LAST_REV=$(jq -r '.rev // -1' <<<"$RESP"); } || return 1
  fi
  { printf 'T %s\n' "$nt"; printf 'D %s\n' "$dsig"; for name in "${!N[@]}"; do printf 'S %s %s\n' "$name" "${N[$name]}"; done; } > "$STATE.n" && mv "$STATE.n" "$STATE"
}
pull_and_sync(){ api GET /api/device/config; [ "$HTTP" = 200 ] || return 1
  printf '%s' "$RESP" > "$REMOTE"; LAST_REV=$(jq -r '.rev // -1' <<<"$RESP"); sync_now "$RESP"; scan_scripts
  APPLIED_REV=$LAST_REV
  # tell the website right away that this change is in place (its progress bar waits for this)
  api POST /api/device/heartbeat "$(jq -nc --argjson s "$(probe_status)" '{status:$s}')" >/dev/null 2>&1 || true; }

# ---------- diagnostic report (website: Control Panel > Log) ----------
# Everything needed to see why a phone misbehaves, in one text: versions, memory, monitor lock, clones, config,
# the last agent and monitor log lines and Android's own kill/crash events. Secrets are hidden before it leaves.
# MEMORY BOOST (Memory Mode Extreme): more clones fit in RAM.
#  zram  - swap kept in compressed RAM, so pages a clone is not using shrink to about a third instead of Android
#          killing a clone. Turned on once per boot (Android drops it on reboot); never touches a swap already set up.
#  swap  - swappiness 100 while Extreme is on (the phone's own value comes back when it is off), so idle game memory
#          moves to swap and RAM stays free. (Asking Android to trim Roblox was tried: Roblox frees nothing.)
# Every 5 min the clones' RAM, free RAM and swap used go to .memlog, shown in the diag.
MEMLOG="$BASE/.memlog"
memlog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M')" "$*" >> "$MEMLOG"; tail -n 40 "$MEMLOG" > "$MEMLOG.t" 2>/dev/null && mv "$MEMLOG.t" "$MEMLOG"; }
zram_on(){ root '
  grep -q "zram" /proc/swaps && { echo "zram already on"; exit 0; }
  [ "$(awk "NR>1" /proc/swaps | wc -l)" -gt 0 ] && { echo "other swap already active, left alone"; exit 0; }
  [ -e /sys/block/zram0 ] || { [ -e /sys/class/zram-control/hot_add ] && cat /sys/class/zram-control/hot_add >/dev/null 2>&1; }
  [ -e /sys/block/zram0 ] || modprobe zram >/dev/null 2>&1
  [ -e /sys/block/zram0 ] || { echo "no zram in this kernel"; exit 1; }
  d=/dev/block/zram0; [ -e $d ] || d=/dev/zram0; [ -e $d ] || { echo "no zram device node"; exit 1; }
  grep -q "zram0" /proc/mounts && { echo "zram0 is used for something else, left alone"; exit 1; }
  mb=$(awk "/^MemTotal:/{print int(\$2/2048)}" /proc/meminfo)
  if [ "$(cat /sys/block/zram0/disksize 2>/dev/null)" = 0 ]; then
    grep -q lz4 /sys/block/zram0/comp_algorithm 2>/dev/null && echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null
    echo "${mb}M" > /sys/block/zram0/disksize 2>/dev/null || { echo "zram size refused"; exit 1; }
  fi
  mkswap $d >/dev/null 2>&1 || { echo "mkswap failed"; exit 1; }
  swapon $d >/dev/null 2>&1 || swapon -p 100 $d >/dev/null 2>&1 || { echo "swapon failed"; exit 1; }
  echo 100 > /proc/sys/vm/swappiness 2>/dev/null
  echo "zram on: $(awk "/zram/{print int(\$3/1024)}" /proc/swaps)MB"' 2>&1 | tail -n 1; }
mem_sample(){ local list='' p out
  for p in "${APPS[@]}"; do allowed "$p" || continue; [ -f "$OFFD/$p" ] && continue; list+="$p "; done; [ -n "$list" ] || return 0
  out=$(root "t=''; for p in $list; do i=\$(pidof \$p 2>/dev/null | cut -d' ' -f1); [ -n \"\$i\" ] || continue
      t=\"\$t \${p##*.} \$(awk '/^VmRSS:/{print int(\$2/1024)}' /proc/\$i/status 2>/dev/null)MB\"; done
    echo \"ram:\$t | free \$(awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo)MB swap used \$(awk '/^SwapTotal:/{a=\$2} /^SwapFree:/{b=\$2} END{print int((a-b)/1024)}' /proc/meminfo)MB swappiness \$(cat /proc/sys/vm/swappiness)\"" 2>/dev/null)
  [ -n "$out" ] && memlog "$out"; }
SWP_ORIG="$BASE/.swappiness.orig"
mem_boost(){ local t; t=$(date +%s)
  if [ "$(cfg_num LITE 1)" != 1 ] || [ "$(cfg_num LITE3D 0)" != 1 ]; then   # not Extreme: put swappiness back once
    [ -f "$SWP_ORIG" ] && { root "echo $(cat "$SWP_ORIG") > /proc/sys/vm/swappiness" >/dev/null 2>&1; memlog "left Extreme: swappiness back to $(cat "$SWP_ORIG")"; rm -f "$SWP_ORIG"; ZRAM_BOOT=''; }
    return 0; fi
  if [ "${ZRAM_BOOT:-}" != "$(sed -n 's/^btime //p' /proc/stat)" ] && [ "$t" -ge "${ZRAM_NEXT:-0}" ]; then
    local r; r=$(zram_on); ZRAM_NEXT=$((t+600))
    case "$r" in "zram on"*|"zram already on"|"other swap"*)
      ZRAM_BOOT=$(sed -n 's/^btime //p' /proc/stat)
      # idle game memory goes to swap more willingly, so more RAM stays free for clones
      local sw; sw=$(cat /proc/sys/vm/swappiness 2>/dev/null)
      if [[ "$sw" =~ ^[0-9]+$ ]] && [ "$sw" -lt 100 ]; then [ -f "$SWP_ORIG" ] || echo "$sw" > "$SWP_ORIG"; root "echo 100 > /proc/sys/vm/swappiness" >/dev/null 2>&1; r="$r; swappiness $sw->$(cat /proc/sys/vm/swappiness 2>/dev/null)"; fi;;
    esac; memlog "$r"
  fi
  [ "$t" -ge "${TRIM_NEXT:-0}" ] && { TRIM_NEXT=$((t+300)); ( mem_sample ) </dev/null >/dev/null 2>&1 & }
  return 0; }
diag_mask(){ sed -E -e 's/(Bearer |TOKEN=|[Tt]oken[":= ]+)[A-Za-z0-9._-]{8,}/\1<hidden>/g' -e 's/(code=|linkCode=)[A-Za-z0-9_-]+/\1<hidden>/g' -e 's/([A-Za-z0-9_-]{6})[A-Za-z0-9_-]{26,}/\1…/g'; }
diag_report(){ local L="${C616_CFG%/*}" p f seen_w=""
  root(){ timeout 25 su -c "$1"; }   # inside the report only: a busy phone can not hold it up
  echo "===== DENG diagnostic report ====="
  echo "phone time : $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "phone up   : $(awk '{printf "%dh %dm", $1/3600, ($1%3600)/60}' /proc/uptime 2>/dev/null)"
  echo "agent      : ${AGENT_LABEL:-?} ($AGENT_VERSION), pid $$, worker ${WORKER:-?}"
  echo "termux tool: $(tool_label) ($(tool_ver)), $([ -f "$TOOL" ] && echo "file present" || echo "FILE MISSING") $TOOL"
  echo "server     : $SERVER, last heartbeat HTTP ${HTTP:-?}, no key: ${NOKEY:-0}, last round $(( $(date +%s) - $(cat "$BASE/.loop_at" 2>/dev/null || date +%s) ))s ago"
  echo; echo "===== PHONE ====="
  for p in ro.product.manufacturer ro.product.model ro.build.version.release ro.build.version.sdk ro.product.cpu.abi; do echo "$p = $(getprop "$p" 2>/dev/null)"; done
  echo "termux     : ${TERMUX_VERSION:-?}, user $(id -un 2>/dev/null) ($(id -u 2>/dev/null)), root: $(root 'id -u' 2>/dev/null | head -1)"
  grep -E '^(MemTotal|MemFree|MemAvailable|Cached|SwapTotal|SwapFree):' /proc/meminfo 2>/dev/null
  echo "swap       : $(tail -n +2 /proc/swaps 2>/dev/null | tr -s ' \t' ' ' | tr '\n' ';')swappiness $(cat /proc/sys/vm/swappiness 2>/dev/null)"
  echo "memory boost (last):"; tail -n 8 "$MEMLOG" 2>/dev/null | sed 's/^/  /'
  echo "load       : $(cat /proc/loadavg 2>/dev/null)"
  df -h /data 2>/dev/null | tail -n 1
  echo; echo "===== MONITOR ====="
  echo "running    : $(mon_on)   heal misses: ${MON_DEAD:-0}"
  echo "hwid pin   : $(timeout 25 su -c 'cat /data/local/.deng_hwid_pin 2>/dev/null' 2>/dev/null | cut -c1-10)"
  echo "mon_boot   : $(cat "$L/mon_boot" 2>/dev/null || echo '-')   now: $(sed -n 's/^btime //p' /proc/stat 2>/dev/null)"
  echo "mon_want   : $([ -f "$L/mon_want" ] && echo set || echo 'not set')   one-time check done: $([ -f "$L/.mon_want_v1" ] && echo yes || echo no)"
  echo "lock dir   : $(ls -la "$L/monitor.lock" 2>&1 | tr '\n' ' ')"
  for f in pid ver; do echo "lock $f   : $(cat "$L/monitor.lock/$f" 2>/dev/null || echo -)"; done
  p=$(cat "$L/monitor.lock/pid" 2>/dev/null)
  [ -n "$p" ] && echo "pid $p     : alive=$(kill -0 "$p" 2>/dev/null && echo yes || echo no) cmd=$({ tr '\0' ' ' < "/proc/$p/cmdline"; } 2>/dev/null)"
  for f in off rj busy opened; do echo "$f/ marks : $(ls "$L/$f" 2>/dev/null | tr '\n' ' ')"; done
  echo; echo "===== STAYING ALIVE ====="
  echo "process limit: $(root 'device_config get activity_manager max_phantom_processes' 2>/dev/null)   monitor flag: $(root 'settings get global settings_enable_monitor_phantom_procs' 2>/dev/null)"
  echo "agent group  : $(tr '\n' ' ' < /proc/$$/cgroup 2>/dev/null | cut -c1-300)"
  local gp; gp=$(cat "$BASE/.guard.pid" 2>/dev/null); echo "guard        : pid ${gp:-none} $(root "tr '\\0' ' ' < /proc/${gp:-0}/cmdline" 2>/dev/null | cut -c1-80)"
  root "logcat -d -b main,system,events 2>/dev/null | grep -iE 'phantom|(Killing|am_kill|died).*com.termux' | tail -12" 2>/dev/null | cut -c1-220
  echo; echo "===== CLONES ====="
  for p in "${APPS[@]}"; do echo "$p  pid=$(root "pidof '$p'" 2>/dev/null | head -1)  off=$([ -f "$OFFD/$p" ] && echo yes || echo no)  link=$(pkg_target "$p" | cut -c1-60)"; done
  echo "status: $(probe_status 2>/dev/null | jq -c 'del(.sys)' 2>/dev/null | cut -c1-4000)"
  echo; echo "===== EXECUTOR MAP ====="
  # Which executors DENG knows: Delta (per clone, files/gloop/external) and Arceus X (shared /sdcard/Arceus X).
  # This maps what is ACTUALLY on the phone so we can recognise other executors and add support for them.
  declare -A EXE=(); exec_map >/dev/null 2>&1 || true
  echo "shared Delta: $SD_DIR  real=$SD_ON  autoexec=$SD_AUTO"
  echo "Arceus-type folders ($ARX_NAME, $ARX_N):"; paste -d' ' <(arx_dirs) <(arx_autos) | sed 's/^/  /'
  for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = arceus ] && echo "  $p user=$(user_of "$p") folder=$(arx_auto_of "$p")"; done
  echo "other /sdcard folders with an autoexec inside (executor candidates):"
  root "for d in /storage/emulated/0/*/; do find \"\$d\" -maxdepth 2 -type d -iname 'autoexec*' 2>/dev/null | head -3; done" 2>/dev/null | head -20 | sed 's/^/  /'
  root "ls -la '$SD_DIR' '$SD_DIR/Workspace' '$SD_DIR/workspace' '$SD_AUTO' 2>/dev/null | head -60" 2>/dev/null
  echo "shared folders on /sdcard (known executors):"
  local ex p; for ex in 'Arceus X' 'ArceusX' 'Delta' 'Fluxus' 'Hydrogen' 'Codex' 'Cryptic' 'Evon' 'Krnl' 'Trigon' 'Vega' 'Solara' 'Wave' 'Swift' 'Nihon' 'Electron' 'Potassium' 'Delta X'; do
    root "test -d '/storage/emulated/0/$ex'" >/dev/null 2>&1 && echo "  [yes] /sdcard/$ex"
  done
  echo "other /sdcard folders that look like an executor (have Autoexec/Workspace):"
  root "find /storage/emulated/0 -maxdepth 3 -type d \( -iname 'autoexec*' -o -iname 'workspace' -o -iname 'scripts' \) 2>/dev/null | sed 's#/[^/]*\$##' | sort -u | head -20" 2>/dev/null
  for p in "${APPS[@]}"; do
    echo "--- $p ---"
    echo "  exec detected by DENG: ${EXE[$p]:-none}"
    echo "  external (/sdcard/Android/data/$p/files), dirs depth<=3:"
    root "find '/storage/emulated/0/Android/data/$p/files' -maxdepth 3 -type d 2>/dev/null | sed 's#/storage/emulated/0/Android/data/$p/##' | head -40" 2>/dev/null
    echo "  internal (/data/data/$p/files), dirs depth<=3:"
    root "find '/data/data/$p/files' -maxdepth 3 -type d 2>/dev/null | sed 's#/data/data/$p/##' | head -40" 2>/dev/null
    echo "  autoexec .lua found:"
    root "find '/storage/emulated/0/Android/data/$p' '/data/data/$p' -maxdepth 5 -type f -iname '*.lua' -ipath '*autoexec*' 2>/dev/null | head -20" 2>/dev/null
  done
  echo; echo "===== WINDOWS / GRID ====="
  echo "grid on    : $(cfg_num GRID_ON 0)   columns: $(cfg_num COLS 0)   orient: $(cfg_num ORIENT 0)   min window dp: $(cfg_num MINDP 0)"
  echo "screen     : $(root 'wm size' 2>/dev/null | tr '\n' ' ')/ $(root 'wm density' 2>/dev/null | tr '\n' ' ')"
  echo "freeform   : support=$(root 'settings get global enable_freeform_support' 2>/dev/null)  force_resizable=$(root 'settings get global force_resizable_activities' 2>/dev/null)  feature=$(root 'pm list features' 2>/dev/null | grep -c freeform_window_management)"
  local acts; acts=$(root 'dumpsys activity activities' 2>/dev/null | grep -E 'Task\{|mode=|windowingMode=|bounds=|mBounds=' | head -n 900)
  for p in $(root 'pm list packages' 2>/dev/null | sed -n 's/^package://p' | grep -E '^com\.(moons|luarm)\.' | sort -u); do
    case " $seen_w " in *" $p "*) continue;; esac; seen_w="$seen_w $p"
    f="/data/data/$p/shared_prefs/${p}_preferences.xml"
    echo "--- $p : $(root "[ -f '$f' ] && echo 'window prefs file' || echo 'NO window prefs file'" 2>/dev/null) ---"
    root "grep -oE '<[a-z]+ name=\"(left|top|right|bottom|[A-Za-z_]*([Ff]loat|[Ww]indow|[Ss]ize|[Ww]idth|[Hh]eight)[A-Za-z_]*)\"[^>]*>' '$f'" 2>/dev/null | head -n 12 | sed 's/^/  /'
    printf '%s\n' "$acts" | awk -v p="$p" '/Task\{/{on=index($0,p)>0} on' | grep -oE '(mode=[a-z]+|windowingMode=[0-9a-z]+|bounds=\[[^]]*\]\[[^]]*\]|mBounds=Rect\([^)]*\))' | awk '!s[$0]++' | head -n 6 | tr '\n' ' ' | sed 's/^/  task: /'; echo
  done
  echo "windows, as opened (clone, task mode, place on the screen, drawn or not):"; tail -n 40 "$L/ff.log" 2>/dev/null | sed 's/^/  /'
  echo "grid lines in the Termux log:"; grep -hE 'Grid|grid|Skip: |XML|floating' "$L"/*.log 2>/dev/null | tail -n 15 | sed 's/^/  /'
  # v1.8.3: why a clone window does not come to the front or get the keyboard (read-only)
  local wre; wre=$(printf '%s|' "${APPS[@]}"); wre=${wre%|}; wre=${wre//./\\.}
  echo "focus      : $(root "dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -n 4" 2>/dev/null | tr -s ' ' | tr '\n' ' ' | cut -c1-400)"
  for p in "${APPS[@]}"; do echo "overlay    : ${p##*.} display over other apps = $(root "appops get '$p' SYSTEM_ALERT_WINDOW 2>/dev/null" 2>/dev/null | tr '\n' ' ' | cut -c1-80)"; done
  if [ -n "$wre" ]; then
    echo "clone windows (type, flags, shown):"
    root "dumpsys window windows 2>/dev/null" 2>/dev/null | awk -v re="$wre" '/^ *Window #/{on=($0 ~ re); if(on) print "  " $0; next} on && /mAttrs=|mViewVisibility=|isReadyForDisplay|mHasSurface=/{print "    " $0}' | tr -s ' ' | cut -c1-330 | head -n 60
    echo "clone activities (state):"
    root "dumpsys activity activities 2>/dev/null" 2>/dev/null | grep -E "(Hist #[0-9]+: ActivityRecord.*($wre))|state=[A-Z]+ stopped=|mResumedActivity|ResumedActivity" | tr -s ' ' | cut -c1-220 | head -n 30
  fi
  echo "keyboard   : $(root "dumpsys input_method 2>/dev/null | grep -E 'mCurMethodId|mCurClient|mCurFocusedWindow=|mInputShown|mShowRequested|mServedView' | head -n 8" 2>/dev/null | tr -s ' ' | tr '\n' ' ' | cut -c1-600)"
  echo "Android said (window refused, task not moved, keyboard ignored; newest last):"
  root "logcat -d -t 4000 2>/dev/null" 2>/dev/null | grep -E 'Background activity start|moveTaskToFront|Abort background|permission denied for window type|BadTokenException|Ignoring showSoftInput|Ignoring hideSoftInput|not served' | tail -n 20 | cut -c1-260 | sed 's/^/  /'
  echo; echo "===== INVENTORY ====="
  # the inventory reader in the clones: is it installed, what did it last say, which files did it write
  local d; while IFS= read -r d; do [ -n "$d" ] || continue
    root "for x in '$d/Autoexecute' '$d/autoexec' '$d/AutoExec' '$d/Workspace' '$d/workspace'; do [ -d \"\$x\" ] && ls -la --time-style=+%m-%d_%H:%M \"\$x\" 2>/dev/null | grep -i 'deng\\|code616' | sed \"s#^#\$x: #\"; done; for f in '$d'/[Ww]orkspace/deng_inv_status_*.txt; do [ -f \"\$f\" ] && echo \"status \${f##*/}: \$(head -c 1000 \"\$f\")\"; done" 2>/dev/null | head -60
  done < <(printf '%s\n' "$SD_DIR"; [ "$ARX_N" -gt 0 ] && arx_dirs || printf '%s\n' "$ARX_DIR")
  for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = delta ] || continue
    root "w=/storage/emulated/0/Android/data/$p/files/gloop/external; ls -la --time-style=+%m-%d_%H:%M \$w/Autoexecute \$w/Workspace 2>/dev/null | grep -i 'deng\\|code616' | sed 's#^#$p: #'; for f in \$w/Workspace/deng_inv_status_*.txt; do [ -f \"\$f\" ] && echo \"status: \$(head -c 1000 \"\$f\")\"; done" 2>/dev/null | head -20
  done
  # read-only files written by the in-game reader in Fish It: the game's remote names, its own trade code (when the
  # executor can show it) and what the server sent on its trade remotes. Features use the real ones instead of guessing.
  local rf ws pre lim
  for pre in area:20000 remotes:60000 trade_events:30000 trade_calls:60000 tradesrc:150000; do lim=${pre#*:}; pre=${pre%%:*}; rf=""
    echo; echo "===== GAME ${pre^^} (read-only; newest one) ====="
    while IFS= read -r ws; do [ -n "$ws" ] || continue
      ws=${ws// /\\ }   # v1.8.6: "Arceus X" has a space; unescaped, nothing was ever found there (owner's reports, Dec 29)
      f=$(root "ls -t $ws/deng_${pre}_*.txt 2>/dev/null | head -n 1" 2>/dev/null)
      [ -n "$f" ] && { [ -z "$rf" ] || root "[ '$f' -nt '$rf' ]" >/dev/null 2>&1; } && rf="$f"
    done < <( { printf '%s\n' "$SD_DIR"; [ "$ARX_N" -gt 0 ] && arx_dirs || printf '%s\n' "$ARX_DIR"; } | sed 's#$#/[Ww]orkspace#'
              for p in "${APPS[@]}"; do [ "${EXE[$p]:-}" = delta ] && echo "/storage/emulated/0/Android/data/$p/files/gloop/external/Workspace"; done )
    if [ -n "$rf" ]; then echo "file: ${rf##*/}"; root "head -c $lim '$rf'" 2>/dev/null; echo; else echo "none yet (written in Fish It, a minute after joining)"; fi
  done
  echo; echo "===== LOGIN STORAGE (read-only; names and sizes only, never values) ====="
  # where each clone keeps its Roblox sign-in, so the Cookie bank can sign clones in later. Nothing is changed or printed from inside.
  for p in "${APPS[@]}"; do
    echo "--- $p ---"
    root "b=/data/data/$p; for f in \$b/app_webview/Default/Cookies \$b/app_webview/Cookies \$b/app_chrome/Default/Cookies \$b/files/appData/LocalStorage/RobloxCookies.dat \$b/files/appData/LocalStorage/appStorage.json \$b/shared_prefs/prefs.xml; do [ -e \"\$f\" ] && echo \"  have \$(stat -c '%s bytes %y' \"\$f\" 2>/dev/null | cut -c1-40)  \$f\"; done
      echo '  files that mention the sign-in cookie (name only):'
      timeout 20 grep -rl --exclude-dir=cache --exclude-dir=code_cache --exclude-dir=ota_rbxm_decompressed_cache --exclude-dir=rbx-storage -e ROBLOSECURITY \$b 2>/dev/null | head -12 | sed 's#^#    #'
      ls -la \$b/files/appData/LocalStorage 2>/dev/null | head -12 | sed 's#^#  ls: #'" 2>/dev/null
  done
  echo; echo "===== COOKIE DB FORMAT (read-only; schema + masked sizes, never the value) ====="
  # the exact shape of each clone's sign-in store, so the Cookie bank can write a sign-in correctly later
  local SQ; SQ=$(command -v sqlite3 2>/dev/null)
  [ -z "$SQ" ] && { pkg install -y sqlite >/dev/null 2>&1; SQ=$(command -v sqlite3 2>/dev/null); }   # Termux sqlite3; run on a root-made copy (native env, no lib issues)
  echo "sqlite3: ${SQ:-MISSING}"
  for p in "${APPS[@]}"; do
    for f in "/data/data/$p/app_webview/Default/Cookies" "/data/data/$p/app_webview/Cookies"; do
      root "[ -e '$f' ]" 2>/dev/null || continue
      echo "--- $p : $f ($(root "stat -c %s '$f' 2>/dev/null") bytes) ---"
      if [ -n "$SQ" ]; then
        root "cp '$f' /data/local/tmp/.ckp 2>/dev/null; cp '$f-wal' /data/local/tmp/.ckp-wal 2>/dev/null; cp '$f-journal' /data/local/tmp/.ckp-journal 2>/dev/null; chmod 666 /data/local/tmp/.ckp* 2>/dev/null" 2>/dev/null
        echo "  schema:"; "$SQ" /data/local/tmp/.ckp ".schema cookies" 2>&1 | sed 's/^/    /'
        echo "  roblox rows [host|name|val_len|enc_len|enc_prefix]:"
        "$SQ" /data/local/tmp/.ckp "select host_key||char(124)||name||char(124)||length(value)||char(124)||length(encrypted_value)||char(124)||quote(substr(encrypted_value,1,4)) from cookies;" 2>&1 | grep -i roblox | head -20 | sed 's/^/    /'
        root "rm -f /data/local/tmp/.ckp /data/local/tmp/.ckp-wal /data/local/tmp/.ckp-journal" 2>/dev/null
      else
        echo "  sqlite3 MISSING; roblox host strings:"; root "strings '$f' 2>/dev/null" 2>/dev/null | grep -i roblox | sort -u | head -10 | sed 's/^/    /'
      fi
    done
  done
  echo; echo "===== NATIVE SESSION (appStorage.json keys + value sizes only; compare a signed-in clone vs an empty one) ====="
  for p in "${APPS[@]}"; do
    local f="/data/data/$p/files/appData/LocalStorage/appStorage.json"
    root "[ -e '$f' ]" 2>/dev/null || continue
    echo "--- $p ($(root "stat -c %s '$f' 2>/dev/null") bytes) ---"
    root "cat '$f' 2>/dev/null" | jq -r 'to_entries[] | "  \(.key) = \(.value|tostring|length) chars"' 2>/dev/null | sort -t= -k2 -rn | head -30
    echo "  prefs.xml entries:"; root "cat /data/data/$p/shared_prefs/prefs.xml 2>/dev/null" | grep -oE '<[a-z]+ name="[^"]+"' | sed -E 's/<([a-z]+) name="([^"]+)"/    \1 \2/' | head -25
  done
  echo; echo "===== WINDOW FIX ====="; for p in "${APPS[@]}"; do echo "${p##*.}: $(win_bad "$p" && echo 'needs the fix' || echo ok) $(cat "$WINS/no.$p" 2>/dev/null | cut -d' ' -f1 | sed 's/$/ failed tries/')"; done
  echo "waiting to see play: $(cat "$WINS/pending" 2>/dev/null || echo none), proven on this phone: $([ -f "$WINS/proven" ] && echo yes || echo no), given up on this phone: $([ -f "$WINS/failed" ] && echo yes || echo no), injector rev: $(cat "$WINS/rev" 2>/dev/null || echo none)/$(inj_rev), floating kept as cloned: $(win_keep && echo yes || echo no)"
  grep -E 'window|float-fix|injected clone|install failed|does not open|before the fix' "$BASE/agent.log" 2>/dev/null | tail -n 25 | cut -c1-200
  echo; echo "===== CLONES THAT DO NOT FINISH OPENING (read-only; long values cut) ====="
  local cut_v='s/_\|WARNING[^ "<]*/<cookie>/g; s/[A-Za-z0-9_+\/=-]{60,}/<long>/g'
  # the same crash repeats every few seconds: the first two of each app in full, then only how many there were
  local crash1='BEGIN { show = 1 } /FATAL EXCEPTION/ { hold = $0; have = 1; next } /Process: / { k = $0; sub(/.*Process: /, "", k); sub(/,.*/, "", k); n[k]++; show = (n[k] <= 2); if (have && show) print hold; have = 0; if (show) print; next } { if (have) { if (show) print hold; have = 0 } if (show) print } END { for (k in n) print "   " k ": " n[k] " crashes in this list" }'
  echo "-- crash buffer"; root "logcat -b crash -d 2>/dev/null" 2>/dev/null | tail -n 1500 | awk "$crash1" | tail -n 160 | sed -E "$cut_v" | cut -c1-260
  echo "-- crashes and hangs Android kept"
  root "for t in data_app_crash data_app_native_crash data_app_anr; do echo \"[\$t]\"; timeout 15 dumpsys dropbox --print \$t 2>/dev/null | tail -n 60; done; ls -lt /data/tombstones 2>/dev/null | head -8" 2>/dev/null | sed -E "$cut_v" | cut -c1-260
  for p in "${APPS[@]}"; do echo "--- ${p##*.}: $(door_injected "$p" && echo 'rebuilt by DENG' || echo original), its account is remembered: $([ -s "$BASE/.acct/$p" ] && echo yes || echo no)"
    root "d=/data/data/$p; dumpsys package '$p' 2>/dev/null | grep -E 'versionName|versionCode|primaryCpuAbi|firstInstallTime|lastUpdateTime' | head -6
      find \$d/files -maxdepth 3 2>/dev/null | grep -v splitcompat | sed \"s#^\$d/#  #\" | head -40
      i=\$(pidof '$p' | cut -d' ' -f1); [ -n \"\$i\" ] && { grep -E '^(State|Threads|VmRSS)' /proc/\$i/status | sed 's/^/  /'; logcat -d --pid=\$i -t 120 2>/dev/null; }" 2>/dev/null | sed -E "$cut_v" | cut -c1-240; done
  echo; echo "===== DELTA KEY WATCHER (state + last 40 events) ====="
  if [ -f "$BASE/.kw" ]; then sed 's/^/  /' "$BASE/.kw" 2>/dev/null; else echo "  (no state yet)"; fi
  [ -f "$BASE/.kw.look" ] && echo "  last look: $(cut -c1-220 "$BASE/.kw.look" 2>/dev/null)"
  echo "  held: $(ls "${C616_CFG%/*}/hold" 2>/dev/null | tr '\n' ' ')  parked: $(ls "$BASE/.dgkpause" 2>/dev/null | tr '\n' ' ')"
  [ -f "$BASE/.kwlog" ] && tail -40 "$BASE/.kwlog" 2>/dev/null
  echo; echo "===== DELTA GET-KEY (last run) ====="
  if [ -f "$BASE/.deltalast" ]; then cat "$BASE/.deltalast" 2>/dev/null; else echo "  (no Get-key run yet)"; fi
  echo; echo "===== DELTA GET-KEY OCR PROBE (what OCR reads off the foreground right now) ====="
  { local _p _me _t _shot="$BASE/.dgk.probe.png" _tsv _sz _xy; _p=$(fg_clone); _me=$(id -u); _t=$(command -v tesseract 2>/dev/null)
    echo "  foreground clone : ${_p:-<none / not a com.moons clone on top>}"
    if [ -z "$_t" ] || ! "$_t" --version >/dev/null 2>&1; then echo "  OCR              : tesseract NOT usable (run Quick Sign-in once to heal it)"; else
      rm -f "$_shot" 2>/dev/null; root "screencap -p > '$_shot' 2>/dev/null; chown $_me:$_me '$_shot' 2>/dev/null; chmod 600 '$_shot' 2>/dev/null" 2>/dev/null
      _sz=$(wc -c < "$_shot" 2>/dev/null); _tsv=$("$_t" "$_shot" stdout --psm 11 tsv 2>/dev/null); _xy=$(ocr_tap_getkey "$_tsv")
      echo "  screencap bytes  : ${_sz:-0}"
      echo "  Get key found    : $([ -n "$_xy" ] && echo "YES @ ${_xy// /,}" || echo 'no')"
      echo "  OCR words        : $(printf '%s' "$_tsv" | awk -F'\t' 'NF>=12&&$12!=""{print $12}' | tr '\n' ' ' | cut -c1-500)"
      rm -f "$_shot" 2>/dev/null
    fi
  } 2>/dev/null
  echo; echo "===== CAPTCHA (clone log lines that matched) ====="
  if [ -s "$BASE/.captcha_ev" ]; then tail -n 40 "$BASE/.captcha_ev" 2>/dev/null; else echo "  (no captcha seen)"; fi
  echo; echo "===== AGE / FACE VERIFICATION — facelock (clone log lines that matched) ====="
  if [ -s "$FACE_EV" ]; then tail -n 40 "$FACE_EV" 2>/dev/null; else echo "  (no facelock seen)"; fi
  echo; echo "===== ACCOUNT ANSWER (asked now, only for clones that are not in the game) ====="
  { local _p _s; for _p in "${APPS[@]}"; do
      case "$(hstate "$_p")" in ingame|idle) echo "  ${_p##*.}: in the game, not asked"; continue;; esac
      acct_ask "$_p"; printf '  %s: %s\n    %s\n' "${_p##*.}" "${ACCT:-no answer}" "$(sed -E 's/[A-Za-z0-9_+\/=]{60,}/<long>/g' <<<"$ACCT_RAW")"; done; } 2>/dev/null
  echo; echo "===== STUCK/ACTIVE CLONE LOG TAILS (tokens blanked; to confirm the real verification wording) ====="
  { local _p _f _n=0
    for _p in "${APPS[@]}"; do
      [ $_n -ge 8 ] && break
      _f=$(root "ls -t /data/data/$_p/files/appData/logs/*.log /data/data/$_p/files/appData/logs/*.txt 2>/dev/null | head -1" 2>/dev/null)
      [ -n "$_f" ] || continue
      [ "$(root "stat -c %Y '$_f' 2>/dev/null || echo 0" 2>/dev/null)" -ge $(( $(date +%s) - 1200 )) ] || continue   # touched in the last 20 min
      _n=$((_n+1)); echo "  --- ${_p##*.} ---"
      # the last lines without the game's repeated warnings, then every connection line of the session: these show a kick
      root "tail -c 3000000 '$_f' 2>/dev/null | grep -av 'CreatorWarning' | tail -n 30; echo '-- connection'; grep -aiE 'disconnect|kick|connection (lost|accepted)|joining game|replicator|NetworkClient|reason' '$_f' 2>/dev/null | grep -av 'CreatorWarning' | tail -n 25" 2>/dev/null | tr -d '\r' | sed -E 's/\.ROBLOSECURITY[^ ;]*/.ROBLOSECURITY=<hidden>/g; s/[A-Za-z0-9_+\/=.-]{40,}/<long>/g' | cut -c1-200 | sed 's/^/    /'
    done
    [ $_n -eq 0 ] && echo "  (no recent client logs)"
  } 2>/dev/null
  echo; echo "===== AUTO PRIVATE SERVER (recent) ====="
  if [ -f "$BASE/.pslast" ]; then tail -n 20 "$BASE/.pslast" 2>/dev/null; else echo "  (auto private server not used yet)"; fi
  echo; echo "===== LAST DELTA KEY PUSH (trace) ====="; cat "$BASE/.keytrace" 2>/dev/null || echo "  (no push since v4.44)"
  echo; echo "===== DELTA KEY FILES (per clone: mtime · size · key tail · path) ====="
  { exec_map 2>/dev/null; local _p _f _m _s _t _n
    for _p in "${APPS[@]}"; do
      echo "--- ${_p##*.} (exec=${EXE[$_p]:-?}) ---"; _n=0
      while IFS= read -r _f; do [ -n "$_f" ] || continue; _n=$((_n+1))
        _m=$(root "stat -c '%y' '$_f' 2>/dev/null" | cut -c1-19)
        _s=$(root "stat -c '%s' '$_f' 2>/dev/null")
        _t=$(root "head -c 2048 '$_f' 2>/dev/null" | tr -d '\r\n\t\000' | tail -c 4)
        printf '  %s · %sb · …%s · %s\n' "${_m:-?}" "${_s:-?}" "${_t:-none}" "$_f"
      done < <(root "find /storage/emulated/0/Android/data/$_p/files /data/data/$_p/files /data/data/$_p/shared_prefs -maxdepth 6 -type f \\( -iname license -o -iname '.license' -o -iname 'license.*' -o -iname '*license*.xml' \\) 2>/dev/null | head -20")
      [ "$_n" = 0 ] && echo "  (no license file found)"
    done; } 2>/dev/null
  echo; echo "===== ROBLOX APPS ON THIS PHONE (read-only: every Android user, every running copy) ====="
  { local _us _u _l
    echo "  android users:"; root 'pm list users' 2>/dev/null | tr -d '\r' | sed -n 's/^[[:space:]]*UserInfo{\(.*\)}.*/    \1/p' | head -n 20
    echo "  current user : $(root 'am get-current-user' 2>/dev/null | tr -d '\r')"
    echo "  DENG uses    : ${APPS[*]:-none}   (automatic=$([ ${#PICKED[@]} -gt 0 ] && echo no || echo yes))"
    _us=$(root 'pm list users' 2>/dev/null | tr -d '\r' | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p' | head -n 20); [ -n "$_us" ] || _us=0
    for _u in $_us; do
      echo "  -- user $_u: apps with Roblox's own launch screen (package / launch class) --"
      root "cmd package query-activities --user $_u --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER 2>/dev/null" | tr -d '\r' |
        sed -n 's#^[[:space:]]*\([A-Za-z][A-Za-z0-9_.]*\)/\([A-Za-z0-9_.$]*\).*#\1 \2#p' |
        awk '{c=$2; if (substr(c,1,1)==".") c=$1 c; if (c ~ /^com\.roblox\./ || $1 ~ /roblox|moons|luarm|delta|arceus|codex|fluxus|hydrogen/) print "    " $1 "  " c}' | head -n 40
      echo "  -- user $_u: apps that open roblox:// links --"
      root "cmd package query-activities --user $_u --brief -a android.intent.action.VIEW -d 'roblox://navigation' 2>/dev/null" | tr -d '\r' | sed -n 's#^[[:space:]]*\([A-Za-z][A-Za-z0-9_.]*\)/.*#    \1#p' | sort -u | head -n 40
    done
    echo "  -- running processes over 300 MB, or with a Roblox-like name (user pid rss_kb name) --"
    root "ps -A -o USER=,PID=,RSS=,NAME=" 2>/dev/null | awk '$3 > 300000 || tolower($4) ~ /roblox|moons|luarm|delta|arceus|parallel|clone|dual|virtual|multi/' | sort -k3 -nr | head -n 40 | sed 's/^/    /'
    echo "  -- on screen now (package/activity of the visible windows) --"
    root 'dumpsys activity activities 2>/dev/null' | grep -E 'ResumedActivity|topResumedActivity|mResumedActivity' | grep -oE ' u[0-9]+ [A-Za-z][A-Za-z0-9_.]*/[A-Za-z0-9_.$]*' | sort -u | head -n 20 | sed 's/^/   /'
  } 2>/dev/null
  echo; echo "===== ROBLOX APP DEEP LINKS (schemes/intents — are there login/auth hooks?) ====="
  { local _p; _p=$(printf '%s\n' "${APPS[@]}" 2>/dev/null | head -1)
    [ -n "${_p:-}" ] && root "dumpsys package '$_p' 2>/dev/null" | grep -iE 'scheme:|host:|android.intent.action.VIEW|authtok|auth-ticket|authentication|login|crossdevice|android.intent.category.BROWSABLE' | grep -vi 'permission' | sed 's/^ */  /' | sort -u | head -n 40
    [ -n "${_p:-}" ] || echo "  (no clone to inspect)"; } 2>/dev/null
  echo; echo "===== PROCESSES ====="
  { ps -A -o pid,ppid,user,rss,etime,args 2>/dev/null || ps -ef 2>/dev/null || ps 2>/dev/null; } | grep -E 'PID|bash|deng|code616|curl' | grep -v ' grep ' | head -n 40
  echo "as root:"; root "ps -A -o PID,PPID,USER,RSS,ETIME,ARGS 2>/dev/null | grep -E 'code616|monitor-loop|com.moons' | grep -v grep" 2>/dev/null | head -n 30
  echo; echo "===== CONFIG ====="
  cat "$C616_CFG" 2>/dev/null
  echo "pkg_links:"; cat "$PKG_LINKS" 2>/dev/null
  local KEY='monitor|Monitor|restart|update|Update|key|Key|licen|error|Error|fail|gagal|Gagal|dijeda|offline|session|HTTP [45]|killed|stopped|Dihentikan|aktif|PID'
  echo; echo "===== AGENT LOG: key events, whole file ($(wc -l < "$BASE/agent.log" 2>/dev/null || echo 0) lines) ====="
  grep -E "$KEY" "$BASE/agent.log" 2>/dev/null | grep -v '→ get_logs' | tail -n 400
  echo; echo "===== MONITOR LOG: key events, whole file ($(wc -l < "$L/monitor.log" 2>/dev/null || echo 0) lines) ====="
  grep -E "$KEY" "$L/monitor.log" 2>/dev/null | tail -n 400
  echo; echo "===== AGENT LOG (last 1000 lines) ====="
  tail -n 1000 "$BASE/agent.log" 2>/dev/null
  echo; echo "===== MONITOR LOG (last 1000 lines) ====="
  tail -n 1000 "$L/monitor.log" 2>/dev/null
  echo; echo "===== ANDROID: who started the clones (logcat am_proc_start: user,pid,uid,process,started-by,what) ====="
  root "logcat -d -b events -t 8000 2>/dev/null" 2>/dev/null | grep 'am_proc_start' | grep -iE 'moons|roblox|luarm' | tail -n 40
  echo "background blocked (not selected): $(ls "$BASE/.bgoff" 2>/dev/null | tr '\n' ' ')"
  echo; echo "===== ANDROID: kills and crashes (logcat, newest last) ====="
  root "logcat -d -b events -t 5000 2>/dev/null" 2>/dev/null | grep -E 'am_kill|am_proc_died|am_crash|am_anr|am_low_memory' | grep -iE 'termux|moons|roblox' | tail -n 80
  root "logcat -d -b main,system -t 8000 2>/dev/null" 2>/dev/null | grep -iE 'lowmemorykiller|lmkd|kill.*(termux|moons)' | tail -n 40
  echo; echo "===== end ====="
}
# ---------- start / stop order ----------
# Start and Stop must never fight: a Stop cuts off a Start that is still opening clones, an older Start/Stop that is
# still waiting is skipped when a newer one came in (pressing Start 5 times = one Start), and the monitor is not
# brought back while a Start or Stop is busy (it would rejoin clones that are still opening: back and forth).
start_busy(){ local p=''; [ -f "$BASE/.start.pid" ] && read -r p < "$BASE/.start.pid" 2>/dev/null; [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null || return 1
  tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -qE 'deng-agent|code616'; }   # after a phone reboot the number can belong to another program
start_cut(){ start_busy || return 0; : > "$BASE/.start.cut"
  pkill -TERM -f -- 'code616.sh --start-quiet' 2>/dev/null; local p; p=$(cat "$BASE/.start.pid" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] && kill -TERM "$p" 2>/dev/null
  for _ in 1 2 3 4 5 6 7 8; do start_busy || break; sleep 1; done; true; }
# intent ids: "all" for the whole phone, one per package; a command older than the newest intent is skipped
intent_set(){ mkdir -p "$BASE/intent" && printf '%s' "$2" > "$BASE/intent/$1"; }
intent_get(){ cat "$BASE/intent/$1" 2>/dev/null || echo 0; }
cmd_group(){ case "$1" in start_all|stop_all|rejoin_all) echo all;; start_clone|stop_clone|rejoin_clone) jq -r '.pkg // empty' <<<"$2";; esac; }
superseded(){ local g="$3" id="$1"; [ -n "$g" ] || return 1
  [ "$(intent_get "$g")" -gt "$id" ] 2>/dev/null && return 0
  [ "$g" != all ] && [ "$(intent_get all)" -gt "$id" ] 2>/dev/null && return 0
  return 1; }

# ---------- command worker ----------
# Commands run here, one after another, so a long Start All never stops the heartbeat
# (the website would otherwise show the cloud phone as offline mid-command).
# A command is noted in cmdq/<id> ("<action> <times cut off>") when it is taken and dropped once it is answered, so one cut
# off by a restart (an update, a phone reboot) is not lost: it used to wait on the website forever, a Delta key never saved.
# An answer the website could not take (it was restarting) is kept in acks/ and sent again.
CMDQ="$BASE/cmdq"; ACKD="$BASE/acks"; REDO=' '
cmd_note(){ mkdir -p "$CMDQ"; [ -f "$CMDQ/$1" ] || printf '%s 0\n' "$2" > "$CMDQ/$1"; }
ack(){ local HTTP='' RESP='' j; j=$(jq -nc --argjson id "$1" --argjson ok "$2" --arg r "$3" '{id:$id,ok:$ok,result:$r}') || return 0
  mkdir -p "$ACKD"; printf '%s' "$j" > "$ACKD/$1"; rm -f "$CMDQ/$1"
  api POST /api/device/ack "$j"; case "$HTTP" in 200|400|404) rm -f "$ACKD/$1";; esac; return 0; }
ack_flush(){ local HTTP='' RESP='' f n=0; for f in "$ACKD"/*; do [ -f "$f" ] || continue
    [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || date +%s) )) -ge 70 ] || continue   # younger: its own try may still run
    api POST /api/device/ack "$(cat "$f")"; case "$HTTP" in 200|400|404) rm -f "$f";; *) return 0;; esac
    n=$((n+1)); [ $n -lt 5 ] || return 0; done; return 0; }
# at agent start: saves (key, settings, packages, scripts) are taken again when the website sends them again; a Start, Stop
# or Rejoin is for right then, so it is answered as cut off
cmd_recover(){ local f id act='' n=''; rm -f "$BASE/.wbusy"
  for f in "$CMDQ"/*; do [ -f "$f" ] || continue; id=${f##*/}; [[ "$id" =~ ^[0-9]+$ ]] || { rm -f "$f"; continue; }
    [ ! -f "$ACKD/$id" ] || { rm -f "$f"; continue; }
    act='' n=''; read -r act n 2>/dev/null < "$f"; [[ "$n" =~ ^[0-9]+$ ]] || n=0
    case "$act" in set_key|del_key|set_settings|set_packages|push_script|remove_script|set_target|cookie_capture)
        if [ "$n" -lt 2 ]; then printf '%s %s\n' "$act" "$((n+1))" > "$f"; REDO="$REDO$id "; say "$act (#$id) was cut off by a restart: it is done now"; continue; fi;; esac
    ack "$id" false 'cut off: the cloud phone restarted during this'; done; return 0; }
# a command is waiting or running: an update waits for it (75 min at most)
cmd_open(){ [ -n "$(find "$CMDQ" -type f -mmin -75 2>/dev/null | head -1)" ]; }
worker(){
  ROOT_MAX=0   # a member's command may hold a root command for long (an install, a copy): no limit here, also when the round restarts the worker
  local c id act pl res rc
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    load_conf; load_apps
    id=$(jq -r '.id' <<<"$c"); act=$(jq -r '.action' <<<"$c"); pl=$(jq -c '.payload' <<<"$c")
    if superseded "$id" "$act" "$(cmd_group "$act" "$pl")"; then
      say "→ $act (#$id) skipped: a newer Start/Stop came in"
      ack "$id" true 'replaced by a newer command'; continue; fi
    say "→ $act (#$id)"
    : > "$BASE/.cmd_at"; printf '%s %s %s\n' "$(date +%s)" "$id" "$act" > "$BASE/.wbusy"
    res=$(run_command "$act" "$pl"); rc=$?
    rm -f "$BASE/.wbusy"; : > "$BASE/.cmd_at"
    say "← $act (#$id) $([ $rc = 0 ] && echo ok || echo FAILED): $(printf '%s' "$res" | tr '\n' ' ' | cut -c1-200)"
    case "$act" in set_key|del_key|set_packages) : > "$BASE/.rescan";; esac   # main loop re-reads key status + users right away
    ack "$id" "$([ $rc = 0 ] && echo true || echo false)" "$res"
  done
}

# A command that has run for 30 minutes is stuck (a hung su, a frozen app): end it and start a fresh worker,
# so the commands after it are not held up for good.
tree_of(){ local c; for c in $(pgrep -P "$1" 2>/dev/null); do tree_of "$c"; done; echo "$1"; }   # a process and everything under it
worker_guard(){ local t='' wid='' wact='' lim=1800
  [ -f "$BASE/.wbusy" ] || return 0
  read -r t wid wact < "$BASE/.wbusy" 2>/dev/null; [[ "$t" =~ ^[0-9]+$ ]] || { rm -f "$BASE/.wbusy"; return 0; }
  # opening every clone takes as long as the member's launch delay asks for
  case "$wact" in start_all|rejoin_all) lim=$((1800 + ${#APPS[@]} * ($(clone_delay) + 120)));; esac
  [ $(( $(date +%s) - t )) -gt "$lim" ] || return 0
  say "→ $wact (#$wid) stuck for $((lim/60)) minutes; ending it"
  local all; all=$(tree_of "$WORKER"); kill -TERM $all 2>/dev/null; sleep 1; kill -KILL $all 2>/dev/null
  rm -f "$BASE/.wbusy"
  [[ "$wid" =~ ^[0-9]+$ ]] && ack "$wid" false "stopped: took longer than $((lim/60)) minutes"
  worker < "$BASE/cmd.fifo" & WORKER=$!
}

# ---------- self-update ----------
# Runs only when the website's Update button asks: fetch the latest agent; if it is a
# valid, newer script, replace this file and restart in place (same PID).
# The Termux tool (code616.sh) updates together with the agent. A running tool keeps going on
# the old copy; the new one is used the next time it starts.
TOOL="$HOME/code616.sh"; TOOL_URL="${SELF_URL%/*}/code616.sh"
tool_ver(){ sed -n 's/^CODE616_VERSION="\([A-Za-z0-9._-]*\)"$/\1/p' "$TOOL" 2>/dev/null | head -1; }
# A monitor that runs older code than the tool file on disk (the tool was just updated) is restarted on the new code,
# watching the same packages, so every phone runs the current key check. Monitors before v0.9 write no version: restarted too.
mon_fresh(){ local d="${C616_CFG%/*}/monitor.lock" p v tv
  p=$(cat "$d/pid" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null || return 0
  tv=$(tool_ver); [ -n "$tv" ] || return 0
  v=$(cat "$d/ver" 2>/dev/null); [ "$v" = "$tv" ] && return 0
  # A tool build can stamp the monitor with a version string that is not its outer CODE616_VERSION
  # (e.g. a label-only bump leaves the packed monitor on its own string). Relaunching then brings the
  # monitor back on the very same string, so retrying every round would kill and restart it forever.
  # Attempt the upgrade-restart only ONCE per (tool version + monitor version) pair; a genuinely newer
  # tool changes tv and is retried, and a monitor that really upgrades matches tv above and never reaches here.
  [ "$(cat "$BASE/.mon_upto" 2>/dev/null)" = "$tv|$v" ] && return 0
  say "Monitor runs older code (${v:-before v0.9}); restarting it on $tv"
  kill -TERM "$p" 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do kill -0 "$p" 2>/dev/null || break; sleep 1; done
  timeout 30 bash "$TOOL" --resume-quiet >/dev/null 2>&1 </dev/null
  printf '%s' "$tv|$v" > "$BASE/.mon_upto" 2>/dev/null; true; }
tool_label(){ sed -n 's/^CODE616_LABEL="\([A-Za-z0-9._-]*\)"$/\1/p' "$TOOL" 2>/dev/null | head -1; }
# Download the newest copy: GitHub raw first, then GitHub's API (never served from a cache, so a release
# minutes old is there too), then the website's copy. An older or equal copy is never installed.
# $1 = GitHub url, $2 = website name, $3 = file to write, $4 = sed pattern for the version, $5 = version we have now
# Every new agent or tool file must carry a signature made with the DENG release key (kept off GitHub). Someone who
# gets into the GitHub account can change the files but cannot sign them, so phones refuse the change.
RELEASE_PUB="-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAXVAvY5NPXCFrPDfJLkj8TXBQxhfacEqL2xCgdSblGoU=\n-----END PUBLIC KEY-----"
sig_ok(){ local f="$1" n="$2" s="$BASE/.sig.tmp" p="$BASE/.release.pub" u ref="${UPW_R:-main}"
  command -v openssl >/dev/null 2>&1 && openssl pkeyutl -help 2>&1 | grep -q rawin || { say "Update check: openssl cannot verify signatures here; update skipped."; return 1; }
  printf '%b\n' "$RELEASE_PUB" > "$p"
  for u in "https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/$ref/$n.sig?t=$(date +%s)" "https://dengrejoin.com/dl/$n.sig?t=$(date +%s)"; do
    curl -fsSL -m 30 "$u" -o "$s" 2>/dev/null || continue
    base64 -d "$s" > "$s.bin" 2>/dev/null || continue
    if openssl pkeyutl -verify -pubin -inkey "$p" -rawin -in "$f" -sigfile "$s.bin" >/dev/null 2>&1; then rm -f "$s" "$s.bin"; return 0; fi
  done
  rm -f "$s" "$s.bin"; say "Refused an update to $n: its signature does not match the DENG release key."; return 1; }
fetch_newer(){ local r u nv ref="${UPW_R:-main}" g="$1" site
  # v1.9.7: from the branch the website named; the website's own copy is always the released one, so it is only asked for main
  [ "$ref" = main ] || g=${g/\/main\//\/$ref\/}; site="https://dengrejoin.com/dl/$2?t=$(date +%s)"; [ "$ref" = main ] || site=skip:
  for r in 1 2; do
    for u in "$g?t=$(date +%s)" "api:$2" "$site"; do
      [ "$u" = skip: ] && continue
      if [ "${u%%:*}" = api ]; then
        curl -fsSL -m 60 -H 'Accept: application/vnd.github.raw' "https://api.github.com/repos/dengjiangbin/deng-rejoin/contents/$2?ref=$ref" -o "$3" 2>/dev/null || continue
      else curl -fsSL -m 60 "$u" -o "$3" 2>/dev/null || continue; fi
      nv=$(sed -n "$4" "$3" | head -1)
      [ -n "$nv" ] && { [ -z "$5" ] || { [ "$nv" != "$5" ] && [ "$(printf '%s\n%s\n' "$5" "$nv" | sort -V | tail -1)" = "$nv" ]; }; } && return 0
    done
    [ "$r" = 2 ] || sleep 12
  done
  rm -f "$3"; return 1; }
update_tool(){ local tmp="$BASE/.tool.new" nv ov; ov=$(tool_ver)
  fetch_newer "$TOOL_URL" code616.sh "$tmp" 's/^CODE616_VERSION="\([A-Za-z0-9._-]*\)"$/\1/p' "$ov" || return 1
  nv=$(sed -n 's/^CODE616_VERSION="\([A-Za-z0-9._-]*\)"$/\1/p' "$tmp" | head -1)
  if [ -z "$nv" ] || ! grep -q '__C616_PACKED__' "$tmp" || ! bash -n "$tmp" 2>/dev/null || ! sig_ok "$tmp" code616.sh; then rm -f "$tmp"; return 1; fi
  if [ -n "$ov" ] && { [ "$nv" = "$ov" ] || [ "$(printf '%s\n%s\n' "$ov" "$nv" | sort -V | tail -1)" != "$nv" ]; }; then rm -f "$tmp"; return 1; fi
  chmod 700 "$tmp" && mv -f "$tmp" "$TOOL" && say "Tool updated to $nv"; }
self_update(){
  local tmp="$BASE/.agent.new"
  fetch_newer "$SELF_URL" deng-agent.sh "$tmp" 's/^AGENT_VERSION="\([0-9.]*-[0-9]*\)"$/\1/p' "$AGENT_VERSION" || return 1
  local nv; nv=$(sed -n 's/^AGENT_VERSION="\([0-9.]*-[0-9]*\)"$/\1/p' "$tmp" | head -1)
  # only move forward: GitHub's cache can briefly serve an older copy
  if [ -z "$nv" ] || [ "$nv" = "$AGENT_VERSION" ] || [ "$(printf '%s\n%s\n' "$AGENT_VERSION" "$nv" | sort -V | tail -1)" != "$nv" ]; then rm -f "$tmp"; return 1; fi
  if head -1 "$tmp" | grep -q '^#!/data/data/com.termux' && bash -n "$tmp" 2>/dev/null && ! cmp -s "$tmp" "$SELF" && sig_ok "$tmp" deng-agent.sh; then
    chmod 700 "$tmp" && mv -f "$tmp" "$SELF" || return 1
    say "Updating agent…"
    kill "$WORKER" ${WDOG:+"$WDOG"} 2>/dev/null; exec 3>&-; rm -f "$BASE/cmd.fifo"; trap - EXIT   # WDOG: one was left behind by every update
    exec bash "$SELF"
  fi
  rm -f "$tmp"; return 1
}

# One try at the update the website asked for. Wanted versions known: retried every 30s until both are in
# (a release minutes old can still be missing from GitHub's cache). Unknown (older website): one try, as before.
ver_lt(){ [ -n "$1" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }
update_round(){ local nt=0 na=0
  UPD_NEXT=$(( $(date +%s) + 30 ))
  cmd_open && { UPD_UNTIL=$(( $(date +%s) + 300 )); return 0; }   # the restart would cut a command off: wait for it
  if [ "${UPW_T:--}" = - ] && [ "${UPW_A:--}" = - ]; then UPD_UNTIL=0; update_tool; self_update || say "Agent is up to date ($AGENT_VERSION)."; return; fi
  [ "${UPW_T:--}" != - ] && { [ -z "$(tool_ver)" ] || ver_lt "$(tool_ver)" "$UPW_T"; } && nt=1
  [ "${UPW_A:--}" != - ] && ver_lt "$AGENT_VERSION" "$UPW_A" && na=1
  [ $nt = 1 ] && { update_tool || true; [ -n "$(tool_ver)" ] && ! ver_lt "$(tool_ver)" "$UPW_T" && nt=0; }
  if [ $na = 1 ]; then
    # the restart forgets what is still to do: leave it for the new copy
    [ $nt = 1 ] && printf '%s %s %s\n' "$UPW_A" "$UPW_T" "${UPW_R:-main}" > "$BASE/.update"
    self_update || rm -f "$BASE/.update"
  fi
  [ $nt = 0 ] && [ $na = 0 ] && { UPD_UNTIL=0; say "Up to date (agent $AGENT_VERSION, tool $(tool_ver))."; }
  return 0; }


# how long the round waits before the next one, in quarter seconds, from the report just sent ($1): sets W_MAX
wait_max(){ W_MAX=$((POLL*4)); case "$1" in *'"state":"opening"'*|*'"state":"joining"'*|*'"state":"rejoining"'*|*'"state":"prep"'*|*'"state":"cookie"'*|*'"state":"clearing"'*) W_MAX=6;; esac; }
# true when a marker folder changed after the file $1 was written (the shell's own test: no process is started)
wake_now(){ local d; for d in "$STEPD" "$OFFD" "$RJD" "${C616_CFG%/*}/opened" "${C616_CFG%/*}/cc" "${C616_CFG%/*}/hold"; do [ "$d" -nt "$1" ] && return 0; done; return 1; }
# ---------- main loop ----------
# ---- Screen picture for the website (Screenshot button on the phone card) ----
# Every SHOT_EVERY seconds (the website sets it: 5 min) and right away when the owner presses Refresh: the screen is
# captured as root, shrunk to 720 px on its long side and saved as WebP (about 30-60 KB), then uploaded. An unchanged
# screen sends no picture, only "still the same". It runs in the background, one at a time, at low priority, so the
# loop, rejoins and the games are never slowed. Needs cwebp (Termux package libwebp), installed once by itself; without
# it no picture is sent (a full-size PNG is far too big). Older servers send no "shot": then nothing is taken.
SHOT_EVERY=0; SHOT_ASK=0; SHOT_ASKED=0; SHOT_LAST=0
shot_cfg(){ local e a
  e=$(jq -r '.shot.every // 0' <<<"$1" 2>/dev/null); a=$(jq -r '.shot.ask // 0' <<<"$1" 2>/dev/null)
  [[ "$e" =~ ^[0-9]+$ ]] && SHOT_EVERY=$e; [[ "$a" =~ ^[0-9]+$ ]] && SHOT_ASK=$a; }
shot_tick(){
  [ "${SHOT_EVERY:-0}" -ge 60 ] 2>/dev/null || return 0
  local t want=0; t=$(date +%s)
  [ "$SHOT_ASK" != 0 ] && [ "$SHOT_ASK" != "$SHOT_ASKED" ] && want=1
  [ $want = 1 ] || [ $((t - SHOT_LAST)) -ge "$SHOT_EVERY" ] || return 0
  if [ -f "$BASE/.shot.pid" ] && kill -0 "$(cat "$BASE/.shot.pid" 2>/dev/null)" 2>/dev/null; then return 0; fi   # one at a time
  SHOT_LAST=$t; [ $want = 1 ] && SHOT_ASKED=$SHOT_ASK
  ( echo "$BASHPID" > "$BASE/.shot.pid"; shot_send "$want"; rm -f "$BASE/.shot.pid" ) </dev/null >/dev/null 2>&1 3>&- &
}
shot_cwebp(){ local w mk="$BASE/.shot_pkg"; w=$(command -v cwebp 2>/dev/null); [ -n "$w" ] && { printf '%s' "$w"; return 0; }
  # install once; a failed install (mirror down) is tried again after 6 hours, never in a tight loop
  [ -f "$mk" ] && [ $(( $(date +%s) - $(stat -c %Y "$mk" 2>/dev/null || echo 0) )) -lt 21600 ] && return 1
  : > "$mk"; { yes '' | timeout 300 pkg install -y libwebp; } >/dev/null 2>&1
  w=$(command -v cwebp 2>/dev/null); [ -n "$w" ] || return 1
  rm -f "$mk"; printf '%s' "$w"; }
shot_send(){ local ask="$1" cw me png="$BASE/.shot.png" out="$BASE/.shot.webp" w=0 h=0 rs=() sz sum code q
  cw=$(shot_cwebp) || return 0
  me=$(id -u); rm -f "$png" "$out"
  root "timeout 20 screencap -p > '$png' 2>/dev/null; chown $me:$me '$png' 2>/dev/null; chmod 600 '$png' 2>/dev/null" >/dev/null 2>&1
  [ "$(head -c 8 "$png" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ] || { rm -f "$png"; return 0; }   # a real PNG, else nothing
  read -r a1 a2 a3 a4 b1 b2 b3 b4 < <(od -An -tu1 -j16 -N8 "$png" 2>/dev/null)
  w=$(( (${a1:-0}<<24) | (${a2:-0}<<16) | (${a3:-0}<<8) | ${a4:-0} )); h=$(( (${b1:-0}<<24) | (${b2:-0}<<16) | (${b3:-0}<<8) | ${b4:-0} ))
  if [ "$w" -ge "$h" ] && [ "$w" -gt 720 ]; then rs=(-resize 720 0); h=$(( h * 720 / w )); w=720
  elif [ "$h" -gt "$w" ] && [ "$h" -gt 720 ]; then rs=(-resize 0 720); w=$(( w * 720 / h )); h=720; fi
  for q in 55 35; do   # about 30-60 KB; a very busy screen gets a second, smaller try
    rm -f "$out"; nice -n 10 timeout 40 "$cw" -quiet -q "$q" -m 3 "${rs[@]}" "$png" -o "$out" >/dev/null 2>&1
    sz=$(wc -c < "$out" 2>/dev/null || echo 0); [ "${sz:-0}" -gt 0 ] && [ "$sz" -le 250000 ] && break
  done
  rm -f "$png"
  [ "${sz:-0}" -gt 0 ] && [ "$sz" -le 250000 ] || { rm -f "$out"; return 0; }
  sum=$(md5sum "$out" 2>/dev/null | cut -c1-32)
  local last full; last=$(cat "$BASE/.shot.sum" 2>/dev/null); full=$(stat -c %Y "$BASE/.shot.sum" 2>/dev/null || echo 0)
  if [ "$ask" = 0 ] && [ -n "$sum" ] && [ "$sum" = "$last" ] && [ $(( $(date +%s) - full )) -lt 1800 ]; then
    # same screen as the last picture sent (within 30 min): only say so
    api POST '/api/device/shot?same=1' '{}'
    [ "$HTTP" = 200 ] && [ "$(jq -r '.had' <<<"$RESP" 2>/dev/null)" = false ] && rm -f "$BASE/.shot.sum"   # the website lost it: send it in full next time
  else
    code=$(curl -sS --connect-timeout 15 -m 60 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $DEVICE_TOKEN" -H 'Content-Type: image/webp' \
      --data-binary @"$out" "$SERVER/api/device/shot?w=$w&h=$h" 2>/dev/null)
    [ "$code" = 200 ] && printf '%s' "$sum" > "$BASE/.shot.sum"
  fi
  rm -f "$out"; return 0; }
loop(){
  say "Agent online → $SERVER  (device $DEVICE_ID). Ctrl+C to stop."
  # One time (from v0.2.7 and older): the old Get-key park also stopped OTHER clones (off + .dgkpause) and never let them
  # go — that left whole phones on standby. Release those, drop the old test markers; the key watcher (.kw) takes over.
  if [ ! -f "$BASE/.kw.v1" ]; then local mp
    for mp in "$BASE/.dgkpause"/*; do [ -f "$mp" ] && off_clear "${mp##*/}"; done
    rm -rf "$BASE/.dgkpause" "$BASE/.keytest" "$BASE/.keyproven" "$BASE/.kw" 2>/dev/null; rm -f "${C616_CFG%/*}/hold"/* 2>/dev/null
    mkdir -p "$BASE/.dgkpause" 2>/dev/null; : > "$BASE/.kw.v1"; fi
  command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock 2>/dev/null || true
  # Nyalakan grid otomatis bila cloud phone ini bisa menata clone (Android 10 / Android 12+). code616 punya penanda
  # sendiri, jadi hanya berjalan sekali dan tidak pernah melawan pilihan pengguna sesudahnya.
  [ -f "$HOME/code616.sh" ] && ( timeout 25 bash "$HOME/code616.sh" --grid-autoset </dev/null >/dev/null 2>&1 || true ) &
  local FIFO="$BASE/cmd.fifo"; rm -f "$FIFO"; mkfifo -m 600 "$FIFO"
  cmd_recover
  worker < "$FIFO" & WORKER=$!
  exec 3>"$FIFO"
  trap 'kill $WORKER 2>/dev/null; rm -f "$PIDFILE" "$FIFO"' EXIT
  declare -A SENT
  # commands already taken before a restart (an update restarts the agent): never run twice
  local sid; while read -r sid; do [ -n "$sid" ] && [[ "$REDO" != *" $sid "* ]] && SENT[$sid]=1; done < <(tail -n 100 "$BASE/taken_ids" 2>/dev/null)
  local tick=0 st body rev c id
  android_sdk >/dev/null   # asked once, here: the reports run in subshells, which cannot remember it
  load_apps; hb_install
  for p in "${APPS[@]}"; do nolua "$p" || door_grant "$p"; done   # every clone gets All Files Access at agent startup, before any launch
  agent_watchdog
  ROOT_MAX=300   # from here on this is the main round (the worker was started above and keeps no limit)
  local TOOL_MT; TOOL_MT=$(stat -c %Y "$TOOL" 2>/dev/null)
  while true; do
    date +%s > "$BASE/.loop_at"
    # How long one round takes and where the time goes (ms), sent with the next report: [round, before the report, building
    # the report, sending it, inventory upload]. Read from the shell's own clock, so measuring costs nothing. The website
    # uses it to see what keeps a round long (v1.9.0; a phone's report can only be as fresh as its round is short).
    LT_0=${EPOCHREALTIME/[.,]/}; LT_D=0; LT_E=0
    load_apps
    # the Termux tool was updated: put its in-game scripts (heartbeat, inventory reader...) into every clone now, so a
    # running game loads the new ones by itself; before, that only happened at the next launch or rejoin
    local tmt; tmt=$(stat -c %Y "$TOOL" 2>/dev/null)
    if [ -n "$tmt" ] && [ "$tmt" != "$TOOL_MT" ]; then TOOL_MT=$tmt; hb_install; fi
    [ "${APPS[*]}" = "${APPSIG-}" ] || { [ -n "${APPSIG+x}" ] && LAST_REV=-1; APPSIG="${APPS[*]}"; }   # clones added/removed: re-sync scripts + link to them now
    if [ -f "$BASE/.rescan" ]; then rm -f "$BASE/.rescan"; scan_key; scan_users; PREP_FORCE=1; fi
    if [ -f "$BASE/.update" ]; then UPW_R=''; read -r UPW_A UPW_T UPW_R < "$BASE/.update" 2>/dev/null; rm -f "$BASE/.update"; [[ "${UPW_R:-}" =~ ^[A-Za-z0-9._-]{1,40}$ ]] || UPW_R=main; UPD_UNTIL=$(( $(date +%s) + 300 )); UPD_NEXT=0; fi
    if [ "${UPD_UNTIL:-0}" -gt "$(date +%s)" ] && [ "$(date +%s)" -ge "${UPD_NEXT:-0}" ]; then update_round; fi
    if [ $((tick % 6)) = 3 ]; then mon_heal; fi
    worker_guard
    if [ $((tick % 6)) = 0 ]; then
      mon_fresh; seed_sweep
      scan_key; scan_users
      [ -s "$REMOTE" ] && sync_now "$(cat "$REMOTE")"
      scan_scripts
    fi
    tick=$((tick+1))
    # Slow data is prepared here, not inside every report (v1.9.5): which executor each clone has is looked up when the
    # clone list changed, after a rescan (a key, package or user save) and on every 6th round (right after the scans
    # above); the phone's own numbers are measured in the background on every 6th round. The report uses both as they are.
    if [ "${PREP_SIG-}" != "${APPS[*]}" ] || [ "${PREP_FORCE:-1}" = 1 ] || [ $((tick % 6)) = 1 ]; then exec_map; PREP_SIG="${APPS[*]}"; PREP_FORCE=0; fi
    if [ $((tick % 6)) = 1 ]; then sys_refresh; fi
    PS_PREP=1
    LT_A=${EPOCHREALTIME/[.,]/}
    st=$(probe_status); [ -n "$st" ] || st=$(jq -nc --arg ver "$AGENT_VERSION" --arg verl "$AGENT_LABEL" --arg tool "$(tool_ver)" --arg tooll "$(tool_label)" '{clones:0,running:0,dead:0,list:[],ver:$ver,verl:$verl,tool:$tool,tooll:$tooll}')   # the report failed: say at least which version this is, so it can be updated
    LT_B=${EPOCHREALTIME/[.,]/}
    api POST /api/device/heartbeat "$(jq -nc --argjson s "$st" --argjson d "$(door_json)" --argjson lt "${LT_JSON:-null}" '{status:$s,door:$d} + (if $lt then {lt:$lt} else {} end)')"; body=$RESP
    LT_C=${EPOCHREALTIME/[.,]/}
    door_tick "$body"
    win_tick "$st"
    clone_maint "$st"; signout_heal "$st"   # captcha unsolved too long → Standby+inform; 529 / join-error dialog → tap Coba Lagi (only while the monitor is on)
    if [ "$HTTP" = 401 ]; then
      say 'Phone session ended (password changed?). Re-joining with the start deng login...'
      : > "$BASE/.invw_hold"; DEVICE_TOKEN=''; save_conf; ensure_linked; continue
    fi
    hw_pin "$body"
    shot_cfg "$body"
    if [ "$HTTP" = 200 ] && [ "$(jq -r '.licensed' <<<"$body")" = false ]; then
      [ "${NOKEY:-0}" = 1 ] || say 'No active key on this cloud phone. Bind a key on the website (Key Panel).'
      NOKEY=1; LAST_REV=-1; : > "$BASE/.invw_hold"   # no key: the inventory worker sends nothing either
      # no key: nothing runs, but a diagnostic report can still be asked for
      while IFS= read -r c; do [ -n "$c" ] || continue; id=$(jq -r '.id' <<<"$c"); [ -n "${SENT[$id]:-}" ] && continue
        SENT[$id]=1; printf '%s\n' "$id" >> "$BASE/taken_ids"; printf '%s\n' "$c" >&3; done < <(jq -c '.commands[]? | select(.action == "get_logs")' <<<"$body" 2>/dev/null)
      sleep "$POLL"; continue
    fi
    NOKEY=0
    shot_tick                                          # screen picture for the phone card (background, every 5 min / on Refresh)
    if [ $((tick % 60)) = 1 ]; then remove_reporter; fi
    if [ $((tick % 6)) = 5 ]; then mem_boost; fi       # Memory Mode Extreme: zram once per boot + trim every 5 min
    if [ $((tick % 4)) = 2 ]; then ff_cover; fi        # ~20 s
    if [ $((tick % 30)) = 3 ]; then termux_guard; stay_alive; fi   # Termux is never the one Android closes   # old DENG files, now and then
    if [ $((tick % 2)) = 0 ]; then key_heal; kw_tick; elif [ "$(kw_get phase)" != ok ]; then kw_tick; fi   # ~10s, ~5s while a key check runs: Delta threw a pushed key away -> put it back AND grab a fresh Get-key link right away
    if [ $((tick % 60)) = 7 ]; then bg_policy; sd_cleanup; fi   # unselected clones stay asleep; one Delta layout per phone
    rm -f "$BASE/.invw_hold"; LT_D=${EPOCHREALTIME/[.,]/}; inv_guard; inv_old_tick; LT_E=${EPOCHREALTIME/[.,]/}       # inventory -> website: its own loop since v1.9.1 (inv_worker); the round only keeps it running
    if [ "$HTTP" = 200 ]; then ack_flush; fi
    if [ "$HTTP" = 200 ] && [ $((tick % 3)) = 1 ]; then cookie_scan_tick; fi   # check a fresh cookie upload fast, in the background
    if [ "$HTTP" = 200 ]; then
      rev=$(jq -r '.config.rev // -1' <<<"$body")
      case "$(jq -r '.wk // empty' <<<"$body" 2>/dev/null)" in 1) [ "$(cat "$BASE/.winkeep" 2>/dev/null)" = 1 ] || echo 1 > "$BASE/.winkeep";; 0) [ ! -f "$BASE/.winkeep" ] || rm -f "$BASE/.winkeep";; esac
      [ "$rev" != "$LAST_REV" ] && pull_and_sync
      # the newest Start/Stop of this batch is known before any of it runs (two Starts at once = one Start)
      while IFS=$'\t' read -r id act pl; do grp=$(cmd_group "$act" "$pl")
        [ -n "$grp" ] && [ "$id" -gt "$(intent_get "$grp")" ] 2>/dev/null && intent_set "$grp" "$id"
      done < <(jq -r '.commands[]? | [.id, .action, (.payload|tojson)] | @tsv' <<<"$body" 2>/dev/null)
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        id=$(jq -r '.id' <<<"$c"); [ -n "${SENT[$id]:-}" ] && continue
        SENT[$id]=1; printf '%s\n' "$id" >> "$BASE/taken_ids"
        act=$(jq -r '.action' <<<"$c")
        if [ "$act" = get_logs ] || [ "$act" = update_agent ] || [ "$act" = door_bake ] || [ "$act" = door_test ]; then
          # never queued behind a long Start: a report and an update request run right away, on their own
          ( say "→ $act (#$id)"; pl=$(jq -c '.payload' <<<"$c"); res=$(run_command "$act" "$pl"); rc=$?
            ack "$id" "$([ $rc = 0 ] && echo true || echo false)" "$res" ) &
        elif [ "$act" = stop_all ] || [ "$act" = stop_clone ]; then
          # a Stop does not wait behind a Start: it cuts the Start off (whole phone) and runs right away
          cmd_note "$id" "$act"
          ( [ "$act" = stop_all ] && start_cut; : > "$BASE/.cmd_at"; load_conf; load_apps; say "→ $act (#$id)"
            pl=$(jq -c '.payload' <<<"$c"); res=$(run_command "$act" "$pl"); rc=$?; : > "$BASE/.cmd_at"
            ack "$id" "$([ $rc = 0 ] && echo true || echo false)" "$res" ) &
        elif [ "$act" = start_all ] && start_busy; then   # Start pressed again while it is still opening clones: one Start is enough
          ack "$id" true 'already starting'
        else cmd_note "$id" "$act"; printf '%s\n' "$c" >&3; fi
        [ "$(wc -l < "$BASE/taken_ids" 2>/dev/null || echo 0)" -gt 300 ] && { tail -n 100 "$BASE/taken_ids" > "$BASE/taken_ids.t" && mv -f "$BASE/taken_ids.t" "$BASE/taken_ids"; }
      done < <(jq -c '.commands[]?' <<<"$body")
    fi
    LT_Z=${EPOCHREALTIME/[.,]/}; LT_JSON=null
    case "$LT_0$LT_A$LT_B$LT_C$LT_D$LT_E$LT_Z" in ''|*[!0-9]*) ;; *) [ -n "$LT_0" ] && [ -n "$LT_A" ] && [ -n "$LT_B" ] && [ -n "$LT_C" ] && [ -n "$LT_Z" ] && LT_JSON="[$(( (LT_Z-LT_0)/1000 )),$(( (LT_A-LT_0)/1000 )),$(( (LT_B-LT_A)/1000 )),$(( (LT_C-LT_B)/1000 )),$(( (LT_E-LT_D)/1000 )),$(invw_ms)$(pt_ms)]";; esac
    # v1.9.7: everything DENG does to a clone (start, stop, rejoin, each step of opening it, signing it in) leaves a marker
    # file. When one of those folders changes the wait ends (after 1 s at least), so the Dashboard shows the change with the
    # next report instead of after the full wait. The sign-in answers are asked again then, too.
    # v1.9.9: while a clone is on its way (opening, joining, rejoining, being prepared or signed in, cache being cleared) the
    # next report follows after 1.5 s instead of the full wait, so the Dashboard sees it arrive in the game sooner. A clone
    # that only waits its turn, or one that is stuck, does not shorten the wait.
    : > "$BASE/.wmark"; _w=0; _wk=0; wait_max "$st"
    while [ $_w -lt $W_MAX ] && [ ! -f "$BASE/.rescan" ]; do sleep 0.25; _w=$((_w+1))
      if [ $_w -ge 4 ] && wake_now "$BASE/.wmark"; then _wk=1; break; fi; done
    if [ $_wk = 1 ]; then for _p in "${!SIGNED_T[@]}"; do SIGNED_T[$_p]=0; done; fi
    #   # a key/package save wakes the loop: new status goes out ~instantly
  done
}

main(){
  # experimental test hooks — off the live fleet; a normally-started agent gets no args and skips straight past these
  case "${1:-}" in
    --restore)  load_conf 2>/dev/null; load_apps 2>/dev/null; exec_map 2>/dev/null; cookie_restore "$2" "$(_arg_or_file "$3")"; exit $?;;
    --uirejoin) load_conf 2>/dev/null; load_apps 2>/dev/null; exec_map 2>/dev/null; ui_reconnect "$2"; exit $?;;
    --restore-auto) load_conf 2>/dev/null; cookie_restore_auto; exit $?;;
  esac
  load_conf
  SERVER=$(launcher_server)          # always the same server as `start deng`
  if [ "$SERVER" = "https://rejoin.deng.my.id" ]; then   # retired address: move the home server to the live origin (door still uses api.dengrejoin.com)
    SERVER="$DEFAULT_SERVER"; printf '%s\n' "$SERVER" > "$LAUNCH_DIR/server" 2>/dev/null; save_conf
  fi
  # one agent per phone
  if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null && [ "$(cat "$PIDFILE")" != "$$" ]; then
    say "Agent already running (PID $(cat "$PIDFILE"))."; exit 0
  fi
  echo $$ > "$PIDFILE"; trap 'rm -f "$PIDFILE"' EXIT
  # No root yet (a fresh cloud phone, or the SU prompt was missed): keep waiting instead of quitting, so the phone
  # comes online by itself the moment root is allowed, and the menu says why it is waiting.
  # The website is told too (every 5 min), so Key Panel shows what is missing. Root often starts only after a reboot.
  local nr=0; until need_root; do nr=$((nr+1)); why 'Root belum aktif'
    [ $((nr % 10)) = 1 ] && [ -s "$LAUNCH_AUTH" ] && curl -sS -m 10 -o /dev/null -X POST -H "Authorization: Bearer $(cat "$LAUNCH_AUTH")" -H 'Content-Type: application/json' --data-binary '{"why":"root"}' "$SERVER/api/device/waiting" 2>/dev/null
    [ $nr = 1 ] || sleep 30; done
  stay_alive
  need timeout coreutils; need md5sum coreutils; need mkfifo coreutils
  guard_up
  ensure_linked; rm -f "$BASE/.why"
  loop
}
main "$@"
