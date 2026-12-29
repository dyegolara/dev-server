// GET /v1/chains collector: hc Stage terminals, local git repo/branch and
// read-only state detection from process, terminal and marker data. Node
// built-ins only.
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { AGENT_DEFS, STAGE_KEBAB, stageFromKebab } from './catalog.mjs';
import { createChainsCache } from './chains-cache.mjs';
import { readStageEnvs } from './chains-env.mjs';
import { createHcClient, readTerminalText } from './chains-hc.mjs';
import { hcRefreshLockHeld } from './chains-lock.mjs';
import { LAUNCH_SCRIPT_RE, applySlotPreset, planSlotPreset } from './chains-preset.mjs';
import { parseTerminalOutput, readStalledMarker } from './chains-state.mjs';
import { DEFAULTS } from './runtime.mjs';

export const CHAIN_HISTORY_WINDOW_MS = 7 * 24 * 60 * 60 * 1000;

const STAGE_TERMINAL_RE = new RegExp(
  `^chain-(\\d+)-(${Object.values(STAGE_KEBAB).join('|')})$`
);
const AGENT_BINARIES = new Set(AGENT_DEFS.map((def) => def.binary));
const NODE_LIKE_BINARIES = new Set(['node', 'nodejs', 'bun', 'deno', 'env']);

export class ChainsUnavailableError extends Error {
  constructor(problem) {
    super(problem);
    this.name = 'ChainsUnavailableError';
    this.problem = problem;
  }
}

export function parseStageTerminalName(name) {
  if (typeof name !== 'string') return null;
  const match = STAGE_TERMINAL_RE.exec(name);
  if (!match) return null;
  return { spec: Number.parseInt(match[1], 10), stage: stageFromKebab(match[2]) };
}

export function parseRepoFromRemote(raw) {
  const text = typeof raw === 'string' ? raw.trim() : '';
  if (text === '') return null;
  let pathname;
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(text)) {
    try {
      pathname = new URL(text).pathname;
    } catch {
      return null;
    }
  } else {
    const colon = text.indexOf(':');
    if (colon === -1) return null;
    pathname = text.slice(colon + 1);
  }
  pathname = pathname.replace(/^\/+/, '').replace(/\/+$/, '');
  if (pathname.endsWith('.git')) pathname = pathname.slice(0, -4);
  const parts = pathname.split('/').filter((part) => part !== '');
  if (parts.length < 2) return null;
  return `${parts[parts.length - 2]}/${parts[parts.length - 1]}`;
}

function readStatFields(procRoot, pidName) {
  try {
    const text = fs.readFileSync(path.join(procRoot, pidName, 'stat'), 'utf8');
    const close = text.lastIndexOf(')');
    if (close === -1) return null;
    return text.slice(close + 1).trim().split(/\s+/);
  } catch {
    return null;
  }
}

function readPpid(procRoot, pidName) {
  const rest = readStatFields(procRoot, pidName);
  if (!rest || rest.length < 2) return null;
  const ppid = Number.parseInt(rest[1], 10);
  return Number.isInteger(ppid) ? ppid : null;
}

// Linux /proc/stat btime is boot time in seconds; /proc/<pid>/stat field 22
// is starttime in USER_HZ (100) ticks after boot.
function readBootTimeSeconds(procRoot) {
  try {
    const text = fs.readFileSync(path.join(procRoot, 'stat'), 'utf8');
    for (const line of text.split('\n')) {
      if (!line.startsWith('btime ')) continue;
      const value = Number.parseInt(line.slice(6).trim(), 10);
      return Number.isInteger(value) && value >= 0 ? value : null;
    }
  } catch {
    // Missing btime leaves the process start time unknown.
  }
  return null;
}

function readProcessStartMs(procRoot, pid) {
  const btime = readBootTimeSeconds(procRoot);
  if (btime === null) return null;
  const rest = readStatFields(procRoot, String(pid));
  if (!rest || rest.length < 20) return null;
  const ticks = Number.parseInt(rest[19], 10);
  if (!Number.isInteger(ticks) || ticks < 0) return null;
  const startMs = btime * 1000 + ticks * 10;
  return Number.isFinite(startMs) ? startMs : null;
}

// Builds ppid -> children from <procRoot>/<pid>/stat once per request.
export function buildProcessTree(procRoot = DEFAULTS.chainsProcRoot) {
  const children = new Map();
  let entries;
  try {
    entries = fs.readdirSync(procRoot);
  } catch {
    return children;
  }
  for (const entry of entries) {
    if (!/^\d+$/.test(entry)) continue;
    const pid = Number.parseInt(entry, 10);
    if (!Number.isInteger(pid)) continue;
    const ppid = readPpid(procRoot, entry);
    if (ppid === null) continue;
    const list = children.get(ppid);
    if (list) list.push(pid);
    else children.set(ppid, [pid]);
  }
  return children;
}

function readCmdline(procRoot, pid) {
  try {
    return fs.readFileSync(path.join(procRoot, String(pid), 'cmdline'), 'utf8');
  } catch {
    return null;
  }
}

export function terminalProcessRoots(terminal) {
  const roots = [];
  if (Number.isInteger(terminal?.pid) && terminal.pid > 0) roots.push(terminal.pid);
  const foregroundPid = terminal?.foregroundPid;
  if (Number.isInteger(foregroundPid) && foregroundPid > 0 && foregroundPid !== terminal?.pid) {
    roots.push(foregroundPid);
  }
  return roots;
}

function* processSubtree({
  procRoot = DEFAULTS.chainsProcRoot,
  roots = [],
  tree,
} = {}) {
  const rootPids = (Array.isArray(roots) ? roots : [])
    .filter((pid) => Number.isInteger(pid) && pid > 0);
  if (rootPids.length === 0) return;
  const children = tree ?? buildProcessTree(procRoot);
  const stack = [...new Set(rootPids)];
  const seen = new Set();
  while (stack.length > 0) {
    const pid = stack.pop();
    if (seen.has(pid)) continue;
    seen.add(pid);
    const cmdline = readCmdline(procRoot, pid);
    if (cmdline !== null) yield { pid, cmdline };
    const kids = children.get(pid);
    if (kids) {
      for (const child of kids) {
        if (!seen.has(child)) stack.push(child);
      }
    }
  }
}

function processTreeMatches({
  procRoot = DEFAULTS.chainsProcRoot,
  roots = [],
  tree,
  match,
} = {}) {
  for (const { cmdline } of processSubtree({ procRoot, roots, tree })) {
    if (match(cmdline)) return true;
  }
  return false;
}

// Finds the launch script process under the terminal roots and its start
// time when /proc provides it. With more than one match the later start wins.
function findRunningLaunch({
  procRoot = DEFAULTS.chainsProcRoot,
  roots = [],
  tree,
} = {}) {
  let found = null;
  for (const { pid, cmdline } of processSubtree({ procRoot, roots, tree })) {
    if (!cmdline.split('\0').some((arg) => LAUNCH_SCRIPT_RE.test(arg))) continue;
    const startMs = readProcessStartMs(procRoot, pid);
    if (!found) {
      found = { pid, startMs };
    } else if (
      Number.isFinite(startMs)
      && (!Number.isFinite(found.startMs) || startMs > found.startMs)
    ) {
      found = { pid, startMs };
    }
  }
  return found;
}

export function isLaunchRunning({
  procRoot = DEFAULTS.chainsProcRoot,
  roots = [],
  tree,
} = {}) {
  return findRunningLaunch({ procRoot, roots, tree }) !== null;
}

function cmdlineLooksLikeAgent(cmdline) {
  const tokens = cmdline.split('\0').filter((token) => token !== '');
  if (tokens.length === 0) return false;
  const first = path.basename(tokens[0]);
  if (AGENT_BINARIES.has(first)) return true;
  if (!NODE_LIKE_BINARIES.has(first)) return false;
  for (const token of tokens.slice(1, 4)) {
    if (token.startsWith('-') || token.includes('=')) continue;
    return AGENT_BINARIES.has(path.basename(token));
  }
  return false;
}

// An Agent descendant means the wrapper is running the Agent itself, not
// sleeping in a usage-limit wait even if an older WAITING line remains.
export function isAgentRunning({
  procRoot = DEFAULTS.chainsProcRoot,
  roots = [],
  tree,
} = {}) {
  return processTreeMatches({
    procRoot,
    roots,
    tree,
    match: cmdlineLooksLikeAgent,
  });
}

// Basic process-only seam kept for unit checks; collectChains also reads the
// stalled marker and current terminal output for waiting_limit/failed.
export function resolveTerminalState({ terminal, procRoot, tree }) {
  if (terminal.state === 'finished') {
    return { state: 'idle', waitingUntil: null, problem: null };
  }
  const working = isLaunchRunning({
    procRoot,
    roots: terminalProcessRoots(terminal),
    tree,
  });
  return {
    state: working ? 'working' : 'idle',
    waitingUntil: null,
    problem: null,
  };
}

// Returns null when the Chain cannot be fully read; callers skip that Chain.
async function resolveChainState({ terminal, hc, procRoot, tree, readText }) {
  const marker = readStalledMarker({
    worktree: terminal.worktree,
    spec: terminal.spec,
    stage: terminal.stage,
    stageStartedMs: Number.isFinite(terminal.stageStartedMs)
      ? terminal.stageStartedMs
      : terminal.createdMs,
  });
  if (marker.failed) {
    return { state: 'failed', waitingUntil: null, problem: marker.problem };
  }
  if (!terminal.running) {
    return { state: 'idle', waitingUntil: null, problem: null };
  }
  const roots = terminalProcessRoots(terminal);
  const text = typeof readText === 'function'
    ? await readText()
    : await readTerminalText(hc, terminal.address);
  if (text === null) return null;
  const output = parseTerminalOutput(text, {
    spec: terminal.spec,
    stage: terminal.stage,
  });
  if (output.failed) {
    return { state: 'failed', waitingUntil: null, problem: output.problem };
  }
  if (!isAgentRunning({ procRoot, roots, tree }) && output.waitingUntil) {
    return { state: 'waiting_limit', waitingUntil: output.waitingUntil, problem: null };
  }
  return { state: 'working', waitingUntil: null, problem: null };
}

function gitEnv(env) {
  const source = env && typeof env === 'object' ? env : {};
  const pathValue = typeof source.PATH === 'string' && source.PATH !== ''
    ? source.PATH
    : '/usr/local/bin:/usr/bin:/bin';
  const home = typeof source.HOME === 'string' && source.HOME !== ''
    ? source.HOME
    : (typeof source.DEVSERVER_HOME === 'string' && source.DEVSERVER_HOME !== ''
      ? source.DEVSERVER_HOME
      : '/config');
  return {
    HOME: home,
    PATH: pathValue,
    LC_ALL: 'C',
    GIT_OPTIONAL_LOCKS: '0',
    GIT_TERMINAL_PROMPT: '0',
  };
}

function runGit({ worktree, args, env }) {
  return new Promise((resolve) => {
    try {
      execFile(
        'git',
        ['-c', 'safe.directory=*', '-C', worktree, ...args],
        {
          env: gitEnv(env),
          encoding: 'utf8',
          timeout: 5000,
          maxBuffer: 1024 * 1024,
        },
        (err, stdout) => {
          if (err) {
            resolve(null);
            return;
          }
          resolve(String(stdout ?? '').trim());
        }
      );
    } catch {
      resolve(null);
    }
  });
}

export async function readGitInfo(worktree, { env = process.env } = {}) {
  let isDirectory = false;
  try {
    isDirectory = typeof worktree === 'string' && fs.statSync(worktree).isDirectory();
  } catch {
    isDirectory = false;
  }
  if (!isDirectory) return { repo: null, branch: null };
  const [remoteRaw, branchRaw] = await Promise.all([
    runGit({ worktree, args: ['remote', 'get-url', 'origin'], env }),
    runGit({ worktree, args: ['rev-parse', '--abbrev-ref', 'HEAD'], env }),
  ]);
  const detached = branchRaw === null || branchRaw === '' || branchRaw === 'HEAD';
  return {
    repo: remoteRaw === null ? null : parseRepoFromRemote(remoteRaw),
    branch: detached ? null : branchRaw,
  };
}

function parseHcListing(stdout) {
  try {
    const parsed = JSON.parse(String(stdout ?? ''));
    if (Array.isArray(parsed)) return parsed;
    if (parsed && typeof parsed === 'object' && Array.isArray(parsed.terminals)) {
      return parsed.terminals;
    }
  } catch {
    // Invalid JSON is a global hc read failure.
  }
  return null;
}

function parseHcTerminal(stdout) {
  try {
    const parsed = JSON.parse(String(stdout ?? ''));
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) return parsed;
  } catch {
    // A malformed terminal body makes that chain unreadable, not the request.
  }
  return null;
}

function listFailureProblem(result) {
  if (!result) return 'hc ls failed';
  if (result.kind === 'missing') return 'hc binary unavailable';
  if (result.kind === 'no-core') return 'hc core not running';
  if (result.kind === 'timeout') return 'hc ls timed out';
  if (result.kind === 'exit') return `hc ls failed (exit ${result.code})`;
  return 'hc ls failed';
}

// Applies the default 7-day working/waiting filter over one cached full
// snapshot so default and ?all=true requests share the same hc read.
export function filterChainsSnapshot(snapshot, { all = false } = {}) {
  const checkedAt = snapshot && typeof snapshot.checkedAt === 'string'
    ? snapshot.checkedAt
    : '';
  const chains = Array.isArray(snapshot?.chains) ? snapshot.chains : [];
  if (all) return { checkedAt, chains: chains.slice() };
  const nowMs = Date.parse(checkedAt);
  const filtered = chains.filter((chain) => {
    if (!chain || typeof chain !== 'object') return false;
    if (chain.state === 'working' || chain.state === 'waiting_limit') return true;
    const startedMs = Date.parse(chain.stageStartedAt);
    return Number.isFinite(nowMs) && Number.isFinite(startedMs)
      && nowMs - startedMs <= CHAIN_HISTORY_WINDOW_MS;
  });
  return { checkedAt, chains: filtered };
}

function chainKey(worktree, spec) {
  return `${worktree}\0${spec}`;
}

export async function collectChains({
  all = false,
  hc,
  procRoot = DEFAULTS.chainsProcRoot,
  env = process.env,
  now = new Date(),
  gitRunner,
  testHarness = false,
  readEnvs = readStageEnvs,
  log,
} = {}) {
  const nowDate = now instanceof Date ? now : new Date(now);
  const nowMs = nowDate.getTime();
  if (!Number.isFinite(nowMs)) throw new Error('invalid chains time');

  const listing = await hc.list();
  if (!listing || !listing.ok) {
    throw new ChainsUnavailableError(listFailureProblem(listing ?? {}));
  }
  const entries = parseHcListing(listing.stdout);
  if (entries === null) {
    throw new ChainsUnavailableError('hc ls returned invalid JSON');
  }

  const poisoned = new Set();
  const terminals = [];
  const seenAddresses = new Set();
  let stageTerminalSeen = false;
  const poisonFromListingEntry = (entry) => {
    const stage = parseStageTerminalName(entry?.name);
    const cwd = typeof entry?.cwd === 'string' && entry.cwd !== '' ? entry.cwd : null;
    if (stage && cwd) poisoned.add(chainKey(cwd, stage.spec));
  };

  for (const entry of entries) {
    if (!entry || typeof entry !== 'object') continue;
    // Point 7: hc ls already carries terminal names; only Stage terminals
    // need hc get, never status places, grill/manual or unnamed terminals.
    const listedStage = parseStageTerminalName(
      typeof entry.name === 'string' ? entry.name : null
    );
    if (!listedStage) continue;
    const address = typeof entry.address === 'string' && entry.address !== ''
      ? entry.address
      : null;
    if (!address || seenAddresses.has(address)) continue;
    seenAddresses.add(address);
    stageTerminalSeen = true;

    let got = null;
    try {
      got = await hc.get(address);
    } catch {
      got = null;
    }
    const body = got && got.ok ? parseHcTerminal(got.stdout) : null;
    if (!body) {
      poisonFromListingEntry(entry);
      continue;
    }
    const rawName = typeof body.name === 'string' && body.name !== ''
      ? body.name
      : entry.name;
    const parsedName = parseStageTerminalName(rawName);
    if (!parsedName) continue;
    const worktree = typeof body.cwd === 'string' && body.cwd !== '' ? body.cwd : null;
    if (!worktree) continue;
    const key = chainKey(worktree, parsedName.spec);
    if (typeof body.created_ms !== 'number' || !Number.isFinite(body.created_ms)) {
      poisoned.add(key);
      continue;
    }
    const foreground = body.foreground && typeof body.foreground === 'object'
      ? body.foreground
      : null;
    const foregroundPid = foreground
      && Number.isInteger(foreground.pid) && foreground.pid > 0
      ? foreground.pid
      : null;
    const pid = Number.isInteger(body.pid) && body.pid > 0 ? body.pid : null;
    const finishedMs = typeof body.finished_ms === 'number' && Number.isFinite(body.finished_ms)
      ? body.finished_ms
      : null;
    const statusMs = typeof body.status_ms === 'number' && Number.isFinite(body.status_ms)
      ? body.status_ms
      : null;
    terminals.push({
      key,
      address,
      worktree,
      spec: parsedName.spec,
      stage: parsedName.stage,
      createdMs: body.created_ms,
      finishedMs,
      statusMs,
      state: typeof body.state === 'string' ? body.state : '',
      pid,
      foregroundPid,
    });
  }

  const groups = new Map();
  for (const terminal of terminals) {
    if (poisoned.has(terminal.key)) continue;
    const list = groups.get(terminal.key);
    if (list) list.push(terminal);
    else groups.set(terminal.key, [terminal]);
  }

  const tree = buildProcessTree(procRoot);
  const textCache = new Map();
  const readTextFor = (terminal) => {
    if (!textCache.has(terminal.address)) {
      textCache.set(terminal.address, readTerminalText(hc, terminal.address));
    }
    return textCache.get(terminal.address);
  };
  const pending = [];
  const envPids = new Set();
  let resolvedChains = 0;
  for (const list of groups.values()) {
    const candidates = list.map((terminal) => {
      const launch = terminal.state === 'finished'
        ? null
        : findRunningLaunch({
          procRoot,
          roots: terminalProcessRoots(terminal),
          tree,
        });
      if (launch) {
        const startMs = Number.isFinite(launch.startMs) ? launch.startMs : terminal.createdMs;
        return {
          ...terminal,
          running: true,
          launchPid: launch.pid,
          stageStartedMs: startMs,
          orderMs: startMs,
        };
      }
      let startMs = terminal.createdMs;
      if (Number.isFinite(terminal.statusMs) && terminal.statusMs > startMs) {
        startMs = terminal.statusMs;
      }
      // A finished terminal's finish time only orders ended Stages; the Stage
      // start used for window, sort and marker freshness never moves to it.
      const orderMs = terminal.state === 'finished'
        && Number.isFinite(terminal.finishedMs)
        && terminal.finishedMs > startMs
        ? terminal.finishedMs
        : startMs;
      return {
        ...terminal,
        running: false,
        launchPid: null,
        stageStartedMs: startMs,
        orderMs,
      };
    });
    const isNewerStage = (a, b) => {
      if (a.running !== b.running) return a.running;
      if (a.orderMs !== b.orderMs) return a.orderMs > b.orderMs;
      if (a.stageStartedMs !== b.stageStartedMs) return a.stageStartedMs > b.stageStartedMs;
      return a.createdMs > b.createdMs;
    };
    let current = candidates[0];
    let earliestMs = candidates[0].createdMs;
    for (const terminal of candidates.slice(1)) {
      if (isNewerStage(terminal, current)) current = terminal;
      if (terminal.createdMs < earliestMs) earliestMs = terminal.createdMs;
    }
    const stateInfo = await resolveChainState({
      terminal: current,
      hc,
      procRoot,
      tree,
      readText: () => readTextFor(current),
    });
    if (stateInfo === null) continue;
    resolvedChains += 1;
    const withinWindow = nowMs - current.stageStartedMs <= CHAIN_HISTORY_WINDOW_MS;
    const include =
      all
      || stateInfo.state === 'working'
      || stateInfo.state === 'waiting_limit'
      || withinWindow;
    if (!include) continue;
    let plan;
    try {
      plan = await planSlotPreset({
        terminal: current,
        procRoot,
        tree,
        roots: terminalProcessRoots(current),
        launchPid: current.launchPid,
        readText: () => readTextFor(current),
        spec: current.spec,
        stage: current.stage,
      });
    } catch {
      plan = { kind: 'none', envPids: [] };
    }
    for (const pid of Array.isArray(plan.envPids) ? plan.envPids : []) {
      if (Number.isInteger(pid) && pid > 0) envPids.add(pid);
    }
    pending.push({ current, earliestMs, stateInfo, plan });
  }

  let envResult = { envs: new Map(), refused: 0 };
  if (envPids.size > 0) {
    try {
      envResult = await readEnvs({
        procRoot,
        pids: [...envPids],
        env,
        testHarness,
      });
    } catch {
      envResult = { envs: new Map(), refused: 0 };
    }
  }
  const envs = envResult && envResult.envs instanceof Map
    ? envResult.envs
    : new Map();
  const refused = envResult && Number.isInteger(envResult.refused)
    ? envResult.refused
    : 0;
  if (refused > 0 && typeof log === 'function') {
    log(`chains: environment read refused for ${refused} process(es)`);
  }
  const selected = [];
  for (const item of pending) {
    let slotPreset;
    try {
      slotPreset = await applySlotPreset({
        plan: item.plan,
        envs,
        readText: () => readTextFor(item.current),
        spec: item.current.spec,
        stage: item.current.stage,
      });
    } catch {
      slotPreset = { slot: null, preset: null };
    }
    selected.push({ ...item, slotPreset });
  }

  if (stageTerminalSeen && resolvedChains === 0) {
    throw new ChainsUnavailableError('hc could not read any Chain');
  }

  selected.sort((a, b) => {
    if (b.current.stageStartedMs !== a.current.stageStartedMs) {
      return b.current.stageStartedMs - a.current.stageStartedMs;
    }
    const byWorktree = a.current.worktree.localeCompare(b.current.worktree);
    if (byWorktree !== 0) return byWorktree;
    return a.current.spec - b.current.spec;
  });

  const chains = await Promise.all(
    selected.map(async ({ current, earliestMs, stateInfo, slotPreset }) => {
      const git = typeof gitRunner === 'function'
        ? await gitRunner(current.worktree, { env })
        : await readGitInfo(current.worktree, { env });
      return {
        spec: current.spec,
        repo: git.repo,
        branch: git.branch,
        worktree: current.worktree,
        state: stateInfo.state,
        stage: current.stage,
        stageStartedAt: new Date(current.stageStartedMs).toISOString(),
        startedAt: new Date(earliestMs).toISOString(),
        slot: slotPreset.slot,
        preset: slotPreset.preset,
        waitingUntil: stateInfo.waitingUntil,
        problem: stateInfo.problem,
      };
    })
  );

  return { checkedAt: nowDate.toISOString(), chains };
}

export function createChainsService({
  env = process.env,
  procRoot = DEFAULTS.chainsProcRoot,
  testHarness,
  hcBinary,
  now = () => new Date(),
  hcClient,
  gitRunner,
  cacheTtlMs = DEFAULTS.chainsCacheTtlMs,
  hcTimeoutMs = DEFAULTS.chainsHcTimeoutMs,
  clock = () => Date.now(),
  log,
  readEnvs,
} = {}) {
  const sourceEnv = env && typeof env === 'object' ? env : {};
  const harness = testHarness === undefined
    ? sourceEnv.DEV_ENV_SYNC_TEST_HARNESS === '1'
    : Boolean(testHarness);
  const lockFile = typeof sourceEnv.HC_REFRESH_LOCK_FILE === 'string'
    && sourceEnv.HC_REFRESH_LOCK_FILE !== ''
    ? sourceEnv.HC_REFRESH_LOCK_FILE
    : DEFAULTS.hcRefreshLockFile;
  const client = hcClient ?? createHcClient({
    env: sourceEnv,
    procRoot,
    testHarness: harness,
    hcBinary: hcBinary ?? (sourceEnv.DEV_ENV_SYNC_HC || null),
    timeoutMs: hcTimeoutMs,
  });
  const cache = createChainsCache({
    ttlMs: cacheTtlMs,
    now: clock,
    read: async () => {
      const instant = typeof now === 'function' ? now() : now;
      if (await hcRefreshLockHeld({ lockFile })) {
        throw new ChainsUnavailableError('hc refresh in progress');
      }
      return collectChains({
        all: true,
        hc: client,
        procRoot,
        env: sourceEnv,
        now: instant,
        gitRunner,
        testHarness: harness,
        readEnvs,
        log,
      });
    },
  });
  return {
    async listChains({ all = false } = {}) {
      const snapshot = await cache.get();
      return filterChainsSnapshot(snapshot, { all });
    },
  };
}
