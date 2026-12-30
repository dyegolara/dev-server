// Meta rows: revisions, markers and the hc refresh state.
import { sanitizeReason } from './sanitize.mjs';
import { withTransaction } from './schema.mjs';
import { rewriteStatusFile } from './status-file.mjs';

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

// A published revision still needs its hc refresh; a publish failure keeps its
// problem state until a later publish clears it.
export function hcRefreshNeeded(db) {
  if (readMeta(db, 'publish_problem', '') !== '') return false;
  return readPublishedRevision(db) !== readHcRefreshRevision(db);
}

// Applies a refresh transition and rewrites the status file after a
// status-visible change. A status-file failure is returned so callers keep
// their own error policy.
function transitionHcRefresh(
  db,
  fields,
  { env, statusFile, versionFile, alwaysRewrite = false, syncStatus = true } = {}
) {
  const result = updateHcRefreshMeta(db, fields);
  if (!syncStatus || !(alwaysRewrite || result.statusChanged)) return result;
  try {
    rewriteStatusFile({ db, env, statusFile, versionFile });
    return result;
  } catch (err) {
    return { ...result, statusError: err };
  }
}

// A newly published revision is pending until its hc refresh verifies; an
// unchanged published revision already verified stays applied.
export function recordHcRefreshPublished(
  db,
  publishedRevision,
  { env, statusFile, versionFile } = {}
) {
  const state = readHcRefreshRevision(db) === publishedRevision ? 'applied' : 'pending';
  return transitionHcRefresh(
    db,
    { state, reason: '' },
    { env, statusFile, versionFile, alwaysRewrite: true }
  );
}

// Marks the hc refresh state problem with its reason after a publish failure.
export function recordHcRefreshProblem(
  db,
  { reason, env, statusFile, versionFile, rewriteStatus = true } = {}
) {
  return transitionHcRefresh(
    db,
    { state: 'problem', reason },
    {
      env,
      statusFile,
      versionFile,
      alwaysRewrite: rewriteStatus,
      syncStatus: rewriteStatus,
    }
  );
}

// Called when a refresh attempt starts: a target that is neither pending nor
// problem becomes pending; a pending target drops a stale reason.
export function beginHcRefreshAttempt(db, { env, statusFile, versionFile } = {}) {
  const { state, reason } = readHcRefresh(db);
  if (state !== 'pending' && state !== 'problem') {
    return transitionHcRefresh(
      db,
      { state: 'pending', reason: '' },
      { env, statusFile, versionFile }
    );
  }
  if (state === 'pending' && reason !== null) {
    return transitionHcRefresh(db, { reason: '' }, { env, statusFile, versionFile });
  }
  return { changed: false, statusChanged: false };
}

// Records the outcome of one refresh attempt: a verified core applies the
// latest published revision or records the verified target while a newer
// revision stays pending; an unverified superseded attempt only updates the
// restart marker; otherwise the attempt is a problem with its reason.
export function recordHcRefreshOutcome(
  db,
  { target, latest, verified, appliedRevision, restartDone, reason },
  { env, statusFile, versionFile } = {}
) {
  const restart = restartDone ? { restartRevision: target } : {};
  let kind;
  let fields;
  if (verified) {
    if (appliedRevision === latest) {
      kind = 'applied';
      fields = {
        state: 'applied',
        reason: '',
        refreshRevision: latest,
        restartRevision: latest,
      };
    } else {
      kind = 'pending';
      fields = { state: 'pending', reason: '', refreshRevision: target, ...restart };
    }
  } else if (latest !== target) {
    kind = 'superseded';
    fields = restart;
  } else {
    kind = 'problem';
    fields = { state: 'problem', reason, ...restart };
  }
  try {
    return { kind, ...transitionHcRefresh(db, fields, { env, statusFile, versionFile }) };
  } catch (err) {
    return { kind, persistError: err };
  }
}
