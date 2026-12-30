// First-boot deploy env import: one transaction, managed values imported once
// per database with the same validation policy as PATCH.
import {
  AGENT_DEFS,
  PROVIDERS,
  SLOT_POSITIONS,
  STAGES,
  canonicalEffortForAgent,
} from './catalog.mjs';
import {
  bumpRevision,
  readRevision,
  writeMeta,
} from './meta.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { withTransaction } from './schema.mjs';
import { insertWarnings, upsertSlot } from './slot-store.mjs';
import {
  GLOBAL_PROVIDER_VAR,
  PROVIDER_KEY_VARS,
  providerKeyNames,
  slotEnvName,
} from './settings.mjs';
import { validateSlotAgainstCatalog, validateSlotEnvEncoding } from './slot-validation.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';
import { validateSessionEnvValue } from './validation.mjs';

const AGENT_BY_ID = new Map(AGENT_DEFS.map((def) => [def.id, def]));
// Reverse of the catalog's favored-provider relation: a provider named alone
// gets the agent that favors it.
const FAVORED_AGENT_BY_PROVIDER = new Map(AGENT_DEFS.map((def) => [def.favoredProvider, def.id]));
const PROVIDERS_LONGEST_FIRST = [...PROVIDERS].sort((a, b) => b.length - a.length);
const REFUSAL_REASONS = Object.freeze({
  provider: 'provider is not supported by agent',
  model: 'model is not listed by agent for provider',
  effort: 'effort is not supported',
  modes: 'modes are not supported',
});

function encodableImportValue(name, value, maxLine) {
  return typeof value === 'string' && validateSessionEnvValue(name, value, maxLine) === null;
}

function parseModelRef(raw) {
  for (const provider of PROVIDERS_LONGEST_FIRST) {
    if (raw.startsWith(`${provider}/`)) {
      const model = raw.slice(provider.length + 1);
      if (model !== '') return { provider, model };
    }
  }
  const slash = raw.indexOf('/');
  if (slash > 0 && slash < raw.length - 1) {
    return { provider: raw.slice(0, slash), model: raw.slice(slash + 1) };
  }
  return { provider: null, model: raw };
}

function parseModes(raw) {
  return raw.split(',').map((part) => part.trim()).filter((part) => part !== '');
}

// First-boot import from the deploy env. Runs once per database, in one
// transaction: every stage/position implied by the deploy env, plus provider
// keys, then the imported marker. Later calls/boots ignore the deploy env.
//
// Legacy global provider vars apply across stages: a position's global value
// fills that position for every stage whose own provider variable (or model
// prefix) does not name one. An env that names only a provider gets the agent
// that favors it; an agent-only pair gets its favored provider. Odd or
// unencodable values are skipped so boot never fails.
export function importDeployEnv(
  db,
  env = process.env,
  { log = () => {}, options, maxLine } = {}
) {
  const warn = (message) => {
    try {
      if (typeof log === 'function') log(message);
    } catch {}
  };
  const source = env && typeof env === 'object' ? env : {};
  const opts = options ?? resolveRuntimeOptions(source, maxLine !== undefined ? { maxLine } : {});
  const limit = opts.maxLine;
  const readGlobalProvider = (position) => {
    const name = GLOBAL_PROVIDER_VAR[position];
    const raw = source[name];
    if (typeof raw !== 'string' || raw === '') return null;
    if (!encodableImportValue(name, raw, limit)) {
      warn(`ignored ${name}: value cannot be written to the session env`);
      return null;
    }
    return raw;
  };
  const legacyProviders = {
    primary: readGlobalProvider('primary'),
    fallback_1: readGlobalProvider('fallback_1'),
    fallback_2: readGlobalProvider('fallback_2'),
  };

  const plannedSlots = [];
  for (const stage of STAGES) {
    for (const position of SLOT_POSITIONS) {
      const readField = (field) => {
        const name = slotEnvName(field, stage, position);
        const raw = source[name];
        if (typeof raw !== 'string' || raw === '') return null;
        if (!encodableImportValue(name, raw, limit)) {
          warn(`ignored ${name}: value cannot be written to the session env`);
          return null;
        }
        return raw;
      };
      const stageAgent = readField('AGENT');
      const stageProvider = readField('PROVIDER');
      const modelRaw = readField('MODEL');
      const effortRaw = readField('EFFORT');
      const modesRaw = readField('MODES');
      const legacyProvider = legacyProviders[position];
      const hasAny = Boolean(
        stageAgent || stageProvider || modelRaw || effortRaw || modesRaw || legacyProvider
      );
      if (!hasAny) continue;

      const modelRef = modelRaw ? parseModelRef(modelRaw) : null;
      let agent = stageAgent;
      let provider = stageProvider || modelRef?.provider || legacyProvider || null;
      if (!provider && agent) {
        provider = AGENT_BY_ID.get(agent)?.favoredProvider ?? null;
      }
      if (!agent && provider) {
        agent = FAVORED_AGENT_BY_PROVIDER.get(provider) ?? null;
      }
      if (!agent || !provider) {
        warn(`ignored deploy env slot ${stage} ${position}: agent and provider could not be resolved`);
        continue;
      }
      let model = null;
      if (modelRaw && modelRef) {
        if (modelRef.provider && provider === modelRef.provider) {
          model = modelRef.model;
        } else {
          model = modelRaw;
        }
      }
      let modes = [];
      if (modesRaw) {
        const parsed = parseModes(modesRaw);
        const name = slotEnvName('MODES', stage, position);
        if (parsed.length > 0 && encodableImportValue(name, parsed.join(','), limit)) {
          modes = parsed;
        } else {
          warn(`ignored ${name}: value cannot be written to the session env`);
        }
      }
      let effort = effortRaw;
      if (effort !== null) {
        effort = canonicalEffortForAgent(agent, effort);
        if (effort === '') {
          warn(`ignored ${slotEnvName('EFFORT', stage, position)}: effort is empty`);
          effort = null;
        }
      }
      const slot = {
        stage,
        position,
        agent,
        provider,
        model: model === '' ? null : model,
        effort,
        modes,
      };
      const encodingFailures = validateSlotEnvEncoding(slot, { stage, position, maxLine: limit });
      let skipEncoding = false;
      for (const failure of encodingFailures) {
        if (failure.field === 'model' && slot.model !== null) {
          warn(`ignored ${failure.name}: value cannot be written to the session env`);
          slot.model = null;
        } else if (failure.field === 'modes' && slot.modes.length > 0) {
          warn(`ignored ${failure.name}: value cannot be written to the session env`);
          slot.modes = [];
        } else if (failure.field !== 'model' && failure.field !== 'modes') {
          warn(`ignored deploy env slot ${stage} ${position} (${failure.name}): value cannot be written to the session env`);
          skipEncoding = true;
          break;
        }
      }
      if (skipEncoding) continue;
      // Same rules as PATCH: skip refused slots (logging the variable and a
      // fixed reason, never values or the refusal message) and persist
      // warnings for what cannot be checked.
      // No catalog exists at first boot; the validation policy defines what
      // an absent catalog means.
      const result = validateSlotAgainstCatalog({ slot });
      if (result.refusal) {
        const variable = slotEnvName(result.refusal.field, stage, position);
        const reason = REFUSAL_REASONS[result.refusal.field] ?? 'refused by validation policy';
        warn(`ignored deploy env slot ${stage} ${position} (${variable}): ${reason}`);
        continue;
      }
      plannedSlots.push({ ...slot, warnings: result.warnings });
    }
  }

  const plannedKeys = [];
  for (const provider of Object.keys(PROVIDER_KEY_VARS)) {
    const names = providerKeyNames(provider);
    let chosen = null;
    let chosenName = null;
    for (const name of names) {
      const raw = source[name];
      if (typeof raw === 'string' && raw !== '') {
        chosen = raw;
        chosenName = name;
        break;
      }
    }
    if (chosen === null) continue;
    const documented = PROVIDER_KEY_VARS[provider];
    if (!encodableImportValue(documented, chosen, limit)) {
      warn(`ignored ${chosenName}: value cannot be written to the session env`);
      continue;
    }
    plannedKeys.push({ provider, value: chosen });
  }

  try {
    return withTransaction(db, () => {
      const marker = db.prepare("SELECT value FROM meta WHERE key = 'imported'").get();
      if (marker && String(marker.value) !== '') {
        return { imported: false, written: 0, revision: readRevision(db) };
      }
      let written = 0;
      for (const slot of plannedSlots) {
        upsertSlot(db, slot);
        insertWarnings(db, slot.stage, slot.position, slot.warnings);
        written += 1;
      }
      const upsertKey = db.prepare(`
        INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)
        ON CONFLICT(provider) DO UPDATE SET key_value = excluded.key_value
      `);
      for (const key of plannedKeys) {
        upsertKey.run(key.provider, key.value);
        written += 1;
      }
      writeMeta(db, 'imported', '1');
      if (written > 0) bumpRevision(db);
      return { imported: true, written, revision: readRevision(db) };
    });
  } catch (err) {
    const problem = sanitizeReason(err);
    warn(`deploy env import failed: ${problem}`);
    return { imported: false, written: 0, problem };
  }
}
