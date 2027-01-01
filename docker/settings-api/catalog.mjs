// Catalog definitions and mode delivery policy: stages, slot positions,
// providers, agents, documented mode rules. Node built-ins only.
import {
  parseGrokModels,
  parseOpencodeModels,
  parsePiModels,
} from './catalog-parsers.mjs';

export const STAGES = Object.freeze([
  'GRILL',
  'DEV_FLOW',
  'IMPLEMENT_SPEC',
  'CODE_REVIEW_LOOP',
  'CREATE_PR',
  'BABYSIT_PR',
]);

export const SLOT_POSITIONS = Object.freeze(['primary', 'fallback_1', 'fallback_2']);

export const PROVIDERS = Object.freeze([
  'openrouter',
  'opencode-go',
  'openai',
  'xai',
  'anthropic',
  'copilot',
  'nousresearch/portal',
]);

export const SOURCE_AGENT_CLI = 'agent-cli';
export const SOURCE_MODELS_DEV = 'models.dev';
export const SOURCE_NONE = 'none';

export const MODE_DELIVERY_MODEL_ID = 'model-id';
export const MODE_DELIVERY_MODES_VARIABLE = 'modes-variable';

const ALL_EFFORTS = Object.freeze(['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']);

// Pairs, favored providers, CLI list commands and effort caps confirmed
// 2026-12-24 against local CLI help/output and agent docs:
// - opencode 2.6.7: `opencode models --standalone` prints provider/model;
//   https://opencode.ai/docs/providers (opencode-go and openrouter); variants
//   come from model catalog metadata (toggle => none).
// - pi 1.11.0: local docs/providers.md (OpenRouter, OPENROUTER_API_KEY) and
//   docs/subscriptions.md (opencode-go); docs/cli.md `--thinking
//   off|minimal|low|medium|high|xhigh|max`.
// - codex (binary absent here): learn.chatgpt.com config reference
//   model_reasoning_effort low|medium|high|xhigh|max|ultra and openai provider.
// - grok-build (grok 2.0.25): `grok models`; docs.x.ai CLI reference
//   `--reasoning-effort none|minimal|low|medium|high|xhigh|max`; xai provider.
// - claude-code 2.1.358: `claude --help` `--effort low|medium|high|xhigh|max`;
//   code.claude.com/docs/en/cli-reference; ultracode is a mode.
// - copilot 1.0.129: `copilot --help` `--reasoning-effort
//   none|minimal|low|medium|high|xhigh|max`; models.dev github-copilot
//   (env COPILOT_GITHUB_TOKEN) maps onto repo provider copilot.
// - hermes (binary absent here): docs use provider nous / portal; `hermes
//   chat` documents no effort flag, so launch effort support is empty.
// Model ids and effort metadata come from models.dev (see catalog-models-dev.mjs).
export const AGENT_DEFS = Object.freeze([
  Object.freeze({
    id: 'opencode',
    binary: 'opencode',
    favoredProvider: 'opencode-go',
    providers: Object.freeze(['opencode-go', 'openrouter']),
    efforts: ALL_EFFORTS,
    effortAliases: Object.freeze({}),
    cliList: Object.freeze({
      name: 'opencode models --standalone',
      args: Object.freeze(['models', '--standalone']),
      parse: parseOpencodeModels,
    }),
  }),
  Object.freeze({
    id: 'pi',
    binary: 'pi',
    favoredProvider: 'openrouter',
    providers: Object.freeze(['openrouter', 'opencode-go']),
    efforts: ALL_EFFORTS,
    effortAliases: Object.freeze({ none: 'off' }),
    cliList: Object.freeze({
      name: 'pi --list-models',
      args: Object.freeze(['--list-models']),
      parse: parsePiModels,
    }),
  }),
  Object.freeze({
    id: 'codex',
    binary: 'codex',
    favoredProvider: 'openai',
    providers: Object.freeze(['openai']),
    efforts: Object.freeze(['low', 'medium', 'high', 'xhigh', 'max', 'ultra']),
    effortAliases: Object.freeze({}),
    cliList: null,
  }),
  Object.freeze({
    id: 'grok-build',
    binary: 'grok',
    favoredProvider: 'xai',
    providers: Object.freeze(['xai']),
    efforts: ALL_EFFORTS,
    effortAliases: Object.freeze({}),
    cliList: Object.freeze({
      name: 'grok models',
      args: Object.freeze(['models']),
      parse: (text) => ({ xai: parseGrokModels(text) }),
    }),
  }),
  Object.freeze({
    id: 'claude-code',
    binary: 'claude',
    favoredProvider: 'anthropic',
    providers: Object.freeze(['anthropic']),
    efforts: Object.freeze(['low', 'medium', 'high', 'xhigh', 'max']),
    effortAliases: Object.freeze({}),
    cliList: null,
  }),
  Object.freeze({
    id: 'copilot',
    binary: 'copilot',
    favoredProvider: 'copilot',
    providers: Object.freeze(['copilot']),
    efforts: ALL_EFFORTS,
    effortAliases: Object.freeze({}),
    cliList: null,
  }),
  Object.freeze({
    id: 'hermes',
    binary: 'hermes',
    favoredProvider: 'nousresearch/portal',
    providers: Object.freeze(['nousresearch/portal']),
    efforts: Object.freeze([]),
    effortAliases: Object.freeze({}),
    cliList: null,
  }),
]);

const AGENTS_BY_ID = new Map(AGENT_DEFS.map((def) => [def.id, def]));

// The one 'fast' definition. Documented per-agent/provider rules win;
// otherwise a provider model list containing both <model> and <model>-fast
// offers fast on <model>, delivered by rewriting the published model id to
// the sibling. Checked 2026-12-24. Sources:
// - Claude Code fast: code.claude.com/docs/en/fast-mode.md lists Fable 5.2,
//   Opus 5.5 and Opus 5; Opus 5.6 is not generally available (standard speed)
//   and Opus 4.8 was removed.
// - Codex fast: learn.chatgpt.com/docs/agent-configuration/speed.md lists
//   GPT-6.3 Astra and GPT-6.2 Sol in Codex; other model/plan support unknown.
// xAI/grok is excluded until a real grok run confirms its mechanism: installed
// grok 2.0.25 has no fast flag and no real run confirmed its selection.
export const FAST_MODE = Object.freeze({
  mode: 'fast',
  suffix: '-fast',
  delivery: MODE_DELIVERY_MODEL_ID,
  documented: Object.freeze({
    'claude-code': Object.freeze({
      anthropic: Object.freeze({
        delivery: MODE_DELIVERY_MODES_VARIABLE,
        source: 'docs',
        date: '2026-12-24',
        supportedModels: Object.freeze(['claude-fable-5-2', 'claude-opus-5-5', 'claude-opus-5']),
        unsupportedModels: Object.freeze(['claude-opus-5-6', 'claude-opus-4-8']),
      }),
    }),
    codex: Object.freeze({
      openai: Object.freeze({
        delivery: MODE_DELIVERY_MODES_VARIABLE,
        source: 'docs',
        date: '2026-12-24',
        supportedModels: Object.freeze(['gpt-6.3-astra', 'gpt-6.2-sol']),
      }),
    }),
  }),
  excludedAgents: Object.freeze(['grok-build']),
  excludedProviders: Object.freeze(['xai']),
});

// Static documented mode rules. Sources:
// - Claude Code ultracode: code.claude.com/docs/en/settings-reference.md and
//   commands.md (setting key or --effort ultracode, needs xhigh-capable model).
// - Codex ultrafast: developers.openai.com/api/docs/guides/ultrafast-mode
//   lists GPT-6.2 Astra, GPT-6.2 Sol, GPT-6 Astra and GPT-6.1 Sol.
export const MODE_RULES = Object.freeze({
  'claude-code': Object.freeze({
    anthropic: Object.freeze({
      fast: FAST_MODE.documented['claude-code'].anthropic,
      ultracode: Object.freeze({
        delivery: MODE_DELIVERY_MODES_VARIABLE,
        source: 'docs',
        date: '2026-12-24',
        requiresEffort: 'xhigh',
      }),
    }),
  }),
  codex: Object.freeze({
    openai: Object.freeze({
      fast: FAST_MODE.documented.codex.openai,
      ultrafast: Object.freeze({
        delivery: MODE_DELIVERY_MODES_VARIABLE,
        source: 'docs',
        date: '2026-12-24',
        supportedModels: Object.freeze(['gpt-6.2-astra', 'gpt-6.2-sol', 'gpt-6-astra', 'gpt-6.1-sol']),
      }),
    }),
  }),
});

// Chain Stages are the launch Stages from dev-flow on; GRILL is interactive
// and has no Chain terminal. Kebab names derive from the catalog Stage ids.
export const CHAIN_STAGES = Object.freeze(
  STAGES.filter((stage) => stage !== 'GRILL')
);
export const STAGE_KEBAB = Object.freeze(
  Object.fromEntries(
    CHAIN_STAGES.map((stage) => [stage, stage.toLowerCase().replaceAll('_', '-')])
  )
);
export const KEBAB_STAGE = Object.freeze(
  Object.fromEntries(
    Object.entries(STAGE_KEBAB).map(([stage, kebab]) => [kebab, stage])
  )
);

export function stageKebab(stage) {
  return Object.hasOwn(STAGE_KEBAB, stage) ? STAGE_KEBAB[stage] : null;
}

export function stageFromKebab(kebab) {
  return Object.hasOwn(KEBAB_STAGE, kebab) ? KEBAB_STAGE[kebab] : null;
}

// Trimmed non-empty string, or null.
export function nonEmptyString(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed === '' ? null : trimmed;
}

export function explicitModeRule(agent, provider, mode) {
  return MODE_RULES[agent]?.[provider]?.[mode] ?? null;
}

export function getAgentDefinition(agentId) {
  return AGENTS_BY_ID.get(agentId) ?? null;
}

// The Agent Effort cap: an Agent with no declared Effort cap supports no
// Effort.
export function agentEffortCap(agentDef) {
  return agentDef && Array.isArray(agentDef.efforts) && agentDef.efforts.length > 0
    ? agentDef.efforts
    : null;
}

// Canonical catalog Effort key: trimmed, lowercased, with the documented
// synonym off mapped to none.
export function canonicalEffortKey(value) {
  if (typeof value !== 'string') return '';
  const normalized = value.trim().toLowerCase();
  return normalized === 'off' ? 'none' : normalized;
}

// Stored and published Effort for one agent: the canonical catalog key with
// the agent's declared delivery alias applied (pi: none -> off).
export function canonicalEffortForAgent(agentId, value) {
  const key = canonicalEffortKey(value);
  const def = typeof agentId === 'string' ? getAgentDefinition(agentId) : null;
  const aliases = def && def.effortAliases ? def.effortAliases : null;
  if (!aliases) return key;
  for (const [canonical, alias] of Object.entries(aliases)) {
    if (key === canonical || key === alias) return alias;
  }
  return key;
}

export function agentSupportsProvider(agentId, providerId) {
  const def = getAgentDefinition(agentId);
  return Boolean(def && def.providers.includes(providerId));
}

export function modesConflict(modes) {
  return Array.isArray(modes) && modes.includes('fast') && modes.includes('ultrafast');
}

function modelIdFastSupported(agent, provider) {
  if (
    FAST_MODE.excludedAgents.includes(agent)
    || FAST_MODE.excludedProviders.includes(provider)
  ) {
    return false;
  }
  const def = getAgentDefinition(agent);
  return Boolean(def && PROVIDERS.includes(provider) && def.providers.includes(provider));
}

// Delivery kind for a mode by agent/provider/mode. Explicit documented rules
// publish in the slot's modes variable; generic fast uses the sibling model
// id when the catalog list contains that pair.
export function modeDeliveryKind(agent, provider, mode) {
  const rule = explicitModeRule(agent, provider, mode);
  if (rule) return rule.delivery;
  if (mode === FAST_MODE.mode && modelIdFastSupported(agent, provider)) {
    return FAST_MODE.delivery;
  }
  return MODE_DELIVERY_MODES_VARIABLE;
}

function appendFastSuffix(model) {
  return `${model}${FAST_MODE.suffix}`;
}

// The published model id for model-id delivered fast; already-suffixed ids
// stay as they are.
export function fastSiblingModel(model) {
  return model.endsWith(FAST_MODE.suffix) ? model : appendFastSuffix(model);
}

// The model id without its fast sibling suffix; null when it has none.
export function stripFastSuffix(model) {
  return model.endsWith(FAST_MODE.suffix)
    ? model.slice(0, -FAST_MODE.suffix.length)
    : null;
}

// List-contains-both check for model-id fast: unknown until the list names
// the base model, supported when it also names the sibling, else unsupported.
export function fastSiblingState(modelRecords, model) {
  if (!Array.isArray(modelRecords) || modelRecords.length === 0) return 'unknown';
  if (!modelRecords.some((candidate) => candidate && candidate.id === model)) return 'unknown';
  const sibling = appendFastSuffix(model);
  return modelRecords.some((candidate) => candidate && candidate.id === sibling)
    ? 'supported'
    : 'unsupported';
}

// Applies model-id delivered modes once and drops them from the modes
// variable. Without a model id the mode stays in the modes variable because
// there is no model id to rewrite.
export function deliverSlotModes({ agent, provider, model, modes } = {}) {
  const baseModel = typeof model === 'string' ? model : '';
  const inputModes = Array.isArray(modes)
    ? modes.filter((mode) => typeof mode === 'string' && mode !== '')
    : [];
  let deliveredModel = baseModel;
  const remainingModes = [];
  for (const mode of inputModes) {
    if (
      mode === FAST_MODE.mode
      && baseModel !== ''
      && modeDeliveryKind(agent, provider, mode) === FAST_MODE.delivery
    ) {
      deliveredModel = fastSiblingModel(deliveredModel);
      continue;
    }
    remainingModes.push(mode);
  }
  return { model: deliveredModel, modes: remainingModes };
}
