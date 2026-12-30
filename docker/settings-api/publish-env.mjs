// Session env writer: DB-published settings + unmanaged deploy values.
// Runs synchronously at boot before sshd and after API commits; never depends
// on the API process.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveApiToken } from './api-token.mjs';
import { atomicWriteFile } from './atomic-write.mjs';
import { importDeployEnv } from './deploy-import.mjs';
import {
  readRevision,
  recordHcRefreshProblem,
  recordHcRefreshPublished,
  writeMeta,
} from './meta.mjs';
import { publishedVariables } from './published-env.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { rewriteStatusFile } from './status-file.mjs';
import { openSettingsDb } from './storage.mjs';
import { DEFAULTS, filterDeployEnv, parseRuntimeOptions } from './runtime.mjs';
import { managedEnvNames } from './settings.mjs';
import {
  DEFAULT_MAX_LINE,
  validateSessionEnvValue,
} from './validation.mjs';

export const DEFAULT_ENTRYPOINT = DEFAULTS.entrypoint;
export const DEFAULT_SESSION_ENV_FILE = DEFAULTS.sessionEnvFile;

export function extractAgentKeys(entrypointPath) {
  const marker = 'AGENT_ENV_VARS="';
  const lines = fs.readFileSync(entrypointPath, 'utf8').split(/\r?\n/);
  let active = false;
  let collected = '';
  for (const line of lines) {
    if (!active) {
      if (!line.startsWith(marker)) continue;
      active = true;
      const rest = line.slice(marker.length);
      const end = rest.indexOf('"');
      if (end !== -1) {
        collected += ` ${rest.slice(0, end)}`;
        break;
      }
      collected += ` ${rest}`;
    } else {
      const end = line.indexOf('"');
      if (end !== -1) {
        collected += ` ${line.slice(0, end)}`;
        break;
      }
      collected += ` ${line}`;
    }
  }
  const tokens = collected
    .replace(/\\/g, ' ')
    .split(/\s+/)
    .filter((token) => /^[A-Z_]+$/.test(token));
  return [...new Set(tokens)].sort();
}

function appendEntries(map, source, managed, skipManaged, maxLine, log) {
  for (const [name, raw] of Object.entries(source)) {
    if (raw === undefined || raw === null || raw === '') continue;
    const value = String(raw);
    if (name.startsWith('DEVSERVER_')) continue;
    if (skipManaged && managed.has(name)) continue;
    const reason = validateSessionEnvValue(name, value, maxLine);
    if (reason) {
      log(`rejected ${name}: ${reason}`);
      continue;
    }
    map.set(name, value);
  }
  return map;
}

function renderEnv(entries) {
  const names = [...entries.keys()].sort();
  let body = '';
  for (const name of names) body += `${name}=${entries.get(name)}\n`;
  return body;
}

function defaultLog(message) {
  console.error(`[settings-api] ${message}`);
}

export function deployValuesFrom(entrypoint, env, log = defaultLog) {
  let keys = [];
  try {
    keys = extractAgentKeys(entrypoint);
  } catch (err) {
    log(`cannot read entrypoint whitelist at ${entrypoint}: ${sanitizeReason(err)}`);
  }
  const deployValues = {};
  for (const name of keys) {
    if (Object.hasOwn(env, name)) deployValues[name] = env[name];
  }
  return deployValues;
}

function unmanagedEntries({ entrypoint, env, managed, maxLine, log }) {
  const entries = new Map();
  appendEntries(entries, deployValuesFrom(entrypoint, env, log), managed, true, maxLine, log);
  return entries;
}

// Reusable synchronous writer for an already-open DB: unmanaged deploy values
// from the entrypoint whitelist plus DB published settings/keys, written
// atomically; published_revision is set only after the session env write
// succeeds, then the status file is updated. Never throws.
export function publishSessionEnv({
  db,
  env = process.env,
  entrypoint = env.SETTINGS_API_ENTRYPOINT || DEFAULT_ENTRYPOINT,
  sessionEnvFile = env.SESSION_ENV_FILE || DEFAULT_SESSION_ENV_FILE,
  maxLine = DEFAULT_MAX_LINE,
  statusFile,
  versionFile,
  log = defaultLog,
} = {}) {
  const logFn = typeof log === 'function' ? log : defaultLog;
  const envObj = env && typeof env === 'object' ? env : process.env;
  const managed = managedEnvNames();
  const recordFailure = (rawProblem) => {
    const problem = sanitizeReason(rawProblem);
    logFn(problem);
    let recorded = false;
    try {
      writeMeta(db, 'publish_problem', problem);
      recorded = true;
    } catch (err) {
      logFn(`cannot record publish failure: ${sanitizeReason(err)}`);
    }
    let statusError = null;
    if (recorded) {
      try {
        const result = recordHcRefreshProblem(db, {
          reason: problem,
          env: envObj,
          statusFile,
          versionFile,
        });
        if (result.statusError) statusError = result.statusError;
      } catch (err) {
        logFn(`cannot record hc refresh problem: ${sanitizeReason(err)}`);
        try {
          rewriteStatusFile({ db, env: envObj, statusFile, versionFile });
        } catch (statusErr) {
          statusError = statusErr;
        }
      }
    } else {
      try {
        recordHcRefreshProblem(db, {
          reason: problem,
          env: envObj,
          statusFile,
          versionFile,
          rewriteStatus: false,
        });
      } catch (err) {
        logFn(`cannot record hc refresh problem: ${sanitizeReason(err)}`);
      }
      try {
        rewriteStatusFile({ problem, env: envObj, statusFile, versionFile });
      } catch (statusErr) {
        statusError = statusErr;
      }
    }
    if (statusError) logFn(`cannot write status file: ${sanitizeReason(statusError)}`);
    return { ok: false, problem };
  };

  try {
    const entries = unmanagedEntries({ entrypoint, env: envObj, managed, maxLine, log: logFn });
    appendEntries(entries, publishedVariables(db), managed, false, maxLine, logFn);
    try {
      atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o700 });
    } catch (err) {
      return recordFailure(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
    }
    const publishedRevision = readRevision(db);
    writeMeta(db, 'published_revision', String(publishedRevision));
    writeMeta(db, 'publish_problem', '');
    const transition = recordHcRefreshPublished(db, publishedRevision, {
      env: envObj,
      statusFile,
      versionFile,
    });
    if (transition.statusError) {
      return recordFailure(
        `session env publish failed: cannot write status file: ${sanitizeReason(transition.statusError)}`
      );
    }
    return { ok: true, problem: null };
  } catch (err) {
    return recordFailure(`session env publish failed: ${sanitizeReason(err)}`);
  }
}

// Shared post-commit publish failure response for PATCH and key handlers.
export function publishFailureResponse(publish) {
  if (!publish || publish.ok !== false) return null;
  const problem =
    typeof publish.problem === 'string' && publish.problem !== ''
      ? publish.problem
      : 'session env publish failed';
  return { status: 500, body: { error: problem, problem } };
}

// One boot sequence for both entries: parse runtime options, resolve the API
// token, open the settings DB, import the deploy env once and publish the
// session env. The entries keep their own exit codes.
//
// The corrupt-database divergence is deliberate and lives here: the boot
// writer writes unmanaged deploy values (never managed names) plus the status
// file and exits 0 so SSH can start; the API writes the status file only and
// keeps serving degraded endpoints. An unavailable token stops only the API
// (nonzero exit); the boot writer tolerates it and still publishes.
export function runBootSequence({
  argv = process.argv.slice(2),
  env = process.env,
  entry = 'boot-writer',
  log = defaultLog,
} = {}) {
  const logFn = typeof log === 'function' ? log : defaultLog;
  let options;
  try {
    options = parseRuntimeOptions(argv, env);
  } catch (err) {
    const problem = sanitizeReason(err);
    logFn(problem);
    return { stage: 'options', problem };
  }
  const deployEnv = filterDeployEnv(env);
  const { entrypoint, sessionEnvFile, maxLine, volumeRoot: root } = options;

  let token = null;
  let tokenProblem = null;
  try {
    token = resolveApiToken({ volumeRoot: root, env: deployEnv });
  } catch (err) {
    tokenProblem = sanitizeReason(err);
    if (entry === 'api') {
      logFn(tokenProblem);
      return { stage: 'token', problem: tokenProblem, options, token: null };
    }
    logFn(`API token unavailable: ${tokenProblem}`);
  }

  const opened = openSettingsDb({ volumeRoot: root, env: deployEnv });
  if (!opened.ok) {
    const problem = opened.problem;
    logFn(problem);
    if (entry === 'boot-writer') {
      const entries = unmanagedEntries({
        entrypoint,
        env: deployEnv,
        managed: managedEnvNames(),
        maxLine,
        log: logFn,
      });
      try {
        atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o700 });
      } catch (err) {
        logFn(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
      }
    }
    try {
      rewriteStatusFile({
        problem,
        env: deployEnv,
        statusFile: options.statusFile,
        versionFile: options.versionFile,
      });
    } catch (err) {
      logFn(`cannot write status file: ${sanitizeReason(err)}`);
    }
    return {
      stage: 'database',
      problem,
      options,
      token,
      tokenProblem,
      opened,
      published: null,
    };
  }

  try {
    // Idempotent by the persisted imported marker: retries after a failed
    // first import even when the DB file already existed.
    importDeployEnv(opened.db, deployEnv, { log: logFn, maxLine });
    const published = publishSessionEnv({
      db: opened.db,
      env: deployEnv,
      entrypoint,
      sessionEnvFile,
      maxLine,
      statusFile: options.statusFile,
      versionFile: options.versionFile,
      log: logFn,
    });
    return {
      stage: 'ready',
      problem: published.problem ?? null,
      options,
      token,
      tokenProblem,
      opened,
      published,
    };
  } finally {
    if (entry === 'boot-writer') {
      try {
        opened.db.close();
      } catch {}
    }
  }
}

export function main(argv = process.argv.slice(2), env = process.env) {
  process.umask(0o077);
  const log = (message) => console.error(`[settings-api] ${message}`);
  const boot = runBootSequence({ argv, env, entry: 'boot-writer', log });
  if (boot.stage === 'options') return 2;
  if (boot.stage === 'database') return 0;
  return boot.published.ok ? 0 : 1;
}

function isMain() {
  if (!process.argv[1]) return false;
  try {
    return path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
  } catch {
    return false;
  }
}

if (isMain()) {
  process.exitCode = main();
}
