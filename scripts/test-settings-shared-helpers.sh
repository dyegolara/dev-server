#!/usr/bin/env bash
# test-settings-shared-helpers.sh - shared slot validation, persistence,
# session-env limit and published-variable helpers stay single-sourced across
# PATCH, import, validation and publication.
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
FIX="$(mktemp -d /tmp/test-settings-shared-helpers.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

export HOME="$FIX/home"
export DEVSERVER_HOME="$FIX/volume"
export SESSION_ENV_FILE="$FIX/run/env"
export SESSION_ENV_STATE="$FIX/run/dev-env-state.json"
export SETTINGS_API_STATUS_FILE="$FIX/run/status.json"
unset SESSION_ENV_MAX_LINE \
  DEV_ENV_* OPENROUTER_API_KEY OPENCODE_API_KEY OPENAI_API_KEY XAI_API_KEY \
  ANTHROPIC_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  GH_TOKEN GITHUB_TOKEN GEMINI_API_KEY CLAUDE_CODE_OAUTH_TOKEN \
  DEVSERVER_API_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT 2>/dev/null || true
mkdir -p "$HOME" "$DEVSERVER_HOME" "$FIX/run" "$FIX/unit"
NODE_BIN="$(command -v node)"

echo "== check-consistency =="
if out="$(bash "$DIR/scripts/check-consistency.sh" 2>&1)"; then
  ok "current repository passes check-consistency"
else
  bad "current repository failed check-consistency: $out"
fi

# ---- unit checks -------------------------------------------------------------
cat > "$FIX/unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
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

let slotStore;
let storage;
let validation;
let slotValidation;
let settings;
let catalog;
let publishedEnv;
let publishEnv;
await check('shared helper modules load', async () => {
  const load = (file) => import(pathToFileURL(path.join(dir, 'docker/settings-api', file)).href);
  slotStore = await load('slot-store.mjs');
  storage = await load('storage.mjs');
  validation = await load('validation.mjs');
  slotValidation = await load('slot-validation.mjs');
  settings = await load('settings.mjs');
  catalog = await load('catalog.mjs');
  publishedEnv = await load('published-env.mjs');
  publishEnv = await load('publish-env.mjs');
});

await check('catalog validation shares explicitModeRule and mode guards', () => {
  assert.equal(typeof catalog.explicitModeRule, 'function');
  const source = fs.readFileSync(path.join(dir, 'docker/settings-api/catalog-validation.mjs'), 'utf8');
  assert.equal(/function explicitModeRule\b/.test(source), false);
  assert.match(source, /explicitModeRule,/);
  const validateModeBody = source.slice(source.indexOf('function validateMode'));
  assert.equal(/getAgentDefinition\b/.test(validateModeBody), false);
});

await check('settings API sources do not cite files outside the repository', () => {
  const apiDir = path.join(dir, 'docker/settings-api');
  for (const file of fs.readdirSync(apiDir)) {
    if (!file.endsWith('.mjs')) continue;
    const source = fs.readFileSync(path.join(apiDir, file), 'utf8');
    assert.equal(source.includes('research/catalog.md'), false, `${file} cites missing research/catalog.md`);
  }
});

await check('validation.mjs owns the one env positive-int and max-line parser', () => {
  assert.equal(typeof validation.envPositiveInt, 'function');
  assert.equal(validation.DEFAULT_MAX_LINE, 8191);
  assert.equal(validation.resolveMaxLine({}), 8191);
  assert.equal(validation.resolveMaxLine({ SESSION_ENV_MAX_LINE: '64' }), 64);
  assert.equal(validation.resolveMaxLine({ SESSION_ENV_MAX_LINE: '0' }), 8191);
  assert.equal(validation.resolveMaxLine({ SESSION_ENV_MAX_LINE: '-2' }), 8191);
  assert.equal(validation.resolveMaxLine({ SESSION_ENV_MAX_LINE: 'nope' }), 8191);
  assert.equal(validation.resolveMaxLine(undefined), 8191);
  assert.equal(validation.envPositiveInt({ LIMIT: '25' }, 'LIMIT', 10), 25);
  assert.equal(validation.envPositiveInt({ LIMIT: '0' }, 'LIMIT', 10), 10);
  assert.equal(validation.envPositiveInt({ LIMIT: '' }, 'LIMIT', 10), 10);
  assert.equal(validation.envPositiveInt(undefined, 'LIMIT', 10), 10);
  for (const [file, pattern] of [
    ['catalog-lists.mjs', /function envPositiveInt\b/],
    ['refresh.mjs', /function positiveIntMs\b/],
  ]) {
    const source = fs.readFileSync(path.join(dir, 'docker/settings-api', file), 'utf8');
    assert.equal(pattern.test(source), false, `${file} still defines a local env number parser`);
    assert.match(source, /envPositiveInt/, `${file} does not use envPositiveInt`);
  }
});

await check('database module is split by responsibility with no legacy facade', async () => {
  const apiDir = path.join(dir, 'docker/settings-api');
  assert.equal(fs.existsSync(path.join(apiDir, 'db.mjs')), false, 'legacy db.mjs still exists');
  for (const file of fs.readdirSync(apiDir)) {
    if (!file.endsWith('.mjs')) continue;
    const source = fs.readFileSync(path.join(apiDir, file), 'utf8');
    assert.equal(/from ['"]\.\/db\.mjs['"]/.test(source), false, `${file} still imports db.mjs`);
  }
  const owners = [
    ['schema.mjs', ['withTransaction']],
    ['storage.mjs', ['volumeRoot', 'apiDirFor', 'settingsDbPath', 'openSettingsDb']],
    ['slot-store.mjs', ['parseStoredModes', 'slotKey', 'rowToSlot', 'upsertSlot', 'insertWarnings']],
    [
      'meta.mjs',
      [
        'readMeta',
        'writeMeta',
        'readRevision',
        'readPublishedRevision',
        'readHcRefreshRevision',
        'readHcRestartRevision',
        'readHcRefresh',
        'updateHcRefreshMeta',
      ],
    ],
    ['status-file.mjs', ['statusFilePath', 'buildStatus', 'writeStatusFile']],
    ['api-token.mjs', ['tokenFilePath', 'resolveApiToken', 'tokenDigest']],
    ['version.mjs', ['readVersion']],
    ['atomic-write.mjs', ['atomicWriteFile']],
    ['sanitize.mjs', ['sanitizeReason']],
  ];
  for (const [file, symbols] of owners) {
    const mod = await import(pathToFileURL(path.join(apiDir, file)).href);
    for (const symbol of symbols) {
      assert.equal(typeof mod[symbol], 'function', `${file} does not own ${symbol}`);
    }
  }
  const schema = await import(pathToFileURL(path.join(apiDir, 'schema.mjs')).href);
  assert.equal(schema.LATEST_SCHEMA_VERSION, 1);
});

await check('slot-store.mjs owns slot key, row mapping, slot upsert and warning insert', () => {
  assert.equal(typeof slotStore.slotKey, 'function');
  assert.equal(typeof slotStore.rowToSlot, 'function');
  assert.equal(typeof slotStore.upsertSlot, 'function');
  assert.equal(typeof slotStore.insertWarnings, 'function');
  assert.equal(slotStore.slotKey('GRILL', 'primary'), 'GRILL\u0000primary');
  assert.equal(slotStore.slotKey('DEV_FLOW', 'fallback_1'), 'DEV_FLOW\u0000fallback_1');
  assert.deepEqual(
    slotStore.rowToSlot({
      agent: 'opencode',
      provider: 'opencode-go',
      model: '',
      effort: null,
      modes: '["fast","",1,"ultracode"]',
    }),
    {
      agent: 'opencode',
      provider: 'opencode-go',
      model: null,
      effort: null,
      modes: ['fast', 'ultracode'],
    }
  );
  assert.deepEqual(
    slotStore.rowToSlot({
      agent: 'pi',
      provider: 'openrouter',
      model: 'vendor/model-a',
      effort: 'high',
      modes: 'not json',
    }),
    {
      agent: 'pi',
      provider: 'openrouter',
      model: 'vendor/model-a',
      effort: 'high',
      modes: [],
    }
  );
  const root = path.join(fix, 'unit', 'db-helpers');
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  const { db } = opened;
  try {
    slotStore.upsertSlot(db, {
      stage: 'GRILL',
      position: 'primary',
      agent: 'opencode',
      provider: 'opencode-go',
      model: null,
      effort: null,
      modes: [],
    });
    slotStore.upsertSlot(db, {
      stage: 'GRILL',
      position: 'primary',
      agent: 'pi',
      provider: 'openrouter',
      model: 'vendor/model-a',
      effort: 'high',
      modes: ['fast'],
    });
    const rows = db
      .prepare('SELECT stage, position, agent, provider, model, effort, modes FROM slots')
      .all();
    assert.equal(rows.length, 1);
    assert.equal(rows[0].agent, 'pi');
    assert.equal(rows[0].provider, 'openrouter');
    assert.equal(rows[0].model, 'vendor/model-a');
    assert.equal(rows[0].effort, 'high');
    assert.deepEqual(JSON.parse(rows[0].modes), ['fast']);

    slotStore.insertWarnings(db, 'GRILL', 'primary', [
      { field: 'agent', value: 'mystery-agent', message: 'agent is not known' },
      { field: 'modes', value: 'fast', message: 'mode support is not known' },
    ]);
    slotStore.insertWarnings(db, 'GRILL', 'primary', [
      { field: 'agent', value: 'mystery-agent-2', message: 'agent is not known' },
    ]);
    const warnings = db
      .prepare('SELECT field, value, message FROM warnings ORDER BY field')
      .all()
      .map((row) => ({ field: row.field, value: row.value, message: row.message }));
    assert.deepEqual(warnings, [
      { field: 'agent', value: 'mystery-agent-2', message: 'agent is not known' },
      { field: 'modes', value: 'fast', message: 'mode support is not known' },
    ]);
  } finally {
    db.close();
  }
});

await check('validateSlotAgainstCatalog shares warning, refusal and refresh policy', () => {
  assert.equal(typeof slotValidation.validateSlotAgainstCatalog, 'function');
  const emptyCatalog = { agents: [] };

  const unknown = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: {
      agent: 'mystery-agent',
      provider: 'mystery-provider',
      model: 'mystery-model',
      effort: 'high',
      modes: ['fast'],
    },
  });
  assert.deepEqual(unknown, {
    refusal: null,
    warnings: [
      { field: 'agent', value: 'mystery-agent', message: 'agent is not known' },
      { field: 'provider', value: 'mystery-provider', message: 'provider is not known' },
      { field: 'model', value: 'mystery-model', message: 'model could not be verified' },
      { field: 'effort', value: 'high', message: 'effort support is not known' },
      { field: 'modes', value: 'fast', message: 'mode support is not known' },
    ],
    refreshTarget: null,
  });

  const clean = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: { agent: 'opencode', provider: 'opencode-go', model: null, effort: 'high', modes: [] },
  });
  assert.deepEqual(clean, { refusal: null, warnings: [], refreshTarget: null });

  const claudeCatalog = {
    agents: [
      {
        id: 'claude-code',
        providers: [
          {
            id: 'anthropic',
            source: 'models.dev',
            problem: null,
            models: [{ id: 'claude-opus-5-5' }],
          },
        ],
      },
    ],
  };
  const supportedMode = slotValidation.validateSlotAgainstCatalog({
    catalog: claudeCatalog,
    slot: {
      agent: 'claude-code',
      provider: 'anthropic',
      model: 'claude-opus-5-5',
      effort: null,
      modes: ['fast'],
    },
  });
  assert.deepEqual(supportedMode, { refusal: null, warnings: [], refreshTarget: null });

  const badProvider = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: { agent: 'opencode', provider: 'anthropic', model: null, effort: null, modes: [] },
  });
  assert.equal(badProvider.refusal.field, 'provider');
  assert.equal(badProvider.refusal.message, 'provider anthropic is not supported by agent opencode');
  assert.equal(badProvider.refusal.importDetail, 'provider is not supported by agent');
  assert.deepEqual(badProvider.warnings, []);

  const badEffort = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: { agent: 'claude-code', provider: 'anthropic', model: null, effort: 'ultra', modes: [] },
  });
  assert.equal(badEffort.refusal.field, 'effort');
  assert.equal(badEffort.refusal.message, 'effort ultra is not supported');
  assert.equal(badEffort.refusal.importDetail, 'effort is not supported');

  const conflict = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: {
      agent: 'codex',
      provider: 'openai',
      model: null,
      effort: null,
      modes: ['fast', 'ultrafast'],
    },
  });
  assert.equal(conflict.refusal.field, 'modes');
  assert.equal(conflict.refusal.message, 'modes fast and ultrafast cannot be used in the same slot');
  assert.equal(conflict.refusal.importDetail, 'modes fast and ultrafast cannot be used in the same slot');

  const badMode = slotValidation.validateSlotAgainstCatalog({
    catalog: emptyCatalog,
    slot: { agent: 'opencode', provider: 'opencode-go', model: null, effort: null, modes: ['bogus'] },
  });
  assert.equal(badMode.refusal.field, 'modes');
  assert.equal(badMode.refusal.message, 'mode bogus is not supported');
  assert.equal(badMode.refusal.importDetail, 'a mode is not supported');

  const cliCatalog = {
    agents: [
      {
        id: 'opencode',
        providers: [{ id: 'opencode-go', source: 'agent-cli', problem: null, models: [] }],
      },
    ],
  };
  const refreshSlot = {
    agent: 'opencode',
    provider: 'opencode-go',
    model: 'new-model',
    effort: 'high',
    modes: ['fast'],
  };
  const refresh = slotValidation.validateSlotAgainstCatalog({
    catalog: cliCatalog,
    slot: refreshSlot,
    allowRefresh: true,
  });
  assert.deepEqual(refresh, {
    refusal: null,
    warnings: [],
    refreshTarget: { agent: 'opencode', provider: 'opencode-go' },
  });
  const refused = slotValidation.validateSlotAgainstCatalog({
    catalog: cliCatalog,
    slot: refreshSlot,
    allowRefresh: false,
  });
  assert.equal(refused.refusal.field, 'model');
  assert.equal(
    refused.refusal.message,
    'model new-model is not listed by agent opencode for provider opencode-go'
  );
  assert.equal(refused.refusal.importDetail, 'model is not listed by agent for provider');
  assert.deepEqual(refused.warnings, []);

  const staleCatalog = {
    agents: [
      {
        id: 'opencode',
        providers: [{ id: 'opencode-go', source: 'agent-cli', problem: 'refresh failed', models: [] }],
      },
    ],
  };
  const stale = slotValidation.validateSlotAgainstCatalog({
    catalog: staleCatalog,
    slot: { agent: 'opencode', provider: 'opencode-go', model: 'new-model', effort: null, modes: [] },
    allowRefresh: false,
  });
  assert.deepEqual(stale, {
    refusal: null,
    warnings: [{ field: 'model', value: 'new-model', message: 'model could not be verified' }],
    refreshTarget: null,
  });
});

await check('shell session-env validation copy is gone with the deploy-only writer', () => {
  const source = fs.readFileSync(path.join(dir, 'docker/session-env.sh'), 'utf8');
  assert.equal(/session_env_validate_value|session_env_write_from_deploy/.test(source), false);
  assert.equal(/SESSION_ENV_MAX_LINE/.test(source), false);
});

await check('injected-key whitelist parser matches the shell extractor across block shapes', () => {
  const extractor = path.join(dir, 'scripts/extract-agent-keys.sh');
  const fixturesDir = path.join(fix, 'unit', 'whitelist-parity');
  fs.mkdirSync(fixturesDir, { recursive: true });
  const shellKeys = (file) =>
    execFileSync(
      'bash',
      ['-c', '. "$1"; extract_agent_keys "$2"', 'bash', extractor, file],
      { encoding: 'utf8' }
    )
      .split('\n')
      .map((line) => line.trim())
      .filter((line) => line !== '');
  const cases = [
    {
      name: 'multiline-backslash-continued',
      content:
        '#!/bin/sh\nAGENT_ENV_VARS="ALPHA BETA \\\nGAMMA DELTA \\\nEPSILON"\necho after\n',
      expected: ['ALPHA', 'BETA', 'DELTA', 'EPSILON', 'GAMMA'],
    },
    {
      name: 'multiline-plain',
      content: '#!/bin/sh\nAGENT_ENV_VARS="ALPHA\nBETA GAMMA"\n',
      expected: ['ALPHA', 'BETA', 'GAMMA'],
    },
    {
      name: 'single-line-does-not-absorb-later-quotes',
      content:
        '#!/bin/sh\nAGENT_ENV_VARS="GH_TOKEN PI_MODEL"\necho "UNRELATED"\nAGENT_ENV_VARS="SECOND_BLOCK"\n',
      expected: ['GH_TOKEN', 'PI_MODEL'],
    },
    {
      name: 'tabs-duplicates-and-invalid-tokens',
      content:
        '#!/bin/sh\nAGENT_ENV_VARS="BETA\tALPHA  BETA \\\n C 1BAD lower/name END"\n',
      expected: ['ALPHA', 'BETA', 'C', 'END'],
    },
    {
      name: 'marker-outside-line-start-is-ignored',
      content: '#!/bin/sh\n# AGENT_ENV_VARS="COMMENTED_OUT"\nAGENT_ENV_VARS="REAL_KEY"\n',
      expected: ['REAL_KEY'],
    },
  ];
  for (const item of cases) {
    const file = path.join(fixturesDir, `${item.name}.sh`);
    fs.writeFileSync(file, item.content);
    const jsKeys = publishEnv.extractAgentKeys(file);
    const shKeys = shellKeys(file);
    assert.deepEqual(jsKeys, item.expected, `${item.name}: JS reader keys`);
    assert.deepEqual(shKeys, item.expected, `${item.name}: shell extractor keys`);
    assert.deepEqual(jsKeys, shKeys, `${item.name}: parsers diverged`);
  }

  const entrypoint = path.join(dir, 'entrypoint.sh');
  const realJs = publishEnv.extractAgentKeys(entrypoint);
  const realSh = shellKeys(entrypoint);
  assert.deepEqual(realJs, realSh, 'real entrypoint parsers diverged');
  assert.ok(realJs.includes('GH_TOKEN'), 'real entrypoint missing GH_TOKEN');

  const modifiedFile = path.join(fixturesDir, 'entrypoint-added-removed.sh');
  const modifiedContent = fs
    .readFileSync(entrypoint, 'utf8')
    .replace('AGENT_ENV_VARS="', 'AGENT_ENV_VARS="ADDED_ONLY_KEY ')
    .replace('GH_TOKEN ', '');
  fs.writeFileSync(modifiedFile, modifiedContent);
  const expectedModified = [...realJs.filter((key) => key !== 'GH_TOKEN'), 'ADDED_ONLY_KEY'].sort();
  assert.deepEqual(publishEnv.extractAgentKeys(modifiedFile), expectedModified);
  assert.deepEqual(shellKeys(modifiedFile), expectedModified);
  assert.deepEqual(
    publishEnv.extractAgentKeys(modifiedFile),
    shellKeys(modifiedFile),
    'added/removed key parsers diverged'
  );
});

await check('slot validation and publication share one slot-to-env mapping', () => {
  assert.equal(typeof settings.slotEnvName, 'function');
  assert.equal(typeof publishedEnv.slotPublishedEntries, 'function');
  assert.equal(settings.slotEnvName('AGENT', 'GRILL', 'primary'), 'DEV_ENV_AGENT_GRILL');
  assert.equal(
    settings.slotEnvName('model', 'GRILL', 'fallback_1'),
    'DEV_ENV_MODEL_FALLBACK_1_GRILL'
  );
  assert.ok(settings.managedEnvNames().has(settings.slotEnvName('MODES', 'BABYSIT_PR', 'fallback_2')));

  const slot = {
    agent: 'opencode',
    provider: 'opencode-go',
    model: 'deepseek-v4.1-flash',
    effort: 'high',
    modes: ['fast', 'ultracode'],
  };
  const entries = publishedEnv.slotPublishedEntries(slot, { stage: 'GRILL', position: 'primary' });
  assert.deepEqual(entries, [
    { field: 'agent', name: 'DEV_ENV_AGENT_GRILL', value: 'opencode' },
    { field: 'provider', name: 'DEV_ENV_PROVIDER_GRILL', value: 'opencode-go' },
    { field: 'model', name: 'DEV_ENV_MODEL_GRILL', value: 'opencode-go/deepseek-v4.1-flash-fast' },
    { field: 'effort', name: 'DEV_ENV_EFFORT_GRILL', value: 'high' },
    { field: 'modes', name: 'DEV_ENV_MODES_GRILL', value: 'ultracode' },
  ]);

  const root = path.join(fix, 'unit', 'mapping-shared');
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  try {
    opened.db
      .prepare(
        `INSERT INTO slots(stage, position, agent, provider, model, effort, modes)
         VALUES (?, ?, ?, ?, ?, ?, ?)`
      )
      .run(
        'GRILL',
        'primary',
        slot.agent,
        slot.provider,
        slot.model,
        slot.effort,
        JSON.stringify(slot.modes)
      );
    const vars = publishedEnv.publishedVariables(opened.db);
    for (const entry of entries) {
      assert.equal(vars[entry.name], entry.value, `${entry.name} not published from shared mapping`);
    }
  } finally {
    opened.db.close();
  }

  const maxLine = 64;
  const badSlot = { ...slot, model: 'm'.repeat(40), modes: [] };
  const failures = slotValidation.validateSlotEnvEncoding(badSlot, {
    stage: 'GRILL',
    position: 'primary',
    maxLine,
  });
  assert.equal(failures.length, 1);
  assert.equal(failures[0].field, 'model');
  assert.equal(failures[0].name, 'DEV_ENV_MODEL_GRILL');
  assert.equal(failures[0].value, `opencode-go/${'m'.repeat(40)}`);
  assert.match(failures[0].reason, /line exceeds 64 bytes/);

  const apiDir = path.join(dir, 'docker/settings-api');
  for (const file of ['slot-validation.mjs', 'deploy-import.mjs', 'patch.mjs']) {
    const source = fs.readFileSync(path.join(apiDir, file), 'utf8');
    assert.equal(source.includes('DEV_ENV_'), false, `${file} still composes DEV_ENV_* names`);
  }
  const slotValidationSource = fs.readFileSync(path.join(apiDir, 'slot-validation.mjs'), 'utf8');
  assert.match(slotValidationSource, /slotPublishedEntries/);
  const validateEncodingBody = slotValidationSource.slice(
    slotValidationSource.indexOf('export function validateSlotEnvEncoding'),
    slotValidationSource.indexOf('export function validateSlotAgainstCatalog')
  );
  assert.equal(/\.join\(','\)/.test(validateEncodingBody), false);
  assert.equal(/\$\{[^}]*provider[^}]*\}\//.test(validateEncodingBody), false);
  const publishSource = fs.readFileSync(path.join(apiDir, 'published-env.mjs'), 'utf8');
  assert.match(publishSource, /export function slotPublishedEntries/);
  assert.match(publishSource, /slotPublishedEntries\(/);
});

await check('published env round-trips slots and pins deterministic -fast folding', () => {
  assert.deepEqual(settings.SLOT_ENV_FIELDS, ['AGENT', 'PROVIDER', 'MODEL', 'EFFORT', 'MODES']);
  assert.equal(typeof publishedEnv.slotFromPublishedEnv, 'function');
  const roundTrip = (slot, stage = 'GRILL', position = 'primary') => {
    const values = new Map(
      publishedEnv.slotPublishedEntries(slot, { stage, position })
        .map((entry) => [entry.name, entry.value])
    );
    return publishedEnv.slotFromPublishedEnv(values, { stage, position });
  };
  const slots = [
    {
      agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash',
      effort: 'high', modes: ['fast', 'ultracode'],
    },
    {
      agent: 'pi', provider: 'openrouter', model: 'vendor/model-a',
      effort: 'off', modes: ['fast'],
    },
    {
      agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-5-5',
      effort: 'high', modes: ['fast', 'ultracode'],
    },
    {
      agent: 'codex', provider: 'openai', model: 'gpt-6.3-4096',
      effort: 'high', modes: ['fast'],
    },
    {
      agent: 'hermes', provider: 'nousresearch/portal', model: 'hermes-model',
      effort: null, modes: [],
    },
  ];
  for (const slot of slots) {
    assert.deepEqual(roundTrip(slot), slot, `${slot.agent} slot round-trip`);
  }
  // The published env is lossy: a stored <base>-fast model with modes [] looks
  // identical to base + fast, so reconstruction deterministically folds it to
  // base model + fast mode (the policy needed for the GET /v1/settings match).
  const directFast = new Map([
    [settings.slotEnvName('AGENT', 'GRILL', 'primary'), 'opencode'],
    [settings.slotEnvName('PROVIDER', 'GRILL', 'primary'), 'opencode-go'],
    [settings.slotEnvName('MODEL', 'GRILL', 'primary'), 'opencode-go/deepseek-v4.1-flash-fast'],
  ]);
  assert.deepEqual(
    publishedEnv.slotFromPublishedEnv(directFast, { stage: 'GRILL', position: 'primary' }),
    {
      agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash',
      effort: null, modes: ['fast'],
    }
  );
  // xai/grok has no model-id fast delivery, so a -fast model stays literal.
  const literalFast = new Map([
    [settings.slotEnvName('AGENT', 'GRILL', 'primary'), 'grok-build'],
    [settings.slotEnvName('PROVIDER', 'GRILL', 'primary'), 'xai'],
    [settings.slotEnvName('MODEL', 'GRILL', 'primary'), 'xai/grok-4.7-fast'],
  ]);
  assert.deepEqual(
    publishedEnv.slotFromPublishedEnv(literalFast, { stage: 'GRILL', position: 'primary' }),
    {
      agent: 'grok-build', provider: 'xai', model: 'grok-4.7-fast',
      effort: null, modes: [],
    }
  );
  assert.equal(
    publishedEnv.slotFromPublishedEnv(new Map(), { stage: 'GRILL', position: 'primary' }),
    null
  );
});

console.log(`UNIT_PASS=${pass} UNIT_FAIL=${fail}`);
process.exit(fail === 0 ? 0 : 1);
NODE

UNIT_LOG="$FIX/unit.log"
"$NODE_BIN" "$FIX/unit.mjs" "$DIR" "$FIX" >"$UNIT_LOG" 2>&1
unit_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    UNIT_PASS=*|UNIT_FAIL=*) ;;
    *) echo "$line" ;;
  esac
done < "$UNIT_LOG"
if [ "$unit_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT_LOG"; then
  bad "unit test program exited $unit_rc"
fi

echo "== shared process cleanup and tracked-PID helper =="
cleanup_fix="$FIX/cleanup-case"
mkdir -p "$cleanup_fix"
sleep 300 &
cleanup_child=$!
if type settings_test_track_pid >/dev/null 2>&1 && \
   type settings_test_cleanup >/dev/null 2>&1; then
  settings_test_track_pid "$cleanup_child"
  settings_test_cleanup "$cleanup_fix"
fi
if [ ! -d "$cleanup_fix" ] && ! kill -0 "$cleanup_child" 2>/dev/null; then
  ok "shared cleanup kills and reaps tracked children and removes the fixture directory"
else
  bad "shared cleanup left dir=$([ -d "$cleanup_fix" ] && echo present || echo gone) child=$(kill -0 "$cleanup_child" 2>/dev/null && echo alive || echo gone)"
fi
if kill -0 "$cleanup_child" 2>/dev/null; then
  kill "$cleanup_child" 2>/dev/null || true
fi
wait "$cleanup_child" 2>/dev/null || true

for test_script in test-settings-api.sh test-settings-catalog.sh \
  test-settings-env.sh test-settings-keys.sh test-settings-modes.sh \
  test-settings-patch.sh test-settings-refresh.sh test-settings-shared-helpers.sh \
  test-settings-api-deploy-env.sh test-settings-chains.sh \
  test-settings-chains-states.sh test-settings-chains-preset.sh \
  test-settings-chains-cache.sh test-settings-chains-docs.sh; do
  if grep -qF 'settings_test_cleanup_on_exit "$FIX"' "$DIR/scripts/$test_script" && \
     ! grep -qE 'TRACKED_PIDS\+?=' "$DIR/scripts/$test_script"; then
    ok "$test_script uses the shared cleanup and tracked-PID helper"
  else
    bad "$test_script duplicates process cleanup or tracked-PID state"
  fi
done

echo "== host-conditional node/jq skips =="
GUARD_NO_NODE="$FIX/guard-no-node"
GUARD_NO_JQ="$FIX/guard-no-jq"
bash_bin="$(command -v bash)"
make_guard_bin() { # <dir> <excluded-tool> : PATH with every current tool except one
  local dir="$1" excluded="$2" d f name
  mkdir -p "$dir"
  local IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -f "$f" ] && [ -x "$f" ] || continue
      name="${f##*/}"
      [ "$name" = "$excluded" ] && continue
      if [ ! -e "$dir/$name" ] && [ ! -L "$dir/$name" ]; then
        ln -s "$f" "$dir/$name"
      fi
    done
  done
}
make_guard_bin "$GUARD_NO_NODE" node
make_guard_bin "$GUARD_NO_JQ" jq
for test_script in \
  test-settings-api.sh test-settings-keys.sh test-settings-catalog.sh \
  test-settings-env.sh test-settings-modes.sh test-settings-patch.sh \
  test-settings-refresh.sh test-settings-shared-helpers.sh test-provider-key-pin.sh \
  test-settings-api-deploy-env.sh test-settings-chains.sh \
  test-settings-chains-states.sh test-settings-chains-preset.sh \
  test-settings-chains-cache.sh test-settings-chains-docs.sh \
  test-session-env.sh test-session-env-doctor.sh; do
  out="$(PATH="$GUARD_NO_NODE" "$bash_bin" "$DIR/scripts/$test_script" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q '^SKIP: .*node'; then
    ok "$test_script skips without node and names node"
  else
    bad "$test_script without node: rc=$rc out=$(printf '%s' "$out" | head -2 | tr '\n' ' ')"
  fi
  out="$(PATH="$GUARD_NO_JQ" "$bash_bin" "$DIR/scripts/$test_script" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -q '^SKIP: .*jq'; then
    ok "$test_script skips without jq and names jq"
  else
    bad "$test_script without jq: rc=$rc out=$(printf '%s' "$out" | head -2 | tr '\n' ' ')"
  fi
done

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
