// Slows media sent to a phone while the Superapp is in use on it, so a weak
// link is not saturated. location-server touches <dir>/<client IPv4> on every
// Superapp request; a fresh mtime means "in use". All responses to one IP share
// the trickle. Nothing here ever stops sending: the app's 60s idle timeout must
// not fire.
import { createReadStream, statSync } from 'node:fs';
import { once } from 'node:events';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { finished, Readable } from 'node:stream';
import { setTimeout as sleep } from 'node:timers/promises';

const BYTES_PER_SEC = 32 * 1024;
const IN_USE_MS = 10_000;
const PACED_CHUNK = 4 * 1024;
const FULL_CHUNK = 64 * 1024;

/** IP -> when its next paced piece may go out. */
const nextSlot = new Map();

function inUse(ip) {
  const dir = process.env.SUPERAPP_ACTIVE_DIR || join(homedir(), '.local/state/superapp-active');
  const stat = statSync(join(dir, ip), { throwIfNoEntry: false });
  return !!stat && Date.now() - stat.mtimeMs < IN_USE_MS;
}

async function stream(res, ip, source, signal) {
  for await (const chunk of source) {
    for (let at = 0; at < chunk.length;) {
      const paced = inUse(ip);
      const piece = chunk.subarray(at, at + (paced ? PACED_CHUNK : FULL_CHUNK));
      at += piece.length;
      if (paced) {
        const slot = Math.max(Date.now(), nextSlot.get(ip) ?? 0);
        nextSlot.set(ip, slot + (piece.length / BYTES_PER_SEC) * 1000);
        await sleep(slot - Date.now(), null, { signal });
      }
      signal.throwIfAborted();
      if (!res.write(piece)) await once(res, 'drain', { signal });
    }
  }
  res.end();
}

/** Writes `source` (chunks of Buffer) as the body; the caller has done writeHead. */
function sendPaced(req, res, source) {
  const ip = req.socket.remoteAddress.replace(/^::ffff:/, '');
  const gone = new AbortController();
  finished(res, () => gone.abort());
  // Never rejects: headers are out, so a failure can only cut the connection.
  stream(res, ip, source, gone.signal).catch((err) => {
    if (gone.signal.aborted) return;
    console.error(`paced send of ${req.url.split('?')[0]} to ${ip} failed: ${err.stack}`);
    res.destroy();
  });
}

export const sendBuffer = (req, res, buffer) => sendPaced(req, res, Readable.from([buffer]));

export const sendFile = (req, res, path, range) => sendPaced(req, res, createReadStream(path, range));
