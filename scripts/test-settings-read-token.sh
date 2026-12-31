#!/usr/bin/env bash
# test-settings-read-token.sh - read token resolution, mirroring, two-level
# REST authorization and the operator/agent documentation.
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
FIX="$(mktemp -d /tmp/test-settings-read-token.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

NODE_BIN="$(command -v node)"
export HOME="$FIX/home"
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION \
  DEVSERVER_VERSION_FILE SETTINGS_API_HOST SETTINGS_API_PORT \
  GH_TOKEN GITHUB_TOKEN GEMINI_API_KEY CLAUDE_CODE_OAUTH_TOKEN \
  ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY OPENCODE_API_KEY \
  XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  COPILOT_PROVIDER_BASE_URL COPILOT_PROVIDER_TYPE COPILOT_PROVIDER_API_KEY \
  COPILOT_MODEL PI_MODEL PI_PROVIDER PI_REASONING_LEVEL \
  DEV_ENV_PROVIDER DEV_ENV_AGENT_GRILL DEV_ENV_MODEL_DEV_FLOW \
  DEV_ENV_MODEL_FALLBACK_1_GRILL 2>/dev/null || true

mkdir -p "$HOME" "$FIX/run" "$FIX/unit" "$FIX/cleanbin" "$FIX/proc"
for tool in opencode pi grok claude copilot hermes codex; do
  printf '#!/bin/sh\nexit 1\n' > "$FIX/cleanbin/$tool"
  chmod 755 "$FIX/cleanbin/$tool"
done
cat > "$FIX/hc-ok" <<'SH'
#!/bin/sh
case "${1:-}" in
  ls) printf '{"terminals":[]}\n'; exit 0 ;;
  *) exit 1 ;;
esac
SH
chmod 755 "$FIX/hc-ok"
printf '2.5.0\n' > "$FIX/version"

ADMIN_MARKER='admin-marker-fixture-95'
READ_MARKER='read-marker-fixture-95'
WRONG_MARKER='wrong-marker-fixture-95'
READ_DEPLOY_MARKER='read-deploy-marker-fixture-95'
EQUAL_MARKER='equal-token-marker-fixture-95'
LEGACY_ADMIN_MARKER='legacy-admin-marker-fixture-95'
KEY_MARKER='sk-fixture-95-key-do-not-leak'
GH_VALUE='gh-fixture-95'
SENSITIVE+=("$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
  "$READ_DEPLOY_MARKER" "$EQUAL_MARKER" "$LEGACY_ADMIN_MARKER" \
  "$KEY_MARKER" "$GH_VALUE")

# ---- 1. token resolution, precedence, legacy volume, mirror ---------------
echo "== token resolution, precedence, legacy volume, equal refusal and mirror =="
cat > "$FIX/unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
const apiToken = await import(
  pathToFileURL(path.join(dir, 'docker/settings-api/api-token.mjs')).href
);
const runtime = await import(
  pathToFileURL(path.join(dir, 'docker/settings-api/runtime.mjs')).href
);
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
const modeOf = (file) => fs.statSync(file).mode & 0o777;

await check('api-token owns read-token resolution and mirror helpers', () => {
  for (const symbol of ['readTokenFilePath', 'resolveReadToken', 'resolveApiTokens', 'mirrorReadToken']) {
    assert.equal(typeof apiToken[symbol], 'function', `missing ${symbol}`);
  }
  assert.equal(
    apiToken.readTokenFilePath('/vol'),
    '/vol/.dev-server/api/read-token'
  );
  assert.equal(runtime.DEFAULTS.readTokenMirrorFile, '/run/dev-server/api-read-token');
  assert.equal(
    runtime.parseRuntimeOptions(['--read-token-mirror-file', '/fixture/mirror']).readTokenMirrorFile,
    '/fixture/mirror'
  );
  assert.equal(
    runtime.resolveRuntimeOptions({}).readTokenMirrorFile,
    '/run/dev-server/api-read-token'
  );
  assert.equal(
    runtime.resolveRuntimeOptions({ READ_TOKEN_MIRROR_FILE: '/evil' }).readTokenMirrorFile,
    '/run/dev-server/api-read-token',
    'mirror path must not come from the deploy env'
  );
});

await check('fresh volume generates distinct admin and read tokens root-only', () => {
  const root = path.join(fix, 'unit-fresh');
  const first = apiToken.resolveApiTokens({ volumeRoot: root, env: {} });
  assert.match(first.admin, /^[0-9a-f]{64}$/);
  assert.match(first.read, /^[0-9a-f]{64}$/);
  assert.notEqual(first.admin, first.read);
  const apiDir = path.join(root, '.dev-server/api');
  const tokenFile = path.join(apiDir, 'token');
  const readFile = path.join(apiDir, 'read-token');
  assert.equal(fs.readFileSync(tokenFile, 'utf8'), first.admin);
  assert.equal(fs.readFileSync(readFile, 'utf8'), first.read);
  assert.equal(modeOf(apiDir), 0o700);
  assert.equal(modeOf(tokenFile), 0o600);
  assert.equal(modeOf(readFile), 0o600);
  const second = apiToken.resolveApiTokens({ volumeRoot: root, env: {} });
  assert.deepEqual(second, first, 'stored tokens must be stable across starts');
});

await check('deploy env read token wins and leaves the stored read token unchanged', () => {
  const root = path.join(fix, 'unit-env');
  const generated = apiToken.resolveApiTokens({ volumeRoot: root, env: {} });
  const readFile = path.join(root, '.dev-server/api/read-token');
  const tokenFile = path.join(root, '.dev-server/api/token');
  const readBefore = fs.readFileSync(readFile, 'utf8');
  const tokenBefore = fs.readFileSync(tokenFile, 'utf8');
  const readOverride = apiToken.resolveApiTokens({
    volumeRoot: root,
    env: { DEVSERVER_API_READ_TOKEN: 'read-env-marker' },
  });
  assert.equal(readOverride.admin, generated.admin);
  assert.equal(readOverride.read, 'read-env-marker');
  assert.equal(fs.readFileSync(readFile, 'utf8'), readBefore);
  assert.equal(fs.readFileSync(tokenFile, 'utf8'), tokenBefore);
  const adminOverride = apiToken.resolveApiTokens({
    volumeRoot: root,
    env: { DEVSERVER_API_TOKEN: 'admin-env-marker' },
  });
  assert.equal(adminOverride.admin, 'admin-env-marker');
  assert.equal(adminOverride.read, readBefore);
  assert.equal(fs.readFileSync(readFile, 'utf8'), readBefore);
  assert.equal(fs.readFileSync(tokenFile, 'utf8'), tokenBefore);
});

await check('deploy env tokens on a fresh volume generate no token files', () => {
  const root = path.join(fix, 'unit-env-fresh');
  const resolved = apiToken.resolveApiTokens({
    volumeRoot: root,
    env: {
      DEVSERVER_API_TOKEN: 'admin-env-marker',
      DEVSERVER_API_READ_TOKEN: 'read-env-marker',
    },
  });
  assert.deepEqual(resolved, { admin: 'admin-env-marker', read: 'read-env-marker' });
  assert.equal(fs.existsSync(path.join(root, '.dev-server/api/token')), false);
  assert.equal(fs.existsSync(path.join(root, '.dev-server/api/read-token')), false);
});

await check('equal resolved read and admin tokens are refused without the value', () => {
  const root = path.join(fix, 'unit-equal');
  assert.throws(
    () =>
      apiToken.resolveApiTokens({
        volumeRoot: root,
        env: {
          DEVSERVER_API_TOKEN: 'same-secret-marker',
          DEVSERVER_API_READ_TOKEN: 'same-secret-marker',
        },
      }),
    (err) => {
      assert.match(err.message, /read token/i);
      assert.match(err.message, /admin token/i);
      assert.equal(err.message.includes('same-secret-marker'), false);
      return true;
    }
  );
  const storedRoot = path.join(fix, 'unit-stored-equal');
  const apiDir = path.join(storedRoot, '.dev-server/api');
  fs.mkdirSync(apiDir, { recursive: true });
  fs.writeFileSync(path.join(apiDir, 'read-token'), 'stored-read-equal-marker');
  assert.throws(
    () =>
      apiToken.resolveApiTokens({
        volumeRoot: storedRoot,
        env: { DEVSERVER_API_TOKEN: 'stored-read-equal-marker' },
      }),
    /read token/i
  );
  assert.equal(
    fs.readFileSync(path.join(apiDir, 'read-token'), 'utf8'),
    'stored-read-equal-marker'
  );
});

await check('an older volume keeps its admin token and gains a generated read token', () => {
  const root = path.join(fix, 'unit-legacy');
  const apiDir = path.join(root, '.dev-server/api');
  fs.mkdirSync(apiDir, { recursive: true, mode: 0o700 });
  const tokenFile = path.join(apiDir, 'token');
  fs.writeFileSync(tokenFile, 'legacy-admin-token-marker', { mode: 0o600 });
  const resolved = apiToken.resolveApiTokens({ volumeRoot: root, env: {} });
  assert.equal(resolved.admin, 'legacy-admin-token-marker');
  assert.match(resolved.read, /^[0-9a-f]{64}$/);
  assert.notEqual(resolved.read, resolved.admin);
  assert.equal(fs.readFileSync(tokenFile, 'utf8'), 'legacy-admin-token-marker');
  assert.equal(modeOf(tokenFile), 0o600);
  assert.equal(
    fs.readFileSync(path.join(apiDir, 'read-token'), 'utf8'),
    resolved.read
  );
  assert.equal(modeOf(path.join(apiDir, 'read-token')), 0o600);
});

await check('mirror writes the active read token dev-readable in a traversable run dir', () => {
  const mirror = path.join(fix, 'unit-run/api-read-token');
  apiToken.mirrorReadToken('mirror-read-marker', { file: mirror });
  assert.equal(fs.readFileSync(mirror, 'utf8'), 'mirror-read-marker');
  assert.equal(modeOf(mirror), 0o644);
  assert.equal(modeOf(path.dirname(mirror)), 0o711);
});

console.log(`UNIT_PASS=${pass} UNIT_FAIL=${fail}`);
process.exit(fail === 0 ? 0 : 1);
NODE
UNIT_LOG="$FIX/unit.log"
"$NODE_BIN" "$FIX/unit.mjs" "$DIR" "$FIX" > "$UNIT_LOG" 2>&1
unit_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    UNIT_PASS=*|UNIT_FAIL=*) ;;
    *) redact "$line"; echo ;;
  esac
done < "$UNIT_LOG"
if [ "$unit_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT_LOG"; then
  bad "unit test program exited $unit_rc"
fi

# ---- 2. HTTP helpers --------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_server() { # <root> <log> <mirror-file> [env assignment...]
  local root="$1" log="$2" mirror="$3"
  shift 3
  # The refresh lock chmods its parent to 0700; keep it out of the 0711 run dir.
  settings_api_start_fixture ACTIVE_PID PORT "$log" "$NODE_BIN" \
    "$root" "$FIX/run" "$FIX/version" "$DIR/entrypoint.sh" \
    "$FIX/run/env" "$mirror" "$FIX/hc-ok" \
    HOME="$FIX/home" \
    PATH="$FIX/cleanbin:/usr/bin:/bin" \
    "$@" \
    -- \
    --models-dev-url "http://127.0.0.1:9/api.json" \
    --cli-timeout-ms 200 \
    --models-dev-timeout-ms 200 \
    --chains-proc-root "$FIX/proc" \
    --chains-hc-timeout-ms 300 \
    --cache-ttl-ms 60000 \
    --hc-refresh-lock-file "$FIX/run/lock/hc-refresh-v2.lock"
}

HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
do_request() { # <method> <path> <auth-or-dash> [body-file-or-literal]
  local method="$1" path="$2" auth="$3" body="${4:-}"
  settings_api_http_request "$HTTP_BODY" - "$method" "$path" "$auth" "$body"
}
body_size() { settings_api_body_size "$HTTP_BODY"; }

# ---- 3. deploy env tokens, two-level REST authorization --------------------
echo "== deploy env tokens and two-level REST authorization =="
ROOT_ENV="$FIX/vol-env"
MIRROR_ENV="$FIX/run/api-read-token-env"
LOG_ENV="$FIX/api-env.log"
if start_server "$ROOT_ENV" "$LOG_ENV" "$MIRROR_ENV" \
  DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
  DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then
  [ "$(cat "$MIRROR_ENV" 2>/dev/null)" = "$READ_MARKER" ] \
    && ok "active read token is mirrored to the fixed run path" \
    || bad "mirror contents wrong: $(cat "$MIRROR_ENV" 2>/dev/null)"
  [ "$(stat -c '%a' "$MIRROR_ENV" 2>/dev/null)" = 644 ] \
    && ok "mirror file is readable (0644)" \
    || bad "mirror mode is $(stat -c '%a' "$MIRROR_ENV" 2>/dev/null)"
  [ "$(stat -c '%a' "$(dirname "$MIRROR_ENV")" 2>/dev/null)" = 711 ] \
    && ok "run directory is traversable (0711) so the dev user reaches the fixed path" \
    || bad "run dir mode is $(stat -c '%a' "$(dirname "$MIRROR_ENV")" 2>/dev/null)"
  ! grep -qF -- "$ADMIN_MARKER" "$MIRROR_ENV" \
    && ok "mirror carries the read token only" || bad "mirror leaked the admin token"
  [ ! -e "$ROOT_ENV/.dev-server/api/token" ] \
    && [ ! -e "$ROOT_ENV/.dev-server/api/read-token" ] \
    && ok "deploy env tokens generate no token files in a fresh volume" \
    || bad "deploy env override wrote a token file"

  for spec in "GET /v1/status" "GET /v1/settings" "GET /v1/options" \
    "GET /v1/chains" "PATCH /v1/settings" "PUT /v1/keys/openai" \
    "DELETE /v1/keys/openai"; do
    method="${spec%% *}"; path="${spec#* }"
    do_request "$method" "$path" -
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "$method $path without token -> 401 empty" \
      || bad "$method $path without token: code=$HTTP_CODE size=$(body_size)"
    do_request "$method" "$path" "$WRONG_MARKER"
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "$method $path wrong token -> 401 empty" \
      || bad "$method $path wrong token: code=$HTTP_CODE size=$(body_size)"
  done

  for spec in "GET /v1/status" "GET /v1/settings" "GET /v1/options" "GET /v1/chains"; do
    path="${spec#* }"
    do_request GET "$path" "$READ_MARKER"
    [ "$HTTP_CODE" = 200 ] && jq -e 'type == "object"' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "read token succeeds on $spec" \
      || bad "read token on $spec: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
    do_request GET "$path" "$ADMIN_MARKER"
    [ "$HTTP_CODE" = 200 ] && jq -e 'type == "object"' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "admin token succeeds on $spec" \
      || bad "admin token on $spec: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  done

  do_request PATCH /v1/settings "$ADMIN_MARKER" '{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}'
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1 and .stages.GRILL.primary.agent == "opencode"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token keeps full access (PATCH)" \
    || bad "admin PATCH: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  do_request PUT /v1/keys/openai "$ADMIN_MARKER" "{\"key\":\"$KEY_MARKER\"}"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == true' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token keeps full access (PUT key)" \
    || bad "admin PUT key: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"

  state_before="$(state_digest "$ROOT_ENV/.dev-server/api/settings.db")"
  env_digest_before="$(file_digest "$FIX/run/env")"
  printf '{bad json' > "$FIX/malformed.json"
  do_request PATCH /v1/settings "$READ_MARKER" '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}'
  [ "$HTTP_CODE" = 403 ] && ok "read token PATCH /v1/settings -> 403" \
    || bad "read token PATCH: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  do_request PUT /v1/keys/openai "$READ_MARKER" '{"key":"sk-fixture-95-other"}'
  [ "$HTTP_CODE" = 403 ] && ok "read token PUT /v1/keys/openai -> 403" \
    || bad "read token PUT key: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  do_request DELETE /v1/keys/openai "$READ_MARKER"
  [ "$HTTP_CODE" = 403 ] && ok "read token DELETE /v1/keys/openai -> 403" \
    || bad "read token DELETE key: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  do_request PATCH /v1/settings "$READ_MARKER" "$FIX/malformed.json"
  [ "$HTTP_CODE" = 403 ] \
    && ok "read token forbidden PATCH is refused before body parsing" \
    || bad "read token malformed PATCH: code=$HTTP_CODE"
  [ "$(state_digest "$ROOT_ENV/.dev-server/api/settings.db")" = "$state_before" ] \
    && ok "read token refused changes left the database untouched" \
    || bad "read token changed database state"
  [ "$(file_digest "$FIX/run/env")" = "$env_digest_before" ] \
    && ok "read token refused changes left the session env untouched" \
    || bad "read token changed the session env"
  do_request GET /v1/settings "$READ_MARKER"
  jq -e '.revision == 2 and .stages.GRILL.primary.agent == "opencode" and .keys.openai == true' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "read token refused changes left settings unchanged" \
    || bad "settings changed after refused read-token requests: $(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"

  do_request PATCH /v1/settings "$ADMIN_MARKER" '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}'
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 3 and .stages.GRILL.primary.agent == "pi"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token still changes settings after read-token refusals" \
    || bad "admin PATCH after refusal: code=$HTTP_CODE"
  do_request DELETE /v1/keys/openai "$ADMIN_MARKER"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == false' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token still deletes keys" \
    || bad "admin DELETE key: code=$HTTP_CODE"

  no_secret_in "API log carries neither token nor key" "$LOG_ENV" \
    "$ADMIN_MARKER" "$READ_MARKER" "$KEY_MARKER"
  no_secret_in "status file carries neither token nor key" \
    "$FIX/run/settings-api-status.json" "$ADMIN_MARKER" "$READ_MARKER" "$KEY_MARKER"
  no_secret_in "session env carries neither token nor key" "$FIX/run/env" \
    "$ADMIN_MARKER" "$READ_MARKER" "$KEY_MARKER"
  ! grep -q '^DEVSERVER_' "$FIX/run/env" \
    && ok "session env carries no DEVSERVER_* names" \
    || bad "DEVSERVER_* name reached the session env"
  stop_api
fi

# ---- 4. generated read token, env override, legacy volume ------------------
echo "== generated read token, deploy override and older volume =="
ROOT_GEN="$FIX/vol-generated"
MIRROR_GEN="$FIX/run/api-read-token-generated"
LOG_GEN="$FIX/api-generated.log"
if start_server "$ROOT_GEN" "$LOG_GEN" "$MIRROR_GEN"; then
  GEN_ADMIN="$(cat "$ROOT_GEN/.dev-server/api/token" 2>/dev/null || true)"
  GEN_READ="$(cat "$ROOT_GEN/.dev-server/api/read-token" 2>/dev/null || true)"
  [ -n "$GEN_ADMIN" ] && [ -n "$GEN_READ" ] \
    && SENSITIVE+=("$GEN_ADMIN" "$GEN_READ")
  [ "${#GEN_READ}" -eq 64 ] && printf '%s' "$GEN_READ" | grep -qE '^[0-9a-f]{64}$' \
    && ok "fresh boot generated a 32-byte hex read token" \
    || bad "generated read token shape is not 64 hex characters"
  [ "$GEN_READ" != "$GEN_ADMIN" ] \
    && ok "generated read token differs from the admin token" \
    || bad "generated read and admin tokens are equal"
  [ "$(stat -c '%a' "$ROOT_GEN/.dev-server/api" 2>/dev/null)" = 700 ] \
    && [ "$(stat -c '%a' "$ROOT_GEN/.dev-server/api/read-token" 2>/dev/null)" = 600 ] \
    && ok "generated read token lives root-only (dir 0700, file 0600)" \
    || bad "generated read token permissions wrong (dir=$(stat -c '%a' "$ROOT_GEN/.dev-server/api" 2>/dev/null) file=$(stat -c '%a' "$ROOT_GEN/.dev-server/api/read-token" 2>/dev/null))"
  [ "$(cat "$MIRROR_GEN" 2>/dev/null)" = "$GEN_READ" ] \
    && ok "generated read token is mirrored to the run path" \
    || bad "generated read token mirror mismatch"
  do_request GET /v1/status "$GEN_READ"
  [ "$HTTP_CODE" = 200 ] && ok "generated read token authenticates GET" \
    || bad "generated read token rejected: code=$HTTP_CODE"
  do_request GET /v1/status "$GEN_ADMIN"
  [ "$HTTP_CODE" = 200 ] && ok "generated admin token still authenticates" \
    || bad "generated admin token rejected: code=$HTTP_CODE"
  no_secret_in "generated boot log carries neither token" "$LOG_GEN" "$GEN_ADMIN" "$GEN_READ"
  no_secret_in "generated boot status file carries neither token" \
    "$FIX/run/settings-api-status.json" "$GEN_ADMIN" "$GEN_READ"
  no_secret_in "generated boot session env carries neither token" \
    "$FIX/run/env" "$GEN_ADMIN" "$GEN_READ"
  stop_api

  STORED_READ_BEFORE="$(cat "$ROOT_GEN/.dev-server/api/read-token")"
  STORED_ADMIN_BEFORE="$(cat "$ROOT_GEN/.dev-server/api/token")"
  LOG_OVERRIDE="$FIX/api-override.log"
  if start_server "$ROOT_GEN" "$LOG_OVERRIDE" "$MIRROR_GEN" \
    DEVSERVER_API_READ_TOKEN="$READ_DEPLOY_MARKER"; then
    [ "$(cat "$ROOT_GEN/.dev-server/api/read-token" 2>/dev/null)" = "$STORED_READ_BEFORE" ] \
      && ok "deploy read token leaves the generated read-token file unchanged" \
      || bad "deploy read token rewrote the stored read-token file"
    [ "$(cat "$ROOT_GEN/.dev-server/api/token" 2>/dev/null)" = "$STORED_ADMIN_BEFORE" ] \
      && ok "deploy read token leaves the admin token file unchanged" \
      || bad "deploy read token rewrote the admin token file"
    [ "$(cat "$MIRROR_GEN" 2>/dev/null)" = "$READ_DEPLOY_MARKER" ] \
      && ok "deploy read token is the active mirrored read token" \
      || bad "mirror did not follow the deploy read token"
    do_request GET /v1/status "$STORED_READ_BEFORE"
    [ "$HTTP_CODE" = 401 ] && ok "stored read token is rejected when the deploy read token wins" \
      || bad "stored read token still accepted: code=$HTTP_CODE"
    do_request GET /v1/status "$READ_DEPLOY_MARKER"
    [ "$HTTP_CODE" = 200 ] && ok "deploy read token authenticates GET" \
      || bad "deploy read token rejected: code=$HTTP_CODE"
    do_request GET /v1/status "$STORED_ADMIN_BEFORE"
    [ "$HTTP_CODE" = 200 ] && ok "stored admin token still authenticates beside deploy read token" \
      || bad "stored admin token rejected: code=$HTTP_CODE"
    no_secret_in "override log carries no token" "$LOG_OVERRIDE" \
      "$READ_DEPLOY_MARKER" "$STORED_ADMIN_BEFORE" "$STORED_READ_BEFORE"
    stop_api
  fi
fi

ROOT_LEGACY="$FIX/vol-legacy"
mkdir -p "$ROOT_LEGACY/.dev-server/api"
chmod 700 "$ROOT_LEGACY/.dev-server/api"
printf '%s' "$LEGACY_ADMIN_MARKER" > "$ROOT_LEGACY/.dev-server/api/token"
chmod 600 "$ROOT_LEGACY/.dev-server/api/token"
MIRROR_LEGACY="$FIX/run/api-read-token-legacy"
LOG_LEGACY="$FIX/api-legacy.log"
if start_server "$ROOT_LEGACY" "$LOG_LEGACY" "$MIRROR_LEGACY"; then
  LEGACY_GENERATED_READ="$(cat "$ROOT_LEGACY/.dev-server/api/read-token" 2>/dev/null || true)"
  if [ -n "$LEGACY_GENERATED_READ" ]; then SENSITIVE+=("$LEGACY_GENERATED_READ"); fi
  [ "$(cat "$ROOT_LEGACY/.dev-server/api/token" 2>/dev/null)" = "$LEGACY_ADMIN_MARKER" ] \
    && ok "older volume keeps its admin token value at next start" \
    || bad "older volume admin token changed"
  [ "${#LEGACY_GENERATED_READ}" -eq 64 ] \
    && [ "$LEGACY_GENERATED_READ" != "$LEGACY_ADMIN_MARKER" ] \
    && ok "older volume receives a generated read token at next start" \
    || bad "older volume read token missing or wrong shape"
  [ "$(cat "$MIRROR_LEGACY" 2>/dev/null)" = "$LEGACY_GENERATED_READ" ] \
    && ok "older volume mirrors the generated read token" \
    || bad "older volume mirror mismatch"
  do_request GET /v1/settings "$LEGACY_ADMIN_MARKER"
  [ "$HTTP_CODE" = 200 ] && ok "older volume admin token still authenticates" \
    || bad "older volume admin token rejected: code=$HTTP_CODE"
  do_request GET /v1/settings "$LEGACY_GENERATED_READ"
  [ "$HTTP_CODE" = 200 ] && ok "older volume generated read token authenticates GET" \
    || bad "older volume read token rejected: code=$HTTP_CODE"
  no_secret_in "legacy boot log carries neither token" "$LOG_LEGACY" \
    "$LEGACY_ADMIN_MARKER" "$LEGACY_GENERATED_READ"
  stop_api
fi

# ---- 5. equal tokens: API refuses, boot writer still publishes env ---------
echo "== equal tokens refuse the API and still let the boot writer publish =="
mkdir -p "$FIX/run"
EQUAL_API_LOG="$FIX/equal-api.log"
EQUAL_MIRROR="$FIX/run/equal-api-read-token"
env DEVSERVER_API_TOKEN="$EQUAL_MARKER" \
  DEVSERVER_API_READ_TOKEN="$EQUAL_MARKER" \
  "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
  --host 127.0.0.1 --port 0 \
  --volume-root "$FIX/vol-equal-api" \
  --version-file "$FIX/version" \
  --entrypoint "$DIR/entrypoint.sh" \
  --status-file "$FIX/run/equal-api-status.json" \
  --session-env-file "$FIX/run/equal-api-env" \
  --session-env-state "$FIX/run/equal-api-state.json" \
  --hc-refresh-lock-file "$FIX/run/equal-api-lock" \
  --read-token-mirror-file "$EQUAL_MIRROR" \
  --test-harness --hc-binary "$FIX/hc-ok" \
  >"$EQUAL_API_LOG" 2>&1
equal_api_rc=$?
[ "$equal_api_rc" -ne 0 ] \
  && ok "API exits non-zero when resolved read and admin tokens are equal" \
  || bad "API started with equal tokens (rc=$equal_api_rc)"
grep -qiE 'read token' "$EQUAL_API_LOG" \
  && grep -qiE 'admin token' "$EQUAL_API_LOG" \
  && ok "equal-token refusal message names both tokens clearly" \
  || bad "equal-token message unclear: $(redact "$(head -c 300 "$EQUAL_API_LOG" 2>/dev/null)")"
! grep -q 'listening on' "$EQUAL_API_LOG" \
  && ok "API with equal tokens never starts listening" \
  || bad "API listened despite equal tokens"
no_secret_in "equal-token API log carries no token value" "$EQUAL_API_LOG" "$EQUAL_MARKER"
[ ! -e "$EQUAL_MIRROR" ] \
  && ok "equal-token refusal writes no read-token mirror" \
  || bad "equal-token refusal wrote the read-token mirror"

EQUAL_ENV="$FIX/run/equal-boot-env"
EQUAL_STATUS="$FIX/run/equal-boot-status.json"
EQUAL_BOOT_LOG="$FIX/equal-boot.log"
env DEVSERVER_API_TOKEN="$EQUAL_MARKER" \
  DEVSERVER_API_READ_TOKEN="$EQUAL_MARKER" \
  GH_TOKEN="$GH_VALUE" \
  "$NODE_BIN" "$DIR/docker/settings-api/publish-env.mjs" \
  --entrypoint "$DIR/entrypoint.sh" \
  --volume-root "$FIX/vol-equal-boot" \
  --version-file "$FIX/version" \
  --session-env-file "$EQUAL_ENV" \
  --status-file "$EQUAL_STATUS" \
  --read-token-mirror-file "$FIX/run/equal-boot-mirror" \
  >"$EQUAL_BOOT_LOG" 2>&1
equal_boot_rc=$?
[ "$equal_boot_rc" -eq 0 ] \
  && ok "boot writer still exits 0 with equal tokens" \
  || { bad "boot writer exit $equal_boot_rc with equal tokens"; show_file_redacted "$EQUAL_BOOT_LOG"; }
grep -qxF "GH_TOKEN=$GH_VALUE" "$EQUAL_ENV" 2>/dev/null \
  && ! grep -q '^DEVSERVER_' "$EQUAL_ENV" 2>/dev/null \
  && ok "boot writer still writes the session env with unmanaged deploy values" \
  || bad "boot writer session env wrong with equal tokens"
grep -qiE 'read token' "$EQUAL_BOOT_LOG" \
  && grep -qiE 'admin token' "$EQUAL_BOOT_LOG" \
  && ok "boot writer logs the equal-token refusal reason" \
  || bad "boot writer log missing equal-token reason: $(redact "$(head -c 300 "$EQUAL_BOOT_LOG" 2>/dev/null)")"
no_secret_in "boot writer equal-token log carries no token value" "$EQUAL_BOOT_LOG" "$EQUAL_MARKER"
no_secret_in "boot writer session env carries no token value" "$EQUAL_ENV" "$EQUAL_MARKER"
[ ! -e "$FIX/run/equal-boot-mirror" ] \
  && ok "boot writer equal-token refusal writes no read-token mirror" \
  || bad "boot writer equal-token refusal wrote the read-token mirror"

# ---- 6. operator docs and agent-facing environment skill -------------------
echo "== read token documentation =="
check_doc() { # <label> <file> <literal...>
  local label="$1" file="$2" missing=""
  shift 2
  for needle in "$@"; do
    grep -qF -- "$needle" "$file" 2>/dev/null || missing="$missing [$needle]"
  done
  [ -z "$missing" ] && ok "$label" || bad "$label missing:$missing"
}
check_doc ".env.example documents the read token, path, MCP reads and sudo limit" \
  "$DIR/.env.example" "DEVSERVER_API_READ_TOKEN=" \
  "/config/.dev-server/api/read-token" "/run/dev-server/api-read-token" "sudo" \
  "read-only MCP tools"
grep -qE '^[[:space:]]+DEVSERVER_API_READ_TOKEN:[[:space:]]*\$\{DEVSERVER_API_READ_TOKEN:-\}[[:space:]]*$' \
  "$DIR/docker-compose.yml" \
  && ok "docker-compose passes DEVSERVER_API_READ_TOKEN through" \
  || bad "docker-compose missing DEVSERVER_API_READ_TOKEN pass-through"
grep -qF -- '/run/dev-server/api-read-token' "$DIR/docker-compose.yml" \
  && grep -qi 'not a security boundary' "$DIR/docker-compose.yml" \
  && grep -qF -- 'sudo' "$DIR/docker-compose.yml" \
  && ok "docker-compose pass-through comment names the read token path and sudo limit" \
  || bad "docker-compose pass-through comment lacks the read token path, sudo limit or security boundary note"
check_doc "environment skill documents the read token, path and sudo limit" \
  "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" \
  "DEVSERVER_API_READ_TOKEN" "/run/dev-server/api-read-token" "403" "sudo"
grep -qi 'accidents' "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" \
  && ok "environment skill says the read token prevents accidents only" \
  || bad "environment skill does not say the read token prevents accidents only"
grep -qi 'not a security boundary' "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" \
  && ok "environment skill says the read token is not a security boundary" \
  || bad "environment skill does not call the read token not a security boundary"
if tr '\n' ' ' < "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" | tr -s ' ' \
   | grep -qF 'The read token may live in the client config created by the registration commands in the `dev-server-api` skill; the admin token and provider keys are never printed or copied into home files.'; then
  ok "environment skill allows the read token in client config and keeps the admin token and provider keys out of home files"
else
  bad "environment skill does not align read-token storage with client registration"
fi
if tr '\n' ' ' < "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" | grep -qiF 'copy keys or either API token into files in the home'; then
  bad "environment skill still has a blanket home-file ban that contradicts client registration"
else
  ok "environment skill has no blanket home-file ban that contradicts client registration"
fi
check_doc "docs/PITFALLS.md documents the read token, path, 403, MCP reads and sudo limit" \
  "$DIR/docs/PITFALLS.md" "DEVSERVER_API_READ_TOKEN" \
  "/run/dev-server/api-read-token" "403" "sudo" "read-only MCP tools"
grep -qi 'accidents' "$DIR/docs/PITFALLS.md" \
  && ok "PITFALLS says the read token prevents accidents only" \
  || bad "PITFALLS does not say the read token prevents accidents only"
grep -qi 'not a security boundary' "$DIR/docs/PITFALLS.md" \
  && ok "PITFALLS says the read token is not a security boundary" \
  || bad "PITFALLS does not call the read token not a security boundary"
flat_env_skill="$(tr '\n' ' ' < "$DIR/docker/skill-packs/dev-server-environment/SKILL.md" | tr -s ' ')"
if printf '%s' "$flat_env_skill" | grep -qF 'REST routes and `POST /mcp` need `Authorization: Bearer <token>`; `GET /mcp` and `DELETE /mcp` answer `405` before authentication and before the `Origin` check.'; then
  ok "environment skill scopes the token rule to REST and POST /mcp, with GET/DELETE /mcp 405 before authentication"
else
  bad "environment skill does not state the 405-before-authentication rule for GET/DELETE /mcp"
fi
if printf '%s' "$flat_env_skill" | grep -qF 'Every request needs `Authorization: Bearer <token>`'; then
  bad "environment skill still claims every request needs the token"
else
  ok "environment skill no longer claims every request needs the token"
fi
flat_pitfalls="$(tr '\n' ' ' < "$DIR/docs/PITFALLS.md" | tr -s ' ')"
if printf '%s' "$flat_pitfalls" | grep -qF 'REST routes and `POST /mcp` need `Authorization: Bearer <token>`; `GET /mcp` and `DELETE /mcp` answer `405` before authentication and before the `Origin` check.'; then
  ok "PITFALLS scopes the token rule to REST and POST /mcp, with GET/DELETE /mcp 405 before authentication"
else
  bad "PITFALLS does not state the 405-before-authentication rule for GET/DELETE /mcp"
fi
if printf '%s' "$flat_pitfalls" | grep -qF 'Every request needs `Authorization: Bearer <token>`'; then
  bad "PITFALLS still claims every request needs the token"
else
  ok "PITFALLS no longer claims every request needs the token"
fi
check_doc "GLOSSARY defines the admin token and read token" \
  "$DIR/GLOSSARY.md" '**Admin token**:' '**Read token**:' \
  'DEVSERVER_API_TOKEN' '/config/.dev-server/api/token' \
  'DEVSERVER_API_READ_TOKEN' '/run/dev-server/api-read-token' \
  'not a security boundary'

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
