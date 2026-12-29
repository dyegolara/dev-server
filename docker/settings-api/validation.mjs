// Session env value rules shared by the env writer, key API, PATCH and
// first-boot import. A value that cannot be encoded in the session env file
// must be refused everywhere, never written as a broken line.
export const DEFAULT_MAX_LINE = 8191;

export function envPositiveInt(env, name, fallback) {
  const raw = env ? env[name] : undefined;
  if (raw === undefined || raw === null || raw === '') return fallback;
  const parsed = Number.parseInt(String(raw), 10);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : fallback;
}

export function resolveMaxLine(env) {
  return envPositiveInt(env, 'SESSION_ENV_MAX_LINE', DEFAULT_MAX_LINE);
}

export function validateSessionEnvValue(name, value, maxLine = DEFAULT_MAX_LINE) {
  if (!name || String(name).includes('=')) return 'invalid name';
  if (typeof value !== 'string') return 'invalid value';
  if (/[\n\r]/.test(value)) return 'contains a line break';
  if (value.includes('#')) return 'contains #';
  if (value.endsWith('\\')) return 'trailing backslash';
  if (Buffer.byteLength(`${name}=${value}`) >= maxLine) return `line exceeds ${maxLine} bytes`;
  return null;
}
