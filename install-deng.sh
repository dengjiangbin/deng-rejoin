#!/data/data/com.termux/files/usr/bin/bash
# One-time Termux setup so you can launch everything with:  start deng
# Optional: a setup code from the website signs this cloud phone in automatically:
#   curl -fsSL .../install-deng.sh | bash -s -- CODE
set -u
SETUP_CODE="${1:-}"
SERVER="https://deng-rejoin.discloud.dev"
RAW="https://raw.githubusercontent.com/dengjiangbin/deng-rejoin/main"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
BIN="$PREFIX/bin"
DENG="$HOME/.deng"
mkdir -p "$DENG"

# colors only on a real terminal
if [ -t 1 ]; then Y=$'\033[33m'; G=$'\033[32m'; R=$'\033[31m'; D=$'\033[2m'; B=$'\033[1m'; Z=$'\033[0m'; else Y=; G=; R=; D=; B=; Z=; fi

RED=$'\033[1;31m'
banner(){
  printf '\n'
  printf '%b\n' ' \033[1;91m██████\033[0;31m╗ \033[1;91m███████\033[0;31m╗\033[1;91m███\033[0;31m╗   \033[1;91m██\033[0;31m╗ \033[1;91m██████\033[0;31m╗\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m╔══\033[1;91m██\033[0;31m╗\033[1;91m██\033[0;31m╔════╝\033[1;91m████\033[0;31m╗  \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m╔════╝\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m║  \033[1;91m██\033[0;31m║\033[1;91m█████\033[0;31m╗  \033[1;91m██\033[0;31m╔\033[1;91m██\033[0;31m╗ \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m║  \033[1;91m███\033[0;31m╗\033[0m'
  printf '%b\n' ' \033[1;91m██\033[0;31m║  \033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m╔══╝  \033[1;91m██\033[0;31m║╚\033[1;91m██\033[0;31m╗\033[1;91m██\033[0;31m║\033[1;91m██\033[0;31m║   \033[1;91m██\033[0;31m║\033[0m'
  printf '%b\n' ' \033[1;91m██████\033[0;31m╔╝\033[1;91m███████\033[0;31m╗\033[1;91m██\033[0;31m║ ╚\033[1;91m████\033[0;31m║╚\033[1;91m██████\033[0;31m╔╝\033[0m'
  printf '%b\n' ' \033[0;31m╚═════╝ ╚══════╝╚═╝  ╚═══╝ ╚═════╝\033[0m'
  printf '%b\n' '\033[1;91m        R  E  J  O  I  N\033[0m'
  printf '  %sMenyiapkan cloud phone kamu…%s\n\n' "$D" "$Z"
}

# run a command while showing a spinner + elapsed seconds, then ✓ or ✗
step(){
  local label=$1; shift
  "$@" >/dev/null 2>&1 &
  local pid=$! start=$SECONDS i=0 sp='|/-\'
  [ -t 1 ] && printf '\033[?25l'
  exec 9<> <(:) 2>/dev/null   # a bash-builtin delay source: 'pkg upgrade' swaps coreutils mid-run, so the external
  while kill -0 "$pid" 2>/dev/null; do   # 'sleep' briefly vanishes and spammed "sleep: No such file or directory"
    printf '\r  %s%s%s %-30s %ss ' "$Y" "${sp:i++%4:1}" "$Z" "$label" "$((SECONDS-start))"
    read -rt 0.2 -u 9 _ 2>/dev/null || sleep 0.2 2>/dev/null || :
  done
  wait "$pid"; local rc=$?
  if [ "$rc" = 0 ]; then printf '\r  %s✓%s %-30s %s%ss%s   \n' "$G" "$Z" "$label" "$D" "$((SECONDS-start))" "$Z"
  else printf '\r  %s✗%s %-30s %sgagal%s   \n' "$R" "$Z" "$label" "$R" "$Z"; fi
  [ -t 1 ] && printf '\033[?25h'
  return "$rc"
}

export DEBIAN_FRONTEND=noninteractive
CONF='-o Dpkg::Options::=--force-confold'

LOG="$DENG/install.log"; : > "$LOG"
need_ok(){ local p; for p in curl jq stat openssl gzip; do command -v "$p" >/dev/null 2>&1 || return 1; done; curl --version >/dev/null 2>&1; }
apt_do(){ echo "\$ $*" >> "$LOG"; "$@" >> "$LOG" 2>&1 </dev/null; }
# a finished apt list download means the mirror works
apt_upd(){ local n; n=$(wc -l < "$LOG"); apt_do apt-get update -y -o Acquire::Retries=3 -o Acquire::http::Timeout=20
  ! tail -n +$((n+1)) "$LOG" | grep -qE '^(E:|Err:)'; }   # judged by THIS run's output only
# known-good Termux main mirrors (Asia first); one is used only when the current one fails
MIRRORS="https://packages-cf.termux.dev/apt/termux-main https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main https://mirror.nyist.edu.cn/termux/apt/termux-main https://grimler.se/termux/termux-main https://mirror.mwt.me/termux/main https://packages.termux.dev/apt/termux-main"
fix_apt(){   # everything that leaves apt broken on a cloud phone, safe to run any time
  pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1 || \
    rm -f "$PREFIX/var/lib/dpkg/lock" "$PREFIX/var/lib/dpkg/lock-frontend" "$PREFIX/var/lib/apt/lists/lock" "$PREFIX/var/cache/apt/archives/lock"
  apt_do dpkg --configure -a $CONF
  apt_do apt-get -f install -y $CONF
}
use_mirror(){ mkdir -p "$PREFIX/etc/apt"; printf 'deb %s stable main\n' "$1" > "$PREFIX/etc/apt/sources.list"
  echo "# mirror -> $1" >> "$LOG"; }
update_repos(){ fix_apt; apt_upd && return 0
  local m; cp -f "$PREFIX/etc/apt/sources.list" "$DENG/sources.list.bak" 2>/dev/null
  for m in $MIRRORS; do curl -fsI -m 12 "$m/dists/stable/Release" >/dev/null 2>&1 || { echo "# unreachable $m" >> "$LOG"; continue; }
    use_mirror "$m"; apt_upd && return 0; done
  [ -f "$DENG/sources.list.bak" ] && cp -f "$DENG/sources.list.bak" "$PREFIX/etc/apt/sources.list"   # none worked: leave it as it was
  return 0; }   # carry on: the tools may already be there
install_pkgs(){ need_ok && return 0
  apt_do apt-get install -y $CONF curl jq coreutils openssl-tool gzip; need_ok && return 0
  fix_apt; apt_do apt-get install -y $CONF curl jq coreutils openssl-tool gzip; need_ok && return 0
  # old phones: bring every installed package up first (libraries out of step break curl and jq)
  apt_do apt-get upgrade -y $CONF; apt_do apt-get install -y $CONF curl jq coreutils openssl-tool gzip; need_ok && return 0
  local p; for p in curl:curl jq:jq stat:coreutils openssl:openssl-tool gzip:gzip; do
    command -v "${p%%:*}" >/dev/null 2>&1 || apt_do apt-get install -y --reinstall $CONF "${p##*:}"; done
  curl_ok; need_ok; }
# Old Termux: installing curl can update curl but leave its libraries (libssh2, openssl…) old,
# so curl stops running ("cannot locate symbol"). Bring those libraries up too, then the rest if needed.
curl_ok(){ curl --version >/dev/null 2>&1 && return 0
  yes | pkg install -y $CONF curl libcurl libssh2 openssl libnghttp2 libnghttp3 c-ares zlib ca-certificates >/dev/null 2>&1
  curl --version >/dev/null 2>&1 && return 0
  yes | pkg upgrade -y $CONF >/dev/null 2>&1
  curl --version >/dev/null 2>&1; }
# Each file: GitHub first, then the same file served by the website, a few tries each.
# Only a real script is kept (never an error page); the last error is kept to show the user.
MIRROR="https://dengrejoin.com/dl"
fetch(){ local u t
  for u in "$RAW/$1" "$MIRROR/$1"; do
    for t in 1 2 3; do
      if curl -fsSL --connect-timeout 15 -m 90 "$u?t=$(date +%s)" -o "$2.tmp" 2>"$DENG/.dlerr" && [ -s "$2.tmp" ] && head -c 2 "$2.tmp" | grep -q '#!'; then
        mv -f "$2.tmp" "$2" && chmod +x "$2" && return 0; fi
      sleep $((t*2))
    done
  done
  rm -f "$2.tmp"; return 1; }
get_tools(){ fetch deng-launch.sh "$DENG/deng-launch.sh" && fetch code616.sh "$HOME/code616.sh" && fetch deng-agent.sh "$HOME/deng-agent.sh"; }

banner
step 'Memperbarui repositori' update_repos
if ! step 'Memasang paket' install_pkgs; then
  miss=''; for p in curl jq stat openssl gzip; do command -v "$p" >/dev/null 2>&1 || miss="$miss $p"; done
  printf '\n  %sBeberapa paket gagal dipasang:%s%s\n' "$R" "$Z" "${miss:- curl rusak}"
  grep -E '^(E:|Err:|dpkg: error)' "$LOG" | tail -n 3 | sed 's/^/    /'
  printf '\n  Perbaikan pasti (jalankan satu per satu, lalu ulangi perintah pasang):\n'
  printf '    %stermux-change-repo%s   (pilih Main repository, lalu mirror mana saja)\n' "$B" "$Z"
  printf '    %syes | pkg upgrade%s\n' "$B" "$Z"
  printf '    %spkg install -y curl jq coreutils openssl-tool gzip%s\n' "$B" "$Z"
  printf '  Masih gagal? Pasang ulang Termux dari F-Droid/GitHub (bukan Play Store). Log: %s\n\n' "$LOG"
  exit 1
fi
if ! step 'Mengunduh DENG tools' get_tools; then
  why=$(tail -1 "$DENG/.dlerr" 2>/dev/null)
  printf '\n  %sGagal mengunduh DENG tools.%s\n' "$R" "$Z"
  [ -n "$why" ] && printf '  %s%s%s\n' "$D" "$why" "$Z"
  if ! curl --version >/dev/null 2>&1; then printf '  curl rusak setelah update. Jalankan: %spkg upgrade -y%s lalu ulangi.\n\n' "$B" "$Z"
  else printf '  Cek internet cloud phone ini, lalu jalankan perintah pasang sekali lagi.\n\n'; fi
  exit 1
fi

# install the `start` command so `start deng` works
cat > "$BIN/start" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
case "\${1:-}" in
  deng) exec bash "$DENG/deng-launch.sh" "\${@:2}" ;;
  *) echo 'usage: start deng' ;;
esac
EOF
chmod +x "$BIN/start"
printf '  %s✓%s %-30s\n' "$G" "$Z" 'Memasang perintah start deng'

# open DENG automatically whenever Termux starts (turn off in the DENG menu)
bash "$DENG/deng-launch.sh" --autostart-install >/dev/null 2>&1 || true

# sign in with the website's setup code: no username/password needed
if [ -n "$SETUP_CODE" ]; then
  redeem(){ out=$(curl -sS -m 20 -w '\n%{http_code}' -X POST -H 'Content-Type: application/json' \
        --data-binary "{\"code\":\"$(printf '%s' "$SETUP_CODE" | tr -cd 'A-Za-z0-9')\"}" "$SERVER/api/setup-code/redeem" 2>/dev/null) || out=$'\n000'
    code=${out##*$'\n'}; body=${out%$'\n'*}; [ "$code" = 200 ]; }
  step 'Masuk ke akun' redeem
  if [ "${code:-}" = 200 ]; then
    tok=$(printf '%s' "$body" | jq -r '.token // empty')
    ( umask 077; printf '%s' "$tok" > "$DENG/auth"; printf '%s' "$SERVER" > "$DENG/server" )
    printf '    %smasuk sebagai %s%s\n' "$D" "$(printf '%s' "$body" | jq -r '.user.username')" "$Z"
  else
    printf '    %s%s. Bisa juga login pakai username dan password nanti.%s\n' "$D" "$(printf '%s' "${body:-}" | jq -r '.error // "server tidak terjangkau"' 2>/dev/null)" "$Z"
  fi
fi

printf '\n  %s%s✓ Siap!%s DENG terbuka sendiri setiap Termux dibuka.\n' "$B" "$G" "$Z"
printf '  %sAtau jalankan kapan saja:%s start deng\n\n' "$D" "$Z"
# open it right away when run from a Termux window
if [ -e /dev/tty ] && { : < /dev/tty; } 2>/dev/null; then
  export DENG_AUTO_DONE=1
  exec bash "$DENG/deng-launch.sh" < /dev/tty
fi
