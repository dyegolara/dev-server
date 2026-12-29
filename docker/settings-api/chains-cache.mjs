// In-memory TTL cache with single-flight reads for GET /v1/chains.
// Nothing is persisted: entries live only in memory, concurrent callers share
// one in-flight read, failures are never cached and never serve stale data.
export function createChainsCache({
  ttlMs,
  now = () => Date.now(),
  read,
} = {}) {
  if (!Number.isFinite(ttlMs) || ttlMs <= 0) {
    throw new Error('invalid chains cache ttl');
  }
  if (typeof read !== 'function') {
    throw new TypeError('chains cache read must be a function');
  }
  const clock = typeof now === 'function' ? now : () => Date.now();
  let cached = null; // { value, expiresAt }
  let inflight = null; // { promise }

  async function get() {
    const current = clock();
    if (cached && current < cached.expiresAt) return cached.value;
    if (inflight) return inflight.promise;
    const state = { promise: null };
    inflight = state;
    state.promise = (async () => {
      try {
        const value = await read();
        cached = { value, expiresAt: clock() + ttlMs };
        return value;
      } catch (err) {
        // Do not serve a stale success or cache a failure; the next request
        // retries hc immediately.
        cached = null;
        throw err;
      } finally {
        if (inflight === state) inflight = null;
      }
    })();
    return state.promise;
  }

  return { get };
}
