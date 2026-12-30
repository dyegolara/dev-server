// Allowlisted Stage process environment for GET /v1/chains: only the published
// slot variables are read from a Stage process; every other variable is ignored.
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { SLOT_POSITIONS, STAGES } from './catalog.mjs';
import { hcDevIdentity } from './chains-hc.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';
import { slotFromPublishedEnv } from './published-env.mjs';
import { SLOT_ENV_FIELDS, slotEnvName } from './settings.mjs';

export const STAGE_ENV_HELPER = fileURLToPath(
  new URL('./chains-env-helper.mjs', import.meta.url)
);

// The exact ninety slot env names owned by Settings: six stages x three
// positions x the five fields settings.mjs publishes.
export const SLOT_ENV_NAMES = Object.freeze(
  STAGES.flatMap((stage) =>
    SLOT_POSITIONS.flatMap((position) =>
      SLOT_ENV_FIELDS.map((field) => slotEnvName(field, stage, position))
    )
  )
);

const ALLOWED_NAMES = new Set(SLOT_ENV_NAMES);
const SETPRIV_PATH = '/usr/bin/setpriv';
const HELPER_TIMEOUT_MS = 5000;
const MAX_HELPER_STDOUT = 4 * 1024 * 1024;

// Parses NUL-separated environ bytes into a map holding only allowlisted names.
export function parseAllowedEnv(raw) {
  const values = new Map();
  if (typeof raw !== 'string' || raw === '') return values;
  for (const entry of raw.split('\0')) {
    if (entry === '') continue;
    const eq = entry.indexOf('=');
    if (eq <= 0) continue;
    const name = entry.slice(0, eq);
    if (!ALLOWED_NAMES.has(name)) continue;
    values.set(name, entry.slice(eq + 1));
  }
  return values;
}

// Builds the preset shape of GET /v1/settings with only filled positions and
// the published slot values folded back to their stored shape.
export function buildPresetFromEnv(values) {
  const preset = {};
  for (const stage of STAGES) {
    preset[stage] = {};
    for (const position of SLOT_POSITIONS) {
      const slot = slotFromPublishedEnv(values, { stage, position });
      if (slot) preset[stage][position] = slot;
    }
  }
  return preset;
}

// Production reads Stage environ as the dev user; the test harness keeps the
// invoking user so fake proc fixtures stay readable.
export function stageEnvInvocation({
  identity,
  nodeBinary = process.execPath,
  procRoot,
  pids = [],
  isRoot = false,
  testHarness = false,
} = {}) {
  const helperArgs = [STAGE_ENV_HELPER, String(procRoot ?? '/proc'), ...pids.map(String)];
  if (!testHarness && isRoot) {
    return {
      command: SETPRIV_PATH,
      args: [
        `--reuid=${identity.uid}`,
        `--regid=${identity.gid}`,
        '--clear-groups',
        nodeBinary,
        ...helperArgs,
      ],
    };
  }
  return { command: nodeBinary, args: helperArgs };
}

function parseHelperResults(stdout, requestedPids) {
  const outcome = { envs: new Map(), refused: 0 };
  let parsed;
  try {
    parsed = JSON.parse(String(stdout ?? ''));
  } catch {
    return outcome;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return outcome;
  const wanted = new Set(requestedPids);
  for (const [pidKey, item] of Object.entries(parsed)) {
    if (!/^[1-9][0-9]*$/.test(pidKey)) continue;
    const pid = Number.parseInt(pidKey, 10);
    if (!wanted.has(pid) || !item || typeof item !== 'object' || Array.isArray(item)) continue;
    if (item.status === 'refused') {
      outcome.refused += 1;
      continue;
    }
    if (item.status !== 'ok') continue;
    const values = new Map();
    const env = item.env && typeof item.env === 'object' && !Array.isArray(item.env)
      ? item.env
      : {};
    for (const [name, value] of Object.entries(env)) {
      if (typeof value === 'string' && ALLOWED_NAMES.has(name)) values.set(name, value);
    }
    outcome.envs.set(pid, values);
  }
  return outcome;
}

// Runs one helper process per snapshot for all Stage env reads. Nothing but
// allowlisted slot names crosses back from the helper.
export function readStageEnvs({
  procRoot = '/proc',
  pids = [],
  env = process.env,
  options,
  testHarness,
  spawnImpl = spawn,
  isRoot = typeof process.getuid === 'function' && process.getuid() === 0,
} = {}) {
  const uniquePids = [...new Set(
    (Array.isArray(pids) ? pids : []).filter((pid) => Number.isInteger(pid) && pid > 0)
  )];
  const empty = { envs: new Map(), refused: 0 };
  if (uniquePids.length === 0) return Promise.resolve(empty);
  const opts = options ?? resolveRuntimeOptions(env);
  const identity = hcDevIdentity(env, opts);
  const call = stageEnvInvocation({
    identity,
    nodeBinary: process.execPath,
    procRoot,
    pids: uniquePids,
    isRoot,
    testHarness: testHarness ?? Boolean(opts.testHarness),
  });
  const childEnv = {
    HOME: identity.volumeRoot,
    USER: identity.user,
    LOGNAME: identity.user,
    PATH: identity.path,
  };
  return new Promise((resolve) => {
    let child;
    try {
      child = spawnImpl(call.command, call.args, {
        env: childEnv,
        stdio: ['ignore', 'pipe', 'pipe'],
      });
    } catch {
      resolve(empty);
      return;
    }
    let stdout = '';
    let bytes = 0;
    let settled = false;
    let timer = null;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      resolve(result);
    };
    if (child.stdout) {
      child.stdout.on('data', (chunk) => {
        if (settled) return;
        bytes += chunk.length;
        if (bytes > MAX_HELPER_STDOUT) {
          try { child.kill('SIGKILL'); } catch {}
          finish(empty);
          return;
        }
        stdout += chunk.toString('utf8');
      });
    }
    if (child.stderr) child.stderr.on('data', () => {});
    child.on('error', () => finish(empty));
    child.on('close', (code) => {
      if (code === 0) finish(parseHelperResults(stdout, uniquePids));
      else finish(empty);
    });
    timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch {}
      finish(empty);
    }, HELPER_TIMEOUT_MS);
    if (timer.unref) timer.unref();
  });
}
