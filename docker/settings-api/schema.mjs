// Settings database schema, versioned migrations, schema validation and the
// single write-transaction helper.
export const LATEST_SCHEMA_VERSION = 1;

const MIGRATIONS = [
  {
    version: 1,
    up(db) {
      db.exec(`
        CREATE TABLE schema_migrations(
          version INTEGER PRIMARY KEY,
          applied_at TEXT
        );
        CREATE TABLE meta(
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE slots(
          stage TEXT NOT NULL,
          position TEXT NOT NULL,
          agent TEXT NOT NULL,
          provider TEXT NOT NULL,
          model TEXT,
          effort TEXT,
          modes TEXT NOT NULL DEFAULT '[]',
          PRIMARY KEY(stage, position)
        );
        CREATE TABLE warnings(
          stage TEXT NOT NULL,
          position TEXT NOT NULL,
          field TEXT NOT NULL,
          value TEXT,
          message TEXT NOT NULL,
          PRIMARY KEY(stage, position, field)
        );
        CREATE TABLE provider_keys(
          provider TEXT PRIMARY KEY,
          key_value TEXT NOT NULL
        );
        CREATE TABLE catalog_cache(
          cache_key TEXT PRIMARY KEY,
          source TEXT,
          fetched_at TEXT,
          payload TEXT,
          problem TEXT
        );
        INSERT INTO meta(key, value) VALUES
          ('revision', '0'),
          ('published_revision', '0'),
          ('hc_refresh_state', 'applied'),
          ('hc_refresh_reason', ''),
          ('hc_refresh_revision', '0');
      `);
    },
  },
];

// One transaction helper for every write path: BEGIN IMMEDIATE, commit on
// return, rollback and rethrow on error.
export function withTransaction(db, fn) {
  db.exec('BEGIN IMMEDIATE');
  try {
    const result = fn();
    db.exec('COMMIT');
    return result;
  } catch (err) {
    try {
      db.exec('ROLLBACK');
    } catch {}
    throw err;
  }
}

export function validateExisting(db) {
  const integrity = db.prepare('PRAGMA integrity_check').all();
  if (integrity.length !== 1 || String(integrity[0]?.integrity_check) !== 'ok') {
    throw new Error('integrity check failed');
  }
  const tables = new Set(
    db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all().map((row) => row.name)
  );
  if (!tables.has('schema_migrations')) {
    throw new Error('missing schema_migrations table');
  }
  const versions = db
    .prepare('SELECT version FROM schema_migrations ORDER BY version')
    .all()
    .map((row) => Number(row.version));
  if (versions.some((v) => !Number.isInteger(v) || v < 1)) {
    throw new Error('invalid schema_migrations content');
  }
  const max = versions.length ? Math.max(...versions) : 0;
  if (max > LATEST_SCHEMA_VERSION) {
    throw new Error(`schema version ${max} is newer than supported ${LATEST_SCHEMA_VERSION}`);
  }
  for (const table of ['meta', 'slots', 'warnings', 'provider_keys', 'catalog_cache']) {
    if (!tables.has(table)) throw new Error(`missing table ${table}`);
  }
  return versions;
}

export function applyMigrations(db, appliedVersions) {
  const applied = new Set(appliedVersions);
  for (const migration of MIGRATIONS) {
    if (applied.has(migration.version)) continue;
    withTransaction(db, () => {
      migration.up(db);
      db.prepare('INSERT INTO schema_migrations(version, applied_at) VALUES (?, ?)').run(
        migration.version,
        new Date().toISOString()
      );
    });
  }
}
