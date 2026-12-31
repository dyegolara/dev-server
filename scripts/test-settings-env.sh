#!/usr/bin/env bash
# test-settings-env.sh - session env published from settings: first-boot
# deploy env import, published-variable mapping, post-commit rewrite,
# corrupt DB fallback and entrypoint boot order.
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
FIX="$(mktemp -d /tmp/test-settings-env.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

settings_test_cleanup_on_exit "$FIX"

# Isolate from any host pins/credentials without touching PATH.
for _var in $(compgen -e); do
  case "$_var" in
    DEV_ENV_*|OPENROUTER_API_KEY|OPENCODE_API_KEY|OPENAI_API_KEY|XAI_API_KEY|\
    ANTHROPIC_API_KEY|COPILOT_GITHUB_TOKEN|OPENCODE_GO_API_KEY|GH_TOKEN|\
    GITHUB_TOKEN|GEMINI_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|COPILOT_PROVIDER_*|\
    COPILOT_MODEL|PI_MODEL|PI_PROVIDER|PI_REASONING_LEVEL|DEVSERVER_API_TOKEN|\
    DEVSERVER_API_READ_TOKEN|DEVSERVER_VERSION|DEVSERVER_VERSION_FILE|\
    SETTINGS_API_HOST|\
    SETTINGS_API_PORT|SETTINGS_API_ENTRYPOINT|SETTINGS_API_MODELS_DEV_URL|\
    SETTINGS_API_CLI_TIMEOUT_MS|SETTINGS_API_MODELS_DEV_TIMEOUT_MS|\
    SETTINGS_API_CACHE_TTL_MS|SESSION_ENV_MAX_LINE|DEV_SERVER_TOOLCHAIN)
      unset "$_var" 2>/dev/null || true
      ;;
  esac
done

mkdir -p "$FIX/home" "$FIX/run" "$FIX/unit" "$FIX/cleanbin"
TOOLCHAIN_RECORD="$FIX/toolchain.env"
PONYTAIL_VALUE='/opt/ponytail/.claude/skills/ponytail/SKILL.md'
printf '%s\n' \
  'NODE_VERSION="24.0.0"' \
  "PONYTAIL_SKILL_PATH=\"$PONYTAIL_VALUE\"" > "$TOOLCHAIN_RECORD"
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"
export HOME="$FIX/home"
export DEVSERVER_HOME="$FIX/volume-shell"
export SESSION_ENV_FILE="$FIX/run/env"
export SETTINGS_API_STATUS_FILE="$FIX/run/settings-api-status.json"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"

# Stub every agent binary so no test path runs a real agent CLI.
for _tool in opencode pi grok; do
  cat > "$FIX/cleanbin/$_tool" <<'SH'
#!/bin/sh
exit 1
SH
  chmod 755 "$FIX/cleanbin/$_tool"
done

TOKEN='tok-fixture-451-env'
OPENAI_KEY_A='sk-fixture451-openai-a'
OPENAI_KEY_B='sk-fixture451-openai-b'
ANTHROPIC_KEY='sk-fixture451-anthropic'
OPENROUTER_KEY='sk-fixture451-openrouter'
XAI_KEY='sk-fixture451-xai'
COPILOT_KEY='sk-fixture451-copilot'
OPENCODE_ALIAS_KEY='sk-fixture451-opencode-alias'
REFUSE_KEY='sk-fixture451-refused'
FAIL_KEY='sk-fixture451-publish-fail'
DEPLOY_TOKEN='deploy-token-fixture-451'
GH_VALUE='gh-fixture451'
GH_VALUE_NEW='gh-fixture451-new'
GITHUB_VALUE='github-fixture451'
GEMINI_VALUE='gemini-fixture451'
CLAUDE_OAUTH_VALUE='claude-oauth-fixture451'
COPILOT_MODEL_VALUE='copilot-model-fixture451'
COPILOT_BASE_VALUE='http://127.0.0.1:9/copilot-fixture451'
PI_VALUE='pi-model-fixture451'
SENSITIVE+=("$TOKEN" "$OPENAI_KEY_A" "$OPENAI_KEY_B" "$ANTHROPIC_KEY" \
  "$OPENROUTER_KEY" "$XAI_KEY" "$COPILOT_KEY" "$OPENCODE_ALIAS_KEY" \
  "$REFUSE_KEY" "$FAIL_KEY" "$DEPLOY_TOKEN" "$GH_VALUE" "$GH_VALUE_NEW" "$GITHUB_VALUE" \
  "$GEMINI_VALUE" "$CLAUDE_OAUTH_VALUE" "$COPILOT_MODEL_VALUE" "$PI_VALUE")

# ---- unit checks -------------------------------------------------------------
cat > "$FIX/unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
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

let settings;
let deployImport;
let publishedEnv;
let publishEnv;
let catalog;
let meta;
let statusFile;
let storage;
let server;
try {
  settings = await import(pathToFileURL(path.join(dir, 'docker/settings-api/settings.mjs')).href);
  deployImport = await import(pathToFileURL(path.join(dir, 'docker/settings-api/deploy-import.mjs')).href);
  publishedEnv = await import(pathToFileURL(path.join(dir, 'docker/settings-api/published-env.mjs')).href);
  publishEnv = await import(pathToFileURL(path.join(dir, 'docker/settings-api/publish-env.mjs')).href);
  catalog = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog.mjs')).href);
  meta = await import(pathToFileURL(path.join(dir, 'docker/settings-api/meta.mjs')).href);
  statusFile = await import(pathToFileURL(path.join(dir, 'docker/settings-api/status-file.mjs')).href);
  storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
  server = await import(pathToFileURL(path.join(dir, 'docker/settings-api/server.mjs')).href);
} catch (err) {
  console.log(`FAIL: settings env module imports - ${String(err.message).split('\n')[0]}`);
  process.exit(1);
}

const KEY_A = 'sk-fixture451-unit-openai-a';
const KEY_B = 'sk-fixture451-unit-openai-b';
const KEY_ANTHROPIC = 'sk-fixture451-unit-anthropic';
const KEY_OPENCODE_ALIAS = 'sk-fixture451-unit-opencode-alias';

function freshDb(name) {
  const root = path.join(fix, 'unit', name);
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  assert.equal(opened.created, true, 'fresh db was not created');
  return { db: opened.db, root };
}

function putSlot(db, stage, position, agent, provider, model = null, effort = null, modes = []) {
  db.prepare(
    `INSERT INTO slots(stage, position, agent, provider, model, effort, modes)
     VALUES (?, ?, ?, ?, ?, ?, ?)`
  ).run(stage, position, agent, provider, model, effort, JSON.stringify(modes));
}

function secretEquals(label, actual, expected) {
  assert.equal(actual === expected, true, label);
}

await check('settings modules split deploy import and published mapping and drop dead re-exports', () => {
  assert.equal(typeof settings.getSettings, 'function');
  assert.equal(typeof settings.managedEnvNames, 'function');
  assert.equal(Object.hasOwn(settings, 'importDeployEnv'), false);
  assert.equal(Object.hasOwn(settings, 'publishedVariables'), false);
  assert.equal(typeof deployImport.importDeployEnv, 'function');
  assert.equal(typeof publishedEnv.publishedVariables, 'function');
  assert.equal(typeof publishEnv.publishSessionEnv, 'function');
  assert.equal(Object.hasOwn(publishEnv, 'DEFAULT_MAX_LINE'), false);
  assert.equal(Object.hasOwn(publishEnv, 'validateSessionEnvValue'), false);
});

await check('deployValuesFrom reads only entrypoint-whitelisted names present in env', () => {
  const entry = path.join(fix, 'unit', 'entrypoint-fixture.sh');
  fs.mkdirSync(path.dirname(entry), { recursive: true });
  fs.writeFileSync(entry, '#!/bin/sh\nAGENT_ENV_VARS="GH_TOKEN PI_MODEL"\n');
  const values = publishEnv.deployValuesFrom(entry, {
    GH_TOKEN: 'gh-fixture',
    PI_MODEL: 'model-fixture',
    OTHER_VAR: 'ignored-fixture',
  });
  assert.deepEqual(values, { GH_TOKEN: 'gh-fixture', PI_MODEL: 'model-fixture' });
});

await check('publishedVariables maps stage/fallback fields, model provider/model, keys and global aliases', () => {
  const { db } = freshDb('published-map');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go', 'deepseek-v4.1-flash', 'high', ['fast', 'ultracode']);
    putSlot(db, 'GRILL', 'fallback_1', 'pi', 'openrouter', 'vendor/model-a');
    putSlot(db, 'DEV_FLOW', 'primary', 'codex', 'openai', 'gpt-fixture', 'max', ['fast']);
    putSlot(db, 'DEV_FLOW', 'fallback_2', 'hermes', 'nousresearch/portal', 'nous-model');
    putSlot(db, 'IMPLEMENT_SPEC', 'primary', 'claude-code', 'anthropic');
    db.prepare('INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)').run('openai', KEY_A);
    db.prepare('INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)').run('opencode-go', KEY_OPENCODE_ALIAS);
    db.prepare('INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)').run('nousresearch/portal', 'sk-fixture451-unit-portal');

    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_AGENT_GRILL'], 'opencode');
    assert.equal(vars['DEV_ENV_PROVIDER_GRILL'], 'opencode-go');
    assert.equal(vars['DEV_ENV_MODEL_GRILL'], 'opencode-go/deepseek-v4.1-flash-fast');
    assert.equal(vars['DEV_ENV_EFFORT_GRILL'], 'high');
    assert.equal(vars['DEV_ENV_MODES_GRILL'], 'ultracode');

    assert.equal(vars['DEV_ENV_AGENT_FALLBACK_1_GRILL'], 'pi');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_1_GRILL'], 'openrouter');
    assert.equal(vars['DEV_ENV_MODEL_FALLBACK_1_GRILL'], 'openrouter/vendor/model-a');
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_EFFORT_FALLBACK_1_GRILL'), false);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODES_FALLBACK_1_GRILL'), false);

    assert.equal(vars['DEV_ENV_AGENT_DEV_FLOW'], 'codex');
    assert.equal(vars['DEV_ENV_PROVIDER_DEV_FLOW'], 'openai');
    assert.equal(vars['DEV_ENV_MODEL_DEV_FLOW'], 'openai/gpt-fixture');
    assert.equal(vars['DEV_ENV_EFFORT_DEV_FLOW'], 'max');
    assert.equal(vars['DEV_ENV_MODES_DEV_FLOW'], 'fast');

    assert.equal(vars['DEV_ENV_AGENT_FALLBACK_2_DEV_FLOW'], 'hermes');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_2_DEV_FLOW'], 'nousresearch/portal');
    assert.equal(vars['DEV_ENV_MODEL_FALLBACK_2_DEV_FLOW'], 'nousresearch/portal/nous-model');

    assert.equal(vars['DEV_ENV_AGENT_IMPLEMENT_SPEC'], 'claude-code');
    assert.equal(vars['DEV_ENV_PROVIDER_IMPLEMENT_SPEC'], 'anthropic');
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODEL_IMPLEMENT_SPEC'), false);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_EFFORT_IMPLEMENT_SPEC'), false);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODES_IMPLEMENT_SPEC'), false);

    // two stages same position publish different agents/providers
    assert.notEqual(vars['DEV_ENV_AGENT_GRILL'], vars['DEV_ENV_AGENT_DEV_FLOW']);
    assert.notEqual(vars['DEV_ENV_PROVIDER_GRILL'], vars['DEV_ENV_PROVIDER_DEV_FLOW']);

    // global aliases: DEV_FLOW first, then first filled stage for that position
    assert.equal(vars['DEV_ENV_PROVIDER'], 'openai');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_1'], 'openrouter');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_2'], 'nousresearch/portal');

    // provider keys use their documented variable; portal has none
    secretEquals('openai key variable mismatch', vars['OPENAI_API_KEY'], KEY_A);
    secretEquals('opencode-go documented key variable mismatch', vars['OPENCODE_API_KEY'], KEY_OPENCODE_ALIAS);
    assert.equal(Object.keys(vars).some((name) => name.includes('portal')), false);

    for (const [name, value] of Object.entries(vars)) {
      assert.equal(typeof value, 'string', `${name} is not a string`);
      assert.ok(value !== '', `${name} published empty`);
    }
  } finally {
    db.close();
  }
});

await check('global provider aliases pick the first filled stage when DEV_FLOW is empty', () => {
  const { db } = freshDb('published-global-fallback');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go');
    putSlot(db, 'IMPLEMENT_SPEC', 'primary', 'codex', 'openai');
    putSlot(db, 'GRILL', 'fallback_2', 'grok-build', 'xai');
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_PROVIDER'], 'opencode-go');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_1'], undefined);
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_2'], 'xai');
  } finally {
    db.close();
  }
});

await check('first-boot import accepts per-stage vars, provider-only, agent-only, model split and keys', () => {
  const { db } = freshDb('import-per-stage');
  try {
    const env = {
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'opencode-go',
      DEV_ENV_MODEL_GRILL: 'opencode-go/deepseek-v4.1-flash',
      DEV_ENV_EFFORT_GRILL: 'high',
      DEV_ENV_MODES_GRILL: 'fast',
      DEV_ENV_AGENT_FALLBACK_1_GRILL: 'pi',
      DEV_ENV_MODEL_FALLBACK_1_GRILL: 'openrouter/anthropic/claude-model',
      DEV_ENV_AGENT_IMPLEMENT_SPEC: 'claude-code',
      DEV_ENV_PROVIDER_CODE_REVIEW_LOOP: 'nousresearch/portal',
      DEV_ENV_MODEL_FALLBACK_2_CREATE_PR: 'nousresearch/portal/portal-model',
      OPENAI_API_KEY: KEY_A,
      OPENCODE_GO_API_KEY: KEY_OPENCODE_ALIAS,
      OPENCODE_API_KEY: '',
    };
    const result = deployImport.importDeployEnv(db, env, { log: () => {} });
    assert.equal(result.imported, true);
    assert.ok(result.written >= 5, 'expected import writes');

    const s = settings.getSettings(db);
    assert.equal(s.revision, 1);
    assert.equal(meta.readMeta(db, 'imported'), '1');
    assert.deepEqual(s.stages.GRILL.primary, {
      agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', effort: 'high', modes: ['fast'],
    });
    assert.deepEqual(s.stages.GRILL.fallback_1, {
      agent: 'pi', provider: 'openrouter', model: 'anthropic/claude-model', effort: null, modes: [],
    });
    assert.deepEqual(s.stages.IMPLEMENT_SPEC.primary, {
      agent: 'claude-code', provider: 'anthropic', model: null, effort: null, modes: [],
    });
    assert.deepEqual(s.stages.CODE_REVIEW_LOOP.primary, {
      agent: 'hermes', provider: 'nousresearch/portal', model: null, effort: null, modes: [],
    });
    assert.deepEqual(s.stages.CREATE_PR.fallback_2, {
      agent: 'hermes', provider: 'nousresearch/portal', model: 'portal-model', effort: null, modes: [],
    });
    assert.equal(s.stages.BABYSIT_PR.primary, null);

    secretEquals('openai imported key mismatch', s.keys.openai, true);
    secretEquals('opencode-go alias imported key mismatch', s.keys['opencode-go'], true);

    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_MODEL_FALLBACK_1_GRILL'], 'openrouter/anthropic/claude-model');
    assert.equal(vars['DEV_ENV_MODEL_FALLBACK_2_CREATE_PR'], 'nousresearch/portal/portal-model');
    assert.equal(vars['DEV_ENV_PROVIDER'], 'opencode-go');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_2'], 'nousresearch/portal');
    secretEquals('published openai key after import mismatch', vars['OPENAI_API_KEY'], KEY_A);
    secretEquals('published opencode-go documented key after alias import mismatch', vars['OPENCODE_API_KEY'], KEY_OPENCODE_ALIAS);

    // A later import attempt with changed env is ignored once imported.
    const again = deployImport.importDeployEnv(db, {
      DEV_ENV_AGENT_GRILL: 'claude-code',
      DEV_ENV_PROVIDER_GRILL: 'anthropic',
      OPENAI_API_KEY: KEY_B,
    }, { log: () => {} });
    assert.equal(again.imported, false);
    const after = settings.getSettings(db);
    assert.equal(after.revision, 1);
    assert.equal(after.stages.GRILL.primary.agent, 'opencode');
    const openaiRow = db.prepare("SELECT key_value FROM provider_keys WHERE provider = 'openai'").get();
    secretEquals('import overwrote openai key mismatch', openaiRow.key_value, KEY_A);
  } finally {
    db.close();
  }
});

await check('first-boot import advances an existing saved revision once instead of resetting it', () => {
  const { db: changing } = freshDb('import-existing-revision');
  try {
    meta.writeMeta(changing, 'revision', '4');
    const result = deployImport.importDeployEnv(changing, {
      DEV_ENV_AGENT_GRILL: 'opencode',
      OPENAI_API_KEY: KEY_A,
    }, { log: () => {} });
    assert.equal(result.imported, true);
    assert.equal(result.revision, 5);
    assert.equal(meta.readRevision(changing), 5);
    assert.equal(settings.getSettings(changing).revision, 5);
    assert.equal(meta.readMeta(changing, 'imported'), '1');
  } finally {
    changing.close();
  }

  const { db: empty } = freshDb('import-existing-revision-empty');
  try {
    meta.writeMeta(empty, 'revision', '4');
    const result = deployImport.importDeployEnv(empty, {}, { log: () => {} });
    assert.equal(result.imported, true);
    assert.equal(result.written, 0);
    assert.equal(result.revision, 4);
    assert.equal(meta.readRevision(empty), 4);
    assert.equal(meta.readMeta(empty, 'imported'), '1');
  } finally {
    empty.close();
  }
});

await check('failed import transaction leaves no marker and the next call retries', () => {
  const { db } = freshDb('import-retry');
  try {
    db.exec(
      "CREATE TRIGGER fail_import BEFORE INSERT ON slots BEGIN SELECT RAISE(ABORT, 'fixture import failure'); END;"
    );
    const logs = [];
    const env = {
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'opencode-go',
      OPENAI_API_KEY: KEY_A,
    };
    const failed = deployImport.importDeployEnv(db, env, { log: (message) => logs.push(String(message)) });
    assert.equal(failed.imported, false);
    assert.ok(failed.problem, 'failed import reported no problem');
    assert.equal(meta.readMeta(db, 'imported', ''), '');
    assert.equal(meta.readRevision(db), 0);
    assert.equal(settings.getSettings(db).stages.GRILL.primary, null);
    assert.equal(logs.join('\n').includes(KEY_A), false, 'failed import log leaked a key value');

    db.exec('DROP TRIGGER fail_import');
    const retried = deployImport.importDeployEnv(db, env, { log: () => {} });
    assert.equal(retried.imported, true);
    assert.equal(meta.readMeta(db, 'imported', ''), '1');
    const s = settings.getSettings(db);
    assert.equal(s.revision, 1);
    assert.equal(s.stages.GRILL.primary.agent, 'opencode');
    assert.equal(s.stages.GRILL.primary.provider, 'opencode-go');
    assert.equal(s.keys.openai, true);
  } finally {
    db.close();
  }
});

await check('legacy global provider position vars apply across stages and get favored agents', () => {
  const { db } = freshDb('import-global');
  try {
    const result = deployImport.importDeployEnv(db, {
      DEV_ENV_PROVIDER: 'openai',
      DEV_ENV_PROVIDER_FALLBACK_1: 'openrouter',
      DEV_ENV_PROVIDER_FALLBACK_2: 'anthropic',
    }, { log: () => {} });
    assert.equal(result.imported, true);
    const s = settings.getSettings(db);
    assert.equal(s.revision, 1);
    for (const stage of catalog.STAGES) {
      assert.equal(s.stages[stage].primary.agent, 'codex', `${stage} primary agent`);
      assert.equal(s.stages[stage].primary.provider, 'openai', `${stage} primary provider`);
      assert.equal(s.stages[stage].fallback_1.agent, 'pi', `${stage} fallback_1 agent`);
      assert.equal(s.stages[stage].fallback_1.provider, 'openrouter', `${stage} fallback_1 provider`);
      assert.equal(s.stages[stage].fallback_2.agent, 'claude-code', `${stage} fallback_2 agent`);
      assert.equal(s.stages[stage].fallback_2.provider, 'anthropic', `${stage} fallback_2 provider`);
    }
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_PROVIDER'], 'openai');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_1'], 'openrouter');
    assert.equal(vars['DEV_ENV_PROVIDER_FALLBACK_2'], 'anthropic');
    assert.equal(vars['DEV_ENV_AGENT_GRILL'], 'codex');
    assert.equal(vars['DEV_ENV_PROVIDER_BABYSIT_PR'], 'openai');
  } finally {
    db.close();
  }
});

await check('a deploy env that names only a provider gets the favored agent', () => {
  const { db } = freshDb('import-provider-only');
  try {
    deployImport.importDeployEnv(db, { DEV_ENV_PROVIDER: 'xai' }, { log: () => {} });
    const s = settings.getSettings(db);
    assert.equal(s.revision, 1);
    assert.deepEqual(s.warnings, []);
    for (const stage of catalog.STAGES) {
      assert.deepEqual(s.stages[stage].primary, {
        agent: 'grok-build', provider: 'xai', model: null, effort: null, modes: [],
      });
      assert.equal(s.stages[stage].fallback_1, null);
      assert.equal(s.stages[stage].fallback_2, null);
    }
  } finally {
    db.close();
  }
});

await check('import skips known-wrong slots by name and saves unverifiable values with warnings', () => {
  const { db } = freshDb('import-validation');
  try {
    const logs = [];
    const secretKey = 'sk-fixture451-unit-import-secret';
    const result = deployImport.importDeployEnv(db, {
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_DEV_FLOW: 'anthropic',
      DEV_ENV_AGENT_DEV_FLOW: 'opencode',
      DEV_ENV_AGENT_IMPLEMENT_SPEC: 'codex',
      DEV_ENV_MODEL_IMPLEMENT_SPEC: 'gpt-fixture',
      DEV_ENV_MODES_IMPLEMENT_SPEC: 'fast,ultrafast',
      DEV_ENV_AGENT_CREATE_PR: 'claude-code',
      DEV_ENV_EFFORT_CREATE_PR: 'ultra',
      DEV_ENV_AGENT_BABYSIT_PR: 'grok-build',
      DEV_ENV_MODEL_BABYSIT_PR: 'grok-4.7',
      DEV_ENV_MODES_BABYSIT_PR: 'fast',
      DEV_ENV_AGENT_CODE_REVIEW_LOOP: 'opencode',
      DEV_ENV_MODEL_CODE_REVIEW_LOOP: 'deepseek-v4.1-flash',
      DEV_ENV_MODES_CODE_REVIEW_LOOP: 'turbo',
      DEV_ENV_AGENT_FALLBACK_1_GRILL: 'mystery-agent',
      DEV_ENV_PROVIDER_FALLBACK_1_GRILL: 'mystery-provider',
      DEV_ENV_MODEL_FALLBACK_1_GRILL: 'mystery-model',
      DEV_ENV_EFFORT_FALLBACK_1_GRILL: 'high',
      DEV_ENV_MODES_FALLBACK_1_GRILL: 'fast',
      OPENAI_API_KEY: secretKey,
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(result.imported, true);
    assert.equal(result.written, 3);
    const s = settings.getSettings(db);
    assert.equal(s.revision, 1);
    assert.deepEqual(s.stages.GRILL.primary, {
      agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: [],
    });
    assert.deepEqual(s.stages.GRILL.fallback_1, {
      agent: 'mystery-agent',
      provider: 'mystery-provider',
      model: 'mystery-model',
      effort: 'high',
      modes: ['fast'],
    });
    for (const stage of ['DEV_FLOW', 'IMPLEMENT_SPEC', 'CREATE_PR', 'BABYSIT_PR', 'CODE_REVIEW_LOOP']) {
      assert.equal(s.stages[stage].primary, null, `${stage} known-wrong slot was imported`);
    }
    const slotWarnings = s.warnings
      .filter((w) => w.stage === 'GRILL' && w.position === 'fallback_1')
      .map((w) => ({ field: w.field, value: w.value, message: w.message }));
    slotWarnings.sort((a, b) => a.field.localeCompare(b.field));
    assert.deepEqual(slotWarnings, [
      { field: 'agent', value: 'mystery-agent', message: 'agent is not known' },
      { field: 'effort', value: 'high', message: 'effort support is not known' },
      { field: 'model', value: 'mystery-model', message: 'model could not be verified' },
      { field: 'modes', value: 'fast', message: 'mode support is not known' },
      { field: 'provider', value: 'mystery-provider', message: 'provider is not known' },
    ]);
    for (const w of s.warnings) {
      assert.deepEqual(
        Object.keys(w).sort(),
        ['field', 'message', 'position', 'stage', 'value'],
        'warning shape must match PATCH warnings'
      );
    }
    assert.equal(s.warnings.some((w) => w.stage !== 'GRILL'), false, 'skipped slots left warnings');
    const logText = logs.join('\n');
    for (const name of [
      'DEV_ENV_PROVIDER_DEV_FLOW',
      'DEV_ENV_MODES_IMPLEMENT_SPEC',
      'DEV_ENV_EFFORT_CREATE_PR',
      'DEV_ENV_MODES_BABYSIT_PR',
      'DEV_ENV_MODES_CODE_REVIEW_LOOP',
    ]) {
      assert.ok(logText.includes(name), `skip log did not name ${name}`);
    }
    assert.equal(logText.includes(secretKey), false, 'import log leaked a provider key value');
    const vars = publishedEnv.publishedVariables(db);
    secretEquals('valid provider key still imported', vars['OPENAI_API_KEY'], secretKey);
    assert.equal(vars['DEV_ENV_AGENT_GRILL'], 'opencode');
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_AGENT_DEV_FLOW'), false);
  } finally {
    db.close();
  }
});

await check('import refusal skip log names variable and fixed reason without slot values', () => {
  const { db } = freshDb('import-refusal-log');
  try {
    const logs = [];
    const markers = {
      DEV_ENV_MODEL_GRILL: 'marker-model-grill',
      DEV_ENV_EFFORT_GRILL: 'marker-effort-grill',
      DEV_ENV_MODES_GRILL: 'marker-mode-grill',
      DEV_ENV_MODEL_DEV_FLOW: 'marker-model-dev-flow',
      DEV_ENV_EFFORT_DEV_FLOW: 'marker-effort-dev-flow',
      DEV_ENV_MODES_DEV_FLOW: 'marker-mode-dev-flow',
      DEV_ENV_MODEL_IMPLEMENT_SPEC: 'marker-model-implement-spec',
      DEV_ENV_MODES_IMPLEMENT_SPEC: 'marker-mode-implement-spec',
    };
    const result = deployImport.importDeployEnv(db, {
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'anthropic',
      ...markers,
      DEV_ENV_AGENT_DEV_FLOW: 'claude-code',
      DEV_ENV_PROVIDER_DEV_FLOW: 'anthropic',
      DEV_ENV_AGENT_IMPLEMENT_SPEC: 'opencode',
      DEV_ENV_PROVIDER_IMPLEMENT_SPEC: 'opencode-go',
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(result.imported, true);
    assert.equal(result.written, 0);
    assert.deepEqual(logs, [
      'ignored deploy env slot GRILL primary (DEV_ENV_PROVIDER_GRILL): provider is not supported by agent',
      'ignored deploy env slot DEV_FLOW primary (DEV_ENV_EFFORT_DEV_FLOW): effort is not supported',
      'ignored deploy env slot IMPLEMENT_SPEC primary (DEV_ENV_MODES_IMPLEMENT_SPEC): modes are not supported',
    ]);
    const logText = logs.join('\n');
    for (const marker of Object.values(markers)) {
      assert.equal(logText.includes(marker), false, `skip log leaked slot value ${marker}`);
    }
    assert.equal(
      logText.includes('provider anthropic is not supported by agent opencode'),
      false,
      'skip log leaked the provider refusal message'
    );
    assert.equal(settings.getSettings(db).stages.IMPLEMENT_SPEC.primary, null);
  } finally {
    db.close();
  }
});

await check('import and publication canonicalize effort values and apply declared aliases', () => {
  const { db } = freshDb('import-effort-canonical');
  try {
    const logs = [];
    const result = deployImport.importDeployEnv(db, {
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'opencode-go',
      DEV_ENV_EFFORT_GRILL: 'HIGH',
      DEV_ENV_AGENT_FALLBACK_1_GRILL: 'opencode',
      DEV_ENV_PROVIDER_FALLBACK_1_GRILL: 'opencode-go',
      DEV_ENV_EFFORT_FALLBACK_1_GRILL: 'OFF',
      DEV_ENV_AGENT_FALLBACK_2_GRILL: 'pi',
      DEV_ENV_PROVIDER_FALLBACK_2_GRILL: 'openrouter',
      DEV_ENV_EFFORT_FALLBACK_2_GRILL: 'OFF',
      DEV_ENV_AGENT_DEV_FLOW: 'pi',
      DEV_ENV_PROVIDER_DEV_FLOW: 'openrouter',
      DEV_ENV_EFFORT_DEV_FLOW: 'NONE',
      DEV_ENV_AGENT_FALLBACK_1_DEV_FLOW: 'claude-code',
      DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW: 'ULTRA',
      DEV_ENV_AGENT_IMPLEMENT_SPEC: 'opencode',
      DEV_ENV_PROVIDER_IMPLEMENT_SPEC: 'opencode-go',
      DEV_ENV_EFFORT_IMPLEMENT_SPEC: '   ',
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(result.imported, true);
    const s = settings.getSettings(db);
    assert.equal(s.stages.GRILL.primary.effort, 'high');
    assert.equal(s.stages.GRILL.fallback_1.effort, 'none');
    assert.equal(s.stages.GRILL.fallback_2.effort, 'off');
    assert.equal(s.stages.DEV_FLOW.primary.effort, 'off');
    assert.equal(s.stages.DEV_FLOW.fallback_1, null);
    assert.deepEqual(s.stages.IMPLEMENT_SPEC.primary, {
      agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: [],
    });
    assert.deepEqual(s.warnings, []);
    const settingsText = JSON.stringify(s);
    for (const forbidden of ['HIGH', 'OFF', 'NONE', 'ULTRA']) {
      assert.equal(settingsText.includes(forbidden), false, `settings leaked ${forbidden}`);
    }
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_EFFORT_GRILL'], 'high');
    assert.equal(vars['DEV_ENV_EFFORT_FALLBACK_1_GRILL'], 'none');
    assert.equal(vars['DEV_ENV_EFFORT_FALLBACK_2_GRILL'], 'off');
    assert.equal(vars['DEV_ENV_EFFORT_DEV_FLOW'], 'off');
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW'), false);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_EFFORT_IMPLEMENT_SPEC'), false);
    assert.equal(JSON.stringify(vars).includes('HIGH'), false);
    const logText = logs.join('\n');
    assert.ok(logText.includes('DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW'), 'skip log did not name unsupported effort variable');
    assert.ok(logText.includes('DEV_ENV_EFFORT_IMPLEMENT_SPEC'), 'empty effort log did not name variable');
  } finally {
    db.close();
  }
});

await check('publication canonicalizes stored effort values and applies aliases', () => {
  const { db } = freshDb('publish-effort-canonical');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go', null, 'HIGH');
    putSlot(db, 'GRILL', 'fallback_1', 'opencode', 'opencode-go', null, 'off');
    putSlot(db, 'GRILL', 'fallback_2', 'pi', 'openrouter', null, 'none');
    putSlot(db, 'DEV_FLOW', 'primary', 'pi', 'openrouter', null, 'OFF');
    const s = settings.getSettings(db);
    assert.equal(s.stages.GRILL.primary.effort, 'high');
    assert.equal(s.stages.GRILL.fallback_1.effort, 'none');
    assert.equal(s.stages.GRILL.fallback_2.effort, 'off');
    assert.equal(s.stages.DEV_FLOW.primary.effort, 'off');
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(vars['DEV_ENV_EFFORT_GRILL'], 'high');
    assert.equal(vars['DEV_ENV_EFFORT_FALLBACK_1_GRILL'], 'none');
    assert.equal(vars['DEV_ENV_EFFORT_FALLBACK_2_GRILL'], 'off');
    assert.equal(vars['DEV_ENV_EFFORT_DEV_FLOW'], 'off');
  } finally {
    db.close();
  }
});

await check('first-boot import honors lowered SESSION_ENV_MAX_LINE for chain values and keys', () => {
  const { db } = freshDb('import-max-line');
  try {
    const logs = [];
    const maxLine = 64;
    const overlongKey = `sk-fixture451-maxline-${'k'.repeat(100)}`;
    const shortKey = 'sk-fixture451-maxline-ok';
    const overlongModel = `opencode-go/${'m'.repeat(60)}`;
    const overlongAgent = `agent-${'a'.repeat(80)}`;
    const result = deployImport.importDeployEnv(db, {
      SESSION_ENV_MAX_LINE: String(maxLine),
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'opencode-go',
      DEV_ENV_MODEL_GRILL: overlongModel,
      DEV_ENV_AGENT_FALLBACK_1_GRILL: overlongAgent,
      OPENAI_API_KEY: overlongKey,
      ANTHROPIC_API_KEY: shortKey,
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(result.imported, true);
    const s = settings.getSettings(db);
    assert.deepEqual(s.stages.GRILL.primary, {
      agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: [],
    });
    assert.equal(s.stages.GRILL.fallback_1, null);
    assert.equal(s.keys.openai, false);
    assert.equal(s.keys.anthropic, true);
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(Object.hasOwn(vars, 'OPENAI_API_KEY'), false);
    assert.equal(vars['ANTHROPIC_API_KEY'], shortKey);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODEL_GRILL'), false);
    const logText = logs.join('\n');
    for (const name of ['DEV_ENV_MODEL_GRILL', 'DEV_ENV_AGENT_FALLBACK_1_GRILL', 'OPENAI_API_KEY']) {
      assert.ok(logText.includes(name), `import log did not name ${name}`);
    }
    assert.equal(logText.includes(overlongKey), false, 'import log leaked over-long key');
    assert.equal(logText.includes(overlongModel), false, 'import log leaked over-long model');
  } finally {
    db.close();
  }
});

await check('first-boot import validates published model values against SESSION_ENV_MAX_LINE', () => {
  const { db } = freshDb('import-published-max-line');
  try {
    const logs = [];
    const result = deployImport.importDeployEnv(db, {
      SESSION_ENV_MAX_LINE: '64',
      DEV_ENV_AGENT_GRILL: 'opencode',
      DEV_ENV_PROVIDER_GRILL: 'opencode-go',
      // Raw model line fits; published opencode-go/<model> line is over 64 bytes.
      DEV_ENV_MODEL_GRILL: 'm'.repeat(40),
      DEV_ENV_AGENT_FALLBACK_1_GRILL: 'opencode',
      DEV_ENV_PROVIDER_FALLBACK_1_GRILL: 'opencode-go',
      // Raw model line fits; published opencode-go/<model>-fast is over 64 bytes.
      DEV_ENV_MODEL_FALLBACK_1_GRILL: 'n'.repeat(30),
      DEV_ENV_MODES_FALLBACK_1_GRILL: 'fast',
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(result.imported, true);
    const s = settings.getSettings(db);
    assert.deepEqual(s.stages.GRILL.primary, {
      agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: [],
    });
    assert.deepEqual(s.stages.GRILL.fallback_1, {
      agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: ['fast'],
    });
    const vars = publishedEnv.publishedVariables(db);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODEL_GRILL'), false);
    assert.equal(Object.hasOwn(vars, 'DEV_ENV_MODEL_FALLBACK_1_GRILL'), false);
    assert.equal(vars['DEV_ENV_MODES_FALLBACK_1_GRILL'], 'fast');
    const logText = logs.join('\n');
    for (const name of ['DEV_ENV_MODEL_GRILL', 'DEV_ENV_MODEL_FALLBACK_1_GRILL']) {
      assert.ok(logText.includes(name), `import log did not name ${name}`);
    }
    assert.equal(logText.includes('m'.repeat(40)), false, 'import log leaked over-long model');
    assert.equal(logText.includes('n'.repeat(30)), false, 'import log leaked over-long model');
  } finally {
    db.close();
  }

  const invalid = freshDb('import-published-provider');
  try {
    const logs = [];
    deployImport.importDeployEnv(invalid.db, {
      DEV_ENV_AGENT_GRILL: 'opencode',
      // Raw model line fits; resolved provider ends with a trailing backslash.
      DEV_ENV_MODEL_GRILL: 'bad\\/model',
    }, { log: (message) => logs.push(String(message)) });
    assert.equal(settings.getSettings(invalid.db).stages.GRILL.primary, null);
    assert.ok(logs.join('\n').includes('DEV_ENV_PROVIDER_GRILL'));
  } finally {
    invalid.db.close();
  }
});

await check('empty or odd import writes nothing, still marks imported, and never throws', () => {
  const { db } = freshDb('import-empty');
  try {
    const empty = deployImport.importDeployEnv(db, {}, { log: () => {} });
    assert.equal(empty.imported, true);
    assert.equal(empty.written, 0);
    assert.equal(meta.readRevision(db), 0);
    assert.equal(meta.readMeta(db, 'imported'), '1');

    const ignored = deployImport.importDeployEnv(db, { DEV_ENV_PROVIDER: 'openai' }, { log: () => {} });
    assert.equal(ignored.imported, false);
    assert.equal(settings.getSettings(db).revision, 0);

    const oddRoot = path.join(fix, 'unit', 'import-odd');
    fs.rmSync(oddRoot, { recursive: true, force: true });
    const odd = storage.openSettingsDb({ volumeRoot: oddRoot, env: {} });
    try {
      let threw = false;
      try {
        deployImport.importDeployEnv(odd.db, {
          DEV_ENV_AGENT_NOT_A_STAGE: 'claude-code',
          DEV_ENV_AGENT_GRILL: 'bad\nvalue',
          DEV_ENV_PROVIDER_GRILL: 'bad#value',
          OPENAI_API_KEY: 'sk-fixture451-bad\nkey',
          OPENCODE_GO_API_KEY: 'sk-fixture451-bad\\',
        }, { log: () => {} });
      } catch {
        threw = true;
      }
      assert.equal(threw, false, 'odd deploy env import threw');
      assert.equal(meta.readRevision(odd.db), 0);
      assert.equal(settings.getSettings(odd.db).stages.GRILL.primary, null);
      assert.equal(settings.getSettings(odd.db).keys.openai, false);
    } finally {
      odd.db.close();
    }
  } finally {
    db.close();
  }
});

function request(port, method, pathname, token, body) {
  return new Promise((resolve, reject) => {
    const data = body === undefined ? null : JSON.stringify(body);
    const req = http.request({
      host: '127.0.0.1',
      port,
      method,
      path: pathname,
      headers: {
        Authorization: `Bearer ${token}`,
        ...(data
          ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(data) }
          : {}),
      },
    }, (res) => {
      const chunks = [];
      res.on('data', (chunk) => chunks.push(chunk));
      res.on('end', () => resolve({
        status: res.statusCode,
        text: Buffer.concat(chunks).toString('utf8'),
      }));
    });
    req.on('error', reject);
    if (data) req.write(data);
    req.end();
  });
}

await check('direct request handlers fire per-handler env publish hooks without global leakage', async () => {
  const entrypoint = path.join(dir, 'entrypoint.sh');
  const setup = (name) => {
    const root = path.join(fix, 'unit', name);
    fs.rmSync(root, { recursive: true, force: true });
    fs.mkdirSync(root, { recursive: true });
    const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
    assert.equal(opened.ok, true);
    const env = {
      SESSION_ENV_FILE: path.join(root, 'env'),
      SETTINGS_API_STATUS_FILE: path.join(root, 'status.json'),
      SETTINGS_API_ENTRYPOINT: entrypoint,
      DEVSERVER_VERSION: '2.0.0',
      DEV_SERVER_TOOLCHAIN: path.join(fix, 'toolchain.env'),
    };
    return { root, opened, env };
  };
  const a = setup('handler-a');
  const b = setup('handler-b');
  const tokenA = 'unit-token-451-a';
  const tokenB = 'unit-token-451-b';
  const srvA = http.createServer(server.createRequestHandler({ token: tokenA, opened: a.opened, env: a.env }));
  const srvB = http.createServer(server.createRequestHandler({ token: tokenB, opened: b.opened, env: b.env }));
  try {
    await new Promise((resolve) => srvA.listen(0, '127.0.0.1', resolve));
    await new Promise((resolve) => srvB.listen(0, '127.0.0.1', resolve));
    // Both handlers exist before either request, so a shared global hook or
    // captured env would write to the wrong root.
    const resA = await request(srvA.address().port, 'PUT', '/v1/keys/openai', tokenA, { key: KEY_A });
    assert.equal(resA.status, 200);
    assert.equal(resA.text.includes(KEY_A), false, 'handler A response leaked key');
    const fileA = fs.readFileSync(a.env.SESSION_ENV_FILE, 'utf8');
    assert.ok(fileA.includes(`OPENAI_API_KEY=${KEY_A}\n`), 'handler A did not publish key');
    const statusA = JSON.parse(fs.readFileSync(a.env.SETTINGS_API_STATUS_FILE, 'utf8'));
    assert.equal(statusA.savedRevision, 1);
    assert.equal(statusA.publishedRevision, 1);

    const resB = await request(srvB.address().port, 'PUT', '/v1/keys/anthropic', tokenB, { key: KEY_ANTHROPIC });
    assert.equal(resB.status, 200);
    assert.equal(resB.text.includes(KEY_ANTHROPIC), false, 'handler B response leaked key');
    const fileB = fs.readFileSync(b.env.SESSION_ENV_FILE, 'utf8');
    assert.ok(fileB.includes(`ANTHROPIC_API_KEY=${KEY_ANTHROPIC}\n`), 'handler B did not publish key');
    assert.equal(fileB.includes(KEY_A), false, 'handler B leaked key from handler A');
    const fileAAfter = fs.readFileSync(a.env.SESSION_ENV_FILE, 'utf8');
    assert.equal(fileAAfter, fileA, 'handler A env changed after handler B request');
    assert.equal(fileAAfter.includes(KEY_ANTHROPIC), false, 'handler A got handler B key');
  } finally {
    await new Promise((resolve) => srvA.close(resolve));
    await new Promise((resolve) => srvB.close(resolve));
    a.opened.db.close();
    b.opened.db.close();
  }
});

await check('publishSessionEnv records failure in status and clears it on recovery', () => {
  const { db, root } = freshDb('publish-failure-unit');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go');
    db.prepare('INSERT INTO provider_keys(provider, key_value) VALUES (?, ?)').run('openai', KEY_A);
    meta.writeMeta(db, 'revision', '1');
    const blocked = path.join(root, 'blocked-parent');
    fs.writeFileSync(blocked, 'block session env writes\n');
    const env = {
      SESSION_ENV_FILE: path.join(blocked, 'env'),
      SETTINGS_API_STATUS_FILE: path.join(root, 'status.json'),
      SETTINGS_API_ENTRYPOINT: path.join(fix, 'unit', 'entrypoint-fixture.sh'),
      DEVSERVER_VERSION: '2.0.0',
      DEV_SERVER_TOOLCHAIN: path.join(fix, 'toolchain.env'),
    };
    const failed = publishEnv.publishSessionEnv({ db, env, log: () => {} });
    assert.equal(failed.ok, false, 'blocked publish reported success');
    assert.ok(failed.problem.includes('session env write failed'), 'problem does not name publish failure');
    assert.equal(failed.problem.includes(KEY_A), false, 'publish problem leaked provider key');
    const status = statusFile.buildStatus(db, { env });
    assert.equal(status.ok, false, 'status ok after failed publish');
    assert.ok(status.problem.includes('session env write failed'), 'status problem missing');
    assert.equal(status.problemKind, 'publish', 'publish failure status is not marked publish');
    assert.equal(status.savedRevision, 1);
    assert.equal(status.publishedRevision, 0);
    assert.notEqual(status.hcRefresh.state, 'applied', 'status claimed hcRefresh applied after failed publish');
    const persistedHc = meta.readHcRefresh(db);
    assert.equal(persistedHc.state, 'problem', 'publish failure not persisted in hc refresh state');
    assert.equal(persistedHc.reason, status.problem, 'persisted hc reason differs from publish problem');
    const fileStatus = JSON.parse(fs.readFileSync(env.SETTINGS_API_STATUS_FILE, 'utf8'));
    assert.equal(fileStatus.ok, false);
    assert.ok(fileStatus.problem.includes('session env write failed'));

    fs.rmSync(blocked);
    fs.mkdirSync(blocked);
    const recovered = publishEnv.publishSessionEnv({ db, env, log: () => {} });
    assert.equal(recovered.ok, true, 'publish did not recover');
    const after = statusFile.buildStatus(db, { env });
    assert.equal(after.ok, true, 'status not healthy after recovery');
    assert.equal(after.problem, undefined, 'status kept publish problem after recovery');
    assert.equal(after.savedRevision, 1);
    assert.equal(after.publishedRevision, 1);
    assert.notEqual(after.hcRefresh.state, 'applied', 'recovered status claimed applied before refresh');
    assert.ok(fs.readFileSync(env.SESSION_ENV_FILE, 'utf8').includes(`OPENAI_API_KEY=${KEY_A}`));
    assert.equal(fs.readFileSync(env.SETTINGS_API_STATUS_FILE, 'utf8').includes(KEY_A), false);
  } finally {
    db.close();
  }
});

await check('publishSessionEnv records status-file write failure after successful publish', () => {
  const { db, root } = freshDb('publish-status-fail-unit');
  try {
    putSlot(db, 'GRILL', 'primary', 'opencode', 'opencode-go');
    meta.writeMeta(db, 'revision', '1');
    const blockedStatusParent = path.join(root, 'blocked-status-parent');
    fs.writeFileSync(blockedStatusParent, 'block status file writes\n');
    const env = {
      SESSION_ENV_FILE: path.join(root, 'env'),
      SETTINGS_API_STATUS_FILE: path.join(blockedStatusParent, 'status.json'),
      SETTINGS_API_ENTRYPOINT: path.join(fix, 'unit', 'entrypoint-fixture.sh'),
      DEVSERVER_VERSION: '2.0.0',
      DEV_SERVER_TOOLCHAIN: path.join(fix, 'toolchain.env'),
    };
    const failed = publishEnv.publishSessionEnv({ db, env, log: () => {} });
    assert.equal(failed.ok, false, 'blocked status write reported success');
    assert.ok(failed.problem.includes('status file'), 'problem does not name the status file failure');
    const status = statusFile.buildStatus(db, { env });
    assert.equal(status.ok, false, 'status ok:true after status file write failure');
    assert.equal(status.problemKind, 'publish', 'status-file failure not marked publish');
    assert.ok(status.problem.includes('status file'));
    assert.equal(status.savedRevision, 1);
    assert.equal(status.publishedRevision, 1, 'successful session env publish was not persisted');
    assert.equal(status.hcRefresh.state, 'problem', 'status claimed healthy refresh after status failure');
    assert.ok(
      fs.readFileSync(env.SESSION_ENV_FILE, 'utf8').includes('DEV_ENV_AGENT_GRILL=opencode'),
      'session env was not published'
    );
    fs.rmSync(blockedStatusParent);
    fs.mkdirSync(blockedStatusParent);
    const recovered = publishEnv.publishSessionEnv({ db, env, log: () => {} });
    assert.equal(recovered.ok, true, 'status-file failure did not recover');
    const after = statusFile.buildStatus(db, { env });
    assert.equal(after.ok, true, 'status stayed failed after recovery');
    assert.equal(after.problem, undefined, 'recovered status kept problem');
    assert.equal(after.publishedRevision, 1);
    assert.equal(JSON.parse(fs.readFileSync(env.SETTINGS_API_STATUS_FILE, 'utf8')).ok, true);
  } finally {
    db.close();
  }
});

await check('buildStatus never reports applied while saved revision is unpublished', () => {
  const { db, root } = freshDb('status-unpublished');
  try {
    meta.writeMeta(db, 'revision', '2');
    meta.writeMeta(db, 'published_revision', '1');
    meta.writeMeta(db, 'hc_refresh_state', 'applied');
    meta.writeMeta(db, 'hc_refresh_reason', '');
    const status = statusFile.buildStatus(db, { env: { DEVSERVER_VERSION: '2.0.0' } });
    assert.equal(status.savedRevision, 2);
    assert.equal(status.publishedRevision, 1);
    assert.notEqual(status.hcRefresh.state, 'applied', 'status claimed applied while saved revision was unpublished');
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

# ---- shell helpers -----------------------------------------------------------
ENV_PARAMS=(
  DEV_ENV_AGENT_GRILL=opencode
  DEV_ENV_PROVIDER_GRILL=opencode-go
  DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash
  DEV_ENV_EFFORT_GRILL=high
  DEV_ENV_MODES_GRILL=fast
  DEV_ENV_AGENT_FALLBACK_1_GRILL=pi
  DEV_ENV_PROVIDER_FALLBACK_1_GRILL=openrouter
  DEV_ENV_MODEL_FALLBACK_1_GRILL=openrouter/anthropic/claude-model
  DEV_ENV_AGENT_DEV_FLOW=codex
  DEV_ENV_PROVIDER_DEV_FLOW=openai
  DEV_ENV_MODEL_DEV_FLOW=openai/gpt-fixture
  DEV_ENV_AGENT_FALLBACK_2_DEV_FLOW=hermes
  DEV_ENV_PROVIDER_FALLBACK_2_DEV_FLOW=nousresearch/portal
  DEV_ENV_MODEL_FALLBACK_2_DEV_FLOW=nousresearch/portal/portal-model
  OPENAI_API_KEY="$OPENAI_KEY_A"
  ANTHROPIC_API_KEY="$ANTHROPIC_KEY"
  OPENROUTER_API_KEY="$OPENROUTER_KEY"
  XAI_API_KEY="$XAI_KEY"
  COPILOT_GITHUB_TOKEN="$COPILOT_KEY"
  OPENCODE_GO_API_KEY="$OPENCODE_ALIAS_KEY"
  GH_TOKEN="$GH_VALUE"
  GITHUB_TOKEN="$GITHUB_VALUE"
  GEMINI_API_KEY="$GEMINI_VALUE"
  CLAUDE_CODE_OAUTH_TOKEN="$CLAUDE_OAUTH_VALUE"
  COPILOT_PROVIDER_BASE_URL="$COPILOT_BASE_VALUE"
  COPILOT_MODEL="$COPILOT_MODEL_VALUE"
  PI_MODEL="$PI_VALUE"
)

run_publish_env_with_record() { # <record> <root> <env-file> <status-file> <log> [--entrypoint <path>] [env assignment...]
  local record="$1" root="$2" envfile="$3" statusfile="$4" log="$5"
  shift 5
  local entrypoint="$DIR/entrypoint.sh"
  if [ "${1:-}" = "--entrypoint" ]; then
    entrypoint="$2"
    shift 2
  fi
  env DEVSERVER_API_TOKEN="$TOKEN" "$@" \
    "$NODE_BIN" "$DIR/docker/settings-api/publish-env.mjs" \
    --entrypoint "$entrypoint" \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --session-env-file "$envfile" \
    --status-file "$statusfile" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --toolchain-file "$record" >"$log" 2>&1
}
run_publish_env() { # <root> <env-file> <status-file> <log> [env assignment...]
  local root="$1" envfile="$2" statusfile="$3" log="$4"
  shift 4
  run_publish_env_with_record "$TOOLCHAIN_RECORD" "$root" "$envfile" "$statusfile" "$log" "$@"
}

expect_env_lines() { # <label> <env-file> <line...>
  local label="$1" file="$2" want got
  shift 2
  want="$(printf '%s\n' "$@" | LC_ALL=C sort)"
  got="$(LC_ALL=C sort "$file" 2>/dev/null || true)"
  if [ "$want" = "$got" ]; then
    ok "$label"
  else
    bad "$label: expected [$(printf '%s' "$want" | tr '\n' '|')] got [$(printf '%s' "$got" | tr '\n' '|')]"
  fi
}

db_meta() { # <db> <key>
  "$NODE_BIN" -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const row = db.prepare("SELECT value FROM meta WHERE key = ?").get(process.argv[2]);
    db.close();
    if (row) process.stdout.write(String(row.value));
  ' "$1" "$2"
}

status_has() { # <status-file> <jq filter>
  jq -e "$2" "$1" >/dev/null 2>&1
}

assert_no_secrets_in() { # <label> <file> [secrets...]
  local label="$1" file="$2" secret leaked=0
  shift 2
  for secret in "$@"; do
    [ -n "$secret" ] || continue
    if grep -qF -- "$secret" "$file" 2>/dev/null; then
      leaked=1
    fi
  done
  [ "$leaked" -eq 0 ] && ok "$label" || bad "$label leaked a fake secret"
}

# ---- 1. first-boot import and published session env -------------------------
echo "== first-boot import, published variables and deploy env ignored after ==="
ROOT1="$FIX/vol1"
ENV1="$FIX/run/env1"
STATUS1="$FIX/run/status1.json"
LOG1="$FIX/publish1.log"
run_publish_env "$ROOT1" "$ENV1" "$STATUS1" "$LOG1" "${ENV_PARAMS[@]}"
rc=$?
[ "$rc" -eq 0 ] && ok "publish-env exits 0 on first boot with deploy env" \
  || { bad "first-boot publish-env exit $rc"; show_file_redacted "$LOG1"; }
[ "$(stat -c '%a' "$ENV1" 2>/dev/null)" = 600 ] \
  && ok "first-boot session env file mode 0600" \
  || bad "first-boot session env mode is $(stat -c '%a' "$ENV1" 2>/dev/null)"

expected_lines=(
  "DEV_ENV_AGENT_GRILL=opencode"
  "DEV_ENV_PROVIDER_GRILL=opencode-go"
  "DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash-fast"
  "DEV_ENV_EFFORT_GRILL=high"
  "DEV_ENV_AGENT_FALLBACK_1_GRILL=pi"
  "DEV_ENV_PROVIDER_FALLBACK_1_GRILL=openrouter"
  "DEV_ENV_MODEL_FALLBACK_1_GRILL=openrouter/anthropic/claude-model"
  "DEV_ENV_AGENT_DEV_FLOW=codex"
  "DEV_ENV_PROVIDER_DEV_FLOW=openai"
  "DEV_ENV_MODEL_DEV_FLOW=openai/gpt-fixture"
  "DEV_ENV_AGENT_FALLBACK_2_DEV_FLOW=hermes"
  "DEV_ENV_PROVIDER_FALLBACK_2_DEV_FLOW=nousresearch/portal"
  "DEV_ENV_MODEL_FALLBACK_2_DEV_FLOW=nousresearch/portal/portal-model"
  "DEV_ENV_PROVIDER=openai"
  "DEV_ENV_PROVIDER_FALLBACK_1=openrouter"
  "DEV_ENV_PROVIDER_FALLBACK_2=nousresearch/portal"
  "OPENAI_API_KEY=$OPENAI_KEY_A"
  "ANTHROPIC_API_KEY=$ANTHROPIC_KEY"
  "OPENROUTER_API_KEY=$OPENROUTER_KEY"
  "XAI_API_KEY=$XAI_KEY"
  "COPILOT_GITHUB_TOKEN=$COPILOT_KEY"
  "OPENCODE_API_KEY=$OPENCODE_ALIAS_KEY"
  "GH_TOKEN=$GH_VALUE"
  "GITHUB_TOKEN=$GITHUB_VALUE"
  "GEMINI_API_KEY=$GEMINI_VALUE"
  "CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_OAUTH_VALUE"
  "COPILOT_PROVIDER_BASE_URL=$COPILOT_BASE_VALUE"
  "COPILOT_MODEL=$COPILOT_MODEL_VALUE"
  "PI_MODEL=$PI_VALUE"
  "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"
)
for line in "${expected_lines[@]}"; do
  grep -qxF -- "$line" "$ENV1" 2>/dev/null \
    && ok "first-boot session env line ${line%%=*}" \
    || bad "first-boot session env missing ${line%%=*}"
done
for omitted in DEV_ENV_MODES_GRILL DEV_ENV_EFFORT_FALLBACK_1_GRILL \
  DEV_ENV_MODES_FALLBACK_1_GRILL DEV_ENV_MODEL_IMPLEMENT_SPEC \
  DEV_ENV_EFFORT_DEV_FLOW_EMPTY; do
  ! grep -q "^${omitted}=" "$ENV1" 2>/dev/null \
    && ok "empty value omits $omitted" || bad "empty value published $omitted"
done
! grep -q '^DEVSERVER_' "$ENV1" 2>/dev/null \
  && ok "DEVSERVER_* names never reach session env" \
  || bad "DEVSERVER_* written to session env"

[ "$(db_meta "$ROOT1/.dev-server/api/settings.db" revision)" = 1 ] \
  && [ "$(db_meta "$ROOT1/.dev-server/api/settings.db" published_revision)" = 1 ] \
  && [ "$(db_meta "$ROOT1/.dev-server/api/settings.db" imported)" = 1 ] \
  && ok "first-boot import sets revision/published_revision 1 and imported marker" \
  || bad "first-boot DB meta mismatch"
status_has "$STATUS1" '.ok == true and .savedRevision == 1 and .publishedRevision == 1' \
  && ok "first-boot status file reports saved and published revision 1" \
  || bad "first-boot status file: $(redact "$(cat "$STATUS1" 2>/dev/null)")"
assert_no_secrets_in "first-boot publish log carries no token or key" "$LOG1" \
  "$TOKEN" "$DEPLOY_TOKEN" "$OPENAI_KEY_A" "$ANTHROPIC_KEY" "$OPENCODE_ALIAS_KEY"

# Recreate with an old/changed deploy env: managed names must stay from DB.
OLD_GH_VALUE='gh-fixture451-stale-new'
SENSITIVE+=("$OLD_GH_VALUE")
ROOT1_ENV_OLD=(
  DEV_ENV_AGENT_GRILL=claude-code
  DEV_ENV_PROVIDER_GRILL=anthropic
  DEV_ENV_PROVIDER=anthropic
  OPENAI_API_KEY="$OPENAI_KEY_B"
  OPENCODE_API_KEY="$OPENAI_KEY_B"
  ANTHROPIC_API_KEY="$OPENAI_KEY_B"
  GH_TOKEN="$OLD_GH_VALUE"
  GEMINI_API_KEY="$GEMINI_VALUE"
)
LOG1B="$FIX/publish1b.log"
run_publish_env "$ROOT1" "$ENV1" "$STATUS1" "$LOG1B" "${ROOT1_ENV_OLD[@]}"
rc=$?
[ "$rc" -eq 0 ] && ok "recreate publish-env exits 0" \
  || { bad "recreate publish-env exit $rc"; show_file_redacted "$LOG1B"; }
grep -qxF -- "DEV_ENV_AGENT_GRILL=opencode" "$ENV1" \
  && grep -qxF -- "DEV_ENV_PROVIDER_GRILL=opencode-go" "$ENV1" \
  && grep -qxF -- "DEV_ENV_PROVIDER=openai" "$ENV1" \
  && ok "managed values keep the DB value when a recreate has changed deploy env" \
  || bad "recreate deploy env overwrote managed values"
grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$ENV1" \
  && grep -qxF -- "OPENCODE_API_KEY=$OPENCODE_ALIAS_KEY" "$ENV1" \
  && ok "provider keys keep the DB value when a recreate has changed deploy env" \
  || bad "recreate deploy env overwrote provider keys"
grep -qxF -- "GH_TOKEN=$OLD_GH_VALUE" "$ENV1" \
  && ok "unmanaged GH_TOKEN still follows deploy env on recreate" \
  || bad "unmanaged GH_TOKEN did not follow deploy env"
grep -qxF -- "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE" "$ENV1" \
  && ok "recreate keeps the record skill path" \
  || bad "recreate lost the record skill path"
[ "$(db_meta "$ROOT1/.dev-server/api/settings.db" revision)" = 1 ] \
  && [ "$(db_meta "$ROOT1/.dev-server/api/settings.db" published_revision)" = 1 ] \
  && ok "ignored recreate deploy env keeps revision and published_revision" \
  || bad "ignored recreate changed revisions"

# ---- 1b. first-boot import canonical effort values ---------------------------
echo "== first-boot import canonicalizes effort values and skips unsupported ones =="
ROOT_EFFORT="$FIX/vol-effort"
ENV_EFFORT="$FIX/run/env-effort"
STATUS_EFFORT="$FIX/run/status-effort.json"
LOG_EFFORT="$FIX/publish-effort.log"
run_publish_env "$ROOT_EFFORT" "$ENV_EFFORT" "$STATUS_EFFORT" "$LOG_EFFORT" \
  "DEV_ENV_AGENT_GRILL=opencode" \
  "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_EFFORT_GRILL=HIGH" \
  "DEV_ENV_AGENT_FALLBACK_1_GRILL=opencode" \
  "DEV_ENV_PROVIDER_FALLBACK_1_GRILL=opencode-go" \
  "DEV_ENV_EFFORT_FALLBACK_1_GRILL=OFF" \
  "DEV_ENV_AGENT_FALLBACK_2_GRILL=pi" \
  "DEV_ENV_PROVIDER_FALLBACK_2_GRILL=openrouter" \
  "DEV_ENV_EFFORT_FALLBACK_2_GRILL=OFF" \
  "DEV_ENV_AGENT_DEV_FLOW=pi" \
  "DEV_ENV_PROVIDER_DEV_FLOW=openrouter" \
  "DEV_ENV_EFFORT_DEV_FLOW=NONE" \
  "DEV_ENV_AGENT_FALLBACK_1_DEV_FLOW=claude-code" \
  "DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW=ULTRA"
rc=$?
[ "$rc" -eq 0 ] && ok "first-boot import with non-canonical effort exits 0" \
  || { bad "first-boot import canonical effort exit $rc"; show_file_redacted "$LOG_EFFORT"; }
grep -qxF -- 'DEV_ENV_EFFORT_GRILL=high' "$ENV_EFFORT" 2>/dev/null \
  && grep -qxF -- 'DEV_ENV_EFFORT_FALLBACK_1_GRILL=none' "$ENV_EFFORT" \
  && grep -qxF -- 'DEV_ENV_EFFORT_FALLBACK_2_GRILL=off' "$ENV_EFFORT" \
  && grep -qxF -- 'DEV_ENV_EFFORT_DEV_FLOW=off' "$ENV_EFFORT" \
  && ok "first-boot import publishes canonical and aliased effort values" \
  || bad "first-boot import published wrong effort values"
! grep -qE '^(DEV_ENV_EFFORT_.*=(HIGH|OFF|NONE|ULTRA)|DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW=|DEV_ENV_AGENT_FALLBACK_1_DEV_FLOW=)' "$ENV_EFFORT" 2>/dev/null \
  && ok "first-boot import publishes no non-canonical or unsupported effort" \
  || bad "first-boot import leaked non-canonical effort"
grep -q 'DEV_ENV_EFFORT_FALLBACK_1_DEV_FLOW' "$LOG_EFFORT" 2>/dev/null \
  && ok "first-boot import logs skipped unsupported effort variable" \
  || { bad "first-boot import did not log skipped effort"; show_file_redacted "$LOG_EFFORT"; }

# ---- 2. API startup import and post-commit env rewrite -----------------------
echo "== API startup import, PATCH/key hooks rewrite env before response =="
ROOT2="$FIX/vol2"
API_ENV_FILE="$FIX/run/api1-env"
API_STATUS_FILE="$FIX/run/api1-status.json"
LOG2="$FIX/api2.log"
ACTIVE_PID=""
PORT=""
start_api() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    DEVSERVER_API_TOKEN="$TOKEN" \
    SETTINGS_API_HC_TIMEOUT_MS=500 \
    SETTINGS_API_HC_RETRY_MS=60000 \
    PATH="$FIX/cleanbin" \
    "$@" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --status-file "$API_STATUS_FILE" \
    --session-env-file "$API_ENV_FILE" \
    --session-env-state "$FIX/run/api1-state.json" \
    --hc-refresh-lock-file "$FIX/run/api1-refresh.lock" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --entrypoint "$DIR/entrypoint.sh" \
    --toolchain-file "$TOOLCHAIN_RECORD" \
    --models-dev-url "http://127.0.0.1:9/api.json" \
    --cli-timeout-ms 200 \
    --models-dev-timeout-ms 200 \
    --test-harness --hc-binary "$FIX/hc-stub"
}
stop_api() { settings_api_stop ACTIVE_PID PORT; }
HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
do_request() { # <method> <path> <auth-or-dash> [body-file]
  local method="$1" path="$2" auth="$3" bodyfile="${4:-}"
  local -a args=(-sS -o "$FIX/http.body" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$bodyfile" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$bodyfile")
  fi
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
}
request_digest_files() { # <env-file> <status-file>
  printf '%s:%s' "$(sha256sum "$1" 2>/dev/null | cut -d' ' -f1)" \
    "$(sha256sum "$2" 2>/dev/null | cut -d' ' -f1)"
}

if start_api "$ROOT2" "$LOG2" \
  "DEV_ENV_PROVIDER=openai" "OPENAI_API_KEY=$OPENAI_KEY_A" \
  "GH_TOKEN=$GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE"; then
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/api2-settings-initial.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .revision == 1
      and .stages.GRILL.primary == {"agent":"codex","provider":"openai","model":null,"effort":null,"modes":[]}
      and .stages.BABYSIT_PR.primary.agent == "codex"
      and .keys.openai == true
      and .keys.anthropic == false
    ' "$FIX/api2-settings-initial.json" >/dev/null 2>&1 \
    && ok "API startup first boot imports deploy env provider and key" \
    || bad "API startup import mismatch: $(redact "$(head -c 500 "$FIX/api2-settings-initial.json")")"

  # PATCH GRILL primary from codex/openai to pi/openrouter
  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' > "$FIX/api2-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/api2-patch.json"
  cp "$HTTP_BODY" "$FIX/api2-patch-response.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 2 and .stages.GRILL.primary.agent == "pi" and .stages.GRILL.primary.provider == "openrouter"' "$FIX/api2-patch-response.json" >/dev/null 2>&1 \
    && ok "PATCH setting succeeds" \
    || bad "PATCH response: code=$HTTP_CODE body=$(redact "$(cat "$FIX/api2-patch-response.json" 2>/dev/null)")"
  # Check the env file immediately, before any GET/other call.
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$API_ENV_FILE" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_AGENT_DEV_FLOW=codex' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_PROVIDER=openai' "$API_ENV_FILE" \
    && grep -qxF -- "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE" "$API_ENV_FILE" \
    && ok "PATCH rewrites session env before sending the response" \
    || bad "PATCH did not rewrite session env before response"
  ! grep -q '^DEV_ENV_MODEL_GRILL=' "$API_ENV_FILE" 2>/dev/null \
    && ! grep -q '^DEV_ENV_EFFORT_GRILL=' "$API_ENV_FILE" \
    && ok "empty slot fields publish no variable after PATCH" \
    || bad "empty fields published after PATCH"
  grep -qxF -- "GH_TOKEN=$GH_VALUE" "$API_ENV_FILE" \
    && grep -qxF -- "GEMINI_API_KEY=$GEMINI_VALUE" "$API_ENV_FILE" \
    && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$API_ENV_FILE" \
    && ok "session env keeps unmanaged and existing imported values after PATCH" \
    || bad "session env lost unmanaged or imported value after PATCH"
  status_has "$API_STATUS_FILE" '.ok == true and .savedRevision == 2 and .publishedRevision == 2' \
    && ok "PATCH updates published_revision and status file before response" \
    || bad "PATCH status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  [ "$(db_meta "$ROOT2/.dev-server/api/settings.db" published_revision)" = 2 ] \
    && ok "PATCH sets DB published_revision to 2" \
    || bad "PATCH DB published_revision is $(db_meta "$ROOT2/.dev-server/api/settings.db" published_revision)"
  ! grep -qF -- "$TOKEN" "$API_STATUS_FILE" && ! grep -qF -- "$OPENAI_KEY_A" "$API_STATUS_FILE" \
    && ! grep -qF -- "$TOKEN" "$LOG2" && ! grep -qF -- "$OPENAI_KEY_A" "$LOG2" \
    && ok "PATCH response path status and log carry no token or key" \
    || bad "PATCH leaked token or key to status/log"
  ! grep -qF -- "$TOKEN" "$FIX/api2-patch-response.json" \
    && ! grep -qF -- "$OPENAI_KEY_A" "$FIX/api2-patch-response.json" \
    && ok "PATCH response body carries no token or key" \
    || bad "PATCH response body leaked a secret"

  # No-op PATCH and refused PATCH must not rewrite session env or status.
  # Let the failing hc stub settle first so its background status write is not
  # counted as a no-op/refusal change.
  for _ in $(seq 1 100); do
    state="$(jq -r '.hcRefresh.state // empty' "$API_STATUS_FILE" 2>/dev/null || true)"
    [ "$state" = problem ] && break
    sleep 0.05
  done
  before_noop="$(request_digest_files "$API_ENV_FILE" "$API_STATUS_FILE")"
  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi","provider":"openrouter","model":null,"effort":null,"modes":[]}}}}' > "$FIX/api2-noop.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/api2-noop.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "no-op PATCH returns 200 keeping revision" \
    || bad "no-op PATCH code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  [ "$(request_digest_files "$API_ENV_FILE" "$API_STATUS_FILE")" = "$before_noop" ] \
    && ok "no-op PATCH changes neither session env nor status file" \
    || bad "no-op PATCH rewrote session env or status file"
  printf '%s' '{"stages":{"NOT_A_STAGE":{"primary":{"agent":"pi"}}}}' > "$FIX/api2-refused.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/api2-refused.json"
  [ "$HTTP_CODE" = 422 ] \
    && ok "refused PATCH returns 422" || bad "refused PATCH code=$HTTP_CODE"
  [ "$(request_digest_files "$API_ENV_FILE" "$API_STATUS_FILE")" = "$before_noop" ] \
    && ok "refused PATCH changes neither session env nor status file" \
    || bad "refused PATCH rewrote session env or status file"

  # Key PUT through API rewrites session env before response.
  "$NODE_BIN" -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: process.argv[2] }))' \
    "$FIX/api2-key-anthropic.json" "$ANTHROPIC_KEY"
  do_request PUT /v1/keys/anthropic "$TOKEN" "$FIX/api2-key-anthropic.json"
  cp "$HTTP_BODY" "$FIX/api2-key-put.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 3 and .keys.anthropic == true' "$FIX/api2-key-put.json" >/dev/null 2>&1 \
    && ok "key PUT succeeds" \
    || bad "key PUT code=$HTTP_CODE body=$(redact "$(cat "$FIX/api2-key-put.json" 2>/dev/null)")"
  grep -qxF -- "ANTHROPIC_API_KEY=$ANTHROPIC_KEY" "$API_ENV_FILE" 2>/dev/null \
    && grep -qxF -- "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE" "$API_ENV_FILE" \
    && ok "key PUT rewrites session env before response" \
    || bad "key PUT did not rewrite session env before response"
  status_has "$API_STATUS_FILE" '.ok == true and .savedRevision == 3 and .publishedRevision == 3' \
    && ok "key PUT updates published_revision and status file" \
    || bad "key PUT status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  ! grep -qF -- "$ANTHROPIC_KEY" "$FIX/api2-key-put.json" \
    && ! grep -qF -- "$ANTHROPIC_KEY" "$API_STATUS_FILE" \
    && ! grep -qF -- "$ANTHROPIC_KEY" "$LOG2" \
    && ok "key PUT secret absent from response, status and log" \
    || bad "key PUT leaked secret"

  # Key DELETE through API removes env line before response.
  do_request DELETE /v1/keys/openai "$TOKEN"
  cp "$HTTP_BODY" "$FIX/api2-key-delete.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 4 and .keys.openai == false' "$FIX/api2-key-delete.json" >/dev/null 2>&1 \
    && ok "key DELETE succeeds" \
    || bad "key DELETE code=$HTTP_CODE body=$(redact "$(cat "$FIX/api2-key-delete.json" 2>/dev/null)")"
  ! grep -q '^OPENAI_API_KEY=' "$API_ENV_FILE" 2>/dev/null \
    && grep -qxF -- "ANTHROPIC_API_KEY=$ANTHROPIC_KEY" "$API_ENV_FILE" \
    && grep -qxF -- "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE" "$API_ENV_FILE" \
    && ok "key DELETE removes the key from session env before response" \
    || bad "key DELETE did not remove key from session env"
  status_has "$API_STATUS_FILE" '.ok == true and .savedRevision == 4 and .publishedRevision == 4' \
    && ok "key DELETE updates published_revision and status file" \
    || bad "key DELETE status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  stop_api

  # Recreate after API changes with the old deploy env: API values and
  # deletion stay; unmanaged deploy values still apply.
  LOG2B="$FIX/api2-recreate.log"
  run_publish_env "$ROOT2" "$API_ENV_FILE" "$API_STATUS_FILE" "$LOG2B" \
    "DEV_ENV_PROVIDER=openai" "DEV_ENV_AGENT_GRILL=codex" \
    "DEV_ENV_PROVIDER_GRILL=openai" "OPENAI_API_KEY=$OPENAI_KEY_A" \
    "GH_TOKEN=$OLD_GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE"
  rc=$?
  [ "$rc" -eq 0 ] && ok "recreate writer exits 0 after API changes" \
    || { bad "recreate writer exit $rc"; show_file_redacted "$LOG2B"; }
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$API_ENV_FILE" \
    && ok "API change survives recreate with old deploy env" \
    || bad "recreate with old deploy env overwrote API change"
  ! grep -q '^OPENAI_API_KEY=' "$API_ENV_FILE" \
    && ok "provider key deleted through API stays deleted after recreate" \
    || bad "deleted key came back from old deploy env"
  grep -qxF -- "ANTHROPIC_API_KEY=$ANTHROPIC_KEY" "$API_ENV_FILE" \
    && grep -qxF -- "GH_TOKEN=$OLD_GH_VALUE" "$API_ENV_FILE" \
    && grep -qxF -- "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE" "$API_ENV_FILE" \
    && ok "recreate keeps API key, skill path and applies unmanaged deploy value" \
    || bad "recreate lost API key, skill path or unmanaged value"
  [ "$(db_meta "$ROOT2/.dev-server/api/settings.db" revision)" = 4 ] \
    && [ "$(db_meta "$ROOT2/.dev-server/api/settings.db" published_revision)" = 4 ] \
    && ok "recreate keeps API revision and published revision" \
    || bad "recreate changed API revisions"
fi

# ---- 2c. session env publish failure and recovery ----------------------------
echo "== publish failure on PATCH/key/boot surfaces error and status, recovers =="
ROOT_FAIL="$FIX/vol-publish-fail"
FAIL_PARENT="$FIX/publish-fail-parent"
printf 'block session env writes\n' > "$FAIL_PARENT"
API_ENV_FILE="$FAIL_PARENT/env"
API_STATUS_FILE="$FIX/run/publish-fail-status.json"
LOG_FAIL="$FIX/api-publish-fail.log"
if start_api "$ROOT_FAIL" "$LOG_FAIL"; then
  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' > "$FIX/fail-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/fail-patch.json"
  cp "$HTTP_BODY" "$FIX/fail-patch-response.json"
  [ "$HTTP_CODE" = 500 ] \
    && jq -e '((.problem // .error // "") | contains("session env write failed")) and (has("field") | not)' "$FIX/fail-patch-response.json" >/dev/null 2>&1 \
    && ok "failed publish on PATCH returns error status naming the publish problem" \
    || bad "failed publish PATCH: code=$HTTP_CODE body=$(redact "$(cat "$FIX/fail-patch-response.json" 2>/dev/null)")"
  do_request GET /v1/settings "$TOKEN"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 1 and .stages.GRILL.primary.agent == "pi"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "failed publish after PATCH still committed the saved revision" \
    || bad "failed publish PATCH commit: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/fail-patch-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false
              and (.problem | contains("session env write failed"))
              and .problemKind == "publish"
              and .savedRevision == 1 and .publishedRevision == 0
              and .hcRefresh.state == "problem"
              and (.hcRefresh.reason | contains("session env write failed"))' "$FIX/fail-patch-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports failed publish without applied refresh for unpublished revision" \
    || bad "failed publish status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/fail-patch-status.json" 2>/dev/null)")"
  status_has "$API_STATUS_FILE" '.ok == false and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0' \
    && ok "status file reports failed publish after PATCH" \
    || bad "failed publish status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"

  node -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: process.argv[2] }))' \
    "$FIX/fail-key.json" "$FAIL_KEY"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/fail-key.json"
  cp "$HTTP_BODY" "$FIX/fail-key-response.json"
  [ "$HTTP_CODE" = 500 ] \
    && jq -e '((.problem // .error // "") | contains("session env write failed")) and (has("field") | not)' "$FIX/fail-key-response.json" >/dev/null 2>&1 \
    && ok "failed publish on key change returns error status naming the publish problem" \
    || bad "failed publish key PUT: code=$HTTP_CODE body=$(redact "$(cat "$FIX/fail-key-response.json" 2>/dev/null)")"
  assert_no_secrets_in "failed key publish response carries no key or token" "$FIX/fail-key-response.json" "$FAIL_KEY" "$TOKEN"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/fail-key-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false
              and (.problem | contains("session env write failed"))
              and .savedRevision == 2 and .publishedRevision == 0
              and .hcRefresh.state == "problem"' "$FIX/fail-key-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports failed publish after key change" \
    || bad "failed key publish status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/fail-key-status.json" 2>/dev/null)")"
  status_has "$API_STATUS_FILE" '.ok == false and (.problem | contains("session env write failed")) and .savedRevision == 2 and .publishedRevision == 0' \
    && ok "status file reports failed publish after key change" \
    || bad "failed key publish status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  assert_no_secrets_in "failed key publish status carries no key or token" "$API_STATUS_FILE" "$FAIL_KEY" "$TOKEN"
  assert_no_secrets_in "failed key publish status response carries no key or token" "$FIX/fail-key-status.json" "$FAIL_KEY" "$TOKEN"
  assert_no_secrets_in "failed key publish log carries no key or token" "$LOG_FAIL" "$FAIL_KEY" "$TOKEN"

  rm -f "$FAIL_PARENT"
  mkdir -p "$FAIL_PARENT"
  printf '%s' '{"stages":{"DEV_FLOW":{"primary":{"agent":"codex"}}}}' > "$FIX/recover-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/recover-patch.json"
  cp "$HTTP_BODY" "$FIX/recover-patch-response.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 3 and .stages.GRILL.primary.agent == "pi" and .stages.DEV_FLOW.primary.agent == "codex"' "$FIX/recover-patch-response.json" >/dev/null 2>&1 \
    && ok "successful publish after recovery returns 200 with settings" \
    || bad "recovery PATCH: code=$HTTP_CODE body=$(redact "$(cat "$FIX/recover-patch-response.json" 2>/dev/null)")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$API_ENV_FILE" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_AGENT_DEV_FLOW=codex' "$API_ENV_FILE" \
    && grep -qxF -- "OPENAI_API_KEY=$FAIL_KEY" "$API_ENV_FILE" \
    && ok "recovered publish writes unpublished settings and key to session env" \
    || bad "recovered session env missing unpublished settings or key"
  [ -z "$(db_meta "$ROOT_FAIL/.dev-server/api/settings.db" publish_problem)" ] \
    && [ "$(db_meta "$ROOT_FAIL/.dev-server/api/settings.db" published_revision)" = 3 ] \
    && ok "recovered publish clears stored publish problem and updates published revision" \
    || bad "recovered DB publish state: problem=$(redact "$(db_meta "$ROOT_FAIL/.dev-server/api/settings.db" publish_problem)") published=$(db_meta "$ROOT_FAIL/.dev-server/api/settings.db" published_revision)"
  settings_api_wait_status "$PORT" "$TOKEN" "$FIX/recover-status.json" \
    '.ok == true and .savedRevision == 3 and .publishedRevision == 3 and (.problem // "") == ""' 200 \
    && jq -e '.hcRefresh.state != "applied"' "$FIX/recover-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status clears failure and reports the published revision" \
    || bad "recovered status: $(redact "$(cat "$FIX/recover-status.json" 2>/dev/null)")"
  status_has "$API_STATUS_FILE" '.ok == true and .savedRevision == 3 and .publishedRevision == 3 and (.problem // "") == ""' \
    && ok "status file clears failure after successful publish" \
    || bad "recovered status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  assert_no_secrets_in "recovered PATCH response carries no key or token" "$FIX/recover-patch-response.json" "$FAIL_KEY" "$TOKEN"
  stop_api
fi

# ---- 2d. status file write failure after successful publish ------------------
echo "== status file write failure after successful publish surfaces error and status =="
ROOT_STATFAIL="$FIX/vol-status-fail"
STAT_PARENT="$FIX/status-fail-parent"
printf 'block status file writes\n' > "$STAT_PARENT"
API_ENV_FILE="$FIX/run/status-fail-env"
API_STATUS_FILE="$STAT_PARENT/status.json"
LOG_STATFAIL="$FIX/api-status-fail.log"
if start_api "$ROOT_STATFAIL" "$LOG_STATFAIL"; then
  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' > "$FIX/status-fail-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/status-fail-patch.json"
  cp "$HTTP_BODY" "$FIX/status-fail-patch-response.json"
  [ "$HTTP_CODE" = 500 ] \
    && jq -e '((.problem // .error // "") | contains("status file"))' "$FIX/status-fail-patch-response.json" >/dev/null 2>&1 \
    && ok "status file write failure after publish returns error status naming the problem" \
    || bad "status file write failure PATCH: code=$HTTP_CODE body=$(redact "$(cat "$FIX/status-fail-patch-response.json" 2>/dev/null)")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$API_ENV_FILE" 2>/dev/null \
    && ok "session env was published before the status file write failed" \
    || bad "session env not published on status-file failure"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/status-fail-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false
              and (.problem | contains("status file"))
              and .problemKind == "publish"
              and .savedRevision == 1 and .publishedRevision == 1
              and .hcRefresh.state == "problem"' "$FIX/status-fail-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports status-file failure instead of ok:true" \
    || bad "status-file failure status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/status-fail-status.json" 2>/dev/null)")"
  rm -f "$STAT_PARENT"
  mkdir -p "$STAT_PARENT"
  printf '%s' '{"stages":{"DEV_FLOW":{"primary":{"agent":"codex"}}}}' > "$FIX/status-fail-recover-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/status-fail-recover-patch.json"
  cp "$HTTP_BODY" "$FIX/status-fail-recover-response.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 2' "$FIX/status-fail-recover-response.json" >/dev/null 2>&1 \
    && ok "later successful publish clears the status-file failure" \
    || bad "status-file failure recovery PATCH: code=$HTTP_CODE body=$(redact "$(cat "$FIX/status-fail-recover-response.json" 2>/dev/null)")"
  status_has "$API_STATUS_FILE" '.ok == true and (.problem // "") == "" and .publishedRevision == 2' \
    && ok "status file recovers after a successful publish" \
    || bad "status-file failure recovery status: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  stop_api
fi

# Boot-time publish failure: writer exits nonzero, status stays failed after API start.
ROOT_BOOT="$FIX/vol-boot-publish-fail"
BOOT_PARENT="$FIX/boot-publish-fail-parent"
printf 'block boot session env write\n' > "$BOOT_PARENT"
BOOT_ENV_FILE="$BOOT_PARENT/env"
BOOT_STATUS_FILE="$FIX/run/boot-fail-status.json"
BOOT_LOG="$FIX/boot-publish-fail.log"
run_publish_env "$ROOT_BOOT" "$BOOT_ENV_FILE" "$BOOT_STATUS_FILE" "$BOOT_LOG" \
  "DEV_ENV_PROVIDER=openai" "OPENAI_API_KEY=$OPENAI_KEY_A" "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -ne 0 ] && ok "boot publish-env exits nonzero on session env write failure" \
  || { bad "boot publish-env exit $rc on write failure"; show_file_redacted "$BOOT_LOG"; }
status_has "$BOOT_STATUS_FILE" '.ok == false and .problemKind == "publish" and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0 and .hcRefresh.state == "problem"' \
  && ok "boot failure writes ok:false status with publish problem" \
  || bad "boot failure status file: $(redact "$(cat "$BOOT_STATUS_FILE" 2>/dev/null)")"
[ "$(db_meta "$ROOT_BOOT/.dev-server/api/settings.db" revision)" = 1 ] \
  && [ "$(db_meta "$ROOT_BOOT/.dev-server/api/settings.db" published_revision)" = 0 ] \
  && [ -n "$(db_meta "$ROOT_BOOT/.dev-server/api/settings.db" publish_problem)" ] \
  && ok "boot failure keeps saved revision unpublished and records publish problem in DB" \
  || bad "boot failure DB state mismatch"
assert_no_secrets_in "boot failure status carries no token or key" "$BOOT_STATUS_FILE" "$TOKEN" "$DEPLOY_TOKEN" "$OPENAI_KEY_A" "$GH_VALUE"
assert_no_secrets_in "boot failure log carries no token or key" "$BOOT_LOG" "$TOKEN" "$DEPLOY_TOKEN" "$OPENAI_KEY_A" "$GH_VALUE"

API_ENV_FILE="$BOOT_ENV_FILE"
API_STATUS_FILE="$BOOT_STATUS_FILE"
LOG_BOOT_API="$FIX/api-boot-fail.log"
if start_api "$ROOT_BOOT" "$LOG_BOOT_API"; then
  status_has "$API_STATUS_FILE" '.ok == false and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0' \
    && ok "API startup preserves boot-time publish failure status file" \
    || bad "API startup overwrote boot failure status: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/boot-fail-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0 and .hcRefresh.state == "problem"' "$FIX/boot-fail-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports boot-time publish failure after API startup" \
    || bad "boot failure API status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/boot-fail-status.json" 2>/dev/null)")"
  assert_no_secrets_in "boot failure API status response carries no token or key" "$FIX/boot-fail-status.json" "$TOKEN" "$OPENAI_KEY_A" "$GH_VALUE"
  stop_api
fi

rm -f "$BOOT_PARENT"
mkdir -p "$BOOT_PARENT"
BOOT_LOG2="$FIX/boot-publish-recover.log"
run_publish_env "$ROOT_BOOT" "$BOOT_ENV_FILE" "$BOOT_STATUS_FILE" "$BOOT_LOG2" \
  "DEV_ENV_PROVIDER=openai" "OPENAI_API_KEY=$OPENAI_KEY_A" "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "boot publish-env recovers after session env path becomes writable" \
  || { bad "boot recovery exit $rc"; show_file_redacted "$BOOT_LOG2"; }
status_has "$BOOT_STATUS_FILE" '.ok == true and (.problem // "") == "" and .savedRevision == 1 and .publishedRevision == 1' \
  && ok "boot recovery clears failure and publishes saved revision" \
  || bad "boot recovery status file: $(redact "$(cat "$BOOT_STATUS_FILE" 2>/dev/null)")"
grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$BOOT_ENV_FILE" 2>/dev/null \
  && grep -qxF -- "GH_TOKEN=$GH_VALUE" "$BOOT_ENV_FILE" \
  && [ -z "$(db_meta "$ROOT_BOOT/.dev-server/api/settings.db" publish_problem)" ] \
  && ok "boot recovery writes session env and clears stored publish problem" \
  || bad "boot recovery did not publish session env or clear problem"

# ---- 2b. lowered SESSION_ENV_MAX_LINE on import and publish ------------------
echo "== lowered SESSION_ENV_MAX_LINE: import and publish keep only encodable values =="
ROOT_MAXLINE="$FIX/vol-maxline"
ENV_MAXLINE="$FIX/run/env-maxline"
STATUS_MAXLINE="$FIX/run/status-maxline.json"
LOG_MAXLINE="$FIX/publish-maxline.log"
LONG_MAXLINE_KEY="sk-fixture451-maxline-$(printf 'k%.0s' $(seq 1 100))"
SHORT_MAXLINE_KEY='sk-fixture451-maxline-ok'
LONG_MAXLINE_MODEL="opencode-go/$(printf 'm%.0s' $(seq 1 60))"
SENSITIVE+=("$LONG_MAXLINE_KEY" "$SHORT_MAXLINE_KEY" "$LONG_MAXLINE_MODEL")
run_publish_env "$ROOT_MAXLINE" "$ENV_MAXLINE" "$STATUS_MAXLINE" "$LOG_MAXLINE" \
  "SESSION_ENV_MAX_LINE=64" \
  "DEV_ENV_AGENT_GRILL=opencode" \
  "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_MODEL_GRILL=$LONG_MAXLINE_MODEL" \
  "OPENAI_API_KEY=$LONG_MAXLINE_KEY" \
  "ANTHROPIC_API_KEY=$SHORT_MAXLINE_KEY" \
  "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "publish-env with lowered SESSION_ENV_MAX_LINE exits 0" \
  || { bad "publish-env lowered max-line exit $rc"; show_file_redacted "$LOG_MAXLINE"; }
for line in \
  "DEV_ENV_AGENT_GRILL=opencode" \
  "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "ANTHROPIC_API_KEY=$SHORT_MAXLINE_KEY" \
  "GH_TOKEN=$GH_VALUE"; do
  grep -qxF -- "$line" "$ENV_MAXLINE" 2>/dev/null \
    && ok "lowered max-line publishes ${line%%=*}" \
    || bad "lowered max-line missing ${line%%=*}"
done
for omitted in DEV_ENV_MODEL_GRILL OPENAI_API_KEY PONYTAIL_SKILL_PATH; do
  ! grep -q "^${omitted}=" "$ENV_MAXLINE" 2>/dev/null \
    && ok "lowered max-line omits over-long $omitted" \
    || bad "lowered max-line published over-long $omitted"
done
node -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(process.argv[1], { readOnly: true });
  db.exec("PRAGMA busy_timeout = 5000");
  const slot = db.prepare("SELECT model FROM slots WHERE stage = ? AND position = ?").get("GRILL", "primary");
  const openai = db.prepare("SELECT provider FROM provider_keys WHERE provider = ?").get("openai");
  const anthropic = db.prepare("SELECT provider FROM provider_keys WHERE provider = ?").get("anthropic");
  db.close();
  process.exit(slot && slot.model === null && !openai && anthropic ? 0 : 1);
' "$ROOT_MAXLINE/.dev-server/api/settings.db" \
  && ok "lowered max-line import stored only encodable settings and keys" \
  || bad "lowered max-line import stored over-long or missing settings"
grep -qF -- 'DEV_ENV_MODEL_GRILL' "$LOG_MAXLINE" 2>/dev/null \
  && grep -qF -- 'OPENAI_API_KEY' "$LOG_MAXLINE" 2>/dev/null \
  && grep -qF -- 'PONYTAIL_SKILL_PATH' "$LOG_MAXLINE" 2>/dev/null \
  && ok "lowered max-line import logs skipped variable names" \
  || bad "lowered max-line log did not name skipped variables"
assert_no_secrets_in "lowered max-line log carries no secrets" "$LOG_MAXLINE" \
  "$TOKEN" "$LONG_MAXLINE_KEY" "$SHORT_MAXLINE_KEY" "$LONG_MAXLINE_MODEL"

# ---- 2b. retry first-boot import until its marker commits --------------------
echo "== retry first-boot import when the marker did not commit =="
cat > "$FIX/retry-db.mjs" <<'NODE'
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const [dir, root, action] = process.argv.slice(2);
const storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
const dbPath = storage.settingsDbPath(root);
if (action === 'create-failing') {
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  if (!opened.ok || !opened.created) process.exit(1);
  opened.db.exec(
    "CREATE TRIGGER fail_import BEFORE INSERT ON slots BEGIN SELECT RAISE(ABORT, 'fixture import failure'); END;"
  );
  opened.db.close();
} else if (action === 'drop-failing') {
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(dbPath);
  db.exec('DROP TRIGGER fail_import');
  db.close();
} else {
  process.exit(2);
}
NODE

ROOT4="$FIX/vol4"
ENV4="$FIX/run/env4"
STATUS4="$FIX/run/status4.json"
LOG4A="$FIX/retry-fail.log"
LOG4B="$FIX/retry-ok.log"
"$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT4" create-failing \
  && ok "prepared existing settings DB whose first import fails before its marker" \
  || bad "could not prepare failing-import settings DB"
run_publish_env "$ROOT4" "$ENV4" "$STATUS4" "$LOG4A" \
  "DEV_ENV_AGENT_GRILL=opencode" "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash" \
  "OPENAI_API_KEY=$OPENAI_KEY_A" "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "writer exits 0 when the first import fails" \
  || { bad "writer exit $rc after failed import"; show_file_redacted "$LOG4A"; }
[ -z "$(db_meta "$ROOT4/.dev-server/api/settings.db" imported)" ] \
  && [ "$(db_meta "$ROOT4/.dev-server/api/settings.db" revision)" = 0 ] \
  && ok "failed first import commits neither marker nor changes revision" \
  || bad "failed first import committed marker or changed revision"
grep -qi 'import failed' "$LOG4A" \
  && ok "failed first import is logged" \
  || { bad "failed first import was not logged"; show_file_redacted "$LOG4A"; }
! grep -q '^DEV_ENV_AGENT_GRILL=' "$ENV4" 2>/dev/null \
  && ! grep -q '^OPENAI_API_KEY=' "$ENV4" 2>/dev/null \
  && grep -qxF -- "GH_TOKEN=$GH_VALUE" "$ENV4" \
  && ok "failed import publishes unmanaged deploy values only" \
  || bad "failed import session env mismatch"

"$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT4" drop-failing
run_publish_env "$ROOT4" "$ENV4" "$STATUS4" "$LOG4B" \
  "DEV_ENV_AGENT_GRILL=opencode" "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash" \
  "OPENAI_API_KEY=$OPENAI_KEY_A" "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "writer retry exits 0 on existing DB" \
  || { bad "writer retry exit $rc"; show_file_redacted "$LOG4B"; }
[ "$(db_meta "$ROOT4/.dev-server/api/settings.db" imported)" = 1 ] \
  && [ "$(db_meta "$ROOT4/.dev-server/api/settings.db" revision)" = 1 ] \
  && [ "$(db_meta "$ROOT4/.dev-server/api/settings.db" published_revision)" = 1 ] \
  && ok "writer retry imports deploy env and commits marker on an existing DB" \
  || bad "writer retry did not import on existing DB"
grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$ENV4" \
  && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=opencode-go' "$ENV4" \
  && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$ENV4" \
  && ok "writer retry publishes imported chain settings and provider key" \
  || bad "writer retry session env missing imported values"
assert_no_secrets_in "writer retry log carries no token or key" "$LOG4B" \
  "$TOKEN" "$OPENAI_KEY_A"

ROOT5="$FIX/vol5"
API_ENV_FILE="$FIX/run/retry-api-env"
API_STATUS_FILE="$FIX/run/retry-api-status.json"
LOG5A="$FIX/retry-api-fail.log"
LOG5B="$FIX/retry-api-ok.log"
RETRY_ENV=(
  "DEV_ENV_PROVIDER=openai"
  "OPENAI_API_KEY=$OPENAI_KEY_A"
  "GH_TOKEN=$GH_VALUE"
  "GEMINI_API_KEY=$GEMINI_VALUE"
)
"$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT5" create-failing \
  && ok "prepared API DB whose first import fails before its marker" \
  || bad "could not prepare failing-import API DB"
run_publish_env "$ROOT5" "$FIX/run/retry-boot-env" "$FIX/run/retry-boot-status.json" \
  "$LOG5A" "${RETRY_ENV[@]}"
[ -z "$(db_meta "$ROOT5/.dev-server/api/settings.db" imported)" ] \
  && ok "API retry fixture has existing DB without marker" \
  || bad "API retry fixture unexpectedly imported"
"$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT5" drop-failing
if start_api "$ROOT5" "$LOG5B" "${RETRY_ENV[@]}"; then
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=codex' "$API_ENV_FILE" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openai' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_AGENT_BABYSIT_PR=codex' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_PROVIDER=openai' "$API_ENV_FILE" \
    && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$API_ENV_FILE" \
    && grep -qxF -- "GH_TOKEN=$GH_VALUE" "$API_ENV_FILE" \
    && grep -qxF -- "GEMINI_API_KEY=$GEMINI_VALUE" "$API_ENV_FILE" \
    && ok "API startup retry publishes imported slots, key and unmanaged deploy values" \
    || bad "API startup retry session env mismatch: $(redact "$(head -c 500 "$API_ENV_FILE" 2>/dev/null)")"
  [ "$(db_meta "$ROOT5/.dev-server/api/settings.db" revision)" = 1 ] \
    && [ "$(db_meta "$ROOT5/.dev-server/api/settings.db" published_revision)" = 1 ] \
    && ok "API startup retry records published revision 1" \
    || bad "API startup retry revisions: saved=$(db_meta "$ROOT5/.dev-server/api/settings.db" revision) published=$(db_meta "$ROOT5/.dev-server/api/settings.db" published_revision)"
  status_has "$API_STATUS_FILE" '.ok == true and .savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' \
    && ok "API startup status file reports saved and published revision without applied refresh" \
    || bad "API startup status file: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/retry-api-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == true and .savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' "$FIX/retry-api-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status after startup retry reports saved and published revision without applied refresh" \
    || bad "startup retry status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/retry-api-status.json" 2>/dev/null)")"
  settings_api_wait_status "$PORT" "$TOKEN" "$FIX/retry-api-refresh-status.json" \
    '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("restart"))' 100 \
    && ok "API startup retry schedules background hc refresh for the unverified revision" \
    || bad "startup retry refresh status: $(redact "$(cat "$FIX/retry-api-refresh-status.json" 2>/dev/null)")"
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/retry-api-settings.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .revision == 1
      and .stages.GRILL.primary == {"agent":"codex","provider":"openai","model":null,"effort":null,"modes":[]}
      and .keys.openai == true
    ' "$FIX/retry-api-settings.json" >/dev/null 2>&1 \
    && ok "API startup retries first-boot import on an existing DB until its marker commits" \
    || bad "API retry import mismatch: $(redact "$(head -c 500 "$FIX/retry-api-settings.json")")"
  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' > "$FIX/retry-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/retry-patch.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "PATCH after retried import succeeds" \
    || bad "PATCH after retried import code=$HTTP_CODE"
  do_request DELETE /v1/keys/openai "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 3 and .keys.openai == false' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "key DELETE after retried import succeeds" \
    || bad "key DELETE after retried import code=$HTTP_CODE"
  stop_api
  LOG5C="$FIX/retry-api-recreate.log"
  run_publish_env "$ROOT5" "$API_ENV_FILE" "$API_STATUS_FILE" "$LOG5C" "${RETRY_ENV[@]}"
  rc=$?
  [ "$rc" -eq 0 ] && ok "recreate writer exits 0 after retried import" \
    || { bad "recreate writer exit $rc"; show_file_redacted "$LOG5C"; }
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$API_ENV_FILE" \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$API_ENV_FILE" \
    && ok "API values after retried import survive recreate with old deploy env" \
    || bad "recreate with old deploy env overwrote retried-import API values"
  ! grep -q '^OPENAI_API_KEY=' "$API_ENV_FILE" 2>/dev/null \
    && ok "key deleted through API after retried import stays deleted on recreate" \
    || bad "deleted key came back after retried import"
  [ "$(db_meta "$ROOT5/.dev-server/api/settings.db" revision)" = 3 ] \
    && [ "$(db_meta "$ROOT5/.dev-server/api/settings.db" imported)" = 1 ] \
    && ok "recreate keeps retried-import revision and imported marker" \
    || bad "recreate changed retried-import DB state"
else
  stop_api
  bad "API did not start for retry check"
fi

# ---- 2e. API startup publish failure after import retry ----------------------
echo "== API startup publish failure after import retry surfaces problem and recovers =="
ROOT_RF="$FIX/vol-retry-publish-fail"
RPARENT="$FIX/retry-publish-fail-parent"
printf 'block session env writes\n' > "$RPARENT"
API_ENV_FILE="$RPARENT/env"
API_STATUS_FILE="$FIX/run/retry-publish-fail-status.json"
LOG_RF="$FIX/retry-publish-fail.log"
"$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT_RF" create-failing \
  && "$NODE_BIN" "$FIX/retry-db.mjs" "$DIR" "$ROOT_RF" drop-failing \
  && ok "prepared retry DB for startup publish failure" \
  || bad "could not prepare retry publish-fail DB"
if start_api "$ROOT_RF" "$LOG_RF" "${RETRY_ENV[@]}"; then
  status_has "$API_STATUS_FILE" '.ok == false and .problemKind == "publish" and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0 and .hcRefresh.state == "problem"' \
    && ok "API startup publish failure after import retry reports problem status" \
    || bad "startup retry publish failure status: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/retry-publish-fail-status.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false and .problemKind == "publish" and (.problem | contains("session env write failed")) and .savedRevision == 1 and .publishedRevision == 0 and .hcRefresh.state == "problem"' "$FIX/retry-publish-fail-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports publish problem after import retry" \
    || bad "startup retry publish failure GET status: code=$HTTP_CODE body=$(redact "$(cat "$FIX/retry-publish-fail-status.json" 2>/dev/null)")"
  stop_api
  rm -f "$RPARENT"
  mkdir -p "$RPARENT"
  if start_api "$ROOT_RF" "$LOG_RF" "${RETRY_ENV[@]}"; then
    status_has "$API_STATUS_FILE" '.ok == true and (.problem // "") == "" and .savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' \
      && grep -qxF -- 'DEV_ENV_AGENT_GRILL=codex' "$API_ENV_FILE" 2>/dev/null \
      && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY_A" "$API_ENV_FILE" \
      && ok "API restart after publish failure publishes imported values and clears problem" \
      || bad "startup retry publish recovery: $(redact "$(cat "$API_STATUS_FILE" 2>/dev/null)")"
    stop_api
  fi
fi

# ---- 2f. toolchain record skill path on every write path --------------------
echo "== toolchain record PONYTAIL_SKILL_PATH on boot, PATCH, key PUT/DELETE and API refusal =="
ROOT_PT="$FIX/vol-ponytail"
API_ENV_FILE="$FIX/run/ponytail-api-env"
API_STATUS_FILE="$FIX/run/ponytail-api-status.json"
LOG_PT="$FIX/ponytail-api.log"
if start_api "$ROOT_PT" "$LOG_PT" "GH_TOKEN=$GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE"; then
  expect_env_lines "API startup env publishes unmanaged values and the record skill path" "$API_ENV_FILE" \
    "GEMINI_API_KEY=$GEMINI_VALUE" \
    "GH_TOKEN=$GH_VALUE" \
    "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/ponytail-settings.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '(keys | sort) == ["keys","revision","stages","warnings"]' "$FIX/ponytail-settings.json" >/dev/null 2>&1 \
    && ! grep -qF -- 'PONYTAIL' "$FIX/ponytail-settings.json" \
    && ok "settings response adds no PONYTAIL setting or field" \
    || bad "settings response shape changed: $(redact "$(head -c 400 "$FIX/ponytail-settings.json" 2>/dev/null)")"
  printf '%s' '{"PONYTAIL_SKILL_PATH":"/evil/SKILL.md"}' > "$FIX/ponytail-refused.json"
  before_refuse="$(sha256sum "$API_ENV_FILE" | cut -d' ' -f1)"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/ponytail-refused.json"
  cp "$HTTP_BODY" "$FIX/ponytail-refused-response.json"
  [ "$HTTP_CODE" = 422 ] \
    && jq -e '.field == "PONYTAIL_SKILL_PATH"' "$FIX/ponytail-refused-response.json" >/dev/null 2>&1 \
    && [ "$(sha256sum "$API_ENV_FILE" | cut -d' ' -f1)" = "$before_refuse" ] \
    && ok "PATCH refuses the image-owned skill path and leaves session env unchanged" \
    || bad "PATCH accepted or rewrote PONYTAIL_SKILL_PATH: code=$HTTP_CODE body=$(redact "$(cat "$FIX/ponytail-refused-response.json" 2>/dev/null)")"

  printf '%s' '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' > "$FIX/ponytail-patch.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/ponytail-patch.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1 and .stages.GRILL.primary.agent == "pi" and .stages.GRILL.primary.provider == "openrouter"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "PATCH succeeds with the fixture toolchain record" \
    || bad "PATCH with toolchain record: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  expect_env_lines "PATCH keeps the record skill path and other lines unchanged" "$API_ENV_FILE" \
    "DEV_ENV_AGENT_GRILL=pi" \
    "DEV_ENV_PROVIDER=openrouter" \
    "DEV_ENV_PROVIDER_GRILL=openrouter" \
    "GEMINI_API_KEY=$GEMINI_VALUE" \
    "GH_TOKEN=$GH_VALUE" \
    "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"

  "$NODE_BIN" -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: process.argv[2] }))' \
    "$FIX/ponytail-key.json" "$OPENAI_KEY_A"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/ponytail-key.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2 and .keys.openai == true' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "key PUT succeeds with the fixture toolchain record" \
    || bad "key PUT with toolchain record: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  expect_env_lines "key PUT keeps the record skill path and other lines unchanged" "$API_ENV_FILE" \
    "DEV_ENV_AGENT_GRILL=pi" \
    "DEV_ENV_PROVIDER=openrouter" \
    "DEV_ENV_PROVIDER_GRILL=openrouter" \
    "GEMINI_API_KEY=$GEMINI_VALUE" \
    "GH_TOKEN=$GH_VALUE" \
    "OPENAI_API_KEY=$OPENAI_KEY_A" \
    "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"

  do_request DELETE /v1/keys/openai "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 3 and .keys.openai == false' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "key DELETE succeeds with the fixture toolchain record" \
    || bad "key DELETE with toolchain record: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  expect_env_lines "key DELETE keeps the record skill path and other lines unchanged" "$API_ENV_FILE" \
    "DEV_ENV_AGENT_GRILL=pi" \
    "DEV_ENV_PROVIDER=openrouter" \
    "DEV_ENV_PROVIDER_GRILL=openrouter" \
    "GEMINI_API_KEY=$GEMINI_VALUE" \
    "GH_TOKEN=$GH_VALUE" \
    "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"
  stop_api
fi

# ---- 2g. toolchain record edge cases ----------------------------------------
echo "== toolchain record quoted form, missing/empty/invalid record and deploy override =="
grep -qxF "PONYTAIL_SKILL_PATH=\"$PONYTAIL_VALUE\"" "$TOOLCHAIN_RECORD" \
  && ok "toolchain record fixture uses the quoted form the image writes" \
  || bad "toolchain record fixture is not quoted"

ROOT_PT_MISSING="$FIX/vol-pt-missing"
ENV_PT_MISSING="$FIX/run/pt-missing-env"
STATUS_PT_MISSING="$FIX/run/pt-missing-status.json"
LOG_PT_MISSING="$FIX/pt-missing.log"
run_publish_env_with_record "$FIX/no-such-toolchain" "$ROOT_PT_MISSING" \
  "$ENV_PT_MISSING" "$STATUS_PT_MISSING" "$LOG_PT_MISSING" \
  "DEV_ENV_AGENT_GRILL=opencode" "DEV_ENV_PROVIDER_GRILL=opencode-go" "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "missing toolchain record still exits 0" \
  || { bad "missing toolchain record exit $rc"; show_file_redacted "$LOG_PT_MISSING"; }
expect_env_lines "missing toolchain record omits the skill path and publishes the rest" "$ENV_PT_MISSING" \
  "DEV_ENV_AGENT_GRILL=opencode" \
  "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_PROVIDER=opencode-go" \
  "GH_TOKEN=$GH_VALUE"

PT_EMPTY_RECORD="$FIX/toolchain-empty.env"
printf '%s\n' 'PLAYWRIGHT_BROWSERS_PATH="/opt/ms-playwright"' 'PONYTAIL_SKILL_PATH=""' > "$PT_EMPTY_RECORD"
ROOT_PT_EMPTY="$FIX/vol-pt-empty"
ENV_PT_EMPTY="$FIX/run/pt-empty-env"
STATUS_PT_EMPTY="$FIX/run/pt-empty-status.json"
LOG_PT_EMPTY="$FIX/pt-empty.log"
run_publish_env_with_record "$PT_EMPTY_RECORD" "$ROOT_PT_EMPTY" \
  "$ENV_PT_EMPTY" "$STATUS_PT_EMPTY" "$LOG_PT_EMPTY" \
  "GH_TOKEN=$GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "empty toolchain record value still exits 0" \
  || { bad "empty toolchain record exit $rc"; show_file_redacted "$LOG_PT_EMPTY"; }
expect_env_lines "empty toolchain record value omits the skill path and publishes the rest" "$ENV_PT_EMPTY" \
  "GEMINI_API_KEY=$GEMINI_VALUE" \
  "GH_TOKEN=$GH_VALUE"

PT_BAD_RECORD="$FIX/toolchain-bad.env"
printf '%s\n' 'PONYTAIL_SKILL_PATH="/bad#path"' > "$PT_BAD_RECORD"
ROOT_PT_BAD="$FIX/vol-pt-bad"
ENV_PT_BAD="$FIX/run/pt-bad-env"
STATUS_PT_BAD="$FIX/run/pt-bad-status.json"
LOG_PT_BAD="$FIX/pt-bad.log"
run_publish_env_with_record "$PT_BAD_RECORD" "$ROOT_PT_BAD" \
  "$ENV_PT_BAD" "$STATUS_PT_BAD" "$LOG_PT_BAD" \
  "GH_TOKEN=$GH_VALUE"
rc=$?
[ "$rc" -eq 0 ] && grep -qF -- 'rejected PONYTAIL_SKILL_PATH' "$LOG_PT_BAD" 2>/dev/null \
  && ok "invalid record skill path is rejected by line validation and exits 0" \
  || { bad "invalid record skill path rc=$rc"; show_file_redacted "$LOG_PT_BAD"; }
expect_env_lines "invalid record skill path is omitted and the rest is published" "$ENV_PT_BAD" \
  "GH_TOKEN=$GH_VALUE"

PT_DEPLOY_ENTRY="$FIX/ponytail-deploy-entrypoint.sh"
printf '%s\n' '#!/bin/sh' 'AGENT_ENV_VARS="GH_TOKEN PONYTAIL_SKILL_PATH"' > "$PT_DEPLOY_ENTRY"
ROOT_PT_DEPLOY="$FIX/vol-pt-deploy"
ENV_PT_DEPLOY="$FIX/run/pt-deploy-env"
STATUS_PT_DEPLOY="$FIX/run/pt-deploy-status.json"
LOG_PT_DEPLOY="$FIX/pt-deploy.log"
run_publish_env_with_record "$TOOLCHAIN_RECORD" "$ROOT_PT_DEPLOY" \
  "$ENV_PT_DEPLOY" "$STATUS_PT_DEPLOY" "$LOG_PT_DEPLOY" \
  --entrypoint "$PT_DEPLOY_ENTRY" \
  GH_TOKEN="$GH_VALUE" PONYTAIL_SKILL_PATH='/deploy/SKILL.md'
rc=$?
[ "$rc" -eq 0 ] && ok "writer with deploy value of the same name exits 0" \
  || { bad "deploy value writer exit $rc"; show_file_redacted "$LOG_PT_DEPLOY"; }
expect_env_lines "toolchain record skill path wins over a deploy value with the same name" "$ENV_PT_DEPLOY" \
  "GH_TOKEN=$GH_VALUE" \
  "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"

ROOT_PT_DEPLOY_MISSING="$FIX/vol-pt-deploy-missing"
ENV_PT_DEPLOY_MISSING="$FIX/run/pt-deploy-missing-env"
STATUS_PT_DEPLOY_MISSING="$FIX/run/pt-deploy-missing-status.json"
LOG_PT_DEPLOY_MISSING="$FIX/pt-deploy-missing.log"
run_publish_env_with_record "$FIX/no-such-toolchain" "$ROOT_PT_DEPLOY_MISSING" \
  "$ENV_PT_DEPLOY_MISSING" "$STATUS_PT_DEPLOY_MISSING" "$LOG_PT_DEPLOY_MISSING" \
  --entrypoint "$PT_DEPLOY_ENTRY" \
  GH_TOKEN="$GH_VALUE" PONYTAIL_SKILL_PATH='/deploy/SKILL.md'
rc=$?
[ "$rc" -eq 0 ] && ok "writer with deploy value and missing record exits 0" \
  || { bad "deploy value missing record exit $rc"; show_file_redacted "$LOG_PT_DEPLOY_MISSING"; }
expect_env_lines "missing record omits the skill path even when a deploy value has the same name" "$ENV_PT_DEPLOY_MISSING" \
  "GH_TOKEN=$GH_VALUE"

# ---- 3. corrupt database -----------------------------------------------------
echo "== corrupt database: managed names omitted, unmanaged still written, exit 0 =="
ROOT3="$FIX/vol3"
ENV3="$FIX/run/corrupt-env"
STATUS3="$FIX/run/corrupt-status.json"
LOG3="$FIX/corrupt.log"
mkdir -p "$ROOT3/.dev-server/api"
CORRUPT_DB="$ROOT3/.dev-server/api/settings.db"
printf 'not a sqlite database fixture\n' > "$CORRUPT_DB"
chmod 600 "$CORRUPT_DB"
CORRUPT_HASH="$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)"
CORRUPT_STAT="$(stat -c '%s %Y %a' "$CORRUPT_DB")"
run_publish_env "$ROOT3" "$ENV3" "$STATUS3" "$LOG3" \
  "DEV_ENV_AGENT_GRILL=opencode" "DEV_ENV_PROVIDER_GRILL=opencode-go" \
  "DEV_ENV_PROVIDER=openai" "DEV_ENV_MODEL_DEV_FLOW=openai/gpt-fixture" \
  "OPENAI_API_KEY=$OPENAI_KEY_A" "ANTHROPIC_API_KEY=$ANTHROPIC_KEY" \
  "COPILOT_GITHUB_TOKEN=$COPILOT_KEY" "OPENCODE_GO_API_KEY=$OPENCODE_ALIAS_KEY" \
  "GH_TOKEN=$GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE" \
  "CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_OAUTH_VALUE" \
  "COPILOT_MODEL=$COPILOT_MODEL_VALUE" "PI_MODEL=$PI_VALUE"
rc=$?
[ "$rc" -eq 0 ] && ok "corrupt DB writer exits 0 so SSH starts" \
  || { bad "corrupt DB writer exit $rc"; show_file_redacted "$LOG3"; }
[ "$(stat -c '%a' "$ENV3" 2>/dev/null)" = 600 ] \
  && ok "corrupt DB still writes session env mode 0600" \
  || bad "corrupt DB session env mode is $(stat -c '%a' "$ENV3" 2>/dev/null)"
for line in "GH_TOKEN=$GH_VALUE" "GEMINI_API_KEY=$GEMINI_VALUE" \
  "CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_OAUTH_VALUE" \
  "COPILOT_MODEL=$COPILOT_MODEL_VALUE" "PI_MODEL=$PI_VALUE" \
  "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"; do
  grep -qxF -- "$line" "$ENV3" 2>/dev/null \
    && ok "corrupt DB writes unmanaged ${line%%=*}" \
    || bad "corrupt DB missing unmanaged ${line%%=*}"
done
expect_env_lines "corrupt DB session env carries only unmanaged values and the record skill path" "$ENV3" \
  "CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_OAUTH_VALUE" \
  "COPILOT_MODEL=$COPILOT_MODEL_VALUE" \
  "GEMINI_API_KEY=$GEMINI_VALUE" \
  "GH_TOKEN=$GH_VALUE" \
  "PI_MODEL=$PI_VALUE" \
  "PONYTAIL_SKILL_PATH=$PONYTAIL_VALUE"
! grep -q '^DEV_ENV_' "$ENV3" 2>/dev/null \
  && ! grep -q '^OPENAI_API_KEY=' "$ENV3" \
  && ! grep -q '^ANTHROPIC_API_KEY=' "$ENV3" \
  && ! grep -q '^COPILOT_GITHUB_TOKEN=' "$ENV3" \
  && ! grep -q '^OPENCODE_API_KEY=' "$ENV3" \
  && ! grep -q '^DEVSERVER_' "$ENV3" \
  && ok "corrupt DB leaves all managed names and DEVSERVER_* out of session env" \
  || bad "corrupt DB wrote managed or DEVSERVER_* name"
[ "$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)" = "$CORRUPT_HASH" ] \
  && [ "$(stat -c '%s %Y %a' "$CORRUPT_DB")" = "$CORRUPT_STAT" ] \
  && ok "corrupt DB is untouched" || bad "corrupt DB was modified"
if find "$ROOT3/.dev-server/api" -maxdepth 1 -name 'settings.db-*' | grep -q .; then
  bad "SQLite side file created beside corrupt DB"
else
  ok "no SQLite side file created beside corrupt DB"
fi
status_has "$STATUS3" '.ok == false' \
  && grep -qF -- "$CORRUPT_DB" "$STATUS3" 2>/dev/null \
  && ok "corrupt DB status file is ok:false and names the database path" \
  || bad "corrupt DB status file: $(redact "$(cat "$STATUS3" 2>/dev/null)")"
grep -qF -- "$CORRUPT_DB" "$LOG3" && grep -qi 'unreadable' "$LOG3" \
  && ok "corrupt DB log names the path and problem" \
  || { bad "corrupt DB log missing problem"; show_file_redacted "$LOG3"; }
assert_no_secrets_in "corrupt DB log carries no token or key" "$LOG3" \
  "$TOKEN" "$OPENAI_KEY_A" "$ANTHROPIC_KEY" "$OPENCODE_ALIAS_KEY"

# ---- 4. entrypoint boot order and independence -------------------------------
echo "== entrypoint boot order: publish before sshd, independent of API =="
ENTRY="$DIR/entrypoint.sh"
pub_def_line="$(grep -n '^publish_settings_env()' "$ENTRY" | head -1 | cut -d: -f1)"
pub_call_line="$(grep -n '^publish_settings_env "' "$ENTRY" | tail -1 | cut -d: -f1)"
api_call_line="$(grep -n '^start_settings_api "' "$ENTRY" | tail -1 | cut -d: -f1)"
sshd_line="$(grep -n 'starting sshd' "$ENTRY" | head -1 | cut -d: -f1)"
[ -n "$pub_def_line" ] && [ -n "$pub_call_line" ] && [ -n "$api_call_line" ] && [ -n "$sshd_line" ] \
  && [ "$pub_def_line" -lt "$pub_call_line" ] \
  && [ "$pub_call_line" -lt "$sshd_line" ] \
  && [ "$pub_call_line" -lt "$api_call_line" ] \
  && ok "entrypoint calls env publish before starting the API and before sshd" \
  || bad "entrypoint boot order lines: def=$pub_def_line publish=$pub_call_line api=$api_call_line sshd=$sshd_line"
publish_body="$(sed -n "${pub_def_line},/^}/p" "$ENTRY" 2>/dev/null)"
printf '%s' "$publish_body" | grep -qF -- 'settings-api/publish-env.mjs' \
  && ! printf '%s' "$publish_body" | grep -qE 'server\.mjs|dev-server-settings-api' \
  && ok "entrypoint env publish uses the standalone writer and not the API process" \
  || bad "publish_settings_env depends on the API process"
grep -qF -- 'exec /usr/sbin/sshd' "$ENTRY" \
  && ok "entrypoint still execs sshd after boot preparation" \
  || bad "entrypoint sshd exec missing"
[ -f "$ENV1" ] && ok "standalone boot writer produced the session env without any API process" \
  || bad "standalone boot writer did not produce a session env file"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
