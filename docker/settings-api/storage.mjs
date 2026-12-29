// Settings SQLite storage: paths under the volume root and opening an
// existing database for validation/migration without replacing it.
import fs from 'node:fs';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { ensureDir, ownRoot } from './atomic-write.mjs';
import { DEFAULTS } from './runtime.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { applyMigrations, validateExisting } from './schema.mjs';

export const DEFAULT_API_DIR = '.dev-server/api';
export const DB_FILE = 'settings.db';

export function volumeRoot(env = process.env) {
  return env.DEVSERVER_HOME || DEFAULTS.volumeRoot;
}

export function apiDirFor(root) {
  return path.join(root, DEFAULT_API_DIR);
}

export function settingsDbPath(root) {
  return path.join(apiDirFor(root), DB_FILE);
}

// openSettingsDb returns { db, ok, problem, dbPath, created }.
// An existing DB that cannot be opened or validated is never replaced,
// truncated, chmod'ed or re-imported; it is reported in degraded mode.
export function openSettingsDb({ volumeRoot: root = volumeRoot(), env = process.env } = {}) {
  process.umask(0o077);
  const dir = apiDirFor(root);
  const dbPath = settingsDbPath(root);
  let created = false;
  try {
    ensureDir(dir, 0o700);
    if (fs.existsSync(dbPath)) {
      const st = fs.lstatSync(dbPath);
      if (!st.isFile()) throw new Error('not a regular file');
      if (st.size === 0) throw new Error('empty database file');
      const ro = new DatabaseSync(dbPath, { readOnly: true });
      let versions;
      try {
        versions = validateExisting(ro);
      } finally {
        ro.close();
      }
      const db = new DatabaseSync(dbPath);
      try {
        applyMigrations(db, versions);
      } catch (err) {
        try {
          db.close();
        } catch {}
        throw err;
      }
      fs.chmodSync(dbPath, 0o600);
      ownRoot(dbPath);
      return { db, ok: true, problem: null, dbPath, created: false };
    }

    const db = new DatabaseSync(dbPath);
    created = true;
    try {
      applyMigrations(db, []);
    } catch (err) {
      try {
        db.close();
      } catch {}
      throw err;
    }
    fs.chmodSync(dbPath, 0o600);
    ownRoot(dbPath);
    return { db, ok: true, problem: null, dbPath, created };
  } catch (err) {
    return {
      db: null,
      ok: false,
      problem: `settings database unreadable at ${dbPath}: ${sanitizeReason(err)}`,
      dbPath,
      created,
    };
  }
}
