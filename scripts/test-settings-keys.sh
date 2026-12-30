#!/usr/bin/env bash
# test-settings-keys.sh - provider keys API, validation, write-only storage,
# revision behavior and post-commit seam.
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
FIX="$(mktemp -d /tmp/test-settings-keys.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

settings_test_cleanup_on_exit "$FIX"

export DEVSERVER_HOME="$FIX/volume-default"
export HOME="$FIX/home"
export SESSION_ENV_FILE="$FIX/run/env"
export SETTINGS_API_STATUS_FILE="$FIX/run/settings-api-status.json"
unset SESSION_ENV_MAX_LINE \
  DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT \
  OPENROUTER_API_KEY OPENCODE_API_KEY OPENAI_API_KEY XAI_API_KEY \
  ANTHROPIC_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  GH_TOKEN GITHUB_TOKEN GEMINI_API_KEY CLAUDE_CODE_OAUTH_TOKEN 2>/dev/null || true

mkdir -p "$DEVSERVER_HOME" "$HOME" "$FIX/run" "$FIX/unit"
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"
printf '2.0.0\n' > "$FIX/version"
export DEVSERVER_VERSION_FILE="$FIX/version"

# Fake fixture values. None is a real credential.
TOKEN='tok-fixture-450-keys'
KEY_A='sk-fixturekey450-alpha'
KEY_B='sk-fixturekey450-beta'
KEY_OG='sk-fixturekey450-opencode-go'
BAD_NL=$'sk-fixturekey450-newline\nsecond-line'
BAD_CR=$'sk-fixturekey450-cr\rsecond-line'
BAD_HASH='sk-fixturekey450-hash#tail'
BAD_BSLASH='sk-fixturekey450-backslash\'
REFUSE_KEY='sk-fixturekey450-refused'
SENSITIVE+=("$TOKEN" "$KEY_A" "$KEY_B" "$KEY_OG" "$BAD_NL" "$BAD_CR" \
  "$BAD_HASH" "$BAD_BSLASH" "$REFUSE_KEY")

# ---- unit checks (direct keys module, scratch DB) ----------------------------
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

let keys;
let settings;
let slotStore;
let storage;
let validation;
try {
  keys = await import(pathToFileURL(path.join(dir, 'docker/settings-api/keys.mjs')).href);
  settings = await import(pathToFileURL(path.join(dir, 'docker/settings-api/settings.mjs')).href);
  slotStore = await import(pathToFileURL(path.join(dir, 'docker/settings-api/slot-store.mjs')).href);
  storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
  validation = await import(pathToFileURL(path.join(dir, 'docker/settings-api/validation.mjs')).href);
} catch (err) {
  console.log(`FAIL: keys module imports - ${String(err.message).split('\n')[0]}`);
  process.exit(1);
}

const KEY_A = 'sk-fixturekey450-unit-a';
const KEY_B = 'sk-fixturekey450-unit-b';
const KEY_OG = 'sk-fixturekey450-unit-opencode-go';
const REFUSE = 'sk-fixturekey450-unit-refused';
const MARK = 'fixturekey450';
const BAD_VALUES = [
  'sk-fixturekey450-unit-nl\nsecond',
  'sk-fixturekey450-unit-cr\rsecond',
  'sk-fixturekey450-unit-hash#tail',
  'sk-fixturekey450-unit-backslash\\',
];

function openDb(name) {
  const root = path.join(fix, 'unit', name);
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  return { db: opened.db, root };
}

function revisionOf(db) {
  const row = db.prepare("SELECT value FROM meta WHERE key = 'revision'").get();
  return Number.parseInt(row.value, 10);
}

function keyRow(db, provider) {
  return db.prepare('SELECT key_value FROM provider_keys WHERE provider = ?').get(provider) || null;
}

function responseText(res) {
  return JSON.stringify(res.body);
}

await check('parseKeyPath decodes one path segment and guards shape', () => {
  assert.deepEqual(keys.parseKeyPath('/v1/keys/openai'), { ok: true, provider: 'openai' });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/nousresearch%2Fportal'), { ok: true, provider: 'nousresearch/portal' });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/opencode%2Dgo'), { ok: true, provider: 'opencode-go' });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/%E0%A4%A'), { ok: false, status: 400 });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/%'), { ok: false, status: 400 });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/'), { ok: false, status: 404 });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/openai/extra'), { ok: false, status: 404 });
  assert.deepEqual(keys.parseKeyPath('/v1/keys/openai/'), { ok: false, status: 404 });
  assert.deepEqual(keys.parseKeyPath('/v1/keys//openai'), { ok: false, status: 404 });
  assert.deepEqual(keys.parseKeyPath('/v1/settings'), { ok: false, status: 404 });
});

await check('known key variables map providers and portal has none', () => {
  assert.equal(keys.providerKeyVariable('openai'), 'OPENAI_API_KEY');
  assert.equal(keys.providerKeyVariable('opencode-go'), 'OPENCODE_API_KEY');
  assert.equal(keys.providerKeyVariable('copilot'), 'COPILOT_GITHUB_TOKEN');
  assert.equal(keys.providerKeyVariable('nousresearch/portal'), null);
  assert.equal(keys.providerKeyVariable('unknown-provider'), null);
  assert.equal(keys.providerKeyVariable('__proto__'), null);
  assert.equal(keys.providerKeyVariable('constructor'), null);
});

await check('shared session env validation module matches key/import rules', () => {
  assert.equal(validation.DEFAULT_MAX_LINE, 8191);
  assert.equal(validation.validateSessionEnvValue('KEY', 'fixture-ok'), null);
  assert.equal(validation.validateSessionEnvValue('KEY', BAD_VALUES[0]), 'contains a line break');
  assert.equal(validation.validateSessionEnvValue('KEY', BAD_VALUES[1]), 'contains a line break');
  assert.equal(validation.validateSessionEnvValue('KEY', BAD_VALUES[2]), 'contains #');
  assert.equal(validation.validateSessionEnvValue('KEY', BAD_VALUES[3]), 'trailing backslash');
  const prefixLen = Buffer.byteLength('KEY=');
  assert.equal(validation.validateSessionEnvValue('KEY', 'a'.repeat(8190 - prefixLen)), null);
  assert.equal(validation.validateSessionEnvValue('KEY', 'a'.repeat(8191 - prefixLen)), 'line exceeds 8191 bytes');
  assert.equal(validation.validateSessionEnvValue('BAD=NAME', 'value'), 'invalid name');
  assert.equal(validation.validateSessionEnvValue('KEY', 123), 'invalid value');
  assert.deepEqual(slotStore.parseStoredModes('["fast","",1,"ultracode"]'), ['fast', 'ultracode']);
  assert.deepEqual(slotStore.parseStoredModes('not json'), []);
  assert.deepEqual(slotStore.parseStoredModes(null), []);
});

await check('PUT, no-op PUT, replace, DELETE and no-op DELETE through handleKeyRequest', async () => {
  const { db } = openDb('mutations');
  const hookCalls = [];
  const hook = (info) => {
    const row = keyRow(db, info.provider);
    hookCalls.push({
      provider: info.provider,
      action: info.action,
      revision: revisionOf(db),
      present: Boolean(row),
    });
  };
  const handle = (args) => keys.handleKeyRequest({ db, postCommitHook: hook, ...args });
  try {
    let res = await handle({ method: 'PUT', pathname: '/v1/keys/openai', body: { key: KEY_A } });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 1);
    assert.equal(res.body.keys.openai, true);
    assert.equal(res.body.keys.xai, false);
    assert.equal(responseText(res).includes(MARK), false, 'response must not contain key');
    assert.ok(keyRow(db, 'openai') && keyRow(db, 'openai').key_value === KEY_A, 'stored key mismatch');
    assert.deepEqual(hookCalls, [{ provider: 'openai', action: 'set', revision: 1, present: true }]);

    // same-value PUT is a no-op: revision and hook unchanged
    res = await handle({ method: 'PUT', pathname: '/v1/keys/openai', body: { key: KEY_A } });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 1);
    assert.equal(res.body.keys.openai, true);
    assert.equal(responseText(res).includes(MARK), false, 'response must not contain key');
    assert.equal(hookCalls.length, 1);
    assert.equal(revisionOf(db), 1);

    // changing the value increments the revision
    res = await handle({ method: 'PUT', pathname: '/v1/keys/openai', body: { key: KEY_B } });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 2);
    assert.ok(keyRow(db, 'openai') && keyRow(db, 'openai').key_value === KEY_B, 'stored key mismatch');
    assert.equal(hookCalls.length, 2);
    assert.deepEqual(hookCalls[1], { provider: 'openai', action: 'set', revision: 2, present: true });

    // delete removes the row; deleting again is a no-op
    res = await handle({ method: 'DELETE', pathname: '/v1/keys/openai' });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 3);
    assert.equal(res.body.keys.openai, false);
    assert.equal(keyRow(db, 'openai'), null);
    assert.equal(responseText(res).includes(MARK), false, 'response must not contain key');
    assert.equal(hookCalls.length, 3);
    assert.deepEqual(hookCalls[2], { provider: 'openai', action: 'delete', revision: 3, present: false });

    res = await handle({ method: 'DELETE', pathname: '/v1/keys/openai' });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 3);
    assert.equal(res.body.keys.openai, false);
    assert.equal(hookCalls.length, 3);
    assert.equal(revisionOf(db), 3);

    // URL-encoded known provider id resolves and stores under the decoded id
    res = await handle({ method: 'PUT', pathname: '/v1/keys/opencode%2Dgo', body: { key: KEY_OG } });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 4);
    assert.equal(res.body.keys['opencode-go'], true);
    assert.ok(keyRow(db, 'opencode-go') && keyRow(db, 'opencode-go').key_value === KEY_OG, 'stored key mismatch');

    assert.equal(Object.hasOwn(keys, 'savedProviderKeys'), false, 'dead savedProviderKeys getter still exported');
    assert.equal(responseText(res).includes(MARK), false, 'response must not contain key');
  } finally {
    db.close();
  }
});

await check('refused requests return 422 with field and change nothing', async () => {
  const { db } = openDb('refusals');
  let hookCalls = 0;
  const hook = () => { hookCalls += 1; };
  try {
    const cases = [
      { method: 'PUT', pathname: '/v1/keys/unknown-provider', body: { key: REFUSE }, field: 'provider' },
      { method: 'PUT', pathname: '/v1/keys/nousresearch%2Fportal', body: { key: REFUSE }, field: 'provider' },
      { method: 'DELETE', pathname: '/v1/keys/unknown-provider', field: 'provider' },
      { method: 'DELETE', pathname: '/v1/keys/nousresearch%2Fportal', field: 'provider' },
      { method: 'PUT', pathname: '/v1/keys/openai', body: {}, field: 'key' },
      { method: 'PUT', pathname: '/v1/keys/openai', field: 'key' },
      { method: 'PUT', pathname: '/v1/keys/openai', body: { key: '' }, field: 'key' },
      { method: 'PUT', pathname: '/v1/keys/openai', body: { key: 123 }, field: 'key' },
      { method: 'PUT', pathname: '/v1/keys/openai', body: { key: null }, field: 'key' },
      { method: 'PUT', pathname: '/v1/keys/openai', body: [], field: 'key' },
      ...BAD_VALUES.map((value) => ({ method: 'PUT', pathname: '/v1/keys/openai', body: { key: value }, field: 'key' })),
      {
        method: 'PUT',
        pathname: '/v1/keys/openai',
        body: { key: `sk-${MARK}-${'x'.repeat(9000)}` },
        field: 'key',
      },
    ];
    for (const item of cases) {
      const res = await keys.handleKeyRequest({ db, postCommitHook: hook, ...item });
      assert.equal(res.status, 422, `${item.method} ${item.pathname} status`);
      assert.equal(res.body.field, item.field, `${item.method} ${item.pathname} field`);
      assert.equal(typeof res.body.error, 'string', 'error message missing');
      assert.ok(res.body.error.length > 0, 'error message empty');
      assert.equal(responseText(res).includes(MARK), false, 'error response leaked key');
      assert.equal(revisionOf(db), 0, 'refusal changed revision');
      assert.equal(db.prepare('SELECT COUNT(*) AS n FROM provider_keys').get().n, 0, 'refusal wrote a row');
      assert.equal(hookCalls, 0, 'refusal ran commit hook');
    }
  } finally {
    db.close();
  }
});

await check('key line length boundary matches the 8191-byte session env limit', async () => {
  const { db } = openDb('length');
  try {
    const prefix = settings.PROVIDER_KEY_VARS.openai + '=';
    const prefixBytes = Buffer.byteLength(prefix);
    const rejectLen = 8191 - prefixBytes;
    const acceptLen = 8190 - prefixBytes;
    const keyPrefix = `sk-${MARK}-`;
    const fill = keyPrefix.length;
    let res = await keys.handleKeyRequest({
      db,
      method: 'PUT',
      pathname: '/v1/keys/openai',
      body: { key: `${keyPrefix}${'a'.repeat(rejectLen - fill)}` },
    });
    // the key line is exactly 8191 bytes -> refused
    assert.equal(res.status, 422);
    assert.equal(res.body.field, 'key');
    assert.equal(revisionOf(db), 0);
    assert.equal(keyRow(db, 'openai'), null);

    const acceptKey = `${keyPrefix}${'b'.repeat(acceptLen - fill)}`;
    assert.equal(Buffer.byteLength(acceptKey), acceptLen);
    res = await keys.handleKeyRequest({ db, method: 'PUT', pathname: '/v1/keys/openai', body: { key: acceptKey } });
    assert.equal(res.status, 200);
    assert.equal(res.body.revision, 1);
    assert.equal(responseText(res).includes(MARK), false, 'response leaked key');

    const tooLongKey = `${keyPrefix}${'c'.repeat(rejectLen - fill)}`;
    assert.equal(Buffer.byteLength(tooLongKey), rejectLen);
    res = await keys.handleKeyRequest({ db, method: 'PUT', pathname: '/v1/keys/openai', body: { key: tooLongKey } });
    assert.equal(res.status, 422);
    assert.equal(res.body.field, 'key');
    assert.equal(revisionOf(db), 1);
    assert.ok(keyRow(db, 'openai') && keyRow(db, 'openai').key_value === acceptKey, 'accepted key changed');
  } finally {
    db.close();
  }
});

await check('PUT key honors lowered SESSION_ENV_MAX_LINE from the passed env', async () => {
  const { db } = openDb('max-line-env');
  try {
    const maxLine = 64;
    const prefix = settings.PROVIDER_KEY_VARS.openai + '=';
    const prefixBytes = Buffer.byteLength(prefix);
    const rejectKey = `sk-fixturekey450-${'x'.repeat(maxLine - prefixBytes)}`;
    const acceptKey = 'sk-fixturekey450-maxline-ok';
    const env = { SESSION_ENV_MAX_LINE: String(maxLine) };
    let res = await keys.handleKeyRequest({
      db,
      env,
      method: 'PUT',
      pathname: '/v1/keys/openai',
      body: { key: rejectKey },
    });
    assert.equal(res.status, 422);
    assert.equal(res.body.field, 'key');
    assert.ok(res.body.error.includes(`exceeds ${maxLine} bytes`), 'error did not name configured limit');
    assert.equal(revisionOf(db), 0);
    assert.equal(keyRow(db, 'openai'), null);

    res = await keys.handleKeyRequest({
      db,
      env,
      method: 'PUT',
      pathname: '/v1/keys/openai',
      body: { key: acceptKey },
    });
    assert.equal(res.status, 200);
    assert.equal(res.body.keys.openai, true);
    assert.ok(keyRow(db, 'openai') && keyRow(db, 'openai').key_value === acceptKey, 'key not stored');
  } finally {
    db.close();
  }
});

await check('failed transaction rolls back both row and revision and skips hook', async () => {
  const { db } = openDb('rollback');
  let hookCalls = 0;
  const hook = () => { hookCalls += 1; };
  try {
    db.exec(`
      CREATE TRIGGER fixture_fail_revision BEFORE UPDATE ON meta
      WHEN NEW.key = 'revision'
      BEGIN SELECT RAISE(ABORT, 'fixture revision failure'); END;
    `);
    let threw = false;
    try {
      await keys.handleKeyRequest({
        db,
        method: 'PUT',
        pathname: '/v1/keys/openai',
        body: { key: KEY_A },
        postCommitHook: hook,
      });
    } catch {
      threw = true;
    }
    assert.equal(threw, true, 'transaction failure did not propagate');
    assert.equal(revisionOf(db), 0, 'revision changed after rollback');
    assert.equal(keyRow(db, 'openai'), null, 'row survived rollback');
    assert.equal(hookCalls, 0, 'hook ran after failed transaction');
  } finally {
    db.close();
  }
});

await check('dead savedProviderKeys getter is removed from the keys module', () => {
  assert.equal(Object.hasOwn(keys, 'savedProviderKeys'), false);
  assert.equal(Object.hasOwn(keys, 'providerKeyVariable'), true);
  assert.equal(Object.hasOwn(keys, 'handleKeyRequest'), true);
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
    *) redact "$line"; echo ;;
  esac
done < "$UNIT_LOG"
if [ "$unit_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT_LOG"; then
  bad "unit test program exited $unit_rc"
fi

# ---- HTTP API fixture --------------------------------------------------------
ACTIVE_PID=""
PORT=""
DB_PATH=""
API_LOG=""

stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_api() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  local -a env_args=() extra_flags=()
  local arg
  for arg in "$@"; do
    case "$arg" in
      SESSION_ENV_FILE=*) extra_flags+=(--session-env-file "${arg#*=}") ;;
      *) env_args+=("$arg") ;;
    esac
  done
  settings_api_start ACTIVE_PID PORT "$log" node "$DIR/docker/settings-api/server.mjs" \
    SETTINGS_API_HC_TIMEOUT_MS=500 SETTINGS_API_HC_RETRY_MS=60000 \
    "${env_args[@]}" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --status-file "$root/settings-api-status.json" \
    --session-env-file "$FIX/run/env" \
    --session-env-state "$FIX/run/dev-env-state.json" \
    --hc-refresh-lock-file "$FIX/run/hc-refresh-v2.lock" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --test-harness --hc-binary "$FIX/hc-stub" \
    "${extra_flags[@]}" || return 1
  API_LOG="$log"
  DB_PATH="$root/.dev-server/api/settings.db"
  return 0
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

client_has_secret() { # checks current HTTP response body
  grep -qF "$MARK" "$HTTP_BODY" 2>/dev/null && return 0
  grep -qF "$TOKEN" "$HTTP_BODY" 2>/dev/null && return 0
  return 1
}

write_key_body() { # <file> <key>
  node -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: process.argv[2] }))' "$1" "$2"
}

MARK='fixturekey450'
log_has_secret() {
  grep -qF "$MARK" "$1" 2>/dev/null && return 0
  grep -qF "$TOKEN" "$1" 2>/dev/null && return 0
  return 1
}

db_revision() {
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const row = db.prepare("SELECT value FROM meta WHERE key = ?").get("revision");
    process.stdout.write(String(row ? row.value : ""));
    db.close();
  ' "$DB_PATH"
}

db_state_digest() { # revision + provider/key rows hash, never prints a key
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const crypto = require("node:crypto");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const rev = db.prepare("SELECT value FROM meta WHERE key = ?").get("revision").value;
    const rows = db.prepare("SELECT provider, key_value FROM provider_keys ORDER BY provider").all();
    const hash = crypto.createHash("sha256").update(JSON.stringify(rows)).digest("hex");
    process.stdout.write(rev + ":" + hash);
    db.close();
  ' "$DB_PATH"
}

db_key_equals() { # <provider> <expected> ; silent
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const row = db.prepare("SELECT key_value FROM provider_keys WHERE provider = ?").get(process.argv[2]);
    db.close();
    process.exit(row && row.key_value === process.argv[3] ? 0 : 1);
  ' "$DB_PATH" "$1" "$2"
}

db_provider_rows() { # prints provider ids only, no key values
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const rows = db.prepare("SELECT provider FROM provider_keys ORDER BY provider").all();
    process.stdout.write(rows.map((r) => r.provider).join(","));
    db.close();
  ' "$DB_PATH"
}

# SQLite may keep its rollback journal (settings.db-journal) for a moment
# after the response; it must be 0600 and vanish promptly. WAL and SHM must
# never exist, and wrong directory or database modes fail at once.
assert_key_storage_permissions() { # <api-dir> <db-path>
  local api_dir="$1" db_path="$2" journal="${2}-journal" attempt=0
  local dir_mode db_mode journal_mode

  dir_mode="$(stat -c '%a' "$api_dir" 2>/dev/null || echo '')"
  db_mode="$(stat -c '%a' "$db_path" 2>/dev/null || echo '')"
  if [ "$dir_mode" != 700 ] || [ "$db_mode" != 600 ]; then
    bad "key storage permissions wrong (dir=${dir_mode:-missing} db=${db_mode:-missing})"
    return 1
  fi

  while :; do
    if [ -e "${db_path}-wal" ] || [ -e "${db_path}-shm" ]; then
      bad "key storage has WAL side files (wal=$([ -e "${db_path}-wal" ] && echo yes || echo no) shm=$([ -e "${db_path}-shm" ] && echo yes || echo no))"
      return 1
    fi
    [ ! -e "$journal" ] && return 0
    journal_mode="$(stat -c '%a' "$journal" 2>/dev/null || echo '')"
    if [ -n "$journal_mode" ] && [ "$journal_mode" != 600 ]; then
      bad "key storage journal permissions wrong (journal=$journal_mode)"
      return 1
    fi
    if [ "$attempt" -ge 50 ]; then
      bad "key storage journal did not disappear within 1s"
      return 1
    fi
    sleep 0.02
    attempt=$((attempt + 1))
  done
}

file_digest() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---- 1. HTTP key lifecycle, storage, settings map, revision ------------------
echo "== HTTP keys lifecycle, write-only storage and revision =="
ROOT1="$FIX/vol1"
LOG1="$FIX/api1.log"
if start_api "$ROOT1" "$LOG1" "DEVSERVER_API_TOKEN=$TOKEN"; then
  STATUS1="$ROOT1/settings-api-status.json"

  # auth: missing/wrong token -> 401 empty, no state change
  db_before="$(db_state_digest)"
  for method in PUT DELETE; do
    do_request "$method" /v1/keys/openai -
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "missing token -> 401 empty body on $method /v1/keys/openai" \
      || bad "missing token on $method /v1/keys/openai: code=$HTTP_CODE size=$(body_size)"
    do_request "$method" /v1/keys/openai wrong-token-fixture
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "wrong token -> 401 empty body on $method /v1/keys/openai" \
      || bad "wrong token on $method /v1/keys/openai: code=$HTTP_CODE size=$(body_size)"
  done
  printf '{bad json' > "$FIX/malformed.json"
  do_request PUT /v1/keys/openai - "$FIX/malformed.json"
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "auth runs before body parsing on PUT key route" \
    || bad "unauthenticated malformed PUT: code=$HTTP_CODE size=$(body_size)"
  [ "$(db_state_digest)" = "$db_before" ] \
    && ok "unauthenticated key requests changed nothing" \
    || bad "unauthenticated key requests changed DB state"

  # fresh settings: all key booleans false
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/settings-initial.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 0 and (.keys | all(. == false)) and (.keys | keys | length == 7)' "$FIX/settings-initial.json" >/dev/null 2>&1 \
    && ok "fresh GET /v1/settings reports boolean key map with all false" \
    || bad "fresh settings key map: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

  # PUT saves key and returns new settings shape without the secret
  write_key_body "$FIX/key-a.json" "$KEY_A"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-a.json"
  cp "$HTTP_BODY" "$FIX/put-a.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 1 and .keys.openai == true and .keys.xai == false
              and (.keys | all(type == "boolean")) and (.warnings | type == "array")
              and (.stages | type == "object")' "$FIX/put-a.json" >/dev/null 2>&1 \
    && ok "PUT key returns 200 new settings shape with key boolean" \
    || bad "PUT key response: code=$HTTP_CODE body=$(redact "$(cat "$FIX/put-a.json" 2>/dev/null)")"
  ! client_has_secret \
    && ok "PUT key response carries no key or token" \
    || bad "PUT key response leaked a secret"
  db_key_equals openai "$KEY_A" \
    && ok "PUT key stored unencrypted in provider_keys row" \
    || bad "PUT key row missing or wrong"
  if assert_key_storage_permissions "$ROOT1/.dev-server/api" "$DB_PATH"; then
    ok "key storage API dir 0700, DB 0600, no side files"
  fi

  # GET /v1/settings only shows booleans, never the key
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/settings-after-put.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 1 and .keys.openai == true
              and (.keys | all(type == "boolean"))' "$FIX/settings-after-put.json" >/dev/null 2>&1 \
    && ok "GET /v1/settings shows openai true after PUT" \
    || bad "GET /v1/settings after PUT: code=$HTTP_CODE"
  ! client_has_secret \
    && ok "GET /v1/settings response carries no key or token" \
    || bad "GET /v1/settings leaked a secret"

  # same-value PUT is a no-op
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-a.json"
  cp "$HTTP_BODY" "$FIX/put-a-again.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1 and .keys.openai == true' "$FIX/put-a-again.json" >/dev/null 2>&1 \
    && ok "same-value PUT is 200 no-op keeping revision" \
    || bad "same-value PUT: code=$HTTP_CODE body=$(redact "$(cat "$FIX/put-a-again.json" 2>/dev/null)")"
  ! client_has_secret \
    && ok "same-value PUT response carries no key" \
    || bad "same-value PUT response leaked a secret"

  # replacing with a different key increments revision
  write_key_body "$FIX/key-b.json" "$KEY_B"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-b.json"
  cp "$HTTP_BODY" "$FIX/put-b.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2 and .keys.openai == true' "$FIX/put-b.json" >/dev/null 2>&1 \
    && db_key_equals openai "$KEY_B" \
    && ok "different-value PUT increments revision and replaces key" \
    || bad "replace PUT: code=$HTTP_CODE"
  ! client_has_secret \
    && ok "replace PUT response carries no key" \
    || bad "replace PUT response leaked a secret"

  # URL-encoded provider id resolves a known provider
  write_key_body "$FIX/key-og.json" "$KEY_OG"
  do_request PUT '/v1/keys/opencode%2Dgo' "$TOKEN" "$FIX/key-og.json"
  cp "$HTTP_BODY" "$FIX/put-og.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 3 and .keys["opencode-go"] == true and .keys.openai == true' "$FIX/put-og.json" >/dev/null 2>&1 \
    && db_key_equals opencode-go "$KEY_OG" \
    && ok "URL-encoded provider id saves the decoded provider key" \
    || bad "URL-encoded PUT: code=$HTTP_CODE"

  # DELETE removes the key and increments revision
  do_request DELETE /v1/keys/openai "$TOKEN"
  cp "$HTTP_BODY" "$FIX/delete-openai.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 4 and .keys.openai == false and .keys["opencode-go"] == true' "$FIX/delete-openai.json" >/dev/null 2>&1 \
    && [ "$(db_provider_rows)" = "opencode-go" ] \
    && ok "DELETE removes the key, returns settings and increments revision" \
    || bad "DELETE key: code=$HTTP_CODE rows=$(db_provider_rows)"
  ! client_has_secret \
    && ok "DELETE response carries no key or token" \
    || bad "DELETE response leaked a secret"

  # deleting an absent key is a no-op
  do_request DELETE /v1/keys/openai "$TOKEN"
  cp "$HTTP_BODY" "$FIX/delete-again.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 4 and .keys.openai == false' "$FIX/delete-again.json" >/dev/null 2>&1 \
    && ok "deleting an absent key is 200 no-op keeping revision" \
    || bad "no-op DELETE: code=$HTTP_CODE"
  ! client_has_secret \
    && ok "no-op DELETE response carries no key" \
    || bad "no-op DELETE response leaked a secret"

  # status endpoint and status file never contain the stored key or token
  do_request GET /v1/status "$TOKEN"
  cp "$HTTP_BODY" "$FIX/status.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.savedRevision == 4 and .ok == true' "$FIX/status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reports saved revision after key changes" \
    || bad "GET /v1/status: code=$HTTP_CODE"
  ! client_has_secret \
    && ok "GET /v1/status carries no key or token" \
    || bad "GET /v1/status leaked a secret"
  ! log_has_secret "$STATUS1" && ! grep -qF "$MARK" "$STATUS1" 2>/dev/null \
    && ok "status file carries no key or token" \
    || bad "status file leaked a secret"
  ! log_has_secret "$LOG1" \
    && ok "server log carries no key or token" \
    || bad "server log leaked a secret"

  # ---- 2. refused validation changes nothing --------------------------------
  echo "== validation refusals change nothing =="
  do_request GET /v1/settings "$TOKEN"
  before_rev="$(db_revision)"
  before_state="$(db_state_digest)"
  # Let the failing background hc stub settle so its status write is not part
  # of the refusal digest window.
  for _ in $(seq 1 100); do
    state="$(jq -r '.hcRefresh.state // empty' "$STATUS1" 2>/dev/null || true)"
    [ "$state" = problem ] && break
    sleep 0.05
  done
  before_status="$(file_digest "$STATUS1")"
  before_log="$(file_digest "$LOG1")"

  write_key_body "$FIX/key-refuse.json" "$REFUSE_KEY"
  write_key_body "$FIX/key-empty.json" ""
  write_key_body "$FIX/key-nl.json" "$BAD_NL"
  write_key_body "$FIX/key-cr.json" "$BAD_CR"
  write_key_body "$FIX/key-hash.json" "$BAD_HASH"
  write_key_body "$FIX/key-bslash.json" "$BAD_BSLASH"
  printf '{}' > "$FIX/key-missing.json"
  printf '{"key":123}' > "$FIX/key-number.json"
  printf '{"key":null}' > "$FIX/key-null.json"
  printf '[]' > "$FIX/key-array.json"
  node -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: "sk-fixturekey450-" + "x".repeat(9000) }))' "$FIX/key-overlong.json"
  node -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: "sk-fixturekey450-" + "y".repeat(70000) }))' "$FIX/key-too-big.json"
  [ "$(wc -c < "$FIX/key-too-big.json")" -gt 65536 ] || bad "fixture >64KB body is not over limit"

  # shellcheck disable=SC2016
  refuse_cases=(
    "PUT|/v1/keys/unknown-provider|$FIX/key-refuse.json|422|provider"
    "PUT|/v1/keys/nousresearch%2Fportal|$FIX/key-refuse.json|422|provider"
    "DELETE|/v1/keys/unknown-provider||422|provider"
    "DELETE|/v1/keys/nousresearch%2Fportal||422|provider"
    "PUT|/v1/keys/openai|$FIX/key-missing.json|422|key"
    "PUT|/v1/keys/openai||422|key"
    "PUT|/v1/keys/openai|$FIX/key-empty.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-number.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-null.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-array.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-nl.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-cr.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-hash.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-bslash.json|422|key"
    "PUT|/v1/keys/openai|$FIX/key-overlong.json|422|key"
    "PUT|/v1/keys/%E0%A4%A|$FIX/key-refuse.json|400|"
    "PUT|/v1/keys/openai/extra|$FIX/key-refuse.json|404|"
    "PUT|/v1/keys/openai/|$FIX/key-refuse.json|404|"
    "PUT|/v1/keys/|$FIX/key-refuse.json|404|"
    "DELETE|/v1/keys/openai/extra||404|"
    "PUT|/v1/keys/openai|$FIX/malformed.json|400|"
    "DELETE|/v1/keys/openai|$FIX/malformed.json|400|"
    "PUT|/v1/keys/openai|$FIX/key-too-big.json|413|"
  )
  for case_line in "${refuse_cases[@]}"; do
    IFS='|' read -r method path bodyfile want_code want_field <<<"$case_line"
    if [ -n "$bodyfile" ]; then
      do_request "$method" "$path" "$TOKEN" "$bodyfile"
    else
      do_request "$method" "$path" "$TOKEN"
    fi
    code_ok=1
    [ "$HTTP_CODE" = "$want_code" ] || code_ok=0
    field_ok=1
    if [ -n "$want_field" ]; then
      jq -e --arg f "$want_field" '.field == $f' "$HTTP_BODY" >/dev/null 2>&1 || field_ok=0
    fi
    secret_ok=1
    client_has_secret && secret_ok=0
    state_ok=1
    [ "$(db_state_digest)" = "$before_state" ] || state_ok=0
    [ "$code_ok$field_ok$secret_ok$state_ok" = "1111" ] \
      && ok "refused $method $path -> $want_code${want_field:+ field $want_field}, unchanged" \
      || bad "refused $method $path expected $want_code/$want_field got code=$HTTP_CODE field=$(jq -r '.field // ""' "$HTTP_BODY" 2>/dev/null) state_ok=$state_ok"
  done
  [ "$(db_revision)" = "$before_rev" ] \
    && ok "refused key requests kept revision $before_rev" \
    || bad "refused key requests changed revision"
  [ "$(file_digest "$STATUS1")" = "$before_status" ] \
    && ok "refused key requests did not rewrite status file" \
    || bad "refused key requests changed status file"
  [ "$(file_digest "$LOG1")" = "$before_log" ] \
    && ok "refused key requests added nothing to server log" \
    || bad "refused key requests changed server log"
  ! log_has_secret "$LOG1" && ! log_has_secret "$STATUS1" \
    && ok "refused requests and their status/log carry no key or token" \
    || bad "refused request leaked a secret"

  # non-PUT/DELETE methods on key route are 405 and change nothing
  for method in GET POST PATCH OPTIONS; do
    do_request "$method" /v1/keys/openai "$TOKEN" "$FIX/key-refuse.json"
    [ "$HTTP_CODE" = 405 ] && [ "$(db_state_digest)" = "$before_state" ] \
      && ok "$method /v1/keys/openai -> 405 unchanged" \
      || bad "$method /v1/keys/openai: code=$HTTP_CODE"
  done

  # doctor output never contains the stored key or token
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/doctor-harness.sh"
  doctor_harness_build "$FIX/doctor-session-env.sh" --section session-env \
    || bad "doctor harness build failed"
  mkdir -p "$FIX/doctor-home" "$FIX/doctor-run"
  printf 'GH_TOKEN=gh-fixture-450\n' > "$FIX/doctor-run/env"
  chmod 600 "$FIX/doctor-run/env"
  OUT_DOCTOR="$(env HOME_DIR="$FIX/doctor-home" \
    SESSION_ENV_FILE="$FIX/doctor-run/env" \
    SETTINGS_API_STATUS_FILE="$STATUS1" \
    DOCTOR_HC_STATUS_JSON='{}' DOCTOR_HC_CORE_PID= DOCTOR_KEPLER_PID= \
    SESSION_ENV_HC_PROC_ROOT="$FIX/doctor-run/proc" \
    HC_REFRESH_LOCK_FILE="$FIX/doctor-run/no-lock" \
    bash "$FIX/doctor-session-env.sh" 2>&1)"
  doctor_rc=$?
  printf '%s' "$OUT_DOCTOR" | grep -q 'OK    settings database healthy' \
    && ok "doctor reports settings database healthy with keys stored" \
    || bad "doctor healthy output (rc=$doctor_rc): $(redact "$OUT_DOCTOR")"
  printf '%s' "$OUT_DOCTOR" | grep -qF "$MARK" || printf '%s' "$OUT_DOCTOR" | grep -qF "$TOKEN" \
    && bad "doctor output leaked a key or token" \
    || ok "doctor output carries no key or token"

  # corrupt DB: key routes answer 503 with the problem and change nothing
  stop_api
fi

# ---- 3. corrupt DB -----------------------------------------------------------
echo "== corrupt database: key routes answer 503 =="
ROOT3="$FIX/vol3"
mkdir -p "$ROOT3/.dev-server/api"
CORRUPT_DB="$ROOT3/.dev-server/api/settings.db"
printf 'not a sqlite database fixture\n' > "$CORRUPT_DB"
chmod 600 "$CORRUPT_DB"
CORRUPT_HASH="$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)"
LOG3="$FIX/api3.log"
if start_api "$ROOT3" "$LOG3" "DEVSERVER_API_TOKEN=$TOKEN"; then
  write_key_body "$FIX/key-refuse.json" "$REFUSE_KEY"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-refuse.json"
  cp "$HTTP_BODY" "$FIX/corrupt-put.json"
  [ "$HTTP_CODE" = 503 ] \
    && jq -e --arg p "$CORRUPT_DB" '(.problem // .error // "") | contains($p)' "$FIX/corrupt-put.json" >/dev/null 2>&1 \
    && ok "corrupt DB PUT key answers 503 with the database problem" \
    || bad "corrupt DB PUT key: code=$HTTP_CODE body=$(redact "$(cat "$FIX/corrupt-put.json" 2>/dev/null)")"
  do_request DELETE /v1/keys/openai "$TOKEN"
  [ "$HTTP_CODE" = 503 ] \
    && ok "corrupt DB DELETE key answers 503" \
    || bad "corrupt DB DELETE key code=$HTTP_CODE"
  [ "$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)" = "$CORRUPT_HASH" ] \
    && ok "corrupt DB untouched by key routes" \
    || bad "corrupt DB modified by key routes"
  ! log_has_secret "$LOG3" \
    && ok "corrupt DB key log carries no key or token" \
    || bad "corrupt DB key log leaked a secret"
  stop_api
fi

# ---- 3b. lowered SESSION_ENV_MAX_LINE on key save and publish ---------------
echo "== lowered SESSION_ENV_MAX_LINE refuses over-long key and publishes accepted =="
ROOT4="$FIX/vol4"
LOG4="$FIX/api4.log"
ENV4="$FIX/run/env4"
if start_api "$ROOT4" "$LOG4" "DEVSERVER_API_TOKEN=$TOKEN" \
  "SESSION_ENV_MAX_LINE=64" "SESSION_ENV_FILE=$ENV4"; then
  node -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: "sk-fixturekey450-" + "x".repeat(120) }))' \
    "$FIX/key-maxline-over.json"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-maxline-over.json"
  cp "$HTTP_BODY" "$FIX/maxline-refuse.json"
  [ "$HTTP_CODE" = 422 ] && jq -e '.field == "key" and (.error | type == "string")' "$FIX/maxline-refuse.json" >/dev/null 2>&1 \
    && ok "PUT key over lowered SESSION_ENV_MAX_LINE -> 422 field key" \
    || bad "over-long key under lowered limit: code=$HTTP_CODE body=$(redact "$(cat "$FIX/maxline-refuse.json" 2>/dev/null)")"
  do_request GET /v1/settings "$TOKEN"
  cp "$HTTP_BODY" "$FIX/maxline-settings.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == false' "$FIX/maxline-settings.json" >/dev/null 2>&1 \
    && ok "refused over-long key is reported absent in settings" \
    || bad "settings after over-long key refusal: code=$HTTP_CODE"
  if [ ! -e "$ENV4" ] || ! grep -q '^OPENAI_API_KEY=' "$ENV4" 2>/dev/null; then
    ok "refused over-long key never reaches published session env"
  else
    bad "refused over-long key reached published session env"
  fi

  write_key_body "$FIX/key-maxline-ok.json" "$KEY_A"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key-maxline-ok.json"
  cp "$HTTP_BODY" "$FIX/maxline-accept.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == true' "$FIX/maxline-accept.json" >/dev/null 2>&1 \
    && grep -qxF -- "OPENAI_API_KEY=$KEY_A" "$ENV4" 2>/dev/null \
    && ok "PUT key within lowered SESSION_ENV_MAX_LINE publishes key to session env" \
    || bad "accepted key under lowered limit: code=$HTTP_CODE body=$(redact "$(cat "$FIX/maxline-accept.json" 2>/dev/null)")"
  ! client_has_secret && ! log_has_secret "$LOG4" \
    && ok "lowered max-line key save response and log carry no key or token" \
    || bad "lowered max-line key save leaked a secret"
  stop_api
fi

# ---- 4. module wiring --------------------------------------------------------
echo "== module wiring =="
[ -r "$DIR/docker/settings-api/keys.mjs" ] && node --check "$DIR/docker/settings-api/keys.mjs" \
  && ok "keys.mjs exists and parses" \
  || bad "keys.mjs missing or invalid"
for f in schema.mjs storage.mjs slot-store.mjs meta.mjs status-file.mjs api-token.mjs \
  version.mjs atomic-write.mjs sanitize.mjs validation.mjs settings.mjs \
  deploy-import.mjs published-env.mjs catalog.mjs catalog-parsers.mjs \
  catalog-agent-cli.mjs catalog-cache.mjs catalog-models-dev.mjs \
  catalog-normalize.mjs catalog-provider.mjs catalog-validation.mjs \
  catalog-lists.mjs catalog-options.mjs dev-env-state.mjs \
  keys.mjs publish-env.mjs refresh.mjs runtime.mjs server.mjs; do
  [ -r "$DIR/docker/settings-api/$f" ] && node --check "$DIR/docker/settings-api/$f" \
    && ok "module $f parses" \
    || bad "module $f missing or invalid"
done
external_imports="$(grep -hE "^import .* from ['\"]" "$DIR"/docker/settings-api/*.mjs 2>/dev/null \
  | grep -vE "from ['\"](node:|\./)" || true)"
[ -z "$external_imports" ] \
  && ok "settings API modules use only Node built-ins and relative imports" \
  || bad "settings API modules import non-built-in modules: $external_imports"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
