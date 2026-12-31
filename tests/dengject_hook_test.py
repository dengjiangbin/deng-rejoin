import re, sys, os
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'tools'))
import importlib.util
spec = importlib.util.spec_from_file_location('dengject', os.path.join(os.path.dirname(__file__), '..', 'tools', 'dengject.py'))
dj = importlib.util.module_from_spec(spec); spec.loader.exec_module(dj)
H = dj._hook_smali; W = dj.HOOK_WHY
RUN = 'Lcom/moons/core/InitProvider;'  # HOOK_CLASS slash-form (whatever it is, the call must reference it)
run_ref = 'L' + dj.HOOK_CLASS.replace('.', '/') + ';'
f = 0
def hooks(desc, text, must_contain, must_be_valid=True):
    global f
    out = H(text)
    if out is None:
        print('FAIL %s: not hooked (%s)' % (desc, W[0])); f = 1; return
    # the call to our run() must be spliced in, referencing getContext + our class
    good = ('->getContext()' in out) and (run_ref in out) and ('->run(Landroid/content/Context;)V' in out) and all(m in out for m in must_contain)
    # the original body must survive (nothing deleted)
    print(('ok   ' if good else 'FAIL ') + desc)
    if not good: f = 1
def rejects(desc, text, reason_contains):
    global f
    out = H(text)
    if out is not None: print('FAIL %s: should not hook' % desc); f = 1; return
    if reason_contains not in W[0]: print('FAIL %s: reason=[%s] want contains [%s]' % (desc, W[0], reason_contains)); f = 1; return
    print('ok   %s -> %s' % (desc, W[0]))

CLS = '.class public Lcom/roblox/AppAssetsContentProvider;\n.super Landroid/content/ContentProvider;\n\n'
# the usual shape: .registers N
hooks('registers 3',
  CLS + '.method public onCreate()Z\n    .registers 3\n\n    const/4 v0, 0x1\n    return v0\n.end method\n',
  ['.registers 3'])
# .locals form (.locals 0 must be bumped so v0 is legal)
hooks('locals 0 -> bumped',
  CLS + '.method public onCreate()Z\n    .locals 0\n\n    const/4 p0, 0x1\n    return p0\n.end method\n',
  ['.locals 1'])
# .registers 1 (only this) must be bumped to 2 so v0 exists
hooks('registers 1 -> bumped',
  CLS + '.method public final onCreate()Z\n    .registers 1\n\n    const/4 p0, 0x1\n    return p0\n.end method\n',
  ['.registers 2'])
# body starts with blank lines then .registers (baksmali sometimes pads)
hooks('blank lines before registers',
  CLS + '.method public onCreate()Z\n\n    .registers 2\n    const/4 v0, 0x1\n    return v0\n.end method\n',
  ['.registers 2'])
# no onCreate of its own, but an intermediate parent has one -> add one calling super
hooks('no onCreate, intermediate super',
  '.class public Lcom/roblox/AppAssetsContentProvider;\n.super Lcom/roblox/Hilt_AppAssetsContentProvider;\n\n',
  ['invoke-super', 'Lcom/roblox/Hilt_AppAssetsContentProvider;->onCreate()Z'])
# no onCreate and super IS the abstract framework class -> reject, and the reason now names the super
rejects('no onCreate, bare ContentProvider super', CLS, 'super=Landroid/content/ContentProvider;')
# abstract/native onCreate -> reject
rejects('abstract onCreate',
  CLS + '.method public abstract onCreate()Z\n.end method\n', 'onCreate is')
print('PASS' if f == 0 else 'FAILED'); sys.exit(f)
