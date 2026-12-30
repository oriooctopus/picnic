import { createServer } from 'node:http';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { existsSync, mkdirSync, readFileSync, writeFileSync, openSync, closeSync, statSync, createWriteStream, renameSync, rmSync } from 'node:fs';
import { pipeline } from 'node:stream/promises';
import { JobQueue, STATUSES, replaceJobId } from './lib/queue.mjs';
import { sendBuffer, sendFile } from './lib/pace.mjs';
import { loadToken, checkBearerAuth, tokensMatch } from './lib/auth.mjs';
import { createAutoDrain, createCdpProbe, createWorkerSpawn, isAutoDrainEnabled } from './lib/autodrain.mjs';
import { SwipeLog } from './lib/swipes.mjs';
import { EventLog } from './lib/events.mjs';
import { ReconcileStore, sectionForCameraModel } from './lib/reconcile.mjs';
import { AlbumStore, ID_RE, defaultAlbumsDir } from './lib/album.mjs';
import { SuperappUploads, RESOLVE_ACTIONS } from './lib/superapp-uploads.mjs';
import { probeDurationSec } from './lib/video-trim.mjs';
import { SimilarityStore, MONTH_RE, KEY_RE } from './lib/similarity.mjs';

// NOTE: SPEC.md / task instructions said 8306, but ~/.claude/rules/ports.md
// already has 8306 assigned to another local service (verified live and
// running on this machine) — using it would collide. Using 8307 instead,
// registered in ports.md. The iOS app's mirror-queue base URL must match.
const PORT = 8307;
const HOST = '0.0.0.0';
const TOKEN_PATH = process.env.PICNIC_TOKEN_PATH || join(homedir(), '.config/picnic/token');
const QUEUE_PATH = process.env.PICNIC_QUEUE_PATH || join(homedir(), '.local/share/picnic/queue.jsonl');
// Overridable the same way as QUEUE_PATH so tests never touch the real
// thumbs directory. This is a directory (not a single file) because each
// job gets its own <id>.jpg -- see decodeThumbnail()/POST /queue below.
const THUMBS_DIR = process.env.PICNIC_THUMBS_DIR || join(homedir(), '.local/share/picnic/thumbs');
// Cap chosen generously above the ~5-20KB the iOS app is expected to send
// (per the brief) -- this exists only to stop a malformed/huge body from
// writing an unbounded file to disk, not to police normal thumbnail sizes.
const MAX_THUMBNAIL_BYTES = 2 * 1024 * 1024;
// Overridable the same way as QUEUE_PATH so tests never touch the real
// ~/.local/share/picnic/reconcile — see lib/reconcile.mjs's ReconcileStore.
const RECONCILE_DIR = process.env.PICNIC_RECONCILE_DIR || join(homedir(), '.local', 'share', 'picnic', 'reconcile');

// Trimmed videos uploaded by POST /replace, one <jobId>.mov per replace job
// (never inline in queue.jsonl). Resolved per request so tests can set it late.
const replaceDir = () => process.env.PICNIC_REPLACE_DIR || join(homedir(), '.local/share/picnic/replace');
const MAX_REPLACE_BYTES = 4 * 1024 * 1024 * 1024;

// Written by the location server (same box) on every Superapp /drop of a photo/video; read-only here.
const SUPERAPP_UPLOADS_PATH = process.env.PICNIC_SUPERAPP_UPLOADS_PATH || join(homedir(), '.config/assistant/location/superapp-uploads.jsonl');
const SUPERAPP_RESOLUTIONS_PATH = process.env.PICNIC_SUPERAPP_RESOLUTIONS_PATH || join(homedir(), '.local/share/picnic/superapp-resolutions.jsonl');
const superappUploads = new SuperappUploads(SUPERAPP_UPLOADS_PATH, SUPERAPP_RESOLUTIONS_PATH);

// Compare-grouping ground truth: month uploads from the app (photos + thumbs +
// adjacent-pair distances) and Oliver's same/different labels. Resolved per
// request so tests can set the env late.
const similarityStore = () => new SimilarityStore(process.env.PICNIC_SIMILARITY_DIR || join(homedir(), '.local/share/picnic/similarity'));
const SIMILARITY_HTML_PATH = join(dirname(fileURLToPath(import.meta.url)), 'similarity-review.html');
// Append-only record of every phone swipe; loaded once so eventId dedupe is in-memory.
const swipes = new SwipeLog(process.env.PICNIC_SWIPES_PATH || join(homedir(), '.local', 'share', 'picnic', 'swipes.jsonl'));
const MAX_SIMILARITY_UPLOAD_BYTES = 40 * 1024 * 1024;

const queue = new JobQueue(QUEUE_PATH);
// Created eagerly (mirrors JobQueue's own directory bootstrap) so the first
// POST /queue with a thumbnail never races a lazy mkdir.
if (!existsSync(THUMBS_DIR)) mkdirSync(THUMBS_DIR, { recursive: true });
const reconcile = new ReconcileStore(RECONCILE_DIR);

/** Serve a file with single-range HTTP Range support (AVPlayer needs 206s). */
function serveRange(req, res, path, contentType) {
  const size = statSync(path).size;
  const header = req.headers.range;
  const base = { 'Content-Type': contentType, 'Accept-Ranges': 'bytes' };
  if (!header) {
    res.writeHead(200, { ...base, 'Content-Length': size });
    return sendFile(req, res, path);
  }
  const m = /^bytes=(\d*)-(\d*)$/.exec(header);
  let start, end;
  if (m && (m[1] || m[2])) {
    if (m[1] === '') { start = Math.max(0, size - Number(m[2])); end = size - 1; }
    else { start = Number(m[1]); end = m[2] === '' ? size - 1 : Math.min(Number(m[2]), size - 1); }
  }
  if (start === undefined || start >= size || start > end) {
    res.writeHead(416, { ...base, 'Content-Range': `bytes */${size}` });
    return res.end();
  }
  res.writeHead(206, { ...base, 'Content-Range': `bytes ${start}-${end}/${size}`, 'Content-Length': end - start + 1 });
  return sendFile(req, res, path, { start, end });
}

// Remote album triage (lib/album.mjs). Resolved per request so tests can set PICNIC_ALBUMS_DIR late.
const albumStore = (albumId) => new AlbumStore(defaultAlbumsDir(), albumId);

function thumbPath(id) {
  return join(THUMBS_DIR, `${id}.jpg`);
}

/**
 * Decode+validate an inbound base64 JPEG. Thrown messages are surfaced
 * verbatim in the 400 response, so keep them specific enough for the app
 * dev to act on. Validation lives here (not in lib/queue.mjs) because this
 * is the actual system boundary -- untrusted bytes arriving over HTTP.
 */
function decodeThumbnail(base64) {
  if (typeof base64 !== 'string' || base64.length === 0) {
    throw new Error('thumbnailBase64 must be a non-empty base64 string');
  }
  // Buffer.from(str, 'base64') silently ignores invalid characters instead
  // of throwing, so a malformed string would otherwise decode "successfully"
  // into garbage bytes. Reject anything that isn't well-formed base64 first.
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(base64) || base64.length % 4 !== 0) {
    throw new Error('thumbnailBase64 is not valid base64');
  }
  const buffer = Buffer.from(base64, 'base64');
  if (buffer.length > MAX_THUMBNAIL_BYTES) {
    throw new Error(`thumbnail exceeds max size of ${MAX_THUMBNAIL_BYTES} bytes (got ${buffer.length})`);
  }
  return buffer;
}

// Pre-thumbnails this was 1e6 (1MB), plenty for the plain job-metadata body.
// A base64-encoded 2MB thumbnail (MAX_THUMBNAIL_BYTES below) needs ~2.7MB of
// JSON body on its own (base64's ~4/3 blowup), so the old cap would silently
// req.destroy() the connection -- no response, not even a 400 -- for any
// thumbnail near the size decodeThumbnail() is supposed to accept and reject
// cleanly. Sized with headroom above the worst case so the 2MB decode cap
// is the thing that actually rejects oversized thumbnails, not this one.
const MAX_REQUEST_BODY_BYTES = 4 * 1024 * 1024;

/** JSON.parse for a REQUEST body: the client's mistake is a 400. Server files keep parsing to a 500. */
function parseBody(text) {
  try {
    return JSON.parse(text);
  } catch (e) {
    e.status = 400;
    throw e;
  }
}

function readJsonBody(req, maxBytes = MAX_REQUEST_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    // utf8 decoding on the stream, not per chunk: `data += chunk` on raw
    // Buffers turned a multi-byte character split across two chunks into
    // U+FFFD in any body over ~64KB.
    req.setEncoding('utf8');
    let data = '';
    let tooBig = false;
    req.on('data', (chunk) => {
      if (tooBig) return;
      data += chunk;
      if (data.length > maxBytes) {
        // Answer 413 (via the handler's catch) and drain the rest. This used
        // to req.destroy(), which settled nothing: no response, a hung
        // handler, and the app saw a transport error and retried forever,
        // blocking its queue behind the oversized job.
        tooBig = true;
        data = '';
        const err = new Error(`body over ${maxBytes} bytes`);
        err.status = 413;
        reject(err);
      }
    });
    req.on('end', () => {
      if (!data) return resolve({});
      try {
        resolve(parseBody(data));
      } catch (e) {
        e.rawText = data;
        reject(e);
      }
    });
    req.on('error', reject);
  });
}

function send(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(payload);
}

function requireAuth(req, res) {
  const token = loadToken(TOKEN_PATH);
  if (!checkBearerAuth(req, token)) {
    send(res, 401, { error: 'unauthorized' });
    return false;
  }
  return true;
}

/**
 * Same bearer-header check as requireAuth(), plus a `?token=` fallback --
 * ONLY for the two browser-facing GET routes (/issues, /thumb/:id). Oliver
 * opens these from a browser tab, which cannot attach an Authorization
 * header, so the query param is the only way in. Every other route keeps
 * bearer-only auth via requireAuth() above; do not reuse this for POSTs.
 */
function requireAuthQueryOrHeader(req, res, url) {
  const token = loadToken(TOKEN_PATH);
  if (checkBearerAuth(req, token)) return true;
  const queryToken = url.searchParams.get('token');
  if (queryToken && tokensMatch(queryToken, token)) return true;
  send(res, 401, { error: 'unauthorized' });
  return false;
}

function escapeHtml(str) {
  return String(str).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

/**
 * Renders the stalled-job review panel: every needs_review/error job with
 * whatever thumbnail we captured, so Oliver can tell what a photo WAS
 * without pulling up a browser to go find it. `jobs` is expected pre-sorted
 * (newest first) and pre-filtered by the caller. `token` is appended to
 * every /thumb/:id src -- see the GET /issues route for why.
 */
function renderIssuesPage(jobs, token) {
  const needsReviewCount = jobs.filter((j) => j.status === 'needs_review').length;
  const errorCount = jobs.filter((j) => j.status === 'error').length;
  const tokenQs = `?token=${encodeURIComponent(token)}`;

  const cards = jobs
    .map((job) => {
      const thumb = job.hasThumbnail
        ? `<img class="thumb" src="/thumb/${encodeURIComponent(job.id)}${tokenQs}" alt="${escapeHtml(job.filename)}" loading="lazy">`
        : `<div class="thumb placeholder">no thumbnail</div>`;
      // worker.mjs writes a genuine no-match (the common case -- almost
      // every needs_review job) into comparison.reason and leaves `error`
      // null; `error` itself is only set on an exception path (a crash,
      // an unconfirmed trash). Reading `error` alone showed "(no reason
      // recorded)" on nearly the whole panel against the real 17 stalled
      // jobs -- comparison.reason must be checked first.
      const rawReason = job.comparison?.reason || job.error;
      const reason = rawReason ? escapeHtml(rawReason) : '(no reason recorded)';
      return `
        <div class="card">
          ${thumb}
          <div class="meta">
            <div class="filename">${escapeHtml(job.filename)}${job.kind === 'replace' ? ' <span class="status">trim replace</span>' : ''}</div>
            <div class="row"><span class="label">captured</span> ${escapeHtml(job.creationDate)}</div>
            <div class="row"><span class="label">size</span> ${escapeHtml(job.pixelWidth)}&times;${escapeHtml(job.pixelHeight)}</div>
            <div class="row"><span class="status ${escapeHtml(job.status)}">${escapeHtml(job.status)}</span></div>
            <div class="reason">${reason}</div>
          </div>
        </div>`;
    })
    .join('\n');

  return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Picnic — stalled jobs</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    padding: 16px;
    background: #14151a;
    color: #e8e8ec;
    font: 14px/1.4 -apple-system, system-ui, sans-serif;
  }
  h1 { font-size: 18px; margin: 0 0 4px; }
  .counts { color: #9a9aa5; margin-bottom: 16px; }
  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(160px, 1fr));
    gap: 12px;
  }
  .card {
    background: #1e1f26;
    border: 1px solid #2c2d36;
    border-radius: 10px;
    overflow: hidden;
    display: flex;
    flex-direction: column;
  }
  .thumb {
    width: 100%;
    aspect-ratio: 1 / 1;
    object-fit: cover;
    display: block;
    background: #0e0f13;
  }
  .thumb.placeholder {
    display: flex;
    align-items: center;
    justify-content: center;
    color: #55565f;
    font-size: 12px;
    text-align: center;
    padding: 8px;
  }
  .meta { padding: 8px 10px 10px; min-width: 0; }
  .filename {
    font-weight: 600;
    font-size: 12.5px;
    overflow-wrap: break-word;
    margin-bottom: 4px;
  }
  .row { color: #b6b6c0; font-size: 12px; margin-bottom: 2px; }
  .label { color: #77787f; }
  .status {
    display: inline-block;
    border-radius: 4px;
    padding: 1px 6px;
    font-size: 11px;
    text-transform: uppercase;
    letter-spacing: 0.03em;
  }
  .status.needs_review { background: #3a2f0f; color: #f0c14b; }
  .status.error { background: #3a1414; color: #f07070; }
  .reason {
    margin-top: 6px;
    color: #d0d0d8;
    font-size: 12px;
    overflow-wrap: break-word;
  }
  .empty { color: #9a9aa5; }
</style>
</head>
<body>
  <h1>Stalled jobs</h1>
  <div class="counts">${needsReviewCount} needs_review, ${errorCount} error (${jobs.length} total)</div>
  ${jobs.length ? `<div class="grid">${cards}</div>` : '<p class="empty">Nothing stalled.</p>'}
</body>
</html>`;
}

// A no-op stand-in used whenever createApp() is called without a real
// autoDrain (every test file, since server.test.mjs imports createApp()
// directly with no args) -- this is what keeps `node --test` from ever
// starting a real 90s/10min timer or touching the network: only the
// `if (import.meta.url === ...)` block at the bottom of this file, which
// only runs when queue-server.mjs is executed as the actual server process,
// constructs the real one via createCdpProbe()/createWorkerSpawn().
const NOOP_AUTO_DRAIN = {
  notifyEnqueued() {},
  isRunning: () => false,
  getStatus: () => ({ enabled: false, running: false, lastRun: null }),
};

// Where a spawned reconcile worker's stdout+stderr are logged (see
// spawnReconcileWorker). Was previously stdio:'ignore', which is how the
// March 2026 bug report happened: the worker crashed (a CDP disconnect
// mid-scan, going by candidates.jsonl's last-write timestamp) with its exit
// reason discarded, leaving status.json stuck on "scanning" forever with no
// trace of why.
const WORKER_LOG_DIR = process.env.PICNIC_WORKER_LOG_DIR || join(homedir(), '.local', 'share', 'picnic', 'worker-runs');

// Scan children currently in flight, keyed by month. Populated/cleared only
// by the real spawnReconcileWorker below (never by a test's injected
// `spawnReconcile` stub) — isReconcileScanRunningDefault reads it to refuse a
// second concurrent scan for the same month via POST /reconcile.
const runningReconcileScans = new Map();

/**
 * Wires a spawned reconcile worker's crash reporting: on a non-zero exit (or
 * a signal kill), marks the month "failed" and records why, so GET
 * /reconcile/:month's `error` field tells the phone what happened instead of
 * status.json sitting on "scanning" indefinitely. Split out from
 * spawnReconcileWorker so a test can attach it to a small fake child (e.g.
 * `spawn(process.execPath, ['-e', 'process.exit(1)'])`) instead of needing a
 * real worker.mjs/CDP/browser crash. Exported for that test.
 */
export function attachReconcileExitHandler(child, mode, month, logPath, push = pushScanReady) {
  child.on('exit', (code, signal) => {
    if (code === 0) {
      // One push per finished scan, never on failure/retry. The marker is written
      // BEFORE sending so a failed send is never retried into a second push.
      if (mode === 'scan' && reconcile.loadStatus(month) === 'ready' && !reconcile.wasPushed(month)) {
        reconcile.markPushed(month);
        Promise.resolve(push(month, reconcile.listCandidates(month).length)).catch((err) =>
          console.error(`[reconcile] scan-ready push for ${month} failed: ${err.message}`));
      }
      return;
    }
    const reason = signal ? `killed by signal ${signal}` : `exited with code ${code}`;
    reconcile.saveStatus(month, 'failed');
    reconcile.saveError(month, `reconcile ${mode} worker ${reason} — see ${logPath}`);
  });
}

const PUSH_URL = process.env.PICNIC_PUSH_URL || 'http://127.0.0.1:8302/push/send';
const MONTH_NAMES = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/** Phone push for a finished scan ("Nov: 12 to review") via the location-server's localhost /push/send. Throws on a non-2xx. */
export async function pushScanReady(month, count) {
  const label = MONTH_NAMES[Number(month.slice(5, 7)) - 1];
  const res = await fetch(PUSH_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      title: 'Picnic',
      body: count === 0 ? `${label}: nothing to review` : `${label}: ${count} to review`,
      data: { picnicReconcile: month },
    }),
  });
  if (!res.ok) throw new Error(`push/send returned HTTP ${res.status}`);
}

/**
 * Fire-and-forget spawn of a reconcile worker run. Mirrors
 * createWorkerSpawn's cwd resolution (worker.mjs lives next to this file);
 * detaches (the reconcile endpoints never await the scan/trash, they are
 * minutes-long browser runs) but no longer discards its output — stdout+
 * stderr go to a per-run log file so a crash is diagnosable after the fact.
 * `mode` is 'scan' or 'trash'.
 */
function spawnReconcileWorker(mode, month) {
  mkdirSync(WORKER_LOG_DIR, { recursive: true });
  // Timestamp in the filename (not just relying on mtime) so a rerun's log
  // never overwrites the previous failed run's -- that history is the whole
  // point of logging in the first place.
  const logPath = join(WORKER_LOG_DIR, `reconcile-${mode}-${month}-${Date.now()}.log`);
  const logFd = openSync(logPath, 'a');
  const child = spawn(process.execPath, ['worker.mjs', `--reconcile-${mode}=${month}`], {
    cwd: dirname(fileURLToPath(import.meta.url)),
    stdio: ['ignore', logFd, logFd],
    detached: true,
  });
  // The child inherited its own copy of the fd when spawned; our copy in
  // this process can (must) be closed right away or it leaks a descriptor
  // per reconcile run.
  closeSync(logFd);
  child.unref();
  if (mode === 'scan') {
    runningReconcileScans.set(month, child);
    child.on('exit', () => runningReconcileScans.delete(month));
  }
  attachReconcileExitHandler(child, mode, month, logPath);
  return child;
}

/** Order-independent identity of a manifest's asset set. */
function manifestKey(assets) {
  return JSON.stringify(
    assets.map((a) => [a.filename, a.creationDate, a.pixelWidth, a.pixelHeight]).sort((x, y) => (JSON.stringify(x) < JSON.stringify(y) ? -1 : 1)),
  );
}

/** Default isReconcileScanRunning: true only while a scan CHILD PROCESS is actually alive for that month. */
function isReconcileScanRunningDefault(month) {
  const child = runningReconcileScans.get(month);
  return !!child && child.exitCode === null && child.signalCode === null;
}

export function createApp({
  autoDrain = NOOP_AUTO_DRAIN,
  spawnReconcile = spawnReconcileWorker,
  isReconcileScanRunning = isReconcileScanRunningDefault,
  requestTimeoutMs = 5 * 60_000,
  uploadTimeoutMs = 6 * 60 * 60_000,
  uploadIdleTimeoutMs = 10 * 60_000,
} = {}) {
  // Read per app (not at import) so a restart replays the file and repairs the album projections.
  // Default is events.jsonl beside the queue, i.e. ~/.local/share/picnic/events.jsonl.
  const eventLog = new EventLog({
    path: process.env.PICNIC_EVENTS_PATH || join(dirname(QUEUE_PATH), 'events.jsonl'),
    albumsRoot: defaultAlbumsDir,
  });

  /** Body of an old album route; one that is not JSON is still kept raw before its 400. */
  const readLegacyBody = async (req, kind, albumId, mediaKey) => {
    try {
      return await readJsonBody(req);
    } catch (e) {
      if (e.rawText !== undefined) eventLog.appendLegacy(kind, albumId, mediaKey, { rawText: e.rawText });
      throw e;
    }
  };

  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url, `http://${req.headers.host}`);

      // server.requestTimeout has to be long enough for a big /replace upload on
      // a slow link, so every other request gets the ordinary limit here.
      if (!(req.method === 'POST' && url.pathname === '/replace' && checkBearerAuth(req, loadToken(TOKEN_PATH)))) {
        const timer = setTimeout(() => { if (!req.complete) req.socket.destroy(); }, requestTimeoutMs);
        req.once('close', () => clearTimeout(timer));
        req.once('end', () => clearTimeout(timer));
      }

      // A build too old to report its sequence numbers still shows up in /events/status.
      if (req.headers['user-agent']?.startsWith('Picnic/') && !req.headers['x-picnic-install']) {
        const token = loadToken(TOKEN_PATH);
        const queryToken = url.searchParams.get('token');
        if (checkBearerAuth(req, token) || (queryToken && tokensMatch(queryToken, token))) {
          eventLog.recordOldBuild(req.headers['user-agent']);
        }
      }

      if (req.method === 'GET' && url.pathname === '/health') {
        return send(res, 200, { ok: true });
      }

      if (url.pathname === '/trim-scan-report' && (req.method === 'POST' || req.method === 'GET')) {
        // Diagnostics for the app's launch backfill: what it saw for every
        // edited video (adjustment format, current vs original duration) and
        // why each was or wasn't queued. The phone's sandbox can't be read from
        // here, and "backfill queued nothing" is otherwise undiagnosable.
        // Latest report wins; small JSON, no schema enforced.
        if (!requireAuth(req, res)) return;
        const file = join(replaceDir(), 'scan-report.json');
        if (req.method === 'GET') {
          if (!existsSync(file)) return send(res, 404, { error: 'no report yet' });
          return send(res, 200, JSON.parse(readFileSync(file, 'utf8')));
        }
        const chunks = [];
        let size = 0;
        for await (const c of req) {
          size += c.length;
          if (size > 1_000_000) return send(res, 413, { error: 'report too large' });
          chunks.push(c);
        }
        const report = parseBody(Buffer.concat(chunks).toString('utf8'));
        mkdirSync(replaceDir(), { recursive: true });
        writeFileSync(file, JSON.stringify({ receivedAt: new Date().toISOString(), report }, null, 1));
        return send(res, 200, { ok: true });
      }

      const diagMatch = /^\/diag\/([a-z0-9-]+)$/.exec(url.pathname);
      if (diagMatch && (req.method === 'POST' || req.method === 'GET')) {
        // Named app diagnostics (e.g. launch-hangs: the app's main-thread
        // stall log, see HangRecorder.swift). Same latest-wins JSON file
        // pattern as /trim-scan-report above, one file per name.
        if (!requireAuth(req, res)) return;
        const file = join(replaceDir(), `diag-${diagMatch[1]}.json`);
        if (req.method === 'GET') {
          if (!existsSync(file)) return send(res, 404, { error: 'no report yet' });
          return send(res, 200, JSON.parse(readFileSync(file, 'utf8')));
        }
        const chunks = [];
        let size = 0;
        for await (const c of req) {
          size += c.length;
          if (size > 1_000_000) return send(res, 413, { error: 'report too large' });
          chunks.push(c);
        }
        const report = parseBody(Buffer.concat(chunks).toString('utf8'));
        mkdirSync(replaceDir(), { recursive: true });
        writeFileSync(file, JSON.stringify({ receivedAt: new Date().toISOString(), report }, null, 1));
        return send(res, 200, { ok: true });
      }

      if (req.method === 'POST' && url.pathname === '/replace') {
        // Trim-replace upload: the app trimmed a video and sends the trimmed
        // file so the worker can swap it into Google Photos (upload the trim,
        // confirm it, only then trash the full-length original). Raw
        // application/octet-stream body streamed to disk (videos are 100MB+,
        // so no JSON/base64); metadata rides in headers. 2xx means the whole
        // file is on disk and parses as video -- the app deletes its copy on it.
        if (!requireAuth(req, res)) return;
        const h = (name) => req.headers[name];
        const clientId = String(h('x-replace-id') ?? '');
        const filename = h('x-filename') ? decodeURIComponent(String(h('x-filename'))) : '';
        const creationDate = String(h('x-creation-date') ?? '');
        const pixelWidth = Number(h('x-pixel-width'));
        const pixelHeight = Number(h('x-pixel-height'));
        const declaredBytes = Number(h('content-length'));
        if (!/^[0-9A-Za-z-]{8,64}$/.test(clientId) || !filename || Number.isNaN(Date.parse(creationDate))
          || !(pixelWidth > 0) || !(pixelHeight > 0)) {
          req.resume();
          return send(res, 400, { error: 'x-replace-id, x-filename, x-creation-date (ISO8601), x-pixel-width, x-pixel-height are required' });
        }
        if (!(declaredBytes > 0) || declaredBytes > MAX_REPLACE_BYTES) {
          req.resume();
          return send(res, 400, { error: `content-length must be 1..${MAX_REPLACE_BYTES}` });
        }
        const jobId = replaceJobId(clientId);
        const existing = queue.getById(jobId);
        if (existing) {
          req.resume();
          await new Promise((resolve) => req.on('end', resolve));
          return send(res, 200, { job: existing, created: false });
        }
        const dir = replaceDir();
        mkdirSync(dir, { recursive: true });
        const finalPath = join(dir, `${jobId}.mov`);
        // Own part file per request: a stalled earlier attempt must not share one with its retry.
        const partPath = `${finalPath}.${randomUUID()}.part`;
        let received = 0;
        req.on('data', (chunk) => { received += chunk.length; });
        const { socket } = req;
        const cutStalled = () => socket.destroy();
        socket.setTimeout(uploadIdleTimeoutMs, cutStalled);
        try {
          await pipeline(req, createWriteStream(partPath));
        } catch (err) {
          rmSync(partPath, { force: true });
          throw err;
        } finally {
          socket.setTimeout(0);
          socket.off('timeout', cutStalled);
        }
        if (received !== declaredBytes) {
          rmSync(partPath, { force: true });
          return send(res, 400, { error: `received ${received} bytes, content-length said ${declaredBytes}` });
        }
        let durationSec;
        try {
          durationSec = await probeDurationSec(partPath);
        } catch (err) {
          rmSync(partPath, { force: true });
          return send(res, 400, { error: `uploaded file is not a readable video: ${err.message}` });
        }
        renameSync(partPath, finalPath);
        const { job, created } = queue.enqueueReplace({
          clientId, filename, creationDate, pixelWidth, pixelHeight, file: finalPath, bytes: received, durationSec,
        });
        autoDrain.notifyEnqueued();
        return send(res, created ? 201 : 200, { job, created });
      }

      if (req.method === 'POST' && url.pathname === '/queue') {
        if (!requireAuth(req, res)) return;
        const body = await readJsonBody(req);
        const { filename, creationDate, pixelWidth, pixelHeight, mediaType, isLivePhoto, thumbnailBase64, clientId } = body;
        if (!filename || !creationDate || !pixelWidth || !pixelHeight) {
          return send(res, 400, { error: 'filename, creationDate, pixelWidth, pixelHeight are required' });
        }
        if (clientId !== undefined && (typeof clientId !== 'string' || !clientId)) {
          return send(res, 400, { error: 'clientId must be a non-empty string' });
        }
        let { job, created } = queue.enqueue({
          filename,
          creationDate,
          pixelWidth,
          pixelHeight,
          mediaType,
          isLivePhoto,
          clientId,
        });
        // Fire-and-forget: notifyEnqueued() only (re)schedules a debounced
        // timer, it never awaits a worker run, so this never delays the
        // HTTP response. Only on a successful enqueue -- the 400 branch
        // above for missing fields returns before this line, so a failed
        // POST never arms a run for a job that was never stored.
        autoDrain.notifyEnqueued();

        // The thumbnail is a nice-to-have for the /issues panel, not the
        // job itself -- a bad/oversized thumbnail must not stop the mirror
        // job from being queued (that already happened above) or from
        // triggering auto-drain (that already fired above too). We only
        // report the problem via a 400, with the job included so the caller
        // can see it went through anyway.
        let thumbnailError = null;
        if (thumbnailBase64 !== undefined) {
          try {
            const buffer = decodeThumbnail(thumbnailBase64);
            // Stored on disk, never inlined into the job record: queue.jsonl
            // is append-only and rewrites the full record on every status
            // change, so an inline blob would be duplicated on every future
            // update. The record only carries the boolean flag.
            writeFileSync(thumbPath(job.id), buffer);
            job = queue.update(job.id, { hasThumbnail: true });
          } catch (err) {
            thumbnailError = err.message;
          }
        }

        if (thumbnailError) {
          return send(res, 400, { error: thumbnailError, job, created });
        }
        return send(res, created ? 201 : 200, { job, created });
      }

      if (req.method === 'GET' && url.pathname === '/superapp-uploads') {
        if (!requireAuth(req, res)) return;
        return send(res, 200, { uploads: superappUploads.listPending() });
      }

      if (req.method === 'POST' && url.pathname === '/superapp-uploads/resolve') {
        if (!requireAuth(req, res)) return;
        const { ids, action } = await readJsonBody(req);
        if (!RESOLVE_ACTIONS.includes(action)) {
          return send(res, 400, { error: `action must be one of ${RESOLVE_ACTIONS.join(', ')}` });
        }
        if (!Array.isArray(ids) || ids.some((id) => typeof id !== 'string' || !id)) {
          return send(res, 400, { error: 'ids must be an array of non-empty strings' });
        }
        return send(res, 200, { resolved: superappUploads.resolve(ids, action) });
      }

      if (req.method === 'GET' && url.pathname === '/queue') {
        if (!requireAuth(req, res)) return;
        const statusFilter = url.searchParams.get('status');
        const limit = Number(url.searchParams.get('limit') || 50);
        let jobs = queue.loadAll();
        if (statusFilter) {
          if (!STATUSES.includes(statusFilter)) {
            return send(res, 400, { error: `invalid status, must be one of ${STATUSES.join(', ')}` });
          }
          jobs = jobs.filter((j) => j.status === statusFilter);
        }
        const counts = queue.counts();
        const recent = jobs.slice(-limit).reverse();
        // Pull-based health surface (auto-drain never notifies anyone by
        // design -- see lib/autodrain.mjs -- so a stuck pipeline has to be
        // something a human can go LOOK at here instead). oldestQueuedWaitMs
        // is computed straight from the jobs already loaded above, not from
        // autoDrain, since it's a fact about the queue, not the scheduler.
        const allQueued = jobs.filter((j) => j.status === 'queued');
        const oldestQueued = allQueued.reduce(
          (oldest, j) => (oldest === null || j.createdAt < oldest ? j.createdAt : oldest),
          null
        );
        const autoDrainStatus = {
          ...autoDrain.getStatus(),
          oldestQueuedWaitMs: oldestQueued === null ? null : Date.now() - Date.parse(oldestQueued),
        };
        return send(res, 200, { counts, replaceCounts: queue.counts('replace'), total: jobs.length, jobs: recent, autoDrain: autoDrainStatus });
      }

      const retryMatch = /^\/retry\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'POST' && retryMatch) {
        if (!requireAuth(req, res)) return;
        const id = retryMatch[1];
        const existing = queue.getById(id);
        if (!existing) return send(res, 404, { error: 'no such job' });
        // A human-initiated retry always gets the full two-strategy
        // treatment again -- clear the auto-drain retry marker (see
        // lib/autodrain.mjs's module header, item 5b) along with the usual
        // status reset, or a job that already burned its one automatic
        // retry would never be eligible for another even after this.
        const job = queue.update(id, { status: 'queued', error: null, autoDrainRetried: false });
        autoDrain.notifyEnqueued();
        return send(res, 200, { job });
      }

      const closeMatch = /^\/close\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'POST' && closeMatch) {
        if (!requireAuth(req, res)) return;
        const id = closeMatch[1];
        const existing = queue.getById(id);
        if (!existing) return send(res, 404, { error: 'no such job' });
        const body = await readJsonBody(req);
        if (typeof body?.reason !== 'string' || body.reason.trim() === '') {
          return send(res, 400, { error: 'reason is required: say how absence from Google Photos was verified' });
        }
        const job = queue.update(id, { status: 'not_in_google', error: null, closedReason: body.reason.trim() });
        return send(res, 200, { job });
      }

      // ----- Swipe log: append-only record of every phone swipe -------------
      if (req.method === 'POST' && url.pathname === '/swipes') {
        if (!requireAuth(req, res)) return;
        const body = await readJsonBody(req, MAX_SIMILARITY_UPLOAD_BYTES);
        try {
          const result = swipes.append(body?.events);
          console.log(`swipes: accepted ${result.accepted}, duplicates ${result.duplicates}`);
          return send(res, 200, result);
        } catch (e) {
          console.log(`swipes rejected: ${e.message}`);
          return send(res, 400, { error: e.message });
        }
      }
      if (req.method === 'GET' && url.pathname === '/swipes/latest') {
        if (!requireAuth(req, res)) return;
        return send(res, 200, { items: swipes.latest() });
      }

      // ----- Durable event log (lib/events.mjs) -----------------------------
      if (req.method === 'POST' && url.pathname === '/events') {
        if (!requireAuth(req, res)) return;
        const body = await readJsonBody(req, MAX_SIMILARITY_UPLOAD_BYTES);
        if (typeof body?.install?.installId !== 'string' || !body.install.installId || !Array.isArray(body.events)) {
          return send(res, 400, { error: 'install (with installId) and events (an array) are required' });
        }
        const receipt = eventLog.receive(body.install, body.events);
        console.log(`events: held ${receipt.held.length}, problems ${receipt.problems.length}, missing ${receipt.install.missingCount}`);
        return send(res, 200, receipt);
      }
      if (req.method === 'GET' && url.pathname === '/events/restore') {
        if (!requireAuth(req, res)) return;
        return send(res, 200, eventLog.restore(swipes.events));
      }
      if (req.method === 'GET' && url.pathname === '/events/status') {
        if (!requireAuth(req, res)) return;
        return send(res, 200, eventLog.status());
      }

      // ----- Compare-similarity ground-truth routes -------------------------
      // month / key are validated (MONTH_RE / KEY_RE) before any path join.
      if (req.method === 'POST' && url.pathname === '/similarity/upload') {
        if (!requireAuth(req, res)) return;
        const body = await readJsonBody(req, MAX_SIMILARITY_UPLOAD_BYTES);
        // Logged both ways so "the reviewer is empty" can be told apart from
        // "the phone never sent" in the journal (2026-12-12).
        try {
          const result = similarityStore().ingest(body);
          console.log(`similarity upload ${body?.month}: ${body?.photos?.length} photos, ${body?.pairs?.length} pairs`);
          return send(res, 200, result);
        } catch (e) {
          console.log(`similarity upload rejected: ${e.message}`);
          return send(res, 400, { error: e.message });
        }
      }
      if (req.method === 'GET' && url.pathname === '/similarity') {
        if (!requireAuthQueryOrHeader(req, res, url)) return;
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        return res.end(readFileSync(SIMILARITY_HTML_PATH));
      }
      if (req.method === 'GET' && url.pathname === '/similarity/months') {
        if (!requireAuthQueryOrHeader(req, res, url)) return;
        return send(res, 200, { months: similarityStore().months() });
      }
      const simMatch = /^\/similarity\/([^/]+)\/(data|labels|thumb)(?:\/([^/]+))?$/.exec(url.pathname);
      if (simMatch) {
        const [, month, sub, key] = simMatch;
        if (!MONTH_RE.test(month)) return send(res, 404, { error: 'no such month' });
        const store = similarityStore();
        if (req.method === 'GET' && sub === 'data' && !key) {
          if (!requireAuthQueryOrHeader(req, res, url)) return;
          const data = store.data(month);
          if (!data) return send(res, 404, { error: 'no such month' });
          return send(res, 200, data);
        }
        if (req.method === 'GET' && sub === 'thumb' && key) {
          if (!requireAuthQueryOrHeader(req, res, url)) return;
          if (!KEY_RE.test(key) || !store.hasThumb(month, key)) return send(res, 404, { error: 'no thumbnail' });
          res.writeHead(200, { 'Content-Type': 'image/jpeg', 'Cache-Control': 'private, max-age=86400' });
          return sendBuffer(req, res, readFileSync(store.thumbPath(month, key)));
        }
        if (req.method === 'POST' && sub === 'labels' && !key) {
          if (!requireAuth(req, res)) return;
          const body = await readJsonBody(req);
          try {
            return send(res, 200, store.saveLabels(month, body.labels));
          } catch (e) {
            return send(res, 400, { error: e.message });
          }
        }
      }

      const thumbMatch = /^\/thumb\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'GET' && thumbMatch) {
        if (!requireAuthQueryOrHeader(req, res, url)) return;
        const id = thumbMatch[1];
        // job ids are lowercase-hex (see jobKey() in lib/queue.mjs) -- reject
        // anything else before it ever reaches a filesystem path, rather
        // than trusting an arbitrary URL segment as a filename.
        if (!/^[0-9a-f]+$/.test(id) || !existsSync(thumbPath(id))) {
          return send(res, 404, { error: 'no thumbnail for that id' });
        }
        res.writeHead(200, { 'Content-Type': 'image/jpeg' });
        return sendBuffer(req, res, readFileSync(thumbPath(id)));
      }

      if (req.method === 'GET' && url.pathname === '/issues') {
        if (!requireAuthQueryOrHeader(req, res, url)) return;
        // Every thumbnail <img> on the page must carry ?token= too (a
        // browser <img> can't send an Authorization header), so we reuse
        // whatever token got this request past auth. This page is expected
        // to always be opened via ?token=, not a bearer header, so this is
        // never empty in the real (browser) path.
        const token = url.searchParams.get('token') || '';
        const jobs = queue
          .loadAll()
          .filter((j) => j.status === 'needs_review' || j.status === 'error')
          .sort((a, b) => (a.updatedAt < b.updatedAt ? 1 : -1));
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        return res.end(renderIssuesPage(jobs, token));
      }

      // ----- Remote album triage routes -------------------------------------
      // albumId / mediaKey are validated against ID_RE before any path join.
      const albumMatch = /^\/album\/([^/]+)(?:\/(items|thumb|display|video|decision|trim|download-status)(?:\/([^/]+))?)?$/.exec(url.pathname);
      if (albumMatch) {
        const [, albumId, sub, mediaKey] = albumMatch;
        if (!ID_RE.test(albumId)) return send(res, 404, { error: 'no such album' });
        if (req.method === 'GET' && sub === 'thumb' && mediaKey) {
          if (!requireAuthQueryOrHeader(req, res, url)) return;
          if (!ID_RE.test(mediaKey)) return send(res, 404, { error: 'no thumbnail for that mediaKey' });
          const store = albumStore(albumId);
          if (!store.hasThumb(mediaKey)) return send(res, 404, { error: 'no thumbnail for that mediaKey' });
          res.writeHead(200, { 'Content-Type': 'image/jpeg' });
          return sendBuffer(req, res, readFileSync(store.thumbPath(mediaKey)));
        }
        if (req.method === 'GET' && sub === 'display' && mediaKey) {
          if (!requireAuthQueryOrHeader(req, res, url)) return;
          if (!ID_RE.test(mediaKey)) return send(res, 404, { error: 'no display image for that mediaKey' });
          const store = albumStore(albumId);
          if (!store.hasDisplay(mediaKey)) return send(res, 404, { error: 'no display image for that mediaKey' });
          res.writeHead(200, { 'Content-Type': 'image/jpeg' });
          return sendBuffer(req, res, readFileSync(store.displayPath(mediaKey)));
        }
        if (req.method === 'GET' && sub === 'video' && mediaKey) {
          if (!requireAuthQueryOrHeader(req, res, url)) return;
          if (!ID_RE.test(mediaKey)) return send(res, 404, { error: 'no video for that mediaKey' });
          const store = albumStore(albumId);
          if (!store.hasVideo(mediaKey)) return send(res, 404, { error: 'no video for that mediaKey' });
          return serveRange(req, res, store.videoPath(mediaKey), 'video/mp4');
        }
        if (req.method === 'POST' && sub === 'items' && !mediaKey) {
          if (!requireAuth(req, res)) return;
          const body = await readJsonBody(req);
          if (!Array.isArray(body.items)) return send(res, 400, { error: 'items must be an array' });
          let result;
          try {
            result = albumStore(albumId).ingestItems(body.items);
          } catch (e) {
            return send(res, 400, { error: e.message });
          }
          eventLog.projectAlbum(albumId); // events that were waiting for these items
          return send(res, 200, result);
        }
        if (req.method === 'POST' && sub === 'decision' && !mediaKey) {
          if (!requireAuth(req, res)) return;
          const body = await readLegacyBody(req, 'albumDecision', albumId);
          eventLog.appendLegacy('albumDecision', albumId, body?.mediaKey, body);
          if (typeof body.mediaKey !== 'string' || !ID_RE.test(body.mediaKey)) {
            return send(res, 400, { error: 'mediaKey must match [A-Za-z0-9_-]+' });
          }
          try {
            const store = albumStore(albumId);
            store.setDecision(body.mediaKey, body.decision);
            eventLog.project(albumId, body.mediaKey, 'albumDecision');
            return send(res, 200, { ok: true, counts: store.counts() });
          } catch (e) {
            return send(res, 400, { error: e.message });
          }
        }
        if (req.method === 'POST' && sub === 'trim' && mediaKey) {
          if (!requireAuth(req, res)) return;
          const body = await readLegacyBody(req, 'albumTrim', albumId, mediaKey);
          eventLog.appendLegacy('albumTrim', albumId, mediaKey, body);
          if (!ID_RE.test(mediaKey)) return send(res, 400, { error: 'mediaKey must match [A-Za-z0-9_-]+' });
          const store = albumStore(albumId);
          // Probe the cached mp4 (if any) so an end past the real duration is
          // refused; a probe failure is a 500 on purpose, not a skipped check.
          const durationSec = store.hasVideo(mediaKey) ? await probeDurationSec(store.videoPath(mediaKey)) : undefined;
          try {
            const trim = store.setTrim(mediaKey, body.startSec, body.endSec, durationSec);
            eventLog.project(albumId, mediaKey, 'albumTrim');
            return send(res, 200, { ok: true, trim });
          } catch (e) {
            return send(res, 400, { error: e.message });
          }
        }
        if (req.method === 'GET' && sub === 'download-status' && !mediaKey) {
          if (!requireAuth(req, res)) return;
          const c = albumStore(albumId).counts();
          return send(res, 200, { kept: c.keep, downloaded: c.downloaded, pending: Math.max(0, c.keep - c.downloaded), counts: c });
        }
        if (req.method === 'GET' && !sub) {
          if (!requireAuth(req, res)) return;
          const store = albumStore(albumId);
          return send(res, 200, { counts: store.counts(), items: store.listItems() });
        }
      }

      // ----- Reconcile ("Clean up Google") routes -------------------------
      // A month's pipeline: POST /reconcile (phone uploads manifest, spawn the
      // read-only scan) -> GET /reconcile/:month (browse candidates) -> POST
      // /reconcile/:month/confirm (user picks ids, spawn the trash pass) ->
      // GET /reconcile/:month/results (poll for done). Thumbnails are served
      // to the browser via the query/header auth route so an <img> can load
      // them.

      // Ordered first: the thumb route is 4 path segments and must not be
      // swallowed by the 2-segment GET /reconcile/:month match below (they
      // don't overlap regex-wise, but keep the more specific one first).
      const reconcileThumbMatch = /^\/reconcile\/thumb\/([^/]+)\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'GET' && reconcileThumbMatch) {
        if (!requireAuthQueryOrHeader(req, res, url)) return;
        const [, month, id] = reconcileThumbMatch;
        // Validate BOTH segments before touching the filesystem — a photoId is
        // base64url (letters/digits/_/-), never arbitrary path text, so a
        // traversal attempt (../, %2F, etc.) dies here as a 404, not at a
        // filesystem join. Mirrors the existing /thumb/:id hex gate.
        if (!/^\d{4}-\d{2}$/.test(month) || !/^[A-Za-z0-9_-]+$/.test(id)) {
          return send(res, 404, { error: 'no thumbnail for that id' });
        }
        const p = reconcile.thumbPath(month, id);
        if (!existsSync(p)) return send(res, 404, { error: 'no thumbnail for that id' });
        res.writeHead(200, { 'Content-Type': 'image/jpeg' });
        return sendBuffer(req, res, readFileSync(p));
      }

      if (req.method === 'POST' && url.pathname === '/reconcile') {
        if (!requireAuth(req, res)) return;
        const body = await readJsonBody(req);
        const { month, assets } = body;
        if (typeof month !== 'string' || !/^\d{4}-\d{2}$/.test(month)) {
          return send(res, 400, { error: 'month must be a "YYYY-MM" string' });
        }
        if (!Array.isArray(assets)) {
          return send(res, 400, { error: 'assets must be an array' });
        }
        // Refuse rather than race: spawning a second scan while one is still
        // appending to this month's candidates.jsonl would corrupt it, and
        // resetForRescan below would wipe candidates the live scan hasn't
        // finished writing yet.
        // A scan takes under a minute, but the app
        // POSTs its manifest every time the review screen opens -- so an
        // unchanged manifest joins the running scan or reuses the finished
        // result instead of throwing it away.
        const saved = reconcile.loadManifest(month);
        const sameManifest = saved !== null && manifestKey(saved) === manifestKey(assets);
        if (isReconcileScanRunning(month)) {
          if (sameManifest) return send(res, 200, { month, status: 'scanning', assetCount: assets.length, reused: true });
          return send(res, 409, { error: 'a scan is already running for this month', status: 'scanning' });
        }
        if (sameManifest && reconcile.loadStatus(month) === 'ready' && reconcile.hasCurrentScan(month)) {
          return send(res, 200, { month, status: 'ready', assetCount: assets.length, reused: true });
        }
        // A re-run must start clean -- see resetForRescan's doc comment for
        // why leaving the old candidates.jsonl/thumbs/error in place would
        // silently accumulate stale "only in Google" rows across reruns.
        reconcile.resetForRescan(month);
        reconcile.saveManifest(month, assets);
        reconcile.saveStatus(month, 'scanning');
        spawnReconcile('scan', month);
        return send(res, 200, { month, status: 'scanning', assetCount: assets.length });
      }

      const reconcileMonthMatch = /^\/reconcile\/([^/]+)$/.exec(url.pathname);
      if (req.method === 'GET' && reconcileMonthMatch) {
        if (!requireAuth(req, res)) return;
        const month = reconcileMonthMatch[1];
        if (!/^\d{4}-\d{2}$/.test(month)) return send(res, 400, { error: 'month must be a "YYYY-MM" string' });
        const candidates = reconcile.listCandidates(month);
        const sections = { iphone: [], other: [] };
        for (const c of candidates) {
          const view = {
            id: c.photoId,
            // Listing-scan candidates carry no filename; the app decodes a
            // non-optional String, so a null would fail the whole response.
            filename: c.filename ?? `Google Photo ${new Date(c.captureDateMs).toISOString().slice(0, 16).replace('T', ' ')} UTC`,
            cameraModel: c.cameraModel,
            captureDateMs: c.captureDateMs,
            pixelWidth: c.pixelWidth,
            pixelHeight: c.pixelHeight,
            thumbUrl: `/reconcile/thumb/${month}/${c.photoId}`,
            status: c.status,
          };
          sections[sectionForCameraModel(c.cameraModel)].push(view);
        }
        // Unified view: every photo of the month, tagged with where it lives.
        // source 'both' = on phone AND in Google (phoneIndex = position in the
        // posted manifest, which is PhotoKit bucket order); 'google' = only in
        // Google; 'phone' = on the phone with no Google match (no thumbUrl,
        // the app renders it from PhotoKit). Sorted by capture time.
        const manifest = reconcile.loadManifest(month) ?? [];
        const matched = reconcile.loadMatched(month);
        const claimed = new Set(matched.map((m) => m.phoneIndex));
        const thumb = (id) => `/reconcile/thumb/${month}/${id}`;
        const items = [
          ...matched.map((m) => ({
            id: m.photoId, source: 'both', phoneIndex: m.phoneIndex, filename: m.filename,
            captureDateMs: m.captureDateMs, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, thumbUrl: thumb(m.photoId),
          })),
          ...candidates.map((c) => ({
            id: c.photoId, source: 'google', phoneIndex: null,
            filename: c.filename ?? `Google Photo ${new Date(c.captureDateMs).toISOString().slice(0, 16).replace('T', ' ')} UTC`,
            captureDateMs: c.captureDateMs, pixelWidth: c.pixelWidth, pixelHeight: c.pixelHeight, thumbUrl: thumb(c.photoId),
          })),
          ...manifest.flatMap((a, i) => (claimed.has(i) ? [] : [{
            id: `phone-${i}`, source: 'phone', phoneIndex: i, filename: a.filename,
            captureDateMs: Date.parse(a.creationDate), pixelWidth: a.pixelWidth, pixelHeight: a.pixelHeight, thumbUrl: null,
          }])),
        ].sort((a, b) => a.captureDateMs - b.captureDateMs);
        return send(res, 200, {
          month,
          status: reconcile.loadStatus(month) ?? 'scanning',
          // Non-null only after a worker crash (see attachReconcileExitHandler);
          // the app shows this instead of polling "scanning" forever.
          error: reconcile.loadError(month),
          items,
          counts: { both: matched.length, google: candidates.length, phone: items.length - matched.length - candidates.length },
          totalCandidates: candidates.length,
          sections: {
            iphone: { count: sections.iphone.length, candidates: sections.iphone },
            other: { count: sections.other.length, candidates: sections.other },
          },
        });
      }

      const reconcileConfirmMatch = /^\/reconcile\/([^/]+)\/confirm$/.exec(url.pathname);
      if (req.method === 'POST' && reconcileConfirmMatch) {
        if (!requireAuth(req, res)) return;
        const month = reconcileConfirmMatch[1];
        if (!/^\d{4}-\d{2}$/.test(month)) return send(res, 400, { error: 'month must be a "YYYY-MM" string' });
        const body = await readJsonBody(req);
        const { ids: rawIds, phoneDeleted = [] } = body;
        const ids = Array.isArray(rawIds) ? [...new Set(rawIds)] : rawIds; // [G1,G1] must not double-count
        if (!Array.isArray(ids) || ids.length === 0) {
          return send(res, 400, { error: 'ids must be a non-empty array' });
        }
        if (!Array.isArray(phoneDeleted) || !phoneDeleted.every(Number.isInteger)) {
          return send(res, 400, { error: 'phoneDeleted must be an array of manifest indexes' });
        }
        const known = new Set(reconcile.listCandidates(month).map((c) => c.photoId));
        const matchedById = new Map(reconcile.loadMatched(month).map((m) => [m.photoId, m]));
        if (!ids.every((id) => known.has(id) || matchedById.has(id))) {
          return send(res, 404, { error: 'one or more ids do not match an existing photo' });
        }
        // A photo that is still on the phone may only be trashed from Google
        // after the app reports it deleted from the phone (the trash gate
        // refuses anything whose filename is on the manifest) -- with ONE
        // exception, a DUPLICATE. matched.json can hold several Google copies
        // of one phone photo (same phoneIndex). Trashing one copy while another
        // Google copy is kept leaves the phone photo backed up, so it needs no
        // phone deletion. LOAD-BEARING: that holds only if a kept sibling
        // really survives, so the sibling must be outside this request's ids
        // and not itself already trashed/queued/needs_review (a copy with that
        // status is gone or in doubt, so it is not a safe survivor); otherwise confirming
        // every copy (or a copy whose sibling is gone) would erase the last
        // Google copy of a photo that is still only on the phone. The worker
        // re-checks the sibling live (see runReconcileTrash) because it can
        // vanish between this check and the trash.
        const phoneGone = new Set(phoneDeleted);
        const idSet = new Set(ids);
        const candById = new Map(reconcile.listCandidates(month).map((c) => [c.photoId, c]));
        const matchedAll = [...matchedById.values()];
        const duplicateOf = new Map(); // dup photoId -> kept sibling photoId
        const stillOnPhone = [];
        for (const id of ids) {
          const m = matchedById.get(id);
          if (!m || phoneGone.has(m.phoneIndex)) continue;
          const sibling = matchedAll.find((o) =>
            o.photoId !== id && o.phoneIndex === m.phoneIndex && !idSet.has(o.photoId) &&
            !['trashed', 'queued', 'needs_review'].includes(candById.get(o.photoId)?.status));
          if (sibling) duplicateOf.set(id, sibling.photoId);
          else stillOnPhone.push(id);
        }
        if (stillOnPhone.length > 0) {
          return send(res, 409, { error: 'these photos are still on the phone; delete them there first', ids: stillOnPhone });
        }
        // All validation is done; everything below mutates.
        if (phoneGone.size > 0) {
          const manifest = reconcile.loadManifest(month) ?? [];
          // A re-sent confirm carries indexes into the manifest as it was BEFORE
          // the first one; applying them again would drop a different photo.
          const removal = JSON.stringify([[...ids].sort(), [...phoneGone].sort((a, b) => a - b)]);
          if (reconcile.loadRemoval(month) !== removal) {
            reconcile.saveManifest(month, manifest.filter((_, i) => !phoneGone.has(i)));
            reconcile.saveRemoval(month, removal);
          }
        }
        for (const id of ids) {
          const m = matchedById.get(id);
          if (!m) continue;
          if (duplicateOf.has(id)) {
            // Carries the matched filename (the worker re-verifies it) and
            // duplicateOf (the worker checks that sibling is still live).
            // Appended even over an older line for this id: the last line wins.
            reconcile.appendCandidate(month, {
              photoId: m.photoId, filename: m.filename, cameraModel: null, captureDateMs: m.captureDateMs,
              pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, status: 'candidate',
              duplicateOf: duplicateOf.get(id),
            });
          } else if (!known.has(id)) {
            reconcile.appendCandidate(month, {
              photoId: m.photoId, filename: null, cameraModel: null, captureDateMs: m.captureDateMs,
              pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, status: 'candidate',
            });
          }
        }
        reconcile.confirm(month, ids);
        reconcile.saveStatus(month, 'confirming');
        spawnReconcile('trash', month);
        return send(res, 200, { queued: ids.length });
      }

      const reconcileResultsMatch = /^\/reconcile\/([^/]+)\/results$/.exec(url.pathname);
      if (req.method === 'GET' && reconcileResultsMatch) {
        if (!requireAuth(req, res)) return;
        const month = reconcileResultsMatch[1];
        if (!/^\d{4}-\d{2}$/.test(month)) return send(res, 400, { error: 'month must be a "YYYY-MM" string' });
        const candidates = reconcile.listCandidates(month);
        return send(res, 200, {
          month,
          done: reconcile.loadStatus(month) === 'done',
          results: candidates.map((c) => ({ id: c.photoId, status: c.status })),
        });
      }

      send(res, 404, { error: 'not found' });
    } catch (err) {
      send(res, err?.status ?? 500, { error: String(err && err.message ? err.message : err) });
    }
  });
  server.requestTimeout = uploadTimeoutMs;
  return server;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  // The real, side-effecting wiring -- only ever constructed here, when
  // this file is run as the actual server process. createApp() itself
  // defaults to a no-op autoDrain (see NOOP_AUTO_DRAIN above) so importing
  // createApp() for tests never starts a real timer or touches the network.
  const autoDrain = createAutoDrain({
    queue,
    spawnWorker: createWorkerSpawn({ cwd: dirname(fileURLToPath(import.meta.url)) }),
    probeCdp: createCdpProbe(),
    enabled: isAutoDrainEnabled(),
  });
  const server = createApp({ autoDrain });
  server.listen(PORT, HOST, () => {
    console.log(`picnic-mirror queue server listening on ${HOST}:${PORT}`);
  });
}
