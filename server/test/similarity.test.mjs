import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const dir = mkdtempSync(join(tmpdir(), 'picnic-similarity-test-'));
const TOKEN = 'similarity-test-token';
writeFileSync(join(dir, 'token'), TOKEN);
process.env.PICNIC_TOKEN_PATH = join(dir, 'token');
process.env.PICNIC_QUEUE_PATH = join(dir, 'queue.jsonl');
process.env.PICNIC_THUMBS_DIR = join(dir, 'thumbs');
process.env.PICNIC_SIMILARITY_DIR = join(dir, 'sim');

const { createApp } = await import('../queue-server.mjs');
const server = createApp();
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${server.address().port}`;
test.after(() => { server.close(); rmSync(dir, { recursive: true, force: true }); });

const auth = { Authorization: `Bearer ${TOKEN}` };
const json = { ...auth, 'Content-Type': 'application/json' };
const A = 'a'.repeat(64), B = 'b'.repeat(64);
const jpeg = Buffer.from('fake-jpeg-bytes').toString('base64');
const upload = (body, headers = json) => fetch(`${base}/similarity/upload`, { method: 'POST', headers, body: JSON.stringify(body) });
const good = {
  month: '2099-01',
  photos: [{ key: A, date: '2099-01-02T12:00:00Z', thumb: jpeg }, { key: B, date: '2099-01-02T12:00:05Z', thumb: jpeg }],
  pairs: [{ a: A, b: B, gapSeconds: 5, distance: 0.4 }],
};

test('every similarity route rejects missing or wrong credentials', async () => {
  assert.equal((await upload(good, { 'Content-Type': 'application/json' })).status, 401);
  assert.equal((await fetch(`${base}/similarity`)).status, 401);
  assert.equal((await fetch(`${base}/similarity/months?token=nope`)).status, 401);
  assert.equal((await fetch(`${base}/similarity/2099-01/data`)).status, 401);
  assert.equal((await fetch(`${base}/similarity/2099-01/thumb/${A}`)).status, 401);
  assert.equal((await fetch(`${base}/similarity/2099-01/labels`, { method: 'POST', body: '{}' })).status, 401);
  // labels is bearer-only: a query token is not enough
  assert.equal((await fetch(`${base}/similarity/2099-01/labels?token=${TOKEN}`, { method: 'POST', body: '{}' })).status, 401);
});

test('upload rejects a bad month or key and writes nothing', async () => {
  assert.equal((await upload({ ...good, month: '2099-1' })).status, 400);
  assert.equal((await upload({ ...good, photos: [{ key: '../x', date: 'd', thumb: jpeg }] })).status, 400);
  assert.equal(existsSync(join(dir, 'sim')), false);
});

test('upload -> months -> data -> thumb -> labels round trip', async () => {
  const up = await upload(good);
  assert.equal(up.status, 200);
  assert.deepEqual(await up.json(), { month: '2099-01', photos: 2, pairs: 1 });
  assert.equal(readFileSync(join(dir, 'sim/2099-01/thumbs', `${A}.jpg`), 'utf8'), 'fake-jpeg-bytes');

  assert.deepEqual(await (await fetch(`${base}/similarity/months?token=${TOKEN}`)).json(), { months: ['2099-01'] });

  const data = await (await fetch(`${base}/similarity/2099-01/data?token=${TOKEN}`)).json();
  assert.deepEqual(data.photos, [{ key: A, date: '2099-01-02T12:00:00Z' }, { key: B, date: '2099-01-02T12:00:05Z' }]);
  assert.deepEqual(data.pairs, good.pairs);
  assert.deepEqual(data.labels, {});

  const thumb = await fetch(`${base}/similarity/2099-01/thumb/${A}?token=${TOKEN}`);
  assert.equal(thumb.status, 200);
  assert.equal(thumb.headers.get('content-type'), 'image/jpeg');

  const labels = { [`${A}|${B}`]: 'same' };
  const save = await fetch(`${base}/similarity/2099-01/labels`, { method: 'POST', headers: json, body: JSON.stringify({ labels }) });
  assert.deepEqual(await save.json(), { saved: 1 });
  assert.deepEqual(JSON.parse(readFileSync(join(dir, 'sim/2099-01/labels.json'), 'utf8')), labels);
  assert.deepEqual((await (await fetch(`${base}/similarity/2099-01/data?token=${TOKEN}`)).json()).labels, labels);

  // per-key latest wins
  await fetch(`${base}/similarity/2099-01/labels`, { method: 'POST', headers: json, body: JSON.stringify({ labels: { [`${A}|${B}`]: 'different' } }) });
  assert.equal(JSON.parse(readFileSync(join(dir, 'sim/2099-01/labels.json'), 'utf8'))[`${A}|${B}`], 'different');

  // merge: a second device posting only its own key keeps the first device's
  const C = 'c'.repeat(64);
  await fetch(`${base}/similarity/2099-01/labels`, { method: 'POST', headers: json, body: JSON.stringify({ labels: { [`${B}|${C}`]: 'same' } }) });
  assert.deepEqual(JSON.parse(readFileSync(join(dir, 'sim/2099-01/labels.json'), 'utf8')), { [`${A}|${B}`]: 'different', [`${B}|${C}`]: 'same' });
});

test('an over-cap body gets a 413 answer, not a dropped connection', async () => {
  const big = 'x'.repeat(5 * 1024 * 1024);
  const r = await fetch(`${base}/queue`, { method: 'POST', headers: json, body: JSON.stringify({ pad: big }) });
  assert.equal(r.status, 413);
});

test('multi-byte characters split across body chunks survive', async () => {
  // >64KB so the body arrives in several chunks; 3-byte chars land on a boundary somewhere
  const month = { ...good, month: '2099-02', photos: good.photos.map((p) => ({ ...p, date: p.date + ' ' + 'é€'.repeat(40000) })) };
  assert.equal((await upload(month)).status, 200);
  const d = await (await fetch(`${base}/similarity/2099-02/data?token=${TOKEN}`)).json();
  assert.ok(!d.photos[0].date.includes('\uFFFD'), 'no replacement characters');
  assert.equal(d.photos[0].date, month.photos[0].date);
});

test('labels reject bad values and unknown months', async () => {
  const post = (month, labels) => fetch(`${base}/similarity/${month}/labels`, { method: 'POST', headers: json, body: JSON.stringify({ labels }) });
  assert.equal((await post('2099-01', { [`${A}|${B}`]: 'maybe' })).status, 400);
  assert.equal((await post('2099-01', { nope: 'same' })).status, 400);
  assert.equal((await post('2098-01', {})).status, 400);
  assert.equal((await fetch(`${base}/similarity/2098-01/data?token=${TOKEN}`)).status, 404);
});
