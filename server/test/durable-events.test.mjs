// Acceptance tests for the durable event log (~/.claude/rules/durable-data.md). Each one names the loss it guards against.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, existsSync, mkdirSync, renameSync, rmdirSync, statSync, appendFileSync, readdirSync } from 'node:fs';
import { spawn } from 'node:child_process';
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
const { AlbumStore } = await import('../lib/album.mjs');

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
const ev = (id, seq, extra = {}) => ({ eventId: `${id}-${seq}`, installId: id, seq, build: '100', at: new Date(1.7e12 + seq * 1000).toISOString(), kind: 'swipe', itemId: `item-${id}-${seq}`, monthKey: '2026-12', state: 'kept', ...extra });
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
  writeFileSync(process.env.PICNIC_EVENTS_PATH, JSON.stringify({ ...e, receivedAt: new Date().toISOString() }) + '\n', { flag: 'a' });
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
  await call('POST', '/swipes', { events: [{ eventId: 'old-1', itemId: 'old-item', monthKey: '2026-11', state: 'kept', at: new Date(1.7e12).toISOString() }] });
  const r = (await call('GET', '/events/restore')).body;
  assert.equal(r.items['item-G-1'].state, 'markedForDelete'); assert.equal(r.items['old-item'].state, 'kept');
  assert.equal(r.groups.g1.resolved, true); assert.equal(r.albums.alb.decisions.p3.decision, 'keep');
});

test('restore carries what another phone finds the photo by, from the newest record that has it', async () => {
  const asset = (pixelWidth) => ({ creationDate: '2025-05-01T10:00:00.000Z', pixelWidth, pixelHeight: 3, mediaType: 1 });
  await send('AS', [ev('AS', 1, { itemId: 'photo', asset: asset(1) }), ev('AS', 2, { itemId: 'photo', asset: asset(2) }),
    ev('AS', 3, { itemId: 'photo', state: 'skipped' }), ev('AS', 4, { itemId: 'bare' }),
    ev('AS', 5, { itemId: 'partial', asset: { pixelWidth: 4 } })]);
  const { items } = (await call('GET', '/events/restore')).body;
  assert.equal(items.photo.state, 'skipped');
  assert.deepEqual(items.photo.asset, asset(2));
  assert.deepEqual([Object.keys(items.bare), Object.keys(items.partial)], [['state', 'monthKey', 'at'], ['state', 'monthKey', 'at']]);
});

test('a swipe already sent by an old build is still counted when the new build re-sends it with a number', async () => {
  await call('POST', '/swipes', { events: [{ eventId: 'H-1', itemId: 'h', monthKey: '2026-11', state: 'kept', at: new Date(1.7e12).toISOString() }] });
  const r = await send('H', [ev('H', 1, { itemId: 'h' })]);
  assert.deepEqual(r.body.held, ['H-1']); assert.equal(r.body.install.held, 1); assert.equal(r.body.install.missingCount, 0);
});

const albumDecision = (id, seq, albumId, mediaKey, dec, extra = {}) => ev(id, seq, { kind: 'albumDecision', albumId, mediaKey, decision: dec, itemId: undefined, state: undefined, monthKey: undefined, ...extra });
const item = (key) => [key, [`http://x/${key}`, 1, 1], 1];

test('storage failure: 500, nothing named held, and a retry once writable is held', async () => {
  const path = process.env.PICNIC_EVENTS_PATH;
  const events = [ev('S', 1), albumDecision('S', 2, 'alb', 'p1', 'skip', { at: new Date(2e12).toISOString() })];
  const before = await decision('p1');
  renameSync(path, `${path}.aside`);
  mkdirSync(path); // nothing can append to a directory, whoever runs the test
  try {
    const r = await send('S', events);
    assert.equal(r.status, 500);
    assert.equal(r.body.held, undefined);
    assert.equal((await call('POST', '/album/alb/decision', { mediaKey: 'p1', decision: 'skip' })).status, 500);
    assert.equal(await decision('p1'), before, 'nothing is applied that was not logged');
  } finally {
    rmdirSync(path);
    renameSync(`${path}.aside`, path);
  }
  const r = await send('S', events);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.held.sort(), ['S-1', 'S-2']);
  assert.equal(onDisk().filter((e) => e.installId === 'S').length, 2);
  assert.equal(await decision('p1'), 'skip');
});

test('5,000 events in several shuffled requests: made = stored', async () => {
  const all = Array.from({ length: 5000 }, (_, i) => ev('Z', i + 1));
  let state = 7;
  for (let i = all.length - 1; i > 0; i--) {
    state = (state * 48271) % 2147483647;
    const j = state % (i + 1);
    [all[i], all[j]] = [all[j], all[i]];
  }
  let last;
  for (let i = 0; i < all.length; i += 700) {
    const batch = all.slice(i, i + 700);
    last = await send('Z', batch, 5000);
    assert.equal(last.status, 200);
    assert.equal(last.body.held.length, batch.length);
  }
  assert.equal(last.body.install.held, 5000);
  assert.equal(last.body.install.missingCount, 0);
  assert.equal(new Set(onDisk().filter((e) => e.installId === 'Z').map((e) => e.seq)).size, 5000);
  assert.equal(onDisk().filter((e) => e.installId === 'Z').length, 5000);
});

test('a decision that arrives before its album item is applied when the item arrives', async () => {
  const r = await send('L', [albumDecision('L', 1, 'alb', 'late', 'keep'), albumDecision('L', 2, 'later-album', 'k', 'skip')]);
  assert.deepEqual(r.body.problems.map((p) => p.eventId), ['L-1', 'L-2']);
  assert.equal(existsSync(join(dir, 'albums', 'later-album')), false, 'an unknown album is not created');
  assert.equal((await call('POST', '/album/alb/items', { items: [item('late')] })).status, 200);
  assert.equal(await decision('late'), 'keep');
  assert.equal((await call('POST', '/album/later-album/items', { items: [item('k')] })).status, 200);
  assert.equal((await call('GET', '/album/later-album')).body.items[0].decision, 'skip');
});

test('decisions made before the log existed are left alone and are restored', async () => {
  await call('POST', '/album/before/items', { items: [item('a'), item('b')] });
  const file = join(dir, 'albums', 'before', 'decisions.json');
  writeFileSync(file, JSON.stringify({ a: 'keep', b: 'skip' }));
  const mtime = statSync(file).mtime.toISOString();
  await restart();
  let r = (await call('GET', '/events/restore')).body.albums.before.decisions;
  assert.deepEqual(r, { a: { decision: 'keep', at: mtime }, b: { decision: 'skip', at: mtime } });
  await send('P', [albumDecision('P', 1, 'before', 'b', 'keep')]);
  await restart();
  assert.deepEqual(JSON.parse(readFileSync(file, 'utf8')), { a: 'keep', b: 'keep' });
  r = (await call('GET', '/events/restore')).body.albums.before.decisions;
  assert.equal(r.a.decision, 'keep'); assert.equal(r.b.decision, 'keep');
});

test('an old-route request refused with 400 is still kept raw', async () => {
  const n = onDisk().length;
  assert.equal((await call('POST', '/album/alb/decision', { mediaKey: 'p1', decision: 'maybe' })).status, 400);
  assert.equal((await call('POST', '/album/alb/trim/p1', { startSec: 0, endSec: 1 })).status, 400);
  const bad = await fetch(`${base}/album/alb/decision`, { method: 'POST', headers: { Authorization: `Bearer ${TOKEN}` }, body: '{"mediaKey":"p1"' });
  assert.equal(bad.status, 400);
  const added = onDisk().slice(n);
  assert.deepEqual(added.map((e) => [e.kind, e.decision ?? e.endSec ?? e.rawText]), [['albumDecision', 'maybe'], ['albumTrim', 1], ['albumDecision', '{"mediaKey":"p1"']]);
});

test('a phone clock running ahead never beats a choice received later', async () => {
  await call('POST', '/album/skew/items', { items: [item('x'), item('y'), item('z')] });
  const ahead = new Date(Date.now() + 86_400_000);
  const future = (ms = 0) => ({ at: new Date(ahead.getTime() + ms).toISOString() });
  const pause = () => new Promise((r) => setTimeout(r, 5)); // so "later" is a later millisecond
  // One install, one batch, all ahead: seq decides, not the stamps or the array order.
  await send('Q', [
    albumDecision('Q', 3, 'skew', 'z', 'skip', future(0)),
    albumDecision('Q', 2, 'skew', 'z', 'keep', future(5000)),
    albumDecision('Q', 7, 'skew', 'x', 'skip', future()),
    albumDecision('Q', 8, 'skew', 'y', 'skip', future()),
    ev('Q', 9, { itemId: 'skewed', state: 'markedForDelete', ...future() }),
    ev('Q', 10, { kind: 'group', groupKey: 'skewed', resolved: false, ...future() }),
  ]);
  await call('POST', '/swipes', { events: [{ eventId: 'skew-old', itemId: 'skewed-old', monthKey: '2026-12', state: 'markedForDelete', ...future() }] });
  await pause();
  const now = () => ({ at: new Date().toISOString() });
  await send('R', [
    albumDecision('R', 1, 'skew', 'x', 'keep', now()),
    ev('R', 2, { itemId: 'skewed', ...now() }),
    ev('R', 3, { itemId: 'skewed-old', ...now() }),
    ev('R', 4, { kind: 'group', groupKey: 'skewed', resolved: true, ...now() }),
  ]);
  await call('POST', '/album/skew/decision', { mediaKey: 'y', decision: 'keep' });

  const check = async (when) => {
    const listed = Object.fromEntries((await call('GET', '/album/skew')).body.items.map((i) => [i.mediaKey, i.decision]));
    assert.deepEqual(listed, { x: 'keep', y: 'keep', z: 'skip' }, `listing ${when}`);
    const r = (await call('GET', '/events/restore')).body;
    assert.deepEqual(Object.fromEntries(Object.entries(r.albums.skew.decisions).map(([k, v]) => [k, v.decision])), { x: 'keep', y: 'keep', z: 'skip' }, `restore ${when}`);
    assert.deepEqual([r.items.skewed.state, r.items['skewed-old'].state, r.groups.skewed.resolved], ['kept', 'kept', true], `restore items and groups ${when}`);
    assert.equal(r.albums.skew.decisions.z.at, future(0).at, 'the stored stamp is left as sent');
  };
  await check('live');
  await restart();
  await check('after a restart');
});

test('an old build opening an album writes one contact line, not one per request', async () => {
  const contacts = join(dir, 'contacts.jsonl');
  const lines = () => readFileSync(contacts, 'utf8').split('\n').filter(Boolean).length;
  const before = lines();
  const userAgent = 'Picnic/50 CFNetwork/1 Darwin/1';
  for (let i = 0; i < 50; i++) await call('GET', '/album/alb', undefined, { 'User-Agent': userAgent });
  assert.equal(lines() - before, 1);
  assert.equal((await call('GET', '/events/status')).body.oldBuilds.find((o) => o.userAgent === userAgent).requests, 50);
});

const EVENTS = process.env.PICNIC_EVENTS_PATH;
const addItems = async (albumId, ...keys) => assert.equal((await call('POST', `/album/${albumId}/items`, { items: keys.map((k) => [k, [`http://x/${k}`, 1, 1], 1]) })).status, 200);
const listed = async (albumId, field = 'decision') => Object.fromEntries((await call('GET', `/album/${albumId}`)).body.items.map((i) => [i.mediaKey, i[field]]));
const restored = async () => (await call('GET', '/events/restore')).body;
const albumTrim = (id, seq, albumId, mediaKey, startSec, endSec) => ev(id, seq, { kind: 'albumTrim', albumId, mediaKey, startSec, endSec });
const makeVideos = (albumId, ...keys) => new AlbumStore(process.env.PICNIC_ALBUMS_DIR, albumId).mergeKinds(Object.fromEntries(keys.map((k) => [k, 'video'])));
const nowAt = (ms = 0) => ({ at: new Date(Date.now() + ms).toISOString() });
const pause = () => new Promise((r) => setTimeout(r, 5));

test('a server clock stepping back cannot reorder choices, within an install or between two', async () => {
  await addItems('step', 'one', 'two');
  const Real = Date;
  let offset = 0;
  globalThis.Date = class extends Real { constructor(...a) { if (a.length) super(...a); else super(Real.now() + offset); } static now() { return Real.now() + offset; } };
  const at = (ms = 0) => ({ at: new Real(Real.now() + ms).toISOString() }); // the phones' clocks never step
  try {
    await send('SA', [albumDecision('SA', 1, 'step', 'one', 'keep', at()), albumDecision('SA', 2, 'step', 'two', 'keep', at()), ev('SA', 3, { itemId: 'stepped', ...at() })]);
    offset = -30_000;
    await send('SA', [albumDecision('SA', 4, 'step', 'one', 'skip', at()), ev('SA', 5, { itemId: 'stepped', state: 'markedForDelete', ...at() })]);
    assert.deepEqual(await listed('step'), { one: 'skip', two: 'keep' });
    assert.equal((await restored()).items.stepped.state, 'markedForDelete');
    await restart(); // the highest receivedAt must survive the restart
    await pause();
    await send('SB', [albumDecision('SB', 1, 'step', 'two', 'skip', at())]);
    assert.deepEqual(await listed('step'), { one: 'skip', two: 'skip' });
    assert.equal((await restored()).albums.step.decisions.two.decision, 'skip');
  } finally {
    globalThis.Date = Real;
  }
});

test('one install delivered in reverse by a phone running 10 minutes ahead: the higher seq holds', async () => {
  await addItems('rev', 'k');
  const t = 600_000;
  await send('RV', [albumDecision('RV', 2, 'rev', 'k', 'skip', nowAt(t + 1000)), ev('RV', 4, { itemId: 'reversed', state: 'markedForDelete', ...nowAt(t + 1000) })]);
  await pause();
  await send('RV', [albumDecision('RV', 1, 'rev', 'k', 'keep', nowAt(t)), ev('RV', 3, { itemId: 'reversed', ...nowAt(t) })]);
  assert.deepEqual(await listed('rev'), { k: 'skip' });
  const r = await restored();
  assert.deepEqual([r.albums.rev.decisions.k.decision, r.items.reversed.state], ['skip', 'markedForDelete']);
});

test('older swipes and group marks that arrive after newer ones do not win the restore', async () => {
  const group = (id, seq, resolved) => ev(id, seq, { kind: 'group', groupKey: 'late-group', resolved });
  await send('O', [ev('O', 5, { itemId: 'late-item', state: 'markedForDelete' }), group('O', 6, true)]);
  await send('O', [ev('O', 3, { itemId: 'late-item' }), group('O', 4, false)]);
  await send('O2', [ev('O2', 1, { itemId: 'late-item' }), group('O2', 2, false)]); // another install, older stamps
  const r = await restored();
  assert.deepEqual([r.items['late-item'].state, r.groups['late-group'].resolved], ['markedForDelete', true]);
});

test('trims over POST /events are applied, newest wins, are restored and repaired on start', async () => {
  await addItems('trims', 'v', 'w');
  makeVideos('trims', 'v', 'w');
  await send('TR', [albumTrim('TR', 2, 'trims', 'v', 2, 9), albumTrim('TR', 1, 'trims', 'v', 1, 4)]);
  assert.deepEqual((await listed('trims', 'trim')).v, { startSec: 2, endSec: 9 });
  assert.equal((await call('POST', '/album/trims/trim/w', { startSec: 0, endSec: 3 })).status, 200);
  assert.deepEqual(onDisk().filter((e) => e.installId === 'legacy' && e.albumId === 'trims').map((e) => [e.kind, e.mediaKey, e.startSec, e.endSec]), [['albumTrim', 'w', 0, 3]]);
  const t = (await restored()).albums.trims.trims;
  assert.deepEqual([t.v.startSec, t.v.endSec, t.w.startSec, t.w.endSec], [2, 9, 0, 3]);
  const file = join(dir, 'albums', 'trims', 'trims.json');
  rmSync(file); // as after a crash between the log and the projection
  await restart();
  assert.deepEqual(JSON.parse(readFileSync(file, 'utf8')), { v: { startSec: 2, endSec: 9 }, w: { startSec: 0, endSec: 3 } });
});

test('a trim waiting for its item to become a video is applied at the next check-in', async () => {
  await addItems('wait', 'v');
  const r = await send('WT', [albumTrim('WT', 1, 'wait', 'v', 1, 2)]);
  assert.deepEqual(r.body.problems.map((p) => p.eventId), ['WT-1']);
  const t = (await restored()).albums.wait.trims.v; // held but not applied yet, and still restored
  assert.deepEqual([t.startSec, t.endSec], [1, 2]);
  makeVideos('wait', 'v'); // album-fetch does this from its own process
  assert.equal((await call('POST', '/events', { install: install('WT2', 0), events: [] })).status, 200);
  assert.deepEqual((await listed('wait', 'trim')).v, { startSec: 1, endSec: 2 });
});

test('the count of what is missing covers a leading gap and check-ins, and never goes down', async () => {
  let r = await send('GP', [ev('GP', 4), ev('GP', 5)]);
  assert.deepEqual([r.body.install.missing, r.body.install.missingCount], [[[1, 3]], 3]);
  const checkIn = (n) => call('POST', '/events', { install: install('GP2', n), events: [] });
  assert.deepEqual((await checkIn(9)).body.install.missing, [[1, 9]]);
  await restart();
  const status = Object.fromEntries((await call('GET', '/events/status')).body.installs.map((i) => [i.installId, i.missing]));
  assert.deepEqual([status.GP, status.GP2], [[[1, 3]], [[1, 9]]]);
  r = await checkIn(3);
  assert.deepEqual([r.body.install.highestSeq, r.body.install.missingCount], [9, 9]);
});

test('a torn final line is set aside at start and the re-sent event is stored; a corrupt middle line is loud', async () => {
  await stop();
  const fragment = '{"eventId":"TN-1","installId":"TN","seq":1,"kind":"sw';
  appendFileSync(EVENTS, fragment);
  await start();
  const sidecars = readdirSync(dir).filter((n) => n.startsWith('events.jsonl.torn-'));
  assert.deepEqual(sidecars.map((n) => readFileSync(join(dir, n), 'utf8')), [fragment]);
  assert.deepEqual((await send('TN', [ev('TN', 1)])).body.held, ['TN-1']);
  assert.equal(onDisk().filter((e) => e.eventId === 'TN-1').length, 1);
  await stop();
  const good = readFileSync(EVENTS, 'utf8');
  writeFileSync(EVENTS, `${good}{"eventId":"bro\n${JSON.stringify(ev('TN', 2))}\n`);
  await assert.rejects(start(), /is corrupt/);
  writeFileSync(EVENTS, good);
  await start();
});

test('a write cut short is a 500, holds nothing and leaves the file as it was', async () => {
  const sub = mkdtempSync(join(dir, 'short-'));
  const env = { ...process.env, PICNIC_EVENTS_PATH: join(sub, 'events.jsonl'), PICNIC_ALBUMS_DIR: join(sub, 'albums') };
  const script = `const { createApp } = await import(${JSON.stringify(new URL('../queue-server.mjs', import.meta.url).href)});
    const s = createApp(); s.listen(0, '127.0.0.1', () => console.log('port=' + s.address().port));`;
  const children = [];
  const launch = (limit) => new Promise((resolve, reject) => {
    const child = spawn('bash', ['-c', `trap '' XFSZ; ${limit} exec "$0" --input-type=module -e "$1"`, process.execPath, script], { env, stdio: ['ignore', 'pipe', 'inherit'] });
    children.push(child);
    child.on('exit', (code) => reject(new Error(`server exited ${code}`)));
    child.stdout.on('data', (d) => { const port = /port=(\d+)/.exec(d)?.[1]; if (port) resolve(`http://127.0.0.1:${port}`); });
  });
  const post = async (url, events) => {
    const r = await fetch(`${url}/events`, { method: 'POST', headers: { Authorization: `Bearer ${TOKEN}` }, body: JSON.stringify({ install: install('SW', 401), events }) });
    return { status: r.status, body: await r.json() };
  };
  const size = () => statSync(env.PICNIC_EVENTS_PATH).size;
  try {
    let url = await launch('ulimit -f 16;'); // 16 KiB
    assert.equal((await post(url, [ev('SW', 1)])).status, 200);
    const before = size();
    const big = Array.from({ length: 400 }, (_, i) => ev('SW', 2 + i, { note: 'x'.repeat(100) }));
    const cut = await post(url, big);
    assert.equal(cut.status, 500);
    assert.equal(cut.body.held, undefined);
    assert.equal(size(), before);
    assert.deepEqual((await post(url, [big[0]])).body.held, ['SW-2']);
    children[0].kill();
    url = await launch('');
    assert.equal((await post(url, [])).body.install.held, 2);
  } finally {
    for (const c of children) c.kill();
  }
});

test('elements that are not objects are kept raw, listed, and block nothing', async () => {
  const n = onDisk().length;
  const r = await send('NO', [null, 7, 'loose', ev('NO', 1)], 1);
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.held, ['NO-1']);
  assert.deepEqual(r.body.problems.map((p) => p.index), [0, 1, 2]);
  assert.deepEqual(onDisk().slice(n).map((e) => ('raw' in e ? e.raw : e.eventId)), [null, 7, 'loose', 'NO-1']);
});

test('a new build is not listed as old, and its waiting count shows', async () => {
  const userAgent = 'Picnic/200 CFNetwork/1 Darwin/1';
  const headers = { 'User-Agent': userAgent, 'X-Picnic-Install': 'NB', 'X-Picnic-Build': '200' };
  await call('GET', '/album/alb', undefined, headers);
  await call('POST', '/events', { install: install('NB', 4, 4), events: [] }, headers);
  const s = (await call('GET', '/events/status')).body;
  assert.equal(s.oldBuilds.some((o) => o.userAgent === userAgent), false);
  assert.equal(s.installs.find((i) => i.installId === 'NB').waiting, 4);
});

test('500 album decisions on a 3000-item album are applied in under a second', async () => {
  const keys = Array.from({ length: 3000 }, (_, i) => `m${i}`);
  await addItems('big', ...keys);
  const batch = Array.from({ length: 500 }, (_, i) => albumDecision('BG', i + 1, 'big', `m${i}`, i % 2 ? 'keep' : 'skip'));
  const t = Date.now();
  const r = await send('BG', batch);
  const first = Date.now() - t;
  await send('BG', batch);
  const again = Date.now() - t - first;
  console.log(`# 500 decisions: ${first} ms, repeat ${again} ms`);
  assert.deepEqual([r.body.held.length, r.body.problems.length], [500, 0]);
  assert.ok(first < 1000 && again < 1000, `${first} ms, repeat ${again} ms`);
});
