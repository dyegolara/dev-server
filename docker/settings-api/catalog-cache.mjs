// SQLite catalog_cache: cache rows, freshness check and the deferred write
// overlay used by PATCH. Node built-ins only.

export function isFresh(fetchedAt, nowMs, ttlMs) {
  if (typeof fetchedAt !== 'string' || fetchedAt === '') return false;
  const fetchedMs = Date.parse(fetchedAt);
  if (!Number.isFinite(fetchedMs)) return false;
  return nowMs - fetchedMs < ttlMs;
}

function readCacheRow(db, cacheKey) {
  const row = db
    .prepare('SELECT cache_key, source, fetched_at, payload, problem FROM catalog_cache WHERE cache_key = ?')
    .get(cacheKey);
  return row ?? null;
}

function writeCacheRow(db, cacheKey, { source, fetchedAt, payload, problem }) {
  db.prepare(`
    INSERT INTO catalog_cache(cache_key, source, fetched_at, payload, problem)
    VALUES (?, ?, ?, ?, ?)
    ON CONFLICT(cache_key) DO UPDATE SET
      source = excluded.source,
      fetched_at = excluded.fetched_at,
      payload = excluded.payload,
      problem = excluded.problem
  `).run(cacheKey, source, fetchedAt, payload, problem ?? null);
}

function updateCacheProblem(db, cacheKey, problem) {
  db.prepare('UPDATE catalog_cache SET problem = ? WHERE cache_key = ?').run(problem ?? null, cacheKey);
}

// PATCH validates against a deferred cache so a refused request leaves the DB
// untouched; the collected operations are applied only with a committed change.
export function createCatalogCache(db, { defer = false, ops = null } = {}) {
  const pending = defer ? (ops ?? []) : null;
  const overlay = new Map();
  return {
    read(cacheKey) {
      return overlay.has(cacheKey) ? overlay.get(cacheKey) : readCacheRow(db, cacheKey);
    },
    write(cacheKey, { source, fetchedAt, payload, problem }) {
      const normalized = { source, fetchedAt, payload, problem: problem ?? null };
      if (!pending) {
        writeCacheRow(db, cacheKey, normalized);
        return;
      }
      pending.push({ op: 'write', cacheKey, ...normalized });
      overlay.set(cacheKey, {
        cache_key: cacheKey,
        source,
        fetched_at: fetchedAt,
        payload,
        problem: normalized.problem,
      });
    },
    setProblem(cacheKey, problem) {
      const normalized = problem ?? null;
      if (!pending) {
        updateCacheProblem(db, cacheKey, normalized);
        return;
      }
      pending.push({ op: 'problem', cacheKey, problem: normalized });
      const base = overlay.get(cacheKey) ?? readCacheRow(db, cacheKey);
      if (base) overlay.set(cacheKey, { ...base, problem: normalized });
    },
  };
}

export function applyCatalogCacheOps(db, ops) {
  if (!Array.isArray(ops)) return;
  for (const op of ops) {
    if (op.op === 'write') {
      writeCacheRow(db, op.cacheKey, {
        source: op.source,
        fetchedAt: op.fetchedAt,
        payload: op.payload,
        problem: op.problem,
      });
    } else if (op.op === 'problem') {
      updateCacheProblem(db, op.cacheKey, op.problem);
    }
  }
}
