// Version as shipped in the image: version file first, deploy env fallback.
import fs from 'node:fs';
import { DEFAULTS } from './runtime.mjs';

export function readVersion(env = process.env) {
  const file = env.DEVSERVER_VERSION_FILE || DEFAULTS.versionFile;
  try {
    if (fs.existsSync(file)) {
      const value = fs.readFileSync(file, 'utf8').trim();
      if (value !== '') return value;
    }
  } catch {}
  const envValue = env.DEVSERVER_VERSION;
  if (typeof envValue === 'string' && envValue.trim() !== '') return envValue.trim();
  return 'unknown';
}
