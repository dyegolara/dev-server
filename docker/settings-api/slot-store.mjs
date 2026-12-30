// Slot and Warning persistence: stored modes parsing, slot keys, row mapping,
// stored reads, slot upsert, warning insert and warning replacement.

// Stored slot modes are a JSON string array; malformed/legacy values read as [].
export function parseStoredModes(raw) {
  try {
    const parsed = JSON.parse(raw ?? '[]');
    if (Array.isArray(parsed)) {
      return parsed.filter((mode) => typeof mode === 'string' && mode !== '');
    }
  } catch {}
  return [];
}

// One composite key for a stage slot, used by in-memory maps across PATCH,
// publication and validation.
export function slotKey(stage, position) {
  return `${stage}\u0000${position}`;
}

// One stored-row to slot mapping for GET settings and PATCH reads.
export function rowToSlot(row) {
  return {
    agent: row.agent,
    provider: row.provider,
    model: row.model === '' ? null : (row.model ?? null),
    effort: row.effort === '' ? null : (row.effort ?? null),
    modes: parseStoredModes(row.modes),
  };
}

export function listSlots(db) {
  return db
    .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots')
    .all();
}

export function listWarnings(db) {
  return db
    .prepare('SELECT stage, position, field, value, message FROM warnings')
    .all();
}

export function upsertSlot(db, { stage, position, agent, provider, model, effort, modes }) {
  db.prepare(`
    INSERT INTO slots(stage, position, agent, provider, model, effort, modes)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(stage, position) DO UPDATE SET
      agent = excluded.agent,
      provider = excluded.provider,
      model = excluded.model,
      effort = excluded.effort,
      modes = excluded.modes
  `).run(stage, position, agent, provider, model, effort, JSON.stringify(modes));
}

export function insertWarnings(db, stage, position, warnings) {
  if (!warnings || warnings.length === 0) return;
  const statement = db.prepare(
    'INSERT OR REPLACE INTO warnings(stage, position, field, value, message) VALUES (?, ?, ?, ?, ?)'
  );
  for (const warning of warnings) {
    statement.run(stage, position, warning.field, warning.value, warning.message);
  }
}

export function replaceSlotWarnings(db, stage, position, warnings) {
  db.prepare('DELETE FROM warnings WHERE stage = ? AND position = ?').run(stage, position);
  insertWarnings(db, stage, position, warnings);
}
