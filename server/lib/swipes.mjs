import { closeSync, existsSync, fsyncSync, mkdirSync, openSync, readFileSync, writeSync } from 'node:fs';
import { dirname } from 'node:path';

export const SWIPE_STATES = new Set(['unsorted', 'markedForDelete', 'kept', 'deleted', 'skipped', 'sorted']);

function validate(e) {
  const bad = (why) => { throw new Error(`invalid swipe event ${JSON.stringify(e?.eventId)}: ${why}`); };
  if (!e || typeof e !== 'object') bad('not an object');
  if (typeof e.eventId !== 'string' || !e.eventId || e.eventId.length > 64) bad('eventId must be a string of 1-64 chars');
  if (typeof e.itemId !== 'string' || !e.itemId) bad('itemId must be a string');
  if (typeof e.monthKey !== 'string') bad('monthKey must be a string');
  if (!SWIPE_STATES.has(e.state)) bad(`state ${JSON.stringify(e.state)} not allowed`);
  if (typeof e.at !== 'string' || Number.isNaN(Date.parse(e.at))) bad('at must be an ISO date string');
  if (e.asset !== undefined) {
    const a = e.asset;
    if (!a || typeof a !== 'object') bad('asset must be an object');
    if (a.creationDate !== undefined && typeof a.creationDate !== 'string') bad('asset.creationDate must be a string');
    if (a.pixelWidth !== undefined && !Number.isFinite(a.pixelWidth)) bad('asset.pixelWidth must be a number');
    if (a.pixelHeight !== undefined && !Number.isFinite(a.pixelHeight)) bad('asset.pixelHeight must be a number');
    if (a.mediaType !== undefined && typeof a.mediaType !== 'string' && !Number.isFinite(a.mediaType)) bad('asset.mediaType invalid');
  }
  const { eventId, itemId, monthKey, state, at, asset } = e;
  return asset === undefined ? { eventId, itemId, monthKey, state, at } : { eventId, itemId, monthKey, state, at, asset };
}

/**
 * Append-only log of every swipe the phone makes, at <dataDir>/swipes.jsonl.
 * Never rewritten or truncated: this file is the recovery source if the
 * phone's own sort state is lost, so lines are only ever added, and fsynced
 * before the phone is told they were accepted.
 */
export class SwipeLog {
  constructor(path) {
    this.path = path;
    this.events = [];
    this.ids = new Set();
    mkdirSync(dirname(path), { recursive: true });
    if (!existsSync(path)) return;
    const text = readFileSync(path, 'utf8');
    const lines = text.split('\n');
    const tail = lines.pop(); // '' when the file ends in a newline
    lines.forEach((line, i) => {
      if (!line) return;
      let ev;
      try { ev = JSON.parse(line); } catch (e) { throw new Error(`${path}: line ${i + 1} is corrupt: ${e.message}`); }
      this.#index(ev);
    });
    if (tail) console.error(`[swipes] ${path}: ignoring torn final line without newline (never acked): ${tail.slice(0, 120)}`);
  }

  #index(ev) {
    this.events.push(ev);
    this.ids.add(ev.eventId);
  }

  /** Validates the whole batch first; any invalid event rejects it all with nothing written. */
  append(events) {
    if (!Array.isArray(events)) throw new Error('events must be an array');
    const clean = events.map(validate);
    const seen = new Set();
    const fresh = [];
    for (const ev of clean) {
      if (this.ids.has(ev.eventId) || seen.has(ev.eventId)) continue;
      seen.add(ev.eventId);
      fresh.push({ ...ev, receivedAt: new Date().toISOString() });
    }
    if (fresh.length) {
      const fd = openSync(this.path, 'a');
      try {
        writeSync(fd, fresh.map((e) => `${JSON.stringify(e)}\n`).join(''));
        fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      fresh.forEach((e) => this.#index(e));
    }
    return { accepted: fresh.length, duplicates: events.length - fresh.length };
  }

  /** {itemId: {state, monthKey, at}} from the last event per item (by `at`, ties by file order). */
  latest() {
    const out = {};
    for (const e of this.events) {
      const cur = out[e.itemId];
      if (!cur || Date.parse(e.at) >= Date.parse(cur.at)) out[e.itemId] = { state: e.state, monthKey: e.monthKey, at: e.at };
    }
    return out;
  }
}
