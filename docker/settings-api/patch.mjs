// PATCH /v1/settings: partial slot updates, validation, warnings and
// optimistic revision. One DB transaction applies the whole request or none.
import {
  SLOT_POSITIONS,
  STAGES,
  canonicalEffortForAgent,
  getAgentDefinition,
} from './catalog.mjs';
import { applyCatalogCacheOps, cliProviderKey, loadCatalog } from './catalog-lists.mjs';
import { bumpRevision, readRevision } from './meta.mjs';
import { withTransaction } from './schema.mjs';
import {
  insertWarnings,
  rowToSlot,
  slotKey,
  upsertSlot,
} from './slot-store.mjs';
import { getSettings, slotEnvName } from './settings.mjs';
import { publishFailureResponse } from './publish-env.mjs';
import { validateSlotAgainstCatalog, validateSlotEnvEncoding } from './slot-validation.mjs';
import { DEFAULT_MAX_LINE, validateSessionEnvValue } from './validation.mjs';

const STAGE_SET = new Set(STAGES);
const POSITION_SET = new Set(SLOT_POSITIONS);
const TOP_LEVEL_FIELDS = new Set(['stages', 'revision']);
const SLOT_FIELDS = new Set(['agent', 'provider', 'model', 'effort', 'modes']);

class PatchError extends Error {
  constructor(status, body) {
    super(body.error);
    this.status = status;
    this.body = body;
  }
}

function invalid(field, message) {
  return new PatchError(422, { error: message, field });
}

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function sameModes(a, b) {
  return a.length === b.length && a.every((value, index) => value === b[index]);
}

function readExistingSlot(db, stage, position) {
  const row = db
    .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots WHERE stage = ? AND position = ?')
    .get(stage, position);
  return row ? rowToSlot(row) : null;
}

function validateSlotEncoding(slot, { stage, position, path, maxLine }) {
  const failures = validateSlotEnvEncoding(slot, {
    stage,
    position,
    maxLine,
  });
  if (failures.length > 0) {
    const { field, reason } = failures[0];
    throw invalid(`${path}.${field}`, `value cannot be written to the session env file: ${reason}`);
  }
}

function parseSlotPatch(slotValue, path) {
  if (!isPlainObject(slotValue)) throw invalid(path, 'slot must be an object or null');
  const patch = {};
  for (const [field, value] of Object.entries(slotValue)) {
    const fieldPath = `${path}.${field}`;
    if (!SLOT_FIELDS.has(field)) throw invalid(fieldPath, `unknown field: ${field}`);
    if (field === 'agent' || field === 'provider') {
      if (typeof value !== 'string' || value === '') {
        throw invalid(fieldPath, `${field} must be a non-empty string`);
      }
      patch[field] = value;
    } else if (field === 'model' || field === 'effort') {
      if (value === null) {
        patch[field] = null;
      } else if (typeof value !== 'string' || value === '') {
        throw invalid(fieldPath, `${field} must be a non-empty string or null`);
      } else {
        patch[field] = value;
      }
    } else if (field === 'modes') {
      if (!Array.isArray(value)) {
        throw invalid(fieldPath, 'modes must be an array of non-empty strings');
      }
      for (const mode of value) {
        if (typeof mode !== 'string' || mode === '') {
          throw invalid(fieldPath, 'modes must be an array of non-empty strings');
        }
        if (mode.includes(',')) {
          throw invalid(fieldPath, 'modes must be single mode names without commas');
        }
      }
      patch.modes = [...value];
    }
  }
  return patch;
}

function planChanges(db, body, maxLine) {
  if (!isPlainObject(body)) throw invalid('body', 'body must be a JSON object');
  for (const key of Object.keys(body)) {
    if (!TOP_LEVEL_FIELDS.has(key)) throw invalid(key, `unknown field: ${key}`);
  }
  let stagesPatch = {};
  if (Object.hasOwn(body, 'stages')) {
    if (!isPlainObject(body.stages)) throw invalid('stages', 'stages must be an object');
    stagesPatch = body.stages;
  }
  const parsed = [];
  for (const [stage, stageValue] of Object.entries(stagesPatch)) {
    const stagePath = `stages.${stage}`;
    if (!STAGE_SET.has(stage)) throw invalid(stagePath, `unknown stage: ${stage}`);
    if (!isPlainObject(stageValue)) throw invalid(stagePath, 'stage must be an object');
    for (const [position, slotValue] of Object.entries(stageValue)) {
      const slotPath = `${stagePath}.${position}`;
      if (!POSITION_SET.has(position)) {
        throw invalid(slotPath, `unknown slot position: ${position}`);
      }
      if (slotValue === null) {
        parsed.push({ stage, position, path: slotPath, clear: true });
      } else {
        parsed.push({
          stage,
          position,
          path: slotPath,
          clear: false,
          patch: parseSlotPatch(slotValue, slotPath),
        });
      }
    }
  }

  const planned = [];
  for (const item of parsed) {
    const { stage, position, path, clear } = item;
    const old = readExistingSlot(db, stage, position);
    if (clear) {
      if (old) planned.push({ stage, position, path, old, slot: null });
      continue;
    }
    const patch = item.patch;
    const sentAgent = Object.hasOwn(patch, 'agent');
    const sentProvider = Object.hasOwn(patch, 'provider');
    const sentModel = Object.hasOwn(patch, 'model');
    const sentEffort = Object.hasOwn(patch, 'effort');
    const sentModes = Object.hasOwn(patch, 'modes');

    const agent = sentAgent ? patch.agent : (old?.agent ?? null);
    let provider;
    if (sentAgent && !sentProvider) {
      const def = getAgentDefinition(agent);
      if (!def) throw invalid(`${path}.provider`, 'provider is required for unknown agent');
      provider = def.favoredProvider;
    } else if (sentProvider) {
      provider = patch.provider;
    } else {
      provider = old?.provider ?? null;
    }

    const hasValue = sentAgent || sentProvider
      || (sentModel && patch.model !== null)
      || (sentEffort && patch.effort !== null)
      || (sentModes && patch.modes.length > 0);
    if (!old && !hasValue) continue;
    if (!agent) throw invalid(`${path}.agent`, 'agent is required for a filled slot');
    if (!provider) throw invalid(`${path}.provider`, 'provider is required for a filled slot');

    let model;
    let effort;
    let modes;
    if (old && (agent !== old.agent || provider !== old.provider)) {
      model = sentModel ? patch.model : null;
      effort = sentEffort ? patch.effort : null;
      modes = sentModes ? [...patch.modes] : [];
    } else {
      model = sentModel ? patch.model : (old?.model ?? null);
      effort = sentEffort ? patch.effort : (old?.effort ?? null);
      modes = sentModes ? [...patch.modes] : (old ? [...old.modes] : []);
    }
    if (old && model !== old.model) {
      if (!sentEffort) effort = null;
      if (!sentModes) modes = [];
    }
    if (effort !== null) {
      const rawEffort = effort;
      effort = canonicalEffortForAgent(agent, rawEffort);
      if (effort === '') {
        throw invalid(`${path}.effort`, 'effort must be a non-empty string or null');
      }
      if (effort !== rawEffort) {
        const rawReason = validateSessionEnvValue(
          slotEnvName('EFFORT', stage, position),
          rawEffort,
          maxLine
        );
        if (rawReason) {
          throw invalid(
            `${path}.effort`,
            `value cannot be written to the session env file: ${rawReason}`
          );
        }
      }
    }

    if (
      old
      && agent === old.agent
      && provider === old.provider
      && model === old.model
      && effort === old.effort
      && sameModes(modes, old.modes)
    ) {
      continue;
    }

    const slot = { agent, provider, model, effort, modes };
    validateSlotEncoding(slot, { stage, position, path, maxLine });
    planned.push({ stage, position, path, old, slot });
  }
  return planned;
}

function evaluateSlots(catalog, planned, { allowRefresh }) {
  const warningsBySlot = new Map();
  const refreshTargets = [];
  for (const item of planned) {
    const { stage, position, path, slot } = item;
    const key = slotKey(stage, position);
    if (slot === null) {
      warningsBySlot.set(key, []);
      continue;
    }
    const result = validateSlotAgainstCatalog({ catalog, slot, allowRefresh });
    if (result.refusal) {
      throw invalid(`${path}.${result.refusal.field}`, result.refusal.message);
    }
    if (result.refreshTarget) refreshTargets.push(result.refreshTarget);
    warningsBySlot.set(key, result.warnings);
  }
  if (allowRefresh && refreshTargets.length > 0) {
    return { refresh: true, refreshTargets, warningsBySlot };
  }
  return { warningsBySlot };
}

// Transaction boundary for one PATCH: every slot/warning write, deferred
// catalog cache write and the revision bump commit together, or roll back.
export function commitPatch(db, mutations, { expectedRevision, cacheOps = [] } = {}) {
  if (mutations.length === 0) return;
  withTransaction(db, () => {
    const currentRevision = readRevision(db);
    if (expectedRevision !== undefined && currentRevision !== expectedRevision) {
      throw new PatchError(409, { error: 'revision conflict', revision: currentRevision });
    }
    const deleteSlot = db.prepare('DELETE FROM slots WHERE stage = ? AND position = ?');
    const deleteWarnings = db.prepare('DELETE FROM warnings WHERE stage = ? AND position = ?');
    for (const mutation of mutations) {
      const { stage, position, slot, warnings } = mutation;
      if (slot === null) {
        deleteSlot.run(stage, position);
        deleteWarnings.run(stage, position);
        continue;
      }
      upsertSlot(db, { stage, position, ...slot });
      deleteWarnings.run(stage, position);
      insertWarnings(db, stage, position, warnings);
    }
    applyCatalogCacheOps(db, cacheOps);
    bumpRevision(db);
  });
}

// PATCH plans partial slot updates before awaiting the catalog. Serialize
// planning through commit per database so concurrent requests on one database
// read the latest slot instead of overwriting fields they did not send, while
// unrelated databases and handlers stay independent.
const patchQueues = new WeakMap();

export function patchSettings(options = {}) {
  const db = options.db;
  if (!db || (typeof db !== 'object' && typeof db !== 'function')) {
    return runPatchSettings(options);
  }
  const previous = patchQueues.get(db) ?? Promise.resolve();
  const run = previous.then(() => runPatchSettings(options));
  const tail = run.then(
    () => undefined,
    () => undefined
  );
  patchQueues.set(db, tail);
  tail.then(() => {
    if (patchQueues.get(db) === tail) patchQueues.delete(db);
  });
  return run;
}

async function runPatchSettings({
  db,
  env = process.env,
  maxLine = DEFAULT_MAX_LINE,
  modelsDevUrl,
  cacheTtlMs,
  cliTimeoutMs,
  modelsDevTimeoutMs,
  volumeRoot,
  body,
  now,
  fetchFn,
  postCommitHook,
} = {}) {
  try {
    const currentRevision = readRevision(db);
    const revisionSent = isPlainObject(body) && Object.hasOwn(body, 'revision');
    if (revisionSent) {
      if (!Number.isInteger(body.revision) || body.revision < 0) {
        throw invalid('revision', 'revision must be a non-negative integer');
      }
      if (body.revision !== currentRevision) {
        throw new PatchError(409, { error: 'revision conflict', revision: currentRevision });
      }
    }

    const planned = planChanges(db, body, maxLine);
    if (planned.length === 0) {
      return { status: 200, body: getSettings(db) };
    }

    // Validate against a deferred catalog cache: nothing persists unless the
    // whole request commits. The shared CLI attempts map keeps each agent
    // command to at most one invocation per PATCH, even on failure/empty.
    const cacheOps = [];
    const cliAttempts = {};
    const cliResolvedProviders = new Set();
    let catalog = await loadCatalog({
      db,
      env,
      modelsDevUrl,
      cacheTtlMs,
      cliTimeoutMs,
      modelsDevTimeoutMs,
      volumeRoot,
      now,
      fetchFn,
      deferCache: true,
      cacheOps,
      cliAttempts,
      cliResolvedProviders,
    });
    let evaluation = evaluateSlots(catalog, planned, { allowRefresh: true });
    if (evaluation.refresh) {
      const allTargetsAttempted = evaluation.refreshTargets.every((target) =>
        cliResolvedProviders.has(cliProviderKey(target.agent, target.provider))
      );
      if (!allTargetsAttempted) {
        catalog = await loadCatalog({
          db,
          env,
          modelsDevUrl,
          cacheTtlMs,
          cliTimeoutMs,
          modelsDevTimeoutMs,
          volumeRoot,
          refresh: true,
          now,
          fetchFn,
          deferCache: true,
          cacheOps,
          cliAttempts,
          cliResolvedProviders,
        });
      }
      evaluation = evaluateSlots(catalog, planned, { allowRefresh: false });
    }
    const mutations = planned.map((item) => ({
      ...item,
      warnings: evaluation.warningsBySlot.get(slotKey(item.stage, item.position)) ?? [],
    }));
    commitPatch(db, mutations, {
      expectedRevision: revisionSent ? currentRevision : undefined,
      cacheOps,
    });
    if (typeof postCommitHook === 'function') {
      const publish = await postCommitHook({ db, revision: readRevision(db), action: 'patch' });
      const failure = publishFailureResponse(publish);
      if (failure) return failure;
    }
    return { status: 200, body: getSettings(db) };
  } catch (err) {
    if (err instanceof PatchError) return { status: err.status, body: err.body };
    throw err;
  }
}
