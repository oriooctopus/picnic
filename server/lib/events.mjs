/**
 * Durable add-only event log (~/.claude/rules/durable-data.md). Every element a
 * phone sends is appended to events.jsonl exactly as received and fsynced BEFORE
 * it is validated, applied or acknowledged. The file is never rewritten; the
 * album decisions.json / trims.json files are projections of it.
 * Who wins (see `winner`): within one install the highest seq; between installs
 * each one's winner by min(at, receivedAt), so a phone whose clock runs ahead
 * cannot outrank a choice received later. receivedAt never goes backwards. The
 * stored `at` is left as sent.
 * contacts.jsonl beside it records who has been in touch.
 */
import { closeSync, existsSync, fstatSync, fsyncSync, ftruncateSync, mkdirSync, openSync, readFileSync, writeFileSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { dirname, join } from 'node:path';
import { AlbumStore, DECISIONS, ID_RE, MIN_TRIM_SEC, readAlbumState } from './album.mjs';
import { validateSwipe } from './swipes.mjs';
import { probeDurationSecSync } from './video-trim.mjs';

export const LEGACY_INSTALL = 'legacy';
const OLD_BUILD_WRITE_MS = 10 * 60_000;

const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isText = (v) => typeof v === 'string' && v.length > 0;
const usableId = (e) => (isObject(e) && isText(e.eventId) && e.eventId.length <= 64 ? e.eventId : null);
const isSeq = (v) => Number.isInteger(v) && v >= 1;

function fsyncPath(path) {
  const fd = openSync(path, 'r');
  try { fsyncSync(fd); } finally { closeSync(fd); }
}

/** Append + fsync (and the directory entry of a new file). A failed write leaves no partial line behind. */
function durableAppend(path, text) {
  const isNew = !existsSync(path);
  const fd = openSync(path, 'a');
  try {
    const size = fstatSync(fd).size;
    try {
      writeFileSync(fd, text);
      fsyncSync(fd);
    } catch (e) {
      ftruncateSync(fd, size);
      throw e;
    }
  } finally {
    closeSync(fd);
  }
  if (isNew) fsyncPath(dirname(path));
}

/** Parses a .jsonl file; a torn final line (never acked) is moved to a sidecar, as in swipes.mjs. */
function loadJsonl(path) {
  mkdirSync(dirname(path), { recursive: true });
  if (!existsSync(path)) return [];
  const buf = readFileSync(path);
  const end = buf.lastIndexOf(0x0a) + 1;
  if (end < buf.length) {
    const sidecar = `${path}.torn-${Date.now()}`;
    writeFileSync(sidecar, buf.subarray(end), { flush: true });
    const fd = openSync(path, 'r+');
    try { ftruncateSync(fd, end); fsyncSync(fd); } finally { closeSync(fd); }
    console.error(`[events] ${path}: torn final line (never acked) moved to ${sidecar}`);
  }
  // A crash can leave lines written but not synced; they count as held from here on, so sync them now.
  fsyncPath(path);
  fsyncPath(dirname(path));
  return buf.subarray(0, end).toString('utf8').split('\n').flatMap((line, i) => {
    if (!line) return [];
    try { return [JSON.parse(line)]; } catch (e) { throw new Error(`${path}: line ${i + 1} is corrupt: ${e.message}`); }
  });
}

/** Why the event's content cannot be applied, or null. */
function payloadProblem(e) {
  if (typeof e.at !== 'string' || Number.isNaN(Date.parse(e.at))) return 'at must be an ISO date string';
  if (e.kind === 'swipe') {
    try { validateSwipe(e); } catch (err) { return err.message; }
    return null;
  }
  if (e.kind === 'group') {
    if (!isText(e.groupKey)) return 'groupKey must be a string';
    return typeof e.resolved === 'boolean' ? null : 'resolved must be a boolean';
  }
  if (e.kind !== 'albumDecision' && e.kind !== 'albumTrim') return `unknown kind ${JSON.stringify(e.kind)}`;
  for (const name of ['albumId', 'mediaKey']) {
    if (typeof e[name] !== 'string' || !ID_RE.test(e[name])) return `invalid ${name}`;
  }
  if (e.kind === 'albumDecision') return e.decision === null || DECISIONS.has(e.decision) ? null : `invalid decision: ${JSON.stringify(e.decision)}`;
  if (!Number.isFinite(e.startSec) || !Number.isFinite(e.endSec)) return 'startSec and endSec must be finite numbers';
  return e.startSec >= 0 && e.endSec - e.startSec >= MIN_TRIM_SEC ? null : 'invalid trim range';
}

/** Problems with the envelope a phone must send; they do not stop a good payload from being applied. */
function envelopeProblem(e) {
  if (!isText(e.installId)) return 'installId must be a string';
  if (!isSeq(e.seq)) return 'seq must be an integer >= 1';
  return typeof e.build === 'string' ? null : 'build must be a string';
}

const isAlbumEvent = (e) => e.kind === 'albumDecision' || e.kind === 'albumTrim';
/** When a record counts from. Old swipe rows may carry no receivedAt, and then `at` is all there is. */
const effectiveAt = (r) => (r.receivedAt === undefined ? Date.parse(r.at) : Math.min(Date.parse(r.at), Date.parse(r.receivedAt)));
const seqOf = (r) => (isSeq(r.seq) ? r.seq : 0);

/**
 * The record that holds, from one key's records in arrival order. Within one
 * install: highest seq, then effective time. "legacy" events and old swipe rows:
 * arrival order. Between installs: effective time, a tie going to the later arrival.
 */
function winner(records) {
  const own = new Map(); // installId -> that install's holding record
  for (const r of records) {
    const id = isText(r.installId) ? r.installId : LEGACY_INSTALL;
    const cur = own.get(id);
    if (!cur || id === LEGACY_INSTALL || (seqOf(r) - seqOf(cur) || effectiveAt(r) - effectiveAt(cur)) >= 0) own.set(id, r);
  }
  const holding = new Set(own.values());
  let best;
  for (const r of records) {
    if (holding.has(r) && (!best || effectiveAt(r) >= effectiveAt(best))) best = r;
  }
  return best;
}

/** The winner among the records the store accepts. */
function acceptedWinner(records, refusal) {
  let rest = records;
  for (;;) {
    const e = winner(rest);
    if (!e || !refusal(e)) return e;
    rest = rest.filter((r) => r !== e);
  }
}

export class EventLog {
  constructor({ path, albumsRoot }) {
    this.path = path;
    this.albumsRoot = albumsRoot;
    this.contactsPath = join(dirname(path), 'contacts.jsonl');
    this.byId = new Map(); // eventId -> stored record, in arrival order
    this.installs = new Map(); // installId -> {held, seqOwner: Map(seq -> first eventId)}
    this.albums = new Map(); // albumId -> Map("kind mediaKey" -> events in arrival order)
    this.contacts = new Map(); // installId -> latest contact, plus highestSeq over all of them
    this.oldBuilds = new Map(); // userAgent -> {userAgent, lastContactAt, requests}
    this.waiting = new Map(); // albumId -> Set of keys whose winner the store refuses for now
    this.lastReceivedMs = 0;
    for (const r of loadJsonl(path)) this.#index(r);
    for (const c of loadJsonl(this.contactsPath)) this.#indexContact(c);
    const refusal = this.#checker();
    for (const albumId of this.albums.keys()) this.projectAlbum(albumId, undefined, refusal);
  }

  #index(record) {
    if (isText(record?.receivedAt)) this.lastReceivedMs = Math.max(this.lastReceivedMs, Date.parse(record.receivedAt));
    const id = usableId(record);
    if (!id || this.byId.has(id)) return;
    this.byId.set(id, record);
    if (isText(record.installId) && record.installId !== LEGACY_INSTALL) {
      let inst = this.installs.get(record.installId);
      if (!inst) this.installs.set(record.installId, (inst = { held: 0, seqOwner: new Map() }));
      inst.held += 1;
      if (isSeq(record.seq) && !inst.seqOwner.has(record.seq)) inst.seqOwner.set(record.seq, id);
    }
    if (isAlbumEvent(record) && !payloadProblem(record)) {
      let keys = this.albums.get(record.albumId);
      if (!keys) this.albums.set(record.albumId, (keys = new Map()));
      const key = `${record.kind} ${record.mediaKey}`;
      if (!keys.has(key)) keys.set(key, []);
      keys.get(key).push(record);
    }
  }

  /** Raw first: every element goes to disk as received; only a repeated eventId is skipped. */
  append(elements, receivedAt = this.#now()) {
    const fresh = [];
    const seen = new Set();
    for (const el of elements) {
      const id = usableId(el);
      if (id) {
        if (this.byId.has(id) || seen.has(id)) continue;
        seen.add(id);
      }
      fresh.push(isObject(el) ? { ...el, receivedAt } : { raw: el, receivedAt });
    }
    if (!fresh.length) return;
    durableAppend(this.path, fresh.map((r) => `${JSON.stringify(r)}\n`).join(''));
    for (const r of fresh) this.#index(r);
  }

  /** Now, but never earlier than a receivedAt already written (the server clock can step back). */
  #now() {
    return new Date(Math.max(Date.now(), this.lastReceivedMs)).toISOString();
  }

  /** An accepted-or-refused request on an old album route. */
  appendLegacy(kind, albumId, mediaKey, body) {
    const at = this.#now(); // stamped here, so it must not run backwards either
    this.append([{ ...body, eventId: `legacy-${randomUUID()}`, installId: LEGACY_INSTALL, at, kind, albumId, mediaKey }], at);
  }

  /**
   * Returns refusal(event): why AlbumStore will not take it right now, or null.
   * One checker reads each album's items.json and probes each video once.
   */
  #checker() {
    const root = this.albumsRoot();
    const albums = new Map();
    const durations = new Map();
    const open = (albumId) => {
      let a = albums.get(albumId);
      if (!a) {
        const store = new AlbumStore(root, albumId);
        albums.set(albumId, (a = { store, byKey: store.itemsByKey() }));
      }
      return a;
    };
    const refusal = (e) => {
      // Checked first: constructing an AlbumStore would create directories for a made-up album.
      if (!albums.has(e.albumId) && !existsSync(join(root, e.albumId, 'items.json'))) return `unknown album: ${e.albumId}`;
      const { store, byKey } = open(e.albumId);
      let durationSec;
      if (e.kind === 'albumTrim' && store.hasVideo(e.mediaKey)) {
        const path = store.videoPath(e.mediaKey);
        try {
          if (!durations.has(path)) durations.set(path, probeDurationSecSync(path));
        } catch (err) { return `cannot probe video: ${err.message}`; }
        durationSec = durations.get(path);
      }
      try {
        if (e.kind === 'albumDecision') store.checkDecision(e.mediaKey, e.decision, byKey);
        else store.checkTrim(e.mediaKey, e.startSec, e.endSec, durationSec, byKey);
      } catch (err) {
        if (err.code || err instanceof SyntaxError) throw err; // a broken store is a 500, not a refusal
        return err.message;
      }
      return null;
    };
    refusal.store = (albumId) => open(albumId).store;
    return refusal;
  }

  /** Writes, for each key of one album, the winner among the events the store accepts. */
  projectAlbum(albumId, keys = this.albums.get(albumId)?.keys() ?? [], refusal = this.#checker()) {
    const decisions = {};
    const trims = {};
    let waiting = this.waiting.get(albumId);
    for (const key of keys) {
      const records = this.albums.get(albumId)?.get(key);
      if (!records) continue;
      const e = acceptedWinner(records, refusal);
      if (e !== winner(records)) {
        if (!waiting) this.waiting.set(albumId, (waiting = new Set()));
        waiting.add(key);
      } else waiting?.delete(key);
      if (!e) continue;
      if (e.kind === 'albumDecision') decisions[e.mediaKey] = e.decision;
      else trims[e.mediaKey] = { startSec: e.startSec, endSec: e.endSec };
    }
    if (waiting && !waiting.size) this.waiting.delete(albumId);
    if (Object.keys(decisions).length || Object.keys(trims).length) refusal.store(albumId).applyChoices(decisions, trims);
  }

  project(albumId, mediaKey, kind) {
    this.projectAlbum(albumId, [`${kind} ${mediaKey}`]);
  }

  /** POST /events: raw write, then contact, projection and the receipt. */
  receive(install, elements) {
    this.append(elements);
    const { installId, build, highestSeq, waiting } = install;
    this.#contact({ installId, build, highestSeq, waiting });

    const held = new Set();
    const stored = elements.map((el) => {
      const id = usableId(el);
      if (!id) return el;
      held.add(id);
      return this.byId.get(id);
    });
    // This request's keys, plus every key still waiting for its item (album-fetch marks videos from its own process).
    const touched = new Map([...this.waiting].map(([albumId, keys]) => [albumId, new Set(keys)]));
    for (const e of stored) {
      if (!usableId(e) || !isAlbumEvent(e) || payloadProblem(e)) continue;
      if (!touched.has(e.albumId)) touched.set(e.albumId, new Set());
      touched.get(e.albumId).add(`${e.kind} ${e.mediaKey}`);
    }
    const refusal = this.#checker();
    for (const [albumId, keys] of touched) this.projectAlbum(albumId, keys, refusal);

    const problems = stored.flatMap((e, index) => {
      const eventId = usableId(e);
      if (!eventId) return [{ index, reason: 'no usable eventId (a string of 1-64 chars)' }];
      const owner = this.installs.get(e.installId)?.seqOwner.get(e.seq);
      const reason = payloadProblem(e) ?? envelopeProblem(e)
        ?? (owner && owner !== eventId ? `seq ${e.seq} is also used by ${owner}` : null)
        ?? (isAlbumEvent(e) ? refusal(e) : null);
      return reason ? [{ eventId, index, reason }] : [];
    });
    const { held: count, highestSeq: highest, missing, missingCount } = this.#summary(installId);
    return { held: [...held], problems, install: { installId, held: count, highestSeq: highest, missing, missingCount } };
  }

  #summary(installId) {
    const inst = this.installs.get(installId);
    const seqs = [...(inst?.seqOwner.keys() ?? [])].sort((a, b) => a - b);
    const highestSeq = Math.max(this.contacts.get(installId)?.highestSeq ?? 0, seqs.at(-1) ?? 0);
    // Ranges from the held numbers, never a 1..highestSeq loop: the phone's count is untrusted.
    const missing = [];
    let next = 1;
    for (const s of [...seqs, highestSeq + 1]) {
      if (s > next) missing.push([next, s - 1]);
      next = s + 1;
    }
    const missingCount = missing.reduce((n, [from, to]) => n + to - from + 1, 0);
    return { held: inst?.held ?? 0, highestSeq, missing, missingCount };
  }

  #indexContact(c) {
    if (c.userAgent !== undefined) {
      this.oldBuilds.set(c.userAgent, { userAgent: c.userAgent, lastContactAt: c.at, requests: c.requests, writtenAt: Date.parse(c.at) });
      return;
    }
    const highestSeq = Math.max(this.contacts.get(c.installId)?.highestSeq ?? 0, isSeq(c.highestSeq) ? c.highestSeq : 0);
    this.contacts.set(c.installId, { ...c, highestSeq });
  }

  #contact(contact) {
    const c = { ...contact, at: new Date().toISOString() };
    durableAppend(this.contactsPath, `${JSON.stringify(c)}\n`);
    this.#indexContact(c);
  }

  /** Counted on every request, written at most once per user agent per 10 minutes (an album is hundreds of GETs). */
  recordOldBuild(userAgent) {
    const cur = this.oldBuilds.get(userAgent);
    const requests = (cur?.requests ?? 0) + 1;
    if (!cur || Date.now() - cur.writtenAt >= OLD_BUILD_WRITE_MS) return this.#contact({ userAgent, requests });
    cur.requests = requests;
    cur.lastContactAt = new Date().toISOString();
  }

  status() {
    const ids = new Set([...this.contacts.keys(), ...this.installs.keys()]);
    const installs = [...ids].map((installId) => {
      const c = this.contacts.get(installId);
      return { installId, build: c?.build ?? null, lastContactAt: c?.at ?? null, waiting: c?.waiting ?? null, ...this.#summary(installId) };
    });
    return { installs, oldBuilds: [...this.oldBuilds.values()].map(({ writtenAt, ...o }) => o) };
  }

  /** Latest per key across this log and the old swipe log, over decisions that predate any event. */
  restore(oldSwipes) {
    const items = new Map();
    const groups = new Map();
    const albums = new Map();
    const album = (albumId) => {
      if (!albums.has(albumId)) albums.set(albumId, { decisions: new Map(), trims: new Map() });
      return albums.get(albumId);
    };
    for (const a of readAlbumState(this.albumsRoot())) {
      for (const [key, decision] of Object.entries(a.decisions)) album(a.albumId).decisions.set(key, { decision, at: a.decisionsAt });
      for (const [key, t] of Object.entries(a.trims)) album(a.albumId).trims.set(key, { startSec: t.startSec, endSec: t.endSec, at: a.trimsAt });
    }

    const events = [...this.byId.values()].filter((e) => !payloadProblem(e));
    const byKey = (records, key) => {
      const out = new Map();
      for (const r of records) {
        if (!out.has(r[key])) out.set(r[key], []);
        out.get(r[key]).push(r);
      }
      return out;
    };
    for (const [itemId, records] of byKey([...oldSwipes, ...events.filter((ev) => ev.kind === 'swipe')], 'itemId')) {
      const e = winner(records);
      const item = { state: e.state, monthKey: e.monthKey, at: e.at };
      // What another phone finds the photo by, since item ids are per phone.
      // Only a complete one: the app cannot decode the answer around a partial one.
      const described = records.filter((r) => typeof r.asset?.creationDate === 'string'
        && ['pixelWidth', 'pixelHeight', 'mediaType'].every((k) => Number.isInteger(r.asset[k])));
      if (described.length) item.asset = winner(described).asset;
      items.set(itemId, item);
    }
    for (const [groupKey, records] of byKey(events.filter((ev) => ev.kind === 'group'), 'groupKey')) {
      const e = winner(records);
      groups.set(groupKey, { resolved: e.resolved, at: e.at });
    }

    const refusal = this.#checker();
    for (const [albumId, keys] of this.albums) {
      for (const list of keys.values()) {
        // What the store would show; an event waiting for its item is still the person's latest word.
        const e = acceptedWinner(list, refusal) ?? winner(list);
        if (e.kind === 'albumDecision') album(albumId).decisions.set(e.mediaKey, { decision: e.decision, at: e.at });
        else album(albumId).trims.set(e.mediaKey, { startSec: e.startSec, endSec: e.endSec, at: e.at });
      }
    }
    return {
      items: Object.fromEntries(items),
      groups: Object.fromEntries(groups),
      albums: Object.fromEntries([...albums].map(([id, a]) => [id, { decisions: Object.fromEntries(a.decisions), trims: Object.fromEntries(a.trims) }])),
    };
  }
}
