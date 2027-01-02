# v1.0.4 reader: received items come from the game's own trade history.  usage: python3 th_test.py tool.sh
import sys, re, lupa
src = open(sys.argv[1]).read()
rx = re.search(r'local function rxTake\(st, now, th\).*?\nend\n', src, re.S); tr = re.search(r'local function track\(snap\).*?\nend\n', src, re.S); assert rx and tr
L = lupa.LuaRuntime()
api = L.execute('''
local G, AREA, trkDirty, NOW = {}, { name = "Stingray Shores", src = "s" }, false, 1000
local trkHeld = false
local ST = { ev = {}, seq = 0 }
local function trkLoad() return ST end
local function h2(s) return s end
local function mutOf(md) if type(md) ~= "table" then return nil, false end return md.m, md.shiny == true end
local os = { time = function() return NOW end }
local function num(v) return tonumber(v) end
local function enc(t) return 'x' end
local function writefile() end
local SEEN_FILE = 'f'
''' + rx.group(0) + tr.group(0) + '''
local track0 = track
track = function(sn) local a = track0(sn) if trkHeld ~= nil and sn.th then a = a + track0(sn) end return a end
return { track = track, track1 = track0, held = function() return trkHeld end, st = function() return ST end, G = G, now = function(t) NOW = t end,
  evs = function() local o = {} for i, e in ipairs(ST.ev) do o[i] = tostring(e[2]) .. ":" .. tostring(e[3]) .. ":" .. tostring(e[10]) end return table.concat(o, ",") end,
  clear = function() ST.ev = {} end }
''')
T = L.table_from; ok = bad = 0
def t(name, got, want):
    global ok, bad
    if got == want: ok += 1
    else: bad += 1; print('FAIL', name, repr(got), repr(want))
def snap(uids, th=None):
    d = {'uids': T({k: T(v) for k, v in uids.items()}), 'items': T([])}
    if th is not None: d['th'] = T([T([e[0], e[1], 5, 0, T([T(i) for i in e[2]])]) for e in th])
    return T(d)
bag = {'u1': [10, '', 0, 5], 'u2': [11, '', 0, 5]}
H1 = [('t1', 900, [[226, '', 0, 1]])]
# first read: the bag and the history that are there are the start
api.now(1000); t('first read adds nothing', api.track(snap(bag, H1)), 0)
# a catch: new item, no new history entry
bag['u3'] = [1047, '', 0, 9]; api.now(1010); api.track(snap(bag, H1)); t('a new item with no new trade is a catch', api.evs(), '1047::0')
# a trade brings 2 Dark Megalodon (one Duskbreaker) and the account catches one more in the same read
api.clear(); bag.update({'u4': [1047, '', 0, 9], 'u5': [1047, 'Duskbreaker', 0, 9], 'u6': [1047, '', 0, 9]})
H2 = [('t2', 1020, [[1047, '', 0, 1], [1047, 'Duskbreaker', 0, 1]])] + H1
api.now(1020); api.track(snap(bag, H2))
t('exactly what the trade brought is received, the third is a catch', sorted(api.evs().split(',')), ['1047::0', '1047::1', '1047:Duskbreaker:1'])
# the same history again: nothing is received twice
api.clear(); bag['u7'] = [1047, '', 0, 9]; api.now(1030); api.track(snap(bag, H2)); t('an entry counts once', api.evs(), '1047::0')
# our own Trade's list names a trade the history already has: never counted twice
api.clear(); api.G.DENG_RX = T([T([900, None, 1])]); bag['u8'] = [900, '', 0, 1]; bag['u9'] = [900, '', 0, 1]
H3 = [('t3', 1040, [[900, '', 0, 1]])] + H2
api.now(1040); api.track(snap(bag, H3)); t('history and our own list together = one received', sorted(api.evs().split(',')), ['900::0', '900::1'])
t('our list is emptied', len(list(api.G.DENG_RX.values())), 0)
# a received item that never shows up (passed on at once) must not turn a catch 5 minutes later into "received"
api.clear(); H4 = [('t4', 1050, [[555, '', 0, 1]])] + H3
api.now(1050); api.track(snap(bag, H4)); bag['u10'] = [555, '', 0, 1]; api.now(1050 + 300); api.track(snap(bag, H4)); t('an old promise expires', api.evs(), '555::0')
# ...but one that shows up a read later is still received
api.clear(); H5 = [('t5', 1400, [[556, '', 0, 2]])] + H4
api.now(1400); api.track(snap(bag, H5)); bag['u11'] = [556, '', 0, 1]; bag['u12'] = [556, '', 0, 1]; bag['u13'] = [556, '', 0, 1]; api.now(1430); api.track(snap(bag, H5))
t('a stack of 2 marks two, the third is a catch', sorted(api.evs().split(',')), ['556::0', '556::1', '556::1'])
# no history readable (older game data): the old way still works
api.clear(); api.G.DENG_RX = T([T([700, None, 1])]); bag['u14'] = [700, '', 0, 1]; api.now(1500); api.track(snap(bag)); t('without the history our own list still marks', api.evs(), '700::1')
# v1.0.5: the bag arrives a moment before its history entry: the item is held one read, then judged with the entry there
if 'trkHeld = true' in src:
    api.clear(); bag['u20'] = [1047, '', 0, 9]; api.now(2000); n1 = api.track1(snap(bag, H5)); t('first sight emits nothing', (n1, api.evs(), api.held()), (0, '', True))
    H6 = [('t6', 2000, [[1047, '', 0, 1]])] + H5
    api.now(2005); api.track1(snap(bag, H6)); t('judged on the next read, with its entry: received, at the time it was first seen', api.evs(), '1047::1')
    t('its time is when it was first seen', api.st().ev[1][7], 2000)
    api.clear(); bag['u21'] = [1047, '', 0, 9]; api.now(2100); api.track1(snap(bag, H6)); del bag['u21']; api.now(2105); api.track1(snap(bag, H6)); api.now(2110); api.track1(snap(bag, H6))
    t('gone again before the next read (sold at once): still counted once, as a catch', api.evs(), '1047::0')
    t('and only once', len(list(api.st().ev.values())), 1)
    api.clear(); bag['u22'] = [1047, '', 0, 9]; H7 = [('t7', 2300, [[1047, '', 0, 1]])] + H6; api.now(2300); api.track1(snap(bag, H6)); del bag['u22']; api.now(2305); api.track1(snap(bag, H7))
    t('a traded item passed on at once: received, not a catch', api.evs(), '1047::1')
# v1.1.1: a long run of our own Trade. The tracker waits while a trade is open; the record shows only its newest 40.
if 'for k in pairs(st.rxp) do st.rxt[k] = now end' in src:
    def ssnap(q, th):
        d = snap(bag, th); d['stoneQty'] = T(q); return d
    def sums():
        rxq = sum(e[6] for e in api.st().ev.values() if e[2] == 777 and e[10] == 1); cq = sum(e[6] for e in api.st().ev.values() if e[2] == 777 and e[10] == 0); return (rxq, cq)
    api.clear(); HH = list(H6); api.now(3000); api.track1(ssnap({'778||0': 1}, HH)); api.now(3005); api.track1(ssnap({'778||0': 1}, HH)); api.now(3010); api.track1(ssnap({'778||0': 1}, HH))
    tm = 3010
    for i in range(100):
        tm += 28; HH = ([('job%d' % i, tm, [[777, '', 0, 1]])] + HH)[:40]; api.G.DENG_RXBUSY = tm; api.now(tm); api.track1(ssnap({'778||0': 1, '777||0': i + 1}, HH))
    t('nothing is counted while the trade runs', sums(), (0, 0))
    tm += 400; api.G.DENG_RXBUSY = None; q = {'778||0': 1, '777||0': 105}   # 100 by trade and 5 fished meanwhile; the run ended a while ago
    for k in range(3): api.now(tm + 5 * k); api.track1(ssnap(q, HH))
    t('100 trades of a long run: 100 received, the 5 fished are catches', sums(), (100, 5))
    # the reader starts in the middle of a run (an update): our own Trade's list holds what was traded before
    api.clear(); st = api.st(); st.th = None; st.rxp = T({}); st.sq = T({'778||0': 1, '777||0': 105}); api.G.DENG_RX = T([T([777, None, 1]) for _ in range(50)])
    tm += 100; api.G.DENG_RXBUSY = tm; api.now(tm); api.track1(ssnap({'778||0': 1, '777||0': 155}, HH))
    for i in range(10):
        tm += 28; HH = ([('late%d' % i, tm, [[777, '', 0, 1]])] + HH)[:40]; api.G.DENG_RXBUSY = tm; api.now(tm); api.track1(ssnap({'778||0': 1, '777||0': 156 + i}, HH))
    tm += 30; api.G.DENG_RXBUSY = None
    for k in range(3): api.now(tm + 5 * k); api.track1(ssnap({'778||0': 1, '777||0': 167}, HH))
    t('started mid-run: the 50 on our list and the 10 after it are received, 2 fished are catches', sums(), (60, 2))
    t('our list is used once', len(list(api.G.DENG_RX.values())), 0)
# v1.1.5 shadow: which fish is the traded one (its weight), and stones by the first owner of their stack
if 'st.rxw' in src:
    api.clear(); st = api.st(); st.hold = T({}); HW = [('w1', 5000, [[1047, '', 0, 1, 12.5]])] + H6[:5]
    api.G.DENG_RXBUSY = None; api.now(5000); api.track1(snap(bag, H6[:5])); api.now(5005); api.track1(snap(bag, H6[:5])); api.clear(); api.st().rxp = T({}); api.st().rxw = T({})
    bag['w_a'] = [1047, '', 0, 7.25]; bag['w_b'] = [1047, '', 0, 12.5]
    api.now(5010); api.track1(snap(bag, HW)); api.now(5015); api.track1(snap(bag, HW))
    got = sorted((e[5], e[10], e[11]) for e in api.st().ev.values() if e[2] == 1047)
    t('caught and traded in together: the one with the record\'s weight is the received one', [(g[0], g[2]) for g in got], [(7.25, 0), (12.5, 1)])
    t('today\'s verdict still marks one received, one caught', sorted(g[1] for g in got), [0, 1])
    sh = list(api.st().sh.values()); t('totals: 2 new fish, 1 received today, 1 by weight', (sh[0] >= 2, sh[2] >= 1), (True, True))
    def osnap(q, qo, th):
        d = snap(bag, th); d['stoneQty'] = T(q); d['stoneOwn'] = T(qo); return d
    api.clear(); st = api.st(); st.sq = None; st.sqo = None; st.sh = T([0, 0, 0, 0, 0, 0, 0, 0]); tm = 6000
    for k in range(3): api.now(tm + 5 * k); api.track1(osnap({'900||0': 10}, {'900||0': 4}, HW))
    tm = 6100
    for k in range(3): api.now(tm + 5 * k); api.track1(osnap({'900||0': 15}, {'900||0': 7}, HW))
    sh = list(api.st().sh.values()); t('stones +5, of them 3 in stacks with a first owner', (sh[4], sh[6]), (5, 3))
if 'this fish carries a first owner' in src:
    api.clear(); api.st().hold = T({}); bag['o_a'] = [1047, '', 0, 3.5, 1]; bag['o_b'] = [1047, '', 0, 4.5, 0]
    api.now(7000); api.track1(snap(bag, HW)); api.now(7005); api.track1(snap(bag, HW))
    t('a fish with a first owner is flagged, one without is not', sorted((e[5], e[12]) for e in api.st().ev.values() if e[5] in (3.5, 4.5)), [(3.5, 1), (4.5, 0)])
if 'decided by the stack itself' in src:
    def stn():
        return (sum(e[6] for e in api.st().ev.values() if e[2] == 901 and e[10] == 1), sum(e[6] for e in api.st().ev.values() if e[2] == 901 and e[10] == 0))
    api.clear(); st = api.st(); st.sq = None; st.sqo = None; st.rxp = T({}); tm = 8000; api.G.DENG_RXBUSY = None
    for k in range(3): api.now(tm + 5 * k); api.track1(osnap({'901||0': 10}, {'901||0': 0}, HW))
    tm = 8100   # 1,139 arrive by trade while 4 are fished; the trade record told nothing (a run longer than its window)
    for k in range(3): api.now(tm + 5 * k); api.track1(osnap({'901||0': 1153}, {'901||0': 1139}, HW))
    t('stones: the stack\'s first owner decides, with nothing from the trade record', stn(), (1139, 4))
    api.clear(); tm = 8200
    for k in range(3): api.now(tm + 5 * k); api.track1(osnap({'901||0': 1155}, {'901||0': 1139}, HW))
    t('stones fished later are catches', stn(), (0, 2))
print('passed %d, failed %d' % (ok, bad)); sys.exit(1 if bad else 0)
