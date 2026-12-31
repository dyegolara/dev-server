#!/usr/bin/env bash
# test-settings-catalog.sh - catalog, model list sources, caching and
# GET /v1/options.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
FIX="$(mktemp -d /tmp/test-settings-catalog.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

TOKEN='catalog-token-fixture-448'
SENSITIVE=("$TOKEN")

settings_test_cleanup_on_exit "$FIX"

export DEVSERVER_HOME="$FIX/volume-shell"
export HOME="$FIX/home"
export SESSION_ENV_FILE="$FIX/run/env"
export SETTINGS_API_STATUS_FILE="$FIX/run/status.json"
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT SETTINGS_API_MODELS_DEV_URL \
  SETTINGS_API_CACHE_TTL_MS SETTINGS_API_CLI_TIMEOUT_MS \
  SETTINGS_API_MODELS_DEV_TIMEOUT_MS 2>/dev/null || true

mkdir -p "$DEVSERVER_HOME" "$HOME" "$FIX/run" "$FIX/stub-state" "$FIX/bin" "$FIX/emptybin" "$FIX/unit"
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"
SYSTEM_PATH="/usr/bin:/bin"

# ---- fixture models.dev data -------------------------------------------------
cat > "$FIX/modelsdev.json" <<'JSON'
{
  "opencode-go": {
    "id": "opencode-go",
    "models": {
      "deepseek-v4.1-flash": {"id":"deepseek-v4.1-flash","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "glm-5.3": {"id":"glm-5.3","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "mimo-v2.6-pro": {"id":"mimo-v2.6-pro","reasoning":true,"reasoning_options":[]},
      "no-reasoning": {"id":"no-reasoning","reasoning":false,"reasoning_options":[{"type":"effort","values":["low"]}]},
      "empty-effort": {"id":"empty-effort","reasoning":true,"reasoning_options":[{"type":"effort","values":[]}]}
    }
  },
  "openrouter": {
    "id": "openrouter",
    "models": {
      "vendor/model-a": {"id":"vendor/model-a","reasoning":true,"reasoning_options":[{"type":"effort","values":["none","low","high"]},{"type":"toggle"}]}
    }
  },
  "openai": {
    "id": "openai",
    "models": {
      "gpt-fixture": {"id":"gpt-fixture","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]}
    }
  },
  "xai": {
    "id": "xai",
    "name": "SpaceXSI",
    "models": {
      "grok-4.7": {"id":"grok-4.7","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh"]}]},
      "grok-4.6": {"id":"grok-4.6","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high"]}]}
    }
  },
  "anthropic": {
    "id": "anthropic",
    "models": {
      "claude-sonnet-fixture": {"id":"claude-sonnet-fixture","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]}
    }
  },
  "github-copilot": {
    "id": "github-copilot",
    "models": {
      "copilot-fixture": {"id":"copilot-fixture","reasoning":true,"reasoning_options":[{"type":"effort","values":["none","minimal","low","medium","high","xhigh","max"]}]}
    }
  }
}
JSON

# ---- stub agent CLIs (no real account or network calls) ----------------------
cat > "$FIX/bin/opencode" <<EOF
#!/bin/sh
state="$FIX/stub-state"
printf 'opencode %s\n' "\$*" >> "\$state/cli.log"
mode="\$(cat "\$state/opencode.mode" 2>/dev/null || echo ok)"
case "\$mode" in
  ok) printf '%s\n' 'opencode/free-model' 'opencode-go/deepseek-v4.1-flash#fast' 'opencode-go/cli-model-b' 'openrouter/anthropic/cli-openrouter-model' ;;
  empty) printf '%s\n' 'opencode/free-model' ;;
  fail) echo 'fixture cli failure' >&2; exit 1 ;;
  hang) exec sleep 5 ;;
esac
EOF
cat > "$FIX/bin/pi" <<EOF
#!/bin/sh
state="$FIX/stub-state"
printf 'pi %s\n' "\$*" >> "\$state/cli.log"
mode="\$(cat "\$state/pi.mode" 2>/dev/null || echo ok)"
case "\$mode" in
  ok) printf '%s\n' 'provider  model  context  max-out  thinking  images' 'openrouter  model-a  200K  10K  yes  yes' 'openai  gpt-fixture  200K  10K  yes  yes' ;;
  none) printf '%s\n' 'No models available. Use /login ...' ;;
  fail) exit 2 ;;
esac
EOF
cat > "$FIX/bin/grok" <<EOF
#!/bin/sh
state="$FIX/stub-state"
printf 'grok %s\n' "\$*" >> "\$state/cli.log"
mode="\$(cat "\$state/grok.mode" 2>/dev/null || echo ok)"
case "\$mode" in
  ok) printf '%s\n' 'Available models:' '  * grok-4.7 (Grok 4.7)' '  * grok-4.6' ;;
  placeholder) printf '%s\n' 'You are not authenticated.' 'Default model: default' 'Available models:' '  * default (default)' ;;
  fail) exit 1 ;;
esac
EOF
chmod 755 "$FIX/bin/opencode" "$FIX/bin/pi" "$FIX/bin/grok"
# Non-executable file with an agent name must not count as installed.
printf '#!/bin/sh\nexit 0\n' > "$FIX/bin/codex"
chmod 644 "$FIX/bin/codex"
stub_mode() { printf '%s\n' "$2" > "$FIX/stub-state/$1.mode"; }
: > "$FIX/stub-state/cli.log"
stub_mode opencode ok
stub_mode pi none
stub_mode grok placeholder
# The empty fixture bin has no executables, so installed=false.

# ---- unit checks (direct catalog module, injected fetch) ---------------------
cat > "$FIX/unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
let pass = 0;
let fail = 0;

async function check(name, fn) {
  try {
    await fn();
    console.log(`PASS: ${name}`);
    pass += 1;
  } catch (err) {
    const message = String(err && err.message ? err.message : err).split('\n')[0];
    console.log(`FAIL: ${name} - ${message}`);
    fail += 1;
  }
}

let catalog;
let catalogParsers;
let catalogLists;
let catalogOptions;
let catalogValidation;
let storage;
try {
  catalog = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog.mjs')).href);
  catalogParsers = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-parsers.mjs')).href);
  catalogLists = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-lists.mjs')).href);
  catalogOptions = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-options.mjs')).href);
  catalogValidation = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-validation.mjs')).href);
  storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
} catch (err) {
  console.log(`FAIL: catalog module imports - ${String(err.message).split('\n')[0]}`);
  process.exit(1);
}

const fixture = JSON.parse(fs.readFileSync(path.join(fix, 'modelsdev.json'), 'utf8'));
const SYSTEM_PATH = '/usr/bin:/bin';

function freshRoot(name) {
  const root = path.join(fix, 'unit', name);
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, opened.problem || 'db open failed');
  return opened.db;
}

function makeFetch() {
  const state = { mode: 'ok', data: fixture, lastUrl: null };
  let calls = 0;
  async function fetchFn(url) {
    calls += 1;
    state.lastUrl = url;
    if (state.mode === 'throw') throw new Error('fixture network down');
    if (state.mode === 'http503') return { ok: false, status: 503, json: async () => ({}) };
    if (state.mode === 'badjson') return { ok: true, status: 200, json: async () => { throw new SyntaxError('bad json'); } };
    if (state.mode === 'array') return { ok: true, status: 200, json: async () => [] };
    return { ok: true, status: 200, json: async () => state.data };
  }
  return { fetchFn, state, calls: () => calls };
}

const opencodeScript = `
state="__STATE__"
printf 'opencode %s\\n' "$*" >> "$state/cli.log"
mode="$(cat "$state/opencode.mode" 2>/dev/null || echo ok)"
case "$mode" in
  ok) printf '%s\\n' 'opencode/free-model' 'opencode-go/deepseek-v4.1-flash#fast' 'opencode-go/cli-model-b' 'openrouter/anthropic/cli-openrouter-model' ;;
  empty) printf '%s\\n' 'opencode/free-model' ;;
  fail) echo 'fixture cli failure' >&2; exit 1 ;;
  hang) exec sleep 5 ;;
esac
`;
const piScript = `
state="__STATE__"
printf 'pi %s\\n' "$*" >> "$state/cli.log"
mode="$(cat "$state/pi.mode" 2>/dev/null || echo ok)"
case "$mode" in
  ok) printf '%s\\n' 'provider  model  context  max-out  thinking  images' 'openrouter  model-a  200K  10K  yes  yes' 'openai  gpt-fixture  200K  10K  yes  yes' ;;
  none) printf '%s\\n' 'No models available. Use /login ...' ;;
  fail) exit 2 ;;
esac
`;
const grokScript = `
state="__STATE__"
printf 'grok %s\\n' "$*" >> "$state/cli.log"
mode="$(cat "$state/grok.mode" 2>/dev/null || echo ok)"
case "$mode" in
  ok) printf '%s\\n' 'Available models:' '  * grok-4.7 (Grok 4.7)' '  * grok-4.6' ;;
  placeholder) printf '%s\\n' 'You are not authenticated.' 'Default model: default' 'Available models:' '  * default (default)' ;;
  fail) exit 1 ;;
esac
`;
const accountScript = `
state="__STATE__"
printf 'opencode %s\\n' "$*" >> "$state/cli.log"
env | sed -n 's/^\\(DEVSERVER_[A-Za-z0-9_]*\\)=.*/\\1/p' > "$state/devserver-env.log"
printf 'HOME=%s\\nUSER=%s\\nPATH=%s\\n' "$HOME" "$USER" "$PATH" > "$state/child-env.log"
if [ -f "$HOME/.catalog-account" ]; then
  printf '%s\\n' 'opencode-go/account-model'
else
  echo 'fixture account missing' >&2
  exit 1
fi
`;

function stubEnv(name, scripts) {
  const base = path.join(fix, 'unit-homes', name);
  const home = path.join(base, 'home');
  const state = path.join(base, 'state');
  const emptyBin = path.join(base, 'emptybin');
  fs.rmSync(base, { recursive: true, force: true });
  fs.mkdirSync(path.join(home, '.local', 'bin'), { recursive: true });
  fs.mkdirSync(path.join(home, '.grok', 'bin'), { recursive: true });
  fs.mkdirSync(state, { recursive: true });
  fs.mkdirSync(emptyBin, { recursive: true });
  fs.writeFileSync(path.join(state, 'cli.log'), '');
  for (const [agent, script] of Object.entries(scripts)) {
    const dir = agent === 'grok' ? path.join(home, '.grok', 'bin') : path.join(home, '.local', 'bin');
    const file = path.join(dir, agent);
    fs.writeFileSync(file, `#!/bin/sh\n${script.replaceAll('__STATE__', state)}`);
    fs.chmodSync(file, 0o755);
  }
  return {
    env: {
      DEVSERVER_HOME: home,
      DEVSERVER_USER: 'fixture-user',
      PATH: `${emptyBin}${path.delimiter}${SYSTEM_PATH}`,
    },
    state,
    home,
    base,
  };
}
function setMode(state, agent, mode) {
  fs.writeFileSync(path.join(state, `${agent}.mode`), `${mode}\n`);
}
function cliLog(state) {
  return fs.readFileSync(path.join(state, 'cli.log'), 'utf8').split('\n').filter(Boolean);
}

await check('catalog split modules exist and dead test-only exports are removed', () => {
  assert.equal(Object.hasOwn(catalog, 'findCatalogModel'), false);
  assert.equal(Object.hasOwn(catalog, 'effortSupportFromCatalog'), false);
  assert.equal(Object.hasOwn(catalog, 'detectInstalled'), false);
  assert.equal(Object.hasOwn(catalogLists, 'DEFAULT_MODELS_DEV_URL'), false);
  assert.equal(Object.hasOwn(catalogLists, 'DEFAULT_CACHE_TTL_MS'), false);
  assert.equal(Object.hasOwn(catalogLists, 'DEFAULT_CLI_TIMEOUT_MS'), false);
  assert.equal(Object.hasOwn(catalogLists, 'DEFAULT_MODELS_DEV_TIMEOUT_MS'), false);
  assert.equal(Object.hasOwn(catalogLists, 'MODELS_DEV_PROVIDER_MAP'), false);
  assert.equal(Object.hasOwn(catalogLists, 'extractModelsDevProviders'), false);
  assert.equal(Object.hasOwn(catalogLists, 'applyCatalogCacheOps'), false);
  assert.equal(Object.hasOwn(catalogLists, 'cliProviderKey'), false);
  assert.equal(typeof catalogLists.loadCatalog, 'function');
  assert.equal(typeof catalogValidation.validateEffort, 'function');
  assert.equal(typeof catalogValidation.validateMode, 'function');
  assert.equal(typeof catalogOptions.optionsResponse, 'function');
  assert.equal(typeof catalogParsers.parseOpencodeModels, 'function');
});

await check('catalog exports stages, slot positions, providers and confirmed pairs', () => {
  assert.deepEqual([...catalog.STAGES], ['GRILL', 'DEV_FLOW', 'IMPLEMENT_SPEC', 'CODE_REVIEW_LOOP', 'CREATE_PR', 'BABYSIT_PR']);
  assert.deepEqual([...catalog.SLOT_POSITIONS], ['primary', 'fallback_1', 'fallback_2']);
  assert.deepEqual([...catalog.PROVIDERS], ['openrouter', 'opencode-go', 'openai', 'xai', 'anthropic', 'copilot', 'nousresearch/portal']);
  const expected = {
    opencode: ['opencode-go', 'openrouter'],
    pi: ['openrouter', 'opencode-go'],
    codex: ['openai'],
    'grok-build': ['xai'],
    'claude-code': ['anthropic'],
    copilot: ['copilot'],
    hermes: ['nousresearch/portal'],
  };
  const favored = {
    opencode: 'opencode-go',
    pi: 'openrouter',
    codex: 'openai',
    'grok-build': 'xai',
    'claude-code': 'anthropic',
    copilot: 'copilot',
    hermes: 'nousresearch/portal',
  };
  assert.deepEqual(catalog.AGENT_DEFS.map((def) => def.id), Object.keys(expected));
  for (const def of catalog.AGENT_DEFS) {
    assert.deepEqual([...def.providers], expected[def.id]);
    assert.equal(def.favoredProvider, favored[def.id]);
  }
  assert.ok(catalog.getAgentDefinition('codex').efforts.includes('ultra'));
  assert.deepEqual([...catalog.getAgentDefinition('hermes').efforts], []);
});

await check('opencode models parser handles provider/model, nested ids and #variants', () => {
  const map = catalogParsers.parseOpencodeModels([
    'opencode/free',
    'opencode-go/deepseek-v4.1-flash#fast',
    'openrouter/anthropic/claude-x',
    'noise line',
    'opencode-go/deepseek-v4.1-flash#low',
    'opencode-go/plain-variant#low',
    '',
  ].join('\n'));
  assert.deepEqual(map['opencode-go'], ['deepseek-v4.1-flash', 'deepseek-v4.1-flash-fast', 'plain-variant']);
  assert.equal(map['opencode-go'].some((id) => id.includes('#')), false);
  assert.deepEqual(map.openrouter, ['anthropic/claude-x']);
});

await check('pi list parser reads table columns and ignores the no-model placeholder', () => {
  const map = catalogParsers.parsePiModels([
    'provider  model  context  max-out  thinking  images',
    '----------  -----  -------  -------  --------  ------',
    'openrouter  vendor/model-a  200K  10K  yes  yes',
    'openai  gpt-fixture  200K  10K  yes  yes',
    '',
  ].join('\n'));
  assert.deepEqual(map.openrouter, ['vendor/model-a']);
  assert.deepEqual(map.openai, ['gpt-fixture']);
  assert.deepEqual(catalogParsers.parsePiModels('No models available. Use /login ...\n'), {});
});

await check('grok parser reads ids and treats unauthenticated default placeholder as empty', () => {
  assert.deepEqual(
    catalogParsers.parseGrokModels('You are not authenticated.\nDefault model: default\nAvailable models:\n  * default (default)\n'),
    []
  );
  assert.deepEqual(
    catalogParsers.parseGrokModels('Available models:\n  * grok-4.7 (Grok 4.7)\n  * grok-4.6\n'),
    ['grok-4.6', 'grok-4.7']
  );
});

await check('installed detection uses the dev user home PATH', async () => {
  const base = path.join(fix, 'unit-homes', 'detect');
  const home = path.join(base, 'home');
  const emptyBin = path.join(base, 'emptybin');
  const baseBin = path.join(base, 'basebin');
  fs.rmSync(base, { recursive: true, force: true });
  fs.mkdirSync(path.join(home, '.local', 'bin'), { recursive: true });
  fs.mkdirSync(path.join(home, '.grok', 'bin'), { recursive: true });
  fs.mkdirSync(emptyBin, { recursive: true });
  fs.mkdirSync(baseBin, { recursive: true });
  const write = (file, mode) => {
    fs.writeFileSync(file, '#!/bin/sh\nexit 0\n');
    fs.chmodSync(file, mode);
  };
  write(path.join(home, '.local', 'bin', 'opencode'), 0o755);
  write(path.join(home, '.grok', 'bin', 'grok'), 0o755);
  write(path.join(home, '.local', 'bin', 'pi'), 0o644);
  write(path.join(baseBin, 'copilot'), 0o755);
  const db = freshRoot('detect-installed');
  try {
    const loaded = await catalogLists.loadCatalog({
      db,
      env: { DEVSERVER_HOME: home, PATH: `${emptyBin}${path.delimiter}${baseBin}` },
      fetchFn: async () => ({ ok: true, status: 200, json: async () => ({}) }),
    });
    const installed = Object.fromEntries(loaded.agents.map((agent) => [agent.id, agent.installed]));
    assert.equal(installed.opencode, true);
    assert.equal(installed['grok-build'], true);
    assert.equal(installed.copilot, true);
    assert.equal(installed.pi, false);
    assert.equal(installed.codex, false);
    assert.equal(installed.hermes, false);
  } finally {
    db.close();
  }
});

await check('agent CLI list runs with the dev user HOME, USER and PATH and strips DEVSERVER_* env', async () => {
  const db = freshRoot('cli-account');
  try {
    const stub = stubEnv('cli-account', { opencode: accountScript });
    fs.writeFileSync(path.join(stub.home, '.catalog-account'), 'fixture account\n');
    const f = makeFetch();
    const env = {
      ...stub.env,
      DEVSERVER_USER: 'account-fixture',
      DEVSERVER_API_TOKEN: 'fake-api-token-fixture-458',
      DEVSERVER_DASHBOARD_TOKEN: 'fake-dashboard-token-fixture-458',
      DEVSERVER_DASHBOARD_URL: 'http://dashboard.fixture.invalid',
      DEVSERVER_STALE_DEPLOY: 'stale-fixture-458',
    };
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date('2026-12-24T12:00:00.000Z'),
      fetchFn: f.fetchFn,
    });
    const oc = loaded.agents.find((agent) => agent.id === 'opencode');
    assert.equal(oc.installed, true);
    const og = oc.providers.find((provider) => provider.id === 'opencode-go');
    assert.equal(og.source, 'agent-cli');
    assert.deepEqual(og.models.map((m) => m.id), ['account-model']);
    const childEnv = Object.fromEntries(
      fs.readFileSync(path.join(stub.state, 'child-env.log'), 'utf8')
        .split('\n')
        .filter(Boolean)
        .map((line) => {
          const idx = line.indexOf('=');
          return [line.slice(0, idx), line.slice(idx + 1)];
        })
    );
    assert.equal(childEnv.HOME, stub.home);
    assert.equal(childEnv.USER, 'account-fixture');
    assert.equal(
      childEnv.PATH,
      [path.join(stub.home, '.local', 'bin'), path.join(stub.home, '.grok', 'bin'), ...env.PATH.split(':')].join(':')
    );
    assert.equal(fs.readFileSync(path.join(stub.state, 'devserver-env.log'), 'utf8').trim(), '');
  } finally {
    db.close();
  }
});

await check('models.dev fallback builds options shape, mapping, efforts and tri-state', async () => {
  const db = freshRoot('modelsdev');
  try {
    const f = makeFetch();
    const now = new Date('2026-12-24T12:00:00.000Z');
    const emptyBin = path.join(fix, 'unit-bins', 'nonexistent-bin');
    const env = { PATH: emptyBin, SETTINGS_API_MODELS_DEV_URL: 'http://fixture.local/api.json' };
    const loaded = await catalogLists.loadCatalog({ db, env, now, fetchFn: f.fetchFn });
    assert.equal(f.calls(), 1);
    assert.equal(f.state.lastUrl, 'http://fixture.local/api.json');
    assert.deepEqual([...loaded.stages], catalog.STAGES);
    assert.deepEqual([...loaded.slotPositions], catalog.SLOT_POSITIONS);
    const byAgent = Object.fromEntries(loaded.agents.map((agent) => [agent.id, agent]));
    assert.equal(byAgent.opencode.installed, false);
    assert.equal(byAgent.opencode.favoredProvider, 'opencode-go');
    const provider = (agent, id) => byAgent[agent].providers.find((p) => p.id === id);
    const model = (agent, providerId, modelId) => provider(agent, providerId).models.find((m) => m.id === modelId);

    const og = provider('opencode', 'opencode-go');
    assert.equal(og.source, 'models.dev');
    assert.equal(og.date, now.toISOString());
    assert.equal(og.problem, null);
    assert.deepEqual(model('opencode', 'opencode-go', 'deepseek-v4.1-flash').efforts, ['low', 'high', 'max']);
    assert.equal(model('opencode', 'opencode-go', 'deepseek-v4.1-flash').effortSupport.state, 'supported');
    assert.deepEqual(model('opencode', 'openrouter', 'vendor/model-a').efforts, ['none', 'low', 'high']);
    assert.deepEqual(model('pi', 'openrouter', 'vendor/model-a').efforts, ['off', 'low', 'high']);
    assert.deepEqual(model('opencode', 'opencode-go', 'mimo-v2.6-pro').efforts, []);
    assert.equal(model('opencode', 'opencode-go', 'mimo-v2.6-pro').effortSupport.state, 'unknown');
    assert.equal(model('opencode', 'opencode-go', 'no-reasoning').effortSupport.state, 'unsupported');
    assert.equal(model('opencode', 'opencode-go', 'empty-effort').effortSupport.state, 'unsupported');
    assert.deepEqual(
      model('copilot', 'copilot', 'copilot-fixture').efforts,
      ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']
    );
    assert.deepEqual(model('codex', 'openai', 'gpt-fixture').efforts, ['low', 'medium', 'high', 'xhigh', 'max']);
    assert.deepEqual(
      model('claude-code', 'anthropic', 'claude-sonnet-fixture').efforts,
      ['low', 'medium', 'high', 'xhigh', 'max']
    );
    const hermes = provider('hermes', 'nousresearch/portal');
    assert.deepEqual(hermes.models, []);
    assert.equal(hermes.source, 'none');
    assert.equal(hermes.date, null);
    assert.match(hermes.problem, /no models\.dev provider for nousresearch\/portal/i);

    const options = catalogOptions.optionsResponse(loaded);
    assert.deepEqual(Object.keys(options).sort(), ['agents', 'slotPositions', 'stages']);
    const optCodex = options.agents.find((agent) => agent.id === 'codex');
    assert.deepEqual(Object.keys(optCodex).sort(), ['favoredProvider', 'id', 'installed', 'providers']);
    const optProvider = optCodex.providers[0];
    assert.deepEqual(Object.keys(optProvider).sort(), ['date', 'id', 'models', 'problem', 'source']);
    assert.deepEqual(Object.keys(optProvider.models[0]).sort(), ['efforts', 'id', 'modes']);
    assert.equal(JSON.stringify(options).includes('effortSupport'), false);
    const optClaudeModel = options.agents.find((agent) => agent.id === 'claude-code')
      .providers[0].models.find((m) => m.id === 'claude-sonnet-fixture');
    assert.deepEqual(optClaudeModel.modes, [
      { id: 'ultracode', source: 'docs', date: '2026-12-24', problem: null },
    ]);

    const rows = db.prepare('SELECT cache_key, source, problem FROM catalog_cache ORDER BY cache_key').all();
    assert.ok(rows.some((row) => row.cache_key === 'modelsdev' && row.source === 'models.dev' && row.problem === null));
    assert.ok(rows.some((row) => row.cache_key === 'list:opencode:opencode-go' && row.source === 'models.dev' && row.problem === null));

    assert.equal(catalogValidation.agentEffortState('pi', 'off'), 'supported');
    assert.equal(catalogValidation.agentEffortState('claude-code', 'none'), 'unsupported');
    assert.equal(catalogValidation.agentEffortState('hermes', 'high'), 'unsupported');
    assert.equal(catalogValidation.agentEffortState('unknown', 'high'), 'unknown');
    assert.equal(catalog.canonicalEffortKey(' HIGH '), 'high');
    assert.equal(catalog.canonicalEffortKey('OFF'), 'none');
    assert.equal(catalog.canonicalEffortForAgent('opencode', 'OFF'), 'none');
    assert.equal(catalog.canonicalEffortForAgent('opencode', 'HIGH'), 'high');
    assert.equal(catalog.canonicalEffortForAgent('pi', 'OFF'), 'off');
    assert.equal(catalog.canonicalEffortForAgent('pi', 'NONE'), 'off');
    assert.equal(catalog.canonicalEffortForAgent('mystery-agent', 'OFF'), 'none');
    const catalogModel = (agent, provider, model) =>
      catalogValidation.findCatalogEntry(loaded, agent, provider).models.find((m) => m.id === model);
    assert.equal(catalogModel('opencode', 'opencode-go', 'mimo-v2.6-pro').effortSupport.state, 'unknown');
    assert.equal(catalogModel('opencode', 'opencode-go', 'deepseek-v4.1-flash').effortSupport.state, 'supported');
    assert.equal(catalog.agentSupportsProvider('opencode', 'openrouter'), true);
    assert.equal(catalog.agentSupportsProvider('codex', 'openrouter'), false);
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', effort: 'high' }),
      { state: 'supported', source: 'model' }
    );
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', effort: 'low' }),
      { state: 'supported', source: 'model' }
    );
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', effort: 'none' }),
      { state: 'unsupported', source: 'model' }
    );
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'opencode', provider: 'opencode-go', model: 'mimo-v2.6-pro', effort: 'high' }),
      { state: 'unknown', source: 'model' }
    );
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'claude-code', provider: 'anthropic', model: 'claude-sonnet-fixture', effort: 'none' }),
      { state: 'unsupported', source: 'agent' }
    );
    assert.deepEqual(
      catalogValidation.validateEffort(loaded, { agent: 'pi', provider: 'openrouter', model: 'vendor/model-a', effort: 'off' }),
      { state: 'supported', source: 'model' }
    );
    assert.ok(catalogValidation.findCatalogEntry(loaded, 'codex', 'openai'));
    assert.equal(
      catalogValidation.findCatalogEntry(loaded, 'codex', 'openai').models.find((m) => m.id === 'gpt-fixture').id,
      'gpt-fixture'
    );
  } finally {
    db.close();
  }
});

await check('lists cache by TTL and refresh=true forces a refetch', async () => {
  const db = freshRoot('cache');
  try {
    const f = makeFetch();
    const env = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin') };
    const t0 = new Date('2026-12-24T12:00:00.000Z');
    await catalogLists.loadCatalog({ db, env, now: t0, fetchFn: f.fetchFn });
    assert.equal(f.calls(), 1);
    await catalogLists.loadCatalog({ db, env, now: new Date(t0.getTime() + 1000), fetchFn: f.fetchFn });
    assert.equal(f.calls(), 1);
    await catalogLists.loadCatalog({ db, env, now: new Date(t0.getTime() + 2000), refresh: true, fetchFn: f.fetchFn });
    assert.equal(f.calls(), 2);
    const tExpired = new Date(t0.getTime() + 24 * 60 * 60 * 1000 + 5000);
    await catalogLists.loadCatalog({ db, env, now: tExpired, fetchFn: f.fetchFn });
    assert.equal(f.calls(), 3);

    const db2 = freshRoot('cache-ttl');
    try {
      const f2 = makeFetch();
      const env2 = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin'), SETTINGS_API_CACHE_TTL_MS: '1000' };
      const base = new Date('2026-12-24T12:00:00.000Z');
      await catalogLists.loadCatalog({ db: db2, env: env2, now: base, fetchFn: f2.fetchFn });
      await catalogLists.loadCatalog({ db: db2, env: env2, now: new Date(base.getTime() + 500), fetchFn: f2.fetchFn });
      assert.equal(f2.calls(), 1);
      await catalogLists.loadCatalog({ db: db2, env: env2, now: new Date(base.getTime() + 1500), fetchFn: f2.fetchFn });
      assert.equal(f2.calls(), 2);
    } finally {
      db2.close();
    }
  } finally {
    db.close();
  }
});

await check('failed models.dev refresh serves last list with source, date and problem', async () => {
  const db = freshRoot('failure');
  try {
    const f = makeFetch();
    const env = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin') };
    const t0 = new Date('2026-12-24T12:00:00.000Z');
    await catalogLists.loadCatalog({ db, env, now: t0, fetchFn: f.fetchFn });
    f.state.mode = 'throw';
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date(t0.getTime() + 60000),
      refresh: true,
      fetchFn: f.fetchFn,
    });
    assert.equal(f.calls(), 2);
    const codex = loaded.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.equal(codex.source, 'models.dev');
    assert.equal(codex.date, t0.toISOString());
    assert.match(codex.problem, /models\.dev unreachable: fixture network down/);
    assert.ok(codex.models.some((m) => m.id === 'gpt-fixture'));

    const loaded2 = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date(t0.getTime() + 61000),
      fetchFn: f.fetchFn,
    });
    assert.equal(f.calls(), 2);
    const codex2 = loaded2.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.equal(codex2.date, t0.toISOString());
    assert.match(codex2.problem, /models\.dev unreachable/);
  } finally {
    db.close();
  }
});

await check('unreachable models.dev with no cache still answers options with problems', async () => {
  const db = freshRoot('unreachable');
  try {
    const f = makeFetch();
    f.state.mode = 'throw';
    const env = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin') };
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date('2026-12-24T12:00:00.000Z'),
      fetchFn: f.fetchFn,
    });
    const codex = loaded.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.deepEqual(codex.models, []);
    assert.equal(codex.source, 'models.dev');
    assert.equal(codex.date, null);
    assert.match(codex.problem, /models\.dev unreachable/);
    const hermes = loaded.agents.find((agent) => agent.id === 'hermes').providers[0];
    assert.equal(hermes.source, 'none');
    assert.match(hermes.problem, /no models\.dev provider/);
    assert.equal(catalogOptions.optionsResponse(loaded).agents.length, 7);
  } finally {
    db.close();
  }
});

await check('models.dev HTTP and parse failures become sanitized problems', async () => {
  for (const [mode, pattern] of [
    ['http503', /models\.dev request failed with HTTP 503/],
    ['badjson', /models\.dev response is not valid JSON/],
    ['array', /models\.dev response has unexpected shape/],
  ]) {
    const db = freshRoot(`devfail-${mode}`);
    try {
      const f = makeFetch();
      f.state.mode = mode;
      const env = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin') };
      const loaded = await catalogLists.loadCatalog({
        db,
        env,
        now: new Date('2026-12-24T12:00:00.000Z'),
        fetchFn: f.fetchFn,
      });
      const codex = loaded.agents.find((agent) => agent.id === 'codex').providers[0];
      assert.equal(codex.date, null);
      assert.match(codex.problem, pattern);
    } finally {
      db.close();
    }
  }
});

await check('missing provider in a successful models.dev snapshot reports a problem', async () => {
  const db = freshRoot('missing-provider');
  try {
    const f = makeFetch();
    const data = JSON.parse(JSON.stringify(fixture));
    delete data.openai;
    f.state.data = data;
    const env = { PATH: path.join(fix, 'unit-bins', 'nonexistent-bin') };
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date('2026-12-24T12:00:00.000Z'),
      fetchFn: f.fetchFn,
    });
    const codex = loaded.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.equal(codex.source, 'models.dev');
    assert.equal(codex.date, null);
    assert.match(codex.problem, /models\.dev has no provider data for openai/);
    assert.deepEqual(codex.models, []);
  } finally {
    db.close();
  }
});

await check('agent CLI list is used for its provider and cached in the DB', async () => {
  const db = freshRoot('cli-opencode');
  try {
    const stub = stubEnv('cli-opencode', { opencode: opencodeScript });
    setMode(stub.state, 'opencode', 'ok');
    const f = makeFetch();
    const env = { ...stub.env };
    const t0 = new Date('2026-12-24T12:00:00.000Z');
    const loaded = await catalogLists.loadCatalog({ db, env, now: t0, fetchFn: f.fetchFn });
    const oc = loaded.agents.find((agent) => agent.id === 'opencode');
    assert.equal(oc.installed, true);
    const og = oc.providers.find((provider) => provider.id === 'opencode-go');
    assert.equal(og.source, 'agent-cli');
    assert.equal(og.date, t0.toISOString());
    assert.equal(og.problem, null);
    assert.deepEqual(og.models.map((m) => m.id), ['cli-model-b', 'deepseek-v4.1-flash', 'deepseek-v4.1-flash-fast']);
    assert.equal(og.models[0].efforts.length, 0);
    assert.equal(og.models[0].effortSupport.state, 'unknown');
    assert.deepEqual(og.models[1].efforts, ['low', 'high', 'max']);
    assert.equal(og.models[1].effortSupport.state, 'supported');
    assert.deepEqual(og.models[1].modes, [
      { id: 'fast', source: 'agent-cli', date: t0.toISOString(), problem: null },
    ]);
    assert.deepEqual(og.models[2].modes, []);
    const or = oc.providers.find((provider) => provider.id === 'openrouter');
    assert.equal(or.source, 'agent-cli');
    assert.deepEqual(or.models.map((m) => m.id), ['anthropic/cli-openrouter-model']);
    assert.equal(f.calls(), 1);
    assert.equal(cliLog(stub.state).filter((line) => line.startsWith('opencode ')).length, 1);

    await catalogLists.loadCatalog({ db, env, now: new Date(t0.getTime() + 1000), fetchFn: f.fetchFn });
    assert.equal(cliLog(stub.state).filter((line) => line.startsWith('opencode ')).length, 1);
    assert.equal(f.calls(), 1);
  } finally {
    db.close();
  }
});

await check('failed or empty CLI counts as no list, falls back to models.dev and refresh retries CLI', async () => {
  const db = freshRoot('cli-fallback');
  try {
    const stub = stubEnv('cli-fallback', { pi: piScript, grok: grokScript });
    setMode(stub.state, 'pi', 'none');
    setMode(stub.state, 'grok', 'placeholder');
    const f = makeFetch();
    const env = { ...stub.env };
    const t0 = new Date('2026-12-24T12:00:00.000Z');
    const loaded = await catalogLists.loadCatalog({ db, env, now: t0, fetchFn: f.fetchFn });
    const piOr = loaded.agents.find((agent) => agent.id === 'pi').providers.find((p) => p.id === 'openrouter');
    assert.equal(piOr.source, 'models.dev');
    assert.deepEqual(piOr.models.map((m) => m.id), ['vendor/model-a']);
    const grok = loaded.agents.find((agent) => agent.id === 'grok-build').providers[0];
    assert.equal(grok.source, 'models.dev');
    assert.ok(grok.models.some((m) => m.id === 'grok-4.7'));
    assert.equal(cliLog(stub.state).filter((line) => line.startsWith('pi ')).length, 1);
    assert.equal(cliLog(stub.state).filter((line) => line.startsWith('grok ')).length, 1);

    await catalogLists.loadCatalog({ db, env, now: new Date(t0.getTime() + 1000), fetchFn: f.fetchFn });
    assert.equal(cliLog(stub.state).filter((line) => line.startsWith('pi ')).length, 1);

    setMode(stub.state, 'grok', 'ok');
    const t1 = new Date(t0.getTime() + 2000);
    const refreshed = await catalogLists.loadCatalog({ db, env, now: t1, refresh: true, fetchFn: f.fetchFn });
    const grok2 = refreshed.agents.find((agent) => agent.id === 'grok-build').providers[0];
    assert.equal(grok2.source, 'agent-cli');
    assert.equal(grok2.date, t1.toISOString());
    assert.deepEqual(grok2.models.map((m) => m.id), ['grok-4.6', 'grok-4.7']);
  } finally {
    db.close();
  }
});

await check('CLI timeout falls back to models.dev without hanging', async () => {
  const db = freshRoot('cli-timeout');
  try {
    const stub = stubEnv('cli-timeout', { opencode: opencodeScript });
    setMode(stub.state, 'opencode', 'hang');
    const f = makeFetch();
    const env = { ...stub.env, SETTINGS_API_CLI_TIMEOUT_MS: '100' };
    const started = Date.now();
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date('2026-12-24T12:00:00.000Z'),
      fetchFn: f.fetchFn,
    });
    const elapsed = Date.now() - started;
    assert.ok(elapsed < 3000, `elapsed ${elapsed}ms`);
    const og = loaded.agents.find((agent) => agent.id === 'opencode').providers.find((p) => p.id === 'opencode-go');
    assert.equal(og.source, 'models.dev');
    assert.ok(og.models.some((m) => m.id === 'deepseek-v4.1-flash'));
  } finally {
    db.close();
  }
});

await check('failed CLI and models.dev refresh serves the last list with a combined problem', async () => {
  const db = freshRoot('cli-last-list');
  try {
    const stub = stubEnv('cli-last-list', { opencode: opencodeScript });
    setMode(stub.state, 'opencode', 'ok');
    const f = makeFetch();
    const env = { ...stub.env };
    const t0 = new Date('2026-12-24T12:00:00.000Z');
    await catalogLists.loadCatalog({ db, env, now: t0, fetchFn: f.fetchFn });
    setMode(stub.state, 'opencode', 'fail');
    f.state.mode = 'throw';
    const loaded = await catalogLists.loadCatalog({
      db,
      env,
      now: new Date(t0.getTime() + 60000),
      refresh: true,
      fetchFn: f.fetchFn,
    });
    const og = loaded.agents.find((agent) => agent.id === 'opencode').providers.find((p) => p.id === 'opencode-go');
    assert.equal(og.source, 'agent-cli');
    assert.equal(og.date, t0.toISOString());
    assert.match(og.problem, /opencode models --standalone exited with status 1/);
    assert.match(og.problem, /models\.dev unreachable/);
    assert.deepEqual(og.models.map((m) => m.id), ['cli-model-b', 'deepseek-v4.1-flash', 'deepseek-v4.1-flash-fast']);
  } finally {
    db.close();
  }
});

process.exitCode = fail ? 1 : 0;
NODE

UNIT_LOG="$FIX/unit.log"
node "$FIX/unit.mjs" "$DIR" "$FIX" >"$UNIT_LOG" 2>&1
unit_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    *) printf '%s\n' "$line" ;;
  esac
done < "$UNIT_LOG"
if [ "$unit_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT_LOG"; then
  bad "unit test program exited $unit_rc"
fi

# ---- local models.dev fixture HTTP server -----------------------------------
cat > "$FIX/modelsdev-server.mjs" <<'NODE'
import fs from 'node:fs';
import http from 'node:http';

const [fixturePath, modePath, logPath] = process.argv.slice(2);
const server = http.createServer((req, res) => {
  fs.appendFileSync(logPath, `${req.method} ${req.url}\n`);
  let mode = 'ok';
  try {
    mode = fs.readFileSync(modePath, 'utf8').trim();
  } catch {}
  if (mode === 'fail') {
    res.writeHead(500, { 'content-type': 'application/json' });
    res.end('{"error":"fixture"}');
    return;
  }
  if (mode === 'badjson') {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end('{not json');
    return;
  }
  let body;
  try {
    body = fs.readFileSync(fixturePath, 'utf8');
  } catch {
    res.writeHead(500);
    res.end();
    return;
  }
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(body);
});
server.listen(0, '127.0.0.1', () => {
  const addr = server.address();
  console.log(`LISTENING ${addr.port}`);
});
NODE

FIXTURE_PID=""
MODELS_PORT=""
start_fixture() {
  : > "$FIX/modelsdev-requests.log"
  printf 'ok\n' > "$FIX/modelsdev-mode"
  "$NODE_BIN" "$FIX/modelsdev-server.mjs" "$FIX/modelsdev.json" \
    "$FIX/modelsdev-mode" "$FIX/modelsdev-requests.log" >"$FIX/modelsdev-server.log" 2>&1 &
  FIXTURE_PID=$!
  settings_test_track_pid "$FIXTURE_PID"
  MODELS_PORT=""
  local n=0
  while [ "$n" -lt 100 ]; do
    MODELS_PORT="$(sed -n 's/^LISTENING \([0-9][0-9]*\)$/\1/p' "$FIX/modelsdev-server.log" | tail -1)"
    [ -n "$MODELS_PORT" ] && return 0
    kill -0 "$FIXTURE_PID" 2>/dev/null || return 1
    sleep 0.05
    n=$((n+1))
  done
  return 1
}

fixture_requests() { wc -l < "$FIX/modelsdev-requests.log" | tr -d ' '; }
cli_count() { grep -c "^$1 " "$FIX/stub-state/cli.log" 2>/dev/null || true; }

# ---- API server helpers -------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_api() { # <root> <log> <path-env> <models-url> [env assignment...]
  local root="$1" log="$2" path_env="$3" models_url="$4"
  shift 4
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    DEVSERVER_API_TOKEN="$TOKEN" \
    PATH="$path_env" \
    SETTINGS_API_HC_TIMEOUT_MS=500 SETTINGS_API_HC_RETRY_MS=60000 \
    "$@" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --status-file "$root/settings-api-status.json" \
    --session-env-file "$FIX/run/env" \
    --session-env-state "$FIX/run/dev-env-state.json" \
    --hc-refresh-lock-file "$FIX/run/hc-refresh-v2.lock" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --entrypoint "$DIR/entrypoint.sh" \
    --models-dev-url "$models_url" \
    --cli-timeout-ms 300 \
    --test-harness --hc-binary "$FIX/hc-stub"
}

HTTP_CODE=""
HTTP_BODY=""
do_request() { # <method> <path> <auth-or-dash> [body-file]
  local method="$1" path="$2" auth="$3" bodyfile="${4:-}"
  local -a args=(-sS -o "$FIX/http.body" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$bodyfile" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$bodyfile")
  fi
  HTTP_BODY="$FIX/http.body"
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
}
body_size() { wc -c < "$HTTP_BODY" | tr -d ' '; }

db_query() { # <db-path> <sql>
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const rows = db.prepare(process.argv[2]).all();
    console.log(JSON.stringify(rows));
    db.close();
  ' "$1" "$2"
}
db_exec() { # <db-path> <sql>
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1]);
    db.exec(process.argv[2]);
    db.close();
  ' "$1" "$2"
}

# ---- integration: GET /v1/options, caching, auth and problems ----------------
if start_fixture; then
  MODELS_URL="http://127.0.0.1:$MODELS_PORT/api.json"
  echo "== GET /v1/options over HTTP =="
  ROOT1="$FIX/vol1"
  LOG1="$FIX/api1.log"
  : > "$FIX/stub-state/cli.log"
  stub_mode opencode ok
  stub_mode pi none
  stub_mode grok placeholder
  if start_api "$ROOT1" "$LOG1" "$FIX/bin:$SYSTEM_PATH" "$MODELS_URL"; then
    do_request GET /v1/options "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "authenticated GET /v1/options is 200" \
      || bad "GET /v1/options code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null | head -c 300)")"
    cp "$HTTP_BODY" "$FIX/options-initial.json"
    jq -e '
      (.stages == ["GRILL","DEV_FLOW","IMPLEMENT_SPEC","CODE_REVIEW_LOOP","CREATE_PR","BABYSIT_PR"])
      and (.slotPositions == ["primary","fallback_1","fallback_2"])
      and ([.agents[].id] == ["opencode","pi","codex","grok-build","claude-code","copilot","hermes"])
      and (.agents | map(select(.id == "opencode")) | .[0] | .favoredProvider == "opencode-go"
           and ([.providers[].id] == ["opencode-go","openrouter"]))
      and (.agents | map(select(.id == "pi")) | .[0] | .favoredProvider == "openrouter"
           and ([.providers[].id] == ["openrouter","opencode-go"]))
      and (.agents | map(select(.id == "codex")) | .[0] | .favoredProvider == "openai" and ([.providers[].id] == ["openai"]))
      and (.agents | map(select(.id == "grok-build")) | .[0] | .favoredProvider == "xai" and ([.providers[].id] == ["xai"]))
      and (.agents | map(select(.id == "claude-code")) | .[0] | .favoredProvider == "anthropic" and ([.providers[].id] == ["anthropic"]))
      and (.agents | map(select(.id == "copilot")) | .[0] | .favoredProvider == "copilot" and ([.providers[].id] == ["copilot"]))
      and (.agents | map(select(.id == "hermes")) | .[0] | .favoredProvider == "nousresearch/portal"
           and ([.providers[].id] == ["nousresearch/portal"]))
      and (.agents | map({key:.id, value:.installed}) | from_entries
           == {"opencode":true,"pi":true,"codex":false,"grok-build":true,"claude-code":false,"copilot":false,"hermes":false})
      and (.agents[] | .providers[] | (has("id") and has("models") and has("source") and has("date") and has("problem")))
      and ([.agents[].providers[].models[]? | (has("id") and has("efforts") and has("modes") and (.modes | type == "array") and ([.modes[] | has("id") and has("source") and has("date") and has("problem")] | all) and (has("effortSupport") | not))] | all)
      and ([.agents[].providers[].source] | all(. == "agent-cli" or . == "models.dev" or . == "none"))
    ' "$FIX/options-initial.json" >/dev/null 2>&1 \
      && ok "options describes stages, positions, pairs, favored providers and installed status" \
      || bad "options base shape: $(cat "$FIX/options-initial.json" | head -c 600)"
    jq -e '
      (.agents | map(select(.id == "opencode")) | .[0].providers
        | map(select(.id == "opencode-go")) | .[0]
        | .source == "agent-cli" and .problem == null and (.date | test("^[0-9]{4}-"))
          and ([.models[].id] == ["cli-model-b","deepseek-v4.1-flash","deepseek-v4.1-flash-fast"])
          and ([.models[].id] | all(contains("#") | not))
          and (.models | map(select(.id == "cli-model-b")) | .[0].efforts == [])
          and (.models | map(select(.id == "deepseek-v4.1-flash")) | .[0].efforts == ["low","high","max"])
          and (.models | map(select(.id == "deepseek-v4.1-flash")) | .[0].modes
               | length == 1 and .[0].id == "fast" and .[0].source == "agent-cli"
                 and .[0].problem == null and (.[0].date | test("^[0-9]{4}-")))
          and (.models | map(select(.id == "deepseek-v4.1-flash-fast")) | .[0].modes == []))
      and (.agents | map(select(.id == "opencode")) | .[0].providers
        | map(select(.id == "openrouter")) | .[0]
        | .source == "agent-cli" and ([.models[].id] == ["anthropic/cli-openrouter-model"]))
      and (.agents | map(select(.id == "pi")) | .[0].providers
        | map(select(.id == "openrouter")) | .[0]
        | .source == "models.dev" and .problem == null
          and (.models | map(select(.id == "vendor/model-a")) | .[0].efforts == ["off","low","high"]))
      and (.agents | map(select(.id == "pi")) | .[0].providers
        | map(select(.id == "opencode-go")) | .[0]
        | .source == "models.dev" and .problem == null
          and (.models | map(select(.id == "deepseek-v4.1-flash")) | .[0].efforts == ["low","high","max"])
          and (.models | map(select(.id == "mimo-v2.6-pro")) | .[0].efforts == []))
      and (.agents | map(select(.id == "grok-build")) | .[0].providers[0]
        | .source == "models.dev" and ([.models[].id] == ["grok-4.6","grok-4.7"])
          and (.models | map(select(.id == "grok-4.7")) | .[0].efforts == ["low","medium","high","xhigh"]))
      and (.agents | map(select(.id == "codex")) | .[0].providers[0]
        | .source == "models.dev" and .problem == null
          and (.models | map(select(.id == "gpt-fixture")) | .[0].efforts == ["low","medium","high","xhigh","max"]))
      and (.agents | map(select(.id == "copilot")) | .[0].providers[0]
        | .source == "models.dev"
          and (.models | map(select(.id == "copilot-fixture")) | .[0].efforts == ["none","minimal","low","medium","high","xhigh","max"]))
      and (.agents | map(select(.id == "hermes")) | .[0].providers[0]
        | .models == [] and .source == "none" and .date == null
          and (.problem | test("no models.dev provider for nousresearch/portal")))
    ' "$FIX/options-initial.json" >/dev/null 2>&1 \
      && ok "options reports CLI source/parsing, models.dev fallback, mapping and efforts" \
      || bad "options catalog details: $(cat "$FIX/options-initial.json" | head -c 800)"
    ! grep -qF -- "$TOKEN" "$FIX/options-initial.json" \
      && ok "options response carries no token" || bad "options response leaked token"

    # auth and body rules on options
    do_request GET /v1/options -
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "missing token -> 401 empty body on options" \
      || bad "missing token on options: code=$HTTP_CODE size=$(body_size)"
    do_request GET /v1/options wrong-token-fixture
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "wrong token -> 401 empty body on options" \
      || bad "wrong token on options: code=$HTTP_CODE size=$(body_size)"
    printf '{bad json' > "$FIX/malformed.json"
    do_request GET /v1/options "$TOKEN" "$FIX/malformed.json"
    [ "$HTTP_CODE" = 400 ] && ok "malformed JSON body on options is 400" \
      || bad "malformed options body code=$HTTP_CODE"
    node -e 'process.stdout.write(JSON.stringify({ pad: "a".repeat(70000) }))' > "$FIX/too-big.json"
    do_request GET /v1/options "$TOKEN" "$FIX/too-big.json"
    [ "$HTTP_CODE" = 413 ] && ok "body over 64 KiB on options is 413" \
      || bad "oversize options body code=$HTTP_CODE"
    do_request POST /v1/options "$TOKEN"
    [ "$HTTP_CODE" = 405 ] && ok "POST /v1/options is 405" \
      || bad "POST options code=$HTTP_CODE"

    # caching: second call uses cached rows; ?refresh=true refetches
    sleep 0.05
    do_request GET /v1/options "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "cached options call is 200" || bad "cached options code=$HTTP_CODE"
    cp "$HTTP_BODY" "$FIX/options-cached.json"
    [ "$(fixture_requests)" = 1 ] \
      && ok "models.dev fetched once for repeated options requests" \
      || bad "models.dev fixture requests after cache hit: $(fixture_requests)"
    [ "$(cli_count opencode)" = 1 ] \
      && ok "cached options does not rerun the agent CLI" \
      || bad "opencode CLI calls after cache hit: $(cli_count opencode)"
    DATE_CACHED="$(jq -r '.agents[] | select(.id=="codex") | .providers[0].date' "$FIX/options-cached.json")"
    CACHE_ROWS="$(db_query "$ROOT1/.dev-server/api/settings.db" "SELECT cache_key, source FROM catalog_cache ORDER BY cache_key")"
    printf '%s' "$CACHE_ROWS" | grep -qF '"cache_key":"modelsdev"' \
      && printf '%s' "$CACHE_ROWS" | grep -qF '"cache_key":"list:opencode:opencode-go"' \
      && ok "catalog_cache stores models.dev and per-agent/provider lists" \
      || bad "catalog_cache rows: $CACHE_ROWS"

    sleep 0.05
    do_request GET '/v1/options?refresh=true' "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "refresh=true options call is 200" || bad "refresh options code=$HTTP_CODE"
    cp "$HTTP_BODY" "$FIX/options-refreshed.json"
    [ "$(fixture_requests)" = 2 ] \
      && ok "?refresh=true refetches models.dev" \
      || bad "models.dev fixture requests after refresh: $(fixture_requests)"
    [ "$(cli_count opencode)" = 2 ] \
      && ok "?refresh=true retries the agent CLI" \
      || bad "opencode CLI calls after refresh: $(cli_count opencode)"
    DATE_REFRESHED="$(jq -r '.agents[] | select(.id=="codex") | .providers[0].date' "$FIX/options-refreshed.json")"
    [ -n "$DATE_REFRESHED" ] && [ "$DATE_REFRESHED" != "$DATE_CACHED" ] \
      && ok "refresh updates the cached list date" \
      || bad "list date did not change on refresh: before=$DATE_CACHED after=$DATE_REFRESHED"

    # TTL: an old fetched_at triggers a refresh on a normal request
    db_exec "$ROOT1/.dev-server/api/settings.db" \
      "UPDATE catalog_cache SET fetched_at='2020-01-01T00:00:00.000Z'"
    do_request GET /v1/options "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && [ "$(fixture_requests)" = 3 ] \
      && ok "stale cache older than the TTL refreshes on a normal request" \
      || bad "TTL refresh: code=$HTTP_CODE fixture_requests=$(fixture_requests)"
    cp "$HTTP_BODY" "$FIX/options-pre-failure.json"
    DATE_PRE_FAILURE="$(jq -r '.agents[] | select(.id=="codex") | .providers[0].date' "$FIX/options-pre-failure.json")"

    # failed refresh serves the last list with source, date and problem
    printf 'fail\n' > "$FIX/modelsdev-mode"
    do_request GET '/v1/options?refresh=true' "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "failed refresh still answers options 200" \
      || bad "failed refresh code=$HTTP_CODE"
    cp "$HTTP_BODY" "$FIX/options-failed.json"
    jq -e --arg d "$DATE_PRE_FAILURE" '
      (.agents | map(select(.id == "codex")) | .[0].providers[0]
        | .source == "models.dev" and .date == $d
          and (.problem | test("models.dev"))
          and (.models | map(.id) == ["gpt-fixture"]))
      and (.agents | map(select(.id == "opencode")) | .[0].providers[0]
        | .source == "agent-cli" and .problem == null
          and (.models | map(.id) == ["cli-model-b","deepseek-v4.1-flash","deepseek-v4.1-flash-fast"])
          and (.models | map(select(.id == "deepseek-v4.1-flash")) | .[0].modes | map(.id) == ["fast"]))
      and (.agents | map(select(.id == "pi")) | .[0].providers
        | map(select(.id == "openrouter")) | .[0]
        | .source == "models.dev" and (.problem | test("models.dev"))
          and (.models | map(.id) == ["vendor/model-a"]))
      and (.agents | map(select(.id == "hermes")) | .[0].providers[0]
        | .source == "none" and (.problem | test("no models.dev provider")))
    ' "$FIX/options-failed.json" >/dev/null 2>&1 \
      && ok "failed refresh serves last lists with source, date and problem" \
      || bad "failed refresh options: $(cat "$FIX/options-failed.json" | head -c 800)"
    ! grep -qF -- "$TOKEN" "$LOG1" \
      && ok "API log carries no token after options requests" \
      || bad "API log leaked token"

    printf 'ok\n' > "$FIX/modelsdev-mode"
    sleep 0.05
    do_request GET '/v1/options?refresh=true' "$TOKEN"
    cp "$HTTP_BODY" "$FIX/options-recovered.json"
    jq -e --arg d "$DATE_PRE_FAILURE" '
      (.agents | map(select(.id == "codex")) | .[0].providers[0]
        | .problem == null and .date != $d)
    ' "$FIX/options-recovered.json" >/dev/null 2>&1 \
      && ok "successful refresh clears the problem and updates the date" \
      || bad "recovered options: $(cat "$FIX/options-recovered.json" | head -c 400)"
    stop_api
  fi

  # unreachable models.dev with no cache and no agent lists
  ROOT2="$FIX/vol2"
  LOG2="$FIX/api2.log"
  if start_api "$ROOT2" "$LOG2" "$FIX/emptybin" "http://127.0.0.1:1/api.json"; then
    do_request GET /v1/options "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "unreachable models.dev with no cache still answers options 200" \
      || bad "unreachable models.dev options code=$HTTP_CODE"
    cp "$HTTP_BODY" "$FIX/options-unreachable.json"
    jq -e '
      (.agents | map(.installed) | all(. == false))
      and (.agents | map(select(.id == "codex")) | .[0].providers[0]
        | .models == [] and .source == "models.dev" and .date == null
          and (.problem | test("models.dev unreachable")))
      and (.agents | map(select(.id == "hermes")) | .[0].providers[0]
        | .models == [] and .source == "none" and .date == null
          and (.problem | test("no models.dev provider")))
    ' "$FIX/options-unreachable.json" >/dev/null 2>&1 \
      && ok "unreachable models.dev reports problem per list without crashing" \
      || bad "unreachable options: $(cat "$FIX/options-unreachable.json" | head -c 600)"
    do_request GET /v1/settings "$TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "settings endpoint still answers 200 when models.dev is unreachable" \
      || bad "settings with unreachable models.dev code=$HTTP_CODE"
    do_request GET /v1/options -
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "unreachable options still requires the bearer token" \
      || bad "unreachable options unauthenticated code=$HTTP_CODE size=$(body_size)"
    stop_api
  fi
else
  bad "models.dev fixture server did not start"
fi

# ---- recompute stale warnings when the model lists load ---------------------
echo "== options load recomputes stale stored warnings =="
stub_mode opencode ok
stub_mode pi none
stub_mode grok placeholder
printf 'ok\n' > "$FIX/modelsdev-mode"
: > "$FIX/stub-state/cli.log"
ROOT_W="$FIX/vol-recompute-warnings"
LOG_W="$FIX/api-recompute-warnings.log"
if start_api "$ROOT_W" "$LOG_W" "$FIX/bin:$SYSTEM_PATH" "$MODELS_URL" \
  DEV_ENV_AGENT_GRILL=opencode \
  DEV_ENV_PROVIDER_GRILL=opencode-go \
  DEV_ENV_MODEL_GRILL=deepseek-v4.1-flash \
  DEV_ENV_EFFORT_GRILL=high \
  DEV_ENV_AGENT_FALLBACK_1_GRILL=opencode \
  DEV_ENV_PROVIDER_FALLBACK_1_GRILL=opencode-go \
  DEV_ENV_MODEL_FALLBACK_1_GRILL=absent-model \
  DEV_ENV_AGENT_DEV_FLOW=mystery-agent \
  DEV_ENV_PROVIDER_DEV_FLOW=openai \
  DEV_ENV_AGENT_FALLBACK_1_DEV_FLOW=opencode \
  DEV_ENV_PROVIDER_FALLBACK_1_DEV_FLOW=mystery-provider \
  DEV_ENV_AGENT_BABYSIT_PR=opencode \
  DEV_ENV_PROVIDER_BABYSIT_PR=opencode-go \
  DEV_ENV_MODEL_BABYSIT_PR=deepseek-v4.1-flash \
  DEV_ENV_EFFORT_BABYSIT_PR=xhigh
then
  # Let the boot-time hc refresh attempt settle so the comparisons below only
  # span the options requests.
  settings_api_wait_status "$PORT" "$TOKEN" "$FIX/recompute-status.json" \
    '.ok == true and .hcRefresh.state != "pending"' 200 || true
  DB_W="$ROOT_W/.dev-server/api/settings.db"

  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/recompute-settings-before.json"
  jq -e '
    .revision == 1
    and .stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":[]}
    and .stages.GRILL.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":"absent-model","effort":null,"modes":[]}
    and .stages.DEV_FLOW.primary == {"agent":"mystery-agent","provider":"openai","model":null,"effort":null,"modes":[]}
    and .stages.DEV_FLOW.fallback_1 == {"agent":"opencode","provider":"mystery-provider","model":null,"effort":null,"modes":[]}
    and .stages.BABYSIT_PR.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"xhigh","modes":[]}
    and ([.warnings[] | select(.stage == "GRILL" and .position == "primary") | {field,value,message}] | sort_by(.field)
      == [{"field":"effort","value":"high","message":"effort support is not known"},
          {"field":"model","value":"deepseek-v4.1-flash","message":"model could not be verified"}])
    and ([.warnings[] | select(.stage == "GRILL" and .position == "fallback_1" and .field == "model" and .value == "absent-model" and .message == "model could not be verified")] | length == 1)
    and ([.warnings[] | select(.stage == "DEV_FLOW" and .position == "primary" and .field == "agent" and .value == "mystery-agent" and .message == "agent is not known")] | length == 1)
    and ([.warnings[] | select(.stage == "DEV_FLOW" and .position == "fallback_1" and .field == "provider" and .value == "mystery-provider" and .message == "provider is not known")] | length == 1)
    and ([.warnings[] | select(.stage == "BABYSIT_PR" and .position == "primary" and .field == "effort" and .value == "xhigh" and .message == "effort support is not known")] | length == 1)
  ' "$FIX/recompute-settings-before.json" >/dev/null 2>&1 \
    && ok "first-boot import serves stale model and effort warnings before any list loads" \
    || bad "imported stale settings: $(cat "$FIX/recompute-settings-before.json" | head -c 900)"

  STAGES_W_BEFORE="$(jq -c '.stages' "$FIX/recompute-settings-before.json")"
  ENV_W_BEFORE="$(sha256sum "$FIX/run/env" | cut -d' ' -f1)"
  STATUS_W_BEFORE="$(sha256sum "$ROOT_W/settings-api-status.json" | cut -d' ' -f1)"
  META_W_BEFORE="$(db_query "$DB_W" "SELECT key, value FROM meta ORDER BY key")"
  DEV_FLOW_WARNINGS_BEFORE="$(db_query "$DB_W" "SELECT rowid, stage, position, field, value, message FROM warnings WHERE stage = 'DEV_FLOW' ORDER BY stage, position, field")"

  REQ_W_BEFORE="$(fixture_requests)"
  CLI_W_BEFORE="$(cli_count opencode)"
  do_request GET /v1/options "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && ok "fresh options load with stored slots is 200" \
    || bad "fresh options with stored slots code=$HTTP_CODE body=$(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
  [ "$(fixture_requests)" = "$((REQ_W_BEFORE+1))" ] \
    && [ "$(cli_count opencode)" = "$((CLI_W_BEFORE+1))" ] \
    && ok "fresh options load fetches models.dev and the opencode CLI once" \
    || bad "fresh options fetch counts: req=$(fixture_requests) cli=$(cli_count opencode)"

  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/recompute-settings-after.json"
  jq -e '
    .revision == 1
    and (.warnings | length) == 4
    and ([.warnings[] | select(.stage == "GRILL" and .position == "primary")] | length == 0)
    and ([.warnings[] | select(.stage == "GRILL" and .position == "fallback_1") | {field,value,message}]
      == [{"field":"model","value":"absent-model","message":"model absent-model is not listed by agent opencode for provider opencode-go"}])
    and ([.warnings[] | select(.stage == "DEV_FLOW" and .position == "primary" and .field == "agent" and .value == "mystery-agent" and .message == "agent is not known")] | length == 1)
    and ([.warnings[] | select(.stage == "DEV_FLOW" and .position == "fallback_1" and .field == "provider" and .value == "mystery-provider" and .message == "provider is not known")] | length == 1)
    and ([.warnings[] | select(.stage == "BABYSIT_PR" and .position == "primary") | {field,value,message}]
      == [{"field":"effort","value":"xhigh","message":"effort xhigh is not supported"}])
  ' "$FIX/recompute-settings-after.json" >/dev/null 2>&1 \
    && ok "options load clears verified stale warnings, warns on refusals and keeps still-true warnings" \
    || bad "settings after fresh options: $(cat "$FIX/recompute-settings-after.json" | head -c 1000)"
  [ "$(jq -c '.stages' "$FIX/recompute-settings-after.json")" = "$STAGES_W_BEFORE" ] \
    && ok "stored slot values stay unchanged after warning recompute" \
    || bad "warning recompute changed stored slot values"
  [ "$(db_query "$DB_W" "SELECT rowid, stage, position, field, value, message FROM warnings WHERE stage = 'DEV_FLOW' ORDER BY stage, position, field")" = "$DEV_FLOW_WARNINGS_BEFORE" ] \
    && ok "warnings that did not differ were not rewritten" \
    || bad "unchanged warnings were rewritten"
  [ "$(sha256sum "$FIX/run/env" | cut -d' ' -f1)" = "$ENV_W_BEFORE" ] \
    && [ "$(sha256sum "$ROOT_W/settings-api-status.json" | cut -d' ' -f1)" = "$STATUS_W_BEFORE" ] \
    && [ "$(db_query "$DB_W" "SELECT key, value FROM meta ORDER BY key")" = "$META_W_BEFORE" ] \
    && ok "warning recompute rewrites no session env, status file or meta (no revision bump or refresh)" \
    || bad "warning recompute touched session env, status file or meta"

  # Cached options load recomputes too, without refetching the lists.
  db_exec "$DB_W" "
    INSERT OR REPLACE INTO warnings(stage,position,field,value,message)
      VALUES('GRILL','primary','model','deepseek-v4.1-flash','model could not be verified');
    INSERT OR REPLACE INTO warnings(stage,position,field,value,message)
      VALUES('GRILL','primary','effort','high','effort support is not known');
  "
  REQ_W_CACHED="$(fixture_requests)"
  CLI_W_CACHED="$(cli_count opencode)"
  do_request GET /v1/options "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && ok "cached options load is 200" \
    || bad "cached options load code=$HTTP_CODE"
  [ "$(fixture_requests)" = "$REQ_W_CACHED" ] && [ "$(cli_count opencode)" = "$CLI_W_CACHED" ] \
    && ok "cached options load uses cached lists without refetching" \
    || bad "cached options refetched lists"
  do_request GET /v1/settings "$TOKEN"
  jq -e '
    .revision == 1
    and ([.warnings[] | select(.stage == "GRILL" and .position == "primary")] | length == 0)
  ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "cached options load recomputes stale warnings" \
    || bad "settings after cached options: $(redact "$(head -c 500 "$HTTP_BODY" 2>/dev/null)")"

  # refresh=true options load recomputes too.
  db_exec "$DB_W" "
    INSERT OR REPLACE INTO warnings(stage,position,field,value,message)
      VALUES('GRILL','primary','model','deepseek-v4.1-flash','model could not be verified');
  "
  REQ_W_REFRESH="$(fixture_requests)"
  CLI_W_REFRESH="$(cli_count opencode)"
  do_request GET '/v1/options?refresh=true' "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && ok "refresh=true options load with stored slots is 200" \
    || bad "refresh options load code=$HTTP_CODE"
  [ "$(fixture_requests)" = "$((REQ_W_REFRESH+1))" ] \
    && [ "$(cli_count opencode)" = "$((CLI_W_REFRESH+1))" ] \
    && ok "refresh=true options load refetches the lists" \
    || bad "refresh options fetch counts: req=$(fixture_requests) cli=$(cli_count opencode)"
  do_request GET /v1/settings "$TOKEN"
  jq -e '
    .revision == 1
    and ([.warnings[] | select(.stage == "GRILL" and .position == "primary")] | length == 0)
  ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "refresh=true options load recomputes stale warnings" \
    || bad "settings after refresh options: $(redact "$(head -c 500 "$HTTP_BODY" 2>/dev/null)")"

  [ "$(sha256sum "$FIX/run/env" | cut -d' ' -f1)" = "$ENV_W_BEFORE" ] \
    && [ "$(sha256sum "$ROOT_W/settings-api-status.json" | cut -d' ' -f1)" = "$STATUS_W_BEFORE" ] \
    && [ "$(db_query "$DB_W" "SELECT key, value FROM meta ORDER BY key")" = "$META_W_BEFORE" ] \
    && [ "$(jq -c '.stages' "$HTTP_BODY")" = "$STAGES_W_BEFORE" ] \
    && ok "every options path keeps slots, meta, session env and status file unchanged" \
    || bad "an options path changed slots, meta, session env or status file"
  ! grep -qF -- "$TOKEN" "$LOG_W" \
    && ok "recompute API log carries no token" || bad "recompute API log leaked token"
  stop_api
else
  bad "API for warning recompute test did not start"
fi

# ---- corrupt DB: options is a data route and answers 503 ---------------------
echo "== corrupt database: options answers 503 =="
ROOT3="$FIX/vol3"
mkdir -p "$ROOT3/.dev-server/api"
CORRUPT_DB="$ROOT3/.dev-server/api/settings.db"
printf 'not a sqlite database fixture\n' > "$CORRUPT_DB"
chmod 600 "$CORRUPT_DB"
LOG3="$FIX/api3.log"
if start_api "$ROOT3" "$LOG3" "$FIX/bin:$SYSTEM_PATH" "http://127.0.0.1:1/api.json"; then
  do_request GET /v1/options "$TOKEN"
  cp "$HTTP_BODY" "$FIX/options-corrupt.json"
  [ "$HTTP_CODE" = 503 ] \
    && jq -e --arg p "$CORRUPT_DB" '(.problem // .error // "") | contains($p)' "$FIX/options-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB options answers 503 with the database problem" \
    || bad "corrupt options code=$HTTP_CODE body=$(redact "$(cat "$FIX/options-corrupt.json" 2>/dev/null)")"
  stop_api
fi

# ---- module and wiring checks ------------------------------------------------
echo "== module and wiring checks =="
[ -r "$DIR/docker/settings-api/catalog.mjs" ] && node --check "$DIR/docker/settings-api/catalog.mjs" \
  && ok "catalog.mjs exists and parses" || bad "catalog.mjs missing or invalid"
for f in schema.mjs storage.mjs slot-store.mjs meta.mjs status-file.mjs api-token.mjs \
  version.mjs atomic-write.mjs sanitize.mjs validation.mjs settings.mjs \
  deploy-import.mjs published-env.mjs catalog.mjs catalog-parsers.mjs \
  catalog-agent-cli.mjs catalog-cache.mjs catalog-models-dev.mjs \
  catalog-normalize.mjs catalog-provider.mjs catalog-validation.mjs \
  catalog-lists.mjs catalog-options.mjs dev-env-state.mjs \
  keys.mjs publish-env.mjs refresh.mjs runtime.mjs server.mjs mcp.mjs; do
  [ -r "$DIR/docker/settings-api/$f" ] && node --check "$DIR/docker/settings-api/$f" \
    && ok "module $f parses" || bad "module $f missing or invalid"
done
! grep -qE "execFile|catalog_cache|globalThis\.fetch|node:child_process" "$DIR/docker/settings-api/catalog.mjs" \
  && ok "catalog.mjs holds definitions and policy, not list loading or cache SQL" \
  || bad "catalog.mjs still mixes list loading or cache SQL"
! grep -qE 'function (importDeployEnv|publishedVariables)' "$DIR/docker/settings-api/settings.mjs" \
  && ok "settings.mjs holds settings shape, not deploy import or published mapping" \
  || bad "settings.mjs still mixes deploy import or published mapping"
external_imports="$(grep -hE "^import .* from ['\"]" "$DIR"/docker/settings-api/*.mjs 2>/dev/null \
  | grep -vE "from ['\"](node:|\./)" || true)"
[ -z "$external_imports" ] \
  && ok "settings API modules use only Node built-ins and relative imports" \
  || bad "settings API module imports non-built-in modules: $external_imports"
grep -qF -- 'COPY docker/settings-api/ /usr/local/lib/dev-server/settings-api/' "$DIR/Dockerfile" \
  && ok "Dockerfile copies the settings-api directory including catalog.mjs" \
  || bad "Dockerfile settings-api COPY missing"
grep -qF -- 'test -r /usr/local/lib/dev-server/settings-api/catalog.mjs' "$DIR/Dockerfile" \
  && ok "Dockerfile asserts catalog.mjs ships" \
  || bad "Dockerfile catalog.mjs assertion missing"
grep -qF -- 'for f in /usr/local/lib/dev-server/settings-api/*.mjs; do node --check "$f"; done' "$DIR/Dockerfile" \
  && ok "Dockerfile syntax-checks all settings API modules" \
  || bad "Dockerfile node --check missing"
if grep -qE "readFileSync.*skillbook|skillbook/.+\.mjs|require\(.*skillbook" "$DIR/docker/settings-api/catalog.mjs" 2>/dev/null; then
  bad "catalog.mjs reads skillbook at runtime"
else
  ok "catalog.mjs does not read skillbook at runtime"
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
