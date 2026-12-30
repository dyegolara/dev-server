// Dev-env state file contract shared by docker/session-env.sh (the only
// writer, via session_env_persist_state) and the settings API refresh driver.
// File: SESSION_ENV_STATE, default /run/dev-server/dev-env-state.json. It lives
// under /run, so a value in it belongs to the current container only.
//
// Fields:
// - hcRefreshRevision: integer revision whose hc core refresh was verified
//   against the session env file. Absent until a verified refresh. Together
//   with the database revision it proves the applied refresh belongs to this
//   container; a stale value alone cannot mark a failed current run applied.
// - hcRestartRevision: integer revision whose `hc server restart --fresh`
//   succeeded, whether or not verification passed; null/absent when no
//   restart is recorded. Kept for the revision so verification retries
//   (verify=1 or verify=2) never restart the core a second time. The database
//   restart revision is not trusted across containers.
//
// Field semantics match docs/adr/0016-dev-env-arrives-through-pam.md and
// docker/session-env.sh.
import fs from 'node:fs';

function readStateRevision(file, field) {
  try {
    const doc = JSON.parse(fs.readFileSync(file, 'utf8'));
    const value = doc && typeof doc === 'object' ? doc[field] : null;
    return Number.isInteger(value) && value >= 0 ? value : null;
  } catch {
    return null;
  }
}

export function readStateRestartRevision(file) {
  return readStateRevision(file, 'hcRestartRevision');
}

export function readStateRefreshRevision(file) {
  return readStateRevision(file, 'hcRefreshRevision');
}
