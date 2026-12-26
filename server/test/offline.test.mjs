import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import http from 'node:http';
import { JobQueue } from '../lib/queue.mjs';
import { ReconcileStore } from '../lib/reconcile.mjs';

const dir = mkdtempSync(join(tmpdir(), 'picnic-offline-test-'));
const queuePath = join(dir, 'queue.jsonl');
const reconcileDir = join(dir, 'reconcile');
const TOKEN = 'offline-test-token';
writeFileSync(join(dir, 'token'), TOKEN);
Object.assign(process.env, {
  PICNIC_TOKEN_PATH: join(dir, 'token'), PICNIC_QUEUE_PATH: queuePath,
  PICNIC_THUMBS_DIR: join(dir, 'thumbs'), PICNIC_RECONCILE_DIR: reconcileDir,
  PICNIC_REPLACE_DIR: join(dir, 'replace'),
});
const { createApp } = await import('../queue-server.mjs');
const store = new ReconcileStore(reconcileDir);

const servers = [];
async function start(options = {}) {
  const server = createApp({ spawnReconcile: () => {}, ...options });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  servers.push(server);
  return server;
}
const main = await start();
test.after(() => {
  for (const s of servers) { s.closeAllConnections(); s.close(); }
  rmSync(dir, { recursive: true, force: true });
});

const call = (method, path, body, server = main) => fetch(`http://127.0.0.1:${server.address().port}${path}`, {
  method, headers: { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' }, body,
});
const job = (filename) => JSON.stringify({ filename, creationDate: '2026-09-01T12:00:00Z', pixelWidth: 10, pixelHeight: 10 });
const tornFiles = () => readdirSync(dir).filter((f) => f.startsWith('queue.jsonl.torn-'));
const lines = () => readFileSync(queuePath, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));

test('S6: a torn last line does not break /queue, is preserved aside, and later appends stay whole', async () => {
  writeFileSync(queuePath, '');
  assert.equal((await call('POST', '/queue', job('A.JPG'))).status, 201);
  writeFileSync(queuePath, readFileSync(queuePath, 'utf8') + '{"id":"torn","filen');
  assert.equal((await call('GET', '/queue')).status, 200);
  assert.equal((await call('POST', '/queue', job('B.JPG'))).status, 201);
  assert.deepEqual(lines().map((j) => j.filename), ['A.JPG', 'B.JPG']);
  assert.equal(tornFiles().length, 1);
  assert.equal(readFileSync(join(dir, tornFiles()[0]), 'utf8'), '{"id":"torn","filen');
});

test('S6: startup repairs a torn tail; a complete job missing only its newline is kept', () => {
  const path = join(dir, 'start.jsonl');
  writeFileSync(path, '{"id":"a"}\n{"id":"b"}');
  const q = new JobQueue(path);
  q.append({ id: 'c' });
  assert.deepEqual(q.loadAll().map((j) => j.id), ['a', 'b', 'c']);
  writeFileSync(path, '{"id":"a"}\n{"id":');
  assert.deepEqual(new JobQueue(path).loadAll().map((j) => j.id), ['a']);
  assert.equal(readFileSync(path, 'utf8'), '{"id":"a"}\n');
});

test('S6: a corrupt line in the middle still fails loudly', () => {
  const path = join(dir, 'middle.jsonl');
  writeFileSync(path, '{"id":\n{"id":"b"}\n');
  assert.throws(() => new JobQueue(path).loadAll(), SyntaxError);
});

/** Sends a body in two halves `gapMs` apart; resolves the status, or 'cut' if the connection dies. */
function slowPost(server, path, headers, gapMs) {
  return new Promise((resolve) => {
    const req = http.request({
      host: '127.0.0.1', port: server.address().port, path, method: 'POST',
      headers: { authorization: `Bearer ${TOKEN}`, 'content-length': 4, ...headers },
    }, (res) => { res.resume(); resolve(res.statusCode); });
    req.on('error', () => resolve('cut'));
    req.write('{}');
    setTimeout(() => { if (!req.destroyed) req.end('  '); }, gapMs);
  });
}
const replaceHeaders = {
  'x-replace-id': 'slow-upload-1', 'x-filename': 'V.MOV', 'x-creation-date': '2026-12-01T10:00:00Z',
  'x-pixel-width': '1920', 'x-pixel-height': '1080',
};

test('S7: the server-wide request timeout allows a large upload to run for hours', () => {
  assert.ok(main.requestTimeout >= 60 * 60 * 1000, `requestTimeout ${main.requestTimeout}`);
});

test('S7: only /replace outlives the ordinary request timeout; a stalled upload is still cut', async () => {
  const server = await start({ requestTimeoutMs: 150, uploadIdleTimeoutMs: 2000 });
  assert.equal(await slowPost(server, '/queue', {}, 500), 'cut');
  // Not a real video, so the finished upload answers 400 from the probe -- what matters is that it finished.
  assert.equal(await slowPost(server, '/replace', replaceHeaders, 500), 400);
  const stalling = await start({ requestTimeoutMs: 150, uploadIdleTimeoutMs: 300 });
  assert.equal(await slowPost(stalling, '/replace', replaceHeaders, 1500), 'cut');
  await new Promise((r) => setTimeout(r, 200)); // the server cleans up after the client sees the cut
  assert.deepEqual(readdirSync(join(dir, 'replace')), []);
});

test('S12: re-sending a confirm does not remove a second photo from the manifest', async () => {
  const month = '2026-09';
  const manifest = () => store.loadManifest(month).map((a) => a.filename);
  const plant = () => {
    store.resetForRescan(month);
    store.saveManifest(month, [{ filename: 'P0' }, { filename: 'P1' }, { filename: 'P2' }]);
    store.saveMatched(month, [{ photoId: 'G0', phoneIndex: 0, filename: 'P0', captureDateMs: 1, pixelWidth: 1, pixelHeight: 1 }]);
  };
  const confirm = () => call('POST', `/reconcile/${month}/confirm`, JSON.stringify({ ids: ['G0'], phoneDeleted: [0] }));
  plant();
  assert.equal((await confirm()).status, 200);
  assert.equal((await confirm()).status, 200);
  assert.deepEqual(manifest(), ['P1', 'P2']);
  plant(); // a new scan's manifest is filtered again
  assert.equal((await confirm()).status, 200);
  assert.deepEqual(manifest(), ['P1', 'P2']);
});

test('S13: a malformed JSON body is a 400, a corrupt server file stays a 500', async () => {
  for (const path of ['/queue', '/trim-scan-report', '/diag/hangs']) {
    assert.equal((await call('POST', path, '{"a":')).status, 400, path);
  }
  writeFileSync(queuePath, 'not json\n');
  assert.equal((await call('GET', '/queue')).status, 500);
  writeFileSync(queuePath, '');
});
