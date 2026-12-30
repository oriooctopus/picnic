// Acceptance tests for the durable event log (~/.claude/rules/durable-data.md). Each one names the loss it guards against.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const dir = mkdtempSync(join(tmpdir(), 'picnic-durable-'));
const TOKEN = 'test-token';
writeFileSync(join(dir, 'token'), TOKEN);
process.env.PICNIC_TOKEN_PATH = join(dir, 'token');
process.env.PICNIC_QUEUE_PATH = join(dir, 'queue.jsonl');
process.env.PICNIC_THUMBS_DIR = join(dir, 'thumbs');
process.env.PICNIC_ALBUMS_DIR = join(dir, 'albums');
process.env.PICNIC_SWIPES_PATH = join(dir, 'swipes.jsonl');
process.env.PICNIC_EVENTS_PATH = join(dir, 'events.jsonl');
const { createApp } = await import('../queue-server.mjs');

let server, base;
async function start() {
  server = createApp();
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${server.address().port}`;
}
const stop = () => new Promise((r) => { server.closeAllConnections?.(); server.close(r); });
const restart = async () => { await stop(); await start(); };
await start();
test.after(async () => { await stop(); rmSync(dir, { recursive: true, force: true }); });

const call = async (method, path, body, headers = {}) => {
  const r = await fetch(base + path, { method, headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${TOKEN}`, ...headers }, body: body === undefined ? undefined : JSON.stringify(body) });
  const text = await r.text();
  return { status: r.status, body: text ? JSON.parse(text) : null };
};
const install = (id, highestSeq, waiting = 0) => ({ installId: id, build: '100', highestSeq, waiting });
const ev = (id, seq, extra = {}) => ({ eventId: `${id}-${seq}`, installId: id, seq, build: '100', at: new Date(1.8e12 + seq * 1000).toISOString(), kind: 'swipe', itemId: `item-${id}-${seq}`, monthKey: '2026-12', state: 'kept', ...extra });
const send = (id, events, highestSeq = Math.max(0, ...events.map((e) => e?.seq ?? 0))) => call('POST', '/events', { install: install(id, highestSeq, events.length), events });
const onDisk = () => (existsSync(process.env.PICNIC_EVENTS_PATH) ? readFileSync(process.env.PICNIC_EVENTS_PATH, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : []);
const decision = async (key) => (await call('GET', '/album/alb')).body.items.find((i) => i.mediaKey === key).decision;
const album = await call('POST', '/album/alb/items', { items: [['p1', ['http://x/1', 1, 1], 1], ['p2', ['http://x/2', 1, 1], 2], ['p3', ['http://x/3', 1, 1], 3]] });
assert.equal(album.status, 200);

test('the receipt names every id, and every one is in the file', async () => {
  const events = [ev('A', 1), ev('A', 2), ev('A', 3)];
  const r = await send('A', events);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.held.sort(), ['A-1', 'A-2', 'A-3']);
  assert.deepEqual(r.body.problems, []);
  assert.deepEqual(onDisk().filter((e) => e.installId === 'A').map((e) => [e.eventId, e.seq, e.itemId, e.state]), events.map((e) => [e.eventId, e.seq, e.itemId, e.state]));
  assert.equal(r.body.install.held, 3); assert.equal(r.body.install.highestSeq, 3); assert.equal(r.body.install.missingCount, 0);
});

test('a lost reply: the same batch again is held again and stored once', async () => {
  const before = onDisk().length;
  const r = await send('A', [ev('A', 1), ev('A', 2), ev('A', 3)]);
  assert.deepEqual(r.body.held.sort(), ['A-1', 'A-2', 'A-3']);
  assert.equal(onDisk().length, before);
});

test('one bad event never blocks the good ones, and is itself kept raw', async () => {
  const r = await send('B', [ev('B', 1), ev('B', 2, { state: 'exploded', note: 'keep me' }), ev('B', 3)]);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.held.sort(), ['B-1', 'B-2', 'B-3']);
  assert.deepEqual(r.body.problems.map((p) => p.eventId), ['B-2']);
  const raw = onDisk().find((e) => e.eventId === 'B-2');
  assert.equal(raw.state, 'exploded'); assert.equal(raw.note, 'keep me');
  assert.equal(r.body.install.missingCount, 0);
});

test('an event with no id is kept raw and reported by position, never named as held', async () => {
  const r = await send('N', [{ kind: 'swipe', itemId: 'nameless' }, ev('N', 1)], 1);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.held, ['N-1']);
  assert.equal(r.body.problems[0].index, 0);
  assert.ok(readFileSync(process.env.PICNIC_EVENTS_PATH, 'utf8').includes('nameless'));
});

test('a gap is named, from the phone count alone, and clears when the events arrive late', async () => {
  let r = await send('C', [ev('C', 1), ev('C', 5)], 7);
  assert.deepEqual(r.body.install.missing, [[2, 4], [6, 7]]); assert.equal(r.body.install.missingCount, 5);
  r = await call('POST', '/events', { install: install('C', 7), events: [] });
  assert.equal(r.status, 200); assert.equal(r.body.install.missingCount, 5, 'a check-in with nothing to send still says what is missing');
  await restart();
  r = await send('C', [ev('C', 7), ev('C', 3), ev('C', 2), ev('C', 4), ev('C', 6)], 7);
  assert.deepEqual(r.body.install.missing, []);
});

test('two different events on one sequence number are both kept and flagged', async () => {
  await send('D', [ev('D', 1)]);
  const r = await send('D', [ev('D', 1, { eventId: 'D-1-again', state: 'markedForDelete' })]);
  assert.deepEqual(r.body.held, ['D-1-again']); assert.equal(r.body.problems[0].eventId, 'D-1-again');
  assert.equal(onDisk().filter((e) => e.installId === 'D').length, 2);
});

test('album swipes: applied, newest wins whatever the arrival order, undo is a new event', async () => {
  const d = (seq, key, dec) => ev('E', seq, { kind: 'albumDecision', albumId: 'alb', mediaKey: key, decision: dec, itemId: undefined, state: undefined, monthKey: undefined });
  await send('E', [d(1, 'p1', 'keep'), d(2, 'p2', 'skip')]);
  assert.equal(await decision('p1'), 'keep'); assert.equal(await decision('p2'), 'skip');
  await send('E', [d(4, 'p1', null)]);
  assert.equal(await decision('p1'), null);
  await send('E', [d(3, 'p1', 'skip')]);
  assert.equal(await decision('p1'), null, 'an older event arriving late changes nothing');
  assert.equal(onDisk().filter((e) => e.installId === 'E').length, 4, 'all four are kept');
  const r = await send('E', [d(5, 'nosuch', 'keep')]);
  assert.deepEqual(r.body.held, ['E-5']); assert.equal(r.body.problems[0].eventId, 'E-5');
});

test('a crash after the raw write and before the album file is repaired on the next start', async () => {
  await stop();
  const e = ev('F', 1, { kind: 'albumDecision', albumId: 'alb', mediaKey: 'p3', decision: 'keep', at: new Date(1.9e12).toISOString() });
  writeFileSync(process.env.PICNIC_EVENTS_PATH, JSON.stringify({ ...e, receivedAt: e.at }) + '\n', { flag: 'a' });
  await start();
  assert.equal(await decision('p3'), 'keep');
});

test('old builds: the old album route still works, and is now in the add-only log', async () => {
  const n = onDisk().length;
  const r = await call('POST', '/album/alb/decision', { mediaKey: 'p2', decision: 'keep' }, { 'User-Agent': 'Picnic/99 CFNetwork/1 Darwin/1' });
  assert.equal(r.status, 200); assert.equal(r.body.ok, true); assert.equal(await decision('p2'), 'keep');
  const added = onDisk().slice(n);
  assert.equal(added.length, 1); assert.equal(added[0].installId, 'legacy'); assert.equal(added[0].mediaKey, 'p2'); assert.equal(added[0].decision, 'keep');
});

test('status names each install and flags a build too old to report, across a restart', async () => {
  await restart();
  const s = (await call('GET', '/events/status')).body;
  const c = s.installs.find((i) => i.installId === 'C');
  assert.equal(c.build, '100'); assert.equal(c.held, 7); assert.equal(c.missingCount, 0); assert.ok(Date.parse(c.lastContactAt));
  assert.ok(s.oldBuilds.some((o) => o.userAgent.startsWith('Picnic/99')));
  assert.ok(!s.installs.some((i) => i.installId === 'legacy'));
});

test('restore: an empty phone gets back every item, group and album decision', async () => {
  await send('G', [ev('G', 1), ev('G', 2, { itemId: 'item-G-1', state: 'markedForDelete' }), ev('G', 3, { kind: 'group', groupKey: 'g1', resolved: true })]);
  await call('POST', '/swipes', { events: [{ eventId: 'old-1', itemId: 'old-item', monthKey: '2026-11', state: 'kept', at: new Date(1.8e12).toISOString() }] });
  const r = (await call('GET', '/events/restore')).body;
  assert.equal(r.items['item-G-1'].state, 'markedForDelete'); assert.equal(r.items['old-item'].state, 'kept');
  assert.equal(r.groups.g1.resolved, true); assert.equal(r.albums.alb.decisions.p3.decision, 'keep');
});

test('a swipe already sent by an old build is still counted when the new build re-sends it with a number', async () => {
  await call('POST', '/swipes', { events: [{ eventId: 'H-1', itemId: 'h', monthKey: '2026-11', state: 'kept', at: new Date(1.8e12).toISOString() }] });
  const r = await send('H', [ev('H', 1, { itemId: 'h' })]);
  assert.deepEqual(r.body.held, ['H-1']); assert.equal(r.body.install.held, 1); assert.equal(r.body.install.missingCount, 0);
});
