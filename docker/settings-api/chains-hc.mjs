// Read-only hc client for GET /v1/chains: refuses to auto-start a stopped core
// outside the test harness and runs hc as the dev user. Node built-ins only.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { applyRuntimeOptions, resolveRuntimeOptions } from './runtime.mjs';

export const DEFAULT_HC_TIMEOUT_MS = 5000;
const MAX_STDOUT_BYTES = 4 * 1024 * 1024;
const SETPRIV_PATH = '/usr/bin/setpriv';
const DEFAULT_DEV_HOME = '/config';
const DEFAULT_DEV_USER = 'dev';
const DEFAULT_DEV_UID = 1000;
const DEFAULT_HC_PATH = '/usr/local/bin:/usr/bin:/bin';

function parseDevId(raw, fallback) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const parsed = Number.parseInt(String(raw), 10);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

function stringEnv(env) {
  const out = {};
  if (!env || typeof env !== 'object') return out;
  for (const [name, value] of Object.entries(env)) {
    if (value === undefined || value === null) continue;
    out[name] = String(value);
  }
  return out;
}

export function hcDevIdentity(env = process.env, options = resolveRuntimeOptions(env)) {
  const source = env && typeof env === 'object' ? env : {};
  const volumeRoot = options.volumeRoot || DEFAULT_DEV_HOME;
  const user = source.DEVSERVER_USER || DEFAULT_DEV_USER;
  const uid = parseDevId(source.DEVSERVER_UID, DEFAULT_DEV_UID);
  const gid = parseDevId(source.DEVSERVER_GID, uid);
  const devPath = `${volumeRoot}/.local/bin:${DEFAULT_HC_PATH}`;
  return { volumeRoot, user, uid, gid, path: devPath };
}

// Clean environment and privilege drop for a real hc read. The settings API
// runs as root while hc state belongs to the dev user; it must never inherit
// deploy secrets or auto-start a core as root. Tests under --test-harness pass
// a fake hc binary directly and skip both the socket guard and setpriv.
export function hcInvocation({ identity, binary, isRoot, testHarness, env }) {
  if (testHarness) {
    return { command: binary, args: [], env: stringEnv(env) };
  }
  const cleanEnv = {
    HOME: identity.volumeRoot,
    USER: identity.user,
    LOGNAME: identity.user,
    PATH: identity.path,
  };
  if (isRoot) {
    return {
      command: SETPRIV_PATH,
      args: [
        `--reuid=${identity.uid}`,
        `--regid=${identity.gid}`,
        '--clear-groups',
        binary,
      ],
      env: cleanEnv,
    };
  }
  return { command: binary, args: [], env: cleanEnv };
}

export function hcSocketPath(home) {
  const dir = path.join(home, '.local', 'state', 'herdr-core', 'default');
  const lock = path.join(dir, 'core.lock');
  try {
    if (fs.statSync(lock).isFile()) {
      const content = fs.readFileSync(lock, 'utf8').trim();
      if (content !== '') return content;
    }
  } catch {
    // No lock file: fall back to hc's default socket path.
  }
  return path.join(dir, 'default.sock');
}

// Mirrors docker/hc-resume-record.sh: a listener owns the socket only when a
// /proc/net/unix row has the accept flag and LISTEN state for that path.
export function socketHasListener({ socketPath, procNetUnixPath }) {
  if (typeof socketPath !== 'string' || socketPath === '') return false;
  try {
    if (!fs.statSync(socketPath).isSocket()) return false;
  } catch {
    return false;
  }
  let text;
  try {
    text = fs.readFileSync(procNetUnixPath, 'utf8');
  } catch {
    return false;
  }
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (trimmed === '') continue;
    const parts = trimmed.split(/\s+/);
    if (parts.length < 8) continue;
    if (parts[3] !== '00010000' || parts[5] !== '01') continue;
    if (parts[parts.length - 1] === socketPath) return true;
  }
  return false;
}

function findExecutable(binary, pathValue) {
  for (const dir of String(pathValue).split(path.delimiter)) {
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

// Reads terminal text through hc read and parses the JSON envelope. Returns
// null on any failure or malformed body so callers never see raw output/errors.
export async function readTerminalText(hc, address) {
  if (!hc || typeof hc.read !== 'function') return null;
  if (typeof address !== 'string' || address === '') return null;
  let result;
  try {
    result = await hc.read(address);
  } catch {
    return null;
  }
  if (!result || result.ok !== true) return null;
  let parsed;
  try {
    parsed = JSON.parse(String(result.stdout ?? ''));
  } catch {
    return null;
  }
  if (
    !parsed
    || typeof parsed !== 'object'
    || Array.isArray(parsed)
    || typeof parsed.text !== 'string'
  ) {
    return null;
  }
  return parsed.text;
}

export function createHcClient({
  env = process.env,
  options,
  procRoot = '/proc',
  testHarness,
  hcBinary,
  timeoutMs,
  spawnImpl = spawn,
  procNetUnixPath,
} = {}) {
  const sourceEnv = env && typeof env === 'object' ? env : {};
  const opts = applyRuntimeOptions(options ?? resolveRuntimeOptions(sourceEnv), {
    testHarness,
    hcBinary,
  });
  const identity = hcDevIdentity(sourceEnv, opts);
  const netUnixPath = procNetUnixPath ?? path.join(procRoot, 'net', 'unix');
  const callTimeoutMs = Number.isFinite(timeoutMs) && timeoutMs > 0
    ? timeoutMs
    : opts.chainsHcTimeoutMs;
  const harness = Boolean(opts.testHarness);

  function resolveCall() {
    if (harness) {
      const binary = opts.hcBinary || '';
      if (binary === '') return { error: { ok: false, kind: 'missing' } };
      return hcInvocation({
        identity,
        binary,
        isRoot: false,
        testHarness: true,
        env: sourceEnv,
      });
    }
    const socketPath = hcSocketPath(identity.volumeRoot);
    if (!socketHasListener({ socketPath, procNetUnixPath: netUnixPath })) {
      return { error: { ok: false, kind: 'no-core' } };
    }
    const binary = findExecutable('hc', identity.path);
    if (!binary) return { error: { ok: false, kind: 'missing' } };
    const isRoot = typeof process.getuid === 'function' && process.getuid() === 0;
    return hcInvocation({ identity, binary, isRoot, testHarness: false, env: sourceEnv });
  }

  // Spawns hc in its own process group so a timeout can end only the
  // processes this call started (SIGTERM, then SIGKILL) and resolves even
  // when grandchildren hold the stdout/stderr pipes open. stderr is drained
  // and discarded: hc error text may carry prompts, paths or keys.
  function run(args) {
    return new Promise((resolve) => {
      const call = resolveCall();
      if (call.error) {
        resolve(call.error);
        return;
      }
      let child;
      try {
        child = spawnImpl(call.command, [...call.args, ...args], {
          env: call.env,
          stdio: ['ignore', 'pipe', 'pipe'],
          detached: true,
        });
      } catch (err) {
        resolve({
          ok: false,
          kind: err && err.code === 'ENOENT' ? 'missing' : 'error',
        });
        return;
      }
      let stdout = '';
      let stdoutBytes = 0;
      let settled = false;
      let timer = null;
      let killTimer = null;
      const signalGroup = (signal) => {
        if (!child || !Number.isInteger(child.pid) || child.pid <= 0) return;
        try {
          // Negative pid targets only the process group this detached child
          // started, never other processes.
          process.kill(-child.pid, signal);
        } catch {
          // The group already exited; never signal any other process.
        }
      };
      const terminate = () => {
        signalGroup('SIGTERM');
        if (!killTimer) {
          killTimer = setTimeout(() => signalGroup('SIGKILL'), 200);
          if (killTimer.unref) killTimer.unref();
        }
      };
      const settle = (result) => {
        if (settled) return;
        settled = true;
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        resolve(result);
      };
      if (child.stdout) {
        child.stdout.on('data', (chunk) => {
          if (settled) return;
          stdoutBytes += chunk.length;
          if (stdoutBytes > MAX_STDOUT_BYTES) {
            terminate();
            settle({ ok: false, kind: 'error' });
            return;
          }
          stdout += chunk.toString('utf8');
        });
      }
      if (child.stderr) child.stderr.on('data', () => {});
      child.on('error', (err) => {
        if (err && err.code === 'ENOENT') settle({ ok: false, kind: 'missing' });
        else settle({ ok: false, kind: 'error' });
      });
      child.on('close', (code) => {
        if (code === 0) {
          settle({ ok: true, stdout });
        } else if (typeof code === 'number') {
          settle({ ok: false, kind: 'exit', code });
        } else {
          settle({ ok: false, kind: 'error' });
        }
      });
      timer = setTimeout(() => {
        if (settled) return;
        terminate();
        try {
          child.stdout?.destroy();
        } catch {}
        try {
          child.stderr?.destroy();
        } catch {}
        try {
          child.unref?.();
        } catch {}
        settle({ ok: false, kind: 'timeout' });
      }, callTimeoutMs);
    });
  }

  return {
    list() {
      return run(['ls', '--json', '--all']);
    },
    get(address) {
      return run(['get', String(address), '--json']);
    },
    read(address) {
      return run(['read', String(address), '--json', '--lines', '500']);
    },
  };
}
