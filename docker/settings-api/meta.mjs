// Meta rows: revisions, markers and the hc refresh state.
import { sanitizeReason } from './sanitize.mjs';
import { withTransaction } from './schema.mjs';
import { readStateRefreshRevision } from './dev-env-state.mjs';

const HC_REFRESH_STATES = ['applied', 'pending', 'problem'];

export function readMeta(db, key, fallback = '') {
  const row = db.prepare('SELECT value FROM meta WHERE key = ?').get(key);
  return row ? row.value : fallback;
}

export function writeMeta(db, key, value) {
  db.prepare(
    'INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value'
  ).run(key, String(value));
}

function parseRevision(value) {
  const n = Number.parseInt(value ?? '0', 10);
  return Number.isInteger(n) && n >= 0 ? n : 0;
}

export function readRevision(db) {
  return parseRevision(readMeta(db, 'revision', '0'));
}

export function bumpRevision(db) {
  const next = readRevision(db) + 1;
  writeMeta(db, 'revision', String(next));
  return next;
}

export function readPublishedRevision(db) {
  return parseRevision(readMeta(db, 'published_revision', '0'));
}

export function readHcRefreshRevision(db) {
  return parseRevision(readMeta(db, 'hc_refresh_revision', '0'));
}

export function readHcRestartRevision(db) {
  const raw = readMeta(db, 'hc_restart_revision', '');
  if (raw === '') return null;
  const n = Number.parseInt(raw, 10);
  return Number.isInteger(n) && n >= 0 ? n : null;
}

export function readHcRefresh(db) {
  const rawState = readMeta(db, 'hc_refresh_state', 'applied');
  const state = HC_REFRESH_STATES.includes(rawState) ? rawState : 'applied';
  const rawReason = readMeta(db, 'hc_refresh_reason', '');
  const reason = rawReason === '' ? null : rawReason;
  return { state, reason };
}

// Owns every hc_refresh_* meta write. Returns whether any field or the
// status-visible state/reason changed.
export function updateHcRefreshMeta(
  db,
  { state, reason, refreshRevision, restartRevision } = {}
) {
  return withTransaction(db, () => {
    let changed = false;
    let statusChanged = false;
    if (state !== undefined) {
      const normalized = HC_REFRESH_STATES.includes(state) ? state : 'applied';
      if (normalized !== readMeta(db, 'hc_refresh_state', 'applied')) {
        writeMeta(db, 'hc_refresh_state', normalized);
        changed = true;
        statusChanged = true;
      }
    }
    if (reason !== undefined) {
      const normalized = reason ? sanitizeReason(reason) : '';
      if (normalized !== readMeta(db, 'hc_refresh_reason', '')) {
        writeMeta(db, 'hc_refresh_reason', normalized);
        changed = true;
        statusChanged = true;
      }
    }
    if (refreshRevision !== undefined) {
      if (String(refreshRevision) !== readMeta(db, 'hc_refresh_revision', '0')) {
        writeMeta(db, 'hc_refresh_revision', String(refreshRevision));
        changed = true;
      }
    }
    if (restartRevision !== undefined && restartRevision !== null) {
      if (String(restartRevision) !== readMeta(db, 'hc_restart_revision', '')) {
        writeMeta(db, 'hc_restart_revision', String(restartRevision));
        changed = true;
      }
    }
    return { changed, statusChanged };
  });
}

// Read path: a published revision that is not yet verified reads as pending
// even while the persisted state still says applied.
export function readHcRefreshStatus(db) {
  const hcRefresh = readHcRefresh(db);
  if (hcRefresh.state === 'applied' && readPublishedRevision(db) < readRevision(db)) {
    return { state: 'pending', reason: null };
  }
  return hcRefresh;
}

// A stored applied revision belongs to the container that verified it: the
// database lives in the volume while the state file lives in /run. Revision 0
// has no refresh to verify.
export function hcRefreshApplied(db, revision, { stateFile } = {}) {
  if (readHcRefreshRevision(db) !== revision) return false;
  if (revision === 0) return true;
  if (!stateFile) return true;
  return readStateRefreshRevision(stateFile) === revision;
}

// A published revision still needs its hc refresh; a publish failure keeps its
// problem state until a later publish clears it. A database revision with no
// matching container state file also needs verification.
export function hcRefreshNeeded(db, { stateFile } = {}) {
  if (readMeta(db, 'publish_problem', '') !== '') return false;
  const publishedRevision = readPublishedRevision(db);
  if (readHcRefreshRevision(db) !== publishedRevision) return true;
  if (publishedRevision === 0) return false;
  if (!stateFile) return false;
  return readStateRefreshRevision(stateFile) !== publishedRevision;
}
