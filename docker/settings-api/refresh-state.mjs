// Owns hc refresh transition decisions and the status-file rewrite that
// follows a status-visible change. Kept above meta.mjs and status-file.mjs to
// keep the meta reader and the status writer acyclic.
import {
  hcRefreshApplied,
  readHcRefresh,
  readPublishedRevision,
  updateHcRefreshMeta,
} from './meta.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';
import { rewriteStatusFile } from './status-file.mjs';

// rewrite: 'always' rewrites after the write, 'changed' only when a
// status-visible field changed, 'never' leaves the status file to the caller.
function transitionHcRefresh(
  db,
  fields,
  { env = process.env, options, rewrite = 'changed' } = {}
) {
  const opts = options ?? resolveRuntimeOptions(env);
  const result = updateHcRefreshMeta(db, fields);
  const shouldRewrite = rewrite === 'always' || (rewrite === 'changed' && result.statusChanged);
  if (!shouldRewrite) return result;
  try {
    rewriteStatusFile({ db, env, options: opts });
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
  { env = process.env, options } = {}
) {
  const opts = options ?? resolveRuntimeOptions(env);
  const state = hcRefreshApplied(db, publishedRevision, { stateFile: opts.sessionEnvState })
    ? 'applied'
    : 'pending';
  return transitionHcRefresh(
    db,
    { state, reason: '' },
    { env, options: opts, rewrite: 'always' }
  );
}

// Marks the hc refresh state problem with its reason after a publish failure.
export function recordHcRefreshProblem(
  db,
  { reason, env = process.env, options, rewriteStatus = true } = {}
) {
  return transitionHcRefresh(
    db,
    { state: 'problem', reason },
    { env, options, rewrite: rewriteStatus ? 'always' : 'never' }
  );
}

// Called when a refresh attempt starts: a target that is neither pending nor
// problem becomes pending; a pending target drops a stale reason.
export function beginHcRefreshAttempt(db, { env = process.env, options } = {}) {
  const { state, reason } = readHcRefresh(db);
  if (state !== 'pending' && state !== 'problem') {
    return transitionHcRefresh(
      db,
      { state: 'pending', reason: '' },
      { env, options }
    );
  }
  if (state === 'pending' && reason !== null) {
    return transitionHcRefresh(db, { reason: '' }, { env, options });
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
  { env = process.env, options } = {}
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
        ...(restartDone ? { restartRevision: latest } : {}),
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
    return { kind, ...transitionHcRefresh(db, fields, { env, options }) };
  } catch (err) {
    return { kind, persistError: err };
  }
}
