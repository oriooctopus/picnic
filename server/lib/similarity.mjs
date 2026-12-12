import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

export const MONTH_RE = /^\d{4}-\d{2}$/;
export const KEY_RE = /^[0-9a-f]{64}$/;
const LABEL_KEY_RE = /^[0-9a-f]{64}\|[0-9a-f]{64}$/;

const writeAtomic = (path, content) => {
  writeFileSync(`${path}.tmp`, content);
  renameSync(`${path}.tmp`, path);
};

/**
 * On-disk store for the Compare-similarity reviewer:
 * <dir>/<month>/{data.json, labels.json, thumbs/<key>.jpg}. Callers validate
 * month/key with MONTH_RE/KEY_RE before any path is built.
 */
export class SimilarityStore {
  constructor(dir) {
    this.dir = dir;
  }

  monthDir(month) {
    return join(this.dir, month);
  }

  thumbPath(month, key) {
    return join(this.monthDir(month), 'thumbs', `${key}.jpg`);
  }

  hasThumb(month, key) {
    return existsSync(this.thumbPath(month, key));
  }

  /** Body: {month, photos:[{key,date,thumb(base64)}], pairs:[{a,b,gapSeconds,distance}]}. */
  ingest(body) {
    const { month, photos, pairs } = body;
    if (typeof month !== 'string' || !MONTH_RE.test(month)) throw new Error('month must be YYYY-MM');
    if (!Array.isArray(photos) || !Array.isArray(pairs)) throw new Error('photos and pairs must be arrays');
    for (const p of photos) {
      if (typeof p?.key !== 'string' || !KEY_RE.test(p.key)) throw new Error('photo key must be 64 hex chars');
      if (typeof p.date !== 'string' || typeof p.thumb !== 'string') throw new Error('photo needs date and thumb');
    }
    const thumbsDir = join(this.monthDir(month), 'thumbs');
    mkdirSync(thumbsDir, { recursive: true });
    for (const p of photos) writeFileSync(this.thumbPath(month, p.key), Buffer.from(p.thumb, 'base64'));
    writeAtomic(
      join(this.monthDir(month), 'data.json'),
      JSON.stringify({ receivedAt: new Date().toISOString(), photos: photos.map(({ key, date }) => ({ key, date })), pairs }),
    );
    return { month, photos: photos.length, pairs: pairs.length };
  }

  months() {
    if (!existsSync(this.dir)) return [];
    return readdirSync(this.dir)
      .filter((m) => MONTH_RE.test(m) && existsSync(join(this.monthDir(m), 'data.json')))
      .sort();
  }

  labels(month) {
    const path = join(this.monthDir(month), 'labels.json');
    return existsSync(path) ? JSON.parse(readFileSync(path, 'utf8')) : {};
  }

  /** data.json merged with labels.json, or null if the month was never uploaded. */
  data(month) {
    const path = join(this.monthDir(month), 'data.json');
    if (!existsSync(path)) return null;
    return { month, ...JSON.parse(readFileSync(path, 'utf8')), labels: this.labels(month) };
  }

  /**
   * Merges the posted labels into the stored map (per key, latest wins).
   * The page posts only the keys changed since its last successful save, so
   * two devices labelling the same month don't erase each other's work, which
   * a whole-map replace did. Labels are never removed, only flipped.
   */
  saveLabels(month, labels) {
    if (!existsSync(join(this.monthDir(month), 'data.json'))) throw new Error('no such month');
    if (!labels || typeof labels !== 'object' || Array.isArray(labels)) throw new Error('labels must be an object');
    for (const [k, v] of Object.entries(labels)) {
      if (!LABEL_KEY_RE.test(k) || (v !== 'same' && v !== 'different')) throw new Error(`bad label ${k}`);
    }
    const merged = { ...this.labels(month), ...labels };
    writeAtomic(join(this.monthDir(month), 'labels.json'), JSON.stringify(merged));
    return { saved: Object.keys(merged).length };
  }
}
