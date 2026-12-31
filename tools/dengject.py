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

# Neuter AppCloner's "Floating app" feature — the SAME result as unticking "Floating app" in AppCloner. This is wanted below
# Android 12, where the floating window cannot be selected and ignores the portrait lock. In a plain classesN.dex, AppCloner's
# DefaultProvider gates the whole floating block on a boolean read from CloneSettings("floatingApp"):
#     const-string vR, "floatingApp" … booleanValue → vR ;  if-eqz vR, :cond_off   ; <floating block> ; :cond_off <rest>
# We flip that gate from `if-eqz vR, :cond_off` (4 bytes: 38 RR off) to an unconditional `goto/16 :cond_off` (29 00 off) —
# same length, same target — so the floating block is always skipped. In-place edit; only the dex header checksum/signature
# are recomputed.
#   IMPORTANT (the Dec 28 litesc crash): skipping the floating block ALSO skips AppCloner's run-time theme restore. When a
#   clone is built WITH floating, AppCloner rewrites every activity's manifest theme to a system theme and keeps the real
#   (AppCompat) theme in a <meta-data name="com.applisto.appcloner.originalTheme">; only the floating runtime
#   (FloatingApp.fixTheme) puts it back at launch. With floating neutered, nothing does, so the splash stays non-AppCompat
#   and Roblox throws "You need to use a Theme.AppCompat theme" on every launch. So build() pairs this neuter with
#   restore_themes() below, which writes each activity's real theme straight into the manifest — no runtime needed.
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

# ---- RESTORE THEMES (goes with defloat_dex): put each activity's real theme back into the binary AndroidManifest.xml, so a
# floating-neutered clone no longer needs AppCloner's run-time fixTheme and does not crash on a non-AppCompat splash theme.
# Pure in-place 4-byte edits (theme attribute data word), no structure/string-pool change, so the manifest byte size is kept.
# restore_themes(manifest_bytes) -> (new_bytes, count); count == -1 means refuse (an activity carries AppCloner's substitute
# theme but has no originalTheme to restore — build() then declines to ship that clone rather than guess).
_ORIG_THEME_META = "com.applisto.appcloner.originalTheme"
_SUBST_THEME     = 0x0103000B          # the system theme AppCloner substitutes onto every activity it rewrote
def _axml_strings(d):
    cnt = struct.unpack_from('<I', d, 16)[0]; flags = struct.unpack_from('<I', d, 24)[0]; so = struct.unpack_from('<I', d, 28)[0]
    utf8 = bool(flags & 0x100); offs = struct.unpack_from('<%dI' % cnt, d, 36); pool = 8 + so; out = []
    for o in offs:
        p = pool + o
        if utf8:
            p += 2 if d[p] & 0x80 else 1
            l = d[p]
            if l & 0x80: l = ((l & 0x7f) << 8) | d[p + 1]; p += 2
            else: p += 1
            out.append(d[p:p + l].decode('utf-8', 'replace'))
        else:
            n = struct.unpack_from('<H', d, p)[0]; p += 2
            if n & 0x8000: n = ((n & 0x7fff) << 16) | struct.unpack_from('<H', d, p)[0]; p += 2
            out.append(d[p:p + n * 2].decode('utf-16-le', 'replace'))
    return out
def _axml_elements(d, S):
    sz = struct.unpack_from('<I', d, 12)[0]; p = 8 + sz          # skip header + string pool
    while p < len(d):
        t, hs, csz = struct.unpack_from('<HHI', d, p)
        if csz <= 0: break
        if t == 0x0102:                                         # START_ELEMENT
            nameidx = struct.unpack_from('<i', d, p + 20)[0]
            acount = struct.unpack_from('<H', d, p + 28)[0]; ao = p + 16 + struct.unpack_from('<H', d, p + 24)[0]
            attrs = []
            for i in range(acount):
                a = ao + i * 20
                an = struct.unpack_from('<i', d, a + 4)[0]; rv = struct.unpack_from('<i', d, a + 8)[0]
                typ = d[a + 15]; data = struct.unpack_from('<I', d, a + 16)[0]
                attrs.append({'name': S[an] if 0 <= an < len(S) else '', 'type': typ, 'data': data, 'off': a + 16,
                              'sval': S[rv] if (typ == 0x03 and 0 <= rv < len(S)) else None})
            yield ('start', S[nameidx] if 0 <= nameidx < len(S) else '', attrs)
        elif t == 0x0103:                                       # END_ELEMENT
            yield ('end', '', [])
        p += csz
def restore_themes(d):
    S = _axml_strings(d); b = bytearray(d); cur = None; depth = 0; n = 0
    for k, name, attrs in _axml_elements(d, S):
        if k == 'start':
            depth += 1
            if name in ('activity', 'activity-alias') and cur is None:
                cur = {'theme': next((a for a in attrs if a['name'] == 'theme'), None), 'orig': None, 'depth': depth}
            elif name == 'meta-data' and cur is not None:
                nm = next((a for a in attrs if a['name'] == 'name'), None)
                vl = next((a for a in attrs if a['name'] == 'value'), None)
                if nm and nm['sval'] == _ORIG_THEME_META and vl is not None:
                    if vl['type'] in (0x01, 0x10, 0x11):        # reference / int-dec / int-hex: the id is the data word
                        cur['orig'] = vl['data']
                    elif vl['type'] == 0x03 and vl['sval'] is not None:   # stored as a decimal string "2131952298"
                        try: cur['orig'] = int(vl['sval'])
                        except ValueError: cur['orig'] = None
        elif k == 'end':
            if cur is not None and depth == cur['depth']:
                th = cur['theme']
                if th and th['data'] == _SUBST_THEME:
                    if not cur['orig']: return bytes(d), -1      # substitute theme but nothing to restore -> refuse
                    struct.pack_into('<I', b, th['off'], cur['orig']); n += 1
                cur = None
            depth -= 1
    return bytes(b), n

# ---- FLOATING FIX (preferred over the neuter above): keep AppCloner's "Floating app" ENABLED and fix the one Android-12
# crash instead of disabling floating. AppCloner's floating runtime lives in the encrypted asset assets/natives_sec_blob.dat
# (AES-256-ECB/PKCS5, key is a const-string in Utils.getSecondaryClassLoader; SimpleCrypt just does Cipher "AES"). Inside is
# a plain classes.dex whose FloatingApp$2.invoke proxies IWindowSession.add*/relayout to force the app's windows floating.
# It reads the LayoutParams from a FIXED arg index (args[2]) — but on Android 12 those binder signatures gained/moved a
# param, so args[2] is an Integer and the hard `check-cast ... WindowManager$LayoutParams` throws
# ("Integer cannot be cast to WindowManager$LayoutParams"), killing the clone ~100 ms after the splash. The fix scans the
# args array for whichever element actually IS a LayoutParams (robust on every API) — the existing `if-eqz v2,:cond_aa`
# already handles "none found" by passing the call straight through. We decrypt → baksmali → patch that one method →
# smali → re-encrypt with the same key, and leave DefaultProvider's floating gate untouched so floating stays on. AES is
# done with the phone's openssl (already required for release-signature checks); any failure returns None and build()
# falls back to the neuter above, so a clone can never end up broken — worst case is floating-off (the old behaviour).
FLOAT_ASSET = "assets/natives_sec_blob.dat"
FLOAT_KEYS = ["veXR89fv5n8vdJRVbc8hNsrpJsNQfGyZ"]   # known AppCloner secondary-blob key for this build; else auto-extracted

def _openssl_aes(decrypt, keyhex, data, work, nopad=False):
    import subprocess as _s
    fin = _os.path.join(work, "aes_in.bin"); fout = _os.path.join(work, "aes_out.bin")
    open(fin, "wb").write(data)
    cmd = ["openssl", "enc", "-aes-256-ecb"] + (["-d"] if decrypt else []) + ["-K", keyhex, "-in", fin, "-out", fout]
    if nopad: cmd.append("-nopad")
    _s.check_call(cmd, stdout=_s.DEVNULL, stderr=_s.DEVNULL)
    d = open(fout, "rb").read(); _os.remove(fin); _os.remove(fout); return d

def _find_float_key(z, blob, work):
    def ok(kb):
        if len(kb) not in (16, 24, 32): return False
        try: return _openssl_aes(True, kb.hex(), blob[:16], work, nopad=True)[:4] == b'dex\n'
        except Exception: return False
    for k in FLOAT_KEYS:
        kb = k.encode()
        if ok(kb): return kb
    seen = set(); tries = 0
    for n in z.namelist():
        if n == "classes.dex" or (n.startswith("classes") and n.endswith(".dex") and n[7:-4].isdigit()):
            b = z.read(n)
            for m in _re.finditer(rb'[\x21-\x7e]{16,80}', b):
                run = m.group()
                for L in (32, 24, 16):
                    if len(run) >= L:
                        for s in (run[:L], run[-L:]):
                            if s not in seen:
                                seen.add(s); tries += 1
                                if tries > 20000: return None
                                if ok(s): return s
    return None

# exact FloatingApp$2 fixed-index cast (same AppCloner build across all our clones) -> scan args for the LayoutParams
_FLOAT2_OLD = ("    :cond_2c\n    const/4 v1, 0x2\n\n    aget-object v2, p3, v1\n\n"
               "    check-cast v2, Landroid/view/WindowManager$LayoutParams;\n")
_FLOAT2_NEW = ("    :cond_2c\n    const/4 v2, 0x0\n\n    array-length v3, p3\n\n    const/4 v4, 0x0\n\n"
               "    :deng_sw_loop\n    if-ge v4, v3, :deng_sw_done\n\n    aget-object v5, p3, v4\n\n"
               "    instance-of v1, v5, Landroid/view/WindowManager$LayoutParams;\n\n    if-eqz v1, :deng_sw_next\n\n"
               "    move-object v2, v5\n\n    check-cast v2, Landroid/view/WindowManager$LayoutParams;\n\n"
               "    goto :deng_sw_done\n\n    :deng_sw_next\n    add-int/lit8 v4, v4, 0x1\n\n    goto :deng_sw_loop\n\n"
               "    :deng_sw_done\n")

def _patch_floating2(text):
    return text.replace(_FLOAT2_OLD, _FLOAT2_NEW) if text.count(_FLOAT2_OLD) == 1 else None

# ---- THE BUG IN THAT PATCH (found Dec 29 on the owner's Android 10 phone, from the window list in its report). The scan
# above reuses register v1 for its instance-of result, so v1 is 1 when the method goes on; the original had v1 = 2 there and
# uses it further down as a WINDOW TYPE: "a window of type 2 (a dialog) becomes an overlay (2038)". With v1 = 1 every MAIN
# window of the clone (type 1) became an overlay instead. Overlay windows ignore task order, so a tapped clone never came to
# the front, the keyboard went to whichever clone's overlay was on top, and the rotation lock was ignored. _repair_floating2
# puts v1 = 2 back right before that comparison. It is done on the disassembled code of the clone as it is installed
# (labels differ after a rebuild, so the patch text above cannot simply be searched for and reversed).
def _repair_floating2(text):
    if "instance-of v1, v5, Landroid/view/WindowManager$LayoutParams;" not in text:
        return None                                  # not built with the scan: this clone's floating is as cloned
    m = _re.findall(r'^    if-ne v3, v1, :\w+$', text, flags=_re.M)
    if len(m) != 1 or "const/16 v1, 0x7f6" not in text:
        return None
    i = text.index(m[0])
    if text[:i].rstrip().endswith("const/4 v1, 0x2"):
        return None                                  # already repaired
    return text[:i] + "    const/4 v1, 0x2\n\n" + text[i:]

def refloat_asset(in_apk, tools_dir, work):
    """(bytes, compress_type) of the installed clone's floating asset with the window-type bug repaired, or None when
    there is nothing to repair (floating as cloned, already repaired, or not a floating clone)."""
    try:
        with zipfile.ZipFile(in_apk) as z:
            if FLOAT_ASSET not in z.namelist(): return None
            zi = z.getinfo(FLOAT_ASSET); blob = z.read(FLOAT_ASSET); key = _find_float_key(z, blob, work)
        if not key: return None
        kh = key.hex(); dex = _openssl_aes(True, kh, blob, work)
        if dex[:4] != b'dex\n': return None
        fdx = _os.path.join(work, "re.dex"); open(fdx, "wb").write(dex); smdir = _os.path.join(work, "resm")
        env = dict(_os.environ); env.pop("CLASSPATH", None)
        _sub.check_call(["java", "-jar", _os.path.join(tools_dir, "baksmali.jar"), "d", fdx, "-o", smdir], env=env,
                        stdout=open(_os.path.join(work, "rebak.log"), "w"), stderr=_sub.STDOUT)
        tgt = None
        for root, _dirs, files in _os.walk(smdir):
            if "FloatingApp$2.smali" in files: tgt = _os.path.join(root, "FloatingApp$2.smali"); break
        if not tgt: return None
        fixed = _repair_floating2(open(tgt, encoding="utf-8").read())
        if fixed is None: return None
        open(tgt, "w", encoding="utf-8").write(fixed)
        outdex = _os.path.join(work, "re_out.dex")
        _sub.check_call(["java", "-jar", _os.path.join(tools_dir, "smali.jar"), "a", smdir, "-o", outdex], env=env,
                        stdout=open(_os.path.join(work, "resm.log"), "w"), stderr=_sub.STDOUT)
        pbytes = open(outdex, "rb").read(); enc = _openssl_aes(False, kh, pbytes, work)
        if _openssl_aes(True, kh, enc, work) != pbytes: return None
        return (enc, zi.compress_type)
    except Exception as e:
        print("[refloat] skipped (%r)" % e); return None

def refloat(in_apk, out_apk, tools_dir):
    """A clone that already carries DENG's build and no clean original is kept: same apk, only the floating asset repaired.
    0 = written (prints REFLOATED), 3 = nothing to repair."""
    import tempfile, shutil as _shutil
    work = tempfile.mkdtemp(prefix="dengre_")
    try:
        got = refloat_asset(in_apk, tools_dir, work)
        if got is None:
            print("NOTHING_TO_REFLOAT"); return 3
        enc, ct = got; n_done = 0
        # written the same way build() writes: every other entry byte for byte as stored, stored entries 4-byte aligned
        import zlib, binascii
        out = io.BytesIO(); central = []
        def write_entry(name, data, ctype, crc, usize):
            off = out.tell(); name_b = name.encode("utf-8"); extra = b""
            if ctype == 0:
                extra = b"\x00" * ((4 - ((off + 30 + len(name_b)) % 4)) % 4)
            out.write(struct.pack("<IHHHHHIIIHH", 0x04034b50, 20, 0, ctype, 0, 0, crc, len(data), usize, len(name_b), len(extra)))
            out.write(name_b); out.write(extra); out.write(data)
            central.append((name_b, ctype, crc, len(data), usize, off))
        for zi, data in raw_entries(in_apk):
            n = zi.filename; base = n.split("/")[-1]
            if n.startswith("META-INF/") and (base.endswith(".RSA") or base.endswith(".SF") or base.endswith(".MF")):
                continue
            if n == FLOAT_ASSET:
                n_done += 1; crc = binascii.crc32(enc) & 0xffffffff
                if ct == 0:
                    write_entry(n, enc, 0, crc, len(enc))
                else:
                    comp = zlib.compressobj(6, zlib.DEFLATED, -15); d = comp.compress(enc) + comp.flush()
                    write_entry(n, d, 8, crc, len(enc))
                continue
            write_entry(n, data, zi.compress_type, zi.CRC, zi.file_size)
        if n_done != 1:
            print("NOTHING_TO_REFLOAT"); return 3
        cd_off = out.tell()
        for name_b, ctype, crc, csize, usize, off in central:
            out.write(struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 20, 20, 0, ctype, 0, 0, crc, csize, usize, len(name_b), 0, 0, 0, 0, 0, off))
            out.write(name_b)
        cd_size = out.tell() - cd_off
        out.write(struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, len(central), len(central), cd_size, cd_off, 0))
        open(out_apk, "wb").write(out.getvalue())
        print("REFLOATED %s: the window type of the floating code is right again (main windows are app windows, not overlays)" % out_apk)
        return 0
    finally:
        _shutil.rmtree(work, ignore_errors=True)

def fix_floating_asset(in_apk, tools_dir, work):
    """Return patched+re-encrypted natives_sec_blob.dat bytes (floating fixed), or None to fall back to the neuter."""
    try:
        with zipfile.ZipFile(in_apk) as z:
            if FLOAT_ASSET not in z.namelist():
                print("[float-fix] no floating asset in this clone — using neuter"); return None
            zi = z.getinfo(FLOAT_ASSET); blob = z.read(FLOAT_ASSET)
            key = _find_float_key(z, blob, work)
        if not key:
            print("[float-fix] secondary-blob key not found — using neuter"); return None
        kh = key.hex()
        dex = _openssl_aes(True, kh, blob, work)
        if dex[:4] != b'dex\n':
            print("[float-fix] decrypt gave non-dex — using neuter"); return None
        fdx = _os.path.join(work, "sec.dex"); open(fdx, "wb").write(dex)
        smdir = _os.path.join(work, "secsm")
        env = dict(_os.environ); env.pop("CLASSPATH", None)
        bak = _os.path.join(tools_dir, "baksmali.jar"); sm = _os.path.join(tools_dir, "smali.jar")
        _sub.check_call(["java", "-jar", bak, "d", fdx, "-o", smdir], env=env,
                        stdout=open(_os.path.join(work, "secbak.log"), "w"), stderr=_sub.STDOUT)
        tgt = None
        for root, _dirs, files in _os.walk(smdir):
            if "FloatingApp$2.smali" in files:
                tgt = _os.path.join(root, "FloatingApp$2.smali"); break
        if not tgt:
            print("[float-fix] FloatingApp$2 not found in secondary dex — using neuter"); return None
        patched = _patch_floating2(open(tgt, encoding="utf-8").read())
        if patched is None:
            print("[float-fix] FloatingApp$2 cast pattern not matched (AppCloner changed?) — using neuter"); return None
        open(tgt, "w", encoding="utf-8").write(patched)
        outdex = _os.path.join(work, "sec_patched.dex")
        _sub.check_call(["java", "-jar", sm, "a", smdir, "-o", outdex], env=env,
                        stdout=open(_os.path.join(work, "secsm.log"), "w"), stderr=_sub.STDOUT)
        pbytes = open(outdex, "rb").read()
        enc = _openssl_aes(False, kh, pbytes, work)
        if _openssl_aes(True, kh, enc, work) != pbytes:          # sanity: clone's loader will get back exactly our dex
            print("[float-fix] re-encrypt round-trip mismatch — using neuter"); return None
        print("[float-fix] floating A12 crash patched (FloatingApp$2 arg-scan); floating stays ENABLED")
        return (enc, zi.compress_type)
    except Exception as e:
        print("[float-fix] skipped (%r) — using neuter" % e); return None

# ---- HOOK MODE: run the Door from INSIDE Roblox's own AppAssetsContentProvider.onCreate, so the manifest is NEVER
# touched (stays byte-identical to the original — no added <provider>, no new authority). We disassemble the one dex
# that holds that class, splice a 3-line call into onCreate, reassemble it, and append our helper dex (the static run()).
HOST_CLASS = "AppAssetsContentProvider"           # Roblox's own early content provider (onCreate runs before login)
HOOK_CLASS = "com.moons.core.InitProvider"        # our helper (in the appended dex); static run(Context) installs the cookie
import re as _re, os as _os, subprocess as _sub

def _assets_dex_names(in_apk):
    """Every dex that mentions the host class, in order. A dex can name it without defining it (Jan 1 2027: a fresh
    clone failed with "unexpected method shape"), so the caller tries each until one really holds the class."""
    out = []
    with zipfile.ZipFile(in_apk) as z:
        for n in z.namelist():
            if n == "classes.dex" or (n.startswith("classes") and n.endswith(".dex") and n[7:-4].isdigit()):
                if HOST_CLASS.encode() in z.read(n):
                    out.append(n)
    return out

def _assets_dex_name(in_apk):
    names = _assets_dex_names(in_apk)
    return names[0] if names else None

HOOK_WHY = [""]   # why the last _hook_smali gave up, for the agent log

def _hook_smali(text):
    """Put our call at the very start of the class's onCreate()Z. v0 is free there in every shape handled:
      .registers N (N>=2)           the usual one: untouched but for the call
      .registers 1                  only "this": one register is added (p0 keeps its name, so the body still fits)
      .locals N                     the other way of writing it; .locals 0 becomes .locals 1
      public final / other flags    any non-abstract, non-native, non-static onCreate()Z
      no onCreate of its own        one is added that runs our call and then the parent's onCreate
    Anything else: None, with the reason in HOOK_WHY[0]."""
    HOOK_WHY[0] = ""
    cls = _re.search(r'^\.class[^\n]*\s(L[^\s;]+;)\s*$', text, _re.M)
    if not cls:
        HOOK_WHY[0] = "no .class line"; return None
    call = ("\n    invoke-virtual {p0}, %s->getContext()Landroid/content/Context;\n\n"
            "    move-result-object v0\n\n"
            "    invoke-static {v0}, L%s;->run(Landroid/content/Context;)V\n\n"
            % (cls.group(1), HOOK_CLASS.replace('.', '/')))
    m = _re.search(r'^\.method ([a-z\- ]*?)onCreate\(\)Z[ \t]*\n', text, _re.M)
    if not m:
        sup = _re.search(r'^\.super\s+(L[^\s;]+;)\s*$', text, _re.M)
        if not sup or sup.group(1) == "Landroid/content/ContentProvider;":
            HOOK_WHY[0] = "no onCreate()Z of its own; super=%s" % (sup.group(1) if sup else "?"); return None
        add = ("\n.method public onCreate()Z\n    .registers 2\n" + call +
               "    invoke-super {p0}, %s->onCreate()Z\n\n    move-result v0\n\n    return v0\n.end method\n" % sup.group(1))
        return text.rstrip("\n") + "\n" + add
    flags = m.group(1).split()
    if "abstract" in flags or "native" in flags or "static" in flags:
        HOOK_WHY[0] = "onCreate is " + " ".join(flags); return None
    end = text.find("\n.end method", m.end())
    if end < 0:
        HOOK_WHY[0] = "onCreate has no end"; return None
    body = text[m.end():end]
    d = _re.match(r'((?:[ \t]*\n)*)([ \t]*)\.(registers|locals) (\d+)[ \t]*\n', body)
    if not d:
        HOOK_WHY[0] = "onCreate starts with: " + " / ".join(x.strip() for x in body.split("\n")[:6] if x.strip())[:200]; return None
    kind, n = d.group(3), int(d.group(4))
    need = 2 if kind == "registers" else 1
    line = d.group(0) if n >= need else "%s%s.%s %d\n" % (d.group(1), d.group(2), kind, need)
    at = m.end() + d.end()
    return text[:m.end()] + line + call + text[at:]

def _patch_assets_dex(dex_bytes, tools_dir, work):
    """Disassemble the dex, hook onCreate, reassemble. Returns new dex bytes, or None if the shape is unexpected."""
    bak = _os.path.join(tools_dir, "baksmali.jar"); sm = _os.path.join(tools_dir, "smali.jar")
    din = _os.path.join(work, "host.dex"); open(din, "wb").write(dex_bytes)
    smdir = _os.path.join(work, "sm"); outdex = _os.path.join(work, "host_patched.dex")
    env = dict(_os.environ); env.pop("CLASSPATH", None)
    import shutil as _sh
    _sh.rmtree(smdir, ignore_errors=True)
    _sub.check_call(["java", "-jar", bak, "d", din, "-o", smdir], env=env,
                    stdout=open(_os.path.join(work, "bak.log"), "w"), stderr=_sub.STDOUT)
    tgt = None
    for root, _dirs, files in _os.walk(smdir):
        if (HOST_CLASS + ".smali") in files:
            tgt = _os.path.join(root, HOST_CLASS + ".smali"); break
    if not tgt:
        HOOK_WHY[0] = "this dex only mentions the class"; return None
    hooked = _hook_smali(open(tgt).read())
    if hooked is None:
        return None
    open(tgt, "w").write(hooked)
    _sub.check_call(["java", "-jar", sm, "a", smdir, "-o", outdex], env=env,
                    stdout=open(_os.path.join(work, "sm.log"), "w"), stderr=_sub.STDOUT)
    return open(outdex, "rb").read()

def build(in_apk, out_apk, dex_path, pkg, tools_dir=None, floating="fix"):
    # already injected? our helper class descriptor (dex stores it slash-form, e.g. Lcom/moons/core/InitProvider;) is in
    # one of the dexes — the helper dex and the hooked onCreate both carry it. Guards against a double-hook on re-inject.
    hook_desc = ("L" + HOOK_CLASS.replace('.', '/') + ";").encode()
    with zipfile.ZipFile(in_apk) as zf:
        for n in zf.namelist():
            if n.endswith(".dex") and hook_desc in zf.read(n):
                if floating == "keep":               # no clean original for this clone: repair what is installed
                    return refloat(in_apk, out_apk, tools_dir or _os.path.dirname(_os.path.abspath(dex_path)))
                print("ALREADY_INJECTED"); return 2
    cands = _assets_dex_names(in_apk)
    if not cands:
        print("FAIL: %s not found in any dex" % HOST_CLASS); return 1
    if not tools_dir:
        tools_dir = _os.path.dirname(_os.path.abspath(dex_path))
    import tempfile
    work = tempfile.mkdtemp(prefix="denghook_")
    assets_dex, hooked_bytes, whys = None, None, []
    with zipfile.ZipFile(in_apk) as zf:
        for cand in cands:                       # the first dex that really holds the class and takes the hook
            hooked_bytes = _patch_assets_dex(zf.read(cand), tools_dir, work)
            if hooked_bytes is not None:
                assets_dex = cand; break
            whys.append("%s: %s" % (cand, HOOK_WHY[0] or "?"))
    if hooked_bytes is None:
        print("FAIL: could not hook %s.onCreate (unexpected method shape) [%s]" % (HOST_CLASS, "; ".join(whys)[:600])); return 1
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

    # floating="fix" (Android 12): keep AppCloner "Floating app" ON and patch its one A12 crash in the secondary blob.
    # floating="off" (every other Android): neuter floating (the gate flip in defloat_dex) AND restore the real activity
    # themes into the manifest, so the neutered clone opens full-screen with its proper AppCompat theme (see defloat_dex).
    # floating="keep" (below Android 12, v1.8.2): AppCloner's floating is left exactly as the clone has it. No patch, no
    # neuter, no theme edit: only our provider goes in. That is the window members had before DENG touched floating; the
    # A12 patch made it unselectable there, and "off" opens the clone full screen (owner's litesc, Dec 28).
    float_fix = fix_floating_asset(in_apk, tools_dir, work) if floating == "fix" else None
    # Work out the manifest to write: verbatim by default; theme-restored when we are neutering a floating-built clone.
    with zipfile.ZipFile(in_apk) as _zf:
        manifest_out = _zf.read("AndroidManifest.xml")
    _mani_orig = manifest_out
    if floating == "off" and float_fix is None:
        restored, nthemes = restore_themes(manifest_out)
        if nthemes < 0:
            print("FAIL: this clone uses AppCloner floating but an activity has no original theme to restore; left as it is")
            return 1
        if nthemes > 0:
            manifest_out = restored
            print("[theme-restore] put back %d activity themes for the floating-off build" % nthemes)
    defloated = False; floated_fixed = False; themes_restored = (manifest_out != _mani_orig)
    srczip = zipfile.ZipFile(in_apk)
    for zi, data in entries:
        n = zi.filename
        base = n.split("/")[-1]
        if n.startswith("META-INF/") and (base.endswith(".RSA") or base.endswith(".SF") or base.endswith(".MF")):
            continue
        if n == dex_name:
            raise SystemExit("source already has " + dex_name + " (dex count changed?) — rerun")
        if n == FLOAT_ASSET and float_fix is not None:                    # swap in the floating-A12-fixed secondary blob
            enc, ct = float_fix; add(n, enc, prefer_store=(ct == 0)); floated_fixed = True; continue
        if n == "AndroidManifest.xml":                                    # verbatim unless theme-restored (same byte size)
            if manifest_out != _mani_orig:
                add(n, manifest_out, prefer_store=(zi.compress_type == 0))  # recompress the edited manifest cleanly
            else:
                write_entry(n, data, zi.compress_type, zi.CRC, zi.file_size)
            continue
        if (n == "classes.dex" or (n.startswith("classes") and n.endswith(".dex") and n[7:-4].isdigit())):
            if n == assets_dex:
                add(n, hooked_bytes, prefer_store=False); continue        # the onCreate-hooked dex
            # Only neuter floating when we are not keeping it on (A12 fix); the gate flip pairs with the theme restore above.
            fixed = defloat_dex(srczip.read(n)) if floating == "off" and float_fix is None else None
            if fixed is not None:
                add(n, fixed, prefer_store=False); defloated = True; continue
        # copy verbatim (preserve original compression + bytes)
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
    fl = " [floating FIXED — on]" if floated_fixed else (" [floating neutered%s]" % (", themes restored" if themes_restored else "") if defloated else (" [floating kept as cloned]" if floating == "keep" else ""))
    print("INJECTED %d entries -> %s (%d bytes) [hooked %s.onCreate, manifest untouched]%s"
          % (len(central), out_apk, out.tell(), HOST_CLASS, fl))
    return 0

if __name__ == "__main__":
    # <in.apk> <out.apk> <helper.dex> <package> [tools_dir with baksmali.jar/smali.jar]
    if len(sys.argv) not in (5, 6, 7):
        print("usage: dengject.py <in.apk> <out.apk> <helper.dex> <package> [tools_dir] [floating:fix|off]"); sys.exit(1)
    td = sys.argv[5] if len(sys.argv) >= 6 and sys.argv[5] else None
    fm = sys.argv[6] if len(sys.argv) == 7 else "fix"
    sys.exit(build(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], td, fm))
