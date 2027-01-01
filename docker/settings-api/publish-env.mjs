// Session env writer: DB-published settings + unmanaged deploy values.
// Runs synchronously at boot before sshd and after API commits; never depends
// on the API process.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { mirrorReadToken, resolveApiTokens } from './api-token.mjs';
import { atomicWriteFile } from './atomic-write.mjs';
import { importDeployEnv } from './deploy-import.mjs';
import { readRevision, writeMeta } from './meta.mjs';
import {
  recordHcRefreshProblem,
  recordHcRefreshPublished,
} from './refresh-state.mjs';
import { publishedVariables } from './published-env.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { rewriteStatusFile } from './status-file.mjs';
import { openSettingsDb } from './storage.mjs';
import {
  DEFAULTS,
  filterDeployEnv,
  parseRuntimeOptions,
  resolveRuntimeOptions,
} from './runtime.mjs';
import { managedEnvNames } from './settings.mjs';
import { validateSessionEnvValue } from './validation.mjs';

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
function baseEnvEntries({ entrypoint, env, managed, maxLine, log, toolchainFile }) {
  const entries = new Map();
  appendEntries(entries, deployValuesFrom(entrypoint, env, log), managed, true, maxLine, log);
  // Image-owned: only the toolchain record sets the skill path; a deploy value
  // with the same name is dropped even when the record is missing or empty.
  entries.delete(TOOLCHAIN_SKILL_VAR);
  const recordPath = env.DEV_SERVER_TOOLCHAIN || toolchainFile || DEFAULTS.toolchainFile;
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
  options,
  log = defaultLog,
} = {}) {
  const logFn = typeof log === 'function' ? log : defaultLog;
  const envObj = env && typeof env === 'object' ? env : process.env;
  const opts = options ?? resolveRuntimeOptions(envObj);
  const { entrypoint, sessionEnvFile, maxLine } = opts;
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
      recordHcRefreshProblem(db, {
        reason: problem,
        env: envObj,
        options: opts,
        rewriteStatus: false,
      });
    } catch (err) {
      logFn(`cannot record hc refresh problem: ${sanitizeReason(err)}`);
    }
    let statusError = null;
    try {
      rewriteStatusFile(
        recorded
          ? { db, env: envObj, options: opts }
          : { problem, env: envObj, options: opts }
      );
    } catch (statusErr) {
      statusError = statusErr;
    }
    if (statusError) logFn(`cannot write status file: ${sanitizeReason(statusError)}`);
    return { ok: false, problem };
  };

  try {
    const entries = baseEnvEntries({
      entrypoint,
      env: envObj,
      managed,
      maxLine,
      log: logFn,
      toolchainFile: options?.toolchainFile,
    });
    appendEntries(entries, publishedVariables(db), managed, false, maxLine, logFn);
    try {
      atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o711 });
    } catch (err) {
      return recordFailure(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
    }
    const publishedRevision = readRevision(db);
    writeMeta(db, 'published_revision', String(publishedRevision));
    writeMeta(db, 'publish_problem', '');
    const transition = recordHcRefreshPublished(db, publishedRevision, {
      env: envObj,
      options: opts,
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

// One boot sequence for both entries: parse runtime options, resolve the API
// token, open the settings DB, import the deploy env once and publish the
// session env. The entries keep their own exit codes.
//
// The corrupt-database divergence is deliberate and lives here: the boot
// writer writes unmanaged deploy values and the image-owned skill path (never
// managed names) plus the status file and exits 0 so SSH can start; the API
// writes the status file only and keeps serving degraded endpoints. An
// unavailable token stops only the API (nonzero exit); the boot writer
// tolerates it and still publishes.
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
  let readToken = null;
  let tokenProblem = null;
  try {
    const resolved = resolveApiTokens({ volumeRoot: root, env: deployEnv });
    mirrorReadToken(resolved.read, { file: options.readTokenMirrorFile });
    token = resolved.admin;
    readToken = resolved.read;
  } catch (err) {
    tokenProblem = sanitizeReason(err);
    if (entry === 'api') {
      logFn(tokenProblem);
      return { stage: 'token', problem: tokenProblem, options, token: null, readToken: null };
    }
    logFn(`API token unavailable: ${tokenProblem}`);
  }

  const opened = openSettingsDb({ volumeRoot: root, env: deployEnv });
  if (!opened.ok) {
    const problem = opened.problem;
    logFn(problem);
    if (entry === 'boot-writer') {
      const entries = baseEnvEntries({
        entrypoint,
        env: { ...deployEnv, DEV_SERVER_TOOLCHAIN: options.toolchainFile },
        managed: managedEnvNames(),
        maxLine,
        log: logFn,
      });
      try {
        atomicWriteFile(sessionEnvFile, renderEnv(entries), { mode: 0o600, dirMode: 0o711 });
      } catch (err) {
        logFn(`session env write failed at ${sessionEnvFile}: ${sanitizeReason(err)}`);
      }
    }
    try {
      rewriteStatusFile({ problem, env: deployEnv, options });
    } catch (err) {
      logFn(`cannot write status file: ${sanitizeReason(err)}`);
    }
    return {
      stage: 'database',
      problem,
      options,
      token,
      readToken,
      tokenProblem,
      opened,
      published: null,
    };
  }

  try {
    // Idempotent by the persisted imported marker: retries after a failed
    // first import even when the DB file already existed.
    importDeployEnv(opened.db, deployEnv, { log: logFn, options });
    const published = publishSessionEnv({
      db: opened.db,
      env: deployEnv,
      options,
      log: logFn,
    });
    return {
      stage: 'ready',
      problem: published.problem ?? null,
      options,
      token,
      readToken,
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
