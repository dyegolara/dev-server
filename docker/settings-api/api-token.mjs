// API token resolution: deploy env wins, otherwise a generated root-only
// token file in the volume's API directory; SHA-256 digest for auth checks.
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { atomicWriteFile, ensureDir, ownRoot } from './atomic-write.mjs';
import { sanitizeReason } from './sanitize.mjs';
import { apiDirFor, volumeRoot } from './storage.mjs';

export const TOKEN_FILE = 'token';

export function tokenFilePath(root) {
  return path.join(apiDirFor(root), TOKEN_FILE);
}

export function resolveApiToken({ volumeRoot: root = volumeRoot(), env = process.env } = {}) {
  if (typeof env.DEVSERVER_API_TOKEN === 'string' && env.DEVSERVER_API_TOKEN !== '') {
    return env.DEVSERVER_API_TOKEN;
  }
  const file = tokenFilePath(root);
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
    throw new Error(`cannot read API token at ${file}: ${sanitizeReason(err)}`);
  }
  const token = randomBytes(32).toString('hex');
  atomicWriteFile(file, token, { mode: 0o600, dirMode: 0o700 });
  return token;
}

export function tokenDigest(token) {
  return createHash('sha256').update(String(token)).digest();
}
