// Production runtime defaults and the CLI-only test seam. Deploy env
// values for test seams are dropped and never reach the process libraries;
// tests pass these flags directly (scripts) or as entrypoint args (container).
import { DEFAULT_MAX_LINE, envPositiveInt, resolveMaxLine } from './validation.mjs';
import { TEST_SEAM_ENV_KEYS } from './seams.mjs';

export const DEFAULTS = Object.freeze({
  volumeRoot: '/config',
  versionFile: '/etc/dev-server-version',
  entrypoint: '/usr/local/bin/entrypoint.sh',
  toolchainFile: '/etc/dev-server-toolchain',
  sessionEnvFile: '/run/dev-server/env',
  sessionEnvState: '/run/dev-server/dev-env-state.json',
  hcRefreshLockFile: '/config/.dev-server/hc-refresh-v2.lock',
  statusFile: '/run/dev-server/settings-api-status.json',
  readTokenMirrorFile: '/run/dev-server/api-read-token',
  modelsDevUrl: 'https://models.dev/api.json',
  cacheTtlMs: 24 * 60 * 60 * 1000,
  cliTimeoutMs: 10000,
  modelsDevTimeoutMs: 15000,
  maxLine: DEFAULT_MAX_LINE,
  refreshTimeoutMs: 15000,
  refreshRetryMs: 2000,
  chainsProcRoot: '/proc',
  chainsCacheTtlMs: 10000,
  chainsHcTimeoutMs: 5000,
  host: '0.0.0.0',
  port: 7322,
});

const VALUE_FLAGS = Object.freeze({
  '--volume-root': ['volumeRoot', 'string'],
  '--version-file': ['versionFile', 'string'],
  '--entrypoint': ['entrypoint', 'string'],
  '--toolchain-file': ['toolchainFile', 'string'],
  '--session-env-file': ['sessionEnvFile', 'string'],
  '--session-env-state': ['sessionEnvState', 'string'],
  '--hc-refresh-lock-file': ['hcRefreshLockFile', 'string'],
  '--status-file': ['statusFile', 'string'],
  '--read-token-mirror-file': ['readTokenMirrorFile', 'string'],
  '--models-dev-url': ['modelsDevUrl', 'string'],
  '--cache-ttl-ms': ['cacheTtlMs', 'positiveInt'],
  '--cli-timeout-ms': ['cliTimeoutMs', 'positiveInt'],
  '--models-dev-timeout-ms': ['modelsDevTimeoutMs', 'positiveInt'],
  '--max-line': ['maxLine', 'positiveInt'],
  '--chains-proc-root': ['chainsProcRoot', 'string'],
  '--chains-cache-ttl-ms': ['chainsCacheTtlMs', 'positiveInt'],
  '--chains-hc-timeout-ms': ['chainsHcTimeoutMs', 'positiveInt'],
  '--hc-binary': ['hcBinary', 'string'],
  '--verify-env-file': ['verifyEnvFile', 'string'],
  '--verify-status-json': ['verifyStatusJson', 'string'],
  '--host': ['host', 'string'],
  '--port': ['port', 'port'],
});

function parseValue(flag, type, value) {
  if (value === undefined || value === '') throw new Error(`missing value for ${flag}`);
  if (type === 'string') return value;
  if (type === 'port') {
    if (!/^[0-9]+$/.test(value) || Number(value) > 65535) throw new Error('invalid --port');
    return Number(value);
  }
  if (!/^[0-9]+$/.test(value) || Number(value) <= 0) throw new Error(`invalid ${flag}`);
  return Number(value);
}

// Parses every settings API runtime flag once per entry. Production passes no
// flags; tests pass only what they override. Unknown flags are refused. When
// the deploy env is passed, the documented operator knobs resolve their
// values unless a CLI flag overrode them.
export function parseRuntimeOptions(argv = [], env) {
  const options = {
    ...DEFAULTS,
    maxLine: null,
    testHarness: false,
    hcBinary: null,
    verifyEnvFile: null,
    verifyStatusJson: null,
  };
  for (let i = 0; i < argv.length; i += 1) {
    let flag = argv[i];
    let inline;
    const eq = flag.indexOf('=');
    if (eq !== -1) {
      inline = flag.slice(eq + 1);
      flag = flag.slice(0, eq);
    }
    if (flag === '--test-harness') {
      if (inline !== undefined) throw new Error('--test-harness takes no value');
      options.testHarness = true;
      continue;
    }
    const def = VALUE_FLAGS[flag];
    if (!def) throw new Error(`unknown argument: ${flag}`);
    const [key, type] = def;
    let value = inline;
    if (value === undefined) {
      value = argv[i + 1];
      i += 1;
    }
    options[key] = parseValue(flag, type, value);
  }
  if (env !== undefined) {
    const source = env && typeof env === 'object' ? env : {};
    if (options.maxLine === null) options.maxLine = resolveMaxLine(source);
    options.refreshTimeoutMs = envPositiveInt(source, 'SETTINGS_API_HC_TIMEOUT_MS', DEFAULTS.refreshTimeoutMs);
    options.refreshRetryMs = envPositiveInt(source, 'SETTINGS_API_HC_RETRY_MS', DEFAULTS.refreshRetryMs);
  }
  return options;
}

function envString(env, name, fallback) {
  const value = env[name];
  return typeof value === 'string' && value !== '' ? value : fallback;
}

export function applyRuntimeOptions(options, overrides = {}) {
  const out = { ...options };
  for (const [key, value] of Object.entries(overrides ?? {})) {
    if (value !== undefined) out[key] = value;
  }
  return out;
}

// Resolves runtime options once for a public boundary called with a deploy
// env instead of entry flags. Explicit overrides win over the env knobs.
export function resolveRuntimeOptions(env = process.env, overrides = {}) {
  const source = env && typeof env === 'object' ? env : {};
  const options = {
    ...DEFAULTS,
    volumeRoot: envString(source, 'DEVSERVER_HOME', DEFAULTS.volumeRoot),
    versionFile: envString(source, 'DEVSERVER_VERSION_FILE', DEFAULTS.versionFile),
    entrypoint: envString(source, 'SETTINGS_API_ENTRYPOINT', DEFAULTS.entrypoint),
    sessionEnvFile: envString(source, 'SESSION_ENV_FILE', DEFAULTS.sessionEnvFile),
    sessionEnvState: envString(source, 'SESSION_ENV_STATE', DEFAULTS.sessionEnvState),
    hcRefreshLockFile: envString(source, 'HC_REFRESH_LOCK_FILE', DEFAULTS.hcRefreshLockFile),
    statusFile: envString(source, 'SETTINGS_API_STATUS_FILE', DEFAULTS.statusFile),
    modelsDevUrl: envString(source, 'SETTINGS_API_MODELS_DEV_URL', DEFAULTS.modelsDevUrl),
    cacheTtlMs: envPositiveInt(source, 'SETTINGS_API_CACHE_TTL_MS', DEFAULTS.cacheTtlMs),
    cliTimeoutMs: envPositiveInt(source, 'SETTINGS_API_CLI_TIMEOUT_MS', DEFAULTS.cliTimeoutMs),
    modelsDevTimeoutMs: envPositiveInt(source, 'SETTINGS_API_MODELS_DEV_TIMEOUT_MS', DEFAULTS.modelsDevTimeoutMs),
    maxLine: resolveMaxLine(source),
    refreshTimeoutMs: envPositiveInt(source, 'SETTINGS_API_HC_TIMEOUT_MS', DEFAULTS.refreshTimeoutMs),
    refreshRetryMs: envPositiveInt(source, 'SETTINGS_API_HC_RETRY_MS', DEFAULTS.refreshRetryMs),
    testHarness: source.DEV_ENV_SYNC_TEST_HARNESS === '1',
    hcBinary: envString(source, 'DEV_ENV_SYNC_HC', null),
    verifyEnvFile: envString(source, 'SESSION_ENV_HC_CORE_ENV_FILE', null),
    verifyStatusJson: envString(source, 'DEV_ENV_SYNC_HC_VERIFY_STATUS_JSON', null),
  };
  return applyRuntimeOptions(options, overrides);
}


// Removes deploy-env seam values while keeping deploy values for the modules
// and child processes that read them.
export function filterDeployEnv(env = process.env) {
  const source = env && typeof env === 'object' ? env : {};
  const seamKeys = new Set(TEST_SEAM_ENV_KEYS);
  const out = {};
  for (const [name, value] of Object.entries(source)) {
    if (!seamKeys.has(name)) out[name] = value;
  }
  return out;
}

// Process-boundary environment: filtered deploy env plus the option values
// spawned children (hc refresh driver, chains helpers) still read from env.
export function buildRuntimeEnv(env = process.env, options = {}) {
  const source = env && typeof env === 'object' ? env : {};
  const out = filterDeployEnv(source);
  const pick = (key) => (options[key] ?? DEFAULTS[key]);
  out.DEVSERVER_HOME = pick('volumeRoot');
  out.DEVSERVER_VERSION_FILE = pick('versionFile');
  out.SETTINGS_API_ENTRYPOINT = pick('entrypoint');
  out.DEV_SERVER_TOOLCHAIN = pick('toolchainFile');
  out.SESSION_ENV_FILE = pick('sessionEnvFile');
  out.SESSION_ENV_STATE = pick('sessionEnvState');
  out.HC_REFRESH_LOCK_FILE = pick('hcRefreshLockFile');
  out.SETTINGS_API_STATUS_FILE = pick('statusFile');
  out.SETTINGS_API_MODELS_DEV_URL = pick('modelsDevUrl');
  out.SETTINGS_API_CACHE_TTL_MS = String(pick('cacheTtlMs'));
  out.SETTINGS_API_CLI_TIMEOUT_MS = String(pick('cliTimeoutMs'));
  out.SETTINGS_API_MODELS_DEV_TIMEOUT_MS = String(pick('modelsDevTimeoutMs'));
  out.SESSION_ENV_MAX_LINE = String(options.maxLine ?? resolveMaxLine(source));
  if (options.testHarness) {
    out.DEV_ENV_SYNC_TEST_HARNESS = '1';
    if (options.hcBinary) out.DEV_ENV_SYNC_HC = options.hcBinary;
    if (options.verifyEnvFile) out.SESSION_ENV_HC_CORE_ENV_FILE = options.verifyEnvFile;
    if (options.verifyStatusJson) out.DEV_ENV_SYNC_HC_VERIFY_STATUS_JSON = options.verifyStatusJson;
  }
  return out;
}
