// Provider keys: write-only storage, validation and commit seam.
import { bumpRevision } from './meta.mjs';
import { publishFailureResponse } from './http.mjs';
import { withTransaction } from './schema.mjs';
import { PROVIDER_KEY_VARS, getSettings } from './settings.mjs';
import { resolveRuntimeOptions } from './runtime.mjs';
import { validateSessionEnvValue } from './validation.mjs';

export function providerKeyVariable(provider) {
  if (typeof provider !== 'string' || !Object.hasOwn(PROVIDER_KEY_VARS, provider)) return null;
  return PROVIDER_KEY_VARS[provider];
}

export function parseKeyPath(pathname) {
  const prefix = '/v1/keys/';
  if (typeof pathname !== 'string' || !pathname.startsWith(prefix)) {
    return { ok: false, status: 404 };
  }
  const segment = pathname.slice(prefix.length);
  if (segment === '' || segment.includes('/')) return { ok: false, status: 404 };
  try {
    return { ok: true, provider: decodeURIComponent(segment) };
  } catch {
    return { ok: false, status: 400 };
  }
}

function setKey(db, provider, key) {
  const existing = db.prepare('SELECT key_value FROM provider_keys WHERE provider = ?').get(provider);
  if (existing && existing.key_value === key) return false;
  withTransaction(db, () => {
    db.prepare(
      `INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)
       ON CONFLICT(provider) DO UPDATE SET key_value = excluded.key_value`
    ).run(provider, key);
    bumpRevision(db);
  });
  return true;
}

function deleteKey(db, provider) {
  const existing = db.prepare('SELECT provider FROM provider_keys WHERE provider = ?').get(provider);
  if (!existing) return false;
  withTransaction(db, () => {
    db.prepare('DELETE FROM provider_keys WHERE provider = ?').run(provider);
    bumpRevision(db);
  });
  return true;
}

export async function handleKeyRequest({
  db,
  method,
  pathname,
  body,
  postCommitHook,
  env = process.env,
  options,
  maxLine,
}) {
  const opts = options ?? resolveRuntimeOptions(env, maxLine !== undefined ? { maxLine } : {});
  const target = parseKeyPath(pathname);
  if (!target.ok) {
    return {
      status: target.status,
      body:
        target.status === 400
          ? { error: 'malformed provider encoding', field: 'provider' }
          : { error: 'not found' },
    };
  }
  const provider = target.provider;
  const variable = providerKeyVariable(provider);
  if (!variable) {
    return {
      status: 422,
      body: { error: 'provider has no known key variable', field: 'provider' },
    };
  }
  let changed = false;
  if (method === 'PUT') {
    const key = body && typeof body === 'object' && !Array.isArray(body) ? body.key : undefined;
    if (typeof key !== 'string' || key === '') {
      return {
        status: 422,
        body: { error: 'key must be a non-empty string', field: 'key' },
      };
    }
    const reason = validateSessionEnvValue(variable, key, opts.maxLine);
    if (reason) {
      return { status: 422, body: { error: `key ${reason}`, field: 'key' } };
    }
    changed = setKey(db, provider, key);
  } else if (method === 'DELETE') {
    changed = deleteKey(db, provider);
  } else {
    return { status: 405, body: { error: 'method not allowed' } };
  }
  if (changed && typeof postCommitHook === 'function') {
    const publish = await postCommitHook({ db, provider, action: method === 'PUT' ? 'set' : 'delete' });
    const failure = publishFailureResponse(publish);
    if (failure) return failure;
  }
  return { status: 200, body: getSettings(db) };
}
