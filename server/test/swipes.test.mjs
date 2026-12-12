import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, appendFileSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, basename } from 'node:path';
import { SwipeLog } from '../lib/swipes.mjs';

const dir = mkdtempSync(join(tmpdir(), 'picnic-swipes-test-'));
const TOKEN = 'swipes-test-token';
writeFileSync(join(dir, 'token'), TOKEN);
process.env.PICNIC_TOKEN_PATH = join(dir, 'token');
process.env.PICNIC_QUEUE_PATH = join(dir, 'queue.jsonl');
process.env.PICNIC_THUMBS_DIR = join(dir, 'thumbs');
process.env.PICNIC_SWIPES_PATH = join(dir, 'route-swipes.jsonl');

const ev = (eventId, itemId, state, at, extra = {}) => ({ eventId, itemId, monthKey: '2026-12', state, at, ...extra });
let n = 0;
const fresh = () => join(dir, `swipes-${n++}.jsonl`);

test('append is idempotent by eventId and survives reload', () => {
  const p = fresh();
  const log = new SwipeLog(p);
  const batch = [ev('e1', 'a', 'kept', '2026-12-01T00:00:00Z'), ev('e2', 'b', 'markedForDelete', '2026-12-01T00:00:01Z')];
  assert.deepEqual(log.append(batch), { accepted: 2, duplicates: 0 });
  assert.deepEqual(log.append(batch), { accepted: 0, duplicates: 2 });
  assert.deepEqual(log.append([ev('e3', 'a', 'skipped', '2026-12-01T00:00:02Z'), ev('e3', 'a', 'skipped', '2026-12-01T00:00:02Z')]), { accepted: 1, duplicates: 1 });
  assert.equal(readFileSync(p, 'utf8').trim().split('\n').length, 3);
  const reloaded = new SwipeLog(p);
  assert.deepEqual(reloaded.append(batch), { accepted: 0, duplicates: 2 });
  assert.equal(JSON.parse(readFileSync(p, 'utf8').split('\n')[0]).receivedAt.length > 10, true);
});

test('a torn final line is preserved in a sidecar, truncated, and later appends reload cleanly', () => {
  const p = fresh();
  new SwipeLog(p).append([ev('e1', 'a', 'kept', '2026-12-01T00:00:00Z')]);
  appendFileSync(p, '{"eventId":"torn","ite');
  const errs = [];
  const orig = console.error;
  console.error = (...a) => errs.push(a.join(' '));
  let log;
  try { log = new SwipeLog(p); } finally { console.error = orig; }
  assert.equal(errs.length, 1);
  assert.match(errs[0], /torn final line/);
  assert.deepEqual(Object.keys(log.latest()), ['a']);
  const sidecars = readdirSync(dir).filter((f) => f.startsWith(`${basename(p)}.torn-`));
  assert.equal(sidecars.length, 1);
  assert.equal(readFileSync(join(dir, sidecars[0]), 'utf8'), '{"eventId":"torn","ite');
  log.append([ev('e2', 'b', 'kept', '2026-12-01T00:00:01Z')]);
  const reloaded = new SwipeLog(p);
  assert.deepEqual(Object.keys(reloaded.latest()).sort(), ['a', 'b']);
  assert.equal(readFileSync(p, 'utf8').split('\n').filter(Boolean).length, 2);
});

test('an unparsable line mid-file throws', () => {
  const p = fresh();
  writeFileSync(p, `${JSON.stringify(ev('e1', 'a', 'kept', '2026-12-01T00:00:00Z'))}\nnot json\n${JSON.stringify(ev('e2', 'b', 'kept', '2026-12-01T00:00:00Z'))}\n`);
  assert.throws(() => new SwipeLog(p), /line 2 is corrupt/);
});

test('an invalid event rejects the whole batch and writes nothing', () => {
  const p = fresh();
  const log = new SwipeLog(p);
  const good = ev('e1', 'a', 'kept', '2026-12-01T00:00:00Z');
  for (const bad of [
    ev('e2', 'b', 'bogus', '2026-12-01T00:00:00Z'),
    ev('x'.repeat(65), 'b', 'kept', '2026-12-01T00:00:00Z'),
    ev('e2', 'b', 'kept', 'not a date'),
    { ...ev('e2', 'b', 'kept', '2026-12-01T00:00:00Z'), itemId: 5 },
  ]) assert.throws(() => log.append([good, bad]), /invalid swipe event/);
  assert.throws(() => log.append('nope'), /array/);
  assert.equal(log.events.length, 0);
  assert.deepEqual(log.append([good]), { accepted: 1, duplicates: 0 });
});

test('latest() takes the last event per item by at, ties by file order', () => {
  const log = new SwipeLog(fresh());
  log.append([
    ev('e1', 'a', 'kept', '2026-12-01T00:00:05Z'),
    ev('e2', 'a', 'unsorted', '2026-12-01T00:00:09Z'),
    ev('e3', 'a', 'markedForDelete', '2026-12-01T00:00:01Z'),
    ev('e4', 'b', 'kept', '2026-12-01T00:00:01Z'),
    ev('e5', 'b', 'skipped', '2026-12-01T00:00:01Z', { asset: { creationDate: '2026-01-01T00:00:00Z', pixelWidth: 10, pixelHeight: 20, mediaType: 'image' } }),
  ]);
  assert.deepEqual(log.latest(), {
    a: { state: 'unsorted', monthKey: '2026-12', at: '2026-12-01T00:00:09Z' },
    b: { state: 'skipped', monthKey: '2026-12', at: '2026-12-01T00:00:01Z' },
  });
});

const { createApp } = await import('../queue-server.mjs');
const server = createApp();
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${server.address().port}`;
test.after(() => { server.close(); rmSync(dir, { recursive: true, force: true }); });
const headers = { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' };
const post = (body, h = headers) => fetch(`${base}/swipes`, { method: 'POST', headers: h, body: JSON.stringify(body) });

test('routes: auth, resend reports duplicates, bad batch 400, latest', async () => {
  const events = [ev('r1', 'a', 'kept', '2026-12-01T00:00:00Z')];
  assert.equal((await post({ events }, { 'Content-Type': 'application/json' })).status, 401);
  assert.equal((await fetch(`${base}/swipes/latest`)).status, 401);
  const first = await post({ events });
  assert.equal(first.status, 200);
  assert.deepEqual(await first.json(), { accepted: 1, duplicates: 0 });
  assert.deepEqual(await (await post({ events })).json(), { accepted: 0, duplicates: 1 });
  assert.equal((await post({ events: [ev('r2', 'b', 'nope', '2026-12-01T00:00:00Z')] })).status, 400);
  assert.equal((await post({})).status, 400);
  const latest = await (await fetch(`${base}/swipes/latest`, { headers })).json();
  assert.deepEqual(latest, { items: { a: { state: 'kept', monthKey: '2026-12', at: '2026-12-01T00:00:00Z' } } });
});
