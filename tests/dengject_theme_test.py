#!/usr/bin/env python3
# Dev test for dengject.restore_themes (the Dec 28 litesc fix): on a clone cloned WITH AppCloner floating, each activity's
# real theme is kept in a <meta-data originalTheme> and the manifest theme is a system theme; neutering floating skips the
# run-time theme restore, so the splash crashes ("not a Theme.AppCompat theme"). restore_themes writes the real theme back
# into the manifest. This test cross-checks the patch against androguard on whatever sample clone APKs are present locally,
# and checks the no-op and refuse branches directly. It is a dev test (needs androguard); it skips cleanly if neither is here.
import os, sys, zipfile, importlib.util
HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("dengject", os.path.join(HERE, "..", "tools", "dengject.py"))
dj = importlib.util.module_from_spec(spec); spec.loader.exec_module(dj)

ok = bad = skip = 0
def check(name, cond):
    global ok, bad
    if cond: ok += 1; print("ok   " + name)
    else: bad += 1; print("FAIL " + name)

# 1) no-op: a manifest with no AppCloner substitute theme is returned unchanged
plain = b"\x03\x00\x08\x00" + b"\x00" * 60     # not a real manifest; restore_themes must not raise and must change nothing
try:
    out, n = dj.restore_themes(plain)
    check("no substitute theme: unchanged, count 0", out == plain and n == 0)
except Exception:
    check("no substitute theme: unchanged, count 0", False)

# 2 & 3) real sample clones, cross-checked against androguard (ground truth)
SAMPLES = ["/home/claude/gloom/base.apk", "/home/claude/gloom/gloom-raw.apk", "/home/claude/gloom/GL00M-door-litesc.apk"]
present = [s for s in SAMPLES if os.path.exists(s)]
try:
    from androguard.core.axml import AXMLPrinter
    import xml.etree.ElementTree as ET
    try:
        from loguru import logger; logger.remove()
    except Exception:
        pass
    NS = "{http://schemas.android.com/apk/res/android}"
    def themes(mani):
        root = ET.fromstring(AXMLPrinter(mani).get_xml().decode())
        out = {}
        for el in root.find("application"):
            if el.tag in ("activity", "activity-alias"):
                th = el.get(NS + "theme"); out[el.get(NS + "name")] = th
        return out
    def wanted(mani):
        root = ET.fromstring(AXMLPrinter(mani).get_xml().decode()); w = {}
        for el in root.find("application"):
            if el.tag in ("activity", "activity-alias"):
                o = next((m.get(NS + "value") for m in el.findall("meta-data")
                          if m.get(NS + "name") == dj._ORIG_THEME_META), None)
                if o is not None: w[el.get(NS + "name")] = int(o)
        return w
    for s in present:
        mani = zipfile.ZipFile(s).read("AndroidManifest.xml")
        want = wanted(mani); out, n = dj.restore_themes(mani)
        got = themes(out); good = n == len(want) and len(out) == len(mani)
        for name, wid in want.items():
            th = got.get(name, "")
            cur = int(th.split(":")[-1] if th.startswith("@android:") else th[1:], 16) if th and th.startswith("@") else None
            if cur != wid: good = False
        check("%s: %d themes restored, all correct" % (os.path.basename(s), len(want)), good)
        # refuse branch: corrupt the originalTheme marker in the string pool (same length) so no activity can find its
        # original; a substitute-theme activity then has nothing to restore and restore_themes must refuse (-1, unchanged).
        if want:
            for enc in (dj._ORIG_THEME_META.encode(), dj._ORIG_THEME_META.encode("utf-16-le")):
                if enc in mani:
                    broken = mani.replace(enc, b"X" * len(enc), 1)
                    out2, n2 = dj.restore_themes(broken)
                    check("%s: refuses when an original theme is missing" % os.path.basename(s), n2 == -1 and out2 == broken)
                    break
    if not present:
        skip += 1; print("skip  no sample clone APKs present (dev-only cross-check)")
except ImportError:
    skip += 1; print("skip  androguard not installed (dev-only cross-check)")

print("%d passed, %d failed, %d skipped" % (ok, bad, skip))
sys.exit(1 if bad else 0)
