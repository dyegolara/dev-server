#!/usr/bin/env bash
# test-settings-modes.sh - mode catalog, PATCH validation/warnings and
# model-id vs modes-variable delivery.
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
FIX="$(mktemp -d /tmp/test-settings-modes.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

TOKEN='modes-token-fixture-452'
SENSITIVE=("$TOKEN")

settings_test_cleanup_on_exit "$FIX"

export DEVSERVER_HOME="$FIX/volume-shell"
export HOME="$FIX/home"
export SESSION_ENV_FILE="$FIX/run/env"
export SETTINGS_API_STATUS_FILE="$FIX/run/status.json"
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT SETTINGS_API_ENTRYPOINT \
  SETTINGS_API_MODELS_DEV_URL SETTINGS_API_CACHE_TTL_MS \
  SETTINGS_API_CLI_TIMEOUT_MS SETTINGS_API_MODELS_DEV_TIMEOUT_MS 2>/dev/null || true

mkdir -p "$DEVSERVER_HOME" "$HOME" "$FIX/run" "$FIX/stub-state" "$FIX/bin" \
  "$FIX/cleanbin" "$FIX/unit"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"

cat > "$FIX/entrypoint.sh" <<'SH'
#!/bin/sh
AGENT_ENV_VARS="GH_TOKEN"
SH

# ---- fixture models.dev data -------------------------------------------------
cat > "$FIX/modelsdev.json" <<'JSON'
{
  "opencode-go": {
    "id": "opencode-go",
    "models": {
      "deepseek-v4.1-flash": {"id":"deepseek-v4.1-flash","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "deepseek-v4.1-flash-fast": {"id":"deepseek-v4.1-flash-fast","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "glm-5.3": {"id":"glm-5.3","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "glm-5.3-fast": {"id":"glm-5.3-fast","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "kimi-k3.1-pro": {"id":"kimi-k3.1-pro","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "kimi-k3.1-pro-fast": {"id":"kimi-k3.1-pro-fast","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "glm-5.3-flash": {"id":"glm-5.3-flash","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]},
      "mystery-fast": {"id":"mystery-fast","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}]}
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
      "gpt-6.3-astra": {"id":"gpt-6.3-astra","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "gpt-6.2-sol": {"id":"gpt-6.2-sol","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "gpt-6.2-astra": {"id":"gpt-6.2-astra","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "gpt-6.1-sol": {"id":"gpt-6.1-sol","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "gpt-6-astra": {"id":"gpt-6-astra","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]}
    }
  },
  "xai": {
    "id": "xai",
    "models": {
      "grok-4.7": {"id":"grok-4.7","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh"]}]}
    }
  },
  "anthropic": {
    "id": "anthropic",
    "models": {
      "claude-opus-5-5": {"id":"claude-opus-5-5","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-opus-5-6": {"id":"claude-opus-5-6","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-opus-4-8": {"id":"claude-opus-4-8","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-fable-5-2": {"id":"claude-fable-5-2","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-opus-4-6": {"id":"claude-opus-4-6","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","max"]}]},
      "claude-sonnet-5": {"id":"claude-sonnet-5","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-sonnet-fixture": {"id":"claude-sonnet-fixture","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}]},
      "claude-effort-unknown": {"id":"claude-effort-unknown","reasoning":true,"reasoning_options":[]}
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
cat "\$state/opencode.models" 2>/dev/null || true
EOF
cat > "$FIX/bin/pi" <<EOF
#!/bin/sh
state="$FIX/stub-state"
printf 'pi %s\n' "\$*" >> "\$state/cli.log"
printf '%s\n' 'No models available. Use /login ...'
EOF
cat > "$FIX/bin/grok" <<EOF
#!/bin/sh
state="$FIX/stub-state"
printf 'grok %s\n' "\$*" >> "\$state/cli.log"
printf '%s\n' 'You are not authenticated.' 'Default model: default' 'Available models:' '  * default (default)'
EOF
chmod 755 "$FIX/bin/opencode" "$FIX/bin/pi" "$FIX/bin/grok"
cat > "$FIX/stub-state/opencode.models" <<'MODELS'
opencode-go/deepseek-v4.1-flash
opencode-go/deepseek-v4.1-flash-fast
opencode-go/glm-5.3
opencode-go/glm-5.3-fast
opencode-go/kimi-k3.1-pro
opencode-go/kimi-k3.1-pro-fast
opencode-go/glm-5.3-flash
opencode-go/mystery-fast
opencode-go/cli-fast-only#fast
opencode-go/cli-plain
openrouter/vendor/model-a
MODELS
: > "$FIX/stub-state/cli.log"

# ---- unit checks -------------------------------------------------------------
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
let catalogLists;
let catalogOptions;
let catalogValidation;
let settings;
let deployImport;
let publishedEnv;
let storage;
try {
  catalog = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog.mjs')).href);
  catalogLists = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-lists.mjs')).href);
  catalogOptions = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-options.mjs')).href);
  catalogValidation = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-validation.mjs')).href);
  settings = await import(pathToFileURL(path.join(dir, 'docker/settings-api/settings.mjs')).href);
  deployImport = await import(pathToFileURL(path.join(dir, 'docker/settings-api/deploy-import.mjs')).href);
  publishedEnv = await import(pathToFileURL(path.join(dir, 'docker/settings-api/published-env.mjs')).href);
  storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
} catch (err) {
  console.log(`FAIL: modes module imports - ${String(err.message).split('\n')[0]}`);
  process.exit(1);
}

function freshDb(name) {
  const root = path.join(fix, 'unit', name);
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  return opened.db;
}

function putSlot(db, stage, position, agent, provider, model = null, effort = null, modes = []) {
  db.prepare(
    `INSERT INTO slots(stage, position, agent, provider, model, effort, modes)
     VALUES (?, ?, ?, ?, ?, ?, ?)`
  ).run(stage, position, agent, provider, model, effort, JSON.stringify(modes));
}

function stateOf(result) {
  return [result.state, result.delivery];
}

function modeIds(record) {
  return record.modes.map((mode) => mode.id);
}

await check('options models expose modes with source/date/problem metadata', async () => {
  const db = freshDb('options-modes');
  try {
    const fixture = JSON.parse(fs.readFileSync(path.join(fix, 'modelsdev.json'), 'utf8'));
    const now = new Date('2026-12-24T12:00:00.000Z');
    const loaded = await catalogLists.loadCatalog({
      db,
      env: { PATH: path.join(fix, 'cleanbin') },
      now,
      fetchFn: async () => ({ ok: true, status: 200, json: async () => fixture }),
    });
    const find = (agent, provider, model) =>
      loaded.agents.find((a) => a.id === agent)
        .providers.find((p) => p.id === provider)
        .models.find((m) => m.id === model);
    assert.deepEqual(modeIds(find('opencode', 'opencode-go', 'deepseek-v4.1-flash')), ['fast']);
    assert.deepEqual(modeIds(find('opencode', 'opencode-go', 'deepseek-v4.1-flash-fast')), []);
    assert.deepEqual(modeIds(find('opencode', 'opencode-go', 'glm-5.3-flash')), []);
    assert.deepEqual(modeIds(find('opencode', 'opencode-go', 'mystery-fast')), []);
    assert.deepEqual(modeIds(find('pi', 'opencode-go', 'kimi-k3.1-pro')), ['fast']);
    assert.deepEqual(modeIds(find('claude-code', 'anthropic', 'claude-opus-5-5')), ['fast', 'ultracode']);
    assert.deepEqual(modeIds(find('claude-code', 'anthropic', 'claude-opus-5-6')), ['ultracode']);
    assert.deepEqual(modeIds(find('claude-code', 'anthropic', 'claude-opus-4-6')), []);
    assert.deepEqual(modeIds(find('claude-code', 'anthropic', 'claude-sonnet-fixture')), ['ultracode']);
    assert.deepEqual(modeIds(find('claude-code', 'anthropic', 'claude-effort-unknown')), []);
    assert.deepEqual(modeIds(find('codex', 'openai', 'gpt-6.3-astra')), ['fast']);
    assert.deepEqual(modeIds(find('codex', 'openai', 'gpt-6.2-sol')), ['fast', 'ultrafast']);
    assert.deepEqual(modeIds(find('codex', 'openai', 'gpt-6.2-astra')), ['ultrafast']);
    assert.deepEqual(modeIds(find('grok-build', 'xai', 'grok-4.7')), []);

    const listMeta = { source: 'models.dev', date: now.toISOString(), problem: null };
    const docsMeta = { source: 'docs', date: '2026-12-24', problem: null };
    assert.deepEqual(find('opencode', 'opencode-go', 'deepseek-v4.1-flash').modes, [
      { id: 'fast', ...listMeta },
    ]);
    assert.deepEqual(find('claude-code', 'anthropic', 'claude-opus-5-5').modes, [
      { id: 'fast', ...docsMeta },
      { id: 'ultracode', ...docsMeta },
    ]);
    assert.deepEqual(find('codex', 'openai', 'gpt-6.2-sol').modes, [
      { id: 'fast', ...docsMeta },
      { id: 'ultrafast', ...docsMeta },
    ]);

    const options = catalogOptions.optionsResponse(loaded);
    const optAgent = options.agents.find((agent) => agent.id === 'claude-code');
    const optProvider = optAgent.providers[0];
    assert.deepEqual(Object.keys(optProvider).sort(), ['date', 'id', 'models', 'problem', 'source']);
    assert.equal(optProvider.source, 'models.dev');
    assert.equal(optProvider.date, now.toISOString());
    assert.equal(optProvider.problem, null);
    assert.deepEqual(Object.keys(optProvider.models[0]).sort(), ['efforts', 'id', 'modes']);
    const optModel = optProvider.models.find((model) => model.id === 'claude-opus-5-5');
    assert.deepEqual(optModel.modes, [
      { id: 'fast', ...docsMeta },
      { id: 'ultracode', ...docsMeta },
    ]);
    for (const agent of options.agents) {
      for (const provider of agent.providers) {
        for (const model of provider.models) {
          for (const mode of model.modes) {
            assert.deepEqual(Object.keys(mode).sort(), ['date', 'id', 'problem', 'source']);
          }
        }
      }
    }
    const optOpencode = options.agents.find((agent) => agent.id === 'opencode')
      .providers.find((provider) => provider.id === 'opencode-go')
      .models.find((model) => model.id === 'deepseek-v4.1-flash');
    assert.deepEqual(optOpencode.modes, [{ id: 'fast', ...listMeta }]);
    assert.equal(JSON.stringify(options).includes('effortSupport'), false);

    assert.equal(catalog.MODE_RULES['claude-code'].anthropic.fast.source, 'docs');
    assert.equal(catalog.MODE_RULES['claude-code'].anthropic.fast.date, '2026-12-24');
    assert.equal(catalog.MODE_RULES.codex.openai.ultrafast.date, '2026-12-24');
    assert.equal(Object.hasOwn(catalog.MODE_RULES, 'grok-build'), false);
  } finally {
    db.close();
  }
});

await check('validateMode returns supported/unupported/unknown tri-state and delivery kind', async () => {
  const db = freshDb('validate-modes');
  try {
    const fixture = JSON.parse(fs.readFileSync(path.join(fix, 'modelsdev.json'), 'utf8'));
    const loaded = await catalogLists.loadCatalog({
      db,
      env: { PATH: path.join(fix, 'cleanbin') },
      now: new Date('2026-12-24T12:00:00.000Z'),
      fetchFn: async () => ({ ok: true, status: 200, json: async () => fixture }),
    });
    const checkMode = (label, args, expected) => {
      assert.deepEqual(stateOf(catalogValidation.validateMode(loaded, args)), expected, label);
    };
    checkMode('opencode deepseek fast', { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', mode: 'fast' }, ['supported', 'model-id']);
    checkMode('opencode direct fast id', { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash-fast', mode: 'fast' }, ['unsupported', 'model-id']);
    checkMode('opencode no sibling', { agent: 'opencode', provider: 'opencode-go', model: 'glm-5.3-flash', mode: 'fast' }, ['unsupported', 'model-id']);
    checkMode('pi opencode-go sibling', { agent: 'pi', provider: 'opencode-go', model: 'deepseek-v4.1-flash', mode: 'fast' }, ['supported', 'model-id']);
    checkMode('claude fast allowlist', { agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-5-5', mode: 'fast' }, ['supported', 'modes-variable']);
    checkMode('claude fast documented unsupported', { agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-5-6', mode: 'fast' }, ['unsupported', 'modes-variable']);
    checkMode('claude fast unknown model', { agent: 'claude-code', provider: 'anthropic', model: 'claude-sonnet-fixture', mode: 'fast' }, ['unknown', 'modes-variable']);
    checkMode('claude ultracode xhigh model', { agent: 'claude-code', provider: 'anthropic', model: 'claude-sonnet-5', mode: 'ultracode' }, ['supported', 'modes-variable']);
    checkMode('claude ultracode no xhigh', { agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-4-6', mode: 'ultracode' }, ['unsupported', 'modes-variable']);
    checkMode('claude ultracode unknown metadata', { agent: 'claude-code', provider: 'anthropic', model: 'claude-effort-unknown', mode: 'ultracode' }, ['unknown', 'modes-variable']);
    checkMode('codex fast allowlist', { agent: 'codex', provider: 'openai', model: 'gpt-6.3-astra', mode: 'fast' }, ['supported', 'modes-variable']);
    checkMode('codex ultrafast allowlist', { agent: 'codex', provider: 'openai', model: 'gpt-6.2-sol', mode: 'ultrafast' }, ['supported', 'modes-variable']);
    checkMode('codex unknown mode', { agent: 'codex', provider: 'openai', model: 'gpt-6.3-astra', mode: 'ultracode' }, ['unsupported', 'modes-variable']);
    checkMode('xai fast absent', { agent: 'grok-build', provider: 'xai', model: 'grok-4.7', mode: 'fast' }, ['unsupported', 'modes-variable']);
    checkMode('opencode unknown mode name', { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', mode: 'turbo' }, ['unsupported', 'modes-variable']);
    checkMode('unknown agent', { agent: 'mystery-agent', provider: 'openai', model: 'gpt-6.3-astra', mode: 'fast' }, ['unknown', 'modes-variable']);
    checkMode('unknown provider', { agent: 'opencode', provider: 'mystery-provider', model: 'deepseek-v4.1-flash', mode: 'fast' }, ['unknown', 'modes-variable']);
    checkMode('model null', { agent: 'opencode', provider: 'opencode-go', model: null, mode: 'fast' }, ['unknown', 'model-id']);
    checkMode('model not listed', { agent: 'opencode', provider: 'opencode-go', model: 'not-listed', mode: 'fast' }, ['unknown', 'model-id']);
  } finally {
    db.close();
  }
});

await check('deliverSlotModes and publishedVariables apply model-id delivery once', () => {
  assert.deepEqual(
    catalog.deliverSlotModes({ agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', modes: ['fast', 'ultracode'] }),
    { model: 'deepseek-v4.1-flash-fast', modes: ['ultracode'] }
  );
  assert.deepEqual(
    catalog.deliverSlotModes({ agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-5-5', modes: ['fast', 'ultracode'] }),
    { model: 'claude-opus-5-5', modes: ['fast', 'ultracode'] }
  );
  assert.deepEqual(
    catalog.deliverSlotModes({ agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash-fast', modes: ['fast'] }),
    { model: 'deepseek-v4.1-flash-fast', modes: [] }
  );
  assert.deepEqual(
    catalog.deliverSlotModes({ agent: 'opencode', provider: 'opencode-go', model: '', modes: ['fast'] }),
    { model: '', modes: ['fast'] }
  );
  assert.deepEqual(
    catalog.deliverSlotModes({ agent: 'grok-build', provider: 'xai', model: 'grok-4.7', modes: ['fast'] }),
    { model: 'grok-4.7', modes: ['fast'] }
  );

  const db = freshDb('published-modes');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go', 'deepseek-v4.1-flash', 'high', ['fast']);
    putSlot(db, 'GRILL', 'fallback_1', 'claude-code', 'anthropic', 'claude-opus-5-5', null, ['fast', 'ultracode']);
    putSlot(db, 'DEV_FLOW', 'primary', 'codex', 'openai', 'gpt-6.3-astra', null, ['fast']);
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_MODEL_GRILL'], 'opencode-go/deepseek-v4.1-flash-fast');
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODES_GRILL'), false);
    assert.equal(vars['DEV_ENV_MODEL_FALLBACK_1_GRILL'], 'anthropic/claude-opus-5-5');
    assert.equal(vars['DEV_ENV_MODES_FALLBACK_1_GRILL'], 'fast,ultracode');
    assert.equal(vars['DEV_ENV_MODEL_DEV_FLOW'], 'openai/gpt-6.3-astra');
    assert.equal(vars['DEV_ENV_MODES_DEV_FLOW'], 'fast');
  } finally {
    db.close();
  }
});

await check('comma-composed deploy env modes are split and refused on conflict', () => {
  const db = freshDb('import-comma-modes');
  try {
    const logs = [];
    deployImport.importDeployEnv(db, {
      DEV_ENV_AGENT_GRILL: 'mystery-agent',
      DEV_ENV_PROVIDER_GRILL: 'mystery-provider',
      DEV_ENV_MODES_GRILL: 'fast,ultrafast',
    }, { log: (message) => logs.push(String(message)) });
    const s = settings.getSettings(db);
    assert.equal(s.stages.GRILL.primary, null);
    assert.ok(logs.some((message) => message.includes('DEV_ENV_MODES_GRILL')));
    assert.equal(Object.hasOwn(publishedEnv.publishedVariables(db), 'DEV_ENV_MODES_GRILL'), false);
  } finally {
    db.close();
  }
});

await check('publishedVariables publishes stored modes verbatim without silent filtering', () => {
  const db = freshDb('publish-invalid-modes');
  try {
    putSlot(db, 'GRILL', 'primary', 'mystery-agent', 'mystery-provider', null, null, ['fast,ultrafast']);
    putSlot(db, 'GRILL', 'fallback_1', 'codex', 'openai', 'gpt-6.2-sol', null, ['fast', 'ultrafast']);
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_MODES_GRILL'], 'fast,ultrafast');
    assert.equal(vars['DEV_ENV_MODES_FALLBACK_1_GRILL'], 'fast,ultrafast');
  } finally {
    db.close();
  }
});

process.exitCode = fail ? 1 : 0;
NODE

UNIT_LOG="$FIX/unit.log"
"$NODE_BIN" "$FIX/unit.mjs" "$DIR" "$FIX" >"$UNIT_LOG" 2>&1
unit_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    *) redact "$line"; echo ;;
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

# ---- API server helpers ------------------------------------------------------
ACTIVE_PID=""
PORT=""
API_ENV_FILE=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }
start_api() { # <root> <log>
  local root="$1" log="$2"
  API_ENV_FILE="$root/session-env"
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    DEVSERVER_API_TOKEN="$TOKEN" \
    PATH="$FIX/bin:/usr/bin:/bin" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --status-file "$root/settings-api-status.json" \
    --session-env-file "$API_ENV_FILE" \
    --session-env-state "$FIX/run/dev-env-state.json" \
    --hc-refresh-lock-file "$FIX/run/hc-refresh-v2.lock" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --entrypoint "$FIX/entrypoint.sh" \
    --models-dev-url "http://127.0.0.1:$MODELS_PORT/api.json" \
    --cli-timeout-ms 500
}

fetch_out="$FIX/http.body"
HTTP_CODE=""
HTTP_BODY="$fetch_out"
do_request() { # <method> <path> <auth-or-dash> [body-file]
  local method="$1" path="$2" auth="$3" bodyfile="${4:-}"
  local -a args=(-sS -o "$fetch_out" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$bodyfile" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$bodyfile")
  fi
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
}
patch() {
  cat > "$FIX/request.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/request.json"
}
get_settings() {
  do_request GET /v1/settings "$TOKEN"
  if [ "$HTTP_CODE" != 200 ]; then
    bad "GET /v1/settings failed with $HTTP_CODE"
  fi
}
expect_code() {
  local expected="$1" label="$2"
  if [ "$HTTP_CODE" = "$expected" ]; then
    ok "$label"
  else
    bad "$label: expected $expected got $HTTP_CODE body=$(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
  fi
}
expect_field() {
  local expected="$1" label="$2"
  if jq -e --arg f "$expected" '.field == $f' "$HTTP_BODY" >/dev/null 2>&1; then
    ok "$label"
  else
    bad "$label: expected field $expected, body=$(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
  fi
}
check() { # <label> <jq filter>
  local label="$1" filter="$2"
  if jq -e "$filter" "$HTTP_BODY" >/dev/null 2>&1; then
    ok "$label"
  else
    bad "$label: body=$(redact "$(head -c 800 "$HTTP_BODY" 2>/dev/null)")"
  fi
}
REV=0
patch_ok() { # <label>
  patch
  expect_code 200 "$1"
  REV=$((REV+1))
  check "$1 (revision $REV)" ".revision == $REV"
}
expect_refused() { # <field> <label>
  patch
  expect_code 422 "$2"
  expect_field "$1" "$2 field"
}
env_has() { # <line> <label>
  if grep -qxF -- "$1" "$API_ENV_FILE" 2>/dev/null; then
    ok "$2"
  else
    bad "$2: env file missing $1; env=$(redact "$(cat "$API_ENV_FILE" 2>/dev/null | tr '\n' ' ')")"
  fi
}
env_lacks_name() { # <name> <label>
  if grep -q "^$1=" "$API_ENV_FILE" 2>/dev/null; then
    bad "$2: env file still has $1"
  else
    ok "$2"
  fi
}
file_digest() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

if start_fixture; then
  ROOT1="$FIX/vol1"
  LOG1="$FIX/api1.log"
  if start_api "$ROOT1" "$LOG1"; then
    echo "== GET /v1/options exposes modes with catalog metadata =="
    do_request GET /v1/options "$TOKEN"
    expect_code 200 "authenticated GET /v1/options is 200"
    cp "$HTTP_BODY" "$FIX/options-initial.json"
    jq -e '
      def provider($agent; $providerId):
        .agents[] | select(.id == $agent)
        | .providers[] | select(.id == $providerId);
      def model($agent; $providerId; $modelId):
        provider($agent; $providerId) | .models[] | select(.id == $modelId);
      def modeIds: .modes | map(.id);
      def modeShapeOk:
        (.modes | type == "array")
        and ([.modes[] | ((keys | sort) == ["date","id","problem","source"])
              and (.id | type == "string")
              and (.source | type == "string")
              and (.date == null or (.date | type == "string"))
              and (.problem == null or (.problem | type == "string"))] | all);
      def docModes($ids):
        modeIds == $ids
        and ([.modes[] | .source == "docs" and .date == "2026-12-24" and .problem == null] | all);
      def listModes($ids; $source):
        modeIds == $ids
        and ([.modes[] | .source == $source and .problem == null and (.date | test("^[0-9]{4}-"))] | all);
      ([.agents[].providers[] | (has("id") and has("models") and has("source") and has("date") and has("problem"))] | all)
      and ([.agents[].providers[].models[]? | has("id") and has("efforts") and has("modes") and modeShapeOk and (has("effortSupport") | not)] | all)
      and ([.agents[].providers[].source] | all(. == "agent-cli" or . == "models.dev" or . == "none"))
      and (provider("opencode"; "opencode-go")
        | .source == "agent-cli" and .problem == null and (.date | test("^[0-9]{4}-")))
      and (model("opencode"; "opencode-go"; "deepseek-v4.1-flash") | listModes(["fast"]; "agent-cli"))
      and (model("opencode"; "opencode-go"; "deepseek-v4.1-flash-fast") | modeIds == [])
      and (model("opencode"; "opencode-go"; "glm-5.3") | listModes(["fast"]; "agent-cli"))
      and (model("opencode"; "opencode-go"; "glm-5.3-fast") | modeIds == [])
      and (model("opencode"; "opencode-go"; "kimi-k3.1-pro") | listModes(["fast"]; "agent-cli"))
      and (model("opencode"; "opencode-go"; "kimi-k3.1-pro-fast") | modeIds == [])
      and (model("opencode"; "opencode-go"; "glm-5.3-flash") | modeIds == [])
      and (model("opencode"; "opencode-go"; "mystery-fast") | modeIds == [])
      and (model("opencode"; "opencode-go"; "cli-fast-only") | listModes(["fast"]; "agent-cli"))
      and (model("opencode"; "opencode-go"; "cli-fast-only-fast") | modeIds == [])
      and (model("opencode"; "opencode-go"; "cli-plain") | modeIds == [])
      and ([provider("opencode"; "opencode-go").models[].id] | all(contains("#") | not))
      and (provider("pi"; "opencode-go")
        | .source == "models.dev" and .problem == null and (.date | test("^[0-9]{4}-")))
      and (model("pi"; "opencode-go"; "deepseek-v4.1-flash") | listModes(["fast"]; "models.dev"))
      and (provider("codex"; "openai")
        | .source == "models.dev" and .problem == null and (.date | test("^[0-9]{4}-")))
      and (model("codex"; "openai"; "gpt-6.3-astra") | docModes(["fast"]))
      and (model("codex"; "openai"; "gpt-6.2-sol") | docModes(["fast", "ultrafast"]))
      and (model("codex"; "openai"; "gpt-6.2-astra") | docModes(["ultrafast"]))
      and (model("codex"; "openai"; "gpt-6.1-sol") | docModes(["ultrafast"]))
      and (provider("claude-code"; "anthropic")
        | .source == "models.dev" and .problem == null and (.date | test("^[0-9]{4}-")))
      and (model("claude-code"; "anthropic"; "claude-opus-5-5") | docModes(["fast", "ultracode"]))
      and (model("claude-code"; "anthropic"; "claude-opus-5-6") | docModes(["ultracode"]))
      and (model("claude-code"; "anthropic"; "claude-opus-4-8") | docModes(["ultracode"]))
      and (model("claude-code"; "anthropic"; "claude-fable-5-2") | docModes(["fast", "ultracode"]))
      and (model("claude-code"; "anthropic"; "claude-opus-4-6") | docModes([]))
      and (model("claude-code"; "anthropic"; "claude-sonnet-fixture") | docModes(["ultracode"]))
      and (model("claude-code"; "anthropic"; "claude-effort-unknown") | docModes([]))
      and (provider("grok-build"; "xai")
        | .source == "models.dev" and .problem == null and (.date | test("^[0-9]{4}-")))
      and (model("grok-build"; "xai"; "grok-4.7") | modeIds == [])
    ' "$FIX/options-initial.json" >/dev/null 2>&1 \
      && ok "options lists modes with source/date/problem per mode and xAI fast absent" \
      || bad "options modes shape: $(redact "$(head -c 1200 "$FIX/options-initial.json")")"
    ! grep -qF -- "$TOKEN" "$FIX/options-initial.json" \
      && ok "options modes response carries no token" || bad "options response leaked token"

    echo "== comma-composed mode values are refused =="
    ENV_BEFORE="$(file_digest "$API_ENV_FILE")"
    expect_refused "stages.CREATE_PR.fallback_1.modes" "comma-composed mode value is refused for unknown agent and provider" <<'JSON'
{"stages":{"CREATE_PR":{"fallback_1":{"agent":"mystery-agent","provider":"mystery-provider","modes":["fast,ultrafast"]}}}}
JSON
    expect_refused "stages.CREATE_PR.fallback_2.modes" "comma-composed mode value is refused for unknown agent with known provider" <<'JSON'
{"stages":{"CREATE_PR":{"fallback_2":{"agent":"mystery-agent","provider":"openai","modes":["fast,ultrafast"]}}}}
JSON
    expect_refused "stages.IMPLEMENT_SPEC.fallback_2.modes" "comma-composed mode value is refused for known agent with unknown provider" <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_2":{"agent":"opencode","provider":"mystery-provider","modes":["fast,ultrafast"]}}}}
JSON
    expect_refused "stages.GRILL.primary.modes" "comma-composed mode value mixed with a valid mode is refused" <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","modes":["fast","ultra,fast"]}}}}
JSON
    get_settings
    check "comma mode refusals changed nothing" \
      '.revision == '"$REV"' and .warnings == []
       and .stages.GRILL.primary == null and .stages.CREATE_PR.fallback_1 == null
       and .stages.CREATE_PR.fallback_2 == null and .stages.IMPLEMENT_SPEC.fallback_2 == null'
    [ "$(file_digest "$API_ENV_FILE")" = "$ENV_BEFORE" ] \
      && ok "comma mode refusals did not rewrite the session env" \
      || bad "comma mode refusals rewrote the session env"

    echo "== modes field type validation =="
    expect_refused "stages.GRILL.primary.modes" "modes must be an array" <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"claude-code","modes":"fast"}}}}
JSON
    expect_refused "stages.GRILL.primary.modes" "modes array items must be strings" <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"claude-code","modes":["fast",1]}}}}
JSON
    expect_refused "stages.GRILL.primary.modes" "modes array items must be non-empty" <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"claude-code","modes":[""]}}}}
JSON
    get_settings
    check "invalid modes changed nothing" \
      '.revision == 0 and .warnings == [] and .stages.GRILL.primary == null'

    echo "== model-id delivery: fast on deepseek-v4.1-flash =="
    patch_ok "PATCH fast on opencode-go deepseek-v4.1-flash" <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]}}}}
JSON
    check "settings keep base model and fast mode" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]} and .warnings == []'
    env_has "DEV_ENV_AGENT_GRILL=opencode" "fast delivery publishes agent"
    env_has "DEV_ENV_PROVIDER_GRILL=opencode-go" "fast delivery publishes provider"
    env_has "DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash-fast" "fast delivery publishes the -fast model id"
    env_has "DEV_ENV_EFFORT_GRILL=high" "fast delivery keeps effort"
    env_lacks_name "DEV_ENV_MODES_GRILL" "model-id delivered fast is left out of the modes variable"
    get_settings
    check "GET /v1/settings still shows the base model and fast mode" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]}'

    patch_ok "PATCH -fast id directly as a model" <<'JSON'
{"stages":{"GRILL":{"fallback_1":{"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash-fast"}}}}
JSON
    check "direct -fast model saves without the fast mode" \
      '.stages.GRILL.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash-fast","effort":null,"modes":[]}'
    env_has "DEV_ENV_MODEL_FALLBACK_1_GRILL=opencode-go/deepseek-v4.1-flash-fast" "direct -fast model publishes as-is"
    env_lacks_name "DEV_ENV_MODES_FALLBACK_1_GRILL" "direct -fast model publishes no modes variable"

    patch_ok "PATCH fast on pi opencode-go uses the general sibling rule" <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"primary":{"agent":"pi","provider":"opencode-go","model":"glm-5.3","modes":["fast"]}}}}
JSON
    check "pi saves base model plus fast mode" \
      '.stages.IMPLEMENT_SPEC.primary == {"agent":"pi","provider":"opencode-go","model":"glm-5.3","effort":null,"modes":["fast"]} and .warnings == []'
    env_has "DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/glm-5.3-fast" "general sibling rule delivers -fast id for pi"
    env_lacks_name "DEV_ENV_MODES_IMPLEMENT_SPEC" "pi model-id fast is omitted from modes variable"

    ENV_BEFORE="$(file_digest "$API_ENV_FILE")"
    expect_refused "stages.CREATE_PR.primary.modes" "fast without a -fast sibling is refused" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"opencode","provider":"opencode-go","model":"glm-5.3-flash","modes":["fast"]}}}}
JSON
    get_settings
    check "sibling-absent refusal changed nothing" \
      '.stages.CREATE_PR.primary == null and .revision == '"$REV"''
    [ "$(file_digest "$API_ENV_FILE")" = "$ENV_BEFORE" ] \
      && ok "sibling-absent refusal did not rewrite the session env" \
      || bad "sibling-absent refusal rewrote the session env"

    patch_ok "PATCH orphan -fast id directly as a model" <<'JSON'
{"stages":{"CREATE_PR":{"fallback_1":{"agent":"opencode","provider":"opencode-go","model":"mystery-fast"}}}}
JSON
    check "orphan -fast id is selectable as a plain model" \
      '.stages.CREATE_PR.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":"mystery-fast","effort":null,"modes":[]}'
    expect_refused "stages.CREATE_PR.fallback_1.modes" "fast on an orphan -fast id is refused" <<'JSON'
{"stages":{"CREATE_PR":{"fallback_1":{"model":"mystery-fast","modes":["fast"]}}}}
JSON
    get_settings
    check "orphan -fast mode refusal kept the plain model" \
      '.stages.CREATE_PR.fallback_1.modes == [] and .revision == '"$REV"''

    echo "== CLI #fast variant offers fast and delivers the -fast id =="
    patch_ok "PATCH fast on opencode CLI #fast base model" <<'JSON'
{"stages":{"GRILL":{"fallback_2":{"agent":"opencode","provider":"opencode-go","model":"cli-fast-only","modes":["fast"]}}}}
JSON
    check "CLI #fast saves base model plus fast mode" \
      '.stages.GRILL.fallback_2 == {"agent":"opencode","provider":"opencode-go","model":"cli-fast-only","effort":null,"modes":["fast"]} and .warnings == []'
    env_has "DEV_ENV_MODEL_FALLBACK_2_GRILL=opencode-go/cli-fast-only-fast" "CLI #fast delivery publishes the -fast model id"
    env_lacks_name "DEV_ENV_MODES_FALLBACK_2_GRILL" "CLI #fast delivery omits fast from the modes variable"
    patch_ok "PATCH CLI -fast sibling id directly as a model" <<'JSON'
{"stages":{"GRILL":{"fallback_2":{"model":"cli-fast-only-fast"}}}}
JSON
    check "CLI -fast sibling id is directly selectable" \
      '.stages.GRILL.fallback_2 == {"agent":"opencode","provider":"opencode-go","model":"cli-fast-only-fast","effort":null,"modes":[]} and .warnings == []'
    env_has "DEV_ENV_MODEL_FALLBACK_2_GRILL=opencode-go/cli-fast-only-fast" "direct CLI -fast model publishes as-is"
    env_lacks_name "DEV_ENV_MODES_FALLBACK_2_GRILL" "direct CLI -fast model publishes no modes variable"
    ENV_BEFORE="$(file_digest "$API_ENV_FILE")"
    expect_refused "stages.GRILL.fallback_2.modes" "fast without CLI #fast evidence is refused" <<'JSON'
{"stages":{"GRILL":{"fallback_2":{"model":"cli-plain","modes":["fast"]}}}}
JSON
    get_settings
    check "CLI no-fast-evidence refusal kept the direct -fast model" \
      '.stages.GRILL.fallback_2.model == "cli-fast-only-fast" and .stages.GRILL.fallback_2.modes == [] and .revision == '"$REV"''
    [ "$(file_digest "$API_ENV_FILE")" = "$ENV_BEFORE" ] \
      && ok "CLI no-fast-evidence refusal did not rewrite the session env" \
      || bad "CLI no-fast-evidence refusal rewrote the session env"

    echo "== separate-setting delivery: Claude Code and Codex =="
    patch_ok "PATCH fast and ultracode on Claude Code" <<'JSON'
{"stages":{"CODE_REVIEW_LOOP":{"primary":{"agent":"claude-code","provider":"anthropic","model":"claude-opus-5-5","modes":["fast","ultracode"]}}}}
JSON
    check "Claude Code saves fast and ultracode modes" \
      '.stages.CODE_REVIEW_LOOP.primary == {"agent":"claude-code","provider":"anthropic","model":"claude-opus-5-5","effort":null,"modes":["fast","ultracode"]} and .warnings == []'
    env_has "DEV_ENV_MODEL_CODE_REVIEW_LOOP=anthropic/claude-opus-5-5" "Claude Code modes keep the model id"
    env_has "DEV_ENV_MODES_CODE_REVIEW_LOOP=fast,ultracode" "Claude Code modes publish comma-joined"

    patch_ok "PATCH ultracode on an xhigh Claude Code model" <<'JSON'
{"stages":{"BABYSIT_PR":{"primary":{"agent":"claude-code","provider":"anthropic","model":"claude-sonnet-5","modes":["ultracode"]}}}}
JSON
    check "Claude Code ultracode saves on xhigh model" \
      '.stages.BABYSIT_PR.primary.modes == ["ultracode"] and .warnings == []'
    env_has "DEV_ENV_MODES_BABYSIT_PR=ultracode" "Claude Code ultracode publishes in modes variable"

    patch_ok "PATCH fast on Codex" <<'JSON'
{"stages":{"DEV_FLOW":{"fallback_1":{"agent":"codex","provider":"openai","model":"gpt-6.3-astra","modes":["fast"]}}}}
JSON
    check "Codex saves fast mode" \
      '.stages.DEV_FLOW.fallback_1 == {"agent":"codex","provider":"openai","model":"gpt-6.3-astra","effort":null,"modes":["fast"]} and .warnings == []'
    env_has "DEV_ENV_MODEL_FALLBACK_1_DEV_FLOW=openai/gpt-6.3-astra" "Codex fast keeps the model id"
    env_has "DEV_ENV_MODES_FALLBACK_1_DEV_FLOW=fast" "Codex fast publishes in the modes variable"

    patch_ok "PATCH ultrafast on Codex" <<'JSON'
{"stages":{"DEV_FLOW":{"fallback_2":{"agent":"codex","provider":"openai","model":"gpt-6.2-astra","modes":["ultrafast"]}}}}
JSON
    check "Codex saves ultrafast mode" \
      '.stages.DEV_FLOW.fallback_2.modes == ["ultrafast"] and (.warnings | map(select(.stage == "DEV_FLOW" and .position == "fallback_2")) | length) == 0'
    env_has "DEV_ENV_MODES_FALLBACK_2_DEV_FLOW=ultrafast" "Codex ultrafast publishes in the modes variable"

    echo "== known-unsupported modes and conflicts are refused atomically =="
    ENV_BEFORE="$(file_digest "$API_ENV_FILE")"
    expect_refused "stages.DEV_FLOW.primary.modes" "fast with ultrafast in one slot is refused" <<'JSON'
{"stages":{"DEV_FLOW":{"primary":{"agent":"codex","provider":"openai","model":"gpt-6.2-sol","modes":["fast","ultrafast"]}}}}
JSON
    expect_refused "stages.CREATE_PR.primary.modes" "Claude fast documented-unsupported model is refused" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"claude-code","provider":"anthropic","model":"claude-opus-5-6","modes":["fast"]}}}}
JSON
    expect_refused "stages.CREATE_PR.primary.modes" "ultracode without xhigh model is refused" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"claude-code","provider":"anthropic","model":"claude-opus-4-6","modes":["ultracode"]}}}}
JSON
    expect_refused "stages.CREATE_PR.primary.modes" "ultracode on Codex is refused" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"codex","provider":"openai","model":"gpt-6.3-astra","modes":["ultracode"]}}}}
JSON
    expect_refused "stages.CREATE_PR.primary.modes" "xAI fast is refused and absent from the catalog" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"grok-build","provider":"xai","model":"grok-4.7","modes":["fast"]}}}}
JSON
    expect_refused "stages.CREATE_PR.primary.modes" "unknown mode name is refused" <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","modes":["turbo"]}}}}
JSON
    get_settings
    check "all refused mode requests left settings and revision unchanged" \
      '.stages.DEV_FLOW.primary == null and .stages.CREATE_PR.primary == null and .revision == '"$REV"''
    [ "$(file_digest "$API_ENV_FILE")" = "$ENV_BEFORE" ] \
      && ok "refused mode requests did not rewrite the session env" \
      || bad "refused mode requests rewrote the session env"

    echo "== unknown mode support saves with persisted warnings (tri-state) =="
    patch_ok "PATCH fast on a model outside the Claude fast allowlist warns" <<'JSON'
{"stages":{"BABYSIT_PR":{"fallback_1":{"agent":"claude-code","provider":"anthropic","model":"claude-sonnet-fixture","modes":["fast"]}}}}
JSON
    check "unknown Claude fast support saved with a modes warning" \
      '.stages.BABYSIT_PR.fallback_1 == {"agent":"claude-code","provider":"anthropic","model":"claude-sonnet-fixture","effort":null,"modes":["fast"]}
       and (.warnings | map(select(.stage == "BABYSIT_PR" and .position == "fallback_1" and .field == "modes" and .value == "fast")) | length) == 1
       and (.warnings[] | select(.stage == "BABYSIT_PR" and .position == "fallback_1" and .field == "modes") | (.message | type == "string" and length > 0))'
    env_has "DEV_ENV_MODES_FALLBACK_1_BABYSIT_PR=fast" "unknown Claude fast still publishes in modes variable"
    get_settings
    check "GET /v1/settings keeps the persisted modes warning" \
      '(.warnings | map(select(.stage == "BABYSIT_PR" and .position == "fallback_1" and .field == "modes")) | length) == 1'

    patch_ok "PATCH unknown agent with fast saves warnings" <<'JSON'
{"stages":{"CREATE_PR":{"fallback_2":{"agent":"mystery-agent","provider":"openai","model":"gpt-6.3-astra","modes":["fast"]}}}}
JSON
    check "unknown agent mode follows tri-state warning" \
      '(.warnings | map(select(.stage == "CREATE_PR" and .position == "fallback_2" and .field == "modes" and .value == "fast")) | length) == 1'

    patch_ok "PATCH unknown provider with fast saves warnings" <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_2":{"agent":"opencode","provider":"mystery-provider","modes":["fast"]}}}}
JSON
    check "unknown provider mode follows tri-state warning" \
      '(.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_2" and .field == "modes" and .value == "fast")) | length) == 1'

    patch_ok "PATCH opencode fast with no model saves unknown warning" <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_1":{"agent":"opencode","modes":["fast"]}}}}
JSON
    check "mode with unknown model support warns" \
      '.stages.IMPLEMENT_SPEC.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":null,"effort":null,"modes":["fast"]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_1" and .field == "modes" and .value == "fast")) | length) == 1'
    env_lacks_name "DEV_ENV_MODEL_FALLBACK_1_IMPLEMENT_SPEC" "fast with no model publishes no model variable"
    env_has "DEV_ENV_MODES_FALLBACK_1_IMPLEMENT_SPEC=fast" "fast with no model stays in modes variable"

    patch_ok "PATCH ultracode with unknown xhigh metadata saves warning" <<'JSON'
{"stages":{"CODE_REVIEW_LOOP":{"fallback_1":{"agent":"claude-code","provider":"anthropic","model":"claude-effort-unknown","modes":["ultracode"]}}}}
JSON
    check "ultracode unknown model metadata warns and saves" \
      '.stages.CODE_REVIEW_LOOP.fallback_1.modes == ["ultracode"]
       and (.warnings | map(select(.stage == "CODE_REVIEW_LOOP" and .position == "fallback_1" and .field == "modes" and .value == "ultracode")) | length) == 1'

    patch_ok "PATCH changing unknown Claude fast to supported ultracode clears warning" <<'JSON'
{"stages":{"BABYSIT_PR":{"fallback_1":{"modes":["ultracode"]}}}}
JSON
    check "changing modes recomputes and clears the modes warning" \
      '.stages.BABYSIT_PR.fallback_1.modes == ["ultracode"]
       and (.warnings | map(select(.stage == "BABYSIT_PR" and .position == "fallback_1" and .field == "modes")) | length) == 0'
    env_has "DEV_ENV_MODES_FALLBACK_1_BABYSIT_PR=ultracode" "mode change publishes the new modes variable"

    echo "== clearing modes restores base model publishing =="
    patch_ok "PATCH [] clears model-delivered fast mode" <<'JSON'
{"stages":{"GRILL":{"primary":{"modes":[]}}}}
JSON
    check "cleared modes keep base model and effort" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":[]}
       and (.warnings | map(select(.stage == "GRILL")) | length) == 0'
    env_has "DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash" "clearing fast restores the base model id"
    env_lacks_name "DEV_ENV_MODES_GRILL" "clearing modes omits the modes variable"
    env_has "DEV_ENV_EFFORT_GRILL=high" "clearing modes keeps effort"

    patch_ok "PATCH model change clears separate-setting modes" <<'JSON'
{"stages":{"BABYSIT_PR":{"primary":{"model":"claude-opus-5-5"}}}}
JSON
    check "model change cleared ultracode from settings" \
      '.stages.BABYSIT_PR.primary == {"agent":"claude-code","provider":"anthropic","model":"claude-opus-5-5","effort":null,"modes":[]}
       and (.warnings | map(select(.stage == "BABYSIT_PR")) | length) == 0'
    env_has "DEV_ENV_MODEL_BABYSIT_PR=anthropic/claude-opus-5-5" "model change keeps new model id"
    env_lacks_name "DEV_ENV_MODES_BABYSIT_PR" "model change clears published modes variable"

    echo "== modes caching and refresh semantics =="
    CLI_BASE="$(cli_count opencode)"
    FIXTURE_BASE="$(fixture_requests)"
    do_request GET /v1/options "$TOKEN"
    expect_code 200 "cached options before refresh is 200"
    cp "$HTTP_BODY" "$FIX/options-before-refresh.json"
    OPT_DATE_BEFORE="$(jq -r '.agents[] | select(.id=="opencode") | .providers[] | select(.id=="opencode-go") | .date' "$FIX/options-before-refresh.json")"
    jq -e '
      (.agents | map(select(.id == "claude-code")) | .[0].providers[0]
        | (.models | map(select(.id == "claude-opus-4-6")) | .[0].modes == []))
      and (.agents | map(select(.id == "opencode")) | .[0].providers[] | select(.id == "opencode-go")
        | (.models | map(select(.id == "new-base")) | length == 0))
    ' "$FIX/options-before-refresh.json" >/dev/null 2>&1 \
      && ok "cached options keep modes from the cached lists" \
      || bad "cached options modes wrong: $(head -c 500 "$FIX/options-before-refresh.json")"

    "$NODE_BIN" -e '
      const fs = require("node:fs");
      const p = process.argv[1];
      const data = JSON.parse(fs.readFileSync(p, "utf8"));
      data.anthropic.models["claude-opus-4-6"].reasoning_options =
        [{ type: "effort", values: ["low", "medium", "high", "xhigh", "max"] }];
      fs.writeFileSync(p, JSON.stringify(data));
    ' "$FIX/modelsdev.json"
    printf 'opencode-go/new-base\nopencode-go/new-base-fast\n' >> "$FIX/stub-state/opencode.models"
    sleep 0.05
    do_request GET /v1/options "$TOKEN"
    expect_code 200 "cached options after fixture change is 200"
    cp "$HTTP_BODY" "$FIX/options-cached-after-change.json"
    [ "$(cli_count opencode)" = "$CLI_BASE" ] && [ "$(fixture_requests)" = "$FIXTURE_BASE" ] \
      && ok "unrefreshed options do not rerun CLI or models.dev" \
      || bad "unrefreshed options refetched: cli=$(cli_count opencode) fixture=$(fixture_requests)"
    jq -e '
      (.agents | map(select(.id == "claude-code")) | .[0].providers[0]
        | (.models | map(select(.id == "claude-opus-4-6")) | .[0].modes == []))
      and (.agents | map(select(.id == "opencode")) | .[0].providers[] | select(.id == "opencode-go")
        | (.models | map(select(.id == "new-base")) | length == 0))
    ' "$FIX/options-cached-after-change.json" >/dev/null 2>&1 \
      && ok "unrefreshed options keep old modes and model list" \
      || bad "unrefreshed options changed modes: $(head -c 500 "$FIX/options-cached-after-change.json")"

    do_request GET '/v1/options?refresh=true' "$TOKEN"
    expect_code 200 "refresh=true options is 200"
    cp "$HTTP_BODY" "$FIX/options-refreshed.json"
    [ "$(cli_count opencode)" = "$((CLI_BASE+1))" ] && [ "$(fixture_requests)" = "$((FIXTURE_BASE+1))" ] \
      && ok "refresh=true refetches CLI and models.dev once each" \
      || bad "refresh fetch counts: cli=$(cli_count opencode) fixture=$(fixture_requests)"
    OPT_DATE_AFTER="$(jq -r '.agents[] | select(.id=="opencode") | .providers[] | select(.id=="opencode-go") | .date' "$FIX/options-refreshed.json")"
    [ -n "$OPT_DATE_AFTER" ] && [ "$OPT_DATE_AFTER" != "$OPT_DATE_BEFORE" ] \
      && ok "refresh updates the list date" \
      || bad "refresh did not update list date: before=$OPT_DATE_BEFORE after=$OPT_DATE_AFTER"
    jq -e '
      (.agents | map(select(.id == "claude-code")) | .[0].providers[0]
        | .source == "models.dev" and .problem == null
          and (.models | map(select(.id == "claude-opus-4-6")) | .[0].modes
               == [{"id":"ultracode","source":"docs","date":"2026-12-24","problem":null}]))
      and (.agents | map(select(.id == "opencode")) | .[0].providers[] | select(.id == "opencode-go")
        | .source == "agent-cli" and .problem == null
          and (.models | map(select(.id == "new-base")) | .[0].modes
               | length == 1 and .[0].id == "fast" and .[0].source == "agent-cli"
                 and .[0].problem == null and (.[0].date | test("^[0-9]{4}-")))
          and (.models | map(select(.id == "new-base-fast")) | .[0].modes == []))
    ' "$FIX/options-refreshed.json" >/dev/null 2>&1 \
      && ok "refresh picks up new sibling pairs and model metadata for modes" \
      || bad "refreshed modes wrong: $(head -c 800 "$FIX/options-refreshed.json")"

    printf 'fail\n' > "$FIX/modelsdev-mode"
    sleep 0.05
    do_request GET '/v1/options?refresh=true' "$TOKEN"
    expect_code 200 "failed refresh still answers options 200"
    cp "$HTTP_BODY" "$FIX/options-refresh-failed.json"
    jq -e '
      (.agents | map(select(.id == "claude-code")) | .[0].providers[0]
        | .source == "models.dev" and (.problem | test("models.dev"))
          and (.date | test("^[0-9]{4}-"))
          and (.models | map(select(.id == "claude-opus-4-6")) | .[0].modes
               == [{"id":"ultracode","source":"docs","date":"2026-12-24","problem":null}]))
      and (.agents | map(select(.id == "codex")) | .[0].providers[0]
        | .problem | test("models.dev"))
      and (.agents | map(select(.id == "pi")) | .[0].providers[]
        | select(.id == "opencode-go")
        | . as $p
        | ($p.source == "models.dev") and ($p.problem | test("models.dev"))
          and ($p.models | map(select(.id == "deepseek-v4.1-flash")) | .[0].modes
               | length == 1 and .[0].id == "fast" and .[0].source == "models.dev"
                 and .[0].date == $p.date and .[0].problem == $p.problem))
    ' "$FIX/options-refresh-failed.json" >/dev/null 2>&1 \
      && ok "failed refresh serves cached list modes with source/date/problem and static docs modes" \
      || bad "failed refresh modes metadata wrong: $(head -c 800 "$FIX/options-refresh-failed.json")"
    printf 'ok\n' > "$FIX/modelsdev-mode"

    ! grep -qF -- "$TOKEN" "$LOG1" && ok "API log carries no token" \
      || bad "API log leaked token"
    stop_api
  fi
else
  bad "fixture models.dev server did not start"
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
