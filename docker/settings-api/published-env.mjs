// Published-variable mapping: stage/position chain variables, legacy global
// provider aliases and provider key variables, all read from the database.
// Empty values publish nothing; provider key values stay out of logs and API
// responses.
import {
  FAST_MODE,
  SLOT_POSITIONS,
  STAGES,
  canonicalEffortForAgent,
  deliverSlotModes,
  modeDeliveryKind,
  nonEmptyString,
  stripFastSuffix,
} from './catalog.mjs';
import { rowToSlot, slotKey } from './slot-store.mjs';
import {
  GLOBAL_PROVIDER_VAR,
  PROVIDER_KEY_VARS,
  slotEnvName,
} from './settings.mjs';

const STAGE_SET = new Set(STAGES);
const POSITION_SET = new Set(SLOT_POSITIONS);

// One mapping from a stored slot to the session-env variables it publishes.
// Validation and publication both read this so a name or format change is one
// edit.
export function slotPublishedEntries(slot, { stage, position }) {
  const item = slot && typeof slot === 'object' ? slot : {};
  const agent = typeof item.agent === 'string' ? item.agent : '';
  const provider = typeof item.provider === 'string' ? item.provider : '';
  const model = typeof item.model === 'string' ? item.model : '';
  const storedEffort = typeof item.effort === 'string' ? item.effort : '';
  const effort = storedEffort === '' ? '' : canonicalEffortForAgent(agent, storedEffort);
  const modes = Array.isArray(item.modes) ? item.modes : [];
  const delivered = deliverSlotModes({ agent, provider, model, modes });
  const entries = [];
  if (agent !== '') {
    entries.push({ field: 'agent', name: slotEnvName('AGENT', stage, position), value: agent });
  }
  if (provider !== '') {
    entries.push({ field: 'provider', name: slotEnvName('PROVIDER', stage, position), value: provider });
  }
  if (model !== '' && provider !== '') {
    entries.push({
      field: 'model',
      name: slotEnvName('MODEL', stage, position),
      value: `${provider}/${delivered.model}`,
    });
  }
  if (effort !== '') {
    entries.push({ field: 'effort', name: slotEnvName('EFFORT', stage, position), value: effort });
  }
  if (delivered.modes.length > 0) {
    entries.push({
      field: 'modes',
      name: slotEnvName('MODES', stage, position),
      value: delivered.modes.join(','),
    });
  }
  return entries;
}

// Inverse of slotPublishedEntries for one slot: rebuilds the stored slot
// shape from the allowlisted published variables. The published environment
// is lossy: a stored <base>-fast model with no fast mode publishes the same
// values as <base> with mode fast, so this deterministically folds <base>-fast
// back to base + fast for model-id delivery agents to match GET /v1/settings
// for the normal base+fast case.
// shortcut: direct -fast model ids with modes [] come back as base + fast,
// upgrade if the published env ever carries the stored model distinctly.
export function slotFromPublishedEnv(values, { stage, position } = {}) {
  const read = (field) => (
    values && typeof values.get === 'function'
      ? values.get(slotEnvName(field, stage, position))
      : undefined
  );
  const agent = nonEmptyString(read('AGENT'));
  const provider = nonEmptyString(read('PROVIDER'));
  if (agent === null || provider === null) return null;

  const rawModel = nonEmptyString(read('MODEL'));
  let model = null;
  if (rawModel !== null) {
    model = rawModel.startsWith(`${provider}/`)
      ? rawModel.slice(provider.length + 1)
      : rawModel;
    if (model === '') model = null;
  }

  const rawEffort = nonEmptyString(read('EFFORT'));
  let effort = null;
  if (rawEffort !== null) {
    const canonical = canonicalEffortForAgent(agent, rawEffort);
    effort = canonical === '' ? null : canonical;
  }

  const rawModes = nonEmptyString(read('MODES'));
  let modes = rawModes === null
    ? []
    : rawModes.split(',').map((mode) => mode.trim()).filter((mode) => mode !== '');

  const fastBase = model === null ? null : stripFastSuffix(model);
  if (
    fastBase !== null
    && modeDeliveryKind(agent, provider, FAST_MODE.mode) === FAST_MODE.delivery
  ) {
    model = fastBase;
    if (!modes.includes(FAST_MODE.mode)) modes = [FAST_MODE.mode, ...modes];
  }

  return { agent, provider, model, effort, modes };
}

export function publishedVariables(db) {
  const out = {};
  const slotProviders = new Map();
  const rows = db
    .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots')
    .all();
  for (const row of rows) {
    if (!STAGE_SET.has(row.stage) || !POSITION_SET.has(row.position)) continue;
    const item = rowToSlot(row);
    const entries = slotPublishedEntries(item, { stage: row.stage, position: row.position });
    for (const entry of entries) out[entry.name] = entry.value;
    const provider = typeof item.provider === 'string' ? item.provider : '';
    if (provider !== '') slotProviders.set(slotKey(row.stage, row.position), provider);
  }

  // Legacy global provider aliases: DEV_FLOW's provider for that position,
  // else the first filled stage's in stage order.
  for (const position of SLOT_POSITIONS) {
    let provider = slotProviders.get(slotKey('DEV_FLOW', position)) ?? null;
    if (!provider) {
      for (const stage of STAGES) {
        const candidate = slotProviders.get(slotKey(stage, position));
        if (candidate) {
          provider = candidate;
          break;
        }
      }
    }
    if (provider) out[GLOBAL_PROVIDER_VAR[position]] = provider;
  }

  const keyRows = db
    .prepare('SELECT provider, key_value FROM provider_keys ORDER BY provider')
    .all();
  for (const row of keyRows) {
    const variable = PROVIDER_KEY_VARS[row.provider];
    if (!variable) continue;
    if (typeof row.key_value !== 'string' || row.key_value === '') continue;
    out[variable] = row.key_value;
  }
  return out;
}
