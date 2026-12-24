#!/usr/bin/env python3
# DENG on-phone clone injector.
# Turns an installed Roblox clone APK into a provider-injected clone WITHOUT recompiling resources
# (appcloner clones carry a custom "ac" resource type that aapt2 cannot rebuild). It only:
#   1) patches the binary AndroidManifest to add our Door provider (authority = <pkg>.dengdoor), keeping every
#      original resource id byte-for-byte via pyaxml (no aapt),
#   2) adds our generic classes6.dex (the Door provider),
#   3) repacks by COPYING every other entry's raw bytes unchanged (resources.arsc stays stored),
#   4) 4-byte aligns stored entries (what zipalign does; needed for resources.arsc on Android 30+).
# Output is an UNSIGNED, aligned APK. Signing is done by the caller (apksigner on-phone / uber here).
#
# Usage: dengject.py <in.apk> <out.apk> <classes6.dex> <package_name>
import sys, zipfile, struct, io

def patch_manifest(raw, pkg):
    try:
        from loguru import logger; logger.remove()   # silence pyaxml's logger when present; optional (not on-phone)
    except Exception:
        pass
    import lxml.etree as LET
    from pyaxml import AXML
    ANDROID = "http://schemas.android.com/apk/res/android"
    axml, _ = AXML.from_axml(raw)
    et = axml.to_xml()
    app = et.find("application")
    if app is None:
        raise SystemExit("no <application> in manifest")
    # don't double-inject
    for p in et.findall(".//provider"):
        if p.get("{%s}name" % ANDROID) == "com.deng.door.Door":
            return None  # already injected
    prov = LET.SubElement(app, "provider")
    prov.set("{%s}name" % ANDROID, "com.deng.door.Door")
    prov.set("{%s}authorities" % ANDROID, pkg + ".dengdoor")
    a2 = AXML(); a2.from_xml(et)
    return a2.pack()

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

def build(in_apk, out_apk, dex_path, pkg):
    patched = None
    with zipfile.ZipFile(in_apk) as zf:
        patched = patch_manifest(zf.read("AndroidManifest.xml"), pkg)
    if patched is None:
        print("ALREADY_INJECTED"); return 2
    dex = open(dex_path, "rb").read()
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

    done_manifest = False
    for zi, data in entries:
        n = zi.filename
        base = n.split("/")[-1]
        if n.startswith("META-INF/") and (base.endswith(".RSA") or base.endswith(".SF") or base.endswith(".MF")):
            continue
        if n == dex_name:
            raise SystemExit("source already has " + dex_name + " (dex count changed?) — rerun")
        if n == "AndroidManifest.xml":
            add("AndroidManifest.xml", patched, prefer_store=False); done_manifest = True; continue
        # copy verbatim (preserve original compression + bytes)
        write_entry(n, data, zi.compress_type, zi.CRC, zi.file_size)
    if not done_manifest:
        raise SystemExit("AndroidManifest.xml not found in source")
    add(dex_name, dex, prefer_store=False)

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
    print("INJECTED %d entries -> %s (%d bytes)" % (len(central), out_apk, out.tell()))
    return 0

if __name__ == "__main__":
    if len(sys.argv) != 5:
        print("usage: dengject.py <in.apk> <out.apk> <classes6.dex> <package>"); sys.exit(1)
    sys.exit(build(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]))
