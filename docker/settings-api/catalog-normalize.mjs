// Catalog payload normalization: model records, reasoning options and cached
// list/snapshot payloads. Node built-ins only.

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

export function normalizeModelRecord(item, fallbackId) {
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

export function serializeModels(models) {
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

export function parseListPayload(row) {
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

export function parseSnapshotPayload(row) {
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
