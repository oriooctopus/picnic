import { createHash } from 'node:crypto';
import { readFileSync, appendFileSync, existsSync, mkdirSync, writeFileSync, truncateSync, statSync } from 'node:fs';
import { dirname } from 'node:path';

// not_in_google: a human verified the photo is absent from the Google Photos
// library (already in Trash, or deleted on the phone before it ever uploaded),
// so there is nothing left to mirror. Set only via POST /close/:id.
export const STATUSES = ['queued', 'trashed', 'needs_review', 'error', 'not_in_google'];

/**
 * Deterministic job id from the idempotency key (filename + creationDate).
 * Same (filename, creationDate) pair always yields the same id, which is
 * what makes POST /queue idempotent.
 */
export function jobKey(filename, creationDate) {
  return createHash('sha256').update(`${filename}|${creationDate}`).digest('hex').slice(0, 24);
}

/** Deterministic job id for a replace job, from the app-side job's UUID. */
export function replaceJobId(clientId) {
  return createHash('sha256').update(`replace|${clientId}`).digest('hex').slice(0, 24);
}

export const isReplaceJob = (job) => job.kind === 'replace';

function isJson(text) {
  try {
    JSON.parse(text);
    return true;
  } catch (e) {
    if (e instanceof SyntaxError) return false;
    throw e;
  }
}

/**
 * Append-only JSONL job store. Each line is a full job snapshot; the latest
 * line for a given id is that job's current state. Nothing is ever mutated
 * in place — updates are appended as new lines with the same id.
 */
export class JobQueue {
  constructor(filePath) {
    this.filePath = filePath;
    const dir = dirname(filePath);
    if (!existsSync(dir)) mkdirSync(dir, { recursive: true });
    if (!existsSync(filePath)) writeFileSync(filePath, '');
    this.repairTail();
  }

  /**
   * A crash mid-append can leave a last line with no newline. A complete job is
   * kept (newline added); a torn one is copied aside and cut off, so the next
   * append starts on its own line.
   */
  repairTail() {
    const raw = readFileSync(this.filePath);
    if (raw.length === 0 || raw.at(-1) === 0x0a) return;
    const cut = raw.lastIndexOf(0x0a) + 1;
    const tail = raw.subarray(cut);
    if (isJson(tail.toString('utf8'))) {
      appendFileSync(this.filePath, '\n');
      return;
    }
    const aside = `${this.filePath}.torn-${Date.now()}`;
    writeFileSync(aside, tail);
    // The worker appends to the same file: never cut bytes this read didn't see.
    if (statSync(this.filePath).size !== raw.length) return;
    truncateSync(this.filePath, cut);
    console.error(`[queue] torn last line in ${this.filePath} moved to ${aside}`);
  }

  /** Load all jobs, folded down to latest-state-per-id, in first-seen order. */
  loadAll() {
    const raw = readFileSync(this.filePath, 'utf8');
    const order = [];
    const byId = new Map();
    const split = raw.split('\n');
    for (const [i, line] of split.entries()) {
      const trimmed = line.trim();
      // The last piece is only non-empty when its newline is missing (torn or still being written).
      if (!trimmed || (i === split.length - 1 && !isJson(trimmed))) continue;
      const job = JSON.parse(trimmed);
      if (!byId.has(job.id)) order.push(job.id);
      byId.set(job.id, job);
    }
    return order.map((id) => byId.get(id));
  }

  getById(id) {
    return this.loadAll().find((j) => j.id === id) ?? null;
  }

  /** Append a job snapshot (create or update) as a new line. */
  append(job) {
    this.repairTail();
    appendFileSync(this.filePath, JSON.stringify(job) + '\n');
    return job;
  }

  /**
   * Idempotent enqueue, one job per filename+creationDate. `clientId` is the
   * app's id for ONE delete: the same id again is a re-sent request and changes
   * nothing, a new id is a new delete (the photo was restored and deleted again,
   * or a second photo shares the filename and second) and re-queues a finished
   * job. Without a clientId (older app builds) every repeat counts as a re-send.
   *
   * Never a second job for the same photo: with two queued jobs sharing a
   * filename, the worker's findMatchingJob refuses to guess and trashes neither.
   * One queued job is enough, since the worker trashes every copy it finds.
   */
  enqueue({ filename, creationDate, pixelWidth, pixelHeight, mediaType, isLivePhoto, clientId }) {
    const id = jobKey(filename, creationDate);
    const existing = this.getById(id);
    const now = new Date().toISOString();
    if (existing) {
      const clientIds = existing.clientIds ?? [];
      if (!clientId || clientIds.includes(clientId)) return { job: existing, created: false };
      const patch = { clientIds: [...clientIds, clientId] };
      // createdAt restarts too: the app's backlog banner measures the wait from it.
      if (existing.status !== 'queued') {
        Object.assign(patch, { status: 'queued', attempts: 0, comparison: null, error: null, autoDrainRetried: false, createdAt: now });
      }
      return { job: this.update(id, patch), created: false };
    }
    const job = {
      id,
      filename,
      creationDate,
      pixelWidth,
      pixelHeight,
      mediaType: mediaType ?? null,
      isLivePhoto: !!isLivePhoto,
      clientIds: clientId ? [clientId] : [],
      status: 'queued',
      attempts: 0,
      comparison: null,
      error: null,
      createdAt: now,
      updatedAt: now,
    };
    this.append(job);
    return { job, created: true };
  }

  /**
   * Idempotent enqueue of a trim-replace job (kind 'replace'): the app trimmed
   * a video and uploaded the trimmed file, which the worker must put into
   * Google Photos before trashing the stale full-length original. `id` is
   * replaceJobId(clientId), so a re-sent upload of the same app-side job
   * returns the existing job. The file itself lives on disk (replace.file),
   * never inline in queue.jsonl.
   */
  enqueueReplace({ clientId, filename, creationDate, pixelWidth, pixelHeight, file, bytes, durationSec }) {
    const id = replaceJobId(clientId);
    const existing = this.getById(id);
    if (existing) return { job: existing, created: false };
    const now = new Date().toISOString();
    const job = {
      id,
      kind: 'replace',
      filename,
      creationDate,
      pixelWidth,
      pixelHeight,
      mediaType: 'video',
      isLivePhoto: false,
      status: 'queued',
      attempts: 0,
      comparison: null,
      error: null,
      replace: { file, bytes, durationSec, phase: 'received', uploadName: null, newItem: null },
      createdAt: now,
      updatedAt: now,
    };
    this.append(job);
    return { job, created: true };
  }

  /** Append an updated snapshot of an existing job (status transition etc). */
  update(id, patch) {
    const existing = this.getById(id);
    if (!existing) throw new Error(`no job with id ${id}`);
    const next = { ...existing, ...patch, id, updatedAt: new Date().toISOString() };
    this.append(next);
    return next;
  }

  /** Per-status counts; `kind` ('replace' | 'delete') restricts to that job kind (missing kind = delete). */
  counts(kind) {
    const jobs = this.loadAll().filter((j) => !kind || (j.kind === 'replace' ? 'replace' : 'delete') === kind);
    const counts = Object.fromEntries(STATUSES.map((s) => [s, 0]));
    for (const j of jobs) counts[j.status] = (counts[j.status] ?? 0) + 1;
    return counts;
  }
}
