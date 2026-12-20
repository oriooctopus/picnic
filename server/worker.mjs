#!/usr/bin/env node
/**
 * Drains queued Picnic mirror jobs against Google Photos web.
 *
 * STRATEGY (rewritten 2026-09-01 — see git history for the prior filename-
 * search design, which was disproven live: Google Photos search does not
 * match filenames, it returns semantically "relevant" photos spanning
 * years). Date search DOES work, so:
 *
 *   1. Group queued jobs by the UTC calendar date of their creationDate.
 *      One search per date group, not per job (221 jobs -> ~30 searches).
 *   2. Search "<Month> <D>, <YYYY>" via the in-app search box.
 *   3. Collect real photo/video tiles (filter Google's own decoy chips by
 *      aria-label), dedupe (the grid renders one photo at multiple sizes).
 *   4. CHANGE 1 (2026-09-01): before opening anything, try to predict
 *      exactly which tile matches each queued job from the tiles' own
 *      aria-labels, which carry capture time to the SECOND (more precise
 *      than the info panel's minutes-only reading) — see lib/matcher.mjs's
 *      planAriaMatches() for the self-calibration + collision-safety logic.
 *      When it returns a plan, ONLY those tiles get opened (~221 opens
 *      instead of ~700 across ~30 dates). When it returns null (offset
 *      didn't calibrate, or any job's predicted tile is ambiguous), fall
 *      straight through to step 5 unchanged — the exhaustive walk.
 *   5. Exhaustive fallback (REWRITTEN 2026-09-01 -- see processDateGroup /
 *      walkPhotoView): the original design opened a tile, read the panel,
 *      returned to the results GRID, then found the next tile there -- that
 *      grid-return step failed live for five distinct reasons across many
 *      rounds (stale positional locators, a dead 0x0 duplicate grid, a
 *      shared scroll budget, virtualized re-collection, an Escape loop that
 *      navigated out of the results entirely), topping out at 2 of 27 tiles
 *      on the last measured run. It never returns to the grid mid-date now:
 *      open the date's FIRST tile once, open the info panel once, then step
 *      through the day entirely INSIDE the photo view with ArrowRight
 *      ("View next photo"'s keyboard equivalent), reading + parsing the
 *      panel at each stop. An early version of this worker did exactly this
 *      and walked 27 photos on one date in a single live run.
 *   6. A photo confirms a job when its filename matches exactly (2026-09-22:
 *      no longer gated on dimensions agreeing too — an edited photo reports
 *      a different size on the phone than Google holds, and the info panel
 *      sometimes never renders dimensions at all; date-window + filename is
 *      unique enough on its own, see lib/matcher.mjs's findMatchingJob for
 *      the full history) — lib/matcher.mjs's findMatchingJob. This is the
 *      ONLY thing that ever authorises a trash — the aria pre-filter in step
 *      4 only decides what's worth opening, never confirms a match by
 *      itself.
 *   7. Because the job's creationDate is UTC and Google Photos displays
 *      local capture time, and the offset isn't known ahead of time, a
 *      date group's still-unmatched jobs get a second search on day-1 and
 *      a third on day+1 before falling back to needs_review. A wrong-day
 *      guess only costs a wasted search — every hit is still confirmed by
 *      exact filename, never assumed from the date match alone.
 *
 * On a match: click "Move to trash" (never permanent-delete) and mark the
 * job 'trashed'. Ambiguous (0 or >1 agreeing) after all date attempts ->
 * needs_review, never guess.
 *
 * CHANGE 2 (2026-09-01): Oliver has explicitly decided this worker does not
 * need bot-detection avoidance (he already bulk-deletes via a scripted
 * browser extension), so the human-mimicry pacing that used to run by
 * default (inter-click jitter, pre-submit dwell, per-character typing,
 * randomized inter-job pacing) is now OFF by default — see stealthDelay()
 * below. Pass --slow to restore it. The STOP-on-friction behaviour
 * (assertNoFriction, FRICTION_PATTERNS) is UNCHANGED either way — dropping
 * pacing is not the same as ignoring a captcha/rate-limit if one shows up.
 *
 * Connects to the persistent Windows Chrome (profile signed into
 * oliverullman@gmail.com) via the CDP relay on the WSL2 default-route
 * gateway, port 9251. Per ~/.claude/rules/playwright.md: any CDP/selector
 * failure is surfaced loudly and the run stops (no silent retry loops).
 *
 * Run: node worker.mjs --dry-run [--cap 50]         (safe: never trashes anything)
 *      node worker.mjs --cap 50                     (live: trashes matched photos)
 *      node worker.mjs --cap 50 --slow              (live, with human-scale pacing restored)
 *      node worker.mjs --cap 50 --walk=grid         (live, exhaustive fallback via the grid walk instead of in-photo)
 *
 * --walk (2026-09-01): the exhaustive fallback (step 5 above) has TWO
 * selectable traversal strategies, kept side by side so they can be A/B'd
 * live rather than assumed -- see walkPhotoView's and walkGrid's own headers
 * for the full history of why neither has been trusted alone. `photo`
 * (default) steps through the open photo view with ArrowRight; `grid` opens
 * each tile directly from the results grid and returns to it between tiles.
 * Both share the exact same matching/deletion path (confirmAndTrash) and
 * only ever differ in HOW a tile gets opened and read.
 */
import { execSync, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { readFileSync, mkdirSync, rmSync, existsSync, copyFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { JobQueue, isReplaceJob } from './lib/queue.mjs';
import { SEARCH_OUTAGE_EXIT_CODE } from './lib/autodrain.mjs'; // exit code autodrain reads as "search throttled, back off 60 min"
import { processReplaceJob, replaceUploadName, buildStageArgs, offsetFits, parseClock, durationMatches, classifyReplaceCandidate } from './lib/replace.mjs';
import { probeDurationSec } from './lib/video-trim.mjs';
import {
  parsePanelText,
  findMatchingJob,
  utcDateOf,
  shiftDateDays,
  formatSearchDate,
  groupJobsByDate,
  isRealPhotoTile,
  dedupeTilesByIdentity,
  tileIdentity,
  planAriaMatches,
  parseTileAriaLabel,
  filenamesAgree,
  parseCameraModel,
} from './lib/matcher.mjs';
import { closePageOnSignal } from './lib/page-cleanup.mjs';
import { ReconcileStore, diffGoogleVsManifest, matchListingToManifest, dimensionsAgree } from './lib/reconcile.mjs';
import { parseListingBody, filterItemsToMonth, mergeItems } from './lib/listing.mjs';

const QUEUE_PATH = process.env.PICNIC_QUEUE_PATH || join(homedir(), '.local/share/picnic/queue.jsonl');
// The reconcile store (the "Clean up Google" feature) lives in its own tree,
// separate from the mirror-job queue above. Overridable the same way so tests
// and local runs never touch the real ~/.local/share/picnic/reconcile.
const RECONCILE_DIR = process.env.PICNIC_RECONCILE_DIR || join(homedir(), '.local', 'share', 'picnic', 'reconcile');
const DEFAULT_CAP = 50;
const SEARCH_BOX_SELECTOR = 'input[aria-label*="Search" i], input[placeholder*="Search" i]';
// Search-result tiles share this href prefix with non-photo chips (e.g.
// "Favorites") — filtered down to real tiles via isRealPhotoTile().
const RESULT_LINK_SELECTOR = 'a[href^="./search/"]';
// UNVERIFIED LIVE (2026-09-22): the main timeline's own tiles were only ever
// probed for their aria-labels and scroll behaviour, never for their actual
// href shape -- Google Photos' per-item permalink is widely documented as
// "./photo/<id>" (distinct from a search result's "./search/..."), and this
// is the best guess absent a live check. If a real timeline run finds zero
// tiles despite the page clearly showing photos, THIS is the first thing to
// re-probe (aria-label filtering via isRealPhotoTile() is reused unchanged
// and is known-good from the search-results path).
const TIMELINE_TILE_SELECTOR = 'a[href^="./photo/"]';
// Exact aria-label, not a substring match: `[aria-label*="Info"]` also
// hits "Close info" and others (4 elements observed live) and .first()
// on that times out. "Open info" is exact.
const OPEN_INFO_SELECTOR = '[aria-label="Open info" i]';
// The open panel has no stable container selector of its own — verified live
// on 2026-09-01: '[aria-label="Info"]' / '[role="complementary"]' never match.
// The reliable signal that the panel is open is the toolbar button flipping
// from "Open info" to "Close info". Panel TEXT is read by locating the
// container that holds the dimensions string (see readPanelText).
const INFO_PANEL_OPEN_SELECTOR = 'button[aria-label="Close info"]';
// NOT scoped to <button>: these toolbar controls are not necessarily real
// button elements, and a 'button[...]' selector silently matched nothing —
// which sent moveToTrash down its keyboard fallback and deleted nothing at
// all, twice. Match on the aria-label alone. Verified live 2026-09-01.
// Presence of this control is the authoritative "there is another photo in
// this date" signal. A panel-change timeout is NOT: ArrowRight intermittently
// fails to register, and treating that as end-of-day silently abandoned most
// of a date's photos.
const NEXT_PHOTO_SELECTOR = '[aria-label="View next photo" i]';
// Attaching over CDP attaches to EVERY target in Oliver's shared Chrome (tabs,
// iframes, workers from other sessions), so it takes 8-19s live 2026-09-29 and
// Playwright's 30s default failed scans outright. A truly frozen tab still
// hangs forever -- this only stops a slow-but-healthy attach from failing.
const CDP_CONNECT_TIMEOUT_MS = 120000;
const TRASH_SELECTOR = '[aria-label="Move to trash" i]';
// Only meaningful under --slow (see stealthDelay below) -- the pacing
// between date-group attempts and between jobs, restored for anyone who
// wants the old bot-avoidance behaviour back.
const PACE_MS_MIN = 4000;
const PACE_MS_MAX = 9000;
// Bound the walk through a single day's search results so a huge day can't
// loop forever. Unmatched jobs for that date attempt just fall through to
// the next date attempt (or needs_review) once the cap is hit.
let VERBOSE = false;
const ARROW_RETRIES = 3;
export const EMPTY_SEARCH_RETRIES = 2;
export const MAX_STEPS_PER_DATE = 80;
// Bound the "scroll for more tiles" loop separately from the tile-open bound
// above -- a date with a huge grid must not scroll forever trying to find
// tiles that were never going to load.
export const MAX_SCROLL_ATTEMPTS_PER_DATE = 6;
// Reconcile scan (passive listing capture): see runReconcileScan.
const LISTING_URL_PATTERN = /photos\.google\.com\/.*batchexecute/;
const RECONCILE_FRUITLESS_SCROLLS = 2;
const RECONCILE_MAX_SCROLLS = 60;
const THUMB_TIMEOUT_MS = 8000;
const THUMB_CONCURRENCY = 6;
// Bound how many times openFirstTile() re-collects and retries opening the
// EXHAUSTIVE fallback's starting tile after a StaleTileError (the held
// reference -- captured before the aria pre-scroll even runs, see
// processDateGroup's `dateFirstTile` -- turned out to already be gone, e.g.
// trashed by the aria phase, or the grid re-rendered under us). Distinct
// from MAX_STEPS_PER_DATE, which bounds the whole date's traversal once
// we're actually in the photo view. Small on purpose: a starting tile that
// still won't open after a few re-collect+retry rounds is not going to
// succeed on one more -- better to report the date EXHAUSTED with nothing
// walked than loop forever on a broken reference.
export const MAX_TILE_OPEN_RETRIES = 3;

// --- --walk=timeline constants (2026-09-22, REWRITTEN) ---------------------
//
// Date search was measured live to be badly incomplete: "March 19, 2026"
// returned 1 tile when the timeline has several that day; "March 17, 2026"
// returned NO results for a day that demonstrably has photos. The main
// timeline (no search) DOES show them.
//
// REWRITE HISTORY: the first version of this walk scrolled the main
// timeline's GRID (like a big date-search result) and opened individual
// candidate tiles by predicted capture time. Live dry-run against 106
// pending jobs (2026-09-22) disproved that design outright: opening a tile
// then returning to the grid (closeAnyOpenPhoto's single Escape) RESET the
// timeline's scroll position to the top every single time -- the grid-return
// mechanism date search relies on does not survive the real site when
// reached from the main library instead of a search results page. 0 matches
// across the whole run. This version instead walks the PHOTO VIEWER itself
// (ArrowRight to the next photo, sticky info panel) exactly like
// walkPhotoView already does after a date search -- see walkTimeline's own
// header below for the full design, and advancePhotoView (shared with
// walkPhotoView) for the hard-won advance-retry logic neither walk
// reimplements independently.
//
// No time/offset calibration is needed at all: every photo's filename is
// checked via findMatchingJob (the only thing that ever authorises a
// trash), so the old candidate-offset machinery (BROAD_CANDIDATE_OFFSETS_SECONDS,
// timelineTileWorthOpening, calibrateOffsetSeconds/parseTileAriaLabel/
// jobMediaTypeMatchesTile imports) is dead code now and has been removed --
// see git history for the removed version if it's ever needed again.
//
// Safety cap on how many photos this walk will ever step through, regardless
// of the date-based stop condition below -- the live library has ~1500
// photos between Sep 2026 and Mar 2026 (Oliver, 2026-09-22), so this is
// >3x that with room for the library to grow before the cap would ever
// realistically bind. Hitting it logs LOUDLY (loud()) since it means either
// the date-based stop condition never fired (a parsing/format problem worth
// knowing about) or the library is far bigger than expected.
export const MAX_TIMELINE_PHOTOS = 5000;
// How many days older than the OLDEST PENDING job's own creationDate the
// panel's parsed capture date has to read before the walk gives up looking
// for anything further back. 2 days (not 1, unlike date search's +/-1-day
// window) -- this walk has no per-job date attempts to retry, so the buffer
// has to absorb a plausible DOM-shape/parsing error in the panel's
// capture-date parse (see matcher.mjs's parsePanelText CAPTURE_DATE_PATTERN,
// still UNVERIFIED LIVE for the older-year "Mon D, YYYY" form specifically)
// -- captureDateMs is now a REAL, offset-corrected UTC instant (2026-09-24
// fix: the GMT offset used to be matched but silently discarded), so this
// buffer no longer needs to absorb timezone error on top of that, just
// genuine parse misses. Kept at 2 days as headroom regardless -- this only
// ever decides when to stop LOOKING, never whether a photo matches
// (findMatchingJob's filename check is unaffected either way), so a wider
// buffer than strictly necessary costs nothing but a little extra walking.
export const TIMELINE_STOP_BUFFER_DAYS = 2;
const TIMELINE_STOP_BUFFER_MS = TIMELINE_STOP_BUFFER_DAYS * 24 * 60 * 60 * 1000;

// CHANGE 2 (2026-09-01): Oliver has decided this worker does not need
// bot-detection avoidance (he already bulk-deletes via a scripted browser
// extension elsewhere), so human-mimicry pacing is OFF by default now.
// --slow restores it for anyone who wants it back. Set by parseArgs' return
// value at the top-level entry point below -- NOT mutated by parseArgs
// itself (unlike VERBOSE), so stealthDelayRange() below stays a pure,
// directly-testable function of an explicit boolean.
let SLOW = false;

// The exhaustive fallback's traversal strategy, once (2026-09-01) rewritten
// unconditionally to walk INSIDE the photo view via ArrowRight (see module
// header) -- disproven live on the same day: 64 "advance did not register"
// events and dates with many photos left mostly unwalked (EXHAUSTED with a
// handful of tiles visited out of dozens). The ORIGINAL grid-return walk
// (open a tile, read the panel, back to the grid via closeAnyOpenPhoto, open
// the next tile) was abandoned earlier for the same reason -- but its actual
// root cause (closeAnyOpenPhoto pressing Escape twice, leaving the search
// results) was found and fixed AFTER the grid walk was already deleted, so
// the fix was never tested against it. Rather than assume either strategy
// is now reliable, both are kept selectable so they can be A/B'd live --
// `photo` (walkPhotoView) was the default until 2026-10-25, when `direct` (goto per tile URL, see processDateGroup) replaced it.
export function parseArgs(argv) {
  const args = { cap: DEFAULT_CAP, dryRun: false, slow: false, walk: 'direct', revisitFile: null, reconcileScan: null, reconcileTrash: null };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--cap') args.cap = Number(argv[++i]);
    if (argv[i] === '--dry-run') args.dryRun = true;
    if (argv[i] === '--verbose') VERBOSE = true;
    if (argv[i] === '--slow') args.slow = true;
    // ROUND 9 (2026-09-25): reuse the revisit pass standalone, against a
    // previously-logged list of unreadable URLs, without paying for another
    // multi-thousand-photo walk just to re-collect the same URLs -- see
    // runRevisitFromFile's own header.
    if (argv[i] === '--revisit-file') args.revisitFile = argv[++i];
    // Reconcile modes (the "Clean up Google" feature) — see runReconcileScan /
    // runReconcileTrash. One month per flag, "YYYY-MM"; mutually exclusive
    // with the normal mirror walk (checked in the main dispatch below).
    if (argv[i].startsWith('--reconcile-scan=')) args.reconcileScan = argv[i].slice('--reconcile-scan='.length);
    if (argv[i].startsWith('--reconcile-trash=')) args.reconcileTrash = argv[i].slice('--reconcile-trash='.length);
    if (argv[i].startsWith('--walk=')) {
      const value = argv[i].slice('--walk='.length);
      if (value !== 'direct' && value !== 'photo' && value !== 'grid' && value !== 'timeline') {
        throw new Error(`--walk must be "direct", "photo", "grid", or "timeline", got "${value}"`);
      }
      args.walk = value;
    }
    if (argv[i] === '--help' || argv[i] === '-h') {
      console.log(
        'Usage: node worker.mjs [--dry-run] [--cap N] [--slow] [--walk=direct|photo|grid|timeline] [--revisit-file PATH]\n' +
          '       node worker.mjs --reconcile-scan=<YYYY-MM>\n' +
          '       node worker.mjs --reconcile-trash=<YYYY-MM>\n' +
          '  --dry-run    Search + read candidate info + decide, but never trash. Safe default for a first run.\n' +
          '  --cap N      Max queued jobs to process this run (default 50).\n' +
          '  --slow       Restore human-scale pacing (inter-click jitter, dwell, per-character typing). Off by default.\n' +
          '  --walk=MODE  "direct" (default, date-search then page.goto() to each result tile\'s own URL, never clicking or\n' +
          '               ArrowRight), "photo" (date-search + ArrowRight through the photo view), "grid" (date-search,\n' +
          '               opens each tile from the results grid directly), or "timeline" (no search at all -- date\n' +
          '               search was measured badly incomplete live -- opens the main library\'s newest photo and\n' +
          '               walks the photo viewer with ArrowRight, checking every photo\'s filename; see walkTimeline).\n' +
          '  --revisit-file PATH  Skip the walk entirely -- run ONLY the revisit pass (revisitUnreadable), one URL per\n' +
          '               line in PATH, against currently queued jobs. Ignores --walk when set.\n' +
          '  --reconcile-scan=<YYYY-MM>   Read-only reconcile scan of one month (never trashes). Writes candidates.\n' +
          '  --reconcile-trash=<YYYY-MM>  Trash the user-confirmed candidates for one month (re-verifies filename first).'
      );
      process.exit(0);
    }
  }
  return args;
}

function getGatewayIp() {
  const route = execSync("ip route show default | awk '{print $3}'").toString().trim();
  if (!route) throw new Error('could not determine WSL2 default-route gateway IP');
  return route;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// Test-only escape hatch: even the fast pacing below still has a real (if
// short) poll interval for correctness waits, which would make the unit
// suite take whole seconds for no benefit, since node:test never touches a
// real browser. Gated by an explicit opt-in env var (never a silent/default
// change); only worker.test.mjs sets this, before importing the module. This
// ALWAYS collapses delays to 0 regardless of --slow -- proving --slow
// actually restores the long delays is done by testing stealthDelayRange()
// directly (a pure function of its `slow` argument), not by timing a real
// sleep.
const FAST_DELAYS = process.env.PICNIC_WORKER_FAST_DELAYS === '1';

/**
 * Pure: what [min, max] ms range a stealth delay would sleep for, given
 * whether --slow is set. Exported so --slow's effect is unit-testable
 * without the suite waiting real seconds (see FAST_DELAYS above).
 */
export function stealthDelayRange(min, max, slow) {
  return slow ? [min, max] : [0, 0];
}

/**
 * Delay that exists ONLY for human-mimicry (inter-click jitter, pre-submit
 * dwell, "dwell reading the panel", inter-job pacing) -- i.e. the pacing
 * Oliver said this worker doesn't need. Off by default (sleeps 0); --slow
 * restores the original random [min, max] jitter. Never used for a wait
 * that real Google Photos UI needs to settle -- see pollDelay() for that.
 */
function stealthDelay(min, max) {
  if (FAST_DELAYS) return sleep(0);
  const [lo, hi] = stealthDelayRange(min, max, SLOW);
  if (lo === hi) return sleep(lo);
  return sleep(lo + Math.random() * (hi - lo));
}

// Fixed short pause between polls of a real async UI condition (info panel
// content, trash confirmation dialog, search-box reachability after
// Escape). NOT a stealth signal -- repeatedly checking local DOM state isn't
// something Google's server can see the cadence of -- so this stays fast
// regardless of --slow; it exists only to avoid busy-looping the CPU while
// genuinely waiting on the page.
function pollDelay() {
  return sleep(FAST_DELAYS ? 0 : 150);
}

function loud(msg) {
  console.error(`\n=== PICNIC WORKER BLOCKER ===\n${msg}\n=============================\n`);
}

/**
 * Friction phrases Google shows for captchas / rate-limits / "confirm it's
 * you" interstitials. Checked against page.textContent('body') before
 * acting on any search or click result. Per rules/social-media-browsing.md
 * this must STOP the whole run, never retry — a retry against a live
 * challenge is exactly what escalates a rate-limit into an account lock.
 */
const FRICTION_PATTERNS = [
  /unusual activity/i,
  /unusual traffic/i,
  /confirm it'?s you/i,
  /verify it'?s you/i,
  /captcha/i,
  /are you a robot/i,
  /too many requests/i,
  /rate limit/i,
  /try again later/i,
  /suspicious activity/i,
];

/**
 * Throws if the current page looks like a captcha/rate-limit/"confirm it's
 * you" interstitial rather than the expected Google Photos UI. Callers
 * catch this the same way as any other job error, which routes through the
 * existing loud() BLOCKER path in runWorker and stops the whole run.
 */
export async function assertNoFriction(page) {
  // .first(): an extension injects a second <body> (browser-mcp-container), so
  // a bare locator('body') throws a strict-mode error -- which the old
  // .catch(() => '') swallowed, silently disabling this guard (live 2026-09-29).
  const bodyText = await page.locator('body').first().textContent();
  for (const pattern of FRICTION_PATTERNS) {
    if (pattern.test(bodyText)) {
      throw new Error(`FRICTION DETECTED (matched ${pattern}) — stopping run, not retrying. Page: ${page.url()}`);
    }
  }
}

/**
 * One-time top-level entry to Google Photos for the whole run. Deep
 * per-search page.goto() is a rules violation (navigation in an
 * authenticated app must be through the app's own UI); this is the single
 * allowed top-level navigation.
 */
async function openPhotosHome(page) {
  // NOT 'networkidle': Google Photos holds long-lived connections open, so
  // the network never goes idle. Wait for a real piece of the UI instead.
  await page.goto('https://photos.google.com', { waitUntil: 'domcontentloaded' });
  await assertNoFriction(page);
  await page.locator(SEARCH_BOX_SELECTOR).first().waitFor({ state: 'visible', timeout: 30000 });
  await stealthDelay(1000, 3000); // dwell on the loaded page like a person — pure mimicry, off unless --slow
}

/**
 * Leave the photo detail view, if one is open, so the search box is reachable
 * again. Verified live 2026-09-01: after walking a date's photos the detail
 * view still covers the app, and the search input resolves but is NOT visible,
 * so the next date's search dies with a click timeout. Escape is the app's own
 * dismiss affordance (no goto/reload, per rules/playwright.md).
 *
 * The retry loop itself is a correctness wait (Google's dismiss animation
 * needs a moment), so it's kept regardless of --slow -- but it now POLLS for
 * the search box becoming visible after each Escape (up to 2s) instead of
 * committing to a single fixed dwell, which is both faster when the UI
 * settles quickly and no less safe when it doesn't.
 */
async function closeAnyOpenPhoto(page) {
  // Measured live 2026-09-01, pressing Escape from an open photo in a date's
  // search results:
  //
  //   after search     search=true  trash=false  photoTiles=34
  //   photo open       search=false trash=true   photoTiles=0
  //   after Escape #1  search=true  trash=false  photoTiles=34  <- at the grid
  //   after Escape #2  search=true  trash=false  photoTiles=0   <- LEFT the
  //                                                                results for
  //                                                                the library
  //
  // Two lessons, both learned the hard way:
  //  1. ONE Escape is correct and a SECOND navigates out of the search results
  //     entirely. Looping "press Escape until <condition>" destroyed the grid,
  //     which is why tiles then read as "gone from the grid" and the next
  //     date's search found no search box.
  //  2. Neither signal identifies the grid alone. The search box is hidden
  //     while a photo is open (so it cannot be the only check), and the trash
  //     control is absent both at the grid AND after we have navigated away
  //     (so it cannot be either). "At the grid" is search box visible AND
  //     trash control not visible -- which is also true, correctly, for a
  //     zero-result date where no photo was ever opened, so this returns
  //     immediately there without pressing anything.
  //  3. The URL gets /photo/<id> the moment a tile is clicked, but the viewer
  //     draws a beat later; in that gap the grid's search box is still visible
  //     and the trash control is not, so the two checks above said "at the
  //     grid", nothing was pressed, and the viewer then opened over the next
  //     date's search box (live 2026-09-28, reconcile scan died mid-month).
  //     So a /photo/ URL is never "at the grid", and we wait for the viewer to
  //     finish drawing before pressing Escape, so the Escape reaches the viewer
  //     and not the grid behind it (an Escape at the grid leaves the results).
  const photoUrl = () => /\/photo\//.test(page.url());
  const atGrid = async () => {
    if (photoUrl()) return false;
    const searchVisible = await page.locator(SEARCH_BOX_SELECTOR).first().isVisible().catch(() => false);
    if (!searchVisible) return false;
    // :visible -- the viewer renders 3-4 "Move to trash" buttons and the first
    // is a hidden duplicate, so .first() never reports visible (live 2026-09-29).
    return (await page.locator(`${TRASH_SELECTOR}:visible`).count()) === 0;
  };
  if (photoUrl()) {
    // :visible, same hidden-duplicate reason as atGrid: waiting on .first() timed
    // out the full 5s on EVERY photo, ~5 of the ~6s each scanned photo took.
    await page.locator(`${TRASH_SELECTOR}:visible`).first().waitFor({ state: 'visible', timeout: 5000 }).catch(() => {});
  }

  // Deliberately few attempts: an extra Escape is not harmless here.
  for (let attempt = 0; attempt < 2; attempt++) {
    if (await atGrid()) return;
    await page.keyboard.press('Escape');
    const deadline = Date.now() + (FAST_DELAYS ? 20 : 3000);
    while (Date.now() < deadline) {
      if (await atGrid()) return;
      await pollDelay();
    }
  }
  throw new Error('could not get back to the results grid after 2 Escape presses — UI drift, stopping rather than pressing Escape again (a third would leave the search results)');
}



/**
 * Search Google Photos by calendar date ("<Month> <D>, <YYYY>") using the
 * app's own search box (never goto()'ing a /search/<query> URL directly —
 * see module header). Under --slow, types character-by-character with
 * human-scale delay rather than page.fill()/a plain type(), which pastes the
 * whole string in one DOM mutation and is a well-known automation tell; by
 * default (no bot-avoidance needed) a plain fast type is fine.
 */
async function searchByDate(page, dateStr) {
  return searchByQuery(page, formatSearchDate(dateStr));
}

async function searchByQuery(page, query) {
  searchesSubmitted += 1;
  await closeAnyOpenPhoto(page);
  const searchBox = page.locator(SEARCH_BOX_SELECTOR).first();
  await searchBox.click();
  await stealthDelay(1000, 4000); // pure mimicry, off unless --slow
  // Clear any prior query with the keyboard rather than fill().
  await page.keyboard.press('Control+A');
  await page.keyboard.press('Delete');
  const typeOptions = !FAST_DELAYS && SLOW ? { delay: 80 + Math.random() * 70 } : undefined; // 80-150ms/char only under --slow
  await page.keyboard.type(query, typeOptions);
  await stealthDelay(2000, 6000); // pre-submit dwell — pure mimicry, off unless --slow
  // LIVE EVIDENCE 2026-09-29 (1s-sampled probe, main session): the old
  // `RESULT_LINK_SELECTOR.first().waitFor({state:'visible'})` below was
  // satisfied IMMEDIATELY after Enter, either by one of Google's own decoy
  // chips (e.g. a "Favorites" shortcut, also `a[href^="./search/"]`) or by
  // the PREVIOUS search's grid, which stays on-screen for ~1-1.5s before
  // Google swaps it for the new day's results. Probing "Feb 28" then "Mar
  // 1, 2026": at 0.2s/0.3s after Enter the only matches were decoys/the
  // stale prior grid; the real new-day tiles didn't appear until ~1.5-1.7s.
  // Because the wait resolved before that swap, collectResultTiles() ran
  // against the WRONG day and whole days silently scanned as empty (server
  // run: 45 candidates vs. an earlier run's 59, log showed "2026-02-28: 0
  // tiles", "2026-03-01: 0 tiles"). Fix: snapshot which tile IDENTITIES
  // (href, matcher.mjs's tileIdentity) are on screen BEFORE Enter, then
  // poll after Enter until collectResultTiles reports an identity NOT in
  // that snapshot — a decoy chip or the stale grid can't produce a new
  // identity, only the actual new day's render can.
  //
  // LIVE EVIDENCE 2026-10-25 (dry-run log): "new identity" is STILL not
  // enough. On "September 4, 2026" the aria fast path planned 4 tiles whose
  // hrefs were ./search/ChFTZXB0ZW1iZXIgNSwg.../photo/... (base64 of
  // "September 5,"), i.e. the PREVIOUS search's virtualized grid, which
  // re-mounts tiles around the photo-close and so yields identities absent
  // from the snapshot. Every result href and the page URL carry the search
  // token (/search/<TOKEN>), so the wait now also requires the URL's token
  // to have CHANGED and a tile carrying the new token; collectResultTiles
  // drops tiles of any other token. A non-search URL (token null) keeps the
  // identity-only rule, which is all the fake page can offer.
  const priorKey = searchKeyOf(page.url());
  const priorIdentities = new Set((await collectResultTiles(page)).map(tileIdentity));
  await page.keyboard.press('Enter');
  // 20s matches the old waitFor's timeout. Shortened under FAST_DELAYS (tests)
  // the same way closeAnyOpenPhoto's retry-loop deadline above is -- a real
  // 20s wall-clock cap would make every "empty day" test take 20 real seconds.
  const searchDeadline = Date.now() + (FAST_DELAYS ? 200 : 20000);
  let sawNewTiles = false;
  while (Date.now() < searchDeadline) {
    const tiles = await collectResultTiles(page);
    const urlKey = searchKeyOf(page.url());
    // New query: any tile carrying it will do. SAME query as before (a
    // re-issued identical search, the EMPTY_SEARCH_RETRIES path): only a tile
    // identity the pre-Enter snapshot lacked proves the grid re-rendered.
    if (tiles.some((tile) => (urlKey == null ? !priorIdentities.has(tileIdentity(tile)) : searchKeyOf(tile.href) === urlKey && (urlKey !== priorKey || !priorIdentities.has(tileIdentity(tile)))))) {
      sawNewTiles = true;
      break;
    }
    await pollDelay();
  }
  if (!sawNewTiles) {
    // Genuinely empty day (no photos taken) looks identical, from in here, to
    // "still stuck on stale/decoy tiles" -- both never produce a new
    // identity. Treat the cap as "empty" rather than throwing: the old
    // code's `.catch(() => {})` already tolerated a day with zero results,
    // and a hard failure here would abort the whole month's scan over one
    // day Google genuinely has nothing for.
    console.log(`[reconcile-scan] no new results for "${query}" after 20s — treating as an empty day`);
  }
  await assertNoFriction(page);
  await stealthDelay(1500, 3500); // dwell on the results before acting on them — pure mimicry, off unless --slow
  return query;
}

/**
 * Collect this date's real photo/video tiles (filtering Google's own decoy
 * chips, deduping the same photo rendered at multiple grid sizes).
 *
 * Dedupes by IDENTITY (href, falling back to aria-label when href is
 * unreadable -- see matcher.mjs's tileIdentity/dedupeTilesByIdentity), NOT by
 * aria-label alone. 2026-09-12 FINDING: two of Oliver's real duplicate
 * library items (same photo downloaded then separately re-uploaded by a
 * backup tool) share an EXIF capture second and so render a BYTE-IDENTICAL
 * aria-label -- deduping by aria-label alone silently dropped one of them
 * before planAriaMatches ever got a chance to see two candidates and defer
 * the ambiguous job to the exhaustive walk. href is the one attribute that
 * actually tells apart "the same item rendered at another grid size" (same
 * href) from "two distinct items that happen to collide on aria-label text"
 * (different hrefs) -- see dedupeTilesByIdentity's header for the full case.
 */
/**
 * Shared by collectResultTiles (date-search results) and collectTimelineTiles
 * (the main library timeline, 2026-09-22) -- the only difference between the
 * two views is which selector addresses a "tile" at all; filtering (real
 * photo/video tiles only, visible only) and dedup are identical.
 */
async function collectTilesBySelector(page, selector, keepTile = () => true) {
  // ONE round trip for every match: Playwright's locator.all() plus per-link
  // getAttribute/isVisible measured ~5.8s per call live on a 55-link grid vs
  // ~38ms for this evaluate, and this runs many times per day. Visibility
  // mirrors Playwright's isVisible() (non-empty box AND visibility !== hidden);
  // Element.checkVisibility() is NOT equivalent (measured live: 25 vs 22) --
  // a previous search's grid stays in the DOM collapsed to a 0x0 box, and
  // openTile() dies on such a stale hidden tile.
  const raw = await page.evaluate((sel) => {
    return Array.from(document.querySelectorAll(sel)).map((el) => {
      const r = el.getBoundingClientRect();
      const visible = r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== 'hidden';
      return [el.getAttribute('aria-label'), el.getAttribute('href'), visible];
    });
  }, selector);
  const withLabels = [];
  for (const [ariaLabel, href, visible] of raw) {
    if (!isRealPhotoTile(ariaLabel)) continue;
    if (!visible) continue;
    if (!keepTile(href)) continue;
    withLabels.push({ ariaLabel, href });
  }
  return dedupeTilesByIdentity(withLabels);
}

/**
 * Identity of the search a Google Photos URL or tile href belongs to: the
 * segment after `/search/` (page `https://photos.google.com/search/<TOKEN>[/top]/photo/<id>`,
 * tile `./search/<TOKEN>/[top/]photo/<id>`), reduced to its QUERY TEXT.
 *
 * LIVE EVIDENCE 2026-10-25: after page.goto('.../search/September%205%2C%202026')
 * the URL token was ChFTZXB0...MjAyNiibhNuwlzQ= while that grid's tile hrefs
 * carried ChFTZXB0...MjAyNiiWlcKwlzQ4Aw== -- the same query with different
 * trailing protobuf fields, so raw-token equality is not safe. Each token is
 * base64(-url) of a protobuf whose first field is `0x0A <len> <query text>`;
 * we compare that text. Anything that doesn't parse that way falls back to the
 * raw (URI-decoded) token, so equal raw tokens still compare equal. null when
 * there is no /search/ segment at all.
 */
export function searchKeyOf(urlOrHref) {
  const m = /\/search\/([^/?#]+)/.exec(urlOrHref || '');
  if (!m) return null;
  const raw = decodeURIComponent(m[1]); // `=` vs `%3D`
  const bytes = Buffer.from(raw.replace(/-/g, '+').replace(/_/g, '/'), 'base64');
  // len is a protobuf varint; query texts are far under 128 bytes so one byte
  // covers it -- a longer one is simply treated as unparseable (raw fallback).
  if (bytes.length > 2 && bytes[0] === 0x0a && bytes[1] < 0x80 && 2 + bytes[1] <= bytes.length) {
    const text = bytes.subarray(2, 2 + bytes[1]).toString('utf8');
    if (text.length > 0 && !text.includes('\ufffd')) return `q:${text}`;
  }
  return `raw:${raw}`;
}

/**
 * Result tiles of the CURRENT search only. A previous search's virtualized grid
 * can linger and re-mount (see searchByQuery's 2026-10-25 note); its tiles
 * carry the old token in their href and are dropped when the page URL is a
 * search URL. Tiles with no readable token cannot be judged and are kept.
 */
async function collectResultTiles(page) {
  const urlKey = searchKeyOf(page.url());
  return collectTilesBySelector(page, RESULT_LINK_SELECTOR, (href) => {
    const tileKey = searchKeyOf(href);
    return urlKey == null || tileKey == null || tileKey === urlKey;
  });
}

/**
 * Collect the main timeline's currently-mounted tiles (2026-09-22, the
 * `--walk=timeline` strategy -- see walkTimeline's header for why this view
 * exists at all: date search was measured live to be badly incomplete,
 * while the timeline shows everything).
 */
async function collectTimelineTiles(page) {
  return collectTilesBySelector(page, TIMELINE_TILE_SELECTOR);
}

/** Thrown when a held tile locator no longer points at the tile we collected. */
export class StaleTileError extends Error {}

/**
 * Open a tile. Requires bringToFront() first — see module header note.
 *
 * `resultSelector` defaults to RESULT_LINK_SELECTOR (date-search results);
 * the timeline walk (2026-09-22) passes TIMELINE_TILE_SELECTOR instead --
 * everything else about opening a tile (identity-scoped addressing,
 * scroll-then-visibility, StaleTileError) is identical between the two views.
 *
 * Locators from .all() resolve positionally (nth(i)), so any scroll or
 * re-render shifts what they point at. A held locator was observed resolving
 * to an "unlabeled person" chip at nth(52) and hanging the run for 30s.
 * Re-check identity immediately before clicking and bail out to a re-collect
 * instead of clicking whatever now occupies that index.
 */
async function openTile(page, tile, resultSelector = RESULT_LINK_SELECTOR) {
  await page.bringToFront();
  // Address the tile by its aria-label, NOT by grid position. Playwright
  // re-resolves a locator on EVERY call, so a positional locator from .all()
  // is re-evaluated between the identity check and the click -- which is how a
  // click meant for a photo landed on the "Back to search" link at nth(48)
  // (it carries a ./search/ href too), and earlier on an "unlabeled person"
  // chip at nth(52). An identity-scoped locator cannot drift this way.
  //
  // tileLocatorFor also pins :visible, because a previous search's grid stays
  // in the DOM collapsed to 0x0 and carries the SAME aria-labels -- .first()
  // kept resolving to that dead copy, which can never become visible however
  // much we scroll, so dates reported "EXHAUSTED" after a handful of tiles and
  // silently left photos undeleted. :visible excludes a 0x0 element while
  // still matching a real tile that is merely below the fold.
  const locator = tileLocatorFor(page, tile, resultSelector);
  if ((await locator.count()) === 0) {
    throw new StaleTileError(`tile gone from the grid: "${tileIdentity(tile)}"`);
  }
  // Scroll BEFORE the final visibility assertion: the live grid is virtualized,
  // so a genuine tile below the fold is not actionable until scrolled to.
  await locator.first().scrollIntoViewIfNeeded().catch(() => {});
  if (!(await locator.first().isVisible().catch(() => false))) {
    throw new StaleTileError(`tile not actionable after scrolling: "${tileIdentity(tile)}"`);
  }
  await stealthDelay(500, 2000); // pre-click jitter -- pure mimicry, off unless --slow
  await locator.first().click();
  await assertNoFriction(page);
  await stealthDelay(1000, 3000); // post-click settle jitter -- pure mimicry, off unless --slow
}


/**
 * A locator that finds a result tile by its IDENTITY (href when known, plus
 * aria-label) rather than its grid index. aria-labels here look like
 * `Photo - Portrait - Aug 5, 2026, 6:54:07 PM`; they contain commas and
 * spaces but no double quotes, so they drop into an attribute selector as-is
 * (hrefs are ordinary relative paths, same assumption).
 *
 * 2026-09-12: `[aria-label="..."]` ALONE is ambiguous for Oliver's real
 * duplicate library items -- two distinct Google Photos items that share an
 * EXIF capture second render the identical aria-label text, so an
 * aria-label-only selector can match TWO real elements and `.first()` always
 * resolves to the same one, making the second copy permanently unreachable
 * by identity. Pinning href too (when collectResultTiles read one) picks out
 * the SPECIFIC element the caller actually means. Falls back to aria-label
 * alone when href is unavailable (older callers/fixtures), matching the
 * pre-2026-09-12 behaviour exactly.
 */
function tileLocatorFor(page, tile, resultSelector = RESULT_LINK_SELECTOR) {
  const escapedLabel = tile.ariaLabel.replace(/["\\]/g, '\\$&');
  if (tile.href) {
    const escapedHref = tile.href.replace(/["\\]/g, '\\$&');
    return page.locator(`${resultSelector}[href="${escapedHref}"][aria-label="${escapedLabel}"]:visible`);
  }
  return page.locator(`${resultSelector}[aria-label="${escapedLabel}"]:visible`);
}


/**
 * Open the info panel once. Verified live 2026-09-01: the "Open info" BUTTON
 * click is unreliable in the search-context photo view (the toolbar carries
 * hidden duplicates, so a click on .first() times out), while the "i"
 * keyboard shortcut works. And "Close info" is present-but-hidden even when
 * the panel is shut, so its mere existence proves nothing.
 *
 * Readiness is therefore judged on CONTENT — poll until the panel actually
 * yields a FILENAME (2026-09-22: was a dimensions string, which produced a
 * false hang -- job IMG_6636 failed live with "info panel never produced
 * dimensions text after 15s" because the panel rendered a filename fine but
 * never rendered dimensions at all. Matching is filename-only now
 * (lib/matcher.mjs's findMatchingJob), so readiness must be judged on the
 * same signal that actually authorises a match, not a stricter one that can
 * block a photo the matcher no longer needs dimensions from) — rather than
 * on any selector being visible.
 */
async function openInfoPanelOnce(page) {
  await stealthDelay(500, 1500); // pure mimicry, off unless --slow
  // The panel is sticky: once opened it stays open as you move between photos
  // and across searches. Pressing "i" when it is ALREADY open closes it, which
  // is what broke the second date of the first successful walk. Only toggle it
  // when it is genuinely shut. Verified live 2026-09-01.
  const already = await readPanelText(page);
  if (parsePanelText(already).filename) {
    await stealthDelay(400, 1200); // pure mimicry, off unless --slow
    return already;
  }
  // Wait for the photo view to actually exist before pressing anything. With
  // the mimicry delays removed, 'i' was being pressed while the view was still
  // opening, so the keystroke went nowhere and the poll below then waited the
  // full 15s for a panel nobody had opened. This was the fast-mode failure:
  // the same run passed with --slow purely because the jitter happened to
  // cover the transition.
  await page
    .locator(TRASH_SELECTOR)
    .first()
    .waitFor({ state: 'attached', timeout: FAST_DELAYS ? 100 : 15000 })
    .catch(() => {});
  await page.keyboard.press('i');

  // Real correctness wait: poll until the panel actually yields a FILENAME
  // (2026-09-22: was a dimensions string -- see this function's header for
  // why that produced a false 15s timeout on a photo whose panel never
  // rendered dimensions but did render its filename). The poll interval
  // (pollDelay) stays fast regardless of --slow -- it's a local content
  // check, not a network action Google could see the cadence of.
  const deadline = Date.now() + (FAST_DELAYS ? 50 : 15000);
  let attempts = 0;
  while (Date.now() < deadline) {
    await pollDelay();
    // A SINGLE read decides both "is there a filename" and "is this open
    // but still loading" -- see waitForTimelineAdvanceConfirmed's Phase B
    // (worker.mjs) for the exact race two SEPARATE reads produce (the panel
    // can finish loading in the instant between them) and why this function
    // must not repeat it.
    const candidateSets = await readPanelCandidateSets(page);
    const text = selectPanelText(candidateSets);
    if (parsePanelText(text).filename) {
      await stealthDelay(800, 2000); // "dwell reading the panel" — pure mimicry, off unless --slow
      return text;
    }
    attempts += 1;
    // ROUND 8 (2026-09-25 live finding): a visible "Details" heading with NO
    // filename yet means the panel is genuinely OPEN but still LOADING, not
    // closed -- see isPanelOpenButLoading's own header for the live evidence
    // (Details-only for up to ~9s). Pressing 'i'/clicking "Open info" here
    // would CLOSE an already-open panel (this function's own sticky-toggle
    // rule two lines below the header), restarting the render from nothing
    // every time -- exactly the bug this branch exists to stop. Just keep
    // polling; do NOT toggle/re-press while loading.
    if ((candidateSets.detailsHeadingOnly ?? []).length > 0) continue;
    // Re-press rather than trusting the single keystroke above: if it landed
    // mid-transition it was simply lost, and polling forever for a panel that
    // was never opened is the failure this replaces. Re-press on a slower
    // cadence than the poll so we never toggle it shut again immediately.
    if (attempts % 8 === 0) {
      await page.keyboard.press('i');
    }
    // Second chance: a VISIBLE "Open info" button, if one is actually there.
    const button = page.locator(OPEN_INFO_SELECTOR).first();
    if (await button.isVisible().catch(() => false)) {
      await button.click().catch(() => {});
    }
  }
  throw new Error('info panel never produced filename text after 15s — selector/UI drift, stopping rather than guessing');
}

/**
 * Pure decision logic for readPanelText below, extracted so it is directly
 * unit-testable: page.evaluate(callback) serializes `callback` and runs it
 * inside an isolated BROWSER realm with no access to anything else in this
 * file, so a selection algorithm that lived entirely inside that callback
 * could never be exercised by a Node-side test -- only whatever canned
 * string a test fixture stood in for its final output, never the tiering
 * logic itself. This is why the 2026-09-23 DOM-shape bug (see below)
 * shipped untested at the level that actually mattered.
 *
 * `candidateSets` is `{ detailsAndFile, dimsAndFile, fileOnly }`, each an
 * array of raw innerText strings -- readPanelText's evaluate() callback does
 * the (cheap, DOM-side) FILTERING into these three tiers, and this function
 * does the (Node-side, testable) "which tier, and which smallest element
 * within it" DECISION. Tier priority, smallest-first within each:
 *
 *   1. detailsAndFile -- an element containing BOTH the panel's own
 *      "Details" heading AND the filename. VERIFIED LIVE 2026-09-23
 *      (Oliver's own probe): the capture-date lines ("Sep 22" /
 *      "Yesterday, 6:25 PM" / "GMT-04:00") sit ABOVE the filename in the
 *      DOM, inside the SAME "Details" container but OUTSIDE the smaller
 *      dimensions+filename element the old (DIMS+FILE-only) selector
 *      picked -- which is why captureDateMs (matcher.mjs) came back null
 *      on every single photo of a live 449-photo run: the text it was
 *      ever given structurally could not contain the date lines.
 *      Preferring this tier first fixes that without touching
 *      filename/dimensions parsing at all (parsePanelText still finds
 *      them fine in the larger text).
 *   2. dimsAndFile -- the OLD (2026-09-01) selector's behaviour, kept as a
 *      fallback for whatever DOM shape doesn't carry a "Details" heading
 *      at all (still fine for filename+dims parsing, just never yields a
 *      capture date).
 *   3. fileOnly -- dimensions can legitimately never render (2026-09-22:
 *      job IMG_6636 failed live with "info panel never produced dimensions
 *      text after 15s" even though its filename was on screen the whole
 *      time) -- matching is filename-only (matcher.mjs's findMatchingJob),
 *      so this must never block a photo from being read at all.
 */
export function selectPanelText({ detailsAndFile = [], dimsAndFile = [], fileOnly = [] } = {}) {
  const bySize = (a, b) => a.length - b.length;
  if (detailsAndFile.length) return [...detailsAndFile].sort(bySize)[0];
  if (dimsAndFile.length) return [...dimsAndFile].sort(bySize)[0];
  if (fileOnly.length) return [...fileOnly].sort(bySize)[0];
  return '';
}

/**
 * Shared DOM read behind both readPanelText and isPanelOpenButLoading below
 * -- one evaluate() round trip serves both questions ("what does the panel
 * say" and "is it open but still rendering"), since they're the SAME
 * underlying DOM scan. Verified live: the details block is an unlabelled
 * div, found by content rather than a selector, which Google does not give
 * us a stable one for. The FILTERING happens here, DOM-side inside
 * evaluate() (cheap: a real Google Photos page carries hundreds of
 * div/c-wiz/aside elements, and only the handful that actually match ever
 * cross back over the bridge) -- the actual TIERED DECISION is
 * selectPanelText() above, kept OUTSIDE evaluate() specifically so it's
 * unit-testable.
 *
 * VISIBLE-ONLY (2026-09-23 live finding): a 449-photo run showed the SAME
 * stale filename ("IMG_2201.PNG") read back on ~10 different photos
 * scattered across that run -- some element holding an EARLIER photo's text
 * was still present in the DOM (a prior viewer instance, or a panel Google
 * keeps around hidden) and occasionally won the smallest-element tiebreak
 * over the CURRENT, genuinely visible panel. offsetWidth/offsetHeight > 0
 * excludes a hidden/collapsed element the same way jQuery's :visible does,
 * without needing a stable selector for "the current viewer" that Google
 * doesn't expose. This can't fully replace the filename-must-change poll
 * (waitForTimelineAdvanceConfirmed) -- a stale-but-currently-visible
 * element is still possible -- so both defenses stay in place together.
 *
 * `detailsHeadingOnly` (2026-09-25, round 8 live finding): a visible
 * element whose text STARTS WITH "Details" but carries no filename yet --
 * Oliver's own probe of 5 of the 198 "UNREADABLE" photos from two full live
 * runs showed the Details container's innerText was JUST "Details" for up
 * to ~9s right after the panel opened, before the full panel (capture date,
 * filename, dimensions...) rendered. This is the panel OPEN but still
 * LOADING -- structurally different from CLOSED (no visible Details
 * heading at all), a distinction isPanelOpenButLoading exists to draw so
 * its callers stop mistaking "still loading" for "needs reopening".
 */
async function readPanelCandidateSets(page) {
  return page
    .evaluate(() => {
      const DIMS = /\d{3,5}\s*[\u00d7x]\s*\d{3,5}/;
      const FILE = /[A-Za-z0-9._-]+\.(HEIC|JPG|JPEG|PNG|MOV|MP4)\b/i;
      const DETAILS = /Details/;
      const isVisible = (el) => el.offsetWidth > 0 && el.offsetHeight > 0;
      const all = Array.from(document.querySelectorAll('div,c-wiz,aside'))
        .filter(isVisible)
        .map((el) => el.innerText || '');
      return {
        detailsAndFile: all.filter((t) => DETAILS.test(t) && FILE.test(t)),
        dimsAndFile: all.filter((t) => DIMS.test(t) && FILE.test(t)),
        fileOnly: all.filter((t) => FILE.test(t)),
        detailsHeadingOnly: all.filter((t) => /^Details\b/.test(t.trim()) && !FILE.test(t)),
      };
    })
    .catch(() => ({ detailsAndFile: [], dimsAndFile: [], fileOnly: [], detailsHeadingOnly: [] }));
}

async function readPanelText(page) {
  return selectPanelText(await readPanelCandidateSets(page));
}

/**
 * True when the info panel is genuinely OPEN but its fields haven't
 * rendered yet -- see readPanelCandidateSets' own header (detailsHeadingOnly)
 * for the live evidence this exists to act on. Callers (waitForTimeline-
 * AdvanceConfirmed's recovery loop, openInfoPanelOnce) must NEVER press
 * 'i'/click "Open info" in this state -- toggling an ALREADY-OPEN panel
 * CLOSES it (openInfoPanelOnce's own sticky-toggle rule), which is exactly
 * what produced 198 "UNREADABLE" photos across two full live runs: the
 * recovery loop kept "reopening" a panel that was never actually closed,
 * so it could never finish loading. The correct response here is simply to
 * keep POLLING, not to act.
 */
async function isPanelOpenButLoading(page) {
  const candidateSets = await readPanelCandidateSets(page);
  // `?? []`: readPanelCandidateSets' own evaluate() callback always includes
  // detailsHeadingOnly, but several existing direct-seam tests hand-build a
  // minimal page mock predating this field (evaluate() returning only
  // {detailsAndFile, dimsAndFile, fileOnly}) -- treat an absent field as "no
  // evidence of loading" rather than throwing.
  return (candidateSets.detailsHeadingOnly ?? []).length > 0;
}

/**
 * A wheel event scrolls whatever sits under the pointer. Playwright's pointer
 * starts at (0,0), over Google Photos' header, so without this the main
 * timeline never scrolled at all (2026-09-22: every timeline run stopped after
 * "10 consecutive scroll(s) with no new tile"). Search walks only worked by
 * accident, because an earlier tile click had left the pointer over the grid.
 */
export async function pointAtGrid(page) {
  const { width, height } = page.viewportSize() ?? { width: 1280, height: 800 };
  await page.mouse.move(width / 2, height / 2);
}

/**
 * Click the centre of the photo viewer to re-establish KEYBOARD focus on
 * it. Live finding 2026-09-23 (a 449-photo timeline run): after moveToTrash
 * fell back to clicking the toolbar trash control (its '#' shortcut path
 * having failed to even show the confirm dialog), keyboard focus ended up
 * on BODY in a way that did NOT relay ArrowRight to Google's own handler --
 * three straight ArrowRight attempts, then the "View next photo" click
 * fallback, ALL failed to advance, and the walk wrongly concluded
 * end-of-library with 103 jobs still pending (real photos going back to
 * March). releaseFocus()'s plain blur-to-document is not the same as this:
 * blurring only removes focus from whatever CONTROL last had it (a button),
 * it does not re-establish focus ON THE VIEWER when the viewer itself has
 * lost it entirely -- only a genuine click inside the viewer area does
 * that. Used both before pressing '#' (moveToTrash -- the suspected cause
 * of its own "confirmation dialog not shown" failures) and before/between
 * ArrowRight retries in advanceTimelinePhotoView.
 */
export async function focusViewerCenter(page) {
  const { width, height } = page.viewportSize() ?? { width: 1280, height: 800 };
  await page.mouse.click(width / 2, height / 2).catch(() => {});
}

/**
 * Scroll the results grid to load more of the day's tiles. `collectResultTiles`
 * only sees what is currently rendered -- a big day's grid is virtualized, so
 * concluding a date is exhausted just because no unvisited tile is on-screen
 * would silently leave photos unwalked. The post-scroll wait here is a real
 * correctness wait (the grid needs a moment to fetch/render newly-scrolled-
 * into-view tiles before the caller re-collects), not human mimicry, so it
 * stays short and fixed regardless of --slow.
 */
async function scrollResults(page) {
  await pointAtGrid(page);
  await page.mouse.wheel(0, 600 + Math.random() * 400);
  await sleep(FAST_DELAYS ? 0 : 500);
}

/**
 * Scroll the results grid back UP -- toward tiles the `grid` walk strategy
 * already knows about (tracked in its `seen` map) but that scrolled out of
 * the mounted window as later content loaded. RECOVERED FROM HISTORY
 * 2026-09-01 (see walkGrid's header) -- only walkGrid uses this; walkPhotoView
 * never scrolls the grid at all.
 *
 * A virtualized grid only ever mounts a WINDOW of tiles. walkGrid's own
 * pre-scroll (shared with the aria fast path's pre-scroll, see
 * processDateGroup) can run that window well past an early tile before the
 * walk even gets to it -- scrolling DOWN can never recover such a tile
 * (there's nothing further to reveal, and the window only follows the tail
 * forward as new content loads), so this is the only path back to a tile
 * that fell behind. A negative wheel delta is Google Photos' own "scroll up"
 * gesture. Same real-correctness settle wait as scrollResults -- not human
 * mimicry -- so it stays short and fixed regardless of --slow.
 */
async function scrollResultsUp(page) {
  await pointAtGrid(page);
  await page.mouse.wheel(0, -(600 + Math.random() * 400));
  await sleep(FAST_DELAYS ? 0 : 500);
}

/**
 * True when `err` (or the page itself) indicates the tab/browser this worker
 * was driving has gone away -- Oliver's real Chrome, which can close a tab
 * out from under this run at any time (he uses the browser, or Chrome closes
 * it). This is not a bug to retry past; it just means nothing further can be
 * learned this run.
 */
export function isPageClosedError(page, err) {
  if (page?.isClosed?.()) return true;
  return /Target page, context or browser has been closed/i.test(String(err?.message || err || ''));
}

/**
 * Pure decision: was a trash actually CONFIRMED? Exported for tests (the
 * live moveToTrash below is the only caller, gathering these three booleans
 * from the real page).
 *
 * 2026-09-22 FIX: `dialogConfirmed` is now REQUIRED, not just a hint --
 * `toastShown`/`panelChanged` alone are not proof. Job
 * B4D8DDA7-880E-4641-BF36-69727D7F98AE_Original.JPG was recorded 'trashed'
 * (3 copies) but was still live in Google Photos: the old settled() returned
 * true purely because the info panel's text changed/emptied, even though the
 * "Move to trash" confirm dialog never actually appeared (and so nothing was
 * ever really deleted). A toast or panel change can happen for reasons that
 * have nothing to do with a trash succeeding (view navigating on its own,
 * panel re-rendering) -- the CONFIRM DIALOG being shown and clicked is the
 * one signal that ties directly to the destructive action itself.
 */
export function isTrashConfirmed({ dialogConfirmed, toastShown, panelChanged }) {
  return Boolean(dialogConfirmed) && (Boolean(toastShown) || Boolean(panelChanged));
}

/**
 * Move the currently-open photo to trash via the UI. NEVER permanent-delete.
 *
 * Returns `{ confirmed, guardFailed, verifiedByUrl }` -- SAFETY REWRITE
 * 2026-09-25 (round 10), replacing the old bare-boolean return. Live
 * finding: a read-only audit of the whole library against every job
 * recorded 'trashed' found 37 photos STILL PRESENT -- some trashed 2-3
 * times by different runs (job IMG_2007.HEIC, one of them). One example
 * URL, opened directly, showed the photo still live; manually trashing that
 * SAME url worked first try (dialog appeared, toast shown, AUTO-ADVANCED to
 * a DIFFERENT photo) and reloading it afterward correctly showed "30 days
 * left until permanently deleted". Strong hypothesis: the worker sometimes
 * pressed '#' while the viewer had already silently moved to a DIFFERENT
 * photo than the one whose (stale) panel read produced the match -- it
 * trashed the WRONG photo while recording the ORIGINAL match as done. The
 * old toast/panel-change heuristic (isTrashConfirmed) can't tell those
 * apart: SOME dialog got shown and clicked, SOME toast appeared -- it just
 * doesn't know WHICH photo.
 *
 * Two independent defenses, both new:
 *   1. GUARD (`matchedUrl`/`expectedFilename`, when the caller binds them):
 *      re-checked immediately before pressing '#' AND again before the
 *      toolbar-click fallback (the viewer can move in the gap between the
 *      two attempts too) -- page.url() must still equal matchedUrl, and the
 *      panel must still read the exact expectedFilename. Either mismatch
 *      refuses to trash at all (`guardFailed: true`), logged loudly, no
 *      queue write at all -- the caller re-reads whatever is CURRENTLY
 *      showing and reprocesses it fresh, never guessing which photo it
 *      actually just looked at.
 *   2. VERIFICATION (`verifyByUrl: true`, opt-in per caller -- see
 *      verifyTrashByUrl's own header for why this is NOT applied
 *      unconditionally to every walk): once the old toast/panel heuristic
 *      says a dialog was shown and clicked, a FRESH navigation to
 *      matchedUrl checks for the actual trash-state banner Google shows on
 *      an already-trashed photo -- the one signal that ties directly to
 *      THIS SPECIFIC photo's own fate, not just "a dialog closed somewhere".
 *      `confirmed` now means "verified by URL", not merely "a dialog was
 *      clicked" -- replacing the old heuristic as the RECORDED status's
 *      source of truth wherever verifyByUrl is used.
 *
 * "Open info" and "View next photo" both turned out to have hidden
 * duplicates that make a .first() click silently time out, so a click that
 * merely resolves is not evidence the photo was trashed either — one more
 * reason a job wrongly marked "trashed" is one we would never revisit.
 */
export async function moveToTrash(page, panelTextBefore, { matchedUrl, expectedFilename, verifyByUrl = false, verifyUrl = matchedUrl } = {}) {
  // Ordering matters, and this got it wrong twice:
  //  - '#' is Google Photos' own move-to-trash shortcut and is the ONLY path
  //    ever observed to actually delete (the verified IMG_1418.HEIC deletion
  //    went through it).
  //  - '#' opens a CONFIRMATION DIALOG, which lays a scrim over the page
  //    (<div class="LB4Y1">, data-back-to-cancel="true"), so clicking the
  //    toolbar control while it is up dies with "subtree intercepts pointer
  //    events" — exactly how the previous version failed on IMG_1447.PNG.
  // So: press, accept the dialog, check; only then consider a click fallback.
  // Real correctness wait: the confirmation dialog takes a moment to render
  // after '#' or a toolbar click. Poll for it rather than committing to a
  // fixed dwell first -- a fast-rendering dialog doesn't cost the full wait,
  // and a slow one still gets caught.
  const waitForConfirmButton = async () => {
    // Scope to the confirm DIALOG when one is up: the viewer toolbar's own
    // "Move to trash" button matches the bare locator first, and clicking it
    // is not the confirmation (live 2026-10-16, replace flow: dialog "accepted"
    // yet the photo stayed live and sibling items ended up trashed).
    const labels = ['Move to trash', 'Delete', 'Move to bin'];
    const scoped = page.locator(labels.map((l) => `[role=dialog] button:has-text("${l}")`).join(', ')).first();
    const bare = page.locator(labels.map((l) => `button:has-text("${l}")`).join(', ')).first();
    // A photo in one of Google's auto-stacks (similar screenshots, bursts)
    // gets a "Delete" MENU instead of the dialog: "All N photos" / "Current
    // photo only". Picking "Current photo only" trashes just the matched
    // photo with no further confirm (live 2026-12-20; before this, every
    // stacked photo came back needs_review -- 133 of November's 301).
    const stackOnly = page.locator('[role=menu] [role=menuitem][aria-label="Current photo only"]').first();
    const deadline = Date.now() + (FAST_DELAYS ? 20 : 3000);
    while (Date.now() < deadline) {
      if (await stackOnly.isVisible().catch(() => false)) return stackOnly;
      if (await scoped.isVisible().catch(() => false)) return scoped;
      if (await bare.isVisible().catch(() => false)) return bare;
      await pollDelay();
    }
    return null;
  };

  // Polls for the two POST-dialog signals (never authoritative on their own
  // -- see isTrashConfirmed) and reports which one (if either) fired, so the
  // caller can feed both into the actual confirmation decision. Declared
  // before confirmDialog (2026-09-25) because confirmDialog's own detach
  // recovery now needs it too -- both are plain const closures never called
  // until moveToTrash's body runs further down, so this ordering is only
  // about readability, not correctness (nothing here executes at
  // declaration time either way).
  const settled = async () => {
    const deadline = Date.now() + (FAST_DELAYS ? 50 : 12000);
    while (Date.now() < deadline) {
      await pollDelay();
      const toastShown = await page.locator('text=/moved to (trash|bin)/i').first().isVisible().catch(() => false);
      if (toastShown) return { toastShown: true, panelChanged: false };
      const now = await readPanelText(page);
      const panelChanged = (Boolean(now) && now !== panelTextBefore) || (!now && Boolean(panelTextBefore));
      if (panelChanged) return { toastShown: false, panelChanged: true };
    }
    return { toastShown: false, panelChanged: false };
  };

  // LIVE FINDING 2026-09-25: `confirm.click()` with NO explicit timeout uses
  // Playwright's 30s default -- a real run hung there for the full 30s then
  // threw "element was detached from the DOM, retrying" straight out of
  // moveToTrash, uncaught, which (via walkTimeline's old no-catch design)
  // killed the ENTIRE walk and, through runTimelineWalk's catch-all, wrongly
  // marked all 102 OTHER still-queued jobs 'error' too -- none of them had
  // anything to do with this one photo's click failing.
  //
  // A detach mid-click has two genuinely different causes with an IDENTICAL
  // symptom: (a) the button re-rendered/repositioned and a fresh
  // resolve+click will succeed, or (b) the FIRST click actually WORKED and
  // Google's own dialog-close animation is what detached the button out from
  // under the click handler -- retrying a click on a dialog that's already
  // gone because the trash already happened can only fail again, and forcing
  // 3 more failed attempts before ever checking would just delay reaching
  // the truth by ~3x this function's own timeout. So: on a failed click,
  // check the CHEAP signal first (is the button still even there) before
  // deciding which cause this is -- gone-with-real-photo-movement is (b),
  // treated as confirmed; anything else re-resolves and retries as (a).
  //
  // `confirmDialog` must NEVER let a click failure escape as a thrown
  // exception (see moveToTrash's own header: "Returns true only if the
  // deletion was CONFIRMED" -- false is the correct way to report "I
  // couldn't confirm this", not a throw) -- EXCEPT a genuine page-closed/CDP-
  // gone failure (isPageClosedError), which is not a per-photo click quirk
  // at all and must propagate all the way up so runTimelineWalk's own
  // isPageClosedError branch (not the per-photo needs_review path
  // walkTimeline's exception wrapper otherwise takes) can handle it.
  const CONFIRM_CLICK_TIMEOUT_MS = FAST_DELAYS ? 20 : 4000; // short + explicit, never Playwright's 30s default
  const CONFIRM_CLICK_RETRIES = 3;
  const confirmDialog = async () => {
    let confirm = await waitForConfirmButton();
    if (!confirm) return false;
    for (let attempt = 0; attempt < CONFIRM_CLICK_RETRIES; attempt++) {
      await stealthDelay(600, 1500); // pure mimicry, off unless --slow
      try {
        await confirm.click({ timeout: CONFIRM_CLICK_TIMEOUT_MS });
        return true;
      } catch (err) {
        if (isPageClosedError(page, err)) throw err; // never swallow a genuine infra failure -- see this block's header
        if (VERBOSE) {
          console.log(`    trash: confirm click failed (attempt ${attempt + 1}/${CONFIRM_CLICK_RETRIES}): ${err.message || err}`);
        }
        const stillThere = await confirm.isVisible().catch(() => false);
        if (!stillThere) {
          // The button is genuinely gone -- either the dialog closed because
          // the click WORKED (cause b above) or it closed for some other
          // reason entirely. `settled()`'s own toast/panel signals are the
          // only evidence that actually distinguishes those, exactly the
          // same signals isTrashConfirmed already requires alongside
          // dialogConfirmed for the caller's final decision.
          const outcome = await settled();
          if (outcome.toastShown || outcome.panelChanged) return true;
          return false; // gone with no evidence of a real trash -- don't guess
        }
        confirm = await waitForConfirmButton(); // re-resolve -- the OLD locator reference is stale once its element detached
        if (!confirm) return false;
      }
    }
    return false;
  };

  // SAFETY GUARD (2026-09-25, round 10) -- see this function's own header
  // for the live evidence (37 "trashed" jobs still live in the library).
  // Re-verify we are STILL looking at the EXACT photo that matched,
  // immediately before any action that could trash something. A no-op
  // (always true) when the caller doesn't bind matchedUrl -- opt-in, not a
  // behavior change for a caller that hasn't been updated.
  const stillOnMatchedPhoto = async () => {
    if (matchedUrl == null) return true;
    const currentUrl = page.url();
    if (currentUrl !== matchedUrl) {
      loud(
        `[trash] SAFETY: viewer moved before trashing -- matched at ${matchedUrl}, now at ${currentUrl} -- refusing to trash, re-reading current photo instead`
      );
      return false;
    }
    if (expectedFilename != null) {
      const currentFilename = parsePanelText(await readPanelText(page)).filename;
      if (currentFilename !== expectedFilename) {
        loud(
          `[trash] SAFETY: panel filename changed before trashing -- matched "${expectedFilename}", now reads "${currentFilename ?? '(none)'}" -- refusing to trash, re-reading current photo instead`
        );
        return false;
      }
    }
    return true;
  };

  if (!(await stillOnMatchedPhoto())) return { confirmed: false, guardFailed: true, verifiedByUrl: false };

  await stealthDelay(500, 2000); // pure mimicry, off unless --slow
  // Live finding 2026-09-23: a run's '#' presses sometimes never showed the
  // confirm dialog at all ("confirmation dialog: not shown"), immediately
  // preceding the SAME run's viewer losing keyboard focus entirely
  // (ArrowRight producing no advance, activeElement=BODY) -- both point at
  // the SAME root cause, focus having drifted off the viewer by the time
  // this runs. See focusViewerCenter's own header for the full story.
  await focusViewerCenter(page);
  if (VERBOSE) console.log("    trash: pressing '#'");
  await page.keyboard.press('#');
  // Sticky across both attempts below: once EITHER path (the '#' shortcut or
  // the toolbar-click fallback) actually shows and clicks the confirm
  // dialog, that fact must not be lost even if the OTHER path's dialog
  // attempt later comes back empty (e.g. the fallback fires after the photo
  // is already gone, so its own confirmDialog() naturally finds nothing).
  let dialogConfirmed = await confirmDialog();
  if (VERBOSE) console.log(`    trash: confirmation dialog ${dialogConfirmed ? 'accepted' : 'not shown'}`);
  if (dialogConfirmed) {
    const outcome = await settled();
    if (isTrashConfirmed({ dialogConfirmed, ...outcome })) {
      return verifyByUrl ? await verifyTrashByUrl(page, matchedUrl, verifyUrl) : { confirmed: true, guardFailed: false, verifiedByUrl: false };
    }
  }

  // Fallback: only now, with no dialog scrim in the way, try the control.
  // Same rule applies here -- clicking the control is not itself a trash,
  // only its own confirm dialog appearing and being clicked counts.
  //
  // SAFETY GUARD, again (round 10): the viewer can ALSO move in the gap
  // between the '#' attempt above and this fallback -- same re-check, same
  // refusal, before ever touching the toolbar control.
  if (!(await stillOnMatchedPhoto())) return { confirmed: false, guardFailed: true, verifiedByUrl: false };

  const candidates = await page.locator(TRASH_SELECTOR).all();
  for (const candidate of candidates) {
    if (await candidate.isVisible().catch(() => false)) {
      if (VERBOSE) console.log('    trash: falling back to clicking the visible control');
      await candidate.click();
      if (await confirmDialog()) dialogConfirmed = true;
      break;
    }
  }
  // No confirm dialog on EITHER path -- refuse regardless of any panel/toast
  // signal. This is exactly the B4D8DDA7... false positive: a panel text
  // change with no dialog ever shown must never read as confirmed.
  if (!dialogConfirmed) return { confirmed: false, guardFailed: false, verifiedByUrl: false };
  const outcome = await settled();
  if (!isTrashConfirmed({ dialogConfirmed, ...outcome })) return { confirmed: false, guardFailed: false, verifiedByUrl: false };
  return verifyByUrl ? await verifyTrashByUrl(page, matchedUrl, verifyUrl) : { confirmed: true, guardFailed: false, verifiedByUrl: false };
}

/**
 * FINAL, authoritative confirmation that a trash actually took (round 10,
 * 2026-09-25) -- see moveToTrash's own header for the live evidence this
 * replaces the toast/panel-change heuristic for. Navigates (a fresh load)
 * to the exact `matchedUrl` and checks for the trash-state banner Google
 * shows on an already-trashed photo ("30 days left until permanently
 * deleted", live-verified 2026-09-25 by manually trashing and reloading the
 * exact URL), or that the URL redirects under `/trash/`.
 *
 * Deliberately NOT applied unconditionally to every walk (moveToTrash's
 * `verifyByUrl` is opt-in, not the default) -- this navigation abandons
 * whatever browsing context the caller was in (a date's search results, for
 * walkPhotoView/walkGrid) with no reliable way back into it, which would
 * break the REST of that date's walk. The timeline walk and the revisit
 * pass don't have that problem: both already navigate freely by URL
 * (resumeTimelineAtTime, page.goto() per revisit URL), so this fits their
 * existing model instead of fighting it.
 *
 * A goto() failure here (timeout, etc.) is treated as NOT verified rather
 * than thrown -- see this round's own `revisitUnreadable` precedent
 * (a goto failure must never crash the caller) -- except a genuine
 * isPageClosedError, which still propagates.
 */
async function verifyTrashByUrl(page, matchedUrl, reloadUrl = matchedUrl) {
  // `reloadUrl` is what gets re-opened to look for the banner; it defaults to
  // matchedUrl. The replace flow overrides it because a search-scoped viewer
  // URL (/search/<token>/photo/<id>) answers "Photo not found" once the item is
  // trashed (measured live 2026-10-16) while the plain /photo/<id> form shows
  // the "N days left until permanently deleted" banner.
  if (matchedUrl == null) {
    // No URL to verify against -- caller opted into verifyByUrl without
    // binding matchedUrl, which is a caller bug, not a "trust it" case; but
    // refusing outright here would be a silent behavior trap for a caller
    // that's ALSO not passing the guard fields, so this falls back to the
    // pre-round-10 toast/panel-heuristic trust instead of ever reaching
    // here in practice (every verifyByUrl:true call site in this file binds
    // matchedUrl -- see confirmAndTrash's own callers).
    return { confirmed: true, guardFailed: false, verifiedByUrl: false };
  }
  // LOAD-BEARING WAIT before navigating. Live 2026-10-02 (March reconcile):
  // settled() accepts a panel re-render as success, which happens the moment
  // the dialog closes -- before Google's trash RPC completes -- and the
  // immediate goto() below then aborted that RPC. Result: all 39 confirmed
  // photos recorded needs_review; 31 had trashed anyway, 8 stayed live. The
  // "Moved to trash" toast only shows once the RPC has returned, so wait for
  // it (best effort: a missed toast still falls through to the reload check).
  const toast = page.locator('text=/moved to (trash|bin)/i').first();
  const toastDeadline = Date.now() + (FAST_DELAYS ? 20 : 8000);
  while (Date.now() < toastDeadline && !(await toast.isVisible().catch(() => false))) {
    await sleep(FAST_DELAYS ? 1 : 250);
  }
  // Up to 3 reloads, each polling ~5s for the banner: goto() resolves at
  // domcontentloaded, before the banner renders, and a trash committed just
  // after a load never shows on that load.
  const banner = page.locator('text=/until permanently deleted/i').first();
  let bannerVisible = false;
  for (let attempt = 0; attempt < 3 && !bannerVisible; attempt++) {
    try {
      await page.goto(reloadUrl, { waitUntil: 'domcontentloaded', timeout: 60000 });
    } catch (err) {
      if (isPageClosedError(page, err)) throw err;
      loud(`[trash] SAFETY: could not reload ${reloadUrl} to verify the trash -- ${err.message || err} -- treating as NOT verified`);
      return { confirmed: false, guardFailed: false, verifiedByUrl: false };
    }
    if (/\/trash\//i.test(page.url())) break;
    const deadline = Date.now() + (FAST_DELAYS ? 20 : 5000);
    while (!bannerVisible && Date.now() < deadline) {
      bannerVisible = await banner.isVisible().catch(() => false);
      if (!bannerVisible) await sleep(FAST_DELAYS ? 1 : 500);
    }
  }
  const redirectedToTrash = /\/trash\//i.test(page.url());
  const verifiedByUrl = bannerVisible || redirectedToTrash;
  if (!verifiedByUrl) {
    loud(`[trash] SAFETY: reloaded ${reloadUrl} and found NO trash-state banner -- the photo may still be live in the library. Not recording as trashed.`);
  }
  return { confirmed: verifiedByUrl, guardFailed: false, verifiedByUrl };
}


/**
 * Shared by the aria fast path and the exhaustive walk below: the currently
 * open photo's panel has just been read and parsed, and (by exact filename --
 * lib/matcher.mjs's findMatchingJob, already checked by the caller) confirmed
 * to be `job`'s photo. Live only, trashes it and records
 * the outcome on the queue; dry-run only logs. This is the ONLY place that
 * ever calls moveToTrash -- whether the tile got opened via the aria
 * pre-filter or the exhaustive walk makes no difference to how a match gets
 * confirmed or trashed.
 */
/**
 * `isDuplicateCopy` (added for Oliver's real duplicate library items -- a
 * photo downloaded to his phone and then separately re-uploaded by a backup
 * tool gives Google Photos two distinct items with the same filename+dims,
 * same search date): true when `job` was ALREADY confirmed+trashed once
 * earlier in this same date's walk (tracked by the caller's `matchedJobs`
 * set) and this is a further copy of it, found at a DIFFERENT tile. The
 * "never guess" rule is unchanged either way -- the caller only reaches here
 * after findMatchingJob already confirmed this exact job's filename against
 * the parsed panel, whether that job came from `remaining` (first copy) or
 * `matchedJobs` (a further one).
 *
 * A duplicate trash must NOT overwrite the first copy's `comparison`/
 * `attempts` bookkeeping (that recorded the confirmation that made the job
 * 'trashed' in the first place) -- it only advances `copiesTrashed`, which
 * schema-old jobs implicitly read as 1 (see queue.mjs; the field is purely
 * additive, so the iOS app and queue-server.mjs's JSON responses are
 * unaffected by its absence on older records).
 *
 * Returns whether the trash was CONFIRMED (false for dry-run, which never
 * attempts one) -- callers use this, not a panel-text diff, to know whether
 * the view has moved on. A confirmed trash always removes the current photo
 * from the results, so the view HAS moved on (to whatever's next, or closed
 * if it was the day's last) even when the new panel's text happens to be
 * byte-identical to what was just trashed -- exactly the duplicate-copy case
 * this exists for (two items with the same filename/dims/camera info render
 * the same panel text). A text diff genuinely cannot tell that apart from
 * "never moved"; the confirmation itself is the only reliable signal.
 */
/**
 * `matchOptions` (round 10, 2026-09-25): `{ matchedUrl, verifyByUrl }` --
 * see moveToTrash's own header for the full live evidence and the two
 * independent defenses these enable. `matchedUrl` should be page.url()
 * captured at the EXACT moment the panel read that produced `job`'s match
 * happened (by every caller in this file, that's simply "right now", since
 * the match decision and this call happen synchronously back to back with
 * no intervening await) -- moveToTrash re-checks it immediately before ANY
 * trash action, refusing rather than guessing if the viewer has moved on.
 *
 * Returns `{ confirmed, guardFailed }` -- BREAKING CHANGE from the old bare
 * boolean (round 10): `guardFailed: true` means moveToTrash refused to even
 * ATTEMPT a trash (the safety guard tripped) -- the queue is NOT touched at
 * all in that case (job stays 'queued' for a later pass with a fresh read,
 * never silently marked needs_review over what might just be stale timing,
 * not a real problem with the job). Every caller in this file was updated
 * to destructure this shape; a caller reading `confirmAndTrash(...)` as a
 * plain boolean now gets an always-truthy object instead of a real signal
 * -- caught by running the full suite after the rewrite, not by inspection.
 */
async function confirmAndTrash(page, job, parsed, text, query, queue, dryRun, isDuplicateCopy = false, matchOptions = {}) {
  const { matchedUrl = null, verifyByUrl = false, verifyUrl = matchedUrl } = matchOptions;
  if (dryRun) {
    console.log(`[dry-run WOULD TRASH${isDuplicateCopy ? ' duplicate copy of' : ''}] ${job.filename} (search ${query})`);
    return { confirmed: false, guardFailed: false };
  }
  const { confirmed, guardFailed } = await moveToTrash(page, text, { matchedUrl, expectedFilename: parsed.filename, verifyByUrl, verifyUrl });
  if (guardFailed) {
    // The safety guard refused to even attempt this -- see moveToTrash's
    // own loud log for why. Nothing was learned about `job` one way or the
    // other, so nothing is written to the queue at all; the caller re-reads
    // whatever is CURRENTLY showing and reprocesses it fresh.
    return { confirmed: false, guardFailed: true };
  }
  const urlSuffix = matchedUrl ? ` url=${matchedUrl}` : ''; // round 10: log on every [trashed] line so an audit can cross-check
  if (isDuplicateCopy) {
    if (confirmed) {
      // Read the job's CURRENT persisted state (not the possibly-stale `job`
      // reference the caller is holding) so a second or third copy in the
      // same walk still increments from the real count, not from 1 every
      // time.
      const current = queue.getById(job.id);
      const copiesTrashed = (current.copiesTrashed ?? 1) + 1;
      queue.update(job.id, { copiesTrashed });
      console.log(`[trashed] ${job.filename}: duplicate copy #${copiesTrashed} (search ${query})${urlSuffix}`);
    } else {
      // Do NOT downgrade status: the job is genuinely 'trashed' already from
      // its first copy. Surface the unconfirmed duplicate via `error` alone
      // so a human can check Google Photos for a stray copy, without
      // rewriting a real deletion back to needs_review.
      queue.update(job.id, { error: `a duplicate copy matched but its trash action was not confirmed (search ${query})` });
      console.log(`[needs_review] ${job.filename}: duplicate matched but trash not confirmed (search ${query})`);
    }
    return { confirmed, guardFailed: false };
  }
  const comparison = { searchDate: query, matchedFilename: parsed.filename, pixelWidth: parsed.pixelWidth, pixelHeight: parsed.pixelHeight };
  if (confirmed) {
    queue.update(job.id, { status: 'trashed', comparison, copiesTrashed: 1, attempts: job.attempts + 1 });
    console.log(`[trashed] ${job.filename} (search ${query})${urlSuffix}`);
  } else {
    // Matched the right photo but could not prove the trash took (round 10:
    // now includes "the dialog was clicked but the URL-reload afterward
    // showed no trash-state banner" -- see verifyTrashByUrl). Leave it for
    // a human rather than recording a deletion that may not have happened.
    queue.update(job.id, {
      status: 'needs_review',
      comparison,
      error: verifyByUrl ? 'trash not verified by URL' : 'matched but trash action not confirmed',
      attempts: job.attempts + 1,
    });
    console.log(`[needs_review] ${job.filename}: ${verifyByUrl ? 'trash not verified by URL' : 'matched but trash not confirmed'} (search ${query})`);
  }
  return { confirmed, guardFailed: false };
}

/**
 * Bounded attempt to get INTO the photo view, starting from `candidateTile`
 * (the first tile a caller already collected -- for walkPhotoView, the
 * date's first tile captured by processDateGroup BEFORE the aria phase's
 * own pre-scroll runs; for walkTimeline (2026-09-22), the timeline's
 * newest tile). `collectFn`/`resultSelector` let each walk supply its own
 * "collect visible tiles" function and selector (collectResultTiles/
 * RESULT_LINK_SELECTOR by default for date search; collectTimelineTiles/
 * TIMELINE_TILE_SELECTOR for the timeline) while sharing everything else.
 * A held tile reference can go stale the same way any tile locator can (the
 * aria phase trashed it, or the grid re-rendered under us) -- openTile()
 * throws StaleTileError exactly as it does everywhere else it's called.
 * Re-collect fresh and retry rather than giving up over one stale
 * reference; MAX_TILE_OPEN_RETRIES bounds it so a genuinely broken run
 * can't loop forever. Returns the tile actually opened, or null if nothing
 * could be opened at all.
 */
async function openFirstTile(page, candidateTile, { collectFn = collectResultTiles, resultSelector = RESULT_LINK_SELECTOR } = {}) {
  let tile = candidateTile;
  for (let attempt = 0; attempt < MAX_TILE_OPEN_RETRIES; attempt++) {
    if (!tile) {
      const fresh = await collectFn(page);
      tile = fresh[0] ?? null;
    }
    if (!tile) return null; // nothing left to open at all
    try {
      await openTile(page, tile, resultSelector);
      return tile;
    } catch (err) {
      if (!(err instanceof StaleTileError)) throw err;
      tile = null; // force a fresh re-collect on the next attempt
    }
  }
  return null;
}

/**
 * Poll readPanelText() until it differs from `previousText`, or give up
 * after a real (if short) timeout. This is the ONLY way the traversal below
 * can tell "moved to the next photo" from "there is no next photo" --
 * ArrowRight is a keypress with no return value, and per the module header,
 * advancement must be confirmed by PANEL CONTENT changing, never by the
 * keypress merely resolving. An unchanged panel after the deadline means the
 * end of the day's results -- a normal, expected outcome -- so this returns
 * null rather than throwing (contrast openInfoPanelOnce, whose timeout IS a
 * genuine UI-drift error: the panel not opening AT ALL is never expected).
 */
/**
 * Drop focus before sending a photo-view shortcut.
 *
 * Measured live 2026-09-01: after opening a photo and its info panel, focus
 * sits on whichever control was last interacted with -- observed as
 * BUTTON[Open info] and A[Back to search]. Those swallow ArrowRight, so the
 * traversal advanced zero photos and every date reported EXHAUSTED after one.
 * Blurring lets the key reach the document, where Google's own handler picks
 * it up.
 */
async function releaseFocus(page) {
  await page
    .evaluate(() => {
      const el = document.activeElement;
      if (el && typeof el.blur === 'function' && el !== document.body) el.blur();
    })
    .catch(() => {});
}

async function waitForPanelChange(page, previousText) {
  const deadline = Date.now() + (FAST_DELAYS ? 30 : 8000);
  while (Date.now() < deadline) {
    await pollDelay();
    const text = await readPanelText(page);
    if (text && text !== previousText) return text;
  }
  return null;
}

/**
 * Advance the open photo view to the NEXT photo in whatever sequence is
 * currently open (a date's search results for walkPhotoView, or the main
 * library for walkTimeline, 2026-09-22) and return its panel text -- or
 * null if genuinely at the end of the sequence, or if advancing failed
 * outright (those two cases are indistinguishable from here; see below).
 *
 * EXTRACTED 2026-09-22 from walkPhotoView (previously the only caller) so
 * walkTimeline could reuse it rather than reimplement it -- this is the
 * single most hard-won piece of either walk (see the module header's "5
 * distinct reasons" the old grid-return design died, and the "64 advance
 * did not register" events from a live run): ArrowRight does not always
 * register, even with focus correctly released and the next-photo control
 * present -- the SAME date walked 7 photos on one run and 1 on the next
 * with identical code. A timeout therefore cannot be read as "end of the
 * sequence" (that inference is what silently abandoned most of a date
 * before this fix) -- retry the press, and treat the ABSENCE of the
 * next-photo control as the authoritative end-of-sequence signal instead
 * of a timeout. Prefer CLICKING the next-photo control (picking the
 * genuinely visible match out of its several same-labelled elements -- the
 * same hidden-duplicate trap that made the trash button silently do
 * nothing) over the key, which is kept only as a fallback when no visible
 * control is found.
 *
 * `logPrefix` is purely cosmetic (VERBOSE logging), letting each caller
 * label its own step count ("[photo N]" / "[timeline photo N]").
 */
async function advancePhotoView(page, currentText, logPrefix = '') {
  let next = null;
  for (let attempt = 0; attempt < ARROW_RETRIES && next == null; attempt++) {
    const candidates = await page.locator(NEXT_PHOTO_SELECTOR).all();
    let clicked = false;
    for (const candidate of candidates) {
      if (await candidate.isVisible().catch(() => false)) {
        await candidate.click().catch(() => {});
        clicked = true;
        break;
      }
    }
    if (!clicked) {
      await releaseFocus(page);
      await page.keyboard.press('ArrowRight');
    }
    next = await waitForPanelChange(page, currentText);
    if (next != null) break;
    if (candidates.length === 0) break; // genuinely the last photo of the sequence
    if (VERBOSE) {
      console.log(`  ${logPrefix} advance did not register via ${clicked ? 'click' : 'ArrowRight'}, retrying (${attempt + 1}/${ARROW_RETRIES})`);
    }
  }
  if (next == null && VERBOSE) {
    // Either genuinely the last photo of the sequence, or ArrowRight did not
    // take (e.g. focus sitting somewhere that swallows it). Those look
    // identical from here, so say so rather than silently calling it done.
    const focus = await page
      .evaluate(() => {
        const a = document.activeElement;
        return a ? `${a.tagName}[${(a.getAttribute('aria-label') || a.className || '').toString().slice(0, 40)}]` : 'none';
      })
      .catch(() => 'unknown');
    console.log(`  ${logPrefix} ArrowRight produced no panel change (end of sequence, or the key was swallowed). activeElement=${focus}`);
  }
  return next;
}

/**
 * The exhaustive fallback (REWRITTEN 2026-09-01, see module header for the
 * five live failures that killed the old grid-return design). Opens the
 * date's first tile ONCE, opens the info panel ONCE, then steps forward with
 * ArrowRight -- never returning to the results grid mid-date -- reading and
 * confirming the panel at each stop until every job is matched, the panel
 * stops changing (genuinely reached the end of the day), or
 * MAX_STEPS_PER_DATE is hit.
 *
 * `dateFirstTile` is the tile processDateGroup captured from the very FIRST
 * collectResultTiles() call, before the aria phase's own pre-scroll could
 * run the mounted window past it -- so this never depends on where the grid
 * happens to be scrolled to when the aria phase hands off.
 *
 * `matchedJobs` (added for Oliver's real duplicate library items -- see
 * confirmAndTrash's header): jobs already confirmed+trashed once earlier in
 * THIS date's search (by the aria phase, or by an earlier photo in this same
 * walk), shared by reference with the caller so it also picks up whatever
 * this walk itself matches. A duplicate copy of one of these can appear
 * ANYWHERE in the rest of the day's order -- there is no way to know it
 * won't -- so once anything has matched, the walk no longer stops the moment
 * `remaining` empties; it keeps stepping to the genuine end of the day (the
 * "no next photo" signal) or MAX_STEPS_PER_DATE, checking every subsequent
 * photo against matchedJobs too. Only when NEITHER remaining nor matchedJobs
 * has anything left to check is there truly nothing this walk can still find.
 */
async function walkPhotoView(page, dateFirstTile, unmatchedJobs, query, queue, dryRun, matchedJobs = new Set()) {
  let remaining = unmatchedJobs;
  if (remaining.length === 0 && matchedJobs.size === 0) return { stillUnmatched: remaining };

  const tile = await openFirstTile(page, dateFirstTile);
  if (!tile) {
    // Nothing openable at all -- e.g. the aria phase's own trashes consumed
    // every tile this date ever had. Not a bug, just nothing left to walk.
    console.log(`[date ${query}] EXHAUSTED: 0 photo(s) visited (nothing left to open), ${remaining.length} job(s) still unmatched`);
    return { stillUnmatched: remaining };
  }

  // Opened ONCE for the whole date -- the panel is sticky and stays open as
  // ArrowRight steps through the rest of the day (see openInfoPanelOnce's
  // header and the module header). Never called again per-photo below:
  // pressing "i" while it's already open CLOSES it.
  await openInfoPanelOnce(page);

  let steps = 0;
  let boundHit = false;
  let text = await readPanelText(page);

  // See matchedJobs' header above: once anything has matched, a duplicate of
  // it could be anywhere later in the day, so the loop no longer stops just
  // because `remaining` emptied -- only when there's truly nothing left
  // either unmatched or worth re-checking for a further copy.
  while (remaining.length > 0 || matchedJobs.size > 0) {
    if (steps >= MAX_STEPS_PER_DATE) {
      boundHit = true;
      break;
    }
    steps += 1;

    const parsed = parsePanelText(text);
    if (VERBOSE) {
      console.log(
        `  [photo ${steps}] filename=${parsed.filename ?? '(none)'} ` +
          `dims=${parsed.pixelWidth ?? '?'}x${parsed.pixelHeight ?? '?'}` +
          (parsed.filename ? '' : ` rawLen=${(text || '').length} raw="${(text || '').slice(0, 100)}"`)
      );
    }
    // Check this photo against unmatched jobs AND jobs already matched
    // earlier this date -- a hit against the latter is a further copy of a
    // job we've already confirmed once (findMatchingJob still requires the
    // filename to agree exactly; "already matched" only widens WHICH jobs we
    // compare against, never how a match is confirmed).
    const candidateJobs = matchedJobs.size > 0 ? [...remaining, ...matchedJobs] : remaining;
    const job = findMatchingJob(candidateJobs, parsed);
    let advancedByDelete = false;

    if (job) {
      const isDuplicateCopy = matchedJobs.has(job);
      const matchedUrl = page.url(); // round 10 SAFETY: bound to the EXACT photo this match read, re-checked by moveToTrash right before any trash action
      const { confirmed, guardFailed } = await confirmAndTrash(page, job, parsed, text, query, queue, dryRun, isDuplicateCopy, { matchedUrl });
      if (guardFailed) {
        // Viewer/panel moved before we could trash -- job untouched, re-read
        // whatever is CURRENTLY showing and reprocess it fresh next
        // iteration (see moveToTrash's own loud log for the mismatch).
        text = await readPanelText(page);
        continue;
      }
      if (!isDuplicateCopy) {
        remaining = remaining.filter((j) => j !== job);
        matchedJobs.add(job);
      }
      if (!dryRun) {
        const afterTrash = await readPanelText(page);
        if (confirmed) {
          // A CONFIRMED trash always removes the current photo from the
          // results -- the view HAS moved on (to whatever's next, or closed
          // if this was the day's last photo), which is settled fact once
          // confirmAndTrash reports it, not something to re-derive from a
          // text diff. Diffing would fail exactly for a duplicate copy
          // (2026-09-12 finding): two items with the same filename/dims/
          // camera info render BYTE-IDENTICAL panel text, so
          // `afterTrash !== text` reads false even though the view is now
          // showing a genuinely different (duplicate) photo -- which used to
          // make the walk try to ArrowRight past it instead of examining it,
          // silently skipping the very duplicate this feature exists to
          // catch. Always take the fresh read, whether or not it looks
          // different from `text`.
          text = afterTrash;
          advancedByDelete = true;
        } else if (afterTrash && afterTrash !== text) {
          // Trash was not confirmed (rare), but the panel moved anyway --
          // same handling this branch always had.
          text = afterTrash;
          advancedByDelete = true;
        }
      }
    }

    if (!advancedByDelete) {
      const next = await advancePhotoView(page, text, `[photo ${steps}]`);
      if (next == null) break; // genuinely the last photo of the day, or ArrowRight did not take
      text = next;
    }
  }

  if (remaining.length > 0) {
    if (boundHit) {
      console.log(`[date ${query}] ABANDONED: MAX_STEPS_PER_DATE (${MAX_STEPS_PER_DATE}) reached, ${remaining.length} job(s) still unmatched`);
    } else {
      console.log(`[date ${query}] EXHAUSTED: ${steps} photo(s) visited, ${remaining.length} job(s) still unmatched`);
    }
  }

  return { stillUnmatched: remaining };
}

/**
 * GRID-BASED exhaustive walk -- the `--walk=grid` strategy, RECOVERED FROM
 * HISTORY 2026-09-01 (commit "Replace the grid-return exhaustive walk with
 * in-photo-view traversal") rather than rewritten, because it carried
 * several hard-won fixes worth keeping intact: a cumulative `seen` set
 * judged on new LABELS (never tile counts, since the grid is virtualized and
 * a windowed swap can hold the on-screen count flat while the tiles
 * underneath move on entirely), a scroll budget separate from the aria fast
 * path's own pre-scroll budget, `visited.add` only after a tile genuinely
 * opens, and bounded per-tile retries ending in an explicit `unreachable`
 * record so EXHAUSTED can mean "every seen label was visited or explicitly
 * given up on" and nothing was silently skipped.
 *
 * It was retired in favour of walkPhotoView after topping out at 2/27 tiles
 * live -- but its actual root cause (closeAnyOpenPhoto pressing Escape
 * TWICE, which the second time leaves the search results entirely rather
 * than returning to the grid) was found and fixed in a LATER commit, after
 * this walk was already deleted, so the fix was never tested against it (see
 * the module header). closeAnyOpenPhoto below is that already-corrected,
 * shared function -- not recovered from history -- so this run is the first
 * time the grid walk has ever run with it.
 *
 * Opens each tile directly from the results grid via its identity-scoped
 * locator (openTile/tileLocatorFor), reads + parses the panel
 * (openInfoPanelOnce/readPanelText/parsePanelText), confirms + trashes a
 * match through the same confirmAndTrash all strategies share, then returns
 * to the grid (closeAnyOpenPhoto) before opening the next tile. Never steps
 * through the photo view with ArrowRight.
 *
 * `seen` is the SAME map processDateGroup's aria-phase pre-scroll already
 * populated -- both need one memory of "every tile this date has ever shown
 * us" because the grid is virtualized (collectResultTiles only ever returns
 * what's currently mounted). `tiles` is the latest on-screen snapshot to
 * resume scanning from.
 *
 * `matchedJobs`: same duplicate-hunting contract as walkPhotoView's (see its
 * header) -- jobs already confirmed+trashed once this date, shared by
 * reference so a further copy found at another tile still gets trashed
 * rather than silently skipped once its job is no longer "unmatched".
 */
async function walkGrid(page, seen, tiles, unmatchedJobs, query, queue, dryRun, matchedJobs = new Set()) {
  let remaining = unmatchedJobs;
  if (remaining.length === 0 && matchedJobs.size === 0) return { stillUnmatched: remaining };

  // Keyed by IDENTITY (tileIdentity: href, falling back to aria-label), NOT
  // aria-label alone -- 2026-09-12: two of Oliver's real duplicate library
  // items share an aria-label (same EXIF capture second), and this map/the
  // visited/unreachable/openAttempts bookkeeping below all need to treat
  // them as the two SEPARATE tiles they are, or the grid walk would mark
  // opening one as covering both and silently never visit the second. See
  // dedupeTilesByIdentity's header in matcher.mjs for the full case.
  const mergeSeen = (freshTiles) => {
    let addedNew = false;
    for (const t of freshTiles) {
      const key = tileIdentity(t);
      if (!seen.has(key)) {
        seen.set(key, t);
        addedNew = true;
      }
    }
    return addedNew;
  };

  const visited = new Set();
  // Tiles `seen` at some point but which never became actionable after
  // MAX_TILE_OPEN_RETRIES scroll+retry attempts. Tracked separately from
  // `visited` (opened and its panel read) so EXHAUSTED can mean what it says
  // -- every seen label accounted for -- rather than silently dropping a
  // tile the grid just wouldn't mount.
  const unreachable = new Set();
  const openAttempts = new Map(); // ariaLabel -> retry count so far
  let steps = 0;
  let boundHit = false;
  // SEPARATE budget from the aria phase's own pre-scroll loop (processDateGroup)
  // -- sharing one budget meant the pre-scroll could spend the whole thing
  // just loading the day, leaving this walk's very first "nothing on-screen"
  // check to break immediately with most of the date never reached.
  let walkScrollAttempts = 0;
  // Which direction the "no on-screen candidate" branch last made real
  // progress in -- alternated each time rather than always preferring the
  // same one, so a direction that just paid off doesn't keep re-covering the
  // same ground forever (a direction that always scrolls up first can walk
  // all the way back to the very first tile ever seen without ever giving a
  // down-scroll the chance to reveal the tile that would end the walk).
  let lastRecoveryDirection = null;

  // See matchedJobs' header above: keep scanning tiles for a duplicate copy
  // of an already-matched job even once `remaining` empties.
  while (remaining.length > 0 || matchedJobs.size > 0) {
    let tile = tiles.find((t) => !visited.has(tileIdentity(t)) && !unreachable.has(tileIdentity(t)));

    if (!tile) {
      // Nothing on-screen is both unvisited and not given up on. Before
      // concluding the date is exhausted, scroll (both directions -- see
      // scrollResultsUp's header for why down-only can't recover a tile the
      // window already moved past) and re-collect.
      if (walkScrollAttempts >= MAX_SCROLL_ATTEMPTS_PER_DATE) break;

      const tryDirection = async (direction) => {
        if (direction === 'down') await scrollResults(page);
        else await scrollResultsUp(page);
        const fresh = await collectResultTiles(page);
        // "Progress" covers BOTH senses scrolling can help: a genuinely NEW
        // label (down's case) OR an already-known label that's simply back
        // on-screen and still actionable (up's recovery case -- mergeSeen
        // alone would say "nothing new" for a tile already in `seen`).
        const newlySeen = mergeSeen(fresh);
        const recoveredKnown = fresh.some((t) => !visited.has(tileIdentity(t)) && !unreachable.has(tileIdentity(t)));
        return { fresh, progressed: newlySeen || recoveredKnown };
      };

      const preferred = lastRecoveryDirection === 'up' ? 'down' : 'up';
      let outcome = await tryDirection(preferred);
      let directionUsed = preferred;
      if (!outcome.progressed) {
        directionUsed = preferred === 'up' ? 'down' : 'up';
        outcome = await tryDirection(directionUsed);
      }

      tiles = outcome.fresh;
      if (outcome.progressed) {
        walkScrollAttempts = 0; // genuine progress -- keep scrolling as long as it keeps paying off
        lastRecoveryDirection = directionUsed;
      } else {
        walkScrollAttempts += 1;
      }
      continue; // re-check the freshly-collected/merged set for a candidate
    }

    if (steps >= MAX_STEPS_PER_DATE) {
      boundHit = true;
      break;
    }
    steps += 1;

    try {
      await openTile(page, tile);
    } catch (err) {
      if (err instanceof StaleTileError) {
        // A tile we KNOW exists (on-screen a moment ago) failed to open --
        // e.g. the grid re-virtualized it out between collecting and
        // clicking. Retry a bounded number of times, scrolling in between,
        // before giving up on THIS tile specifically. Deliberately does NOT
        // add the tile to `visited` on failure -- only a genuine open earns
        // that (see the comment above `visited.add` below).
        const attempts = (openAttempts.get(tileIdentity(tile)) ?? 0) + 1;
        openAttempts.set(tileIdentity(tile), attempts);
        if (attempts >= MAX_TILE_OPEN_RETRIES) {
          unreachable.add(tileIdentity(tile));
          console.log(
            `[date ${query}] UNREACHABLE: "${tile.ariaLabel}" never became actionable after ${attempts} attempt(s) — ` +
              'giving up on this tile, NOT counting it as walked'
          );
        } else {
          if (VERBOSE) console.log(`  [grid step ${steps}] ${err.message} — retry ${attempts}/${MAX_TILE_OPEN_RETRIES} after scrolling`);
          await scrollResults(page);
        }
        tiles = await collectResultTiles(page);
        mergeSeen(tiles);
        continue;
      }
      throw err;
    }

    // Only reaching here means the tile genuinely opened -- only NOW is it
    // safe to count it visited. Marking it visited any earlier (e.g. before
    // the openTile attempt) is the exact bug that let a date report
    // EXHAUSTED while most of it was never actually opened.
    visited.add(tileIdentity(tile));
    openAttempts.delete(tileIdentity(tile));
    walkScrollAttempts = 0; // opening a tile is progress too

    await openInfoPanelOnce(page);
    const text = await readPanelText(page);
    const parsed = parsePanelText(text);
    if (VERBOSE) {
      console.log(
        `  [grid step ${steps}] filename=${parsed.filename ?? '(none)'} ` +
          `dims=${parsed.pixelWidth ?? '?'}x${parsed.pixelHeight ?? '?'}` +
          (parsed.filename ? '' : ` rawLen=${(text || '').length} raw="${(text || '').slice(0, 120)}"`)
      );
    }
    // See walkPhotoView's identical candidateJobs comment -- widen the
    // candidate set to already-matched jobs too, so a duplicate copy at a
    // DIFFERENT tile still gets trashed instead of silently opened and
    // ignored once its job is no longer "unmatched".
    const candidateJobs = matchedJobs.size > 0 ? [...remaining, ...matchedJobs] : remaining;
    const job = findMatchingJob(candidateJobs, parsed);
    if (job) {
      const isDuplicateCopy = matchedJobs.has(job);
      const matchedUrl = page.url(); // round 10 SAFETY: see walkPhotoView's identical comment
      await confirmAndTrash(page, job, parsed, text, query, queue, dryRun, isDuplicateCopy, { matchedUrl });
      if (!isDuplicateCopy) {
        remaining = remaining.filter((j) => j !== job);
        matchedJobs.add(job);
      }
    }

    // Back to the grid -- the LIVE-CORRECTED closeAnyOpenPhoto (search box
    // visible AND trash control not visible, at most 2 Escape attempts). See
    // this function's header for why this is the first time the grid walk
    // has ever run against the fixed version.
    await closeAnyOpenPhoto(page);
    tiles = await collectResultTiles(page); // DOM re-renders on return to the grid
    mergeSeen(tiles);
  }

  if (remaining.length > 0) {
    // EXHAUSTED means every tile this walk ever saw (`seen`) has either been
    // opened (`visited`) or explicitly given up on (`unreachable`) -- never
    // silently skipped. `unwalked > 0` is the one case that would actually
    // contradict that invariant, reserved for MAX_STEPS_PER_DATE cutting the
    // walk off mid-day.
    const unwalked = seen.size - visited.size - unreachable.size;
    if (boundHit || unwalked > 0) {
      const why = boundHit
        ? `MAX_STEPS_PER_DATE (${MAX_STEPS_PER_DATE}) reached`
        : `${MAX_SCROLL_ATTEMPTS_PER_DATE} consecutive fruitless scroll(s)`;
      console.log(
        `[date ${query}] ABANDONED: ${why}, ${remaining.length} job(s) still unmatched` +
          (unwalked > 0 ? `, ${unwalked} seen tile(s) never reached` : '')
      );
    } else {
      const unreachableNote = unreachable.size > 0 ? `, ${unreachable.size} unreachable (see UNREACHABLE above)` : '';
      console.log(
        `[date ${query}] EXHAUSTED: ${visited.size} tile(s) opened${unreachableNote} of ${seen.size} seen, ${remaining.length} job(s) still unmatched`
      );
    }
  }

  return { stillUnmatched: remaining };
}


/**
 * Thrown when a date search came back empty AND a query that must have
 * results (the canary) came back empty too: Google Photos search is down, so
 * the empty day says nothing about the photo. Live 2026-10-25: after one good
 * search every later query answered "No results" while plain /photo/<id> URLs
 * still opened, and each job was written off as needs_review. This error ends
 * the run WITHOUT marking any job (they stay 'queued', autoDrainRetried
 * untouched) so a later run tries again.
 */
export class SearchOutageError extends Error {}

/** How many consecutive empty days one healthy canary check vouches for. */
export const CANARY_RECHECK_EVERY = 3;
const CANARY_MAX_CANDIDATES = 3;

/**
 * Per-run search-health state. The canary is a month-wide query ("September
 * 2026") for the months of the most recent TRASHED jobs: those photos were
 * matched in Google Photos by an earlier run, so their month had photos then
 * (several candidate months, because one photo alone being trashed could
 * empty a sparse month; any one non-empty result proves search works). The
 * check is cached across consecutive empty days (one healthy check covers
 * the next CANARY_RECHECK_EVERY - 1 of them; a search outage can start
 * mid-run, which is exactly the live case, so the cache is not kept
 * forever) and dropped as soon as a date returns tiles.
 */
export function createSearchHealth(queue) {
  // searchCache (direct walk only): date query text -> the tiles that search +
  // pre-scroll produced ([] for a CONFIRMED-empty day). See processDateGroup.
  return { queue, healthy: false, emptiesSinceCheck: 0, searchCache: new Map() };
}

/**
 * Real search submissions this process has made (every searchByQuery call:
 * date searches, their empty-result re-issues, canaries, reconcile scans).
 * Google Photos throttles search after roughly 20 queries (live 2026-10-25,
 * outage #2), so the run summary prints this to let volume be measured.
 */
let searchesSubmitted = 0;
export const getSearchCount = () => searchesSubmitted;

/**
 * Seconds-scale waits before the 1st and 2nd re-issue of an empty date search
 * (FAST_DELAYS: none). Measured basis: the flake these retries exist for (a
 * date answering 0 tiles minutes after a probe returned 5) is a render race
 * that clears within seconds, while a throttle lasts minutes and only the
 * canary can tell the two apart. Back-to-back re-issues (the old behaviour)
 * gave the race no time to clear and, under a throttle, tripled the query
 * volume in a burst. 10s then 30s lets a slow render finish yet keeps one
 * empty day under ~1 minute of extra wall clock. Guessed, not measured.
 */
const EMPTY_RETRY_SPACING_MS = [10_000, 30_000];

// Returns true when search is PROVEN healthy (canary had results, or a recent
// healthy check still covers this day), false when it could not be checked at
// all (no trashed job to build a canary from); throws SearchOutageError when
// the canary is empty too.
async function assertSearchWorks(page, health, dateStr) {
  if (health.healthy && health.emptiesSinceCheck < CANARY_RECHECK_EVERY - 1) {
    health.emptiesSinceCheck += 1;
    return true;
  }
  const months = [];
  const trashed = health.queue
    .loadAll()
    .filter((j) => j.status === 'trashed')
    .sort((a, b) => String(b.updatedAt).localeCompare(String(a.updatedAt)));
  for (const j of trashed) {
    const m = utcDateOf(j.creationDate).slice(0, 7);
    if (!months.includes(m)) months.push(m);
    if (months.length >= CANARY_MAX_CANDIDATES) break;
  }
  if (months.length === 0) {
    // Nothing known to have results (fresh queue): cannot tell outage from an
    // empty day, so the day is judged as before.
    console.log(`[canary] no trashed job to derive a canary query from — judging ${dateStr} as an empty day`);
    return false; // judged, NOT proven: the caller must not cache this empty
  }
  for (const m of months) {
    const q = monthSearchQuery(m);
    await searchByQuery(page, q);
    if ((await collectResultTiles(page)).length > 0) {
      console.log(`[canary] "${q}" has results — ${dateStr} is a genuinely empty day`);
      health.healthy = true;
      health.emptiesSinceCheck = 0;
      return true;
    }
    console.log(`[canary] "${q}" returned no results`);
  }
  health.healthy = false;
  throw new SearchOutageError(
    `Google Photos search returned nothing for ${dateStr} and for known-good canary queries ` +
      `(${months.map(monthSearchQuery).join(', ')}) — search is down, not an empty day; run aborted, jobs left queued`
  );
}

export async function processDateGroup(page, dateStr, unmatchedJobs, queue, { dryRun, walk = 'direct', visitedPhotoIds = new Set(), searchHealth = createSearchHealth(queue), readStats = { unreadable: 0 } }) {
  let remaining = [...unmatchedJobs];
  if (remaining.length === 0) return { stillUnmatched: remaining };

  // An empty result set is NOT reliable evidence that the date has no photos:
  // "August 3, 2026" returned 0 tiles during a full run, while a probe of the
  // exact same query minutes earlier returned 5. Treating that as "no results"
  // wrote three jobs off to needs_review for a date that demonstrably has
  // photos. Re-issue the search before believing an empty day.
  // Per-run search cache (direct walk only; the click/ArrowRight walks need the
  // live search page, a cached list gives them nothing to walk). The +/-1 day
  // attempts make adjacent date groups ask for the same date ("September 2" is
  // searched by the Sep 1, 2 and 3 groups); live 2026-10-25 a ~20-search run
  // was throttled into "No results" for every query, so a date is searched ONCE
  // per run and later groups reuse its tile list. Tiles hold their absolute
  // search-scoped hrefs, which stay valid after the page moves on.
  const queryText = formatSearchDate(dateStr);
  const cacheable = walk === 'direct';
  const cached = cacheable ? searchHealth.searchCache.get(queryText) : undefined;
  if (cached !== undefined && cached.length === 0) {
    // Only ever stored once the canary proved search healthy (below).
    console.log(`[search ${queryText}] cached confirmed-empty day — not searching again`);
    return { stillUnmatched: remaining };
  }

  let query = queryText;
  let tiles = [];
  if (cached === undefined) {
    query = await searchByDate(page, dateStr);
    tiles = await collectResultTiles(page);
    for (let attempt = 1; attempt <= EMPTY_SEARCH_RETRIES && tiles.length === 0; attempt++) {
      if (VERBOSE) console.log(`[search ${query}] 0 tiles — re-issuing the search (${attempt}/${EMPTY_SEARCH_RETRIES})`);
      await sleep(FAST_DELAYS ? 0 : EMPTY_RETRY_SPACING_MS[attempt - 1] ?? 30_000); // spaced, see EMPTY_RETRY_SPACING_MS
      query = await searchByDate(page, dateStr);
      tiles = await collectResultTiles(page);
    }
    if (VERBOSE) console.log(`[search ${query}] ${tiles.length} visible photo tile(s), exhaustive-fallback strategy: ${walk}`);
    if (tiles.length === 0) {
      const confirmed = await assertSearchWorks(page, searchHealth, dateStr);
      // An UNPROVEN empty (no canary available) is never cached as "empty": a
      // later group may legitimately search this date again.
      if (cacheable && confirmed) searchHealth.searchCache.set(queryText, []);
      console.log(`[search ${query}] no results after ${EMPTY_SEARCH_RETRIES + 1} attempt(s)`);
      return { stillUnmatched: remaining };
    }
    searchHealth.healthy = false; // search answered this time, but may fail on the next day: re-prove before trusting a later empty day
  } else {
    console.log(`[search ${queryText}] cached ${cached.length} tile(s) — not searching again`);
  }

  // Captured BEFORE the aria pre-scroll below runs, so the exhaustive
  // fallback always has a genuine "date's first tile" to start from even if
  // that pre-scroll later moves the mounted window well past it -- see
  // walkPhotoView's header. A plain reference, not re-derived from `seen`,
  // so its identity survives however `seen`/`tiles` get mutated below.
  const dateFirstTile = tiles[0];

  // `seen` is the aria fast path's OWN memory of "every tile this date has
  // ever shown us" (see mergeSeen below), needed because Google's result
  // grid is VIRTUALIZED -- collectResultTiles() only ever returns what's
  // currently mounted/on-screen. planAriaMatches() needs the FULL set to
  // judge ambiguity safely (a duplicate that hasn't loaded yet could be the
  // thing that makes a seemingly-unique match actually ambiguous), so the
  // pre-scroll below accumulates by LABEL SET, not by comparing on-screen
  // tile COUNTS -- a windowed swap can hold the count flat while the labels
  // underneath move on entirely, which is a correctness risk here (a missed
  // duplicate turns a genuinely ambiguous match into a FALSELY CONFIDENT
  // one), not just a coverage one. The exhaustive fallback below (walkPhoto-
  // View) needs none of this: it never re-collects or scrolls the grid at
  // all, see its header for why.
  const seen = new Map(); // identity (href, or aria-label as fallback) -> tile, first-seen copy
  // Jobs already confirmed+trashed once THIS date search -- shared across the
  // aria phase below and whichever exhaustive walk follows, so a duplicate
  // copy found later still gets trashed. See confirmAndTrash's/walkPhotoView's
  // matchedJobs comments for the full rationale.
  const matchedJobs = new Set();
  let scrollAttempts = 0;

  // Keyed by IDENTITY, not aria-label alone -- see collectResultTiles' and
  // dedupeTilesByIdentity's headers. planAriaMatches reads `[...seen.values()]`
  // below to decide ambiguity; if two of Oliver's real duplicate library
  // items (identical aria-label, distinct href) collapsed to one entry here,
  // planAriaMatches would see only 1 candidate and never notice the
  // collision -- which is exactly the 2026-09-12 gap this keys around.
  const mergeSeen = (freshTiles) => {
    let addedNew = false;
    for (const t of freshTiles) {
      const key = tileIdentity(t);
      if (!seen.has(key)) {
        seen.set(key, t);
        addedNew = true;
      }
    }
    return addedNew;
  };

  // --- CHANGE 1: aria fast path (unchanged -- verified live, matched 3/3
  // and 2/2 on real dates, filename-confirmed) -----------------------------
  // Predict which tiles are worth opening from the grid's own aria-labels
  // (capture time to the SECOND) before falling back to the exhaustive walk.
  if (cached !== undefined) {
    mergeSeen(cached); // the earlier search + pre-scroll already produced the full set
  } else {
    mergeSeen(tiles); // seed `seen` with whatever was on-screen before any pre-scroll happened
    while (scrollAttempts < MAX_SCROLL_ATTEMPTS_PER_DATE) {
      await scrollResults(page);
      scrollAttempts += 1;
      tiles = await collectResultTiles(page);
      if (!mergeSeen(tiles)) break; // scroll revealed no label we hadn't already seen -- fully loaded
    }
    if (cacheable) searchHealth.searchCache.set(queryText, [...seen.values()]);
  }

  const ariaPlan = planAriaMatches(remaining, [...seen.values()]);

  if (walk === 'direct') {
    // --walk=direct (2026-10-25): never click a tile or ArrowRight. LIVE
    // MEASUREMENT on 30 stuck jobs: all 22 that are really in Google Photos
    // were in that date's grid, matched by exact capture second, yet the
    // click path lost 8 to (1) aria-planned tiles "gone from the grid" (the
    // virtualized grid unmounts them after the pre-scroll; openTile needs a
    // mounted :visible element) and (2) the ArrowRight walk stopping after 1-5
    // photos ("advance did not register"). A goto() to the tile's own URL needs
    // neither. The aria plan only ORDERS the visits (planned tiles first);
    // every other seen tile follows, and the filename read decides each match.
    const ordered = [...(ariaPlan ? ariaPlan.values() : []), ...seen.values()];
    const urls = [];
    const queuedIdentities = new Set();
    for (const tile of ordered) {
      const identity = tileIdentity(tile);
      if (queuedIdentities.has(identity)) continue;
      queuedIdentities.add(identity);
      if (!tile.href) {
        console.log(`[search ${query}] tile "${tile.ariaLabel}" has no readable href — cannot visit it directly`);
        readStats.unreadable += 1; // an unvisited tile is an unread tile: it blocks a "not here" verdict like any other
        continue;
      }
      const url = `https://photos.google.com/${tile.href.replace(/^\.\//, '')}`;
      // Dedupe by photo id across the +/-1 day attempts of one group: an
      // adjacent date's search shows the same photo under another search token.
      const photoId = photoIdFromUrl(url);
      if (photoId != null) {
        if (visitedPhotoIds.has(photoId)) continue;
        visitedPhotoIds.add(photoId);
      }
      urls.push(url);
    }
    if (VERBOSE) console.log(`[search ${query}] direct walk: ${urls.length} tile URL(s) to visit, ${remaining.length} job(s) to find`);
    const result = await visitPhotoUrls(page, urls, remaining, queue, { dryRun, tag: 'direct', confirmLabel: query, huntDuplicates: true, searchScoped: true }); // Oliver's library holds real duplicate copies (IMG_2162 x2, 2026-10-25) -- visit the whole day so the second copy is trashed too
    readStats.unreadable += result.unreadableUrls.length;
    return { stillUnmatched: result.remaining };
  }

  if (ariaPlan) {
    if (VERBOSE) {
      console.log(`[search ${query}] aria fast path: ${ariaPlan.size}/${remaining.length} job(s) matched to a tile, opening only those`);
    }
    for (const [job, tile] of ariaPlan) {
      // Keep `seen` in sync for aria-considered tiles too -- it's a real,
      // known tile regardless of whether opening it below succeeds.
      mergeSeen([tile]);
      try {
        await openTile(page, tile);
      } catch (err) {
        if (err instanceof StaleTileError) {
          // Grid shifted under us since planAriaMatches ran. Don't guess --
          // leave this job for the exhaustive walk below, which starts fresh
          // from the date's first tile and will still reach it if it's there.
          if (VERBOSE) console.log(`  [aria] ${err.message} — leaving for the exhaustive walk`);
          continue;
        }
        throw err;
      }
      await openInfoPanelOnce(page);
      const text = await readPanelText(page);
      const parsed = parsePanelText(text);
      // The aria match only decided this tile was worth OPENING -- it never
      // authorises a trash by itself. If the panel's filename doesn't
      // confirm `job` (a coincidental offset hit, or the grid reordering
      // under us), leave the job in `remaining` for the exhaustive walk
      // rather than giving up on it.
      if (findMatchingJob(remaining, parsed) === job) {
        const matchedUrl = page.url(); // round 10 SAFETY: see walkPhotoView's identical comment
        const { guardFailed } = await confirmAndTrash(page, job, parsed, text, query, queue, dryRun, false, { matchedUrl });
        if (guardFailed) {
          // Viewer/panel moved before we could trash -- job untouched
          // (still in `remaining`), left for the exhaustive walk below to
          // find properly rather than guessing anything happened here.
          continue;
        }
        remaining = remaining.filter((j) => j !== job);
        // Remembered so that if the exhaustive walk below still has to run
        // (because some OTHER job on this date is unmatched), it keeps
        // checking every photo it visits against this job too -- a duplicate
        // copy of it can be sitting anywhere else in the day's results. See
        // confirmAndTrash's / walkPhotoView's matchedJobs comments. A date
        // fully resolved by the aria plan (remaining empties right below)
        // never reaches the walk at all, so a duplicate that shares this
        // job's exact predicted second (the identical-timestamp case
        // planAriaMatches' own ambiguity check is designed to catch) is the
        // one shape this still can't find -- see report.
        matchedJobs.add(job);
      } else if (VERBOSE) {
        console.log(
          `  [aria] predicted tile for ${job.filename} did not confirm by filename ` +
            `(got ${parsed.filename ?? '(none)'}) — leaving for the exhaustive walk`
        );
      }
      if (remaining.length === 0) break;
      await closeAnyOpenPhoto(page);
    }
    if (remaining.length === 0) return { stillUnmatched: remaining };
    // Only the grid walk needs a fresh on-screen snapshot to resume scanning
    // from (the DOM re-renders after trashing/closing) -- walkPhotoView below
    // never uses `tiles` at all, it starts from `dateFirstTile` instead.
    if (walk === 'grid') tiles = await collectResultTiles(page);
  }

  if (walk === 'grid') {
    // seed with everything already known from the aria phase above -- see
    // walkGrid's header for why it shares this map rather than starting over.
    mergeSeen(tiles);
    return await walkGrid(page, seen, tiles, remaining, query, queue, dryRun, matchedJobs);
  }

  // --- Exhaustive fallback: in-photo-view traversal (see walkPhotoView) --
  return await walkPhotoView(page, dateFirstTile, remaining, query, queue, dryRun, matchedJobs);
}

/**
 * Process every date group: UTC-derived date first, then day-1 and day+1
 * only for jobs still unmatched after the prior attempt. Anything left
 * unmatched after all three attempts becomes needs_review.
 */
export async function runDateGroups(page, groupedJobs, queue, { dryRun, walk = 'direct' }) {
  const searchHealth = createSearchHealth(queue);
  const searchesAtStart = getSearchCount();
  try {
    await runDateGroupsLoop(page, groupedJobs, queue, { dryRun, walk, searchHealth });
  } finally {
    // Always printed (also on an abort): the search volume is what Google throttles on.
    console.log(`[run] summary: ${groupedJobs.size} date group(s), searches=${getSearchCount() - searchesAtStart}`);
  }
}

async function runDateGroupsLoop(page, groupedJobs, queue, { dryRun, walk, searchHealth }) {
  for (const [dateStr, jobs] of groupedJobs) {
    let unmatched = [...jobs];
    const readStats = { unreadable: 0 }; // direct walk: tile URLs of this group's dates that stayed unreadable after their retry
    const visitedPhotoIds = new Set(); // direct walk: one photo is visited once across this group's +/-1 day searches
    const attemptDates = [dateStr, shiftDateDays(dateStr, -1), shiftDateDays(dateStr, 1)];

    try {
      for (const attemptDate of attemptDates) {
        if (unmatched.length === 0) break;
        const { stillUnmatched } = await processDateGroup(page, attemptDate, unmatched, queue, { dryRun, walk, visitedPhotoIds, searchHealth, readStats });
        unmatched = stillUnmatched;
        if (unmatched.length > 0) await stealthDelay(PACE_MS_MIN, PACE_MS_MAX); // pure mimicry, off unless --slow
      }
    } catch (err) {
      if (err instanceof SearchOutageError) throw err; // marks nothing: every unresolved job stays 'queued'
      if (isPageClosedError(page, err)) {
        // The tab this worker was driving is gone -- nothing was learned
        // about any in-flight job, so nothing gets marked failed/needs_review;
        // every job that never resolved to trashed/needs_review/error this
        // run simply stays 'queued' for the next run.
        const allIds = [...groupedJobs.values()].flat().map((j) => j.id);
        const processed = allIds.filter((id) => queue.getById(id)?.status !== 'queued').length;
        console.log(
          `[worker] browser tab went away mid-run — ${processed} job(s) processed before that, ` +
            `${allIds.length - processed} left queued for the next run.`
        );
        return; // end cleanly, no rethrow
      }
      if (!dryRun) {
        // `unmatched` is a snapshot from the LAST attemptDate iteration that
        // returned normally -- processDateGroup only reassigns it on a clean
        // return (see the loop above). When it throws partway through a date
        // group, `unmatched` still lists jobs the group had already resolved
        // to trashed/needs_review before the throw (processDateGroup updates
        // the queue as it goes, job by job). Blindly marking everything in
        // `unmatched` as 'error' here rewrote genuine 'trashed' records back
        // to 'error' -- confirmed live 2026-09-02 (worker-runs log for that
        // date: two photos logged [trashed] ended the run recorded as
        // error). Read each job's CURRENT persisted status back from the
        // queue instead and only touch it if it is still 'queued' -- exactly
        // what the isPageClosedError branch above already does, for the same
        // reason.
        for (const job of unmatched) {
          if (queue.getById(job.id)?.status !== 'queued') continue;
          queue.update(job.id, { status: 'error', error: String(err.message || err), attempts: job.attempts + 1 });
        }
      }
      throw err; // stop the whole run, no silent retry loop
    }

    if (unmatched.length > 0 && readStats.unreadable > 0) {
      // "No filename match" is only a verdict when EVERY tile of the group's dates
      // was read. dry5 wrote a false needs_review for a photo whose tile had read
      // fine earlier but failed once. Mark nothing: no status change, no
      // attempts burned; the next run reads again. Exit stays 0 and the jobs stay
      // queued, which autodrain already treats as "no progress" (10 min backoff,
      // no retry marker, no hot loop) unless some other job did progress.
      console.log(
        `[blocked] ${readStats.unreadable} unread tile URL(s) blocked a verdict for ${unmatched.length} job(s) on ${dateStr}; ` +
          `left queued: ${unmatched.map((j) => j.filename).join(', ')}`
      );
      await stealthDelay(PACE_MS_MIN, PACE_MS_MAX);
      continue;
    }
    for (const job of unmatched) {
      if (dryRun) {
        console.log(`[dry-run needs_review] ${job.filename}: no filename match for ${dateStr} (+/-1 day)`);
      } else {
        queue.update(job.id, {
          status: 'needs_review',
          comparison: { reason: `no filename match for ${dateStr} (+/-1 day)` },
          attempts: job.attempts + 1,
        });
        console.log(`[needs_review] ${job.filename}: no filename match for ${dateStr} (+/-1 day)`);
      }
    }
    await stealthDelay(PACE_MS_MIN, PACE_MS_MAX); // pace between date groups — pure mimicry, off unless --slow
  }
}

// Bounded panel-recovery loop (2026-09-24, round 4 live finding) --
// waitForTimelineAdvanceConfirmed's own header explains why this exists.
// ~1.5s between rounds is a real-correctness wait (the panel needs actual
// render time), not a tight poll -- 6 rounds is roughly the brief's
// "~12s total" once the per-round read+click overhead is added on top of
// the 6*1.5s=9s of waiting.
const MAX_PANEL_RECOVERY_ROUNDS = 6;
const PANEL_RECOVERY_ROUND_WAIT_MS = 1500;

/**
 * Confirm a TIMELINE advance actually happened, returning `{ text, url,
 * unreadable }` or null -- 2026-09-23, replacing bare panel text as the
 * timeline walk's advance signal after a real run (commit 7565a5d) proved
 * it unsound: photo 1 and photo 2 of that run both read back
 * "IMG_2932.JPG", because the panel's content lags the actual navigation by
 * a poll or two and a bare "text !== previousText" check accepted a
 * transient, still-stale read as proof of having moved on. Live evidence
 * (Oliver's own probe, same day) showed page.url() -- a distinct
 * "/photo/<id>" per photo -- changes RELIABLY on every ArrowRight (6/6), so
 * URL is now the PRIMARY signal; panel text is only trusted once the URL
 * has already changed, and even then gets a confirmation pass against
 * staleness:
 *
 *   1. Poll page.url() until it differs from `beforeUrl` (real-correctness
 *      wait, bounded) -- no URL change at all means the advance genuinely
 *      did not register; returns null, the ONLY case that means that now
 *      (see point 4).
 *   2. Once the URL has moved, read the panel. If it already has a
 *      filename, skip straight to step 3's staleness check.
 *   3. Otherwise -- PANEL-RECOVERY LOOP (2026-09-24, round 4; REWORKED
 *      2026-09-25, round 8): a live run showed the panel can stay genuinely
 *      unreadable across MULTIPLE recovery attempts, and the single
 *      keyboard-only reopen an earlier version of this function tried can
 *      itself fail outright (a real run's activeElement ended up
 *      BUTTON[Open info] afterward -- the click path got as far as landing
 *      focus on the button but the panel still hadn't rendered, or 'i'
 *      toggled an already-open panel shut mid-render).
 *
 *      ROUND 8: that "still hadn't rendered" case turned out to be the
 *      COMMON one, not a rare edge -- Oliver's own probe of 5 of 198
 *      "UNREADABLE" photos from two full live runs showed the panel was
 *      OPEN the whole time (its "Details" heading rendered) but the FIELDS
 *      took up to ~9s longer to fill in, which reads identically to CLOSED
 *      from a bare "no filename yet" check. Every round now checks
 *      isPanelOpenButLoading FIRST: if the panel is open-but-loading, this
 *      does NOTHING but wait and re-read (bounded by its own ~15s deadline)
 *      -- clicking/keying here would CLOSE an already-open panel
 *      (openInfoPanelOnce's own sticky-toggle rule) and restart the render
 *      from nothing, which is exactly what produced all 198 of those
 *      photos. Only a GENUINELY closed panel (no visible Details heading at
 *      all) gets the original click-preferred-over-key reopen, bounded by
 *      MAX_PANEL_RECOVERY_ROUNDS -- PREFER clicking a VISIBLE "Open info"
 *      control over pressing 'i' there too, for the same close-on-toggle
 *      reason; 'i' is only used when no visible button exists to click.
 *      Waits a real PANEL_RECOVERY_ROUND_WAIT_MS between rounds either way,
 *      then re-reads.
 *   4. If the panel is STILL unreadable after every round, this is no
 *      longer treated as "not yet confirmed" the way it used to be --
 *      the URL DID change, we genuinely are on a different, real photo,
 *      we simply cannot read what it is. Returns
 *      `{ text: '', url, unreadable: true }` so the caller (walkTimeline)
 *      can count it and move on WITHOUT ending the walk. null is now
 *      reserved exclusively for "the URL never changed at all".
 *   5. Once a filename IS available (immediately, or after recovery), the
 *      SAME same-filename staleness confirmation as before applies: if it
 *      equals the PREVIOUS photo's filename, take one more read and only
 *      trust the match as a genuine duplicate if that second read agrees
 *      too (never guess between a real duplicate and a read that just
 *      hadn't caught up).
 *
 * findMatchingJob's own "never guess" rule is unaffected by any of this --
 * this function only ever decides what text (if any) to hand it, never
 * whether a job matches.
 */
export async function waitForTimelineAdvanceConfirmed(page, beforeUrl, previousText) {
  const urlDeadline = Date.now() + (FAST_DELAYS ? 20 : 5000);
  let url = page.url();
  while (url === beforeUrl && Date.now() < urlDeadline) {
    await pollDelay();
    url = page.url();
  }
  if (url === beforeUrl) return null; // advance never took at all -- the ONLY case this function still returns null for

  const previousFilename = parsePanelText(previousText).filename;

  // PHASE A -- fast poll (2026-09-23, round 3 fix, unchanged): handles the
  // ORDINARY lag case where the panel is rendering (or already rendered)
  // but the filename specifically hasn't caught up to a DIFFERENT photo
  // yet (surrounding fields like the map/"Backed up" size can re-render on
  // their own schedule ahead of it). Cheap, tight polling -- no active DOM
  // actions -- since simply waiting resolves this most of the time.
  const filenameDeadline = Date.now() + (FAST_DELAYS ? 30 : 8000);
  let text = await readPanelText(page);
  let filename = parsePanelText(text).filename;
  while ((!filename || (previousFilename && filename === previousFilename)) && Date.now() < filenameDeadline) {
    await pollDelay();
    text = await readPanelText(page);
    filename = parsePanelText(text).filename;
  }

  // PHASE B -- bounded active-recovery loop (2026-09-24, round 4; REWORKED
  // 2026-09-25, round 8): engages ONLY when Phase A's whole window elapsed
  // with the panel still genuinely EMPTY (not merely stale-but-present,
  // which Phase A already handles).
  //
  // ROUND 8 LIVE FINDING: two genuinely different reasons produce an
  // IDENTICAL "no filename yet" symptom. Oliver's own probe of 5 of 198
  // "UNREADABLE" photos across two full live runs showed the panel was
  // actually OPEN the whole time -- its Details heading rendered, but the
  // FIELDS (capture date, filename, dimensions) took up to ~9s longer to
  // fill in. The OLD version of this loop couldn't tell that apart from a
  // genuinely CLOSED panel and pressed 'i'/clicked "Open info" every round
  // regardless -- which CLOSES an already-open panel (this function's own
  // header, step 3's toggle rule) and restarts the render from nothing,
  // forever, exactly why those 198 photos never finished loading across TWO
  // separate full walks. isPanelOpenButLoading distinguishes the two cases
  // every round: open-but-loading gets NO action at all, just another
  // wait+reread (bounded by its own ~15s deadline, matching
  // openInfoPanelOnce's identical wait for the identical symptom); a
  // genuinely CLOSED panel still gets the original click-preferred-over-key
  // reopen, bounded by MAX_PANEL_RECOVERY_ROUNDS exactly as round 4 left it.
  const phaseBDeadline = Date.now() + (FAST_DELAYS ? 50 : 15000);
  let closedRecoveryRounds = 0;
  while (!filename && Date.now() < phaseBDeadline) {
    // A SINGLE read decides everything for this round -- filename AND
    // open-but-loading come from the SAME candidateSets, never two separate
    // evaluate() calls. Checking them separately (an earlier version of
    // this loop did: isPanelOpenButLoading() first, act, THEN a fresh
    // readPanelText() only in the fallthrough) left a real race: the panel
    // can finish loading in the instant BETWEEN those two calls, so the
    // first call correctly reports "not loading anymore" while the second,
    // late check has no way to know a filename ALSO just appeared -- caught
    // empirically (not by inspection) by a mutation-adjacent stress run
    // that saw an occasional wrongful toggle immediately after a panel
    // finished rendering, on the exact round where "loading" flipped to
    // "loaded". Reading once and branching on that one snapshot removes the
    // window entirely.
    const candidateSets = await readPanelCandidateSets(page);
    text = selectPanelText(candidateSets);
    filename = parsePanelText(text).filename;
    if (filename) break;
    if ((candidateSets.detailsHeadingOnly ?? []).length > 0) {
      // Genuinely open, still loading -- see isPanelOpenButLoading's own
      // header for the live evidence. Just wait and try again; NEVER
      // touch the toggle here.
      if (VERBOSE) console.log('    [timeline] panel open but still loading -- waiting, no toggle');
      await sleep(FAST_DELAYS ? 0 : PANEL_RECOVERY_ROUND_WAIT_MS);
      continue;
    }
    if (closedRecoveryRounds >= MAX_PANEL_RECOVERY_ROUNDS) break;
    closedRecoveryRounds += 1;
    if (VERBOSE) {
      console.log(`    [timeline] panel unreadable after URL change, recovery round ${closedRecoveryRounds}/${MAX_PANEL_RECOVERY_ROUNDS}`);
    }
    const openInfoButton = page.locator(OPEN_INFO_SELECTOR).first();
    if (await openInfoButton.isVisible().catch(() => false)) {
      await openInfoButton.click().catch(() => {});
    } else {
      // Only fall back to the keyboard when there's genuinely no visible
      // button to click -- see this function's header, step 3.
      await page.keyboard.press('i');
    }
    await sleep(FAST_DELAYS ? 0 : PANEL_RECOVERY_ROUND_WAIT_MS);
  }

  if (!filename) {
    // Unreadable even after the full recovery window -- see this
    // function's header, step 4. The caller must NOT treat this as
    // end-of-library.
    return { text: '', url, unreadable: true };
  }

  if (previousFilename && filename === previousFilename) {
    // Ambiguous same-filename result -- see this function's header, step 5.
    await pollDelay();
    const secondText = await readPanelText(page);
    const secondFilename = parsePanelText(secondText).filename;
    if (secondFilename && secondFilename !== filename) {
      text = secondText; // disagreed -- the first read was stale, trust the later one
    }
    // else: both reads agree (or the second also came back empty) -- trust
    // the original read as a genuine duplicate rather than looping forever.
  }

  return { text, url, unreadable: false };
}

/**
 * TIMELINE-ONLY advance (2026-09-23) -- pairs with
 * waitForTimelineAdvanceConfirmed above. Tries ArrowRight FIRST across all
 * its retries (swapped from advancePhotoView's click-first order): the
 * live run that exposed the stale-read bug also logged "advance did not
 * register via click" as its only failed advance, while Oliver's separate
 * direct probe (ArrowRight x6, no click involved at all) succeeded every
 * time. Clicking "View next photo" is kept only as a LAST-RESORT fallback
 * if every ArrowRight attempt fails to move the URL at all.
 *
 * SIMPLIFIED 2026-09-24 (round 4): waitForTimelineAdvanceConfirmed now
 * returns null EXCLUSIVELY when the URL never moved at all (an unreadable-
 * but-moved photo returns a real `{ ..., unreadable: true }` object
 * instead of null -- see its own header). That means every `result` this
 * function gets back, truthy or not, already tells the whole story: truthy
 * = we moved (confirmed or unreadable, walkTimeline decides what to do
 * with that), falsy = we are still on `beforeUrl` and can safely try
 * again. The `page.url() === beforeUrl` guards before every keypress/click
 * below are accordingly simpler than an earlier version needed (no longer
 * have to separately special-case "moved but not yet confirmed") but are
 * kept anyway as defence-in-depth against the URL changing between this
 * function's own checks (e.g. a slow-to-register press that only completes
 * after waitForTimelineAdvanceConfirmed's internal deadline already gave
 * up) -- never press/click again once truly moved.
 */
export async function advanceTimelinePhotoView(page, currentText, logPrefix = '') {
  const beforeUrl = page.url();
  for (let attempt = 0; attempt < ARROW_RETRIES; attempt++) {
    if (page.url() === beforeUrl) {
      await releaseFocus(page);
      await page.keyboard.press('ArrowRight');
    }
    const result = await waitForTimelineAdvanceConfirmed(page, beforeUrl, currentText);
    if (result) return result; // moved -- confirmed OR unreadable, both are a real outcome now; bubble straight up, never retry a keypress
    // Still on beforeUrl -- the press genuinely did not register. No
    // next-photo control at all is the authoritative end-of-library
    // signal (same convention as advancePhotoView) -- no point burning the
    // rest of the retries or falling through to the recovery pass below.
    const candidates = await page.locator(NEXT_PHOTO_SELECTOR).all();
    if (candidates.length === 0) return null;
    if (VERBOSE) {
      console.log(`  ${logPrefix} advance did not register via ArrowRight, retrying (${attempt + 1}/${ARROW_RETRIES})`);
    }
  }
  // RECOVERY PASS (2026-09-23 live finding): a still-on-`beforeUrl` retry
  // loop can fail for a reason none of its own attempts can fix -- keyboard
  // focus drifting off the viewer entirely (activeElement=BODY on a real
  // run, immediately after moveToTrash's own fallback-click path). Before
  // ever concluding "end of library", explicitly re-focus the viewer
  // (focusViewerCenter) and give BOTH the key and the click control one
  // more real try -- a live run wrongly declared EXHAUSTED after 449 of
  // what should have been ~1500+ photos, with 103 jobs still pending
  // (their real photos going back to March), precisely because this
  // recovery did not exist yet.
  await focusViewerCenter(page);
  await releaseFocus(page);
  await page.keyboard.press('ArrowRight');
  const recovered = await waitForTimelineAdvanceConfirmed(page, beforeUrl, currentText);
  if (recovered) return recovered;

  // Last-resort click fallback -- see this function's header for why it's
  // no longer tried first. Refocuses again immediately before clicking:
  // the SAME lost-focus state that defeats ArrowRight can make a stale
  // click land on nothing too.
  await focusViewerCenter(page);
  const candidates = await page.locator(NEXT_PHOTO_SELECTOR).all();
  for (const candidate of candidates) {
    if (await candidate.isVisible().catch(() => false)) {
      await candidate.click().catch(() => {});
      break;
    }
  }
  const result = await waitForTimelineAdvanceConfirmed(page, beforeUrl, currentText);
  if (result) return result;
  // Only NOW -- ArrowRight + refocus + the click fallback ALL failed to
  // move the URL at all -- is this treated as genuinely the end of the
  // library (or an advance that was truly swallowed, indistinguishable
  // from here).
  if (VERBOSE) {
    const focus = await page
      .evaluate(() => {
        const a = document.activeElement;
        return a ? `${a.tagName}[${(a.getAttribute('aria-label') || a.className || '').toString().slice(0, 40)}]` : 'none';
      })
      .catch(() => 'unknown');
    console.log(`  ${logPrefix} advance produced no confirmed change (end of library, or advancing was swallowed). activeElement=${focus}`);
  }
  return null;
}

// -- ROUND 5 (2026-09-25 live finding) --------------------------------------
// Live full run of 9d81e6c: 457 photos walked cleanly (Sep 22 -> Aug 28),
// then advancing hard-stopped exactly like advanceTimelinePhotoView's own
// "genuinely at the end" signal -- except pending jobs go back to 2026-03-11,
// nowhere near Aug 28. An earlier run died the same way at ~449 photos. The
// consistent ~450 across two independent runs (not the true end, not a
// random flake) is the signature of a LOADED-content limit: the photo
// viewer can only ArrowRight through photos the underlying timeline grid has
// actually MOUNTED, which is however many tiles loaded when the walk opened
// its first tile (~1 month's worth) -- exactly like the OLD virtualized
// grid-scroll design's own limit (see walkTimeline's header, "STRATEGY"
// point 1's history), just relocated from the grid to the viewer's own
// backing data. resumeTimelineAt below is the fix: fall back to the GRID
// (which still allows loading more via scroll, since the viewer itself
// provides no such affordance) to physically load further content, then
// reopen the last-known-good photo from there and resume the same
// ArrowRight walk. `parseTileAriaLabel`'s wallClockAsUtcMs (matcher.mjs) is
// the ordering signal throughout -- see its own header for why it's NOT a
// real UTC value and must only ever be compared to another value built the
// SAME way (or, as here, treated as approximately comparable to a real UTC
// ms with a generous buffer, since we only need coarse "are we roughly
// there yet" ordering, never an exact match).
const TIMELINE_RESUME_SCROLL_MAX_STEPS = 600; // brief's own figure -- generous headroom over the ~450-tile initial mount this exists to get past
const TIMELINE_RESUME_SETTLE_SCROLLS = 2; // "scroll ~2 more steps so older content loads" -- otherwise resuming just re-hits the same wall on the very next advance
const TIMELINE_START_SKIP_BUFFER_MS = 24 * 60 * 60 * 1000; // "newest pending job + 1 day" per the brief
const TIMELINE_START_SCROLL_MAX_STEPS = 600; // same budget as the resume scroll -- both are "how far is it reasonable to scroll looking for something" caps
const MAX_TIMELINE_RESUMES = 40; // bounds total resumes over the WHOLE walk (not per-advance) -- a safety valve against a run that resumes forever without making progress

/**
 * Extract the photo id (the URL's own last path segment) from a timeline
 * photo-viewer URL, e.g. "https://photos.google.com/photo/AF1QipNP8FPa..."
 * -> "AF1QipNP8FPa...". Returns null for anything that isn't a per-photo URL
 * at all (the bare library root, a search URL, etc.) -- resumeTimelineAt
 * cannot resume at "no photo", and the caller must treat that as "can't
 * resume" rather than guessing.
 */
function photoIdFromUrl(url) {
  if (typeof url !== 'string') return null;
  const m = /\/photo\/([^/?#]+)/.exec(url);
  return m ? decodeURIComponent(m[1]) : null;
}

/**
 * Re-find and reopen a SPECIFIC photo (by id, as extracted by
 * photoIdFromUrl) via the timeline GRID rather than the photo viewer --
 * see this section's own header for why the grid is the only way back once
 * the viewer's own loaded window is exhausted. Scrolls the grid downward
 * from the top (goto the bare library root first, so this always starts
 * from a known, fully-reset scroll position rather than wherever the grid
 * happened to be left) until a tile whose href names this photo id appears,
 * using `approxCaptureMs` (the photo's own captureDateMs, from the LAST
 * successfully read panel text -- see walkTimeline's caller) purely as an
 * early-bailout signal: once the visible tiles have scrolled CLEARLY past
 * where this photo should be (more than TIMELINE_STOP_BUFFER_DAYS' worth of
 * margin, the same trusted buffer walkTimeline's own stop condition uses)
 * without ever finding it, further scrolling can't help -- something else
 * is wrong (the photo was itself deleted between read and resume, most
 * plausibly) and burning the rest of the 600-step budget only delays
 * reporting that.
 *
 * Scrolls a further TIMELINE_RESUME_SETTLE_SCROLLS steps once found, so the
 * content immediately AFTER this photo is also loaded -- resuming only to
 * have the very next ArrowRight hit the exact same "nothing more is loaded"
 * wall this function exists to get past would defeat the point.
 *
 * Returns the reopened tile, or null if the photo could not be found at all
 * (resumeTimelineAt's caller treats that as genuinely reaching the end of
 * the library, not a transient failure worth retrying).
 */
export async function resumeTimelineAt(page, photoId, approxCaptureMs) {
  if (photoId == null) return null;
  await page.goto('https://photos.google.com/', { waitUntil: 'domcontentloaded' });
  await pointAtGrid(page);

  const matchesTarget = (t) => typeof t.href === 'string' && t.href.endsWith(photoId);
  let tiles = await collectTimelineTiles(page);
  let steps = 0;
  let stalledRounds = 0; // consecutive scrolls that loaded nothing new -- see the loop's break below
  while (!tiles.some(matchesTarget) && steps < TIMELINE_RESUME_SCROLL_MAX_STEPS) {
    if (approxCaptureMs != null && tiles.length > 0) {
      const parsedMsValues = tiles.map((t) => parseTileAriaLabel(t.ariaLabel)?.wallClockAsUtcMs).filter((ms) => ms != null);
      const oldestVisibleMs = parsedMsValues.length ? Math.min(...parsedMsValues) : null;
      if (oldestVisibleMs != null && oldestVisibleMs < approxCaptureMs - TIMELINE_STOP_BUFFER_MS) {
        break; // scrolled clearly past where this photo should be -- give up rather than burn the rest of the step budget
      }
    }
    const beforeCount = tiles.length;
    await scrollResults(page);
    tiles = await collectTimelineTiles(page);
    steps += 1;
    // A scroll that mounts no new tile at all (the grid has genuinely
    // stopped loading more -- the real end of the library, or a virtualized
    // grid that only grows on the NEXT round) can't be told apart from a
    // momentary stall by count alone, so this tolerates a few in a row
    // before giving up early rather than burning the full step budget on a
    // grid that will never grow again. Mirrors the exact "10 consecutive
    // scroll(s) with no new tile" abandonment the pre-2026-09-22 grid-scroll
    // design used (see pointAtGrid's header) -- same idea, ported here now
    // that scrolling is back in play for the grid fallback.
    stalledRounds = tiles.length > beforeCount ? 0 : stalledRounds + 1;
    if (stalledRounds >= 10) break;
  }

  const found = tiles.find(matchesTarget);
  if (!found) {
    loud(`[timeline] resumeTimelineAt: photo ${photoId} not found after ${steps} scroll(s) -- treating as end of library`);
    return null;
  }
  for (let i = 0; i < TIMELINE_RESUME_SETTLE_SCROLLS; i++) {
    await scrollResults(page);
  }
  const opened = await openFirstTile(page, found, { collectFn: collectTimelineTiles, resultSelector: TIMELINE_TILE_SELECTOR });
  if (!opened) return null;
  await openInfoPanelOnce(page);
  return opened;
}

/**
 * Find the first (newest) timeline tile actually worth opening, skipping
 * past tiles NEWER than any pending job needs -- live finding (round 5): a
 * 457-photo run wasted its first ~300 photos on Sep 3-22 even though the
 * newest PENDING job was from ~Sep 2, because the walk always opened the
 * library's literal newest tile regardless of what was actually queued.
 * Every one of those wasted photos also counted against the viewer's own
 * loaded-window budget (see this section's header) that resumeTimelineAt
 * exists to work around, so skipping them isn't just faster -- it directly
 * reduces how often a resume is needed at all.
 *
 * Scrolls from the top until a visible tile's aria-label time is at or
 * before `newestPendingMs + TIMELINE_START_SKIP_BUFFER_MS` (a 1-day margin,
 * matching the brief -- the panel/tile time sources disagree by up to a
 * timezone's worth of offset, see this section's header). Falls back to
 * whatever tile IS on screen if nothing ever comes into range within the
 * step budget, rather than returning null and abandoning the walk entirely
 * over what is, at worst, a missed optimization.
 */
async function findTimelineStartTile(page, newestPendingMs) {
  const targetMs = newestPendingMs + TIMELINE_START_SKIP_BUFFER_MS;
  await pointAtGrid(page);
  const withinRange = (t) => {
    const parsed = parseTileAriaLabel(t.ariaLabel);
    return parsed != null && parsed.wallClockAsUtcMs <= targetMs;
  };
  let tiles = await collectTimelineTiles(page);
  let steps = 0;
  let stalledRounds = 0; // see resumeTimelineAt's identical guard for why this exists
  while (!tiles.some(withinRange) && tiles.length > 0 && steps < TIMELINE_START_SCROLL_MAX_STEPS) {
    const beforeCount = tiles.length;
    await scrollResults(page);
    tiles = await collectTimelineTiles(page);
    steps += 1;
    stalledRounds = tiles.length > beforeCount ? 0 : stalledRounds + 1;
    if (stalledRounds >= 10) break;
  }
  return tiles.find(withinRange) ?? tiles[0] ?? null;
}

/**
 * Resume-BY-TIME (round 6, 2026-09-25 live finding). resumeTimelineAt
 * (above) reopens a SPECIFIC still-existing tile by id -- but that doesn't
 * work when the last successfully processed photo's own tile no longer
 * EXISTS at all, which is exactly what happens the moment it gets trashed.
 * A live run hit this precisely: it trashed the last-loaded photo, the
 * viewer closed, and the walk declared EXHAUSTED with 57 real jobs still
 * pending back to 2026-03-11 -- there was no tile left to resume-by-id AT,
 * so the old logic gave up immediately instead of falling back to this.
 *
 * There is no id to resume at any more, but the walk still knows roughly
 * WHEN the last photo was (`afterCaptureMs`, its own captureDateMs) and can
 * keep going from there by TIME instead. goto()s the bare library root
 * (same known-reset starting point resumeTimelineAt uses), scrolls down
 * until a tile strictly OLDER than `afterCaptureMs` is visible (tile
 * aria-label times -- the same coarse "local wall-clock as if it were UTC"
 * ordering signal every other round-5/6 scroll helper in this file already
 * uses, see resumeTimelineAt's own header for why exact precision isn't
 * needed here), then opens the FIRST such tile.
 *
 * `visitedIds` (a Set the caller maintains across the WHOLE walk, of
 * photoIdFromUrl-shaped ids) excludes anything already opened this walk --
 * purely an infinite-loop guard, never a correctness requirement: a few
 * minutes' slack in either direction is fine because filename matching
 * (findMatchingJob) makes re-reading a photo the walk already saw harmless,
 * it just costs one wasted step, not a wrong trash.
 *
 * Returns the reopened tile, or null if nothing strictly older than
 * `afterCaptureMs` could be found within the step budget -- per the
 * walkTimeline caller's own recoverOrStop, THIS is the one and only
 * legitimate "genuinely reached the end of the library" signal now.
 */
export async function resumeTimelineAtTime(page, afterCaptureMs, visitedIds = new Set()) {
  if (afterCaptureMs == null) return null;
  await page.goto('https://photos.google.com/', { waitUntil: 'domcontentloaded' });
  await pointAtGrid(page);

  const olderThanAndUnvisited = (t) => {
    if (typeof t.href === 'string' && [...visitedIds].some((id) => t.href.endsWith(id))) return false;
    const parsed = parseTileAriaLabel(t.ariaLabel);
    return parsed != null && parsed.wallClockAsUtcMs < afterCaptureMs;
  };
  let tiles = await collectTimelineTiles(page);
  let steps = 0;
  let stalledRounds = 0; // see resumeTimelineAt's identical guard for why this exists
  while (!tiles.some(olderThanAndUnvisited) && steps < TIMELINE_RESUME_SCROLL_MAX_STEPS) {
    const beforeCount = tiles.length;
    await scrollResults(page);
    tiles = await collectTimelineTiles(page);
    steps += 1;
    stalledRounds = tiles.length > beforeCount ? 0 : stalledRounds + 1;
    if (stalledRounds >= 10) break;
  }

  const found = tiles.find(olderThanAndUnvisited);
  if (!found) {
    loud(
      `[timeline] resumeTimelineAtTime: no tile older than ${new Date(afterCaptureMs).toISOString()} found after ${steps} scroll(s) -- treating as end of library`
    );
    return null;
  }
  for (let i = 0; i < TIMELINE_RESUME_SETTLE_SCROLLS; i++) {
    await scrollResults(page);
  }
  const opened = await openFirstTile(page, found, { collectFn: collectTimelineTiles, resultSelector: TIMELINE_TILE_SELECTOR });
  if (!opened) return null;
  await openInfoPanelOnce(page);
  return opened;
}

/**
 * Walk the main Google Photos LIBRARY TIMELINE (no search at all) by
 * stepping through its PHOTO VIEWER, exactly like walkPhotoView already
 * does for a date's search results -- the `--walk=timeline` strategy,
 * REWRITTEN 2026-09-22 (see the "--walk=timeline constants" module comment
 * above for the full rewrite history: the original grid-scrolling design
 * was disproven by a live dry-run where returning to the grid after each
 * candidate tile reset the scroll position to the top every time).
 *
 * WHY THIS EXISTS AT ALL: date search (processDateGroup/runDateGroups) was
 * measured live to be badly incomplete -- "March 19, 2026" returned 1 tile
 * from a day the timeline shows several for, "March 17, 2026" returned ZERO
 * results for a day that demonstrably has photos. The main timeline DOES
 * show everything.
 *
 * STRATEGY:
 *   1. Open the timeline's FIRST (newest) tile via openFirstTile, passed
 *      collectTimelineTiles/TIMELINE_TILE_SELECTOR so it addresses the
 *      timeline instead of a date's search results -- everything else about
 *      "get into the photo view" (identity-scoped addressing, StaleTileError
 *      retry) is shared, unchanged code.
 *   2. Open the info panel ONCE (openInfoPanelOnce, sticky -- unchanged).
 *   3. Loop: read + parse the panel (readPanelText/parsePanelText,
 *      unchanged). findMatchingJob decides -- filename ONLY, checked on
 *      EVERY photo, no time/offset calibration of any kind. A match runs
 *      through confirmAndTrash (requires the real confirm dialog, per the
 *      earlier commit) exactly like walkPhotoView; the SAME `matchedJobs`
 *      convention handles duplicate copies (a job stays in the candidate
 *      pool after its first trash, so a further copy later in the library
 *      still gets found). A non-match, or a match not confirmed as trashed,
 *      falls through to the SAME advance-to-next-photo step either way.
 *   4. Advancing (both after a confirmed trash, which moves the view on by
 *      itself, and after a non-match) reuses advancePhotoView -- the exact
 *      same hard-won retry-click-then-key logic walkPhotoView depends on,
 *      not reimplemented here.
 *   5. Stops when: every job has matched (remaining empties AND there are
 *      no matchedJobs left to keep hunting duplicates for -- same rule as
 *      walkPhotoView); the panel's parsed captureDateMs (matcher.mjs,
 *      UNVERIFIED LIVE -- see its own header) reads more than
 *      TIMELINE_STOP_BUFFER_DAYS before the OLDEST pending job's own
 *      creationDate (a photo with no parseable captureDateMs never trips
 *      this check -- see below for why that's safe); advancing genuinely
 *      fails (end of the library, or ArrowRight/click stopped registering
 *      three times running -- advancePhotoView returns null either way);
 *      or MAX_TIMELINE_PHOTOS is hit (a safety valve, logged loudly since
 *      it should never bind in normal operation against a ~1500-photo
 *      library).
 *   6. Progress is logged every 100 photos (count + the current photo's
 *      parsed capture date, when one parsed) so a live run can be watched.
 *   7. A photo whose panel never becomes readable (waitForTimelineAdvance-
 *      Confirmed's bounded recovery loop exhausts) does NOT stop the walk --
 *      it's logged loudly, counted, and skipped; a live run wrongly declared
 *      EXHAUSTED with 103 real jobs still pending over exactly this before
 *      the fix (2026-09-24). A one-line summary (photos visited, matched,
 *      unreadable) prints once the loop ends either way.
 */
export async function walkTimeline(page, pendingJobs, queue, { dryRun }) {
  let remaining = [...pendingJobs];
  // ROUND 9 (2026-09-25 live finding): every URL logged as UNREADABLE this
  // walk, deduped -- runTimelineWalk feeds this straight into
  // revisitUnreadable's own direct-navigation pass afterward (see that
  // function's header for why a direct page.goto() reads reliably where the
  // in-viewer ArrowRight walk sometimes never resolves a photo's panel at
  // all, e.g. a Live Photo's heavier page shape).
  const unreadableUrls = new Set();
  if (remaining.length === 0) return { stillUnmatched: remaining, unreadableUrls: [...unreadableUrls] };

  const matchedJobs = new Set();
  const oldestPendingMs = Math.min(...remaining.map((j) => new Date(j.creationDate).getTime()));
  const newestPendingMs = Math.max(...remaining.map((j) => new Date(j.creationDate).getTime()));
  const stopBeforeMs = oldestPendingMs - TIMELINE_STOP_BUFFER_MS;

  // Round 5 start optimization (findTimelineStartTile's own header) --
  // skips tiles newer than any pending job needs, rather than always
  // opening the library's literal newest photo.
  const startTile = await findTimelineStartTile(page, newestPendingMs);
  const tile = await openFirstTile(page, startTile, {
    collectFn: collectTimelineTiles,
    resultSelector: TIMELINE_TILE_SELECTOR,
  });
  if (!tile) {
    // LIVE EVIDENCE 2026-10-25 (run 2026-10-10T05-51-20): this used to log
    // EXHAUSTED and return every job unmatched, so runTimelineWalk marked 50
    // jobs needs_review ("walked past this job's date") that ARE in Google
    // Photos. A library with photos never has zero tiles; this is the page
    // not loading. Throw so runTimelineWalk's catch marks still-queued jobs
    // `error` (retryable) instead of writing a false verdict.
    throw new Error('timeline never opened a tile — page did not load');
  }

  // Opened ONCE for the whole walk -- the panel is sticky and stays open as
  // ArrowRight steps through the rest of the library (see
  // openInfoPanelOnce's header). Never called again per-photo below.
  await openInfoPanelOnce(page);

  let steps = 0;
  let boundHit = false;
  let stoppedPastOldest = false;
  let matchedCount = 0;
  let unreadableCount = 0;
  let resumeCount = 0; // total resume calls (BOTH resumeTimelineAt and resumeTimelineAtTime) over the WHOLE walk, bounded by MAX_TIMELINE_RESUMES -- see that constant's header
  // ROUND 6 (2026-09-25 live finding): the last REAL (non-null) parsed
  // captureDateMs seen this walk -- tracked SEPARATELY from `parsed.
  // captureDateMs` because that goes null the instant `text` is empty
  // (post-trash/unreadable), and recoverOrStop below needs a real timestamp
  // to resume FROM even when the CURRENT read has none at all. Also what
  // the stop-condition check inside recoverOrStop uses, so a recovery
  // attempted long after the last real read still stops at the right place.
  let lastKnownCaptureMs = null;
  // Photo ids (photoIdFromUrl-shaped) already opened this walk --
  // resumeTimelineAtTime's own infinite-loop guard (its header explains
  // why precise ordering doesn't matter here, only "don't land on the
  // exact same tile forever").
  const visitedIds = new Set();
  let text = await readPanelText(page);
  // Live finding, 2026-09-22: a panel read can land EMPTY or STALE
  // immediately after opening/advancing, before Google has actually
  // rendered the new photo's content -- openInfoPanelOnce's own poll
  // already guarantees SOME filename by the time it returns, but per the
  // same "never trust an immediate read" rule this whole advance rewrite
  // is built on (see waitForTimelineAdvanceConfirmed), give the FIRST photo
  // one more short settle-and-reread pass too, rather than assuming its
  // very first successful read is necessarily the final one.
  await pollDelay();
  const settledFirstRead = await readPanelText(page);
  if (settledFirstRead) text = settledFirstRead;

  /**
   * ROUND 6 (2026-09-25 live finding): shared recovery for "the walk cannot
   * currently read/advance any further" -- a failed ArrowRight advance, or a
   * per-photo exception (the trash-branch's own "viewer looks closed" case
   * routes through the SAME ArrowRight-branch failure on its very next
   * iteration once `text` goes empty, so it needs no separate call site).
   * Live evidence: a run ended "EXHAUSTED, 164 photos, 57 jobs still
   * pending back to March" the moment the LAST-loaded photo got trashed --
   * a SINGLE post-trash "viewer looks closed" read was wrongly trusted as
   * the true end, when TRASH_SELECTOR-visibility (round 4's own
   * disambiguator) can ALSO read this way for a viewer that's merely
   * between renders, not genuinely done.
   *
   * Order: check the stop condition FIRST using `lastKnownCaptureMs` (not
   * necessarily the CURRENT, possibly-empty `parsed.captureDateMs`) -- if
   * the last known-good photo's own time is already past the oldest
   * pending job's boundary, resuming can only ever find MORE old photos,
   * never fewer, so there is nothing to gain; let the walk's own normal
   * per-iteration stop-check handle it on the next loop pass instead of
   * needlessly consuming a resume from the shared budget. Otherwise try
   * resume-by-ID (resumeTimelineAt -- reopens a SPECIFIC still-existing
   * tile, the SAME last-known photo, so the caller must advance PAST it
   * again); if that tile is GONE (e.g. it was the photo JUST TRASHED --
   * exactly the live misfire above), fall back to resume-by-TIME
   * (resumeTimelineAtTime -- opens a DIFFERENT, not-yet-processed OLDER
   * tile directly, so the caller must NOT try to advance again first).
   * Both draw from the SAME MAX_TIMELINE_RESUMES budget.
   *
   * Returns `'stop'` (stop condition already met -- caller sets
   * stoppedPastOldest and breaks), `null` (nothing more can be found at
   * all -- requirement 3's ONLY legitimate end-of-library signal now), or
   * `{ text, alreadyAdvanced }` on a successful resume.
   */
  async function recoverOrStop(logLabel) {
    if (lastKnownCaptureMs != null && lastKnownCaptureMs < stopBeforeMs) return 'stop';
    if (resumeCount >= MAX_TIMELINE_RESUMES) {
      loud(`[timeline] BLOCKER: hit MAX_TIMELINE_RESUMES (${MAX_TIMELINE_RESUMES}) -- stopping rather than resuming again, ${remaining.length} job(s) still unmatched`);
      return null;
    }
    const photoId = photoIdFromUrl(page.url());
    if (photoId != null) {
      resumeCount += 1;
      if (VERBOSE) console.log(`  ${logLabel} attempting resume-by-id ${resumeCount}/${MAX_TIMELINE_RESUMES} at photo ${photoId}`);
      const resumed = await resumeTimelineAt(page, photoId, lastKnownCaptureMs);
      if (resumed) {
        const reread = await readPanelText(page);
        return { text: reread || '', alreadyAdvanced: false };
      }
    }
    if (lastKnownCaptureMs == null) return null; // no known time to resume FROM at all -- genuinely can't recover
    if (resumeCount >= MAX_TIMELINE_RESUMES) {
      loud(`[timeline] BLOCKER: hit MAX_TIMELINE_RESUMES (${MAX_TIMELINE_RESUMES}) -- stopping rather than resuming again, ${remaining.length} job(s) still unmatched`);
      return null;
    }
    resumeCount += 1;
    if (VERBOSE) {
      console.log(
        `  ${logLabel} attempting resume-by-TIME ${resumeCount}/${MAX_TIMELINE_RESUMES} (older than ${new Date(lastKnownCaptureMs).toISOString()})`
      );
    }
    const resumed = await resumeTimelineAtTime(page, lastKnownCaptureMs, visitedIds);
    if (!resumed) return null; // resume-by-time found nothing older -- see requirement 3
    const reread = await readPanelText(page);
    return { text: reread || '', alreadyAdvanced: true };
  }

  // See matchedJobs' header (walkPhotoView) -- once anything has matched, a
  // duplicate copy could be anywhere else in the library, so the loop keeps
  // going until neither remaining nor matchedJobs has anything left to check.
  while (remaining.length > 0 || matchedJobs.size > 0) {
    if (steps >= MAX_TIMELINE_PHOTOS) {
      boundHit = true;
      loud(
        `BLOCKER: timeline walk hit MAX_TIMELINE_PHOTOS (${MAX_TIMELINE_PHOTOS}) without finishing -- stopping, ` +
          `${remaining.length} job(s) still unmatched. Either the library is far bigger than the ~1500 photos measured ` +
          `live 2026-09-22, or the date-based stop condition never fired (check parsePanelText's captureDateMs parsing).`
      );
      break;
    }
    steps += 1;

    const parsed = parsePanelText(text);
    if (parsed.captureDateMs != null) lastKnownCaptureMs = parsed.captureDateMs;
    // Record the CURRENTLY open photo before doing anything to it -- see
    // visitedIds' own declaration above for why (resumeTimelineAtTime's
    // infinite-loop guard).
    const currentPhotoId = photoIdFromUrl(page.url());
    if (currentPhotoId != null) visitedIds.add(currentPhotoId);
    if (steps % 100 === 0 || VERBOSE) {
      const dateLabel = parsed.captureDateMs != null ? new Date(parsed.captureDateMs).toISOString() : '(unparsed)';
      console.log(`[timeline] photo ${steps}: filename=${parsed.filename ?? '(none)'} captureDate=${dateLabel}`);
    }

    // Stop condition: a photo with no parseable captureDateMs NEVER trips
    // this (never guesses a date) -- it just means the check is skipped for
    // THIS photo, relying on MAX_TIMELINE_PHOTOS as the ultimate backstop.
    // See matcher.mjs's parseCaptureDateMs header for why this field can be
    // absent/wrong and why that's an accepted, bounded risk here.
    if (parsed.captureDateMs != null && parsed.captureDateMs < stopBeforeMs) {
      stoppedPastOldest = true;
      break;
    }

    const candidateJobs = matchedJobs.size > 0 ? [...remaining, ...matchedJobs] : remaining;
    const job = findMatchingJob(candidateJobs, parsed);
    let advancedByDelete = false;

    // ROUND 5 (2026-09-25 live finding): the whole per-photo match/trash/
    // advance step below is now wrapped -- a live run's confirm-dialog click
    // (since fixed at the root, see confirmDialog's own header) threw straight
    // out of here, uncaught, and killed the ENTIRE walk; runTimelineWalk's
    // catch-all then marked all 102 OTHER still-queued jobs 'error' too, none
    // of which had anything wrong with them at all. One photo's failure must
    // never cost every OTHER job's correct outcome. See the catch block below
    // for the recovery (needs_review the one job if there is one, resume the
    // viewer, keep walking) and isPageClosedError's own carve-out (a genuine
    // infra failure is NOT a per-photo quirk and must still propagate all the
    // way up to runTimelineWalk's own dedicated branch for that).
    try {
    if (job) {
      matchedCount += 1;
      const isDuplicateCopy = matchedJobs.has(job);
      // ROUND 10 (2026-09-25 SAFETY finding): a read-only audit found 37
      // "trashed" jobs still live in the library, some trashed 2-3 times by
      // different runs -- strong hypothesis: the viewer had silently moved
      // to a DIFFERENT photo by the time '#' got pressed, trashing the
      // WRONG photo while recording THIS match as done. matchedUrl binds
      // the trash to the EXACT photo this read came from; moveToTrash
      // re-checks it immediately before any trash action and refuses
      // rather than guessing if it no longer matches (see its own header).
      const matchedUrl = page.url();
      const { confirmed, guardFailed } = await confirmAndTrash(page, job, parsed, text, 'timeline', queue, dryRun, isDuplicateCopy, {
        matchedUrl,
        verifyByUrl: true, // round 10: the timeline walk already navigates freely by URL (resumeTimelineAtTime), so a post-trash verification goto fits its model -- see verifyTrashByUrl's own header for why this is opt-in, not universal
      });
      if (guardFailed) {
        // Viewer/panel moved before we could trash -- job untouched (still
        // queued), nothing was deleted. Re-read whatever is CURRENTLY
        // showing and reprocess it fresh next iteration.
        text = await readPanelText(page);
        advancedByDelete = true;
      } else {
        if (!isDuplicateCopy) {
          remaining = remaining.filter((j) => j !== job);
          matchedJobs.add(job);
        }
        if (!dryRun) {
          // ROUND 10: confirmAndTrash's own URL verification (moveToTrash,
          // verifyByUrl:true) already navigated the viewer to matchedUrl to
          // check for the trash-state banner -- the OLD "wait for Google's
          // own auto-advance" dance (waitForTimelineAdvanceConfirmed against
          // beforeTrashUrl) no longer applies, since we moved the viewer
          // OURSELVES for verification rather than trusting wherever
          // auto-advance would have gone. Either way (verified or not),
          // matchedUrl's own tile may now be gone from the grid (if it
          // really was trashed) -- resume-by-time is the only reliable way
          // back into the walk from here, exactly like round 6's "the
          // last-known tile is gone" case (shares its MAX_TIMELINE_RESUMES
          // budget and its own openInfoPanelOnce-can-throw risk, guarded
          // the same way recoverOrStop's own catch already is).
          resumeCount += 1;
          if (resumeCount > MAX_TIMELINE_RESUMES) {
            loud(
              `[timeline] BLOCKER: hit MAX_TIMELINE_RESUMES (${MAX_TIMELINE_RESUMES}) -- stopping rather than resuming again after a trash, ${remaining.length} job(s) still unmatched`
            );
            break;
          }
          try {
            const resumed = await resumeTimelineAtTime(page, lastKnownCaptureMs, visitedIds);
            if (!resumed) break; // resume-by-time found nothing older -- genuinely the end (requirement 3's own contract, round 6)
            text = await readPanelText(page);
            // STALENESS GUARD: resumeTimelineAtTime's own openInfoPanelOnce
            // accepts ANY filename it finds, including a STALE one still
            // showing the JUST-TRASHED photo's own content for the first
            // few reads after arriving at a new identity -- the exact live
            // lag waitForTimelineAdvanceConfirmed's Phase A already handles
            // for the ArrowRight-advance path (see its own header); this is
            // the SAME lag, reached via resume instead. Poll here the same
            // way, comparing against the just-trashed job's OWN filename,
            // so a stale read is never mistaken for the resumed photo's
            // real content -- caught by running the pre-existing "3
            // consecutive stale-filename reads" test after this round's
            // rewrite, not by inspection.
            const staleDeadline = Date.now() + (FAST_DELAYS ? 30 : 8000);
            while (filenamesAgree(parsePanelText(text).filename, job.filename) && Date.now() < staleDeadline) {
              await pollDelay();
              text = await readPanelText(page);
            }
            advancedByDelete = true;
          } catch (resumeErr) {
            if (isPageClosedError(page, resumeErr)) throw resumeErr;
            // resumeTimelineAtTime's own openInfoPanelOnce throws when it
            // FOUND a real, older tile but couldn't read it -- NOT the end
            // of the library, just another unreadable photo (round 4/8's
            // "must not end the walk" rule applies here too). page.url()
            // is still valid at this point: openFirstTile already
            // succeeded, opening the tile, before openInfoPanelOnce's own
            // poll gave up and threw.
            unreadableCount += 1;
            const unreadableUrl = page.url();
            unreadableUrls.add(unreadableUrl);
            loud(
              `[timeline] UNREADABLE photo ${steps + 1} (url ${unreadableUrl}) — skipped, a later pass will retry`
            );
            text = '';
            advancedByDelete = true;
          }
        }
      }
    }

    if (!advancedByDelete) {
      let next = await advanceTimelinePhotoView(page, text, `[timeline photo ${steps}]`);
      // ROUND 6 (2026-09-25 live finding, recoverOrStop's own header above):
      // a failed advance is no longer given up on after a single resume
      // attempt -- id-based resume can itself fail (the last-known photo's
      // tile is GONE, e.g. it was just trashed) and previously that meant
      // "genuinely the end" even when 57 real jobs were still pending back
      // to March. Loop through recovery attempts (bounded by recoverOrStop's
      // own MAX_TIMELINE_RESUMES budget check, so this always terminates)
      // until either a usable `next` is in hand or recoverOrStop itself says
      // to stop.
      let giveUp = false;
      while (next == null && !giveUp) {
        const recovery = await recoverOrStop(`[timeline photo ${steps}]`);
        if (recovery === 'stop') {
          stoppedPastOldest = true;
          giveUp = true;
        } else if (!recovery) {
          giveUp = true; // requirement 3: resume-by-time found nothing older -- genuinely the end
        } else {
          text = recovery.text;
          if (recovery.alreadyAdvanced) {
            // resume-by-TIME already landed on a DIFFERENT, not-yet-processed
            // older photo -- nothing to advance past, process it directly
            // (same shape a normal successful advance returns, so the
            // unreadable/else branch below handles it identically).
            next = { text, unreadable: false };
          } else {
            // resume-by-ID reopened the SAME last-known photo -- still need
            // to move PAST it. If this ALSO fails, the loop goes right back
            // into recoverOrStop, which will fall through to resume-by-TIME
            // this time (id-resume finding the exact same tile again is not
            // expected to succeed twice in a row where it just failed to
            // advance, but even if it does, this only costs one more bounded
            // iteration before falling through).
            next = await advanceTimelinePhotoView(page, text, `[timeline photo ${steps}]`);
          }
        }
      }
      if (giveUp) break;
      if (next.unreadable) {
        // LIVE FINDING 2026-09-24 (round 4): a photo whose panel never
        // becomes readable, even after the full bounded recovery window
        // (waitForTimelineAdvanceConfirmed's own header), must NEVER end
        // the walk -- the URL DID change, this is a real, different photo,
        // we simply couldn't read it this pass. A live run wrongly
        // declared EXHAUSTED with 103 jobs still pending (real photos
        // going back to March) over exactly this. Count it loudly and
        // keep walking from here -- `text=''` means the next loop
        // iteration finds no filename (never guesses a match) and moves
        // straight on to advancing again.
        unreadableCount += 1;
        unreadableUrls.add(next.url);
        loud(`[timeline] UNREADABLE photo ${steps + 1} (url ${next.url}) — skipped, a later pass will retry`);
        text = '';
      } else {
        text = next.text;
      }
    }
    } catch (err) {
      // See the try block's own header above. A genuine infra failure (page
      // closed / CDP gone) is not a per-photo quirk -- it must propagate all
      // the way up to runTimelineWalk's dedicated isPageClosedError branch,
      // never be treated as "just this one photo went wrong".
      if (isPageClosedError(page, err)) throw err;
      loud(`[timeline] BLOCKER: unexpected error on photo ${steps} -- ${err.stack || err}`);
      if (job && !dryRun && queue.getById(job.id)?.status === 'queued') {
        // Only touch it if it's STILL genuinely queued -- `job` can be a
        // duplicate copy (from matchedJobs) whose FIRST copy already
        // confirmed 'trashed' earlier in this same walk; overwriting that
        // to needs_review here would be exactly the "rewrite a real trash
        // back to error" bug runTimelineWalk's own top-level catch already
        // guards against (see its comment) -- the same rule applies here,
        // one level down.
        queue.update(job.id, {
          status: 'needs_review',
          comparison: { reason: `unexpected error while matching/trashing this photo: ${err.message || err}` },
          attempts: job.attempts + 1,
        });
        loud(`[needs_review] ${job.filename}: unexpected error, see the BLOCKER line above`);
      }
      if (job) {
        // Whether or not the queue update above actually ran (a duplicate
        // copy's needs_review is skipped, but it should still stop being
        // hunted for further copies after an error this walk can't explain),
        // drop it from further consideration this walk -- retrying the same
        // broken photo/job pairing every iteration would just repeat the
        // same failure forever.
        remaining = remaining.filter((j) => j !== job);
        matchedJobs.delete(job);
      }
      // The viewer's state after an arbitrary mid-step exception is unknown
      // -- never assume `text`/the open photo are still trustworthy. Fall
      // back to the SAME recoverOrStop the ArrowRight-advance branch uses
      // (shared bounded budget, MAX_TIMELINE_RESUMES; round 6: also falls
      // back to resume-by-TIME when the last-known tile is gone) to re-find
      // a usable photo and keep walking, rather than declaring the whole
      // walk dead over one photo's failure.
      // recoverOrStop itself can throw (resumeTimelineAt's own internal
      // openInfoPanelOnce call has the SAME 15s "never found a filename"
      // throw contract as the try block above, not a graceful null return)
      // -- a SECOND exception here, while already inside this catch, must
      // not crash the whole walk either. Caught by writing a test where the
      // photo the exception happened on is ALSO permanently unreadable via
      // every resume path (a real, if narrow, live possibility): without
      // this its own try/catch, that second throw propagated straight out
      // of runTimelineWalk uncaught.
      let recovery;
      try {
        recovery = await recoverOrStop(`[timeline photo ${steps}]`);
      } catch (recoveryErr) {
        if (isPageClosedError(page, recoveryErr)) throw recoveryErr;
        loud(`[timeline] BLOCKER: recovery itself failed on photo ${steps} -- ${recoveryErr.stack || recoveryErr}`);
        break;
      }
      if (recovery === 'stop') {
        stoppedPastOldest = true;
        break;
      }
      if (!recovery) break;
      text = recovery.text;
      // Unlike the ArrowRight-branch, this catch doesn't need to distinguish
      // `alreadyAdvanced` -- either way the walk simply re-enters the loop
      // from the top and reprocesses whatever recoverOrStop landed on, which
      // is correct for BOTH cases here (an id-resume's SAME last-known photo
      // was never actually matched/trashed before the exception -- see the
      // needs_review handling above -- so reprocessing it is exactly right,
      // not redundant the way it would be after a normal successful advance).
    }
  }

  console.log(`[timeline] summary: ${steps} photo(s) visited, ${matchedCount} matched, ${unreadableCount} unreadable`);

  if (remaining.length > 0) {
    if (boundHit) {
      console.log(`[timeline] ABANDONED: MAX_TIMELINE_PHOTOS (${MAX_TIMELINE_PHOTOS}) reached, ${remaining.length} job(s) still unmatched`);
    } else if (stoppedPastOldest) {
      console.log(
        `[timeline] reached more than ${TIMELINE_STOP_BUFFER_DAYS} day(s) past the oldest pending job's date — stopping, ` +
          `${remaining.length} job(s) still unmatched`
      );
    } else {
      console.log(`[timeline] EXHAUSTED: ${steps} photo(s) visited (end of library), ${remaining.length} job(s) still unmatched`);
    }
  }

  return { stillUnmatched: remaining, unreadableUrls: [...unreadableUrls] };
}

/**
 * REVISIT PASS (round 9, 2026-09-25 live finding): live run 11 logged 186
 * UNREADABLE photos, 8 jobs never read at all -- but one of those exact URLs
 * (a Live Photo, "Turn on motion" + "People / 1 face available to add"
 * sections above Details -- a heavier page than an ordinary photo) turned
 * out to BE one of the pending jobs, and Oliver's own direct probe
 * (page.goto() straight to the URL) read its filename cleanly on the FIRST
 * attempt, ~1.5s in. Direct navigation reads reliably exactly where the
 * in-viewer ArrowRight walk's own bounded recovery (waitForTimelineAdvance-
 * Confirmed's MAX_PANEL_RECOVERY_ROUNDS) sometimes never resolves at all.
 *
 * For each URL: goto() it (a live probe TIMED OUT at 30s -- the default
 * Playwright navigation timeout was too tight for this specific, heavier
 * page shape, so this uses a 60s timeout instead), then reuses
 * openInfoPanelOnce UNCHANGED -- the exact same open-if-closed / poll-if-
 * loading / never-toggle-while-loading machinery (see its own header,
 * round 8) the main walk already trusts, not a second implementation of the
 * same logic. Once readable, runs the SAME findMatchingJob + confirmAndTrash
 * path walkTimeline uses, including duplicate copies (the same matchedJobs
 * convention: a job stays a candidate after its first trash, so a further
 * copy at a LATER url in the list still gets found).
 *
 * A goto() that times out or throws for any other reason is caught and
 * logged, never crashes the pass -- one bad URL must not cost every other
 * one a chance (see the "goto timeout on one URL doesn't stop the pass"
 * test). A genuine isPageClosedError (CDP/tab gone) is the one exception
 * that still propagates -- not a per-URL quirk, an infra failure the caller
 * needs to know about.
 *
 * Returns { stillUnmatched } plus the counts revisitUnreadable's own caller
 * needs for its summary line.
 */
export async function revisitUnreadable(page, urls, pendingJobs, queue, { dryRun }) {
  // huntDuplicates: the revisit pass keeps going after every job is matched, so
  // a duplicate copy of an already-trashed job sitting later in the list is
  // still found (same convention walkTimeline's main loop uses).
  const { remaining, revisitedCount, readCount, matchedCount } = await visitPhotoUrls(page, urls, pendingJobs, queue, {
    dryRun,
    tag: 'revisit',
    confirmLabel: 'revisit',
    huntDuplicates: true,
  });
  console.log(
    `[revisit] summary: ${revisitedCount} revisited, ${readCount} read, ${matchedCount} matched, ${revisitedCount - readCount} still unreadable`
  );
  return { stillUnmatched: remaining };
}

/**
 * Per-URL body shared by revisitUnreadable and the date search's `direct` walk:
 * page.goto(url) -> openInfoPanelOnce -> readPanelText -> findMatchingJob ->
 * confirmAndTrash. The code's own revisit notes found direct navigation reads
 * reliably where clicking a (virtualized, possibly unmounted) tile or stepping
 * ArrowRight does not. A per-URL failure (goto error, panel never readable) is
 * logged and skipped, never run-fatal; page-closed errors propagate.
 *
 * `searchScoped`: the URLs are search-scoped viewer URLs
 * (/search/<token>/photo/<id>). Those answer "Photo not found" once the item is
 * trashed (measured live 2026-10-16), so the trash is verified against the
 * plain /photo/<id> form, and matchedUrl is page.url() as the browser settled
 * on it (the safety guard compares against that), not the requested string.
 */
/**
 * One goto + panel read of a single URL. Returns the panel text (guaranteed to
 * hold a filename) or null after logging why it failed. Page-closed errors
 * propagate. Uses openInfoPanelOnce's OWN returned text rather than a second
 * readPanelText -- see the comment in visitPhotoUrls for the race that fixes.
 */
async function readUrlOnce(page, url, label) {
  try {
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 60000 });
  } catch (err) {
    if (isPageClosedError(page, err)) throw err; // genuine infra failure -- must propagate, never swallowed as "just this URL"
    console.log(`${label} → goto failed (${err.message || err})`);
    return null;
  }
  try {
    return await openInfoPanelOnce(page);
  } catch (err) {
    // openInfoPanelOnce's own 15s-bounded throw ("info panel never produced
    // filename text") means this URL is unreadable this time.
    console.log(`${label} → still unreadable (${err.message || err})`);
    return null;
  }
}

async function visitPhotoUrls(page, urls, pendingJobs, queue, { dryRun, tag, confirmLabel, huntDuplicates, searchScoped = false }) {
  let remaining = [...pendingJobs];
  const matchedJobs = new Set();
  let revisitedCount = 0;
  let readCount = 0;
  let matchedCount = 0;
  const unreadableUrls = []; // still unreadable after the retry: the caller must not record "absent" while any exist

  for (let i = 0; i < urls.length; i++) {
    // Once nothing is left to find, stop early rather than burning the rest of
    // the URL list for nothing. With huntDuplicates, also wait out the
    // duplicate-copy hunt (matchedJobs non-empty = keep going).
    if (remaining.length === 0 && (!huntDuplicates || matchedJobs.size === 0)) break;
    const url = urls[i];
    revisitedCount += 1;

    // One retry (a fresh goto) before a URL is given up on. dry5 (2026-10-25):
    // 6 of 107 direct visits came back "(no filename)". CAUSE: openInfoPanelOnce
    // returns only once it has SEEN a filename, but this code then threw that
    // text away and called readPanelText a second, independent time; the panel
    // can re-render or close between the two reads, so the second one came back
    // empty on a photo whose panel had just been read fine (the log had 0
    // goto/throw failures, only "(no filename)"). Fixed by using the text
    // openInfoPanelOnce returns (readUrlOnce). The retry covers the remaining
    // genuine failures (goto error, panel never filled in within 15s).
    let text = null;
    for (let attempt = 1; attempt <= 2 && text == null; attempt++) {
      text = await readUrlOnce(page, url, `[${tag}] ${i + 1}/${urls.length} ${url}${attempt > 1 ? ' (retry)' : ''}`);
    }
    if (text == null) {
      unreadableUrls.push(url);
      continue;
    }
    readCount += 1;
    const parsed = parsePanelText(text);
    console.log(`[${tag}] ${i + 1}/${urls.length} ${url} → ${parsed.filename}`);

    const candidateJobs = matchedJobs.size > 0 ? [...remaining, ...matchedJobs] : remaining;
    const job = findMatchingJob(candidateJobs, parsed);
    if (!job) continue;

    matchedCount += 1;
    const isDuplicateCopy = matchedJobs.has(job);
    // round 10 SAFETY: we just goto()'d straight to this URL and read this
    // exact filename -- verifyByUrl fits since we already navigate freely by URL.
    const matchedUrl = searchScoped ? page.url() : url;
    const photoId = photoIdFromUrl(matchedUrl);
    const { guardFailed } = await confirmAndTrash(page, job, parsed, text, confirmLabel, queue, dryRun, isDuplicateCopy, {
      matchedUrl,
      verifyByUrl: true,
      ...(searchScoped && photoId ? { verifyUrl: `https://photos.google.com/photo/${encodeURIComponent(photoId)}` } : {}),
    });
    if (guardFailed) continue; // job untouched -- next URL in the list, unaffected
    if (!isDuplicateCopy) {
      remaining = remaining.filter((j) => j !== job);
      matchedJobs.add(job);
    }
  }
  return { remaining, revisitedCount, readCount, matchedCount, unreadableUrls };
}

/**
 * Top-level driver for `--walk=timeline` -- runs walkTimeline ONCE across
 * every pending job (no per-date grouping/looping needed: the photo-viewer
 * walk covers the whole library in one continuous pass, oldest to newest),
 * then marks anything still unmatched as needs_review with a reason
 * distinct from date search's own ("no filename match for <date> (+/-1
 * day)") -- so a human triaging needs_review can tell "search never found
 * this photo at all" (the old reason, still produced by --walk=photo/grid)
 * apart from "the photo viewer walked all the way past this job's date and
 * never confirmed a filename match" (this one), which point at different
 * follow-ups (search's date math vs. a genuinely missing/miscategorized
 * photo).
 *
 * Error handling mirrors runDateGroups' own two branches (isPageClosedError
 * vs. any other throw) for the same reasons given there -- see its comments.
 */
export async function runTimelineWalk(page, jobs, queue, { dryRun }) {
  let unmatched = [...jobs];
  try {
    const { stillUnmatched, unreadableUrls } = await walkTimeline(page, unmatched, queue, { dryRun });
    unmatched = stillUnmatched;
    // ROUND 9 (2026-09-25 live finding): after the main walk ends normally
    // (EXHAUSTED / stopped past the oldest job / MAX_TIMELINE_PHOTOS --
    // never after a page-closed throw, handled entirely separately below),
    // any job still unmatched gets one more chance via revisitUnreadable's
    // own header for the live evidence this exists for -- direct navigation
    // reads reliably where the in-viewer walk sometimes never resolves a
    // photo's panel at all.
    if (unmatched.length > 0 && unreadableUrls.length > 0) {
      const { stillUnmatched: afterRevisit } = await revisitUnreadable(page, unreadableUrls, unmatched, queue, { dryRun });
      unmatched = afterRevisit;
    }
  } catch (err) {
    if (isPageClosedError(page, err)) {
      // Nothing was learned about any in-flight job -- everything not
      // already resolved to trashed/needs_review by walkTimeline's own
      // queue.update() calls simply stays 'queued' for the next run.
      const processed = jobs.filter((j) => queue.getById(j.id)?.status !== 'queued').length;
      console.log(
        `[timeline] browser tab went away mid-run — ${processed} job(s) processed before that, ` +
          `${jobs.length - processed} left queued for the next run.`
      );
      return;
    }
    if (!dryRun) {
      // Same "only touch what's still genuinely queued" rule as
      // runDateGroups -- walkTimeline updates the queue job-by-job as it
      // goes, so `unmatched` can still list jobs already resolved to
      // trashed/needs_review before the throw; blindly marking all of
      // `unmatched` as 'error' would rewrite a real trash back to error.
      for (const job of unmatched) {
        if (queue.getById(job.id)?.status !== 'queued') continue;
        queue.update(job.id, { status: 'error', error: String(err.message || err), attempts: job.attempts + 1 });
      }
    }
    throw err; // stop the whole run, no silent retry loop
  }

  for (const job of unmatched) {
    if (dryRun) {
      console.log(`[dry-run needs_review] ${job.filename}: walked the photo viewer past this job's date with no filename match`);
    } else {
      queue.update(job.id, {
        status: 'needs_review',
        comparison: { reason: "walked the photo viewer past this job's date with no filename match" },
        attempts: job.attempts + 1,
      });
      console.log(`[needs_review] ${job.filename}: walked the photo viewer past this job's date with no filename match`);
    }
  }
}

/**
 * Standalone entry for `--revisit-file PATH` (round 9): runs ONLY
 * revisitUnreadable, against currently queued jobs, reading one URL per
 * line from `filePath` -- lets Oliver feed back the exact "[timeline]
 * UNREADABLE photo ... (url ...)" URLs a PREVIOUS full walk already
 * printed, without paying for another multi-thousand-photo walk just to
 * re-collect the same list (live run 11 alone logged 186 of them).
 */
export async function runRevisitFromFile(page, filePath, jobs, queue, { dryRun }) {
  const urls = readFileSync(filePath, 'utf8')
    .split('\n')
    .map((line) => line.trim())
    .filter(Boolean);
  if (urls.length === 0) {
    console.log(`[revisit] ${filePath} contained no URLs -- nothing to do`);
    return;
  }
  console.log(`[revisit] standalone run: ${urls.length} URL(s) from ${filePath}, ${jobs.length} queued job(s)`);
  const { stillUnmatched } = await revisitUnreadable(page, urls, jobs, queue, { dryRun });
  for (const job of stillUnmatched) {
    const reason = `revisit pass (${urls.length} URL(s) from --revisit-file) found no filename match`;
    if (dryRun) {
      console.log(`[dry-run needs_review] ${job.filename}: ${reason}`);
    } else {
      queue.update(job.id, { status: 'needs_review', comparison: { reason }, attempts: job.attempts + 1 });
      console.log(`[needs_review] ${job.filename}: ${reason}`);
    }
  }
}

// ============================================================================
// Reconcile ("Clean up Google") worker modes — see lib/reconcile.mjs's module
// header for the feature-level contract. Two modes, dispatched from parseArgs:
//
//   --reconcile-scan=<YYYY-MM>  READ-ONLY. Searches each calendar day of the
//                               month (±1 day) in Google Photos and PASSIVELY
//                               captures Google's own listing responses
//                               (batchexecute) while scrolling; items with no
//                               manifest entry at the same capture time and
//                               dimensions are recorded as candidates.
//                               Never opens a photo, never trashes.
//   --reconcile-trash=<YYYY-MM> For each candidate the user confirmed, re-open
//                               the photo and MOVE IT TO GOOGLE TRASH (never
//                               permanent-delete) — only after re-reading the
//                               panel and re-confirming identity (filename, or
//                               for filename-less candidates: filename off the
//                               manifest + capture time + dimensions).
//
// Unlike the mirror-job walk above, these modes take an explicit `store` (a
// ReconcileStore) so tests can inject one on a temp dir and a fake page; the
// CLI entry point (reconcileEntry) wires the real store + CDP page.
// ============================================================================

/** "2026-03" -> "March 2026", the month-wide query typed into Google Photos search. */
function monthSearchQuery(month) {
  return formatSearchDate(`${month}-01`).replace(/ \d+,/, '');
}

/**
 * Read-only scan of one month. NEVER calls moveToTrash (the whole point of
 * this mode is to produce candidates for a human to review first). Loads the
 * manifest once up front; if it is absent there is nothing to diff against,
 * so log and return without writing any status.
 */
export async function runReconcileScan(page, month, store, { fetchImpl = null } = {}) {
  const manifest = store.loadManifest(month);
  if (manifest == null) {
    console.log(`[reconcile-scan] no manifest for ${month} — nothing to diff against`);
    return;
  }

  // PASSIVE CAPTURE: Google's own listing responses (batchexecute) carry
  // per-item capture time + dimensions, so nothing is ever opened (the old
  // open-every-photo-to-read-its-filename scan cost ~6s/photo and dropped
  // photos whose tiles unmounted mid-scroll). We only LISTEN; we never issue a
  // request of our own through the browser. The handler is attached before the
  // first search so no response is missed.
  const itemsByKey = new Map();
  const pending = new Set();
  let responsesParsed = 0;
  const onResponse = (response) => {
    if (!LISTING_URL_PATTERN.test(response.url())) return;
    const work = (async () => {
      let body;
      try {
        body = await response.text();
      } catch (err) {
        // Redirects/aborted requests have no body; that is not a listing, but say so.
        loud(`[reconcile-scan] could not read a batchexecute response body: ${err.message || err}`);
        return;
      }
      const items = parseListingBody(body);
      responsesParsed += 1;
      mergeItems(itemsByKey, items);
    })();
    pending.add(work);
    work.finally(() => pending.delete(work));
  };
  const settle = async () => {
    while (pending.size > 0) await Promise.all([...pending]);
  };
  page.on('response', onResponse);

  try {
    // ONE month-wide search ("March 2026") instead of one search per day. Live
    // 2026-10-01: per-day searches were flaky (Google answered "No results" for
    // days that have photos, and the margin days cost 20s each when empty),
    // while the month query returns every day's items through one lazily
    // loaded list in ~6s (94 in-month items vs 84 for the per-day sweep).
    const query = monthSearchQuery(month);
    console.log(`[reconcile-scan] searching "${query}"`);
    await searchByQuery(page, query);
    await settle();
    // Scroll only to make Google load the rest of the list (nothing is
    // opened). Stop after RECONCILE_FRUITLESS_SCROLLS consecutive scrolls that
    // add neither a new media key nor a new tile; RECONCILE_MAX_SCROLLS is a
    // hard cap so a list that never stops growing cannot loop forever.
    const tileKeys = new Set((await collectResultTiles(page)).map(tileIdentity));
    let fruitless = 0;
    let scrolls = 0;
    while (fruitless < RECONCILE_FRUITLESS_SCROLLS && scrolls < RECONCILE_MAX_SCROLLS) {
      const keysBefore = itemsByKey.size;
      await scrollResults(page);
      scrolls += 1;
      await settle();
      let newTiles = false;
      for (const t of await collectResultTiles(page)) {
        const k = tileIdentity(t);
        if (!tileKeys.has(k)) {
          tileKeys.add(k);
          newTiles = true;
        }
      }
      fruitless = itemsByKey.size > keysBefore || newTiles ? 0 : fruitless + 1;
    }
    if (fruitless < RECONCILE_FRUITLESS_SCROLLS) {
      loud(`[reconcile-scan] "${query}": still loading after ${scrolls} scrolls — stopped at the cap, listing may be incomplete`);
    }
    console.log(`[reconcile-scan] "${query}": ${scrolls} scrolls, ${tileKeys.size} tiles, ${responsesParsed} listing responses, ${itemsByKey.size} items`);
    if (tileKeys.size > 0 && responsesParsed === 0) {
      loud(`[reconcile-scan] tiles rendered but NO listing response was captured — the scan is unverified`);
    }
  } finally {
    page.off('response', onResponse);
  }

  const inMonth = filterItemsToMonth([...itemsByKey.values()], month);
  const { candidates, matched } = matchListingToManifest(manifest, inMonth);
  console.log(`[reconcile-scan] ${itemsByKey.size} items seen, ${inMonth.length} in ${month}, ${manifest.length} on phone, ${matched.length} matched, ${candidates.length} candidates`);
  // Thumbnails go through the browser's request context (Node's own fetch to
  // the CDN failed at network level, ~40s per attempt, live 2026-10-01), a few
  // seconds max each, THUMB_CONCURRENCY at a time.
  const fetchThumb = fetchImpl ?? (async (url) => {
    const res = await page.request.get(url, { timeout: THUMB_TIMEOUT_MS });
    return { ok: res.ok(), status: res.status(), arrayBuffer: () => res.body() };
  });
  const results = [];
  const thumbTargets = [...candidates, ...matched];
  for (let i = 0; i < thumbTargets.length; i += THUMB_CONCURRENCY) {
    results.push(
      ...(await Promise.all(
        thumbTargets.slice(i, i + THUMB_CONCURRENCY).map(async ({ thumbUrl, photoId }) => {
          try {
            const res = await fetchThumb(`${thumbUrl}=w400`);
            if (!res.ok) throw new Error(`HTTP ${res.status}`);
            return Buffer.from(await res.arrayBuffer());
          } catch (err) {
            loud(`[reconcile-scan] thumbnail fetch failed for ${photoId}: ${err.message || err} — candidate kept without a thumbnail`);
            return null;
          }
        })
      ))
    );
  }
  thumbTargets.forEach(({ photoId }, i) => {
    if (results[i]) store.saveThumb(month, photoId, results[i]);
  });
  candidates.forEach(({ thumbUrl, ...candidate }) => {
    store.appendCandidate(month, { ...candidate, status: 'candidate' });
    console.log(`[reconcile-scan] candidate ${candidate.photoId} captured ${new Date(candidate.captureDateMs).toISOString()}`);
  });
  store.saveMatched(month, matched.map(({ thumbUrl, ...m }) => m));
  store.saveScanVersion(month);
  store.saveStatus(month, 'ready');
}

/**
 * Safety gate for a filename-less (listing-scan) reconcile candidate: returns
 * why it must NOT be trashed, or null when it may. `parsed` is
 * parsePanelText of the re-opened photo. The panel's capture time has only
 * minute resolution, hence the 60s tolerance.
 */
export function listingCandidateGateProblem(candidate, parsed, manifest) {
  if (parsed.filename == null) return 'has no readable filename';
  if (manifest == null) return 'has no manifest to re-check the filename against';
  if (diffGoogleVsManifest(manifest, [{ filename: parsed.filename, cameraModel: null }]).candidates.length !== 1) {
    return `re-read as "${parsed.filename}", which is on the phone`;
  }
  if (parsed.captureDateMs == null || Math.abs(parsed.captureDateMs - candidate.captureDateMs) >= 60000) {
    return `capture time ${parsed.captureDateMs ?? '(none)'} disagrees with the stored ${candidate.captureDateMs}`;
  }
  if (!dimensionsAgree(parsed.pixelWidth, parsed.pixelHeight, candidate.pixelWidth, candidate.pixelHeight)) {
    return `dimensions ${parsed.pixelWidth}x${parsed.pixelHeight} disagree with the stored ${candidate.pixelWidth}x${candidate.pixelHeight}`;
  }
  return null;
}

/** Capture-time (60s, panel is minute-resolution) and dimension agreement for a duplicate; null when fine. */
function duplicateTimeDimsProblem(candidate, parsed) {
  if (parsed.captureDateMs == null || Math.abs(parsed.captureDateMs - candidate.captureDateMs) >= 60000) {
    return `capture time ${parsed.captureDateMs ?? '(none)'} disagrees with the stored ${candidate.captureDateMs}`;
  }
  if (!dimensionsAgree(parsed.pixelWidth, parsed.pixelHeight, candidate.pixelWidth, candidate.pixelHeight)) {
    return `dimensions ${parsed.pixelWidth}x${parsed.pixelHeight} disagree with the stored ${candidate.pixelWidth}x${candidate.pixelHeight}`;
  }
  return null;
}

/**
 * LOAD-BEARING sibling check for a DUPLICATE candidate (`duplicateOf` set by
 * the server's confirm): the candidate is one Google copy of a phone photo
 * that is being KEPT, so trashing it is only safe while another Google copy
 * (the sibling) still exists. The server verified that at confirm time, but
 * the sibling can be deleted/trashed between scan and trash; without this
 * live re-check we could trash the last Google copy of a photo that is still
 * on the phone. Opens the sibling, and requires it to be readable, to carry a
 * filename agreeing with the candidate's, and to NOT be in Google trash
 * (same "until permanently deleted" banner verifyTrashByUrl relies on).
 * Returns why the candidate must not be trashed, or null. Any thrown error
 * (except a closed page) is a refusal, never a pass.
 */
async function duplicateSiblingProblem(page, candidate) {
  // filenamesAgree('', '') is true, so empty names must be refused explicitly.
  if (typeof candidate.filename !== 'string' || candidate.filename === '') return 'has no stored filename to compare the sibling against';
  const siblingUrl = `https://photos.google.com/photo/${candidate.duplicateOf}`;
  try {
    await page.goto(siblingUrl, { waitUntil: 'domcontentloaded' });
    await openInfoPanelOnce(page);
    const parsed = parsePanelText(await readPanelText(page));
    const inTrash = /\/trash\//i.test(page.url()) ||
      (await page.locator('text=/until permanently deleted/i').first().isVisible().catch(() => false));
    if (inTrash) return `kept sibling ${candidate.duplicateOf} is in Google trash`;
    if (typeof parsed.filename !== 'string' || parsed.filename === '') return `kept sibling ${candidate.duplicateOf} has no readable filename`;
    if (!filenamesAgree(parsed.filename, candidate.filename)) {
      return `kept sibling ${candidate.duplicateOf} reads "${parsed.filename}", not "${candidate.filename}"`;
    }
    return null;
  } catch (err) {
    if (isPageClosedError(page, err)) throw err;
    return `kept sibling ${candidate.duplicateOf} unreadable — ${err.message || err}`;
  }
}

/**
 * Trash pass over the candidates the user confirmed (status 'queued'). The
 * SAFETY GATE is the whole point: before any moveToTrash, re-open the photo
 * and re-read its CURRENT filename, and only trash if it still agrees with the
 * stored candidate. A mismatch means the photo changed (or the candidate was
 * stale) — record needs_review and never touch it, rather than trashing
 * whatever is now at that URL on an old snapshot's authority. NEVER
 * permanent-deletes (moveToTrash only ever uses the trash dialog).
 *
 * `moveToTrash: trash` is a TEST SEAM only: moveToTrash has its own inner
 * stillOnMatchedPhoto guard that would also refuse a mismatched photo, so a
 * test can't tell which layer stopped it. Injecting a spy lets the tests prove
 * THIS gate keeps moveToTrash from ever being called. Production omits it.
 */
export async function runReconcileTrash(page, month, store, { moveToTrash: trash = moveToTrash } = {}) {
  const candidates = store.listCandidates(month).filter((c) => c.status === 'queued');
  for (const candidate of candidates) {
    const photoId = candidate.photoId;
    // Absolute permalink (the same shape verifyTrashByUrl/resumeTimelineAt
    // navigate to) rather than a relative './photo/<id>': a fresh page can
    // resolve it without a prior openPhotosHome, and the fake page's direct
    // photo-URL open models the exact live behaviour this depends on.
    const matchedUrl = `https://photos.google.com/photo/${photoId}`;
    if (candidate.duplicateOf != null) {
      const problem = await duplicateSiblingProblem(page, candidate);
      if (problem != null) {
        loud(`[reconcile-trash] SAFETY: duplicate ${photoId} ${problem} — marking needs_review instead of trashing`);
        store.updateCandidateStatus(month, photoId, 'needs_review');
        continue;
      }
    }
    await page.goto(matchedUrl, { waitUntil: 'domcontentloaded' });

    // openInfoPanelOnce THROWS (its documented "selector/UI drift" contract)
    // when a photo's panel never yields a filename — a deleted-from-Google or
    // otherwise unreadable photo. For a trash pass that is not an abort-worthy
    // error, it is exactly the "current filename is null" case the safety gate
    // below exists to record as needs_review: never trash on an unreadable
    // photo, and never let one dead photo kill the rest of the month.
    let panelTextBefore;
    try {
      await openInfoPanelOnce(page);
      panelTextBefore = await readPanelText(page);
    } catch (err) {
      loud(`[reconcile-trash] SAFETY: candidate ${candidate.filename} unreadable — ${err.message || err} — marking needs_review instead of trashing`);
      store.updateCandidateStatus(month, photoId, 'needs_review');
      continue;
    }
    const currentFilename = parsePanelText(panelTextBefore).filename;

    // SAFETY GATE — re-verify identity before acting. Load-bearing: this is
    // what stops a stale candidate from trashing a DIFFERENT photo that now
    // lives at the same URL.
    if (candidate.filename != null) {
      if (currentFilename == null || (candidate.duplicateOf != null && currentFilename === '') || !filenamesAgree(currentFilename, candidate.filename)) {
        loud(`[reconcile-trash] SAFETY: candidate ${candidate.filename} re-read as "${currentFilename ?? '(none)'}" — identity changed, marking needs_review instead of trashing`);
        store.updateCandidateStatus(month, photoId, 'needs_review');
        continue;
      }
      if (candidate.duplicateOf != null) {
        const parsed = parsePanelText(panelTextBefore);
        const problem = duplicateTimeDimsProblem(candidate, parsed);
        if (problem != null) {
          loud(`[reconcile-trash] SAFETY: duplicate ${photoId} ${problem} — marking needs_review instead of trashing`);
          store.updateCandidateStatus(month, photoId, 'needs_review');
          continue;
        }
      }
    } else {
      // Listing-scan candidate: no stored filename. The photo must (a) yield a
      // filename now, (b) STILL be absent from the manifest by that filename,
      // and (c) agree with the stored capture time and dimensions, so a
      // /photo/<id> that resolves to some other photo can never be trashed.
      const parsed = parsePanelText(panelTextBefore);
      const problem = listingCandidateGateProblem(candidate, parsed, store.loadManifest(month));
      if (problem != null) {
        loud(`[reconcile-trash] SAFETY: candidate ${photoId} ${problem} — marking needs_review instead of trashing`);
        store.updateCandidateStatus(month, photoId, 'needs_review');
        continue;
      }
    }

    const { confirmed } = await trash(page, panelTextBefore, {
      matchedUrl,
      expectedFilename: candidate.filename ?? currentFilename,
      verifyByUrl: true,
    });
    store.updateCandidateStatus(month, photoId, confirmed ? 'trashed' : 'needs_review');
    console.log(`[reconcile-trash] ${photoId} → ${confirmed ? 'trashed' : 'needs_review'}`);
  }
  store.saveStatus(month, 'done');
}

/**
 * CLI entry point for either reconcile mode: connect to the CDP Chrome, open
 * a fresh tab, and dispatch. Mirrors runWorker's connection setup (gateway IP,
 * CDP relay, never browser.close()) but is a separate entry because reconcile
 * never touches the JobQueue and never groups by date.
 */
async function reconcileEntry(month, mode) {
  let gw;
  try {
    gw = getGatewayIp();
  } catch (err) {
    loud(`Could not determine WSL2 gateway IP: ${err.message}`);
    process.exitCode = 1;
    return;
  }
  const cdpUrl = `http://${gw}:9251`;
  const { chromium } = await import('playwright-core');
  let browser;
  try {
    browser = await chromium.connectOverCDP(cdpUrl, { timeout: CDP_CONNECT_TIMEOUT_MS });
  } catch (err) {
    loud(`BLOCKER: could not connect to CDP Chrome at ${cdpUrl} — ${err.message}`);
    process.exitCode = 1;
    return;
  }
  let page;
  let stopSignalCleanup = () => {};
  try {
    const context = browser.contexts()[0] ?? (await browser.newContext());
    page = await context.newPage();
    stopSignalCleanup = closePageOnSignal(page); // finally{} is skipped on SIGTERM
    const store = new ReconcileStore(RECONCILE_DIR);
    if (mode === 'scan') {
      await openPhotosHome(page); // the search box must be reachable before searchByDate
      await runReconcileScan(page, month, store);
    } else {
      // Trash navigates by absolute permalink, so no openPhotosHome needed —
      // the first goto lands directly on the photo.
      await runReconcileTrash(page, month, store);
    }
  } catch (err) {
    loud(`BLOCKER: worker error: ${err.stack || err}`);
    process.exitCode = 1;
  } finally {
    stopSignalCleanup();
    await page?.close().catch(() => {});
  }
}


// ---------------------------------------------------------------------------
// Trim-replace jobs (kind 'replace'): see lib/replace.mjs for the state
// machine and the safety ordering (upload + confirm BEFORE the original is
// trashed). Everything below is the Google Photos web UI side of it.
// ---------------------------------------------------------------------------

const execFileAsync = promisify(execFile);
const UPLOAD_MENU_ITEM = '[role=menuitem]:has-text("Import photos from your computer"), [aria-label="Import photos from your computer"]';
// Upload finished toast. Measured live 2026-10-16: "You backed up 1 item".
const UPLOAD_DONE_PATTERN = /You backed up \d+ items?/i;
const UPLOAD_FAILED_PATTERN = /couldn.t (?:be )?(?:upload|back up)|upload failed|can.t upload|storage is full|out of storage/i;
const UPLOAD_TIMEOUT_MS = 15 * 60 * 1000; // generous: 100MB+ clips over a home uplink
const REPLACE_FIND_PATIENCE_PASSES = 6; // after an upload, Google needs a while before the item is searchable
const REPLACE_FIND_PATIENCE_WAIT_MS = 10000;

/**
 * The open video's total length in seconds, from the player's <video>
 * element. Measured live 2026-10-16: the viewer plays inside a cross-origin
 * youtube.googleapis.com/embed iframe, so the main document has NO <video> and
 * no "0:04 / 0:05" control text; and the grid behind the viewer still holds
 * other tiles' "0:12" duration badges, so scanning the main DOM for clock text
 * reads the WRONG video. Playwright can evaluate inside the frame directly.
 * Polls because the frame mounts a moment after the viewer opens.
 */
async function readViewerDurationSec(page) {
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    // Several embed frames can coexist (measured: 2, the first one stale and
    // video-less), so take the NEWEST one that actually has a video.
    for (const frame of page.frames().filter((f) => f.url().includes('youtube.googleapis.com/embed')).reverse()) {
      const d = await frame.evaluate(() => document.querySelector('video')?.duration ?? null).catch(() => null);
      if (Number.isFinite(d) && d > 0) return d;
    }
    await sleep(FAST_DELAYS ? 5 : 500);
  }
  return null;
}

/**
 * Open every video tile whose capture time could be this job's (date search for
 * the job's UTC date, then -1/+1 day, like the delete flow) and hand each
 * opened viewer to `visitor({ tile, url, parsed, text, getDurationSec })`. The
 * first non-undefined return value stops the scan and is returned, leaving
 * that photo OPEN (the trash step needs to act on it in place).
 */
async function visitReplaceCandidates(page, job, visitor) {
  const jobDate = utcDateOf(job.creationDate);
  for (const dateStr of [jobDate, shiftDateDays(jobDate, -1), shiftDateDays(jobDate, 1)]) {
    await searchByDate(page, dateStr);
    // Pre-scroll so a virtualized grid has mounted the whole day (same
    // accumulate-by-identity approach processDateGroup uses).
    const seen = new Map();
    for (let scrolls = 0; scrolls <= MAX_SCROLL_ATTEMPTS_PER_DATE; scrolls++) {
      let added = false;
      for (const t of await collectResultTiles(page)) {
        if (!seen.has(tileIdentity(t))) { seen.set(tileIdentity(t), t); added = true; }
      }
      if (!added && scrolls > 0) break;
      await scrollResults(page);
    }
    const candidates = [...seen.values()].filter((t) => {
      const parsed = parseTileAriaLabel(t.ariaLabel);
      return parsed && parsed.mediaType === 'video' && offsetFits(parsed.wallClockAsUtcMs, job.creationDate);
    });
    if (VERBOSE) console.log(`[replace] ${formatSearchDate(dateStr)}: ${candidates.length} video tile(s) at the job's capture second`);
    for (const tile of candidates) {
      try {
        await openTile(page, tile);
      } catch (err) {
        if (err instanceof StaleTileError) continue; // grid shifted; the caller's retry re-scans
        throw err;
      }
      await openInfoPanelOnce(page);
      const text = await readPanelText(page);
      const parsed = parsePanelText(text);
      const verdict = await visitor({ tile, url: page.url(), parsed, text, getDurationSec: () => readViewerDurationSec(page) });
      if (verdict !== undefined) return verdict;
      await closeAnyOpenPhoto(page);
    }
  }
  return undefined;
}

/** /search/<token>/(top/)photo/<id> -> https://photos.google.com/photo/<id> (see verifyTrashByUrl for why). */
export function plainPhotoUrl(url) {
  const id = /\/photo\/([^/?#]+)/.exec(url)?.[1];
  if (!id) throw new Error(`no photo id in viewer url: ${url}`);
  return `https://photos.google.com/photo/${id}`;
}

/**
 * Hand `path` to the file chooser WITHOUT streaming its bytes over CDP.
 * chooser.setFiles(path) on a remote (connectOverCDP) browser base64s the file
 * through the websocket: a real 47MB trimmed video timed out at 30s on every
 * attempt, and Playwright refuses buffers over 50MB outright. The browser runs
 * on the Windows host, which can read WSL files, so copy the file to a Windows
 * path and tell the browser to attach it by path (DOM.setFileInputFiles).
 * The input is tagged then found through the DOM domain because Playwright's
 * ElementHandle does not expose its CDP node id. Returns the Windows-side copy,
 * which the caller must keep until the upload finishes (Chrome reads it lazily).
 */
async function setChooserFilesViaBrowserPath(page, chooser, path) {
  const winDir = '/mnt/c/Users/Public/picnic-stage';
  mkdirSync(winDir, { recursive: true });
  const winCopy = `${winDir}/${path.split('/').pop()}`;
  copyFileSync(path, winCopy);
  const { stdout } = await promisify(execFile)('wslpath', ['-w', winCopy]);
  const input = await chooser.element();
  await input.evaluate((el) => el.setAttribute('data-picnic-upload', '1'));
  const cdp = await page.context().newCDPSession(page);
  try {
    const { root } = await cdp.send('DOM.getDocument', { depth: -1, pierce: true });
    const { nodeId } = await cdp.send('DOM.querySelector', { nodeId: root.nodeId, selector: '[data-picnic-upload]' });
    if (!nodeId) throw new Error('upload file input not found in DOM');
    await cdp.send('DOM.setFileInputFiles', { files: [stdout.trim()], nodeId });
  } finally {
    await cdp.detach();
  }
  return winCopy;
}

/** Push `path` through Google Photos' "Import photos from your computer" and wait for its completion toast. */
async function uploadToGooglePhotos(page, path) {
  await openPhotosHome(page);
  await page.locator('[aria-label="Create and add photos"]').first().click();
  const [chooser] = await Promise.all([
    page.waitForEvent('filechooser', { timeout: 15000 }),
    page.locator(UPLOAD_MENU_ITEM).first().click(),
  ]);
  const winCopy = await setChooserFilesViaBrowserPath(page, chooser, path);
  try {
    const deadline = Date.now() + UPLOAD_TIMEOUT_MS;
    while (Date.now() < deadline) {
      await sleep(FAST_DELAYS ? 5 : 2000);
      const bodyText = await page.evaluate(() => document.body.innerText);
      if (UPLOAD_DONE_PATTERN.test(bodyText)) return;
      const failed = UPLOAD_FAILED_PATTERN.exec(bodyText);
      if (failed) throw new Error(`Google Photos reported an upload problem: "${failed[0]}"`);
    }
    throw new Error(`upload did not finish within ${UPLOAD_TIMEOUT_MS / 60000} minutes`);
  } finally {
    rmSync(winCopy, { force: true });
  }
}

/**
 * The browser-side ops for processReplaceJob. `stagingDir` holds the
 * metadata-fixed copy under its distinctive upload name.
 */
export function makeReplaceOps(page, { stagingDir = join(dirname(QUEUE_PATH), 'replace', 'staging') } = {}) {
  let justUploaded = false;
  return {
    async stage(job) {
      const uploadName = replaceUploadName(job.filename);
      mkdirSync(stagingDir, { recursive: true });
      // The name Google shows is the file's basename, so stage it in a per-job
      // directory under the exact upload name.
      const jobDir = join(stagingDir, job.id);
      mkdirSync(jobDir, { recursive: true });
      const path = join(jobDir, uploadName);
      rmSync(path, { force: true });
      await execFileAsync('ffmpeg', buildStageArgs({ input: job.replace.file, output: path, creationDate: job.creationDate }));
      return { path, uploadName };
    },

    /** Is the trimmed copy (matching name AND ~trimmed duration) in Google Photos? Patient right after an upload. */
    async findNew(job, staged) {
      const passes = justUploaded ? REPLACE_FIND_PATIENCE_PASSES : 1;
      for (let pass = 1; pass <= passes; pass++) {
        const found = await visitReplaceCandidates(page, job, async ({ url, parsed, getDurationSec }) => {
          if (!parsed.filename) return undefined;
          const durationSec = await getDurationSec();
          // Also accepts the original filename at the trimmed length: Google's
          // own iOS app may already have backed up the edit (see classifyReplaceCandidate).
          if (classifyReplaceCandidate({ filename: parsed.filename, durationSec }, job, staged.uploadName) !== 'trimmed') {
            if (parsed.filename.toLowerCase() === staged.uploadName.toLowerCase()) console.log(`[replace] ${staged.uploadName} found at ${url} but shows duration ${durationSec}s, expected ~${job.replace.durationSec.toFixed(1)}s -- not confirming it`);
            return undefined;
          }
          return { url, filename: parsed.filename, durationSec };
        });
        if (found) return found;
        if (pass < passes) await sleep(FAST_DELAYS ? 5 : REPLACE_FIND_PATIENCE_WAIT_MS);
      }
      return null;
    },

    async upload(job, staged) {
      await uploadToGooglePhotos(page, staged.path);
      justUploaded = true;
    },

    /** Find the ORIGINAL (same capture second, original filename, NOT the new copy) and Trash it, verified by URL. */
    async trashOriginal(job, newItem) {
      const outcome = await visitReplaceCandidates(page, job, async ({ url, parsed, text, getDurationSec }) => {
        if (plainPhotoUrl(url) === plainPhotoUrl(newItem.url)) return undefined;
        if (!parsed.filename || !filenamesAgree(parsed.filename, job.filename)) return undefined;
        // Name AND duration: a same-named item at the trimmed length is a trimmed
        // copy (e.g. backed up by Google's iOS app), never the original.
        const originalDurationSec = await getDurationSec();
        if (classifyReplaceCandidate({ filename: parsed.filename, durationSec: originalDurationSec }, job, replaceUploadName(job.filename)) !== 'original') return undefined;
        // Re-prove identity on a FRESH plain-URL load (no search filmstrip to go
        // stale) before anything is trashed: same name AND the longer duration.
        const plain = plainPhotoUrl(url);
        await page.goto(plain, { waitUntil: 'domcontentloaded' });
        await openInfoPanelOnce(page);
        const freshText = await readPanelText(page);
        const fresh = parsePanelText(freshText);
        const freshDurationSec = await getDurationSec();
        if (classifyReplaceCandidate({ filename: fresh.filename, durationSec: freshDurationSec }, job, replaceUploadName(job.filename)) !== 'original') {
          return { outcome: 'unverified', detail: `fresh load of ${plain} reads ${fresh.filename}/${freshDurationSec}s, not the original -- not trashing` };
        }
        const { confirmed, guardFailed } = await moveToTrash(page, freshText, { matchedUrl: plain, verifyByUrl: true, verifyUrl: plain });
        if (guardFailed) return { outcome: 'unverified', detail: 'viewer moved before the trash (guard refused)' };
        return confirmed
          ? { outcome: 'trashed', originalUrl: url, originalDurationSec }
          : { outcome: 'unverified', detail: 'trash not verified by URL' };
      });
      return outcome ?? { outcome: 'original_not_found', detail: `no video named ${job.filename} at the capture time` };
    },

    async cleanup(job) {
      rmSync(job.replace.file, { force: true });
      rmSync(join(stagingDir, job.id), { recursive: true, force: true });
    },
  };
}

/**
 * Run queued replace jobs in the already-open page. A closed tab leaves the
 * remaining jobs queued (nothing was learned); any other failure is handled
 * per-attempt inside processReplaceJob and ends in needs_review.
 */
export async function runReplaceJobs(page, jobs, queue, { dryRun = false, ops = makeReplaceOps(page) } = {}) {
  for (const job of jobs) {
    if (dryRun) {
      console.log(`[dry-run replace] ${job.filename}: would upload ${job.replace.file} then trash the original`);
      continue;
    }
    try {
      await processReplaceJob(job, queue, ops, { isFatal: (err) => isPageClosedError(page, err) });
    } catch (err) {
      if (isPageClosedError(page, err)) {
        console.log('[worker] browser tab went away mid-replace -- remaining replace job(s) stay queued for the next run.');
        return;
      }
      throw err;
    }
  }
}

export async function runWorker({ cap = DEFAULT_CAP, dryRun = false, walk = 'direct', revisitFile = null } = {}) {
  const queue = new JobQueue(QUEUE_PATH);
  const queued = queue.loadAll().filter((j) => j.status === 'queued');
  // Trim-replace jobs are a different flow (upload, then trash) with their own
  // browser steps; the delete walks below only ever see plain delete jobs.
  const replaceJobs = queued.filter(isReplaceJob).slice(0, cap);
  const jobs = queued.filter((j) => !isReplaceJob(j)).slice(0, cap);

  if (jobs.length === 0 && replaceJobs.length === 0) {
    console.log('no queued jobs');
    return;
  }

  // Date grouping is only meaningful for the search-based walks -- the
  // timeline walk takes the flat job list directly (see runTimelineWalk's
  // header for why it needs no per-date loop), and --revisit-file skips
  // grouping/walking entirely (runRevisitFromFile's own header).
  const groups = revisitFile || walk === 'timeline' || jobs.length === 0 ? null : groupJobsByDate(jobs);

  if (dryRun && jobs.length > 0) {
    console.log(
      revisitFile
        ? `--dry-run: will revisit ${jobs.length} job(s) against the URL list in ${revisitFile} but never trash or mutate the queue.`
        : walk === 'timeline'
          ? `--dry-run: will scroll the timeline + decide for ${jobs.length} job(s) but never trash or mutate the queue.`
          : `--dry-run: will search + decide for ${jobs.length} job(s) across ${groups.size} date(s) but never trash or mutate the queue.`
    );
  }

  let gw;
  try {
    gw = getGatewayIp();
  } catch (err) {
    loud(`Could not determine WSL2 gateway IP: ${err.message}`);
    process.exitCode = 1;
    return;
  }

  const cdpUrl = `http://${gw}:9251`;

  // playwright-core is a peer dependency; imported lazily so unit tests
  // (which never touch the browser) don't require it to be installed.
  const { chromium } = await import('playwright-core');

  let browser;
  try {
    browser = await chromium.connectOverCDP(cdpUrl, { timeout: CDP_CONNECT_TIMEOUT_MS });
  } catch (err) {
    loud(`BLOCKER: could not connect to CDP Chrome at ${cdpUrl} — ${err.message}`);
    process.exitCode = 1;
    return;
  }

  // Opened by this worker; closed in the finally block below. Deliberately
  // NOT browser itself — see the comment on browser.close() there.
  let page;
  let stopSignalCleanup = () => {};
  try {
    const context = browser.contexts()[0] ?? (await browser.newContext());
    page = await context.newPage();
    stopSignalCleanup = closePageOnSignal(page); // finally{} is skipped on SIGTERM
    await openPhotosHome(page); // lands on the main timeline either way -- no search is ever performed for --walk=timeline
    if (replaceJobs.length > 0) await runReplaceJobs(page, replaceJobs, queue, { dryRun });
    if (jobs.length === 0) {
      // only replace jobs were queued: nothing for the delete walks to do
    } else if (revisitFile) {
      // Standalone revisit -- skips the walk (--walk) entirely, see
      // runRevisitFromFile's own header.
      await runRevisitFromFile(page, revisitFile, jobs, queue, { dryRun });
    } else if (walk === 'timeline') {
      await runTimelineWalk(page, jobs, queue, { dryRun });
    } else {
      await runDateGroups(page, groups, queue, { dryRun, walk });
    }
  } catch (err) {
    loud(err instanceof SearchOutageError ? `BLOCKER: ${err.message}` : `BLOCKER: worker error: ${err.stack || err}`);
    // A search outage gets its own exit code so autodrain backs off long (see
    // SEARCH_OUTAGE_BACKOFF_MS); every other failure stays 1.
    process.exitCode = err instanceof SearchOutageError ? SEARCH_OUTAGE_EXIT_CODE : 1;
  } finally {
    // IMPORTANT: only close the page/tab this worker opened, never the
    // browser. `browser` here came from chromium.connectOverCDP() against
    // Oliver's persistent, already-signed-in Windows Chrome — calling
    // browser.close() on a CDP connection sends Browser.close and kills
    // that real Chrome process outright (not just this tab), same as
    // "never kill a Chrome to free a port" in CLAUDE.md.
    stopSignalCleanup();
    await page?.close().catch(() => {});
  }
}

// Runs `work()` and forces the process to exit once it settles, success or
// failure, instead of relying on Node's event loop to empty naturally. The
// worker's CDP connection (chromium.connectOverCDP, deliberately never
// closed — see the comment on browser.close() above) keeps an open WebSocket
// handle alive for the whole run, so on any error path where runWorker()
// catches internally and returns instead of throwing (e.g. the
// openInfoPanelOnce timeout), the old code — `runWorker(args).catch(...)`
// with no forced exit — would just sit there forever with near-zero CPU,
// never re-triggering autodrain's reschedule. Exported for testing.
export async function exitAfterSettled(work) {
  try {
    await work();
  } catch (err) {
    loud(`BLOCKER: unhandled worker failure: ${err.stack || err}`);
    process.exitCode = 1;
  } finally {
    process.exit(process.exitCode ?? 0);
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const args = parseArgs(process.argv.slice(2));
  if (args.slow) SLOW = true;
  if (args.reconcileScan) exitAfterSettled(() => reconcileEntry(args.reconcileScan, 'scan'));
  else if (args.reconcileTrash) exitAfterSettled(() => reconcileEntry(args.reconcileTrash, 'trash'));
  else exitAfterSettled(() => runWorker(args));
}
