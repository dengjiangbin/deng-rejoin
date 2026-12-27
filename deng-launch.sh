#!/data/data/com.termux/files/usr/bin/bash
# DENG launcher — single entry point (run: start deng).
# Gated: requires a valid DENG Rejoin account before the tools open.
set -u
DENG="$HOME/.deng"
AUTH="$DENG/auth"
SRVFILE="$DENG/server"
mkdir -p "$DENG"; chmod 700 "$DENG"
DEFAULT_SERVER="https://deng-rejoin.discloud.dev"
SERVER="$DEFAULT_SERVER"; [ -f "$SRVFILE" ] && SERVER="$(cat "$SRVFILE" 2>/dev/null)"
SERVER="${SERVER%/}"
CODE616="$HOME/code616.sh"
AGENT="$HOME/deng-agent.sh"
RAW="https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/main"

say(){ printf '%s\n' "$*"; }
if [ -t 1 ]; then R=$'\033[1;31m'; DIM=$'\033[2m'; Z=$'\033[0m'; else R=; DIM=; Z=; fi
# Root calls must never hold the terminal: some root managers switch it to raw mode and leave it
# that way, which breaks the menu layout and stops typing. Detach them from the keyboard.
su(){ command su "$@" </dev/null; }
tty_fix(){ stty sane </dev/tty 2>/dev/null || true; }
clear_screen(){ printf '\033[2J\033[H'; }   # ANSI clear (works without the `clear` package)
logo(){
  printf '%b\n' ' \033[1;91m██████\033[0;31m╗ \033[1;91m███████\033[0;31m╗\033[1;91m███\033[0;31m╗   \033[1;91m██\033[0;31m╗ \033[1;91m██████\033[0;31m╗\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m╔══\033[1;91m██\033[0;31m╗\033[1;91m██\033[0;31m╔════╝\033[1;91m████\033[0;31m╗  \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m╔════╝\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m║  \033[1;91m██\033[0;31m║\033[1;91m█████\033[0;31m╗  \033[1;91m██\033[0;31m╔\033[1;91m██\033[0;31m╗ \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m║  \033[1;91m███\033[0;31m╗\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m║  \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m╔══╝  \033[1;91m██\033[0;31m║╚\033[1;91m██\033[0;31m╗\033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m║   \033[1;91m██\033[0;31m║\033[0m'
  printf '%b\n' ' \033[1;91m██████\033[0;31m╔╝\033[1;91m███████\033[0;31m╗\033[1;91m██\033[0;31m║ ╚\033[1;91m████\033[0;31m║╚\033[1;91m██████\033[0;31m╔╝\033[0m'
  printf '%b\n' ' \033[0;31m╚═════╝ ╚══════╝╚═╝  ╚═══╝ ╚═════╝\033[0m'
  printf '%b\n' '\033[1;91m        R  E  J  O  I  N\033[0m'
}
C=$'\033[1;96m'; G=$'\033[1;92m'; Y=$'\033[1;93m'; W=$'\033[1;97m'; RB=$'\033[1;91m'
opt(){ local n=$1; shift; local c=$Y; [ "$n" = 0 ] && c=$RB; printf '%s[%s%s%s]%s %s%s\n' "$DIM" "$c" "$n" "$DIM" "$W" "$*" "$Z"; }
rule(){ printf '%s--------------------------------%s\n' "$DIM" "$Z"; }
info(){ printf '  %s%-9s%s %s%s\n' "$C" "$1" "$Z" "$2" "$Z"; }
need(){ command -v "$1" >/dev/null 2>&1 || { say "Missing $1 — run: pkg install $2"; exit 1; }; }
need curl curl; need jq jq
getfile(){ local u t; for u in "$1" "https://dengrejoin.com/dl/${1##*/}"; do for t in 1 2; do   # GitHub, then the website's copy
    curl -fsSL --connect-timeout 15 -m 90 "$u" -o "$2.tmp" 2>/dev/null && [ -s "$2.tmp" ] && head -c 2 "$2.tmp" | grep -q '#!' && { mv -f "$2.tmp" "$2"; return 0; }
    sleep 2; done; done; rm -f "$2.tmp"; return 1; }

# ---- account gate ----
TOKEN=""; USERNAME=""
verify(){ # returns 0 if TOKEN maps to a valid account
  [ -n "$TOKEN" ] || return 1
  local out code
  out=$(curl -sS -m 15 -w '\n%{http_code}' -H "Authorization: Bearer $TOKEN" "$SERVER/api/me" 2>/dev/null) || return 2
  code=${out##*$'\n'}
  if [ "$code" = 200 ]; then USERNAME=$(printf '%s' "${out%$'\n'*}" | jq -r '.user.username // empty'); return 0; fi
  [ "$code" = 000 ] && return 2   # cannot reach server
  return 1                         # token invalid/expired
}
login(){
  local u p o out code
  say ''; say 'Sign in to your DENG Rejoin account.'
  say "(No account? Create one at $SERVER)"
  while true; do
    tty_fix
    printf 'Username: '; IFS= read -r u </dev/tty
    printf 'Password: '; IFS= read -r p </dev/tty   # shown while typing: members kept mistyping a password they could not see
    [ -n "$u" ] && [ -n "$p" ] || { say 'Enter username and password.'; continue; }
    o=''
    while :; do   # an account with two-step sign-in (2FA) is asked for its app code (or a backup code); an empty line starts over
      out=$(curl -sS -m 15 -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' \
            --data-binary "$(jq -nc --arg u "$u" --arg p "$p" --arg o "$o" '{username:$u,password:$p} + (if $o == "" then {} else {otp:$o} end)')" "$SERVER/api/login" 2>/dev/null)
      code=${out##*$'\n'}
      [ "$(printf '%s' "${out%$'\n'*}" | jq -r '.need_otp // empty' 2>/dev/null)" = true ] || break
      [ -z "$o" ] || say "$(printf '%s' "${out%$'\n'*}" | jq -r '.error // empty')"
      printf '2FA code: '; IFS= read -r o </dev/tty || return 1
      [ -n "$o" ] || continue 2
    done
    if [ "$code" = 200 ]; then
      TOKEN=$(printf '%s' "${out%$'\n'*}" | jq -r '.token // empty')
      if [ -n "$TOKEN" ]; then umask 077; printf '%s' "$TOKEN" > "$AUTH"; chmod 600 "$AUTH"; say 'Signed in.'; return 0; fi
    fi
    if [ "$code" = 000 ]; then say 'Cannot reach the server. Check your internet and try again.'; return 1; fi
    say "Login failed: $(printf '%s' "${out%$'\n'*}" | jq -r '.error // "wrong username or password"')"
  done
}
gate(){
  [ -f "$AUTH" ] && TOKEN="$(cat "$AUTH" 2>/dev/null)"
  local rc
  verify; rc=$?
  if [ $rc -eq 0 ]; then return 0; fi
  if [ $rc -eq 2 ] && [ -n "$TOKEN" ]; then
    say 'Cannot verify your account (server unreachable). Connect to the internet and relaunch.'
    exit 1
  fi
  # need login
  login || exit 1
  verify || { say 'Could not verify account. Try again later.'; exit 1; }
}
# Hardware ID of this cloud phone (needs root). A hash of identifiers that stay the same
# across reboots and Termux reinstalls; the raw values never leave the device.
deng_hwid(){
  local idf=/data/local/.deng_hwid seed parts pin
  # same rule as the agent and the monitor: the ID this phone joined with (pinned by the server) wins. Without it the
  # menu sent a freshly computed ID after a "replace device" (new model) and the key showed none / bind said
  # "Run start deng once first" while the website and agent used the pinned one.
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
# ---- key check: this cloud phone needs an active key bound on the website ----
KEY_LEFT=''
key_check(){ # 0 = active key, 1 = no key, 2 = cannot check
  local h out code body exp nowms left
  h=$(deng_hwid) || { say 'Root is needed to identify this cloud phone.'; return 2; }
  out=$(curl -sS -m 15 -w '\n%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        --data-binary "{\"hwid\":\"$h\"}" "$SERVER/api/license/check" 2>/dev/null) || out=$'\n000'
  code=${out##*$'\n'}; body=${out%$'\n'*}
  [ "$code" = 200 ] || return 2
  [ "$(printf '%s' "$body" | jq -r '.licensed')" = true ] || { KEY_LEFT=''; return 1; }
  exp=$(printf '%s' "$body" | jq -r '.expires_at'); nowms=$(printf '%s' "$body" | jq -r '.now'); left=$(( (exp-nowms)/1000 ))
  KEY_LEFT="$((left/86400))d $((left%86400/3600))h"; return 0
}
key_wall(){
  key_check; case $? in
    0) return 0;;
    1) say ''; say 'No active key on this cloud phone.'; say 'Open the website > Key Panel, pick a key and bind it to this cloud phone,'; say 'then choose this menu again.';;
    *) say 'Cannot check the key right now (no internet or server busy). Try again.';;
  esac
  printf 'Press Enter...'; read -r _ </dev/tty; return 1
}
# ---- website agent (background, joins this account automatically) ----
AGDIR="$HOME/.deng-rejoin"; AGPID="$AGDIR/agent.pid"; AGLOG="$AGDIR/agent.log"; AGCONF="$AGDIR/agent.conf"
agent_pid(){ local p; [ -f "$AGPID" ] && p=$(cat "$AGPID" 2>/dev/null) && kill -0 "$p" 2>/dev/null && printf '%s' "$p"; }
agent_start(){
  agent_pid >/dev/null && return 0
  [ -f "$AGENT" ] || getfile "$RAW/deng-agent.sh" "$AGENT" || { say 'Agent download failed.'; return 1; }
  mkdir -p "$AGDIR"; chmod 700 "$AGDIR"
  [ -f "$AGLOG" ] && [ "$(wc -c < "$AGLOG")" -gt 1000000 ] && tail -c 200000 "$AGLOG" > "$AGLOG.tmp" && mv "$AGLOG.tmp" "$AGLOG"
  nohup bash "$AGENT" >> "$AGLOG" 2>&1 < /dev/null &
  sleep 3
  agent_pid >/dev/null && return 0
  # stopped at once (e.g. a package was still installing): one more try before the menu shows the reason
  nohup bash "$AGENT" >> "$AGLOG" 2>&1 < /dev/null &
  sleep 3
}
# Self-heal: a detached loop (one per phone) that keeps the agent alive no matter what. If the agent ever dies —
# even if a bad release makes it crash on start, the way v0.7.5 did — this restarts it, and pulls the newest agent
# from GitHub whenever a DIFFERENT build is available. So a dead phone comes back on its own within ~45s, and the
# instant a fix is published it heals to it — nobody has to reopen DENG. On a bad release with no fix yet it simply
# keeps retrying (harmless) until the fix lands. Survives the menu closing. One keepalive per phone.
agent_keepalive(){
  local lk="$AGDIR/.ka.pid"
  [ -f "$lk" ] && kill -0 "$(cat "$lk" 2>/dev/null)" 2>/dev/null && return 0   # already running on this phone
  ( trap '' HUP; echo "$BASHPID" > "$lk"
    while :; do
      sleep 45
      agent_pid >/dev/null 2>&1 && continue          # agent alive → nothing to do
      fresh "$RAW/deng-agent.sh" "$AGENT" >/dev/null 2>&1   # down → take a newer build if GitHub has one (heals a bad release)
      agent_start                                    # then (re)start it
    done ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
}
agent_stop(){ local p; p=$(agent_pid) && kill "$p" 2>/dev/null; rm -f "$AGPID"; }
agent_name(){ [ -f "$AGCONF" ] && ( NAME=''; . "$AGCONF" 2>/dev/null; printf '%s' "$NAME" ); }
agent_status(){
  if agent_pid >/dev/null; then printf 'online as %s' "$(agent_name)"; else printf 'offline'; fi
}
# Why the phone is not on the website: the reason the agent saved, else the last thing its log said.
agent_why(){ local w=""
  [ -s "$AGDIR/.why" ] && w=$(head -c 120 "$AGDIR/.why" 2>/dev/null)
  [ -z "$w" ] && ! agent_pid >/dev/null && [ -f "$AGLOG" ] && w=$(tail -n 30 "$AGLOG" 2>/dev/null | grep -v '^\s*$' | tail -n 1 | sed 's/^\[[^]]*\] //' | cut -c1-120)
  printf '%s' "$w"; }
web_line(){ local w; w=$(agent_why)
  if agent_pid >/dev/null && [ ! -s "$AGDIR/.why" ]; then printf '%s' "${G}online${Z} as $(agent_name)"
  elif agent_pid >/dev/null && root_off; then printf '%s' "${Y}nyalakan Root, reboot, buka Termux lagi${Z}"
  elif agent_pid >/dev/null; then printf '%s' "${Y}waiting${Z} ${DIM}· $w${Z}"
  else printf '%s' "${RB}offline${Z}${w:+ ${DIM}· $w${Z}}"; fi; }
logout(){
  agent_stop
  [ -f "$AGCONF" ] && sed -i "s/^DEVICE_TOKEN=.*/DEVICE_TOKEN=''/" "$AGCONF"
  rm -f "$AUTH"; TOKEN=""; say 'Logged out. This phone left the website.'
}

# ---- silent update of agent + launcher on every launch (code616 updates itself) ----
fresh(){ # url dest -> 0 if dest was replaced with a newer valid copy
  local tmp; tmp=$(mktemp "$DENG/.upd.XXXXXX") || return 1
  if getfile "$1" "$tmp" && head -1 "$tmp" | grep -q '^#!/data/data/com.termux' && bash -n "$tmp" 2>/dev/null && ! cmp -s "$tmp" "$2"; then
    chmod 700 "$tmp" && mv -f "$tmp" "$2" && return 0
  fi
  rm -f "$tmp"; return 1
}
update_tools(){
  if fresh "$RAW/deng-launch.sh" "$DENG/deng-launch.sh" && [ -z "${DENG_UPDATED:-}" ]; then
    DENG_UPDATED=1 exec bash "$DENG/deng-launch.sh"
  fi
  if fresh "$RAW/deng-agent.sh" "$AGENT"; then agent_stop; fi
  [ -f "$CODE616" ] || getfile "$RAW/code616.sh" "$CODE616"
}

# ---- open DENG automatically when Termux starts ----
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
AUTOSH="$PREFIX/etc/profile.d/deng-auto.sh"; NOAUTO="$DENG/noauto"
autostart_install(){
  mkdir -p "${AUTOSH%/*}"
  cat > "$AUTOSH" <<'EOS'
# DENG: open the DENG menu when Termux starts (turn off in the DENG menu)
if [ -z "${DENG_AUTO_DONE:-}" ] && [ -t 0 ] && [ ! -f "$HOME/.deng/noauto" ] && command -v start >/dev/null 2>&1; then
  export DENG_AUTO_DONE=1
  DENG_FROM_AUTO=1 start deng
fi
EOS
  # non-login shells read ~/.bashrc instead
  grep -q 'deng-auto.sh' "$HOME/.bashrc" 2>/dev/null || printf '\n[ -f "%s" ] && . "%s"\n' "$AUTOSH" "$AUTOSH" >> "$HOME/.bashrc"
}
autostart_on(){ [ -f "$AUTOSH" ] && [ ! -f "$NOAUTO" ]; }
autostart_toggle(){ if autostart_on; then : > "$NOAUTO"; say 'Auto-start OFF.'; [ "$(tool_cfg AUTOSTART)" = 1 ] && say 'Catatan: Auto Start di Settings juga tidak jalan selama ini OFF.'; else rm -f "$NOAUTO"; autostart_install; say 'Auto-start ON.'; fi; sleep 1; }
tool_cfg(){ [ -f "$HOME/.code616/config" ] && sed -n "s/^$1=//p" "$HOME/.code616/config" | tail -1; }
# Settings > Auto Start: when Termux itself opened DENG, open the clones and start rejoin without being asked.
auto_run(){
  [ "${DENG_FROM_AUTO:-}" = 1 ] || return 0
  unset DENG_FROM_AUTO
  [ "$(tool_cfg AUTOSTART)" = 1 ] && [ -f "$CODE616" ] || return 0
  timeout 10 bash "$CODE616" --caps </dev/null 2>/dev/null | grep -q '^auto:1' || return 0
  DENG_TOP=1 bash "$CODE616" --autostart
}
if [ "${1:-}" = --autostart-install ]; then autostart_install; exit 0; fi

# Log out: this cloud phone leaves the account (rejoin already running keeps going until it is stopped).
logout_ask(){ local a; tty_fix; printf 'Log out dari akun %s di cloud phone ini? [y/N]: ' "$USERNAME"; IFS= read -r a </dev/tty || return
  case "$a" in y|Y) logout; sleep 1; exit 0 ;; *) say 'Batal.'; sleep 1 ;; esac; }
# ---- menu ----
root_off(){ grep -qE '^Root (belum|not) a' "$AGDIR/.why" 2>/dev/null; }   # the agent says it still waits for root
root_ok(){ su -c id 2>/dev/null </dev/null | grep 'uid=0' >/dev/null; }
# The agent waits for root and looks again every 30 s. Root is on now: end that pause so the phone joins at once.
root_wake(){ local p; root_off || return 0
  root_ok || return 1
  p=$(agent_pid) || { agent_start; return 0; }
  pkill -P "$p" -x sleep 2>/dev/null; return 0; }
root_help(){ say ''; say 'Nyalakan Root, reboot, lalu buka Termux lagi.'
  printf 'Enter untuk lanjut...'; read -r _ </dev/tty; }
bind_send(){ # key hwid -> CODE, BODY
  local out
  out=$(curl -sS -m 20 -w '\n%{http_code}' -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        --data-binary "$(jq -nc --arg c "$1" --arg h "$2" '{code:$c,hwid:$h}')" "$SERVER/api/keys/bind-here" 2>/dev/null) || out=$'\n000'
  CODE=${out##*$'\n'}; BODY=${out%$'\n'*}; }
bind_key(){
  local h k i
  root_ok || { root_help; return; }
  h=$(deng_hwid) || { root_help; return; }
  root_wake
  tty_fix; printf 'Tempel DENG key (atau Enter batal): '; IFS= read -r k </dev/tty
  k=$(printf '%s' "$k" | tr -d ' \t' | tr a-z A-Z)
  [ -n "$k" ] || return
  bind_send "$k" "$h"
  # root was allowed a moment ago: the phone is still joining the website. Wait for it (up to 48 s) instead of failing.
  for i in 1 2 3 4 5 6 7 8; do
    case "$BODY" in *'Run start deng once'*) ;; *) break ;; esac
    [ "$i" = 1 ] && say 'Cloud phone sedang masuk ke website, tunggu sebentar...'
    root_wake; sleep 6; h=$(deng_hwid) || break; bind_send "$k" "$h"
  done
  say ''
  if [ "$CODE" = 200 ]; then say 'Key aktif untuk cloud phone ini.'; key_check >/dev/null 2>&1
  else case "$BODY" in
    *'Run start deng once'*) say 'Cloud phone ini belum masuk ke website.'; say "Alasan: $(agent_why)"; say 'Key kamu aman, belum terpakai.' ;;
    *) say "Gagal: $(printf '%s' "$BODY" | jq -r '.error // "server tidak terjangkau"' 2>/dev/null)" ;;
  esac; fi
  printf 'Enter untuk lanjut...'; read -r _ </dev/tty
}
# Samsung-type keyboards may not deliver typing to Termux; this documented Termux setting fixes it.
kb_fix(){ local f="$HOME/.termux/termux.properties"
  grep -q '^[[:space:]]*enforce-char-based-input' "$f" 2>/dev/null && return 0
  mkdir -p "$HOME/.termux"; printf '\n# DENG: make typing reach the terminal on Samsung-type keyboards\nenforce-char-based-input = true\n' >> "$f"
  command -v termux-reload-settings >/dev/null 2>&1 && termux-reload-settings >/dev/null 2>&1; return 0; }
# ---- export / import: reuse one cloud phone's configuration on another (synced with the website) ----
call(){ # method path [json] -> sets CODE, BODY
  local out
  if [ -n "${3:-}" ]; then out=$(curl -sS -m 20 -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data-binary "$3" "$SERVER$2" 2>/dev/null </dev/null) || out=$'\n000'
  else out=$(curl -sS -m 20 -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $TOKEN" "$SERVER$2" 2>/dev/null </dev/null) || out=$'\n000'; fi
  CODE=${out##*$'\n'}; BODY=${out%$'\n'*}
}
fail(){ say "${RB}Gagal:${Z} $(printf '%s' "$BODY" | jq -r '.error // "server tidak terjangkau"' 2>/dev/null || echo 'server tidak terjangkau')"; }
wait_enter(){ printf '%sEnter untuk lanjut...%s' "$DIM" "$Z"; read -r _ </dev/tty; }
export_cfg(){
  local h n
  h=$(deng_hwid) || { say 'Root diperlukan.'; sleep 1; return; }
  clear_screen; say "${C}=========== EXPORT ===========${Z}"
  say 'Simpan private link, script + settings cloud phone ini'
  say 'ke akun kamu, untuk dipakai di cloud phone lain.'
  say "${DIM}(Delta key tidak ikut.)${Z}"; rule
  tty_fix; printf '%sNama (Enter = nama cloud phone ini):%s ' "$C" "$Z"; IFS= read -r n </dev/tty
  call POST /api/presets/export "$(jq -nc --arg h "$h" --arg n "$n" '{hwid:$h,name:$n}')"
  if [ "$CODE" = 200 ]; then say "${G}Tersimpan:${Z} $(jq -r '"\(.name) (\(.scripts) script, \(if .target then "ada private link" else "tanpa link" end))"' <<<"$BODY")"
  else fail; fi
  wait_enter
}
import_cfg(){
  local h list n i pick arg
  h=$(deng_hwid) || { say 'Root diperlukan.'; sleep 1; return; }
  call GET "/api/presets?hwid=$h"
  [ "$CODE" = 200 ] || { fail; wait_enter; return; }
  list=$(jq -r '(.presets[] | "p\t\(.id)\tTersimpan: \(.name)\t\(.scripts)\t\(.target)"), (.devices[] | select(.me|not) | "d\t\(.id)\tCloud phone: \(.name)\t\(.scripts)\t\(.target)")' <<<"$BODY")
  clear_screen; say "${C}=========== IMPORT ===========${Z}"
  if [ -z "$list" ]; then say 'Belum ada konfigurasi. Export dulu dari cloud phone lain.'; wait_enter; return; fi
  i=0; while IFS=$'\t' read -r _ _ nm sc tg; do i=$((i+1)); opt "$i" "$nm ${DIM}($sc script, $([ "$tg" = true ] && echo 'ada link' || echo 'tanpa link'))"; done <<<"$list"
  opt 0 'Back'; rule
  say "${DIM}Hapus yang tersimpan: ketik d + nomor (contoh: d1)${Z}"
  tty_fix; printf '%sPilih [0-%s]:%s ' "$C" "$i" "$Z"; IFS= read -r n </dev/tty
  if [[ "$n" =~ ^[dD]\ *([0-9]+)$ ]]; then
    n=${BASH_REMATCH[1]}; [ "$n" -ge 1 ] && [ "$n" -le "$i" ] || return
    pick=$(sed -n "${n}p" <<<"$list")
    if [ "$(cut -f1 <<<"$pick")" != p ]; then say 'Itu cloud phone, bukan konfigurasi tersimpan.'; wait_enter; return; fi
    tty_fix; printf '%sHapus "%s"? [y/N]:%s ' "$C" "$(cut -f3 <<<"$pick" | sed 's/^Tersimpan: //')" "$Z"; IFS= read -r arg </dev/tty; [[ "$arg" =~ ^[yY] ]] || return
    call POST /api/presets/delete "$(jq -nc --argjson id "$(cut -f2 <<<"$pick")" '{id:$id}')"
    if [ "$CODE" = 200 ]; then say "${G}Dihapus.${Z}"; else fail; fi
    wait_enter; return
  fi
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "$i" ] || return
  pick=$(sed -n "${n}p" <<<"$list")
  say "${Y}Private link, script + settings cloud phone ini akan diganti.${Z}"
  tty_fix; printf '%sLanjut? [y/N]:%s ' "$C" "$Z"; IFS= read -r arg </dev/tty; [[ "$arg" =~ ^[yY] ]] || return
  if [ "$(cut -f1 <<<"$pick")" = p ]; then arg=$(jq -nc --arg h "$h" --argjson id "$(cut -f2 <<<"$pick")" '{hwid:$h,preset_id:$id}')
  else arg=$(jq -nc --arg h "$h" --arg id "$(cut -f2 <<<"$pick")" '{hwid:$h,from_device:$id}'); fi
  call POST /api/presets/import "$arg"
  if [ "$CODE" = 200 ]; then say "${G}Diterapkan.${Z} Cloud phone ini menyesuaikan dalam ±1 menit."; else fail; fi
  wait_enter
}
# installed version label (v0.x) of a tool file, or "-" when it is missing or older than the labels
lbl_of(){ local v; v=$(sed -n "s/^$2=\"\(v[0-9][0-9.]*\)\"$/\1/p" "$1" 2>/dev/null | head -1); printf '%s' "${v:--}"; }
tool_ready(){ [ -f "$CODE616" ] || getfile "$RAW/code616.sh" "$CODE616" || { say 'Download failed'; read -r _ </dev/tty; return 1; }; }
# Does the installed rejoin tool have the Configuration / Start screens? (checked once per tool version)
CAPF="$DENG/.toolcaps2"   # new name: drops the old cached "no" left by the caps:2-only check
tool_new(){
  [ -f "$CODE616" ] || return 1
  local sum; sum=$(cksum < "$CODE616" 2>/dev/null)
  if [ "$(sed -n 1p "$CAPF" 2>/dev/null)" != "$sum" ]; then
    local ok=0
    timeout 10 bash "$CODE616" --caps </dev/null 2>/dev/null | grep -qE '^caps:([2-9]|[1-9][0-9]+)$' && ok=1   # caps 2 or newer
    printf '%s\n%s\n' "$sum" "$ok" > "$CAPF"
  fi
  [ "$(sed -n 2p "$CAPF" 2>/dev/null)" = 1 ]
}
update_all(){
  say 'Checking for updates...'
  tool_ready && DENG_TOP=1 bash "$CODE616" --update
  unset DENG_UPDATED; update_tools
  agent_start
}
menu(){
  local new
  while true; do
    root_wake >/dev/null 2>&1 </dev/null
    key_check >/dev/null 2>&1 </dev/null
    tool_ready >/dev/null 2>&1 </dev/null; new=0; tool_new && new=1
    tty_fix
    clear_screen
    logo
    say "          ${DIM}dengrejoin.com${Z}"
    rule
    info 'Account' "${W}$USERNAME"
    info 'Website' "$(web_line)"
    info 'Key' "$([ -n "$KEY_LEFT" ] && printf '%s' "${G}active${Z}, $KEY_LEFT left" || printf '%s' "${Y}none${Z} (use Bind key)")"
    info 'Version' "${W}Termux $(lbl_of "$CODE616" CODE616_LABEL)${Z} ${DIM}·${Z} ${W}Agent $(lbl_of "$AGENT" AGENT_LABEL)"
    rule
    if [ "$new" = 1 ]; then
      opt 1 'Configuration'
      opt 2 'Start'
      opt 3 'Bind key'
      opt 4 'Export'
      opt 5 'Import'
      opt 6 'Update'
      opt 7 "Open DENG when Termux starts: $(autostart_on && printf '%s' "${G}ON" || printf '%s' "${RB}OFF")"
      opt 8 'Log out'
      opt 0 'Exit'
      rule
      tty_fix; printf '%sSelect [0-8]:%s ' "$C" "$Z"; IFS= read -r c </dev/tty || exit 0
      case "$c" in
        1) key_wall || continue; DENG_TOP=1 bash "$CODE616" --config ;;
        2) key_wall || continue; DENG_TOP=1 bash "$CODE616" --start ;;
        3) bind_key ;;
        4) key_wall || continue; export_cfg ;;
        5) key_wall || continue; import_cfg ;;
        6) update_all ;;
        7) autostart_toggle ;;
        8) logout_ask ;;
        0) exit 0 ;;
        *) say 'Pick 0-8.'; sleep 1 ;;
      esac
    else
      opt 1 'Rejoin Tool'
      opt 2 'Bind key'
      opt 3 'Export'
      opt 4 'Import'
      opt 5 "Open DENG when Termux starts: $(autostart_on && printf '%s' "${G}ON" || printf '%s' "${RB}OFF")"
      opt 6 'Log out'
      opt 0 'Exit'
      rule
      tty_fix; printf '%sSelect [0-6]:%s ' "$C" "$Z"; IFS= read -r c </dev/tty || exit 0
      case "$c" in
        1) key_wall || continue; tool_ready || continue; bash "$CODE616" ;;
        2) bind_key ;;
        3) key_wall || continue; export_cfg ;;
        4) key_wall || continue; import_cfg ;;
        5) autostart_toggle ;;
        6) logout_ask ;;
        0) exit 0 ;;
        *) say 'Pick 0-6.'; sleep 1 ;;
      esac
    fi
  done
}
kb_fix   # first: on Samsung-type keyboards typing (username, password, key) does not reach Termux without it
update_tools
gate
[ -f "$NOAUTO" ] || autostart_install   # keeps the Termux hook current (it also carries the Auto Start marker)
agent_start
agent_keepalive   # keep the agent alive and self-heal from a bad release, without anyone reopening DENG
auto_run
menu
