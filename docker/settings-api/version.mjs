// Version as shipped in the image: version file first, deploy env fallback.
import fs from 'node:fs';
import { DEFAULTS, resolveRuntimeOptions } from './runtime.mjs';

export function readVersion(env = process.env, options = resolveRuntimeOptions(env)) {
  const source = env && typeof env === 'object' ? env : {};
  const file = options.versionFile || DEFAULTS.versionFile;
  try {
    if (fs.existsSync(file)) {
      const value = fs.readFileSync(file, 'utf8').trim();
      if (value !== '') return value;
    }
  } catch {}
  const envValue = source.DEVSERVER_VERSION;
  if (typeof envValue === 'string' && envValue.trim() !== '') return envValue.trim();
  return 'unknown';
}
