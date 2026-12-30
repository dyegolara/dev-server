// GET /v1/options response shape and stale-warning recompute after a catalog
// load. Node built-ins only.
import { loadCatalog } from './catalog-lists.mjs';
import { withTransaction } from './schema.mjs';
import { insertWarnings, rowToSlot, slotKey } from './slot-store.mjs';
import { validateSlotAgainstCatalog } from './slot-validation.mjs';

export function optionsResponse(catalog) {
  return {
    stages: [...catalog.stages],
    slotPositions: [...catalog.slotPositions],
    agents: catalog.agents.map((agent) => ({
      id: agent.id,
      installed: agent.installed,
      favoredProvider: agent.favoredProvider,
      providers: agent.providers.map((provider) => ({
        id: provider.id,
        models: provider.models.map((model) => ({
          id: model.id,
          efforts: [...model.efforts],
          modes: model.modes.map((mode) => ({
            id: mode.id,
            source: mode.source,
            date: mode.date,
            problem: mode.problem,
          })),
        })),
        source: provider.source,
        date: provider.date,
        problem: provider.problem,
      })),
    })),
  };
}

function refusalWarning(slot, refusal) {
  const value = refusal.field === 'modes'
    ? [...new Set(slot.modes)].join(',')
    : (slot[refusal.field] ?? null);
  return { field: refusal.field, value, message: refusal.message };
}

function sameWarnings(stored, recomputed) {
  if (stored.length !== recomputed.length) return false;
  const byField = new Map(stored.map((warning) => [warning.field, warning]));
  return recomputed.every((warning) => {
    const current = byField.get(warning.field);
    return Boolean(current)
      && (current.value ?? null) === (warning.value ?? null)
      && current.message === warning.message;
  });
}

// Revalidate every stored slot against the loaded catalog with the PATCH
// policy (refresh targeting off), replacing stored warnings only where they
// differ. Writes only warnings, in one transaction: no slot, revision,
// session-env publish or refresh side effect.
function recomputeSlotWarnings(db, catalog) {
  if (!db) return;
  const slotRows = db
    .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots')
    .all();
  if (slotRows.length === 0) return;
  const storedBySlot = new Map();
  for (const row of db.prepare('SELECT stage, position, field, value, message FROM warnings').all()) {
    const key = slotKey(row.stage, row.position);
    const entries = storedBySlot.get(key) ?? [];
    entries.push({ field: row.field, value: row.value ?? null, message: row.message });
    storedBySlot.set(key, entries);
  }
  const updates = [];
  for (const row of slotRows) {
    const slot = rowToSlot(row);
    const result = validateSlotAgainstCatalog({ catalog, slot, allowRefresh: false });
    const warnings = result.refusal
      ? [...result.warnings, refusalWarning(slot, result.refusal)]
      : result.warnings;
    const key = slotKey(row.stage, row.position);
    if (!sameWarnings(storedBySlot.get(key) ?? [], warnings)) {
      updates.push({ stage: row.stage, position: row.position, warnings });
    }
  }
  if (updates.length === 0) return;
  withTransaction(db, () => {
    const deleteWarnings = db.prepare('DELETE FROM warnings WHERE stage = ? AND position = ?');
    for (const { stage, position, warnings } of updates) {
      deleteWarnings.run(stage, position);
      insertWarnings(db, stage, position, warnings);
    }
  });
}

export async function getOptions(options = {}) {
  const catalog = await loadCatalog(options);
  recomputeSlotWarnings(options.db, catalog);
  return optionsResponse(catalog);
}
