// Stage process and Agent argv resolution for GET /v1/chains: finds the
// running launch script and Agent under the terminal process tree, reads only
// allowlisted Stage env and settles slot from Agent pins or step-down lines.
import fs from 'node:fs';
import path from 'node:path';
import {
  AGENT_DEFS,
  PROVIDERS,
  SLOT_POSITIONS,
  canonicalEffortForAgent,
  deliverSlotModes,
  getAgentDefinition,
  nonEmptyString,
} from './catalog.mjs';
import { buildPresetFromEnv, readStageEnvs } from './chains-env.mjs';
import { readTerminalText } from './chains-hc.mjs';
import { hasStageStartLine, normalizeStage, stripTerminalAnsi } from './chains-state.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';

export const LAUNCH_SCRIPT_RE = /skillbook-chain-[^/]*\/launch\.sh$/;

const BINARY_TO_AGENT = new Map(AGENT_DEFS.map((def) => [def.binary, def]));
const PROVIDERS_BY_LENGTH = [...PROVIDERS].sort((a, b) => b.length - a.length);

function flagValue(argv, flag) {
  for (let i = 1; i + 1 < argv.length; i += 1) {
    if (argv[i] === flag && typeof argv[i + 1] === 'string') return argv[i + 1];
  }
  return null;
}

function splitProviderModel(raw) {
  for (const provider of PROVIDERS_BY_LENGTH) {
    if (raw.startsWith(`${provider}/`)) {
      return { provider, model: raw.slice(provider.length + 1) };
    }
  }
  const slash = raw.indexOf('/');
  if (slash === -1) return { provider: null, model: raw };
  return { provider: raw.slice(0, slash), model: raw.slice(slash + 1) };
}

function stripBareProvider(raw, provider) {
  const value = nonEmptyString(raw);
  if (value === null) return null;
  if (provider !== null && value.startsWith(`${provider}/`)) {
    const rest = value.slice(provider.length + 1);
    return rest === '' ? null : rest;
  }
  return value;
}

function codexEffort(argv) {
  const prefix = 'model_reasoning_effort=';
  for (let i = 1; i + 1 < argv.length; i += 1) {
    if (argv[i] !== '-c' || typeof argv[i + 1] !== 'string') continue;
    if (!argv[i + 1].startsWith(prefix)) continue;
    const value = nonEmptyString(argv[i + 1].slice(prefix.length));
    if (value !== null) return value;
  }
  return null;
}

const FLAG_EFFORT_AGENTS = new Map([
  ['codex', (args) => codexEffort(args)],
  ['claude-code', (args) => nonEmptyString(flagValue(args, '--effort'))],
  ['grok-build', (args) => nonEmptyString(flagValue(args, '--effort'))],
  ['copilot', (args) => nonEmptyString(flagValue(args, '--reasoning-effort'))],
]);

// Parses one Agent launch argv into its agent id and pushed model pins.
// Unrecognized arguments (pointers, flags) are ignored and never returned.
export function parseAgentArgv(agentId, argv) {
  const args = Array.isArray(argv) ? argv : [];
  const modelRaw = nonEmptyString(flagValue(args, '--model'));

  if (agentId === 'opencode') {
    if (modelRaw === null) {
      return { agent: 'opencode', provider: null, model: null, effort: null };
    }
    let modelPart = modelRaw;
    let effort = null;
    const hash = modelRaw.indexOf('#');
    if (hash !== -1) {
      modelPart = modelRaw.slice(0, hash);
      effort = nonEmptyString(modelRaw.slice(hash + 1));
    }
    const split = splitProviderModel(modelPart);
    return {
      agent: 'opencode',
      provider: split.provider,
      model: nonEmptyString(split.model),
      effort,
    };
  }

  if (agentId === 'pi') {
    const providerRaw = nonEmptyString(flagValue(args, '--provider'));
    let provider = providerRaw;
    let model = null;
    if (modelRaw !== null) {
      if (provider !== null && modelRaw.startsWith(`${provider}/`)) {
        model = nonEmptyString(modelRaw.slice(provider.length + 1));
      } else {
        const split = splitProviderModel(modelRaw);
        model = nonEmptyString(split.model);
        if (provider === null) provider = split.provider;
      }
    }
    return {
      agent: 'pi',
      provider,
      model,
      effort: nonEmptyString(flagValue(args, '--thinking')),
    };
  }

  const flagEffort = FLAG_EFFORT_AGENTS.get(agentId);
  if (flagEffort) {
    const def = getAgentDefinition(agentId);
    const barePrefix = def && def.favoredProvider ? def.favoredProvider : null;
    return {
      agent: agentId,
      provider: null,
      model: stripBareProvider(modelRaw, barePrefix),
      effort: flagEffort(args),
    };
  }

  if (agentId === 'hermes') {
    const rawProvider = nonEmptyString(flagValue(args, '--provider'));
    const provider = rawProvider === 'nous' ? 'nousresearch/portal' : rawProvider;
    return {
      agent: 'hermes',
      provider,
      model: stripBareProvider(modelRaw, provider),
      effort: null,
    };
  }

  return null;
}

function deliveredModelForSlot(slot) {
  if (slot.model === null) return '';
  const delivered = deliverSlotModes({
    agent: slot.agent,
    provider: slot.provider,
    model: slot.model,
    modes: Array.isArray(slot.modes) ? slot.modes : [],
  });
  return delivered.model;
}

function modelMatches(pinModel, slot, deliveredModel) {
  if (pinModel === deliveredModel) return true;
  if (typeof slot.provider === 'string' && slot.provider !== '') {
    const prefix = `${slot.provider}/`;
    if (pinModel.startsWith(prefix)) {
      return pinModel.slice(prefix.length) === deliveredModel;
    }
  }
  return false;
}

function slotMatchesPins(slot, pins) {
  if (!pins || slot.agent !== pins.agent) return false;
  if (pins.provider !== null && slot.provider !== pins.provider) return false;
  if (pins.model === null) {
    if (slot.model !== null) return false;
  } else {
    if (slot.model === null) return false;
    const deliveredModel = deliveredModelForSlot(slot);
    if (!modelMatches(pins.model, slot, deliveredModel)) return false;
  }
  const def = getAgentDefinition(pins.agent);
  const supportsEffort = Boolean(def && Array.isArray(def.efforts) && def.efforts.length > 0);
  if (pins.effort !== null) {
    if (slot.effort === null) return false;
    if (
      canonicalEffortForAgent(slot.agent, slot.effort)
      !== canonicalEffortForAgent(slot.agent, pins.effort)
    ) {
      return false;
    }
  } else if (supportsEffort && slot.effort !== null) {
    return false;
  }
  return true;
}

function publicSlot(slot) {
  return {
    position: slot.position,
    agent: slot.agent,
    provider: slot.provider,
    model: slot.model,
    effort: slot.effort,
    modes: Array.isArray(slot.modes) ? [...slot.modes] : [],
  };
}

function collectSubtree(tree, roots) {
  const seen = new Set();
  const stack = [];
  for (const root of Array.isArray(roots) ? roots : []) {
    if (Number.isInteger(root) && root > 0 && !seen.has(root)) {
      seen.add(root);
      stack.push(root);
    }
  }
  while (stack.length > 0) {
    const pid = stack.pop();
    const children = tree.get(pid);
    if (!Array.isArray(children)) continue;
    for (const child of children) {
      if (!Number.isInteger(child) || child <= 0 || seen.has(child)) continue;
      seen.add(child);
      stack.push(child);
    }
  }
  return [...seen].sort((a, b) => a - b);
}

function readArgv(procRoot, pid) {
  try {
    const raw = fs.readFileSync(path.join(String(procRoot), String(pid), 'cmdline'), 'utf8');
    const parts = raw.split('\0');
    if (parts.length > 0 && parts[parts.length - 1] === '') parts.pop();
    return parts;
  } catch {
    return null;
  }
}

function findLaunchProcess(procRoot, roots, tree) {
  for (const pid of collectSubtree(tree, roots)) {
    const argv = readArgv(procRoot, pid);
    if (!argv) continue;
    if (argv.some((arg) => typeof arg === 'string' && LAUNCH_SCRIPT_RE.test(arg))) return pid;
  }
  return null;
}

function findAgentCandidates(procRoot, launchPid, tree) {
  const candidates = [];
  for (const pid of collectSubtree(tree, [launchPid])) {
    if (pid === launchPid) continue;
    const argv = readArgv(procRoot, pid);
    if (!argv || argv.length === 0) continue;
    const binary = path.basename(typeof argv[0] === 'string' ? argv[0] : '');
    const def = BINARY_TO_AGENT.get(binary);
    if (!def) continue;
    candidates.push({ pid, agentId: def.id, argv });
  }
  return candidates;
}

function matchAgentSlots(candidates, filledSlots) {
  const matched = new Map();
  for (const candidate of candidates) {
    const pins = parseAgentArgv(candidate.agentId, candidate.argv);
    if (!pins) continue;
    for (const slot of filledSlots) {
      if (slotMatchesPins(slot, pins)) matched.set(slot.position, slot);
    }
  }
  return [...matched.values()];
}

function filledSlotsForStage(preset, stage) {
  const stagePreset = preset && typeof preset === 'object' ? preset[stage] : null;
  if (!stagePreset || typeof stagePreset !== 'object') return [];
  const filled = [];
  for (const position of SLOT_POSITIONS) {
    const slot = stagePreset[position];
    if (!slot || typeof slot !== 'object') continue;
    filled.push({
      position,
      agent: slot.agent,
      provider: slot.provider,
      model: slot.model,
      effort: slot.effort,
      modes: Array.isArray(slot.modes) ? [...slot.modes] : [],
    });
  }
  return filled;
}

const SENTINEL_RE = /^CHAIN-STAGE-START: chain #(\d+) (\S+)$/;
const STEP_DOWN_RE = /^FAILED: provider '([^']+)':\s*\S/;

function normalizeSpec(value) {
  if (typeof value === 'number' && Number.isInteger(value)) return value;
  const text = String(value ?? '');
  if (!/^\d+$/.test(text)) return null;
  const parsed = Number.parseInt(text, 10);
  return Number.isInteger(parsed) ? parsed : null;
}

// Parses the latest Stage sentinel and the step-down lines after it. Each
// step-down line must name the provider of the slot it stepped down from, in
// slot order. `sentinel` and `hasStepDown` let callers tell "no step-down
// line" from "malformed step-down lines".
export function parseStepDownEvidence(text, { spec, stage, filledSlots } = {}) {
  const evidence = { sentinel: false, hasStepDown: false, slot: null };
  if (typeof text !== 'string') return evidence;
  const wantSpec = normalizeSpec(spec);
  const wantStage = normalizeStage(stage);
  if (wantSpec === null || wantStage === null) return evidence;
  const lines = stripTerminalAnsi(text).split(/\r?\n/).map((line) => line.trim());
  let sentinelIndex = -1;
  for (let i = 0; i < lines.length; i += 1) {
    const match = SENTINEL_RE.exec(lines[i]);
    if (!match) continue;
    if (
      Number.parseInt(match[1], 10) === wantSpec
      && normalizeStage(match[2]) === wantStage
    ) {
      sentinelIndex = i;
    }
  }
  if (sentinelIndex === -1) return evidence;
  evidence.sentinel = true;
  let steps = 0;
  let valid = Array.isArray(filledSlots) && filledSlots.length >= 2;
  for (let i = sentinelIndex + 1; i < lines.length; i += 1) {
    const match = STEP_DOWN_RE.exec(lines[i]);
    if (!match) continue;
    evidence.hasStepDown = true;
    if (!valid) continue;
    const expected = filledSlots[steps];
    if (!expected || match[1] !== expected.provider) {
      valid = false;
      continue;
    }
    steps += 1;
    if (steps >= filledSlots.length) valid = false;
  }
  if (valid && steps > 0) evidence.slot = publicSlot(filledSlots[steps]);
  return evidence;
}

export function parseStepDownSlot(text, opts = {}) {
  if (
    typeof text !== 'string'
    || !opts
    || !Array.isArray(opts.filledSlots)
    || opts.filledSlots.length < 2
  ) {
    return null;
  }
  return parseStepDownEvidence(text, opts).slot;
}

// Plans one Stage's slot/preset resolution without reading environ yet, so
// collectChains can batch all Stage env reads into one helper process.
export async function planSlotPreset({
  terminal,
  procRoot,
  tree,
  roots,
  launchPid: knownLaunchPid,
  readText,
  spec,
  stage,
} = {}) {
  if (!terminal || terminal.state === 'finished') return { kind: 'none', envPids: [] };
  const childTree = tree instanceof Map ? tree : new Map();
  const rootPids = Array.isArray(roots)
    ? roots
    : [terminal.pid, terminal.foregroundPid].filter((pid) => Number.isInteger(pid));
  const launchPid = knownLaunchPid === undefined
    ? findLaunchProcess(procRoot, rootPids, childTree)
    : knownLaunchPid;
  if (launchPid !== null) {
    const candidates = findAgentCandidates(procRoot, launchPid, childTree);
    const envPids = [];
    if (candidates.length > 0) envPids.push(candidates[0].pid);
    if (!envPids.includes(launchPid)) envPids.push(launchPid);
    return { kind: 'launch', launchPid, candidates, envPids };
  }
  // No launch process: an ended Stage on a live terminal still reports the
  // terminal shell's env only when this Stage's start line is in its output.
  if (typeof readText !== 'function') return { kind: 'none', envPids: [] };
  const text = await readText();
  if (typeof text !== 'string' || !hasStageStartLine(text, { spec, stage })) {
    return { kind: 'none', envPids: [] };
  }
  const shellPid = Number.isInteger(terminal.pid) && terminal.pid > 0
    ? terminal.pid
    : (Number.isInteger(terminal.foregroundPid) && terminal.foregroundPid > 0
      ? terminal.foregroundPid
      : null);
  if (shellPid === null) return { kind: 'none', envPids: [] };
  return { kind: 'shell', shellPid, envPids: [shellPid] };
}

function firstFilledSlot(filledSlots) {
  return Array.isArray(filledSlots) && filledSlots.length > 0 ? filledSlots[0] : null;
}

export async function applySlotPreset({
  plan,
  envs,
  readText,
  spec,
  stage,
} = {}) {
  const empty = { slot: null, preset: null };
  if (!plan || plan.kind === 'none' || !(envs instanceof Map)) return empty;
  let env = null;
  if (plan.kind === 'shell') {
    if (envs.has(plan.shellPid)) env = envs.get(plan.shellPid);
  } else {
    for (const pid of Array.isArray(plan.envPids) ? plan.envPids : []) {
      if (envs.has(pid)) {
        env = envs.get(pid);
        break;
      }
    }
  }
  if (!env) return empty;
  const preset = buildPresetFromEnv(env);
  const filledSlots = filledSlotsForStage(preset, stage);
  let slot = null;

  if (plan.kind === 'shell') {
    const text = typeof readText === 'function' ? await readText() : null;
    if (typeof text === 'string' && hasStageStartLine(text, { spec, stage })) {
      const evidence = parseStepDownEvidence(text, { spec, stage, filledSlots });
      if (evidence.hasStepDown) slot = evidence.slot;
      else slot = firstFilledSlot(filledSlots);
    }
  } else {
    const candidates = Array.isArray(plan.candidates) ? plan.candidates : [];
    const matched = matchAgentSlots(candidates, filledSlots);
    if (matched.length === 1) {
      slot = matched[0];
    } else if (matched.length > 1) {
      const text = typeof readText === 'function' ? await readText() : null;
      if (typeof text === 'string') {
        const evidence = parseStepDownEvidence(text, { spec, stage, filledSlots });
        if (evidence.hasStepDown) {
          if (
            evidence.slot
            && matched.some((candidate) => candidate.position === evidence.slot.position)
          ) {
            slot = evidence.slot;
          }
        } else if (evidence.sentinel) {
          const first = firstFilledSlot(filledSlots);
          if (first && matched.some((candidate) => candidate.position === first.position)) {
            slot = first;
          }
        }
      }
    } else if (matched.length === 0 && filledSlots.length >= 2) {
      const text = typeof readText === 'function' ? await readText() : null;
      if (typeof text === 'string') {
        slot = parseStepDownSlot(text, { spec, stage, filledSlots });
      }
    }
  }
  return {
    slot: slot ? publicSlot(slot) : null,
    preset,
  };
}

// Single-terminal convenience wrapper; snapshots use plan/apply with one
// batched helper read in collectChains.
export async function resolveSlotPreset({
  terminal,
  procRoot,
  tree,
  roots,
  hc,
  address,
  spec,
  stage,
  env = process.env,
  options,
  testHarness,
} = {}) {
  if (!terminal || terminal.state === 'finished') {
    return { slot: null, preset: null };
  }
  const opts = options ?? resolveRuntimeOptions(env);
  let loaded = false;
  let text = null;
  const readText = async () => {
    if (!loaded) {
      text = await readTerminalText(hc, address);
      loaded = true;
    }
    return text;
  };
  const plan = await planSlotPreset({
    terminal,
    procRoot,
    tree,
    roots,
    readText,
    spec,
    stage,
  });
  let envs = new Map();
  if (plan.envPids.length > 0) {
    const result = await readStageEnvs({
      procRoot,
      pids: plan.envPids,
      env,
      options: opts,
      testHarness: testHarness ?? Boolean(opts.testHarness),
    });
    envs = result.envs;
  }
  return applySlotPreset({ plan, envs, readText, spec, stage });
}
