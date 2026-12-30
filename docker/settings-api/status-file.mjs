// Status JSON for /v1/status and the status fallback file. Never a secret.
import { atomicWriteFile } from './atomic-write.mjs';
import {
  readHcRefreshStatus,
  readMeta,
  readPublishedRevision,
  readRevision,
} from './meta.mjs';
import { DEFAULTS, resolveRuntimeOptions } from './runtime.mjs';
import { readVersion } from './version.mjs';

export const DEFAULT_STATUS_FILE = DEFAULTS.statusFile;

export function statusFilePath(options = {}) {
  return options.statusFile || DEFAULT_STATUS_FILE;
}

export function buildStatus(db, { env = process.env, options } = {}) {
  const opts = options ?? resolveRuntimeOptions(env);
  const publishProblem = readMeta(db, 'publish_problem', '');
  const savedRevision = readRevision(db);
  const publishedRevision = readPublishedRevision(db);
  const hcRefresh = readHcRefreshStatus(db);
  const status = {
    version: readVersion(env, opts),
    ok: true,
    savedRevision,
    publishedRevision,
    hcRefresh,
  };
  if (publishProblem !== '') {
    return { ...status, ok: false, problem: publishProblem, problemKind: 'publish' };
  }
  return status;
}

export function writeStatusFile(status, { env = process.env, options } = {}) {
  const opts = options ?? resolveRuntimeOptions(env);
  atomicWriteFile(statusFilePath(opts), `${JSON.stringify(status, null, 2)}\n`, {
    mode: 0o600,
    dirMode: 0o700,
  });
}

// One convention for rewriting the status file: from the database after a
// status-visible meta change, or the degraded shape without a database.
export function rewriteStatusFile({ db, problem, env = process.env, options } = {}) {
  const opts = options ?? resolveRuntimeOptions(env);
  const status = db
    ? buildStatus(db, { env, options: opts })
    : { version: readVersion(env, opts), ok: false, problem };
  writeStatusFile(status, { env, options: opts });
}
