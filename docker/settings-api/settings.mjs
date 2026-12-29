// Settings shape, managed env names and provider key variables. Deploy-env
// import lives in deploy-import.mjs; published-variable mapping in
// published-env.mjs.
import {
  PROVIDERS,
  SLOT_POSITIONS,
  STAGES,
  canonicalEffortForAgent,
} from './catalog.mjs';
import { readRevision } from './meta.mjs';
import { rowToSlot } from './slot-store.mjs';

export { STAGES, SLOT_POSITIONS, PROVIDERS };

export const SLOT_POSITION_PREFIX = Object.freeze({
  primary: '',
  fallback_1: 'FALLBACK_1_',
  fallback_2: 'FALLBACK_2_',
});

// Legacy global provider position variables (skillbook's existing names).
export const GLOBAL_PROVIDER_VAR = Object.freeze({
  primary: 'DEV_ENV_PROVIDER',
  fallback_1: 'DEV_ENV_PROVIDER_FALLBACK_1',
  fallback_2: 'DEV_ENV_PROVIDER_FALLBACK_2',
});

// Documented provider key variable per provider; nousresearch/portal has none.
export const PROVIDER_KEY_VARS = Object.freeze({
  openrouter: 'OPENROUTER_API_KEY',
  'opencode-go': 'OPENCODE_API_KEY',
  openai: 'OPENAI_API_KEY',
  xai: 'XAI_API_KEY',
  anthropic: 'ANTHROPIC_API_KEY',
  copilot: 'COPILOT_GITHUB_TOKEN',
});

export const PROVIDER_KEY_ALIASES = Object.freeze({
  'opencode-go': Object.freeze(['OPENCODE_GO_API_KEY']),
});

export function providerKeyNames(provider) {
  const documented = PROVIDER_KEY_VARS[provider];
  if (!documented) return [];
  return [documented, ...(PROVIDER_KEY_ALIASES[provider] ?? [])];
}

export const SLOT_ENV_FIELDS = Object.freeze(['AGENT', 'PROVIDER', 'MODEL', 'EFFORT', 'MODES']);

// Session-env variable name for one slot field: the one name builder used by
// managed names, validation, deploy import and publication.
export function slotEnvName(field, stage, position) {
  const prefix = SLOT_POSITION_PREFIX[position] ?? '';
  return `DEV_ENV_${String(field).toUpperCase()}_${prefix}${stage}`;
}

const MANAGED_ENV_NAMES = new Set(Object.values(GLOBAL_PROVIDER_VAR));
for (const stage of STAGES) {
  for (const position of SLOT_POSITIONS) {
    for (const field of SLOT_ENV_FIELDS) {
      MANAGED_ENV_NAMES.add(slotEnvName(field, stage, position));
    }
  }
}
for (const provider of Object.keys(PROVIDER_KEY_VARS)) {
  for (const name of providerKeyNames(provider)) MANAGED_ENV_NAMES.add(name);
}

// Every name the API owns: remaining deploy values for these are ignored.
// COPILOT_GITHUB_TOKEN is the copilot provider key; other COPILOT_* settings
// (COPILOT_PROVIDER_*, COPILOT_MODEL) stay unmanaged deploy values.
export function managedEnvNames() {
  return MANAGED_ENV_NAMES;
}

const stageOrder = new Map(STAGES.map((stage, index) => [stage, index]));
const positionOrder = new Map(SLOT_POSITIONS.map((position, index) => [position, index]));

export function getSettings(db) {
  const stages = {};
  for (const stage of STAGES) {
    stages[stage] = {};
    for (const position of SLOT_POSITIONS) stages[stage][position] = null;
  }
  const slotRows = db
    .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots')
    .all();
  for (const row of slotRows) {
    if (!Object.hasOwn(stages, row.stage) || !Object.hasOwn(stages[row.stage], row.position)) continue;
    const slot = rowToSlot(row);
    if (typeof slot.effort === 'string') {
      slot.effort = canonicalEffortForAgent(slot.agent, slot.effort) || null;
    }
    stages[row.stage][row.position] = slot;
  }

  const presentProviders = new Set(
    db.prepare('SELECT provider FROM provider_keys').all().map((row) => row.provider)
  );
  const keys = {};
  for (const provider of PROVIDERS) keys[provider] = presentProviders.has(provider);

  const warnings = db
    .prepare('SELECT stage, position, field, value, message FROM warnings')
    .all()
    .map((row) => ({
      stage: row.stage,
      position: row.position,
      field: row.field,
      value: row.value ?? null,
      message: row.message,
    }));
  warnings.sort((a, b) => {
    const sa = stageOrder.get(a.stage) ?? STAGES.length;
    const sb = stageOrder.get(b.stage) ?? STAGES.length;
    if (sa !== sb) return sa - sb;
    const pa = positionOrder.get(a.position) ?? SLOT_POSITIONS.length;
    const pb = positionOrder.get(b.position) ?? SLOT_POSITIONS.length;
    if (pa !== pb) return pa - pb;
    return String(a.field).localeCompare(String(b.field));
  });

  return { revision: readRevision(db), stages, keys, warnings };
}
