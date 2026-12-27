#!/usr/bin/env bash
# Every number in the tool's Settings menu can be changed.  usage: tool_menu_test.sh <unpacked tool file>
# (v0.6.1 closed itself: ask() had its own "v", so the answer never reached set_number.)
set -u; T=$(mktemp -d); trap 'rm -r "$T"' EXIT; bad=0
for f in tty_fix ask number set_number; do sed -nE "/^$f\(\) \{.*\}\$/p;/^$f\(\) \{([^}]*|.*[^}])\$/,/^\}/p" "$1"; done > "$T/lib"
. "$T/lib"; tty_fix(){ :; }; line(){ :; }; save_config(){ :; }
c(){ DELAY=1; set_number DELAY 0 3600 <<<"$1" >/dev/null; [ "$DELAY" = "$2" ] && echo "ok [$1]" || { echo "FAIL [$1] -> $DELAY"; bad=1; }; }
c 45 45; c 08 8; c 9999 1; c abc 1; c '' 1; exit $bad
