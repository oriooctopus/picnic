/**
 * Durable add-only event log (~/.claude/rules/durable-data.md). Every element a
 * phone sends is appended to events.jsonl exactly as received and fsynced BEFORE
 * it is validated, applied or acknowledged. The file is never rewritten; the
 * album decisions.json / trims.json files are projections of it.
 * "Latest" means greatest (min(at, receivedAt), seq): a phone whose clock runs
 * ahead cannot outrank a choice received later. The stored `at` is left as sent.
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
const order = (a, b) => effectiveAt(a) - effectiveAt(b) || (isSeq(a.seq) ? a.seq : 0) - (isSeq(b.seq) ? b.seq : 0);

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
    for (const r of loadJsonl(path)) this.#index(r);
    for (const c of loadJsonl(this.contactsPath)) this.#indexContact(c);
    for (const albumId of this.albums.keys()) this.projectAlbum(albumId);
  }

  #index(record) {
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
  append(elements) {
    const receivedAt = new Date().toISOString();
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

  /** An accepted-or-refused request on an old album route. */
  appendLegacy(kind, albumId, mediaKey, body) {
    this.append([{ ...body, eventId: `legacy-${randomUUID()}`, installId: LEGACY_INSTALL, at: new Date().toISOString(), kind, albumId, mediaKey }]);
  }

  /** Why AlbumStore will not take this album event right now, or null. */
  #refusal(e) {
    const root = this.albumsRoot();
    // Checked first: constructing an AlbumStore would create directories for a made-up album.
    if (!existsSync(join(root, e.albumId, 'items.json'))) return `unknown album: ${e.albumId}`;
    const store = new AlbumStore(root, e.albumId);
    let durationSec;
    if (e.kind === 'albumTrim' && store.hasVideo(e.mediaKey)) {
      try { durationSec = probeDurationSecSync(store.videoPath(e.mediaKey)); } catch (err) { return `cannot probe video: ${err.message}`; }
    }
    try {
      if (e.kind === 'albumDecision') store.checkDecision(e.mediaKey, e.decision);
      else store.checkTrim(e.mediaKey, e.startSec, e.endSec, durationSec);
    } catch (err) {
      if (err.code || err instanceof SyntaxError) throw err; // a broken store is a 500, not a refusal
      return err.message;
    }
    return null;
  }

  /** Writes the winner for one key: the latest event (see `order`) that the store accepts. */
  project(albumId, mediaKey, kind) {
    const events = this.albums.get(albumId)?.get(`${kind} ${mediaKey}`);
    if (!events) return;
    const e = [...events].sort(order).findLast((ev) => !this.#refusal(ev));
    if (!e) return;
    const store = new AlbumStore(this.albumsRoot(), albumId);
    if (kind === 'albumDecision') {
      if ((store.loadDecisions()[mediaKey] ?? null) !== e.decision) store.setDecision(mediaKey, e.decision);
    } else {
      const cur = store.loadTrims()[mediaKey];
      if (cur?.startSec !== e.startSec || cur?.endSec !== e.endSec) store.setTrim(mediaKey, e.startSec, e.endSec);
    }
  }

  projectAlbum(albumId) {
    for (const [e] of this.albums.get(albumId)?.values() ?? []) this.project(albumId, e.mediaKey, e.kind);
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
    const keys = new Map();
    for (const e of stored) {
      if (usableId(e) && isAlbumEvent(e) && !payloadProblem(e)) keys.set(`${e.albumId} ${e.kind} ${e.mediaKey}`, e);
    }
    for (const e of keys.values()) this.project(e.albumId, e.mediaKey, e.kind);

    const problems = stored.flatMap((e, index) => {
      const eventId = usableId(e);
      if (!eventId) return [{ index, reason: 'no usable eventId (a string of 1-64 chars)' }];
      const owner = this.installs.get(e.installId)?.seqOwner.get(e.seq);
      const reason = payloadProblem(e) ?? envelopeProblem(e)
        ?? (owner && owner !== eventId ? `seq ${e.seq} is also used by ${owner}` : null)
        ?? (isAlbumEvent(e) ? this.#refusal(e) : null);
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
    for (const e of [...oldSwipes, ...events.filter((ev) => ev.kind === 'swipe')].sort(order)) items.set(e.itemId, { state: e.state, monthKey: e.monthKey, at: e.at });
    for (const e of events.filter((ev) => ev.kind === 'group').sort(order)) groups.set(e.groupKey, { resolved: e.resolved, at: e.at });

    for (const [albumId, keys] of this.albums) {
      for (const list of keys.values()) {
        const sorted = [...list].sort(order);
        // What the store would show; an event waiting for its item is still the person's latest word.
        const e = sorted.findLast((ev) => !this.#refusal(ev)) ?? sorted.at(-1);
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
