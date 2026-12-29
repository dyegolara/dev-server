// Dev-env state file contract shared by docker/session-env.sh (the only
// writer, via session_env_persist_state) and the settings API refresh driver.
// File: SESSION_ENV_STATE, default /run/dev-server/dev-env-state.json.
//
// Fields:
// - hcRefreshRevision: integer revision whose hc core refresh was verified
//   against the session env file. Absent until a verified refresh.
// - hcRestartRevision: integer revision whose `hc server restart --fresh`
//   succeeded, whether or not verification passed; null/absent when no
//   restart is recorded. Kept for the revision so verification retries
//   (verify=1 or verify=2) never restart the core a second time.
//
// The settings API reads only hcRestartRevision here: a stale hcRefreshRevision
// from an earlier run must not mark a failed current run applied. Verification
// comes from the current driver result. Field semantics match
// docs/adr/0016-dev-env-arrives-through-pam.md and docker/session-env.sh.
import fs from 'node:fs';

export function readStateRestartRevision(file) {
  try {
    const doc = JSON.parse(fs.readFileSync(file, 'utf8'));
    const value = doc && typeof doc === 'object' ? doc.hcRestartRevision : null;
    return Number.isInteger(value) && value >= 0 ? value : null;
  } catch {
    return null;
  }
}
