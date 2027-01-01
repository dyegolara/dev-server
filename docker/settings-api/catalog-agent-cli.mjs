// Agent CLI model lists: dev-user environment, executable lookup and setpriv
// execution. Node built-ins only.
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { sanitizeReason } from './sanitize.mjs';
import { sortUniqueStrings } from './catalog-parsers.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';

const SETPRIV_PATH = '/usr/bin/setpriv';
const DEFAULT_DEV_HOME = '/config';
const DEFAULT_DEV_USER = 'dev';
const DEFAULT_DEV_UID = 1000;
const DEFAULT_SYSTEM_PATH = '/usr/local/bin:/usr/bin:/bin';

function parseDevId(raw, fallback) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const parsed = Number.parseInt(String(raw), 10);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

// The CLI model lists run as the dev user: dev home, user and PATH with the
// volume bin directories ahead of the system PATH, and every DEVSERVER_*
// deploy variable stripped.
export function devUserEnvironment(env = process.env, options = resolveRuntimeOptions(env)) {
  const merged = {};
  if (env && typeof env === 'object') {
    for (const [name, value] of Object.entries(env)) {
      if (value === undefined || value === null) continue;
      merged[name] = String(value);
    }
  }
  const home = options.volumeRoot || DEFAULT_DEV_HOME;
  const user = merged.DEVSERVER_USER || DEFAULT_DEV_USER;
  const uid = parseDevId(merged.DEVSERVER_UID, DEFAULT_DEV_UID);
  const gid = parseDevId(merged.DEVSERVER_GID, uid);
  const basePath = typeof merged.PATH === 'string' && merged.PATH !== ''
    ? merged.PATH
    : DEFAULT_SYSTEM_PATH;
  const pathEntries = [];
  for (const entry of [path.join(home, '.local', 'bin'), path.join(home, '.grok', 'bin'), basePath]) {
    for (const dir of entry.split(path.delimiter)) {
      if (dir !== '' && !pathEntries.includes(dir)) pathEntries.push(dir);
    }
  }
  const childEnv = {};
  for (const [name, value] of Object.entries(merged)) {
    if (name.startsWith('DEVSERVER_')) continue;
    childEnv[name] = value;
  }
  childEnv.HOME = home;
  childEnv.USER = user;
  childEnv.LOGNAME = user;
  childEnv.PATH = pathEntries.join(path.delimiter);
  return { home, user, uid, gid, env: childEnv };
}

export function findExecutable(binary, env = process.env) {
  const pathValue = env && typeof env.PATH === 'string' ? env.PATH : '';
  for (const dir of pathValue.split(path.delimiter)) {
    if (!dir) continue;
    const candidate = path.join(dir, binary);
    try {
      const st = fs.statSync(candidate);
      if (!st.isFile()) continue;
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // not here or not executable
    }
  }
  return null;
}

function runCommand(binPath, args, env, timeoutMs) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      resolve(result);
    };
    try {
      execFile(
        binPath,
        args,
        {
          env,
          encoding: 'utf8',
          timeout: timeoutMs,
          killSignal: 'SIGKILL',
          maxBuffer: 4 * 1024 * 1024,
        },
        (err, stdout) => {
          if (err) {
            if (err.killed) {
              finish({ ok: false, problem: `timed out after ${timeoutMs}ms` });
            } else if (typeof err.code === 'number') {
              finish({ ok: false, problem: `exited with status ${err.code}` });
            } else {
              const code = typeof err.code === 'string' && /^[A-Z0-9_]+$/.test(err.code) ? err.code : 'error';
              finish({ ok: false, problem: `failed (${code})` });
            }
            return;
          }
          finish({ ok: true, stdout: String(stdout ?? '') });
        }
      );
    } catch (err) {
      finish({ ok: false, problem: `failed (${sanitizeReason(err)})` });
    }
  });
}

function cliInvocation(def, binPath, dev) {
  const args = [...def.cliList.args];
  if (typeof process.getuid === 'function' && process.getuid() === 0) {
    return {
      command: SETPRIV_PATH,
      args: [
        `--reuid=${dev.uid}`,
        `--regid=${dev.gid}`,
        '--clear-groups',
        binPath,
        ...args,
      ],
    };
  }
  return { command: binPath, args };
}

export async function executeCliList(def, dev, timeoutMs) {
  const binPath = findExecutable(def.binary, dev.env);
  if (!binPath) return { available: false, ok: false, providers: {}, problem: null };
  const invocation = cliInvocation(def, binPath, dev);
  const result = await runCommand(invocation.command, invocation.args, dev.env, timeoutMs);
  if (!result.ok) {
    return {
      available: true,
      ok: false,
      providers: {},
      problem: `${def.cliList.name} ${result.problem}`,
    };
  }
  let parsed;
  try {
    parsed = def.cliList.parse(result.stdout);
  } catch (err) {
    return {
      available: true,
      ok: false,
      providers: {},
      problem: `${def.cliList.name} output unreadable: ${sanitizeReason(err)}`,
    };
  }
  const providers = {};
  for (const provider of def.providers) {
    const ids = parsed && Array.isArray(parsed[provider]) ? parsed[provider] : [];
    const cleaned = sortUniqueStrings(ids.filter((id) => typeof id === 'string' && id !== ''));
    if (cleaned.length > 0) providers[provider] = cleaned.map((id) => ({ id }));
  }
  return { available: true, ok: true, providers, problem: null };
}
