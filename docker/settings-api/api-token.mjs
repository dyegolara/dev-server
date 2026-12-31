// API token resolution: deploy env wins, otherwise a generated root-only
// token file in the volume's API directory; SHA-256 digest for auth checks.
// The admin token has full access; the read token is accepted on REST GET
// routes and read-only MCP tools and is mirrored to a dev-readable path under /run.
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { atomicWriteFile, ensureDir, ownRoot } from './atomic-write.mjs';
import { DEFAULTS } from './runtime.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { apiDirFor, volumeRoot } from './storage.mjs';

export const TOKEN_FILE = 'token';
export const READ_TOKEN_FILE = 'read-token';

export function tokenFilePath(root) {
  return path.join(apiDirFor(root), TOKEN_FILE);
}

export function readTokenFilePath(root) {
  return path.join(apiDirFor(root), READ_TOKEN_FILE);
}

function resolveStoredToken({ file, envVar, env, label }) {
  if (typeof env[envVar] === 'string' && env[envVar] !== '') {
    return env[envVar];
  }
  try {
    ensureDir(path.dirname(file), 0o700);
    if (fs.existsSync(file)) {
      const existing = fs.readFileSync(file, 'utf8').trim();
      if (existing !== '') {
        fs.chmodSync(file, 0o600);
        ownRoot(file);
        return existing;
      }
    }
  } catch (err) {
    throw new Error(`cannot read ${label} at ${file}: ${sanitizeReason(err)}`);
  }
  const token = randomBytes(32).toString('hex');
  atomicWriteFile(file, token, { mode: 0o600, dirMode: 0o700 });
  return token;
}

export function resolveApiToken({ volumeRoot: root = volumeRoot(), env = process.env } = {}) {
  return resolveStoredToken({
    file: tokenFilePath(root),
    envVar: 'DEVSERVER_API_TOKEN',
    env,
    label: 'API token',
  });
}

export function resolveReadToken({ volumeRoot: root = volumeRoot(), env = process.env } = {}) {
  return resolveStoredToken({
    file: readTokenFilePath(root),
    envVar: 'DEVSERVER_API_READ_TOKEN',
    env,
    label: 'API read token',
  });
}

export function resolveApiTokens({ volumeRoot: root = volumeRoot(), env = process.env } = {}) {
  const admin = resolveApiToken({ volumeRoot: root, env });
  const read = resolveReadToken({ volumeRoot: root, env });
  if (read === admin) {
    throw new Error('API read token equals the admin token; the two tokens must be different');
  }
  return { admin, read };
}

// The active read token is mirrored at every start so the dev user can reach
// it at a fixed path; the admin token stays root-only in the volume.
export function mirrorReadToken(token, { file = DEFAULTS.readTokenMirrorFile } = {}) {
  atomicWriteFile(file, String(token), { mode: 0o644, dirMode: 0o711 });
}

export function tokenDigest(token) {
  return createHash('sha256').update(String(token)).digest();
}
