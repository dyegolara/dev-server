// Background hc core refresh after settings commits: one attempt at a
// time, coalescing to the latest published revision, timeout/retry and status
// persisted in DB meta plus the status file. Node built-ins only.
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  readHcRefresh,
  readHcRefreshRevision,
  readHcRestartRevision,
  readMeta,
  readPublishedRevision,
  updateHcRefreshMeta,
} from './meta.mjs';
import { sanitizeReason } from './sanitize.mjs';
import {
  buildStatus,
  writeStatusFile,
} from './status-file.mjs';
import { envPositiveInt } from './validation.mjs';
import { DEFAULTS } from './runtime.mjs';
import { readStateRestartRevision } from './dev-env-state.mjs';

export const DEFAULT_HC_TIMEOUT_MS = 15000;
export const DEFAULT_HC_RETRY_MS = 2000;
export const MAX_HC_RETRY_MS = 30000;
export const DEFAULT_SESSION_ENV_FILE = DEFAULTS.sessionEnvFile;
export const DEFAULT_SESSION_ENV_STATE = DEFAULTS.sessionEnvState;
export const DEFAULT_HC_REFRESH_LOCK_FILE = DEFAULTS.hcRefreshLockFile;

const DRIVER_PATH = path.join(path.dirname(fileURLToPath(import.meta.url)), 'hc-refresh-driver.sh');

function fileDigest(file) {
  try {
    return createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  } catch {
    return null;
  }
}

function parseDriverResult(stdout) {
  const line = String(stdout || '')
    .split(/\r?\n/)
    .find((entry) => entry.startsWith('SETTINGS_HC_REFRESH '));
  if (!line) return null;
  const fields = {};
  for (const match of line.matchAll(/([a-z_]+)=([^\s]+)/gi)) fields[match[1]] = match[2];
  const verify = Number.parseInt(fields.verify ?? '', 10);
  const restartRc = Number.parseInt(fields.restart_rc ?? '0', 10);
  return {
    restarted: fields.restarted === '1',
    verify: Number.isInteger(verify) ? verify : null,
    restartRc: Number.isInteger(restartRc) ? restartRc : 0,
    unavailable: fields.unavailable === '1',
    envHash: fields.env_hash && fields.env_hash !== 'none' ? fields.env_hash : null,
  };
}

function childEnvironment(env, { sessionEnvFile, stateFile, lockFile }) {
  const child = {};
  for (const [name, value] of Object.entries(env && typeof env === 'object' ? env : {})) {
    if (value !== undefined && value !== null) child[name] = String(value);
  }
  child.SESSION_ENV_FILE = sessionEnvFile;
  child.SESSION_ENV_STATE = stateFile;
  child.HC_REFRESH_LOCK_FILE = lockFile;
  const systemPath = '/usr/local/bin:/usr/bin:/bin';
  const basePath = child.PATH || '';
  child.PATH = basePath === '' ? systemPath : `${basePath}:${systemPath}`;
  return child;
}

// Starts the locked shell driver in its own process group so a timeout can end
// only processes this attempt started.
function startDriver({ driverPath, target, restartDone, timeoutMs, env }) {
  let abortFn = () => {};
  const promise = new Promise((resolve) => {
    let child;
    try {
      child = spawn('/bin/bash', [driverPath, String(target), restartDone ? String(target) : ''], {
        detached: true,
        stdio: ['ignore', 'pipe', 'pipe'],
        env,
      });
    } catch (err) {
      resolve({ spawnError: err, stdout: '', stderr: '', timedOut: false, aborted: false });
      return;
    }
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    let aborted = false;
    let settled = false;
    let timer = null;
    let killTimer = null;
    const finish = (extra) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      if (killTimer) clearTimeout(killTimer);
      resolve({ stdout, stderr, timedOut, aborted, ...extra });
    };
    const signalGroup = (signal) => {
      if (!child.pid) return;
      try {
        process.kill(-child.pid, signal);
      } catch {
        // The attempt already exited.
      }
    };
    abortFn = () => {
      aborted = true;
      signalGroup('SIGTERM');
      killTimer = setTimeout(() => signalGroup('SIGKILL'), 200);
      if (killTimer.unref) killTimer.unref();
    };
    child.stdout.on('data', (chunk) => {
      if (stdout.length < 65536) stdout += chunk.toString('utf8');
    });
    child.stderr.on('data', (chunk) => {
      if (stderr.length < 8192) stderr += chunk.toString('utf8');
    });
    child.on('error', (err) => finish({ error: err }));
    child.on('close', (code, signal) => finish({ code, signal }));
    timer = setTimeout(() => {
      timedOut = true;
      signalGroup('SIGTERM');
      killTimer = setTimeout(() => signalGroup('SIGKILL'), 200);
      if (killTimer.unref) killTimer.unref();
    }, timeoutMs);
  });
  return { promise, abort: () => abortFn() };
}

function failureReason({ outcome, result, timedOut, timeoutMs }) {
  if (outcome && outcome.spawnError) return 'hc refresh failed to start';
  if (outcome && outcome.error) return 'hc refresh failed to start';
  if (result && result.unavailable) return 'hc binary unavailable';
  if (timedOut) return `hc refresh timed out after ${timeoutMs}ms`;
  if (result) {
    if (result.restartRc && result.restartRc !== 0) {
      return `hc server restart --fresh failed (exit ${result.restartRc})`;
    }
    if (result.verify === 1) return 'hc core not running or environment mismatch after refresh';
    if (result.verify === 2 || (Number.isInteger(result.verify) && result.verify !== 0)) {
      return 'hc core environment could not be verified after refresh';
    }
  }
  if (outcome && outcome.signal) return `hc refresh failed (signal ${outcome.signal})`;
  if (outcome && Number.isInteger(outcome.code) && outcome.code !== 0) {
    return `hc refresh failed (exit ${outcome.code})`;
  }
  return 'hc refresh failed';
}

export function retryDelayMs(failures, baseMs) {
  const exponent = Math.min(Math.max(failures - 1, 0), 10);
  return Math.min(baseMs * 2 ** exponent, MAX_HC_RETRY_MS);
}

export function createHcRefresher({
  db,
  env = process.env,
  log = () => {},
  driverPath = DRIVER_PATH,
} = {}) {
  const logFn = typeof log === 'function' ? log : () => {};
  const safeLog = (message) => {
    try {
      logFn(message);
    } catch {}
  };
  const envObj = env && typeof env === 'object' ? env : process.env;
  const sessionEnvFile = envObj.SESSION_ENV_FILE || DEFAULT_SESSION_ENV_FILE;
  const stateFile = envObj.SESSION_ENV_STATE || DEFAULT_SESSION_ENV_STATE;
  const lockFile = envObj.HC_REFRESH_LOCK_FILE || DEFAULT_HC_REFRESH_LOCK_FILE;
  const timeoutMs = envPositiveInt(envObj, 'SETTINGS_API_HC_TIMEOUT_MS', DEFAULT_HC_TIMEOUT_MS);
  const retryBaseMs = envPositiveInt(envObj, 'SETTINGS_API_HC_RETRY_MS', DEFAULT_HC_RETRY_MS);

  let stopped = false;
  let running = false;
  let timer = null;
  let kick = null;
  let activeAttempt = null;
  let failures = 0;

  function needsRefresh() {
    if (stopped) return false;
    try {
      // A publish failure keeps its problem state until a later publish clears it.
      if (readMeta(db, 'publish_problem', '') !== '') return false;
      return readPublishedRevision(db) !== readHcRefreshRevision(db);
    } catch {
      return false;
    }
  }

  function writeRefreshFields(fields = {}) {
    try {
      const result = updateHcRefreshMeta(db, fields);
      if (result.statusChanged) {
        try {
          writeStatusFile(buildStatus(db, { env: envObj }), { env: envObj });
        } catch (err) {
          safeLog(`cannot write status file: ${sanitizeReason(err)}`);
        }
      }
    } catch (err) {
      safeLog(`cannot persist hc refresh state: ${sanitizeReason(err)}`);
    }
  }

  function ensurePendingForTarget() {
    const { state, reason } = readHcRefresh(db);
    if (state !== 'pending' && state !== 'problem') {
      writeRefreshFields({ state: 'pending', reason: '' });
    } else if (state === 'pending' && reason !== null) {
      writeRefreshFields({ reason: '' });
    }
  }

  function clearRetryTimer() {
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
  }

  function startSoon() {
    if (stopped || running || kick) return;
    kick = setImmediate(() => {
      kick = null;
      if (!stopped) startAttempt();
    });
  }

  function handleOutcome({ target, startEnvHash, outcome }) {
    const result = parseDriverResult(outcome.stdout);
    const stateRestart = readStateRestartRevision(stateFile);
    const timedOut = Boolean(outcome.timedOut || outcome.aborted);
    const verifiedByRun =
      !timedOut && !outcome.error && !outcome.spawnError
      && result !== null && !result.unavailable
      && result.restartRc === 0 && result.verify === 0;
    // Only this run verifies the revision; the state file may carry a stale
    // hcRefreshRevision from an earlier run.
    const verified = verifiedByRun;
    const restarted = Boolean(result && result.restarted);
    const restartUpdate = stateRestart === target || restarted
      ? { restartRevision: target }
      : {};

    const latest = readPublishedRevision(db);
    // A change made while this attempt waited can land in the session env
    // file before the restart runs. If the verified core matches the current
    // file (different from the file at attempt start), collapse to latest.
    let appliedRevision = target;
    if (
      verifiedByRun && latest !== target
      && result.envHash !== null
      && startEnvHash !== null && startEnvHash !== result.envHash
      && fileDigest(sessionEnvFile) === result.envHash
    ) {
      appliedRevision = latest;
    }
    if (verified) {
      failures = 0;
      if (appliedRevision === latest) {
        writeRefreshFields({
          state: 'applied',
          reason: '',
          refreshRevision: latest,
          restartRevision: latest,
        });
        safeLog(`hc refresh applied revision ${latest}`);
      } else {
        writeRefreshFields({
          state: 'pending',
          reason: '',
          refreshRevision: target,
          ...restartUpdate,
        });
        safeLog(`hc refresh verified revision ${target}; revision ${latest} is pending`);
      }
      if (needsRefresh()) startSoon();
      return;
    }

    if (latest !== target) {
      // A newer save superseded this attempt; collapse to the latest revision
      // instead of surfacing the obsolete attempt as a problem.
      writeRefreshFields(restartUpdate);
      if (needsRefresh()) startSoon();
      return;
    }

    const reason = failureReason({ outcome, result, timedOut, timeoutMs });
    failures += 1;
    writeRefreshFields({
      state: 'problem',
      reason,
      ...restartUpdate,
    });
    safeLog(`hc refresh problem for revision ${target}: ${reason}`);
    const delay = retryDelayMs(failures, retryBaseMs);
    clearRetryTimer();
    timer = setTimeout(() => {
      timer = null;
      if (!stopped) startAttempt();
    }, delay);
    if (timer.unref) timer.unref();
  }

  function startAttempt() {
    if (stopped || running) return;
    if (!needsRefresh()) return;
    let target;
    try {
      target = readPublishedRevision(db);
      if (target === readHcRefreshRevision(db)) return;
      ensurePendingForTarget();
    } catch (err) {
      safeLog(`hc refresh cannot read state: ${sanitizeReason(err)}`);
      return;
    }
    const stateRestart = readStateRestartRevision(stateFile);
    const dbRestart = readHcRestartRevision(db);
    const restartDone = dbRestart === target || stateRestart === target;
    const env = childEnvironment(envObj, { sessionEnvFile, stateFile, lockFile });
    const startEnvHash = fileDigest(sessionEnvFile);
    running = true;
    safeLog(`hc refresh start for revision ${target}`);
    const attempt = startDriver({ driverPath, target, restartDone, timeoutMs, env });
    activeAttempt = attempt;
    attempt.promise
      .then((outcome) => {
        if (activeAttempt === attempt) activeAttempt = null;
        running = false;
        if (stopped) return;
        try {
          handleOutcome({ target, startEnvHash, outcome });
        } catch (err) {
          safeLog(`hc refresh outcome failed: ${sanitizeReason(err)}`);
        }
      })
      .catch((err) => {
        if (activeAttempt === attempt) activeAttempt = null;
        running = false;
        if (!stopped) safeLog(`hc refresh attempt failed: ${sanitizeReason(err)}`);
      });
  }

  function schedule() {
    if (stopped) return;
    if (timer) {
      clearRetryTimer();
      failures = 0;
    }
    startSoon();
  }

  function recover() {
    if (stopped) return;
    if (needsRefresh()) startSoon();
  }

  function stop() {
    stopped = true;
    clearRetryTimer();
    if (kick) {
      clearImmediate(kick);
      kick = null;
    }
    if (activeAttempt) {
      const attempt = activeAttempt;
      activeAttempt = null;
      attempt.abort();
    }
    running = false;
  }

  return { schedule, recover, stop };
}
