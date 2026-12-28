#!/usr/bin/env bash
# "Perbaiki jendela" with the agent's real code (win_fix, door_inject, door_build): updates in place, never uninstalls.
A="${1:-$(dirname "$0")/../deng-agent.sh}"; T=$(mktemp -d); export HOME=$T T; mkdir -p "$T/.code616" "$T/.deng-rejoin/door/inj" "$T/.deng-rejoin/door/orig" "$T/bin"
D=$T/.deng-rejoin/door; P=com.moons.litesd; export P D; F=0
mk(){ python3 -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("assets/natives_sec_blob.dat",sys.argv[2])
z.writestr("AndroidManifest.xml", b"...com.applisto.appcloner.originalTheme...")' "$@"; }
mk "$T/app1.apk" patched; mk "$T/app2.apk" clean; mk "$D/orig/$P.apk" clean; echo k > "$D/deng.jks"; echo "$T/app1.apk" > "$D/inj/$P"; echo "$T/app1.apk" > "$T/cur"
st=$T/data/$P/files/appData/LocalStorage; mkdir -p "$st"; echo '{"Username":"Bob_1"}' > "$st/appStorage.json"
cat > "$T/bin/su" <<'S'
#!/usr/bin/env bash
c="$2"; echo "$c" | tr '\n' ' ' | cut -c1-300 >> "$T/su.log"
case "$c" in *"pm uninstall"*) rm -f "$T/data/$P/files/appData/LocalStorage/appStorage.json"; echo gone > "$T/cur";;
 *"pm install"*) if [ -f "$T/refuse" ]; then echo "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"; else echo "$T/app2.apk" > "$T/cur"; echo Success; fi;;
 *"pm list packages"*) echo "package:$P";; *getprop*sdk*) echo 29;; *"pm path"*) echo "package:$(cat "$T/cur")";; *pidof*) echo 77;;
 *) bash -c "${c//\/data\/data/$T/data}" 2>/dev/null;; esac
S
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/keytool"
printf '#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do [ "$1" = --out ] && echo signed > "$2"; shift; done\n' > "$T/bin/apksigner"
printf '#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && echo "import sys; open(sys.argv[2],\\"w\\").write(\\"x\\"); open(\\"$T/args\\",\\"w\\").write(sys.argv[6])" > "$2"; shift; done\n' > "$T/bin/curl"
chmod +x "$T"/bin/*; export PATH="$T/bin:$PATH"
head -n $(( $(grep -n '^loop(){' "$A" | cut -d: -f1) - 1 )) "$A" > "$T/a.sh"; . "$T/a.sh" >/dev/null 2>&1 </dev/null
load_apps; bank_live(){ echo bank >> "$T/ev"; }; want_url(){ echo roblox://x; }; rejoin_one(){ echo rejoin >> "$T/ev"; }; sleep(){ :; }
ok(){ if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; F=1; fi; }
who(){ jq -r .Username "$st/appStorage.json" 2>/dev/null || echo NONE; }; un(){ grep -c 'pm uninstall' "$T/su.log"; }; btn(){ win_bad "$P" && echo show || echo hide; }
: > "$T/su.log"; : > "$T/ev"; ok "button shows" "$(btn)" show
: > "$T/refuse"; o=$(win_fix "$P" 2>"$T/err"); ok "Android refuses: error, nothing changed" "$? $(un) $(who) $(cat "$T/cur") $(btn)" "1 0 Bob_1 $T/app1.apk show"
rm -f "$T/refuse"; : > "$T/ev"; o=$(win_fix "$P" 2>>"$T/err"); ok "fixed: no uninstall, still signed in, button gone" "$? $(un) $(who) $(btn)" "0 0 Bob_1 hide"
ok "account saved first, then back in the game" "$(tr '\n' ' ' < "$T/ev")" "bank rejoin "; ok "floating off (neutered) in the new build" "$(cat "$T/args")" off
# v1.8.2: once the website says so (.wk -> .winkeep), a clone fixed before is due again and gets floating exactly as cloned
ok "without the website's go: nothing more to do" "$(btn) $(inj_rev)" "hide 3"
echo 1 > "$BASE/.winkeep"; ok "with it: the fixed clone is due again" "$(btn) $(inj_rev)" "show 4"
cat > "$T/bin/curl" <<C
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && echo 'import sys; open(sys.argv[2],"w").write("x"); open("$T/args","w").write(sys.argv[6]); open("$T/src","w").write(open(sys.argv[1],"rb").read().hex()[:8])  # REFLOATED' > "\$2"; shift; done
C
: > "$T/ev"; o=$(win_fix "$P" 2>>"$T/err"); ok "rebuilt in place with floating kept as cloned" "$? $(un) $(who) $(btn) $(cat "$T/args") $(cat "$D/inj/$P.rev")" "0 0 Bob_1 hide keep 4"
printf '#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && echo "import sys" > "$2"; shift; done\n' > "$T/bin/curl"; echo 3 > "$D/inj/$P.rev"
o=$(win_fix "$P" 2>>"$T/err"); ok "an old copy of the build tool is never used for it" "$? $(btn)" "1 show"
# v1.8.4: a clone that carries DENG's build but whose clean original and mark are gone (the owner's litesd) is found and repaired as installed
python3 -c 'import sys,zipfile
z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("assets/natives_sec_blob.dat","patched"); z.writestr("classes7.dex", b"..Lcom/moons/core/InitProvider;.."); z.writestr("AndroidManifest.xml", b"x")' "$T/app3.apk"
echo "$T/app3.apk" > "$T/cur"; rm -f "$D/orig/$P.apk" "$D/orig/$P.ok" "$D/inj/$P" "$D/inj/$P.rev" "$D/inj/$P.pat" "$D/inj/$P.win"
ok "no clean original, DENG's build inside: needs the repair" "$(btn)" show
rm -f "$BASE/.winkeep"; ok "not without the website's go" "$(btn)" hide; echo 1 > "$BASE/.winkeep"
cat > "$T/bin/curl" <<C
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && echo 'import sys; open(sys.argv[2],"w").write("x"); open("$T/args","w").write(sys.argv[6]); print("REFLOATED x")' > "\$2"; shift; done
C
: > "$T/ev"; o=$(win_fix "$P" 2>>"$T/err"); ok "repaired in place: no uninstall, still signed in, done" "$? $(un) $(who) $(btn) $(cat "$T/args") $(cat "$D/inj/$P.rev")" "0 0 Bob_1 hide keep 4"
ok "the pulled apk is not kept as a clean original" "$(ls "$D/orig/" | grep -c "$P.apk")" 0
echo "$T/app3.apk" > "$T/cur"; rm -f "$D/inj/$P" "$D/inj/$P.rev" "$D/inj/$P.pat"
printf '#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && echo "import sys; print(\\"REFLOATED NOTHING_TO_REFLOAT\\"); print(\\"NOTHING_TO_REFLOAT\\"); sys.exit(3)" > "$2"; shift; done\n' > "$T/bin/curl"
o=$(win_fix "$P" 2>>"$T/err"); ok "nothing to repair: marked done, not installed again" "$? $(btn) $(cat "$T/cur")" "0 hide $T/app3.apk"; rm -f "$BASE/.winkeep"
# v1.8.5: Android 13 and newer follow the same rule once the website says keep; Android 12 never does
vk(){ ANDROID_SDK=$1; win_keep && echo keep || echo no; }
echo 1 > "$BASE/.winkeep"; ok "keep by version (10, 12, 12L, 13, 15)" "$(vk 29) $(vk 31) $(vk 32) $(vk 33) $(vk 35)" "keep no no keep keep"
rm -f "$BASE/.winkeep"; ok "no keep without the website's go" "$(vk 29) $(vk 34)" "no no"
rm -f "$D/inj/$P.rev" "$D/inj/$P.win"; mk "$D/orig/$P.apk" clean; echo "$T/app1.apk" > "$D/inj/$P"
ANDROID_SDK=34; ok "Android 14 without the go: clone left alone" "$(btn)" hide; echo 1 > "$BASE/.winkeep"; ok "Android 14 with the go: due for the keep build" "$(btn)" show
ANDROID_SDK=31; ok "Android 12: untouched by this" "$(btn) $(inj_rev)" "hide $INJECTOR_REV"; ANDROID_SDK=; rm -f "$BASE/.winkeep"
ok "no strict-mode errors" "$(grep -c 'unbound\|integer expression' "$T/err")" 0; [ $F = 0 ] || tail -5 "$T/err" "$T/.deng-rejoin/agent.log"
exit $F
