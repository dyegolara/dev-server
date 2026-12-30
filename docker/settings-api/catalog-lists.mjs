// Catalog list assembly and loadCatalog: runtime options, dev-user env,
// shared snapshot promise and per-agent provider resolution. A PATCH request
// shares one catalog session across its two validation passes.
// Node built-ins only.
import {
  AGENT_DEFS,
  SLOT_POSITIONS,
  STAGES,
} from './catalog.mjs';
import { DEFAULTS, resolveRuntimeOptions } from './runtime.mjs';
import { devUserEnvironment, findExecutable } from './catalog-agent-cli.mjs';
import { loadModelsDevSnapshot } from './catalog-models-dev.mjs';
import { createCatalogCache } from './catalog-cache.mjs';
import { resolveProvider } from './catalog-provider.mjs';

export { MODELS_DEV_PROVIDER_MAP, extractModelsDevProviders } from './catalog-models-dev.mjs';
export { applyCatalogCacheOps } from './catalog-cache.mjs';
export { cliProviderKey } from './catalog-provider.mjs';

export const DEFAULT_MODELS_DEV_URL = DEFAULTS.modelsDevUrl;
export const DEFAULT_CACHE_TTL_MS = DEFAULTS.cacheTtlMs;
export const DEFAULT_CLI_TIMEOUT_MS = DEFAULTS.cliTimeoutMs;
export const DEFAULT_MODELS_DEV_TIMEOUT_MS = DEFAULTS.modelsDevTimeoutMs;

// Loads the whole catalog for one request/validation pass. CLI list attempts
// run once per agent per call, models.dev is fetched at most once per call,
// and both are cached in catalog_cache.
async function loadCatalogFrom({
  cache,
  cliAttempts,
  cliResolvedProviders,
  env = process.env,
  options,
  refresh = false,
  now = new Date(),
  fetchFn,
} = {}) {
  // Env knobs are resolved once by runtime.mjs with validation.mjs's envPositiveInt.
  const opts = options ?? resolveRuntimeOptions(env);
  const ttlMs = opts.cacheTtlMs;
  const cliTimeout = opts.cliTimeoutMs;
  const devTimeoutMs = opts.modelsDevTimeoutMs;
  const nowDate = now instanceof Date ? now : new Date(now);
  if (Number.isNaN(nowDate.getTime())) throw new Error('invalid catalog time');
  const nowIso = nowDate.toISOString();
  const nowMs = nowDate.getTime();

  const dev = devUserEnvironment(env, opts);
  const installed = {};
  for (const def of AGENT_DEFS) installed[def.id] = findExecutable(def.binary, dev.env) !== null;

  let snapshotPromise = null;
  const getSnapshot = () => {
    if (!snapshotPromise) {
      snapshotPromise = loadModelsDevSnapshot({
        cache,
        modelsDevUrl: opts.modelsDevUrl,
        refresh: Boolean(refresh),
        ttlMs,
        nowIso,
        nowMs,
        fetchFn,
        timeoutMs: devTimeoutMs,
      });
    }
    return snapshotPromise;
  };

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

export async function loadCatalog({
  db,
  env = process.env,
  options,
  refresh = false,
  now = new Date(),
  fetchFn,
} = {}) {
  return loadCatalogFrom({
    cache: createCatalogCache(db),
    cliAttempts: {},
    cliResolvedProviders: new Set(),
    env,
    options,
    refresh,
    now,
    fetchFn,
  });
}

// One explicit session shared across PATCH's two validation passes: the
// deferred cache and its pending operations commit only with the request,
// while one CLI attempt per agent and the resolved-provider set carry across
// both passes.
export function createCatalogSession(db) {
  const cacheOps = [];
  const cache = createCatalogCache(db, { defer: true, ops: cacheOps });
  const cliAttempts = {};
  const cliResolvedProviders = new Set();
  return {
    cache,
    cacheOps,
    cliAttempts,
    cliResolvedProviders,
    loadCatalog({
      env = process.env,
      options,
      refresh = false,
      now = new Date(),
      fetchFn,
    } = {}) {
      return loadCatalogFrom({
        cache,
        cliAttempts,
        cliResolvedProviders,
        env,
        options,
        refresh,
        now,
        fetchFn,
      });
    },
  };
}
