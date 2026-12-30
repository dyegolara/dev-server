// Catalog model list acquisition and cache: agent CLI lists, models.dev
// snapshot, catalog_cache SQL/deferred writes and loadCatalog.
// Node built-ins only.
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { sanitizeReason } from './sanitize.mjs';
import {
  AGENT_DEFS,
  SLOT_POSITIONS,
  SOURCE_AGENT_CLI,
  SOURCE_MODELS_DEV,
  SOURCE_NONE,
  STAGES,
  canonicalEffortForAgent,
} from './catalog.mjs';
import { sortUniqueStrings } from './catalog-parsers.mjs';
import {
  effortSupportForModel,
  modeMetadata,
  supportedModesForModel,
} from './catalog-validation.mjs';
import { envPositiveInt } from './validation.mjs';
import { DEFAULTS } from './runtime.mjs';

export const DEFAULT_MODELS_DEV_URL = DEFAULTS.modelsDevUrl;
export const DEFAULT_CACHE_TTL_MS = DEFAULTS.cacheTtlMs;
export const DEFAULT_CLI_TIMEOUT_MS = DEFAULTS.cliTimeoutMs;
export const DEFAULT_MODELS_DEV_TIMEOUT_MS = DEFAULTS.modelsDevTimeoutMs;
const SETPRIV_PATH = '/usr/bin/setpriv';
const DEFAULT_DEV_HOME = '/config';
const DEFAULT_DEV_USER = 'dev';
const DEFAULT_DEV_UID = 1000;
const DEFAULT_SYSTEM_PATH = '/usr/local/bin:/usr/bin:/bin';

// models.dev provider ids mapped onto this API's provider ids. copilot's
// models.dev id is github-copilot (env COPILOT_GITHUB_TOKEN); nousresearch/portal
// has no models.dev provider.
export const MODELS_DEV_PROVIDER_MAP = Object.freeze({
  'opencode-go': 'opencode-go',
  openrouter: 'openrouter',
  openai: 'openai',
  xai: 'xai',
  anthropic: 'anthropic',
  copilot: 'github-copilot',
  'nousresearch/portal': null,
});

function normalizeReasoningOptions(value) {
  if (!Array.isArray(value)) return null;
  return value
    .filter((item) => item && typeof item === 'object')
    .map((item) => {
      const out = { type: typeof item.type === 'string' ? item.type : '' };
      if (Array.isArray(item.values)) out.values = item.values.filter((v) => typeof v === 'string');
      return out;
    });
}

function normalizeModelRecord(item, fallbackId) {
  if (!item || typeof item !== 'object') return null;
  const id = typeof item.id === 'string' && item.id.trim() !== ''
    ? item.id
    : (typeof fallbackId === 'string' && fallbackId !== '' ? fallbackId : null);
  if (!id) return null;
  return {
    id,
    reasoning: typeof item.reasoning === 'boolean' ? item.reasoning : null,
    reasoning_options: normalizeReasoningOptions(item.reasoning_options),
  };
}

function parseDevId(raw, fallback) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const parsed = Number.parseInt(String(raw), 10);
  return Number.isInteger(parsed) && parsed >= 0 ? parsed : fallback;
}

// The CLI model lists run as the dev user: dev home, user and PATH with the
// volume bin directories ahead of the system PATH, and every DEVSERVER_*
// deploy variable stripped.
function devUserEnvironment(env = process.env, volumeRoot) {
  const merged = {};
  if (env && typeof env === 'object') {
    for (const [name, value] of Object.entries(env)) {
      if (value === undefined || value === null) continue;
      merged[name] = String(value);
    }
  }
  const home = volumeRoot || merged.DEVSERVER_HOME || DEFAULT_DEV_HOME;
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

function findExecutable(binary, env = process.env) {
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

function isFresh(fetchedAt, nowMs, ttlMs) {
  if (typeof fetchedAt !== 'string' || fetchedAt === '') return false;
  const fetchedMs = Date.parse(fetchedAt);
  if (!Number.isFinite(fetchedMs)) return false;
  return nowMs - fetchedMs < ttlMs;
}

function readCacheRow(db, cacheKey) {
  const row = db
    .prepare('SELECT cache_key, source, fetched_at, payload, problem FROM catalog_cache WHERE cache_key = ?')
    .get(cacheKey);
  return row ?? null;
}

function writeCacheRow(db, cacheKey, { source, fetchedAt, payload, problem }) {
  db.prepare(`
    INSERT INTO catalog_cache(cache_key, source, fetched_at, payload, problem)
    VALUES (?, ?, ?, ?, ?)
    ON CONFLICT(cache_key) DO UPDATE SET
      source = excluded.source,
      fetched_at = excluded.fetched_at,
      payload = excluded.payload,
      problem = excluded.problem
  `).run(cacheKey, source, fetchedAt, payload, problem ?? null);
}

function updateCacheProblem(db, cacheKey, problem) {
  db.prepare('UPDATE catalog_cache SET problem = ? WHERE cache_key = ?').run(problem ?? null, cacheKey);
}

// PATCH validates against a deferred cache so a refused request leaves the DB
// untouched; the collected operations are applied only with a committed change.
function createCatalogCache(db, { defer = false, ops = null } = {}) {
  const pending = defer ? (ops ?? []) : null;
  const overlay = new Map();
  return {
    read(cacheKey) {
      return overlay.has(cacheKey) ? overlay.get(cacheKey) : readCacheRow(db, cacheKey);
    },
    write(cacheKey, { source, fetchedAt, payload, problem }) {
      const normalized = { source, fetchedAt, payload, problem: problem ?? null };
      if (!pending) {
        writeCacheRow(db, cacheKey, normalized);
        return;
      }
      pending.push({ op: 'write', cacheKey, ...normalized });
      overlay.set(cacheKey, {
        cache_key: cacheKey,
        source,
        fetched_at: fetchedAt,
        payload,
        problem: normalized.problem,
      });
    },
    setProblem(cacheKey, problem) {
      const normalized = problem ?? null;
      if (!pending) {
        updateCacheProblem(db, cacheKey, normalized);
        return;
      }
      pending.push({ op: 'problem', cacheKey, problem: normalized });
      const base = overlay.get(cacheKey) ?? readCacheRow(db, cacheKey);
      if (base) overlay.set(cacheKey, { ...base, problem: normalized });
    },
  };
}

export function applyCatalogCacheOps(db, ops) {
  if (!Array.isArray(ops)) return;
  for (const op of ops) {
    if (op.op === 'write') {
      writeCacheRow(db, op.cacheKey, {
        source: op.source,
        fetchedAt: op.fetchedAt,
        payload: op.payload,
        problem: op.problem,
      });
    } else if (op.op === 'problem') {
      updateCacheProblem(db, op.cacheKey, op.problem);
    }
  }
}

function serializeModels(models) {
  return models.map((model) => ({
    id: model.id,
    reasoning: typeof model.reasoning === 'boolean' ? model.reasoning : null,
    reasoning_options: normalizeReasoningOptions(model.reasoning_options),
  }));
}

function parseModelsArray(value) {
  if (!Array.isArray(value)) return null;
  const models = [];
  for (const item of value) {
    const model = normalizeModelRecord(item);
    if (!model) return null;
    models.push(model);
  }
  return models;
}

function parseListPayload(row) {
  if (!row || typeof row.payload !== 'string') return null;
  let parsed;
  try {
    parsed = JSON.parse(row.payload);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || !Array.isArray(parsed.models)) return null;
  return parseModelsArray(parsed.models);
}

function parseSnapshotPayload(row) {
  if (!row || typeof row.payload !== 'string') return null;
  let parsed;
  try {
    parsed = JSON.parse(row.payload);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || !parsed.providers || typeof parsed.providers !== 'object') {
    return null;
  }
  const providers = {};
  for (const [providerId, list] of Object.entries(parsed.providers)) {
    const models = parseModelsArray(list);
    if (models) providers[providerId] = models;
  }
  return providers;
}

export function extractModelsDevProviders(data) {
  const providers = {};
  if (!data || typeof data !== 'object' || Array.isArray(data)) return providers;
  for (const [providerId, devId] of Object.entries(MODELS_DEV_PROVIDER_MAP)) {
    if (!devId) continue;
    const rawProvider = data[devId];
    if (!rawProvider || typeof rawProvider !== 'object') continue;
    const rawModels = rawProvider.models;
    if (!rawModels || typeof rawModels !== 'object' || Array.isArray(rawModels)) continue;
    const byId = new Map();
    for (const [key, raw] of Object.entries(rawModels)) {
      const model = normalizeModelRecord(raw, key);
      if (model) byId.set(model.id, model);
    }
    const models = [...byId.values()].sort((a, b) => a.id.localeCompare(b.id));
    if (models.length > 0) providers[providerId] = models;
  }
  return providers;
}

function problemError(message) {
  const err = new Error(message);
  err.catalogProblem = message;
  return err;
}

async function fetchModelsDev(fetchImpl, url, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    let response;
    try {
      response = await fetchImpl(url, {
        signal: controller.signal,
        headers: { accept: 'application/json' },
      });
    } catch (err) {
      if (controller.signal.aborted) throw problemError(`models.dev request timed out after ${timeoutMs}ms`);
      throw problemError(`models.dev unreachable: ${sanitizeReason(err)}`);
    }
    if (!response || !response.ok) {
      throw problemError(`models.dev request failed with HTTP ${response ? response.status : 'unknown'}`);
    }
    let data;
    try {
      data = await response.json();
    } catch (err) {
      if (controller.signal.aborted) throw problemError(`models.dev request timed out after ${timeoutMs}ms`);
      throw problemError('models.dev response is not valid JSON');
    }
    if (!data || typeof data !== 'object' || Array.isArray(data)) {
      throw problemError('models.dev response has unexpected shape');
    }
    return data;
  } finally {
    clearTimeout(timer);
  }
}

async function loadModelsDevSnapshot({
  cache,
  env,
  modelsDevUrl,
  refresh,
  ttlMs,
  nowIso,
  nowMs,
  fetchImpl,
  timeoutMs,
}) {
  const row = cache.read('modelsdev');
  const cachedProviders = parseSnapshotPayload(row);
  if (!refresh && cachedProviders && isFresh(row.fetched_at, nowMs, ttlMs)) {
    return {
      ok: true,
      cached: true,
      providers: cachedProviders,
      date: row.fetched_at,
      problem: row.problem ?? null,
    };
  }
  const configuredUrl = typeof modelsDevUrl === 'string'
    ? modelsDevUrl.trim()
    : (env && typeof env.SETTINGS_API_MODELS_DEV_URL === 'string'
      ? env.SETTINGS_API_MODELS_DEV_URL.trim()
      : '');
  const url = configuredUrl || DEFAULT_MODELS_DEV_URL;
  try {
    const data = await fetchModelsDev(fetchImpl, url, timeoutMs);
    const providers = extractModelsDevProviders(data);
    cache.write('modelsdev', {
      source: SOURCE_MODELS_DEV,
      fetchedAt: nowIso,
      payload: JSON.stringify({ providers }),
      problem: null,
    });
    return { ok: true, cached: false, providers, date: nowIso, problem: null };
  } catch (err) {
    const problem = err && err.catalogProblem
      ? err.catalogProblem
      : `models.dev unreachable: ${sanitizeReason(err)}`;
    if (row && cachedProviders) {
      cache.setProblem('modelsdev', problem);
      return {
        ok: false,
        cached: true,
        providers: cachedProviders,
        date: row.fetched_at,
        problem,
      };
    }
    return { ok: false, cached: false, providers: null, date: null, problem };
  }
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

async function executeCliList(def, dev, timeoutMs) {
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

function combineProblems(parts) {
  const text = parts
    .filter((part) => typeof part === 'string' && part.trim() !== '')
    .map((part) => sanitizeReason(part))
    .join('; ');
  return text === '' ? null : text.slice(0, 300);
}

function buildListEntry(def, providerId, { models, source, date, problem }) {
  const entries = models.map((raw) => {
    const effortSupport = effortSupportForModel(def, raw);
    const efforts = effortSupport.state === 'supported'
      ? effortSupport.values.map((value) => canonicalEffortForAgent(def.id, value))
      : [];
    const modes = supportedModesForModel(def.id, providerId, raw.id, models, effortSupport)
      .map((mode) => modeMetadata(def.id, providerId, mode, { source, date, problem }));
    return { id: raw.id, efforts, effortSupport, modes };
  });
  return {
    id: providerId,
    source,
    date: date ?? null,
    problem: problem ?? null,
    models: entries,
  };
}

export function cliProviderKey(agent, provider) {
  return `${agent}\u0000${provider}`;
}

async function resolveProvider({
  def,
  provider,
  cache,
  refresh,
  ttlMs,
  nowIso,
  nowMs,
  installed,
  cliAttempts,
  cliResolvedProviders,
  cliTimeoutMs,
  dev,
  getSnapshot,
}) {
  const key = `list:${def.id}:${provider}`;
  const cachedRow = cache.read(key);
  const cachedModels = parseListPayload(cachedRow);
  if (!refresh && cachedRow && cachedModels && isFresh(cachedRow.fetched_at, nowMs, ttlMs)) {
    return buildListEntry(def, provider, {
      models: cachedModels,
      source: cachedRow.source || SOURCE_NONE,
      date: cachedRow.fetched_at,
      problem: cachedRow.problem ?? null,
    });
  }

  const devId = MODELS_DEV_PROVIDER_MAP[provider];
  let cliProblem = null;
  if (def.cliList && installed[def.id]) {
    if (!cliAttempts[def.id]) {
      cliAttempts[def.id] = executeCliList(def, dev, cliTimeoutMs);
    }
    const attempt = await cliAttempts[def.id];
    cliResolvedProviders.add(cliProviderKey(def.id, provider));
    if (attempt.ok) {
      const cliModels = attempt.providers[provider];
      if (Array.isArray(cliModels) && cliModels.length > 0) {
        // The agent CLI list is authoritative for membership; models.dev
        // metadata enriches efforts/modes when it is available (cached or
        // fresh). Without metadata the effort support stays unknown.
        let metadataById = null;
        if (devId) {
          const metaSnap = await getSnapshot();
          const slice = metaSnap.providers ? metaSnap.providers[provider] : null;
          if (Array.isArray(slice)) {
            metadataById = new Map(slice.map((model) => [model.id, model]));
          }
        }
        const models = metadataById
          ? cliModels.map((model) => {
              const meta = metadataById.get(model.id);
              return meta
                ? { id: model.id, reasoning: meta.reasoning, reasoning_options: meta.reasoning_options }
                : model;
            })
          : cliModels;
        cache.write(key, {
          source: SOURCE_AGENT_CLI,
          fetchedAt: nowIso,
          payload: JSON.stringify({ models: serializeModels(models) }),
          problem: null,
        });
        return buildListEntry(def, provider, {
          models,
          source: SOURCE_AGENT_CLI,
          date: nowIso,
          problem: null,
        });
      }
      cliProblem = `${def.cliList.name} listed no models for ${provider}`;
    } else {
      cliProblem = attempt.problem;
    }
  }

  let devProblem = null;
  let snap = null;
  if (devId) {
    snap = await getSnapshot();
    devProblem = snap.problem;
    const slice = snap.providers ? snap.providers[provider] : null;
    if (snap.ok) {
      if (Array.isArray(slice) && slice.length > 0) {
        const problem = snap.problem ?? null;
        cache.write(key, {
          source: SOURCE_MODELS_DEV,
          fetchedAt: snap.date,
          payload: JSON.stringify({ models: serializeModels(slice) }),
          problem,
        });
        return buildListEntry(def, provider, {
          models: slice,
          source: SOURCE_MODELS_DEV,
          date: snap.date,
          problem,
        });
      }
      devProblem = devProblem || `models.dev has no provider data for ${provider}`;
    }
  } else {
    devProblem = `no models.dev provider for ${provider}`;
  }

  const problem = combineProblems([cliProblem, devProblem]);
  if (cachedRow && cachedModels) {
    cache.setProblem(key, problem);
    return buildListEntry(def, provider, {
      models: cachedModels,
      source: cachedRow.source || SOURCE_NONE,
      date: cachedRow.fetched_at ?? null,
      problem,
    });
  }
  if (
    snap &&
    !snap.ok &&
    snap.cached &&
    snap.providers &&
    Array.isArray(snap.providers[provider]) &&
    snap.providers[provider].length > 0
  ) {
    return buildListEntry(def, provider, {
      models: snap.providers[provider],
      source: SOURCE_MODELS_DEV,
      date: snap.date ?? null,
      problem,
    });
  }
  return buildListEntry(def, provider, {
    models: [],
    source: devId ? SOURCE_MODELS_DEV : SOURCE_NONE,
    date: null,
    problem,
  });
}

// Loads the whole catalog for one request/validation pass. CLI list attempts
// run once per agent per call, models.dev is fetched at most once per call,
// and both are cached in catalog_cache.
export async function loadCatalog({
  db,
  env = process.env,
  modelsDevUrl,
  cacheTtlMs,
  cliTimeoutMs,
  modelsDevTimeoutMs,
  volumeRoot,
  refresh = false,
  now = new Date(),
  fetchFn,
  deferCache = false,
  cacheOps,
  cliAttempts: sharedCliAttempts,
  cliResolvedProviders: sharedCliResolvedProviders,
} = {}) {
  const ttlMs = cacheTtlMs ?? envPositiveInt(env, 'SETTINGS_API_CACHE_TTL_MS', DEFAULT_CACHE_TTL_MS);
  const cliTimeout = cliTimeoutMs
    ?? envPositiveInt(env, 'SETTINGS_API_CLI_TIMEOUT_MS', DEFAULT_CLI_TIMEOUT_MS);
  const devTimeoutMs = modelsDevTimeoutMs
    ?? envPositiveInt(env, 'SETTINGS_API_MODELS_DEV_TIMEOUT_MS', DEFAULT_MODELS_DEV_TIMEOUT_MS);
  const nowDate = now instanceof Date ? now : new Date(now);
  if (Number.isNaN(nowDate.getTime())) throw new Error('invalid catalog time');
  const nowIso = nowDate.toISOString();
  const nowMs = nowDate.getTime();
  const fetchImpl = fetchFn ?? globalThis.fetch;
  const cache = createCatalogCache(db, { defer: Boolean(deferCache), ops: cacheOps });

  const dev = devUserEnvironment(env, volumeRoot);
  const installed = {};
  for (const def of AGENT_DEFS) installed[def.id] = findExecutable(def.binary, dev.env) !== null;

  let snapshotPromise = null;
  const getSnapshot = () => {
    if (!snapshotPromise) {
      snapshotPromise = loadModelsDevSnapshot({
        cache,
        env,
        modelsDevUrl,
        refresh: Boolean(refresh),
        ttlMs,
        nowIso,
        nowMs,
        fetchImpl,
        timeoutMs: devTimeoutMs,
      });
    }
    return snapshotPromise;
  };
  const cliAttempts = sharedCliAttempts && typeof sharedCliAttempts === 'object'
    ? sharedCliAttempts
    : {};
  const cliResolvedProviders = sharedCliResolvedProviders
    && typeof sharedCliResolvedProviders.has === 'function'
    ? sharedCliResolvedProviders
    : new Set();

  const agents = await Promise.all(
    AGENT_DEFS.map(async (def) => {
      const providers = await Promise.all(
        def.providers.map((provider) =>
          resolveProvider({
            def,
            provider,
            cache,
            refresh: Boolean(refresh),
            ttlMs,
            nowIso,
            nowMs,
            installed,
            cliAttempts,
            cliResolvedProviders,
            cliTimeoutMs: cliTimeout,
            dev,
            getSnapshot,
          })
        )
      );
      return {
        id: def.id,
        installed: installed[def.id],
        favoredProvider: def.favoredProvider,
        providers,
      };
    })
  );

  return { stages: STAGES, slotPositions: SLOT_POSITIONS, agents };
}
