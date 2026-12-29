'use strict';

const { describe, test, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const express = require('express');
const request = require('supertest');

process.env.NODE_ENV = 'test';
process.env.SUPABASE_URL = process.env.SUPABASE_URL || 'https://placeholder.supabase.co';
process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY || 'test-service-role-key';
process.env.FISHIT_DB_PATH = process.env.FISHIT_DB_PATH || '/nonexistent/deng-fish-it.sqlite';

const trackerRouter = require('../src/fishitTrackerRoutes');
const inventoryTrackedAccounts = require('../src/inventoryTrackedAccounts');
const tradeStore = require('../src/inventoryTradeTestStore');

const OWNER = '915851106280681492';
const ACCOUNTS = [
  { robloxUsername: 'acc_a', robloxUserId: 101 },
  { robloxUsername: 'acc_b', robloxUserId: 202 },
  { robloxUsername: 'acc_no_id', robloxUserId: null },
];

function makeApp() {
  const app = express();
  app.use((req, _res, next) => {
    req.session = { user: { discord_user_id: OWNER } };
    next();
  });
  app.use(trackerRouter);
  return app;
}

describe('Auto Trade (Test) — inventory section', () => {
  let app;
  beforeEach(() => {
    tradeStore.resetForTests();
    inventoryTrackedAccounts.listTrackedAccounts = async () => ACCOUNTS;
    app = makeApp();
  });

  test('start returns one ready-to-run Lua script per account, with the website J contract', async () => {
    const res = await request(app)
      .post('/api/inventory/trade-test/start')
      .set('Content-Type', 'application/json')
      .send({ sender: 'acc_a', receiver: 'acc_b' });
    assert.equal(res.status, 200, JSON.stringify(res.body));
    assert.equal(res.body.ok, true);
    const job = res.body.job;
    assert.match(job.id, /^[0-9a-f]{16}$/);
    assert.equal(job.status, 'waiting');
    assert.equal(job.sender.username, 'acc_a');
    assert.equal(job.receiver.username, 'acc_b');
    assert.equal(job.sender.userId, 101);
    assert.equal(job.receiver.userId, 202);
    const send = job.scripts.send;
    const recv = job.scripts.recv;
    assert.match(send, /^local J = \{ id = "[0-9a-f]{16}", k = "[0-9a-f]{24}", role = "send", peer = 202, url = "http:\/\/127\.0\.0\.1:\d+\/api\/inventory\/trade-test\/report" \}\n/);
    assert.match(recv, /^local J = \{ id = "[0-9a-f]{16}", k = "[0-9a-f]{24}", role = "recv", peer = 101, url = "http:\/\/127\.0\.0\.1:\d+\/api\/inventory\/trade-test\/report" \}\n/);
    assert.match(send, /loadstring/); // packed Lua from site/src/inventory/auto_trade_test.lua
  });

  test('rejects unknown, same and id-less accounts', async () => {
    const post = (body) => request(app).post('/api/inventory/trade-test/start').set('Content-Type', 'application/json').send(body);
    assert.equal((await post({ sender: 'acc_a', receiver: 'acc_a' })).status, 400);
    assert.equal((await post({ sender: 'acc_a', receiver: 'nobody' })).status, 400);
    const noId = await post({ sender: 'acc_a', receiver: 'acc_no_id' });
    assert.equal(noId.status, 400);
    assert.equal(noId.body.error, 'missing_roblox_id');
    assert.equal((await post({})).status, 400);
  });

  test('report flow: peer flag, steps, done status, unknown job rejected', async () => {
    const started = await request(app)
      .post('/api/inventory/trade-test/start')
      .set('Content-Type', 'application/json')
      .send({ sender: 'acc_a', receiver: 'acc_b' });
    const job = started.body.job;
    const k = job.scripts.send.match(/k = "([0-9a-f]+)"/)[1];
    const report = (body) => request(app).post('/api/inventory/trade-test/report').set('Content-Type', 'application/json').send(body);

    let r = await report({ id: job.id, k, rid: 101, s: 'start', ok: 1, m: 'send' });
    assert.deepEqual(r.body, { ok: true, peer: 0, stop: 0 });
    r = await report({ id: job.id, k, rid: 202, s: 'start', ok: 1, m: 'recv' });
    assert.equal(r.body.peer, 1); // both sides started → sender can send the offer

    await report({ id: job.id, k, rid: 101, s: 'offer', ok: 1, m: 'sent' });
    await report({ id: job.id, k, rid: 202, s: 'accept', ok: 1, m: 'pressed Yes, handler called (Activated x1)' });
    await report({ id: job.id, k, rid: 101, s: 'add', ok: 1, m: 'added' });
    await report({ id: job.id, k, rid: 101, s: 'ready', ok: 1, m: 'ready' });
    let mid = await request(app).get('/api/inventory/trade-test/job?id=' + job.id);
    assert.equal(mid.status, 200);
    assert.equal(mid.body.job.status, 'running');
    assert.equal(mid.body.job.steps.length, 6);
    assert.equal(mid.body.job.steps[0].who, 'sender');
    assert.equal(mid.body.job.steps[1].who, 'receiver');

    await report({ id: job.id, k, rid: 101, s: 'confirm', ok: 1, m: 'confirmed' });
    r = await report({ id: job.id, k, rid: 101, s: 'end', ok: 1, m: 'completed' });
    assert.equal(r.body.ok, true);
    const done = await request(app).get('/api/inventory/trade-test/job?id=' + job.id);
    assert.equal(done.body.job.status, 'done');
    assert.equal(done.body.job.steps.at(-1).s, 'end');
    assert.equal(done.body.job.steps.at(-1).ok, true);

    const bad = await report({ id: job.id, k: 'wrong', rid: 101, s: 'start', ok: 1, m: 'x' });
    assert.equal(bad.status, 404);
    assert.equal((await report({ id: 'nope', k, rid: 101, s: 'start', ok: 1, m: 'x' })).status, 404);
  });

  test('failed end marks the job failed; stop requests stop flag for the script', async () => {
    const started = await request(app)
      .post('/api/inventory/trade-test/start')
      .set('Content-Type', 'application/json')
      .send({ sender: 'acc_a', receiver: 'acc_b' });
    const job = started.body.job;
    const k = job.scripts.send.match(/k = "([0-9a-f]+)"/)[1];
    const stop = await request(app)
      .post('/api/inventory/trade-test/stop')
      .set('Content-Type', 'application/json')
      .send({ id: job.id });
    assert.equal(stop.status, 200);
    assert.equal(stop.body.job.stopRequested, true);
    const report = (body) => request(app).post('/api/inventory/trade-test/report').set('Content-Type', 'application/json').send(body);
    const r = await report({ id: job.id, k, rid: 101, s: 'end', ok: 0, m: 'stopped' });
    assert.equal(r.body.stop, 0); // job finished
    assert.equal(r.body.peer, 0);
    const got = await request(app).get('/api/inventory/trade-test/job?id=' + job.id);
    assert.equal(got.body.job.status, 'stopped');
  });

  test('jobs list is owner-scoped and hides other owners', async () => {
    await request(app)
      .post('/api/inventory/trade-test/start')
      .set('Content-Type', 'application/json')
      .send({ sender: 'acc_a', receiver: 'acc_b' });
    const res = await request(app).get('/api/inventory/trade-test/jobs');
    assert.equal(res.status, 200);
    assert.equal(res.body.jobs.length, 1);
    assert.equal(res.body.jobs[0].scripts, undefined);
    assert.equal(res.body.jobs[0].k, undefined);
  });

  test('inventory page source, built view and assets carry the Auto Trade section', () => {
    const src = fs.readFileSync(path.join(__dirname, '..', 'src', 'inventory', 'fishit_tracker.source.ejs'), 'utf8');
    const view = fs.readFileSync(path.join(__dirname, '..', 'views', 'fishit_tracker.ejs'), 'utf8');
    const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'src', 'inventoryAssetManifest.json'), 'utf8'));
    const js = fs.readFileSync(path.join(__dirname, '..', 'public', 'assets', manifest.js), 'utf8');
    const css = fs.readFileSync(path.join(__dirname, '..', 'public', 'assets', manifest.css), 'utf8');
    for (const html of [src, view]) {
      assert.match(html, /data-inventory-section="autotrade"/);
      assert.match(html, /id="inventoryAutoTradePanel"/);
      assert.match(html, /id="autotradeStartBtn"/);
      assert.match(html, /id="autotradeScriptSend"/);
      assert.match(html, /id="autotradeLog"/);
    }
    assert.match(js, /autoTradeStart/);
    assert.match(js, /\/api\/inventory\/trade-test\//);
    assert.match(css, /\.autotrade-card/);
    assert.match(view, /Auto Trade/);
  });

  test('tracked Lua test script ships with the site and the dist copy matches', () => {
    const siteLua = fs.readFileSync(path.join(__dirname, '..', 'src', 'inventory', 'auto_trade_test.lua'), 'utf8');
    const distPacked = fs.readFileSync(path.join(__dirname, '..', '..', 'dist', 'auto_trade_test_packed.lua'), 'utf8');
    const distPlain = fs.readFileSync(path.join(__dirname, '..', '..', 'dist', 'auto_trade_test.lua'), 'utf8');
    assert.equal(siteLua, distPacked);
    assert.match(siteLua, /local h = "[0-9a-f]+"/);
    assert.match(distPlain, /Net:RemoteFunction\("Trading\//);
    assert.doesNotMatch(distPlain.split('\n').slice(10).join('\n'), /getconnections|firesignal|getgenv|TradeData\.Remotes/);
    assert.equal(/[^\x00-\x7f]/.test(distPlain.slice(0, 1)), false); // no BOM
  });
});
