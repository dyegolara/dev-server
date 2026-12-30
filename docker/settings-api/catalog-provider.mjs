// Provider list resolution: cache lookup, agent CLI authority, models.dev
// fallback and combined problems. Node built-ins only.
import { sanitizeReason } from './sanitize.mjs';
import {
  SOURCE_AGENT_CLI,
  SOURCE_MODELS_DEV,
  SOURCE_NONE,
  canonicalEffortForAgent,
} from './catalog.mjs';
import { executeCliList } from './catalog-agent-cli.mjs';
import { MODELS_DEV_PROVIDER_MAP } from './catalog-models-dev.mjs';
import { isFresh } from './catalog-cache.mjs';
import { parseListPayload, serializeModels } from './catalog-normalize.mjs';
import {
  effortSupportForModel,
  modeMetadata,
  supportedModesForModel,
} from './catalog-validation.mjs';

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

export async function resolveProvider({ def, provider, context }) {
  const {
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
  } = context;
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
