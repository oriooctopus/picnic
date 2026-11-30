import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn } from 'node:child_process';
import { ReconcileStore } from '../lib/reconcile.mjs';

// Exercises attachReconcileExitHandler directly against small fake child
// processes (`node -e ...`) instead of a real worker.mjs/CDP/browser crash --
// see its doc comment in queue-server.mjs for why it's split out testably.
const dir = mkdtempSync(join(tmpdir(), 'picnic-reconcile-crash-test-'));
const tokenPath = join(dir, 'token');
const reconcileDir = join(dir, 'reconcile');
writeFileSync(tokenPath, 'x');

process.env.PICNIC_TOKEN_PATH = tokenPath;
process.env.PICNIC_QUEUE_PATH = join(dir, 'queue.jsonl');
process.env.PICNIC_THUMBS_DIR = join(dir, 'thumbs');
process.env.PICNIC_RECONCILE_DIR = reconcileDir;

const { attachReconcileExitHandler } = await import('../queue-server.mjs');
const store = new ReconcileStore(reconcileDir);

test.after(() => rmSync(dir, { recursive: true, force: true }));

function waitExit(child) {
  return new Promise((resolve) => child.on('exit', resolve));
}

test('attachReconcileExitHandler marks the month failed with an error when the worker exits non-zero', async () => {
  const month = '2026-08';
  store.saveStatus(month, 'scanning');
  const child = spawn(process.execPath, ['-e', 'process.exit(7)']);
  attachReconcileExitHandler(child, 'scan', month, '/tmp/fake-reconcile-log.log');
  await waitExit(child);
  // Our handler is registered before waitExit's listener, so 'exit'
  // listeners already ran synchronously in order by the time the await
  // above resolves -- no extra tick needed, but assert on the persisted
  // files (not an in-memory flag) since that's what GET /reconcile/:month
  // actually reads.
  assert.equal(store.loadStatus(month), 'failed');
  assert.match(store.loadError(month), /reconcile scan worker exited with code 7/);
  assert.match(store.loadError(month), /fake-reconcile-log\.log/);
});

test('attachReconcileExitHandler leaves status untouched on a clean exit (code 0)', async () => {
  const month = '2026-07';
  store.saveStatus(month, 'scanning');
  const child = spawn(process.execPath, ['-e', 'process.exit(0)']);
  attachReconcileExitHandler(child, 'scan', month, '/tmp/fake-reconcile-log.log');
  await waitExit(child);
  assert.equal(store.loadStatus(month), 'scanning');
  assert.equal(store.loadError(month), null);
});

test('attachReconcileExitHandler records a signal kill distinctly from a plain exit code', async () => {
  const month = '2026-06';
  store.saveStatus(month, 'scanning');
  const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)']);
  attachReconcileExitHandler(child, 'trash', month, '/tmp/fake-reconcile-log.log');
  child.kill('SIGKILL');
  await waitExit(child);
  assert.equal(store.loadStatus(month), 'failed');
  assert.match(store.loadError(month), /killed by signal SIGKILL/);
});

// ---- phone push when a scan finishes: exactly one, never on failure ----

function fakeExit(code) {
  return spawn(process.execPath, ['-e', `process.exit(${code})`]);
}

test('a scan that finishes ready pushes exactly once, with month and candidate count', async () => {
  const month = '2026-11';
  store.resetForRescan(month);
  store.saveStatus(month, 'ready');
  store.appendCandidate(month, { photoId: 'a', status: 'candidate' });
  store.appendCandidate(month, { photoId: 'b', status: 'candidate' });
  const pushes = [];
  const child = fakeExit(0);
  attachReconcileExitHandler(child, 'scan', month, '/tmp/x.log', async (m, n) => { pushes.push([m, n]); });
  await waitExit(child);
  assert.deepEqual(pushes, [['2026-11', 2]]);
  // A second exit for the same scan (re-attach, retry) must not push again.
  const again = fakeExit(0);
  attachReconcileExitHandler(again, 'scan', month, '/tmp/x.log', async (m, n) => { pushes.push([m, n]); });
  await waitExit(again);
  assert.equal(pushes.length, 1);
  // A new scan (resetForRescan) may push again.
  store.resetForRescan(month);
  store.saveStatus(month, 'ready');
  const next = fakeExit(0);
  attachReconcileExitHandler(next, 'scan', month, '/tmp/x.log', async (m, n) => { pushes.push([m, n]); });
  await waitExit(next);
  assert.equal(pushes.length, 2);
});

test('a failing scan never pushes, however many times it fails', async () => {
  const month = '2026-10';
  store.resetForRescan(month);
  store.saveStatus(month, 'scanning');
  const pushes = [];
  for (let i = 0; i < 3; i++) {
    const child = fakeExit(1);
    attachReconcileExitHandler(child, 'scan', month, '/tmp/x.log', async () => { pushes.push(1); });
    await waitExit(child);
  }
  assert.equal(store.loadStatus(month), 'failed');
  assert.equal(pushes.length, 0);
});

test('a trash worker finishing never pushes', async () => {
  const month = '2026-09';
  store.saveStatus(month, 'ready');
  const pushes = [];
  const child = fakeExit(0);
  attachReconcileExitHandler(child, 'trash', month, '/tmp/x.log', async () => { pushes.push(1); });
  await waitExit(child);
  assert.equal(pushes.length, 0);
});

test('a push that throws does not break the handler and is not retried', async () => {
  const month = '2026-08x'.slice(0, 7);
  store.resetForRescan(month);
  store.saveStatus(month, 'ready');
  let calls = 0;
  const child = fakeExit(0);
  attachReconcileExitHandler(child, 'scan', month, '/tmp/x.log', async () => { calls++; throw new Error('down'); });
  await waitExit(child);
  await new Promise((r) => setImmediate(r));
  assert.equal(calls, 1);
  assert.equal(store.wasPushed(month), true);
});

test('pushScanReady posts the month label and count to push/send', async () => {
  const { createServer } = await import('node:http');
  const got = [];
  const srv = createServer((req, res) => {
    let b = ''; req.on('data', (c) => (b += c)); req.on('end', () => { got.push(JSON.parse(b)); res.end('ok'); });
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  process.env.PICNIC_PUSH_URL = `http://127.0.0.1:${srv.address().port}/push/send`;
  // PUSH_URL is read at import time, so import a fresh copy of the module.
  const fresh = await import(`../queue-server.mjs?push=${Date.now()}`);
  await fresh.pushScanReady('2026-11', 12);
  srv.close();
  assert.equal(got[0].body, 'Nov: 12 to review');
  assert.deepEqual(got[0].data, { picnicReconcile: '2026-11' });
});
