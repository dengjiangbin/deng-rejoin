'use strict';

/**
 * Auto Trade (Test) — job store for the inventory page.
 *
 * A job is one trade test between two tracked accounts. The website asks the two
 * accounts' scripts (dist/auto_trade_test*.lua) to run: the sender (role "send")
 * offers one low-tier fish, the receiver (role "recv") accepts, both confirm, and
 * every step is POSTed back to /api/inventory/trade-test/report by the Lua script.
 * The job id + secret k act as the script's credential; the page polls the job
 * with the logged-in owner's session.
 */

const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const LUA_PATH = path.join(__dirname, 'inventory', 'auto_trade_test.lua');
const JOB_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_JOBS = 200;
const MAX_STEPS = 400;
const jobs = new Map();
let luaCache = null;

function loadLuaScript() {
  if (luaCache == null) luaCache = fs.readFileSync(LUA_PATH, 'utf8');
  return luaCache;
}

function luaString(value) {
  return '"' + String(value)
    .replace(/\\/g, '\\\\')
    .replace(/"/g, '\\"')
    .replace(/\r/g, '\\r')
    .replace(/\n/g, '\\n') + '"';
}

function luaJ({ id, k, role, peer, url }) {
  return 'local J = { id = ' + luaString(id)
    + ', k = ' + luaString(k)
    + ', role = ' + luaString(role)
    + ', peer = ' + Number(peer)
    + ', url = ' + luaString(url) + ' }\n';
}

function prune(now) {
  const cut = (now || Date.now()) - JOB_TTL_MS;
  for (const [id, job] of jobs) {
    if (job.createdAt < cut) jobs.delete(id);
  }
  if (jobs.size <= MAX_JOBS) return;
  const ids = [...jobs.values()].sort((a, b) => a.createdAt - b.createdAt).map((j) => j.id);
  while (jobs.size > MAX_JOBS && ids.length) jobs.delete(ids.shift());
}

function createJob({ ownerDiscordId, sender, receiver, origin }) {
  prune();
  const id = crypto.randomBytes(8).toString('hex');
  const k = crypto.randomBytes(12).toString('hex');
  const url = String(origin || '').replace(/\/+$/, '') + '/api/inventory/trade-test/report';
  const now = Date.now();
  const job = {
    id,
    k,
    url,
    ownerDiscordId: String(ownerDiscordId || ''),
    sender: { username: String(sender.username), userId: Number(sender.userId) },
    receiver: { username: String(receiver.username), userId: Number(receiver.userId) },
    status: 'waiting',
    stopRequested: false,
    steps: [],
    createdAt: now,
    updatedAt: now,
  };
  jobs.set(id, job);
  return job;
}

function getJob(id) {
  return jobs.get(String(id || '')) || null;
}

function publicJob(job, opts = {}) {
  if (!job) return null;
  const out = {
    id: job.id,
    sender: { username: job.sender.username, userId: job.sender.userId },
    receiver: { username: job.receiver.username, userId: job.receiver.userId },
    status: job.status,
    stopRequested: !!job.stopRequested,
    createdAt: job.createdAt,
    updatedAt: job.updatedAt,
    steps: job.steps.map((s) => ({ s: s.s, ok: s.ok, m: s.m, who: s.who, at: s.at })),
  };
  if (opts.withScripts) {
    out.scripts = {
      send: luaJ({ id: job.id, k: job.k, role: 'send', peer: job.receiver.userId, url: job.url }) + loadLuaScript(),
      recv: luaJ({ id: job.id, k: job.k, role: 'recv', peer: job.sender.userId, url: job.url }) + loadLuaScript(),
    };
  }
  return out;
}

function listJobs(ownerDiscordId) {
  prune();
  const owner = String(ownerDiscordId || '');
  return [...jobs.values()]
    .filter((j) => j.ownerDiscordId === owner)
    .sort((a, b) => b.createdAt - a.createdAt)
    .slice(0, 20)
    .map((j) => publicJob(j));
}

function stopJob(id, ownerDiscordId) {
  const job = getJob(id);
  if (!job || job.ownerDiscordId !== String(ownerDiscordId || '')) return null;
  job.stopRequested = true;
  job.updatedAt = Date.now();
  return job;
}

function roleOf(job, rid) {
  const id = Number(rid);
  if (Number.isFinite(id)) {
    if (id === job.sender.userId) return 'sender';
    if (id === job.receiver.userId) return 'receiver';
  }
  return null;
}

function peerReady(job) {
  let sender = false;
  let receiver = false;
  for (const st of job.steps) {
    if (st.who === 'sender') sender = true;
    if (st.who === 'receiver') receiver = true;
  }
  return sender && receiver;
}

/**
 * Adds one step sent by the Lua script. Returns the JSON reply the script expects:
 * { ok, peer, stop } — peer=1 tells the sender/recv the other side has started,
 * stop=1 tells the script to stop (the website Stop button).
 * Returns null when the job id/key is unknown.
 */
function addReport(body) {
  const b = body && typeof body === 'object' ? body : {};
  const job = getJob(b.id);
  if (!job || String(b.k || '') !== job.k) return null;
  const s = String(b.s || '').slice(0, 32);
  const ok = b.ok === 1 || b.ok === true || b.ok === '1';
  const m = String(b.m == null ? '' : b.m).slice(0, 240);
  const who = roleOf(job, b.rid);
  const now = Date.now();
  job.steps.push({ s, ok, m, who, at: now });
  if (job.steps.length > MAX_STEPS) job.steps.splice(0, job.steps.length - MAX_STEPS);
  if (s === 'end') {
    if (ok) job.status = 'done';
    else if (job.stopRequested) job.status = 'stopped';
    else job.status = 'failed';
    job.endedAt = now;
  } else if (job.status === 'waiting') {
    job.status = 'running';
  }
  job.updatedAt = now;
  const finished = job.status === 'done' || job.status === 'failed' || job.status === 'stopped';
  return {
    ok: true,
    peer: peerReady(job) ? 1 : 0,
    stop: job.stopRequested && !finished ? 1 : 0,
  };
}

function resetForTests() {
  jobs.clear();
  luaCache = null;
}

module.exports = {
  luaString,
  luaJ,
  createJob,
  getJob,
  publicJob,
  listJobs,
  stopJob,
  addReport,
  resetForTests,
  LUA_PATH,
};
