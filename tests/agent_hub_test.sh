#!/bin/bash
set -u; A=/home/claude/deng-tool-rejoin/deng-agent.sh; T=$(mktemp -d); BASE=$T; mkdir -p "$T/sd/Arceus X/Autoexec" "$T/sd/Arceus X/Script Hub"
eval "$(sed -n '/^arx_hubs()/,/^  printf .*sort -u > "\$K"; return 0; }/p' "$A")"; eval "$(grep -E '^script_ok\(\)' "$A")"
root(){ bash -c "$1"; }; ARX_AUTO="$T/sd/Arceus X/Autoexec"; arx_autos(){ printf '%s\n' "$ARX_AUTO"; }; script_dirs(){ printf '%s\n' "$ARX_AUTO"; }
H="$T/sd/Arceus X/Script Hub"; for n in chloex lynx deng_evp mine code616_hb; do echo x > "$H/$n.lua"; done; echo x > "$ARX_AUTO/lynx.lua"
printf '[12-28 23:39:47] ↓ script lynx\n[12-28 23:40:24] ↓ script chloex\n[x] ↑ script old.one\n' > "$T/agent.log"; echo x > "$H/old.one.lua"
ok=0; bad=0; t(){ if [ "$2" = "$3" ]; then ok=$((ok+1)); else bad=$((bad+1)); echo "FAIL $1: got [$2] want [$3]"; fi; }
hub_tidy "$(printf 'lynx\ndeng_evp\n')"
t 'removed earlier, copy gone' "$(ls "$H" | tr '\n' ' ')" 'code616_hb.lua deng_evp.lua lynx.lua mine.lua '
t 'known = what is there now' "$(tr '\n' ' ' < "$T/scr.known")" 'deng_evp lynx '
hub_tidy "$(printf 'lynx\n')"; t 'a script removed later' "$(ls "$H" | tr '\n' ' ')" 'code616_hb.lua lynx.lua mine.lua '
hub_tidy "$(printf 'lynx\n')"; t 'nothing more' "$(ls "$H" | tr '\n' ' ')" 'code616_hb.lua lynx.lua mine.lua '
echo x > "$ARX_AUTO/lynx.lua"; remove_script lynx; t 'Remove takes both copies' "$(ls "$H"; ls "$ARX_AUTO" | wc -l)" "$(printf 'code616_hb.lua\nmine.lua\n0')"
hub_tidy ""; t 'empty list keeps the member files' "$(ls "$H" | tr '\n' ' ')" 'code616_hb.lua mine.lua '
echo "hub: $ok pass, $bad fail"; rm -rf "$T"; [ "$bad" = 0 ]
