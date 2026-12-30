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
  readHcRefreshRevision,
  readRevision,
  updateHcRefreshMeta,
  writeMeta,
} from './meta.mjs';
import { publishedVariables } from './published-env.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { buildStatus, writeStatusFile } from './status-file.mjs';
import { openSettingsDb, volumeRoot } from './storage.mjs';
import { readVersion } from './version.mjs';
import { DEFAULTS, buildRuntimeEnv, parseRuntimeOptions } from './runtime.mjs';
import { managedEnvNames } from './settings.mjs';
import {
  resolveMaxLine,
  validateSessionEnvValue,
} from './validation.mjs';

export const DEFAULT_ENTRYPOINT = DEFAULTS.entrypoint;
export const DEFAULT_SESSION_ENV_FILE = DEFAULTS.sessionEnvFile;

const TOOLCHAIN_SKILL_VAR = 'PONYTAIL_SKILL_PATH';

// Plain parse of the record's quoted KEY="value" lines (the Dockerfile's
// printf '%s="%s"\n' form); no shell per publish.
function readToolchainValue(recordPath) {
  let text;
  try {
    text = fs.readFileSync(recordPath, 'utf8');
  } catch {
    return '';
  }
  let value = '';
  for (const line of text.split(/\r?\n/)) {
    if (!line.startsWith(`${TOOLCHAIN_SKILL_VAR}=`)) continue;
    const raw = line.slice(TOOLCHAIN_SKILL_VAR.length + 1);
    if (
      raw.length >= 2
      && ((raw.startsWith('"') && raw.endsWith('"'))
        || (raw.startsWith("'") && raw.endsWith("'")))
    ) {
      value = raw.slice(1, -1);
    } else {
      value = raw;
    }
  }
  return value;
}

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

// Base entries shared by the normal and corrupt-DB writers: unmanaged deploy
// values from the entrypoint whitelist plus the image-owned toolchain skill path.
function baseEnvEntries({ entrypoint, env, managed, maxLine, log }) {
  const entries = new Map();
  appendEntries(entries, deployValuesFrom(entrypoint, env, log), managed, true, maxLine, log);
  // Image-owned: only the toolchain record sets the skill path; a deploy value
  // with the same name is dropped even when the record is missing or empty.
  entries.delete(TOOLCHAIN_SKILL_VAR);
  const recordPath = env.DEV_SERVER_TOOLCHAIN || DEFAULTS.toolchainFile;
  const skillPath = readToolchainValue(recordPath);
  if (skillPath !== '') {
    appendEntries(entries, { [TOOLCHAIN_SKILL_VAR]: skillPath }, managed, false, maxLine, log);
  }
  return entries;
}

// Reusable synchronous writer for an already-open DB: base env entries plus DB
// published settings/keys, written atomically; published_revision is set only
// after the session env write succeeds, then the status file is updated. Never
// throws.
export function publishSessionEnv({
  db,
  env = process.env,
  entrypoint = env.SETTINGS_API_ENTRYPOINT || DEFAULT_ENTRYPOINT,
  sessionEnvFile = env.SESSION_ENV_FILE || DEFAULT_SESSION_ENV_FILE,
  maxLine = resolveMaxLine(env),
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
    try {
      updateHcRefreshMeta(db, { state: 'problem', reason: problem });
    } catch (err) {
      logFn(`cannot record hc refresh problem: ${sanitizeReason(err)}`);
    }
    try {
      const status = recorded
        ? buildStatus(db, { env: envObj })
        : { version: readVersion(envObj), ok: false, problem };
      writeStatusFile(status, { env: envObj });
    } catch (err) {
      logFn(`cannot write status file: ${sanitizeReason(err)}`);
    }
    return { ok: false, problem };
  };

  try {
    const entries = baseEnvEntries({ entrypoint, env: envObj, managed, maxLine, log: logFn });
    appendEntries(entries, publishedVariables(db), managed, false, maxLine, logFn);
    try {
      atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o700 });
    } catch (err) {
      return recordFailure(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
    }
    const publishedRevision = readRevision(db);
    writeMeta(db, 'published_revision', String(publishedRevision));
    writeMeta(db, 'publish_problem', '');
    // A newly published revision is pending until its hc refresh verifies;
    // an unchanged published revision already verified stays applied.
    updateHcRefreshMeta(db, {
      state: readHcRefreshRevision(db) === publishedRevision ? 'applied' : 'pending',
      reason: '',
    });
    try {
      writeStatusFile(buildStatus(db, { env: envObj }), { env: envObj });
    } catch (err) {
      return recordFailure(`session env publish failed: cannot write status file: ${sanitizeReason(err)}`);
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

export function main(argv = process.argv.slice(2), env = process.env) {
  process.umask(0o077);
  const log = (message) => console.error(`[settings-api] ${message}`);
  let options;
  try {
    options = parseRuntimeOptions(argv);
  } catch (err) {
    log(sanitizeReason(err));
    return 2;
  }
  const runtimeEnv = buildRuntimeEnv(env, options);
  const entrypoint = runtimeEnv.SETTINGS_API_ENTRYPOINT;
  const sessionEnvFile = runtimeEnv.SESSION_ENV_FILE;
  const maxLine = resolveMaxLine(runtimeEnv);
  const root = volumeRoot(runtimeEnv);

  try {
    resolveApiToken({ volumeRoot: root, env: runtimeEnv });
  } catch (err) {
    log(`API token unavailable: ${sanitizeReason(err)}`);
  }

  const opened = openSettingsDb({ volumeRoot: root, env: runtimeEnv });
  if (!opened.ok) {
    // Corrupt DB: never touch it; leave every managed name out and still
    // write unmanaged deploy values so SSH can start.
    const entries = baseEnvEntries({
      entrypoint,
      env: runtimeEnv,
      managed: managedEnvNames(),
      maxLine,
      log,
    });
    const problem = opened.problem;
    log(problem);
    try {
      atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o700 });
    } catch (err) {
      log(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
    }
    try {
      writeStatusFile({ version: readVersion(runtimeEnv), ok: false, problem }, { env: runtimeEnv });
    } catch (err) {
      log(`cannot write status file: ${sanitizeReason(err)}`);
    }
    return 0;
  }

  const db = opened.db;
  try {
    // Idempotent by the persisted imported marker: retries after a failed
    // first import even when the DB file already existed.
    importDeployEnv(db, runtimeEnv, { log });
    const result = publishSessionEnv({
      db,
      env: runtimeEnv,
      entrypoint,
      sessionEnvFile,
      maxLine,
      log,
    });
    return result.ok ? 0 : 1;
  } finally {
    try {
      db.close();
    } catch {}
  }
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
