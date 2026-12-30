import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync, utimesSync, readdirSync, readlinkSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { get } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const dir = mkdtempSync(join(tmpdir(), 'picnic-pace-test-'));
const activeDir = join(dir, 'active');
const thumbsDir = join(dir, 'thumbs');
const videoDir = join(dir, 'albums', 'al', 'video');
for (const d of [activeDir, thumbsDir, videoDir]) mkdirSync(d, { recursive: true });
writeFileSync(join(dir, 'token'), 't');
process.env.PICNIC_TOKEN_PATH = join(dir, 'token');
process.env.PICNIC_QUEUE_PATH = join(dir, 'queue.jsonl');
process.env.PICNIC_THUMBS_DIR = thumbsDir;
process.env.PICNIC_ALBUMS_DIR = join(dir, 'albums');
process.env.SUPERAPP_ACTIVE_DIR = activeDir;

const { createApp } = await import('../queue-server.mjs');
const server = createApp();
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
test.after(() => {
  server.closeAllConnections();
  server.close();
  rmSync(dir, { recursive: true, force: true });
});

const file = (path, size) => {
  const bytes = randomBytes(size);
  writeFileSync(path, bytes);
  return bytes;
};
const thumb = file(join(thumbsDir, 'ab.jpg'), 64 * 1024);
const video = file(join(videoDir, 'clip.mp4'), 512 * 1024);
const big = file(join(videoDir, 'big.mp4'), 16 * 1024 * 1024);

const marker = (ip) => join(activeDir, ip);
/** Marks `ip` as having used the Superapp `agoMs` ago. */
function use(ip, agoMs = 0) {
  writeFileSync(marker(ip), '');
  const at = new Date(Date.now() - agoMs);
  utimesSync(marker(ip), at, at);
}
const quiet = () => rmSync(activeDir, { recursive: true, force: true });
test.beforeEach(() => { quiet(); mkdirSync(activeDir); });

function open(path, { from = '127.0.0.1', headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const req = get({
      host: '127.0.0.1', port: server.address().port, path, localAddress: from, agent: false,
      headers: { Authorization: 'Bearer t', ...headers },
    }, (res) => resolve({ req, res }));
    req.on('error', reject);
  });
}
async function download(path, options) {
  const started = Date.now();
  const { res } = await open(path, options);
  const chunks = [];
  for await (const c of res) chunks.push(c);
  const { date, ...headers } = res.headers;
  return { status: res.statusCode, headers, body: Buffer.concat(chunks), ms: Date.now() - started };
}
const videoOpen = () => readdirSync('/proc/self/fd').some((fd) => {
  try {
    return readlinkSync(`/proc/self/fd/${fd}`).startsWith(videoDir);
  } catch (e) {
    if (e.code !== 'ENOENT') throw e; // the listing's own fd is already closed
    return false;
  }
});

test('idle IP gets full speed, with a missing directory too', async () => {
  const idle = await download('/thumb/ab');
  quiet();
  const noDir = await download('/thumb/ab');
  for (const r of [idle, noDir]) {
    assert.ok(r.body.equals(thumb));
    assert.ok(r.ms < 500, `${r.ms}ms`);
  }
});

test('a mark older than 20s is not in use', async () => {
  use('127.0.0.1', 21_000);
  assert.ok((await download('/thumb/ab')).ms < 500);
});

test('active IP is paced, same bytes and headers; another IP is not', async () => {
  const idle = await download('/thumb/ab');
  use('127.0.0.1');
  const [paced, other] = await Promise.all([download('/thumb/ab'), download('/thumb/ab', { from: '127.0.0.2' })]);
  assert.ok(paced.ms > 1500 && paced.ms < 3500, `${paced.ms}ms`);
  assert.ok(other.ms < 500, `${other.ms}ms`);
  assert.ok(paced.body.equals(thumb));
  assert.equal(paced.status, idle.status);
  assert.deepEqual(paced.headers, idle.headers);
});

test('concurrent responses share one rate', async () => {
  use('127.0.0.1');
  const both = await Promise.all([download('/thumb/ab'), download('/thumb/ab')]);
  for (const r of both) assert.ok(r.body.equals(thumb));
  const ms = Math.max(...both.map((r) => r.ms));
  assert.ok(ms > 3400, `${ms}ms for 128KB`);
});

test('Range request is paced and intact', async () => {
  use('127.0.0.1');
  const r = await download('/album/al/video/clip', { headers: { Range: 'bytes=100-49251' } });
  assert.equal(r.status, 206);
  assert.equal(r.headers['content-range'], `bytes 100-49251/${video.length}`);
  assert.equal(r.headers['content-length'], '49152');
  assert.ok(r.body.equals(video.subarray(100, 49252)));
  assert.ok(r.ms > 1000, `${r.ms}ms`);
});

test('speeds up once the Superapp goes quiet', async () => {
  use('127.0.0.1', 19_000); // expires 1s from now; paced to the end it would take 16s
  const r = await download('/album/al/video/clip');
  assert.ok(r.body.equals(video));
  assert.ok(r.ms > 800 && r.ms < 4000, `${r.ms}ms`);
});

test('a full-speed response slows when the Superapp becomes active', async () => {
  const { res } = await open('/album/al/video/big');
  const chunks = [];
  let got = 0;
  res.on('data', (c) => { chunks.push(c); got += c.length; });
  res.pause();
  await sleep(200); // server is now blocked on backpressure, most of the file unsent
  use('127.0.0.1');
  res.resume();
  await sleep(1500);
  assert.ok(got < big.length, `all ${got} bytes arrived while in use`);
  const before = got;
  await sleep(500);
  assert.ok(got > before, 'stalled');
  assert.ok(got - before < 40 * 1024, `${got - before} bytes in 500ms`);
  quiet();
  await new Promise((resolve) => res.on('end', resolve));
  assert.ok(Buffer.concat(chunks).equals(big));
});

test('a disconnect stops pacing and closes the file', async () => {
  use('127.0.0.1');
  const { req, res } = await open('/album/al/video/big');
  res.on('error', () => {});
  await new Promise((resolve) => res.once('data', resolve));
  assert.ok(videoOpen());
  req.destroy();
  await sleep(300);
  assert.ok(!videoOpen(), 'file still open');
});

test('a 15s idle poll keeps the IP in use', async () => {
  use('127.0.0.1', 16_000);
  const r = await download('/album/al/video/clip', { headers: { Range: 'bytes=0-32767' } });
  assert.ok(r.ms > 700, `${r.ms}ms`);
});
