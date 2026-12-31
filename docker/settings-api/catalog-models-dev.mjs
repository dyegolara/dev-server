// models.dev HTTP snapshot: provider id mapping, snapshot extraction, fetch
// and cache-backed load. Node built-ins only.
import { sanitizeReason } from './sanitize.mjs';
import { SOURCE_MODELS_DEV } from './catalog.mjs';
import { normalizeModelRecord, parseSnapshotPayload } from './catalog-normalize.mjs';
import { isFresh } from './catalog-cache.mjs';
import { DEFAULTS } from './runtime.mjs';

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

export async function loadModelsDevSnapshot({
  cache,
  modelsDevUrl,
  refresh,
  ttlMs,
  nowIso,
  nowMs,
  fetchFn,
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
  const configuredUrl = typeof modelsDevUrl === 'string' ? modelsDevUrl.trim() : '';
  const url = configuredUrl || DEFAULTS.modelsDevUrl;
  try {
    const fetchImpl = fetchFn ?? globalThis.fetch;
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
