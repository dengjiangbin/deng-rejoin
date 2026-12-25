#!/usr/bin/env python3
# DENG on-phone clone injector.
# Turns an installed Roblox clone APK into a provider-injected clone WITHOUT recompiling resources
# (appcloner clones carry a custom "ac" resource type that aapt2 cannot rebuild). It only:
#   1) patches the binary AndroidManifest to add our Door provider (authority = <pkg>.coreinit) by SURGICALLY
#      appending to the string pool + splicing in a <provider> tag chunk — the resource map and every other
#      byte stay IDENTICAL (no pyaxml/aapt round-trip, which shredded the resource map and broke android:theme),
#   2) adds our generic classes6.dex (the Door provider),
#   3) repacks by COPYING every other entry's raw bytes unchanged (resources.arsc stays stored),
#   4) 4-byte aligns stored entries (what zipalign does; needed for resources.arsc on Android 30+).
# Output is an UNSIGNED, aligned APK. Signing is done by the caller (apksigner on-phone / uber here).
#
# Usage: dengject.py <in.apk> <out.apk> <classes6.dex> <package_name>
import sys, zipfile, struct, io

def _enc_len_utf8(n):
    # aapt UTF-8 length varint: >0x7f -> 2 bytes with high bit on the first
    if n > 0x7f:
        return bytes([((n >> 8) | 0x80) & 0xff, n & 0xff])
    return bytes([n & 0x7f])

def patch_manifest(raw, pkg):
    # Surgical binary-AXML edit. We ONLY: append 2 value strings to the string pool, and splice a
    # <provider> START_TAG+END_TAG right before </application>. Everything else (resource map, every
    # existing tag/attribute, resources.arsc references) is byte-for-byte untouched. This avoids the
    # pyaxml to_xml()/from_xml() round-trip, which rebuilt the string pool + resource map wrong (the map
    # grew 66 -> 334 entries, first entries 0x0), so android:theme no longer resolved on-device and every
    # AppCompat activity crashed with "You need to use a Theme.AppCompat theme (or descendant)".
    ANDROID_URI = "http://schemas.android.com/apk/res/android"
    if struct.unpack('<H', raw[0:2])[0] != 0x0003:
        raise SystemExit("not a binary AXML")
    sp_off = 8
    t, hs, sp_size = struct.unpack('<HHI', raw[sp_off:sp_off+8])
    if t != 0x0001:
        raise SystemExit("expected string pool first")
    scount, sstyle, flags, strStart, styStart = struct.unpack('<IIIII', raw[sp_off+8:sp_off+28])
    if sstyle != 0:
        raise SystemExit("manifest has styles — unsupported")
    utf8 = bool(flags & 0x100)   # UTF8_FLAG: set → UTF-8 strings, clear → UTF-16LE strings (both supported)
    offs = list(struct.unpack('<%dI' % scount, raw[sp_off+28:sp_off+28+4*scount]))
    data_region = raw[sp_off+strStart:sp_off+sp_size]

    def read_str(i):
        p = offs[i]
        if utf8:
            n16 = data_region[p]; q = p + 1
            if n16 & 0x80: n16 = ((n16 & 0x7f) << 8) | data_region[q]; q += 1
            n8 = data_region[q]; q += 1
            if n8 & 0x80: n8 = ((n8 & 0x7f) << 8) | data_region[q]; q += 1
            return data_region[q:q+n8].decode('utf-8', 'replace')
        # UTF-16LE: u16 char-count (high bit 0x8000 → 2×u16 for large), then UTF-16LE chars, then u16 NUL
        c = struct.unpack('<H', data_region[p:p+2])[0]; q = p + 2
        if c & 0x8000: c = ((c & 0x7fff) << 16) | struct.unpack('<H', data_region[q:q+2])[0]; q += 2
        return data_region[q:q+2*c].decode('utf-16-le', 'replace')

    strings = [read_str(i) for i in range(scount)]
    def find(s):
        try: return strings.index(s)
        except ValueError: return -1
    i_provider, i_name, i_auth, i_android = find("provider"), find("name"), find("authorities"), find(ANDROID_URI)
    for nm, iv in [("provider", i_provider), ("name", i_name), ("authorities", i_auth), ("android-uri", i_android)]:
        if iv < 0:
            raise SystemExit("required string not in pool: " + nm)

    val1 = "com.moons.core.InitProvider"; val2 = pkg + ".coreinit"   # neutral names: blend in, don't reveal the technique
    if val1 in strings:
        return None  # already injected

    # --- rebuild string pool with the 2 value strings appended (in the pool's own encoding) ---
    def enc_entry(s):
        if utf8:
            b = s.encode('utf-8'); nchar = len(s.encode('utf-16-le')) // 2   # char-count = UTF-16 code units
            return _enc_len_utf8(nchar) + _enc_len_utf8(len(b)) + b + b"\x00"
        u = s.encode('utf-16-le')                                            # our values are short & ASCII (<0x8000)
        return struct.pack('<H', len(u) // 2) + u + b"\x00\x00"
    new_entries = b""; new_offsets = []; cur = len(data_region)
    for s in (val1, val2):
        new_offsets.append(cur)
        ent = enc_entry(s)
        new_entries += ent; cur += len(ent)
    i_val1, i_val2 = scount, scount + 1
    new_scount = scount + 2
    new_strStart = 28 + 4 * new_scount
    body = struct.pack('<IIIII', new_scount, 0, flags, new_strStart, 0)
    body += struct.pack('<%dI' % new_scount, *(offs + new_offsets))
    body += data_region + new_entries
    body += b"\x00" * ((4 - (len(body) + 8) % 4) % 4)
    new_sp = struct.pack('<HHI', 0x0001, 28, 8 + len(body)) + body

    # --- build <provider> START_TAG + END_TAG (attrs sorted by android attr id: name < authorities) ---
    def start_tag(name_idx, attrs):
        hdr = struct.pack('<HHI', 0x0102, 16, 36 + 20*len(attrs))
        node = struct.pack('<II', 0, 0xffffffff)
        ext = struct.pack('<IIHHHHHH', 0xffffffff, name_idx, 20, 20, len(attrs), 0, 0, 0)
        ab = b"".join(struct.pack('<IIIHBBI', ns, nm, vs, 8, 0, 0x03, vs) for ns, nm, vs in attrs)
        return hdr + node + ext + ab
    def end_tag(name_idx):
        return struct.pack('<HHIIIII', 0x0103, 16, 24, 0, 0xffffffff, 0xffffffff, name_idx)
    prov = start_tag(i_provider, [(i_android, i_name, i_val1), (i_android, i_auth, i_val2)]) + end_tag(i_provider)

    # --- locate </application> and splice provider before it ---
    pos = sp_off + sp_size
    i_application = find("application")
    app_depth = None; depth = 0; insert_at = None
    while pos + 8 <= len(raw):
        ct, chs, csz = struct.unpack('<HHI', raw[pos:pos+8])
        if ct == 0x0102:
            nm = struct.unpack('<I', raw[pos+20:pos+24])[0]; depth += 1
            if nm == i_application and app_depth is None: app_depth = depth
        elif ct == 0x0103:
            nm = struct.unpack('<I', raw[pos+20:pos+24])[0]
            if app_depth is not None and depth == app_depth and nm == i_application:
                insert_at = pos; break
            depth -= 1
        if csz <= 0: break
        pos += csz
    if insert_at is None:
        raise SystemExit("could not locate </application>")

    after_pool = raw[sp_off+sp_size:]
    rel = insert_at - (sp_off + sp_size)
    out = raw[:sp_off] + new_sp + after_pool[:rel] + prov + after_pool[rel:]
    out = out[:4] + struct.pack('<I', len(out)) + out[8:]   # fix file-header total size
    return out

def raw_entries(path):
    # yield (zinfo, raw_bytes_as_stored_or_deflated, compress_type) by reading local headers directly,
    # so compressed entries are copied verbatim with no re-(de)compression.
    zf = zipfile.ZipFile(path)
    out = []
    with open(path, "rb") as f:
        for zi in zf.infolist():
            f.seek(zi.header_offset)
            lh = f.read(30)
            if lh[:4] != b"PK\x03\x04":
                raise SystemExit("bad local header for " + zi.filename)
            n_len = struct.unpack("<H", lh[26:28])[0]
            e_len = struct.unpack("<H", lh[28:30])[0]
            f.seek(zi.header_offset + 30 + n_len + e_len)
            data = f.read(zi.compress_size)
            out.append((zi, data))
    return out

# Neuter AppCloner's "Floating app" feature — the SAME result as unticking "Floating app" in AppCloner. FloatingApp's
# relayout hook (FloatingApp$2.invoke) does a bad cast on Android 12 ("Integer cannot be cast to WindowManager$LayoutParams")
# and kills the clone ~100 ms after the splash. In a plain classesN.dex, AppCloner's DefaultProvider gates the whole floating
# block on a boolean read from CloneSettings("floatingApp"):
#     const-string vR, "floatingApp" … booleanValue → vR ;  if-eqz vR, :cond_off   ; <floating block> ; :cond_off <rest>
# We flip that gate from `if-eqz vR, :cond_off` (4 bytes: 38 RR off) to an unconditional `goto/16 :cond_off` (29 00 off) —
# same length, same target — so the floating block is always skipped and the code continues exactly down the "floating off"
# path (NOT via the catch handler, which skips later setup and regressed the splash's AppCompat theme). In-place edit;
# only the dex header checksum/signature are recomputed.
def _uleb(b, p):
    r = s = 0
    while True:
        x = b[p]; p += 1; r |= (x & 0x7f) << s
        if x < 0x80: return r, p
        s += 7
def _dex_string_index(data, target):
    size = struct.unpack('<I', data[56:60])[0]
    off  = struct.unpack('<I', data[60:64])[0]
    tb = target.encode('utf-8')
    for i in range(size):
        so = struct.unpack('<I', data[off+i*4:off+i*4+4])[0]
        _, p = _uleb(data, so)                 # skip the utf16 length prefix
        end = data.index(b'\x00', p)
        if data[p:end] == tb:
            return i
    return -1
def defloat_dex(data):
    import hashlib, zlib as _zlib
    idx = _dex_string_index(data, "floatingApp")
    if idx < 0:
        return None                            # this dex doesn't carry the floating setting — nothing to do
    # const-string vR, "floatingApp" = 1A RR <idx u16 le>; find it (any register), then the matching if-eqz vR gate
    tail = struct.pack('<H', idx)
    pos = -1
    for cand in range(len(data) - 4):
        if data[cand] == 0x1A and data[cand+2:cand+4] == tail:
            pos = cand; reg = data[cand+1]; break
    if pos < 0:
        return None
    gate = bytes([0x38, reg])                  # if-eqz vR
    j = data.find(gate, pos, pos + 96)
    if j < 0:
        return None
    b = bytearray(data)
    b[j] = 0x29; b[j+1] = 0x00                  # -> goto/16 (same 16-bit offset follows, untouched)
    # dex header: signature[20] @12 = sha1(bytes[32:]); checksum u4 @8 = adler32(bytes[12:]) — order matters (sig first)
    b[12:32] = hashlib.sha1(bytes(b[32:])).digest()
    b[8:12] = struct.pack('<I', _zlib.adler32(bytes(b[12:])) & 0xffffffff)
    return bytes(b)

# ---- HOOK MODE: run the Door from INSIDE Roblox's own AppAssetsContentProvider.onCreate, so the manifest is NEVER
# touched (stays byte-identical to the original — no added <provider>, no new authority). We disassemble the one dex
# that holds that class, splice a 3-line call into onCreate, reassemble it, and append our helper dex (the static run()).
HOST_CLASS = "AppAssetsContentProvider"           # Roblox's own early content provider (onCreate runs before login)
HOOK_CLASS = "com.moons.core.InitProvider"        # our helper (in the appended dex); static run(Context) installs the cookie
import re as _re, os as _os, subprocess as _sub

def _assets_dex_name(in_apk):
    with zipfile.ZipFile(in_apk) as z:
        for n in z.namelist():
            if n == "classes.dex" or (n.startswith("classes") and n.endswith(".dex") and n[7:-4].isdigit()):
                if HOST_CLASS.encode() in z.read(n):
                    return n
    return None

def _hook_smali(text):
    # inject the call right after the method's `.registers N` line (N>=2 so v0 is a free local). Keep the body as-is.
    cls = _re.search(r'^\.class[^\n]*\s(L[^\s;]+;)\s*$', text, _re.M)
    cm = _re.search(r'(\.method public onCreate\(\)Z\n\s*\.registers (\d+)\n)', text)
    if not cls or not cm or int(cm.group(2)) < 2:
        return None
    call = ("\n    invoke-virtual {p0}, %s->getContext()Landroid/content/Context;\n\n"
            "    move-result-object v0\n\n"
            "    invoke-static {v0}, L%s;->run(Landroid/content/Context;)V\n\n"
            % (cls.group(1), HOOK_CLASS.replace('.', '/')))
    return text[:cm.end()] + call + text[cm.end():]

def _patch_assets_dex(dex_bytes, tools_dir, work):
    """Disassemble the dex, hook onCreate, reassemble. Returns new dex bytes, or None if the shape is unexpected."""
    bak = _os.path.join(tools_dir, "baksmali.jar"); sm = _os.path.join(tools_dir, "smali.jar")
    din = _os.path.join(work, "host.dex"); open(din, "wb").write(dex_bytes)
    smdir = _os.path.join(work, "sm"); outdex = _os.path.join(work, "host_patched.dex")
    env = dict(_os.environ); env.pop("CLASSPATH", None)
    _sub.check_call(["java", "-jar", bak, "d", din, "-o", smdir], env=env,
                    stdout=open(_os.path.join(work, "bak.log"), "w"), stderr=_sub.STDOUT)
    tgt = None
    for root, _dirs, files in _os.walk(smdir):
        if (HOST_CLASS + ".smali") in files:
            tgt = _os.path.join(root, HOST_CLASS + ".smali"); break
    if not tgt:
        return None
    hooked = _hook_smali(open(tgt).read())
    if hooked is None:
        return None
    open(tgt, "w").write(hooked)
    _sub.check_call(["java", "-jar", sm, "a", smdir, "-o", outdex], env=env,
                    stdout=open(_os.path.join(work, "sm.log"), "w"), stderr=_sub.STDOUT)
    return open(outdex, "rb").read()

def build(in_apk, out_apk, dex_path, pkg, tools_dir=None):
    # already injected? our helper class descriptor (dex stores it slash-form, e.g. Lcom/moons/core/InitProvider;) is in
    # one of the dexes — the helper dex and the hooked onCreate both carry it. Guards against a double-hook on re-inject.
    hook_desc = ("L" + HOOK_CLASS.replace('.', '/') + ";").encode()
    with zipfile.ZipFile(in_apk) as zf:
        for n in zf.namelist():
            if n.endswith(".dex") and hook_desc in zf.read(n):
                print("ALREADY_INJECTED"); return 2
    assets_dex = _assets_dex_name(in_apk)
    if not assets_dex:
        print("FAIL: %s not found in any dex" % HOST_CLASS); return 1
    if not tools_dir:
        tools_dir = _os.path.dirname(_os.path.abspath(dex_path))
    import tempfile
    work = tempfile.mkdtemp(prefix="denghook_")
    with zipfile.ZipFile(in_apk) as zf:
        hooked_bytes = _patch_assets_dex(zf.read(assets_dex), tools_dir, work)
    if hooked_bytes is None:
        print("FAIL: could not hook %s.onCreate (unexpected method shape)" % HOST_CLASS); return 1
    dex = open(dex_path, "rb").read()      # our helper dex (static run)
    entries = raw_entries(in_apk)

    out = io.BytesIO()
    central = []
    def write_entry(name, data, ctype, crc, usize):
        off = out.tell()
        name_b = name.encode("utf-8")
        extra = b""
        if ctype == 0:  # stored -> 4-byte align the data start (zipalign)
            header = 30 + len(name_b)
            pad = (4 - ((off + header) % 4)) % 4
            extra = b"\x00" * pad
        lh = struct.pack("<IHHHHHIIIHH", 0x04034b50, 20, 0, ctype, 0, 0,
                         crc, len(data), usize, len(name_b), len(extra))
        out.write(lh); out.write(name_b); out.write(extra); out.write(data)
        central.append((name_b, ctype, crc, len(data), usize, off))

    import zlib, binascii
    def add(name, content, prefer_store):
        if prefer_store:
            write_entry(name, content, 0, binascii.crc32(content) & 0xffffffff, len(content))
        else:
            comp = zlib.compressobj(6, zlib.DEFLATED, -15)
            d = comp.compress(content) + comp.flush()
            write_entry(name, d, 8, binascii.crc32(content) & 0xffffffff, len(content))

    # Pick the next free, CONTIGUOUS dex slot. Android's multidex loads classes.dex, classes2.dex, … up to the first gap,
    # so our provider must land at (highest existing N)+1 — a small clone goes to classes6.dex, the full Roblox base may
    # already have many dex files and go higher. A hardcoded number would collide or sit past a gap and never load.
    maxn = 1
    for zi, _d in entries:
        nm = zi.filename
        if nm == "classes.dex":
            maxn = max(maxn, 1)
        elif nm.startswith("classes") and nm.endswith(".dex") and nm[7:-4].isdigit():
            maxn = max(maxn, int(nm[7:-4]))
    dex_name = "classes%d.dex" % (maxn + 1)

    defloated = False
    srczip = zipfile.ZipFile(in_apk)
    for zi, data in entries:
        n = zi.filename
        base = n.split("/")[-1]
        if n.startswith("META-INF/") and (base.endswith(".RSA") or base.endswith(".SF") or base.endswith(".MF")):
            continue
        if n == dex_name:
            raise SystemExit("source already has " + dex_name + " (dex count changed?) — rerun")
        # AndroidManifest.xml is copied VERBATIM — hook mode never touches it (that's the whole point).
        if (n == "classes.dex" or (n.startswith("classes") and n.endswith(".dex") and n[7:-4].isdigit())):
            if n == assets_dex:
                add(n, hooked_bytes, prefer_store=False); continue        # the onCreate-hooked dex
            fixed = defloat_dex(srczip.read(n))                           # the AppCloner FloatingApp neuter (other clones)
            if fixed is not None:
                add(n, fixed, prefer_store=False); defloated = True; continue
        # copy verbatim (preserve original compression + bytes), manifest included
        write_entry(n, data, zi.compress_type, zi.CRC, zi.file_size)
    add(dex_name, dex, prefer_store=False)      # our helper dex (static run)

    # central directory
    cd_off = out.tell()
    for name_b, ctype, crc, csize, usize, off in central:
        cd = struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 20, 20, 0, ctype, 0, 0,
                         crc, csize, usize, len(name_b), 0, 0, 0, 0, 0, off)
        out.write(cd); out.write(name_b)
    cd_size = out.tell() - cd_off
    eocd = struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, len(central), len(central), cd_size, cd_off, 0)
    out.write(eocd)
    open(out_apk, "wb").write(out.getvalue())
    print("INJECTED %d entries -> %s (%d bytes) [hooked %s.onCreate, manifest untouched]%s"
          % (len(central), out_apk, out.tell(), HOST_CLASS, " [floating neutered]" if defloated else ""))
    return 0

if __name__ == "__main__":
    # <in.apk> <out.apk> <helper.dex> <package> [tools_dir with baksmali.jar/smali.jar]
    if len(sys.argv) not in (5, 6):
        print("usage: dengject.py <in.apk> <out.apk> <helper.dex> <package> [tools_dir]"); sys.exit(1)
    td = sys.argv[5] if len(sys.argv) == 6 else None
    sys.exit(build(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], td))
