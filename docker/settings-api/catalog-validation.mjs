// Tri-state catalog validation for efforts and modes from a loaded catalog
// snapshot. Unknown support saves with a warning; known unsupported refuses.
import {
  FAST_MODE,
  MODE_DELIVERY_MODES_VARIABLE,
  MODE_RULES,
  PROVIDERS,
  agentEffortCap,
  canonicalEffortKey,
  explicitModeRule,
  fastSiblingState,
  getAgentDefinition,
  modeDeliveryKind,
} from './catalog.mjs';

const CANONICAL_EFFORT_ORDER = Object.freeze(['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra']);

function orderEfforts(values) {
  return [...new Set(values)].sort(
    (a, b) => CANONICAL_EFFORT_ORDER.indexOf(a) - CANONICAL_EFFORT_ORDER.indexOf(b)
  );
}

function modelDeclaredEfforts(rawModel) {
  if (!rawModel || typeof rawModel !== 'object') return null;
  if (rawModel.reasoning === false) return { state: 'unsupported', values: [] };
  if (!Array.isArray(rawModel.reasoning_options)) return null;
  const effortEntries = rawModel.reasoning_options.filter(
    (entry) => entry && typeof entry === 'object' && entry.type === 'effort'
  );
  if (effortEntries.length === 0) return null;
  const values = [];
  for (const entry of effortEntries) {
    if (!Array.isArray(entry.values)) continue;
    for (const raw of entry.values) {
      if (typeof raw !== 'string') continue;
      const value = canonicalEffortKey(raw);
      if (!CANONICAL_EFFORT_ORDER.includes(value)) continue;
      values.push(value);
    }
  }
  if (values.length > 0) return { state: 'supported', values: orderEfforts(values) };
  return { state: 'unsupported', values: [] };
}

// The one Effort tri-state derivation shared by catalog model assembly and
// slot validation: known supported (non-empty values), known unsupported, or
// unknown when model metadata is missing/empty.
function deriveEffortSupport(def, declared) {
  const cap = agentEffortCap(def);
  if (!cap) return { state: 'unsupported', values: [] };
  if (!declared) return { state: 'unknown', values: [] };
  if (declared.state === 'unsupported') return { state: 'unsupported', values: [] };
  const allowed = new Set(cap);
  const values = declared.values.filter((value) => allowed.has(value));
  if (values.length === 0) return { state: 'unsupported', values: [] };
  return { state: 'supported', values: orderEfforts(values) };
}

export function effortSupportForModel(def, rawModel) {
  if (!def) return { state: 'unknown', values: [] };
  return deriveEffortSupport(def, modelDeclaredEfforts(rawModel));
}

export function agentEffortState(agentId, effort) {
  const def = getAgentDefinition(agentId);
  if (!def) return 'unknown';
  const trimmed = typeof effort === 'string' ? effort.trim() : '';
  const canonical = canonicalEffortKey(trimmed);
  const declared = trimmed === ''
    ? null
    : {
        state: 'supported',
        values: CANONICAL_EFFORT_ORDER.includes(canonical) ? [canonical] : [],
      };
  return deriveEffortSupport(def, declared).state;
}

export function findCatalogEntry(catalog, agentId, providerId) {
  if (!catalog || !Array.isArray(catalog.agents)) return null;
  const agent = catalog.agents.find((candidate) => candidate.id === agentId);
  if (!agent) return null;
  return agent.providers.find((candidate) => candidate.id === providerId) ?? null;
}

// Validation seam: combines the agent cap with the model metadata from
// the same catalog snapshot, preserving the tri-state result.
export function validateEffort(catalog, { agent, provider, model, effort } = {}) {
  const agentState = agentEffortState(agent, effort);
  if (agentState !== 'supported') return { state: agentState, source: 'agent' };
  if (typeof model !== 'string' || model === '') {
    return { state: 'supported', source: 'agent' };
  }
  const def = getAgentDefinition(agent);
  if (!def || !def.providers.includes(provider)) {
    return { state: 'unknown', source: 'model' };
  }
  const entry = findCatalogEntry(catalog, agent, provider);
  if (!entry) return { state: 'unknown', source: 'model' };
  const modelRecord = entry.models.find((candidate) => candidate.id === model);
  if (!modelRecord) return { state: 'unknown', source: 'model' };
  if (modelRecord.effortSupport.state !== 'supported') {
    return { state: modelRecord.effortSupport.state, source: 'model' };
  }
  const canonical = canonicalEffortKey(effort);
  return modelRecord.effortSupport.values.includes(canonical)
    ? { state: 'supported', source: 'model' }
    : { state: 'unsupported', source: 'model' };
}

export function modeMetadata(agent, provider, mode, { source, date, problem }) {
  const rule = explicitModeRule(agent, provider, mode);
  if (rule) return { id: mode, source: rule.source, date: rule.date, problem: null };
  return { id: mode, source, date: date ?? null, problem: problem ?? null };
}

// Tri-state mode support per agent/provider/model and how the mode is
// delivered. Unknown agent, provider, model or model metadata stays unknown
// so PATCH can save with a warning; known unsupported refuses.
function modeSupportGiven({ agent, provider, model, mode, entryModels, effortSupport }) {
  const def = getAgentDefinition(agent);
  if (!def) return { state: 'unknown', delivery: MODE_DELIVERY_MODES_VARIABLE, source: 'agent' };
  if (!PROVIDERS.includes(provider)) {
    return { state: 'unknown', delivery: MODE_DELIVERY_MODES_VARIABLE, source: 'provider' };
  }
  if (!def.providers.includes(provider)) {
    return { state: 'unsupported', delivery: MODE_DELIVERY_MODES_VARIABLE, source: 'provider' };
  }
  const rule = explicitModeRule(agent, provider, mode);
  if (rule) {
    const delivery = rule.delivery;
    if (typeof model !== 'string' || model === '') {
      return { state: 'unknown', delivery, source: 'model' };
    }
    if (Array.isArray(rule.supportedModels) && rule.supportedModels.includes(model)) {
      return { state: 'supported', delivery, source: 'rule' };
    }
    if (Array.isArray(rule.unsupportedModels) && rule.unsupportedModels.includes(model)) {
      return { state: 'unsupported', delivery, source: 'rule' };
    }
    if (rule.requiresEffort) {
      if (!effortSupport || effortSupport.state === 'unknown') {
        return { state: 'unknown', delivery, source: 'model' };
      }
      if (effortSupport.state === 'unsupported') {
        return { state: 'unsupported', delivery, source: 'model' };
      }
      return effortSupport.values.includes(rule.requiresEffort)
        ? { state: 'supported', delivery, source: 'model' }
        : { state: 'unsupported', delivery, source: 'model' };
    }
    return { state: 'unknown', delivery, source: 'rule' };
  }
  if (
    mode === FAST_MODE.mode
    && modeDeliveryKind(agent, provider, mode) === FAST_MODE.delivery
  ) {
    const delivery = FAST_MODE.delivery;
    if (typeof model !== 'string' || model === '') {
      return { state: 'unknown', delivery, source: 'model' };
    }
    return { state: fastSiblingState(entryModels, model), delivery, source: 'model' };
  }
  if (mode === FAST_MODE.mode) {
    return { state: 'unsupported', delivery: MODE_DELIVERY_MODES_VARIABLE, source: 'agent' };
  }
  return { state: 'unsupported', delivery: MODE_DELIVERY_MODES_VARIABLE, source: 'rule' };
}

export function supportedModesForModel(agent, provider, modelId, rawModels, effortSupport) {
  const def = getAgentDefinition(agent);
  if (!def || !PROVIDERS.includes(provider) || !def.providers.includes(provider)) return [];
  const names = new Set(Object.keys(MODE_RULES[agent]?.[provider] ?? {}));
  names.add(FAST_MODE.mode);
  const modes = [];
  for (const mode of names) {
    const result = modeSupportGiven({
      agent,
      provider,
      model: modelId,
      mode,
      entryModels: rawModels,
      effortSupport,
    });
    if (result.state === 'supported') modes.push(mode);
  }
  return modes.sort();
}

export function validateMode(catalog, { agent, provider, model, mode } = {}) {
  const entry = findCatalogEntry(catalog, agent, provider);
  const record = entry && typeof model === 'string'
    ? entry.models.find((candidate) => candidate.id === model) ?? null
    : null;
  return modeSupportGiven({
    agent,
    provider,
    model,
    mode,
    entryModels: entry ? entry.models : null,
    effortSupport: record ? record.effortSupport : null,
  });
}
