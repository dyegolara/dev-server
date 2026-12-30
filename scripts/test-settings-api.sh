#!/usr/bin/env bash
# test-settings-api.sh - settings DB, API process, token, read endpoints and
# the boot session-env writer.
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
FIX="$(mktemp -d /tmp/test-settings-api.XXXXXX)"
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
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT \
  GH_TOKEN GITHUB_TOKEN GEMINI_API_KEY CLAUDE_CODE_OAUTH_TOKEN \
  ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY OPENCODE_API_KEY \
  XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  COPILOT_PROVIDER_BASE_URL COPILOT_PROVIDER_TYPE COPILOT_PROVIDER_API_KEY \
  COPILOT_MODEL PI_MODEL PI_PROVIDER PI_REASONING_LEVEL \
  DEV_ENV_PROVIDER DEV_ENV_AGENT_GRILL DEV_ENV_MODEL_DEV_FLOW \
  DEV_ENV_MODEL_FALLBACK_1_GRILL 2>/dev/null || true

mkdir -p "$DEVSERVER_HOME" "$HOME" "$FIX/run"
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"
printf '2.0.0\n' > "$FIX/version"
export DEVSERVER_VERSION_FILE="$FIX/version"

# Fake fixture values. None is a real credential.
DEPLOY_TOKEN='deploy-token-fixture-447'
KEY_VALUE='sk-fixture-447-do-not-leak'
SENSITIVE+=("$DEPLOY_TOKEN" "$KEY_VALUE")
GH_VALUE='gh-fixture-447'
GITHUB_VALUE='github-fixture-447'
GEMINI_VALUE='gemini-fixture-447'
CLAUDE_OAUTH_VALUE='claude-oauth-fixture-447'
COPILOT_BASE_VALUE='http://127.0.0.1:9/copilot-fixture-447'
COPILOT_TYPE_VALUE='copilot-type-fixture-447'
COPILOT_KEY_VALUE='copilot-key-fixture-447'
COPILOT_MODEL_VALUE='copilot-model-fixture-447'
PI_MODEL_VALUE='pi-model-fixture-447'
PI_PROVIDER_VALUE='pi-provider-fixture-447'
PI_LEVEL_VALUE='pi-level-fixture-447'
ANTHROPIC_VALUE='anthropic-fixture-447'
OPENAI_VALUE='openai-fixture-447'
OPENROUTER_VALUE='openrouter-fixture-447'
OPENCODE_VALUE='opencode-fixture-447'
XAI_VALUE='xai-fixture-447'
COPILOT_GH_VALUE='copilot-gh-fixture-447'
ALIAS_VALUE='alias-fixture-447'
DEV_ENV_VALUE='openai'
SENSITIVE+=("$GH_VALUE" "$GITHUB_VALUE" "$GEMINI_VALUE" "$CLAUDE_OAUTH_VALUE" \
  "$COPILOT_KEY_VALUE" "$ANTHROPIC_VALUE" "$OPENAI_VALUE" "$OPENROUTER_VALUE" \
  "$OPENCODE_VALUE" "$XAI_VALUE" "$COPILOT_GH_VALUE" "$ALIAS_VALUE")

# ---- helpers ----------------------------------------------------------------
ACTIVE_PID=""
PORT=""

stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_api() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  settings_api_start ACTIVE_PID PORT "$log" node "$DIR/docker/settings-api/server.mjs" \
    SETTINGS_API_HC_TIMEOUT_MS=500 SETTINGS_API_HC_RETRY_MS=60000 \
    "$@" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --entrypoint "$DIR/entrypoint.sh" \
    --status-file "$root/settings-api-status.json" \
    --session-env-file "$root/session-env" \
    --session-env-state "$root/dev-env-state.json" \
    --hc-refresh-lock-file "$root/hc-refresh-v2.lock" \
    --read-token-mirror-file "$FIX/api-read-token" \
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

# Node sqlite inspection helpers.
db_query() { # <db-path> <sql>
  node -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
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

# ---- 1. fresh boot, token, DB shape ----------------------------------------
echo "== fresh boot, token, DB schema and permissions =="
ROOT1="$FIX/vol1"
LOG1="$FIX/api1.log"
if start_api "$ROOT1" "$LOG1"; then
  TOKEN1="$(cat "$ROOT1/.dev-server/api/token" 2>/dev/null || true)"
  if [ -n "$TOKEN1" ]; then SENSITIVE+=("$TOKEN1"); fi
  [ "$(stat -c '%a' "$ROOT1/.dev-server/api" 2>/dev/null)" = 700 ] \
    && ok "API dir mode 0700" || bad "API dir mode is $(stat -c '%a' "$ROOT1/.dev-server/api" 2>/dev/null)"
  [ "$(stat -c '%a' "$ROOT1/.dev-server/api/settings.db" 2>/dev/null)" = 600 ] \
    && ok "settings DB mode 0600" || bad "settings DB mode is $(stat -c '%a' "$ROOT1/.dev-server/api/settings.db" 2>/dev/null)"
  [ "$(stat -c '%a' "$ROOT1/.dev-server/api/token" 2>/dev/null)" = 600 ] \
    && ok "generated token file mode 0600" || bad "token file mode is $(stat -c '%a' "$ROOT1/.dev-server/api/token" 2>/dev/null)"
  [ "${#TOKEN1}" -eq 64 ] && printf '%s' "$TOKEN1" | grep -qE '^[0-9a-f]{64}$' \
    && ok "first boot generated a 32-byte hex token" \
    || bad "generated token shape is not 64 hex characters"
  [ "$(stat -c '%a' "$ROOT1/settings-api-status.json" 2>/dev/null)" = 600 ] \
    && ok "status file mode 0600" || bad "status file mode is $(stat -c '%a' "$ROOT1/settings-api-status.json" 2>/dev/null)"
  [ ! -e "$ROOT1/.dev-server/api/settings.db-wal" ] \
    && ok "no WAL side file left by default journal mode" \
    || bad "unexpected WAL side file"

  tables="$(db_query "$ROOT1/.dev-server/api/settings.db" "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")"
  for t in catalog_cache meta provider_keys schema_migrations slots warnings; do
    printf '%s' "$tables" | grep -qF "\"$t\"" \
      && ok "schema table $t exists" || bad "schema table $t missing"
  done
  migs="$(db_query "$ROOT1/.dev-server/api/settings.db" "SELECT version, applied_at FROM schema_migrations ORDER BY version")"
  printf '%s' "$migs" | grep -qF '"version":1' && printf '%s' "$migs" | grep -qE '"applied_at":"[^"]+"' \
    && ok "schema_migrations records version 1" || bad "schema_migrations row missing: $migs"
  meta_keys="$(db_query "$ROOT1/.dev-server/api/settings.db" "SELECT key FROM meta ORDER BY key" | jq -r '.[].key')"
  for k in revision published_revision hc_refresh_state hc_refresh_reason hc_refresh_revision; do
    printf '%s\n' "$meta_keys" | grep -qxF "$k" \
      && ok "meta key $k present" || bad "meta key $k missing"
  done

  # auth: missing or wrong token gets 401 with no detail on every endpoint
  for ep in /v1/status /v1/settings /v1/keys/openai /not-an-endpoint; do
    do_request GET "$ep" -
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "missing token -> 401 empty body on $ep" \
      || bad "missing token on $ep: code=$HTTP_CODE size=$(body_size)"
    do_request GET "$ep" wrong-token-fixture
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "wrong token -> 401 empty body on $ep" \
      || bad "wrong token on $ep: code=$HTTP_CODE size=$(body_size)"
  done
  printf '{bad json' > "$FIX/malformed.json"
  do_request PATCH /v1/settings - "$FIX/malformed.json"
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "auth runs before body parsing on PATCH" \
    || bad "unauthenticated malformed PATCH: code=$HTTP_CODE size=$(body_size)"

  # status shape
  do_request GET /v1/status "$TOKEN1"
  [ "$HTTP_CODE" = 200 ] && ok "authenticated GET /v1/status is 200" \
    || bad "GET /v1/status code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  cp "$HTTP_BODY" "$FIX/status-fresh.json"
  jq -e '.version == "2.0.0" and .ok == true and .savedRevision == 0
         and .publishedRevision == 0 and .hcRefresh.state != "applied"
         and (.hcRefresh.state == "pending" or ((.hcRefresh.reason // "") | length > 0))' \
    "$FIX/status-fresh.json" >/dev/null 2>&1 \
    && ok "fresh status shape" \
    || bad "fresh status shape: $(cat "$FIX/status-fresh.json")"

  # settings shape: all stages/positions, key booleans, warnings
  do_request GET /v1/settings "$TOKEN1"
  [ "$HTTP_CODE" = 200 ] && ok "authenticated GET /v1/settings is 200" \
    || bad "GET /v1/settings code=$HTTP_CODE"
  cp "$HTTP_BODY" "$FIX/settings-fresh.json"
  jq -e '
    .revision == 0
    and (.keys == {"openrouter":false,"opencode-go":false,"openai":false,"xai":false,"anthropic":false,"copilot":false,"nousresearch/portal":false})
    and (.warnings == [])
    and ([.stages | keys[]] | sort == ["BABYSIT_PR","CODE_REVIEW_LOOP","CREATE_PR","DEV_FLOW","GRILL","IMPLEMENT_SPEC"])
    and (.stages | to_entries | all(.value.primary == null and .value.fallback_1 == null and .value.fallback_2 == null))
  ' "$FIX/settings-fresh.json" >/dev/null 2>&1 \
    && ok "fresh settings shape includes all stages, positions, keys and warnings" \
    || bad "fresh settings shape: $(cat "$FIX/settings-fresh.json")"

  # malformed JSON and body limit
  do_request PATCH /v1/settings "$TOKEN1" "$FIX/malformed.json"
  [ "$HTTP_CODE" = 400 ] && ok "malformed JSON is 400" \
    || bad "malformed JSON code=$HTTP_CODE"
  node -e 'process.stdout.write(JSON.stringify({ pad: "a".repeat(70000) }))' > "$FIX/too-big.json"
  [ "$(wc -c < "$FIX/too-big.json")" -gt 65536 ] || bad "fixture body is not over 64 KiB"
  do_request PATCH /v1/settings "$TOKEN1" "$FIX/too-big.json"
  [ "$HTTP_CODE" = 413 ] && ok "body over 64 KiB is 413" \
    || bad "body over 64 KiB code=$HTTP_CODE"

  # populated state read from DB: filled slot, warning, provider key boolean
  db_exec "$ROOT1/.dev-server/api/settings.db" "
    INSERT INTO slots(stage,position,agent,provider,model,effort,modes)
      VALUES('DEV_FLOW','primary','opencode','opencode-go',NULL,NULL,'[\"fast\"]');
    INSERT INTO slots(stage,position,agent,provider,model,effort,modes)
      VALUES('GRILL','fallback_2','claude-code','anthropic','claude-sonnet-fixture','high','[]');
    INSERT INTO warnings(stage,position,field,value,message)
      VALUES('GRILL','fallback_2','agent','fixture-agent','unknown agent (fixture warning)');
    INSERT INTO provider_keys(provider,key_value) VALUES('openai','$KEY_VALUE');
    UPDATE meta SET value = '7' WHERE key = 'revision';
    UPDATE meta SET value = '5' WHERE key = 'published_revision';
    UPDATE meta SET value = 'pending' WHERE key = 'hc_refresh_state';
    UPDATE meta SET value = 'waiting for fixture refresh' WHERE key = 'hc_refresh_reason';
    UPDATE meta SET value = '5' WHERE key = 'hc_refresh_revision';
  "
  do_request GET /v1/settings "$TOKEN1"
  cp "$HTTP_BODY" "$FIX/settings-populated.json"
  jq -e --arg key "$KEY_VALUE" '
    .revision == 7
    and .stages.DEV_FLOW.primary == {"agent":"opencode","provider":"opencode-go","model":null,"effort":null,"modes":["fast"]}
    and .stages.GRILL.fallback_2 == {"agent":"claude-code","provider":"anthropic","model":"claude-sonnet-fixture","effort":"high","modes":[]}
    and .stages.GRILL.primary == null
    and .keys.openai == true and .keys.anthropic == false
    and (.warnings | length) == 1
    and .warnings[0] == {"stage":"GRILL","position":"fallback_2","field":"agent","value":"fixture-agent","message":"unknown agent (fixture warning)"}
    and (tostring | contains($key) | not)
  ' "$FIX/settings-populated.json" >/dev/null 2>&1 \
    && ok "settings shows slots, warnings and key booleans without the key value" \
    || bad "populated settings shape: $(cat "$FIX/settings-populated.json")"

  do_request GET /v1/status "$TOKEN1"
  cp "$HTTP_BODY" "$FIX/status-populated.json"
  jq -e --arg key "$KEY_VALUE" --arg tok "$TOKEN1" '
    .savedRevision == 7 and .publishedRevision == 5
    and .hcRefresh == {"state":"pending","reason":"waiting for fixture refresh"}
    and (tostring | contains($key) | not)
    and (tostring | contains($tok) | not)
  ' "$FIX/status-populated.json" >/dev/null 2>&1 \
    && ok "status shows saved/published revisions and hc refresh state without secrets" \
    || bad "populated status shape: $(cat "$FIX/status-populated.json")"

  ! grep -qF -- "$KEY_VALUE" "$LOG1" && ! grep -qF -- "$TOKEN1" "$LOG1" \
    && ok "server log carries no key or token" \
    || bad "server log leaked a fixture secret"
  ! grep -qF -- "$TOKEN1" "$ROOT1/settings-api-status.json" \
    && ok "status file carries no token" || bad "status file leaked token"

  # token file is not overwritten when DEVSERVER_API_TOKEN wins
  TOKEN_FILE_BEFORE="$(cat "$ROOT1/.dev-server/api/token")"
  stop_api

  LOG2="$FIX/api2.log"
  if start_api "$ROOT1" "$LOG2" "DEVSERVER_API_TOKEN=$DEPLOY_TOKEN"; then
    do_request GET /v1/status "$TOKEN_FILE_BEFORE"
    [ "$HTTP_CODE" = 401 ] && ok "deploy token overrides generated token file" \
      || bad "old file token still accepted: code=$HTTP_CODE"
    do_request GET /v1/status "$DEPLOY_TOKEN"
    [ "$HTTP_CODE" = 200 ] && ok "deploy token authenticates" \
      || bad "deploy token rejected: code=$HTTP_CODE"
    [ "$(cat "$ROOT1/.dev-server/api/token" 2>/dev/null)" = "$TOKEN_FILE_BEFORE" ] \
      && ok "deploy token override leaves generated token file unchanged" \
      || bad "deploy token override rewrote token file"
    ! grep -qF -- "$DEPLOY_TOKEN" "$LOG2" \
      && ! grep -qF -- "$DEPLOY_TOKEN" "$ROOT1/settings-api-status.json" \
      && ok "deploy token absent from log and status file" \
      || bad "deploy token leaked to log or status file"
    stop_api
  fi
fi

# ---- 1b. production port lock and test-only listen override ----------------
echo "== API listen address: port 7322 lock, env overrides ignored =="
cat > "$FIX/listen-unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir] = process.argv.slice(2);
const server = await import(pathToFileURL(path.join(dir, 'docker/settings-api/server.mjs')).href);
const runtime = await import(pathToFileURL(path.join(dir, 'docker/settings-api/runtime.mjs')).href);
assert.equal(runtime.DEFAULTS.host, '0.0.0.0');
assert.equal(runtime.DEFAULTS.port, 7322);
assert.equal(Object.hasOwn(server, 'DEFAULT_HOST'), false);
assert.equal(Object.hasOwn(server, 'DEFAULT_PORT'), false);
assert.deepEqual(server.parseListenOptions([]), { host: '0.0.0.0', port: 7322 });
assert.deepEqual(server.parseListenOptions(['--host', '127.0.0.1', '--port', '0']), { host: '127.0.0.1', port: 0 });
assert.deepEqual(server.parseListenOptions(['--port', '17400']), { host: '0.0.0.0', port: 17400 });
for (const bad of [
  ['--port'], ['--port', 'x'], ['--port', '65536'], ['--host'], ['--bogus'],
]) {
  assert.throws(() => server.parseListenOptions(bad), undefined, `accepted ${JSON.stringify(bad)}`);
}
console.log('listen unit ok');
NODE
if node "$FIX/listen-unit.mjs" "$DIR" >"$FIX/listen-unit.log" 2>&1; then
  ok "listen defaults are 0.0.0.0:7322 and CLI is the test-only override seam"
else
  bad "listen unit checks: $(redact "$(cat "$FIX/listen-unit.log" 2>/dev/null)")"
fi

ROOT_L="$FIX/vol-listen"
LOG_L="$FIX/api-listen.log"
if start_api "$ROOT_L" "$LOG_L" \
  SETTINGS_API_HOST=192.0.2.1 SETTINGS_API_PORT=not-a-port; then
  ok "deploy-env SETTINGS_API_HOST/PORT overrides are ignored (invalid env values do not stop the API)"
  stop_api
else
  bad "deploy-env SETTINGS_API_HOST/PORT overrides moved or stopped the API"
fi

! grep -qE 'SETTINGS_API_(HOST|PORT)' "$DIR/docker/settings-api/server.mjs" \
  && ok "server never reads SETTINGS_API_HOST/PORT from the environment" \
  || bad "server still reads SETTINGS_API_HOST/PORT from the environment"
! grep -qE -- '--host|--port|SETTINGS_API_(HOST|PORT)' "$DIR/docker/settings-api-supervisor.sh" \
  && ok "production supervisor starts the server without listen overrides" \
  || bad "production supervisor passes listen overrides"

# ---- 2. healthy boot session-env writer ------------------------------------
echo "== boot session-env writer: healthy DB =="
ROOT2="$FIX/vol2"
ENVF2="$FIX/publish/healthy-env"
STATUS2="$FIX/publish/healthy-status.json"
LOG3="$FIX/publish/healthy.log"
mkdir -p "$FIX/publish"
run_publish_env() { # <root> <env-file> <status-file> <log> [env assignment...]
  local root="$1" envfile="$2" statusfile="$3" log="$4"
  shift 4
  env DEVSERVER_API_TOKEN="$DEPLOY_TOKEN" \
    GH_TOKEN="$GH_VALUE" GITHUB_TOKEN="$GITHUB_VALUE" \
    GEMINI_API_KEY="$GEMINI_VALUE" CLAUDE_CODE_OAUTH_TOKEN="$CLAUDE_OAUTH_VALUE" \
    COPILOT_PROVIDER_BASE_URL="$COPILOT_BASE_VALUE" \
    COPILOT_PROVIDER_TYPE="$COPILOT_TYPE_VALUE" \
    COPILOT_PROVIDER_API_KEY="$COPILOT_KEY_VALUE" \
    COPILOT_MODEL="$COPILOT_MODEL_VALUE" \
    PI_MODEL="$PI_MODEL_VALUE" PI_PROVIDER="$PI_PROVIDER_VALUE" \
    PI_REASONING_LEVEL="$PI_LEVEL_VALUE" \
    ANTHROPIC_API_KEY="$ANTHROPIC_VALUE" OPENAI_API_KEY="$OPENAI_VALUE" \
    OPENROUTER_API_KEY="$OPENROUTER_VALUE" OPENCODE_API_KEY="$OPENCODE_VALUE" \
    XAI_API_KEY="$XAI_VALUE" COPILOT_GITHUB_TOKEN="$COPILOT_GH_VALUE" \
    OPENCODE_GO_API_KEY="$ALIAS_VALUE" \
    DEV_ENV_PROVIDER="$DEV_ENV_VALUE" DEV_ENV_AGENT_GRILL=opencode \
    DEV_ENV_MODEL_DEV_FLOW=openai/fixture-model \
    "$@" \
    node "$DIR/docker/settings-api/publish-env.mjs" \
      --entrypoint "$DIR/entrypoint.sh" \
      --volume-root "$root" \
      --version-file "$FIX/version" \
      --session-env-file "$envfile" \
      --status-file "$statusfile" \
      --read-token-mirror-file "$FIX/api-read-token" >"$log" 2>&1
}

# First boot imports deploy env into the DB once; this section covers the
# healthy writer after a DB exists, so clear the deploy env for the initial
# database creation (first-boot import is covered by test-settings-env.sh).
env -i PATH="$PATH" HOME="$HOME" DEVSERVER_API_TOKEN="$DEPLOY_TOKEN" \
  node "$DIR/docker/settings-api/publish-env.mjs" \
  --entrypoint "$DIR/entrypoint.sh" \
  --volume-root "$ROOT2" --version-file "$FIX/version" \
  --session-env-file "$ENVF2" --status-file "$STATUS2" \
  --read-token-mirror-file "$FIX/api-read-token" >"$LOG3" 2>&1 \
  || bad "initializing an imported DB failed"

run_publish_env "$ROOT2" "$ENVF2" "$STATUS2" "$LOG3"
rc=$?
[ "$rc" -eq 0 ] && ok "publish-env exits 0 on a healthy DB" \
  || { bad "publish-env healthy exit $rc"; show_file_redacted "$LOG3"; }
[ "$(stat -c '%a' "$ENVF2" 2>/dev/null)" = 600 ] \
  && ok "session env file mode 0600" || bad "session env mode is $(stat -c '%a' "$ENVF2" 2>/dev/null)"
for pair in \
  "GH_TOKEN=$GH_VALUE" "GITHUB_TOKEN=$GITHUB_VALUE" \
  "GEMINI_API_KEY=$GEMINI_VALUE" "CLAUDE_CODE_OAUTH_TOKEN=$CLAUDE_OAUTH_VALUE" \
  "COPILOT_PROVIDER_BASE_URL=$COPILOT_BASE_VALUE" \
  "COPILOT_PROVIDER_TYPE=$COPILOT_TYPE_VALUE" \
  "COPILOT_PROVIDER_API_KEY=$COPILOT_KEY_VALUE" \
  "COPILOT_MODEL=$COPILOT_MODEL_VALUE" \
  "PI_MODEL=$PI_MODEL_VALUE" "PI_PROVIDER=$PI_PROVIDER_VALUE" \
  "PI_REASONING_LEVEL=$PI_LEVEL_VALUE"
do
  name="${pair%%=*}"
  grep -qxF -- "$pair" "$ENVF2" 2>/dev/null \
    && ok "unmanaged deploy value $name reaches session env" \
    || bad "unmanaged deploy value $name missing from session env"
done
for managed in ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY \
  OPENCODE_API_KEY XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  DEV_ENV_PROVIDER DEV_ENV_AGENT_GRILL DEV_ENV_MODEL_DEV_FLOW; do
  ! grep -q "^${managed}=" "$ENVF2" 2>/dev/null \
    && ok "managed name $managed excluded from session env" \
    || bad "managed name $managed written to session env"
done
! grep -q '^DEVSERVER_' "$ENVF2" 2>/dev/null \
  && ok "DEVSERVER_* names never written to session env" \
  || bad "DEVSERVER_* written to session env"
leaked=0
for secret in "$DEPLOY_TOKEN" "$ANTHROPIC_VALUE" \
  "$OPENAI_VALUE" "$OPENROUTER_VALUE" "$OPENCODE_VALUE" "$XAI_VALUE" \
  "$COPILOT_GH_VALUE" "$ALIAS_VALUE"; do
  grep -qF -- "$secret" "$ENVF2" 2>/dev/null && leaked=1
done
[ "$leaked" -eq 0 ] \
  && ok "no managed provider key or deploy token value in the session env" \
  || bad "a managed or deploy secret value reached the session env"
jq -e '.ok == true' "$STATUS2" >/dev/null 2>&1 \
  && ok "status file ok after healthy publish" || bad "healthy status file: $(cat "$STATUS2" 2>/dev/null)"
! grep -qF -- "$DEPLOY_TOKEN" "$LOG3" && ! grep -qE "$OPENAI_VALUE|$ANTHROPIC_VALUE|$KEY_VALUE" "$LOG3" \
  && ok "publish log carries no token or provider key" || bad "publish log leaked a secret"

# published_revision follows the saved revision after a successful write
db_exec "$ROOT2/.dev-server/api/settings.db" "UPDATE meta SET value='3' WHERE key='revision'"
run_publish_env "$ROOT2" "$ENVF2" "$STATUS2" "$LOG3"
rc=$?
pubrev="$(db_query "$ROOT2/.dev-server/api/settings.db" "SELECT value FROM meta WHERE key='published_revision'" | jq -r '.[0].value' 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$pubrev" = 3 ] \
  && ok "publish-env sets published_revision to the saved revision" \
  || bad "published_revision after publish: rc=$rc published=$pubrev"
jq -e '.publishedRevision == 3 and .savedRevision == 3 and .ok == true' "$STATUS2" >/dev/null 2>&1 \
  && ok "status file reports saved and published revision" \
  || bad "status file revisions: $(cat "$STATUS2" 2>/dev/null)"

[ ! -e "$DIR/docker/settings-api/env-publish.mjs" ] \
  && ok "only the canonical publish-env.mjs CLI writer exists" \
  || bad "env-publish.mjs middle-man re-export still exists"

# ---- 3. corrupt database: untouched, degraded, managed names excluded ------
echo "== corrupt database: untouched, degraded API, env and doctor =="
ROOT3="$FIX/vol3"
mkdir -p "$ROOT3/.dev-server/api"
CORRUPT_DB="$ROOT3/.dev-server/api/settings.db"
printf 'not a sqlite database fixture\n' > "$CORRUPT_DB"
chmod 600 "$CORRUPT_DB"
CORRUPT_BEFORE_HASH="$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)"
CORRUPT_BEFORE_STAT="$(stat -c '%s %Y %a' "$CORRUPT_DB")"
ENVF3="$FIX/publish/corrupt-env"
STATUS3="$FIX/publish/corrupt-status.json"
LOG4="$FIX/publish/corrupt.log"
run_publish_env "$ROOT3" "$ENVF3" "$STATUS3" "$LOG4"
rc=$?
[ "$rc" -eq 0 ] && ok "publish-env exits 0 on a corrupt DB so SSH can start" \
  || { bad "publish-env corrupt exit $rc"; show_file_redacted "$LOG4"; }
[ "$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)" = "$CORRUPT_BEFORE_HASH" ] \
  && [ "$(stat -c '%s %Y %a' "$CORRUPT_DB")" = "$CORRUPT_BEFORE_STAT" ] \
  && ok "corrupt DB is untouched (content, size, mtime, mode)" \
  || bad "corrupt DB was modified"
if find "$ROOT3/.dev-server/api" -maxdepth 1 -name 'settings.db-*' | grep -q .; then
  bad "SQLite side file created beside corrupt DB"
else
  ok "no SQLite side file created beside corrupt DB"
fi
[ "$(stat -c '%a' "$ENVF3" 2>/dev/null)" = 600 ] \
  && ok "corrupt DB still writes session env mode 0600" \
  || bad "corrupt DB session env mode is $(stat -c '%a' "$ENVF3" 2>/dev/null)"
grep -qxF "GH_TOKEN=$GH_VALUE" "$ENVF3" 2>/dev/null \
  && ok "unmanaged deploy values still reach session env with corrupt DB" \
  || bad "unmanaged GH_TOKEN missing from corrupt-DB session env"
! grep -q '^OPENAI_API_KEY=' "$ENVF3" 2>/dev/null \
  && ! grep -q '^DEV_ENV_PROVIDER=' "$ENVF3" 2>/dev/null \
  && ! grep -q '^COPILOT_GITHUB_TOKEN=' "$ENVF3" 2>/dev/null \
  && ! grep -q '^DEVSERVER_' "$ENVF3" 2>/dev/null \
  && ok "managed names and DEVSERVER_* left out of corrupt-DB session env" \
  || bad "managed or DEVSERVER_* name written with corrupt DB"
grep -qF -- "$CORRUPT_DB" "$LOG4" && grep -qi 'unreadable' "$LOG4" \
  && ok "container log names the corrupt DB path and problem" \
  || { bad "publish log does not name corrupt DB problem"; show_file_redacted "$LOG4"; }
jq -e --arg p "$CORRUPT_DB" '.ok == false and (.problem | contains($p))' "$STATUS3" >/dev/null 2>&1 \
  && ok "status file carries ok:false and the corrupt DB problem" \
  || bad "corrupt status file: $(redact "$(cat "$STATUS3" 2>/dev/null)")"

LOG5="$FIX/api-corrupt.log"
if start_api "$ROOT3" "$LOG5" "DEVSERVER_API_TOKEN=$DEPLOY_TOKEN"; then
  do_request GET /v1/status "$DEPLOY_TOKEN"
  cp "$HTTP_BODY" "$FIX/status-corrupt.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e --arg p "$CORRUPT_DB" '.version == "2.0.0" and .ok == false and (.problem | contains($p))' "$FIX/status-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB API answers authenticated 200 status with ok:false and problem" \
    || bad "corrupt status response code=$HTTP_CODE body=$(redact "$(cat "$FIX/status-corrupt.json" 2>/dev/null)")"
  [ ! -e "$ROOT3/session-env" ] \
    && [ -f "$ROOT3/settings-api-status.json" ] \
    && jq -e --arg p "$CORRUPT_DB" '.ok == false and (.problem | contains($p))' "$ROOT3/settings-api-status.json" >/dev/null 2>&1 \
    && ok "corrupt DB API writes the status file only, not the session env" \
    || bad "corrupt DB API wrote a session env or missed the status file"
  do_request GET /v1/settings "$DEPLOY_TOKEN"
  cp "$HTTP_BODY" "$FIX/settings-corrupt.json"
  [ "$HTTP_CODE" = 503 ] \
    && jq -e --arg p "$CORRUPT_DB" '((.problem // .error // "") | contains($p)) and (has("field") | not)' "$FIX/settings-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB API answers settings with 503 and the same problem without field" \
    || bad "corrupt settings response code=$HTTP_CODE body=$(redact "$(cat "$FIX/settings-corrupt.json" 2>/dev/null)")"
  do_request GET /v1/status -
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "corrupt DB still requires the bearer token (401 empty)" \
    || bad "corrupt DB unauthenticated status: code=$HTTP_CODE size=$(body_size)"
  grep -qF -- "$CORRUPT_DB" "$LOG5" && grep -qi 'unreadable' "$LOG5" \
    && ok "API log names the corrupt DB path and problem" \
    || { bad "API log lacks corrupt DB problem"; show_file_redacted "$LOG5"; }
  ! grep -qF -- "$DEPLOY_TOKEN" "$LOG5" \
    && ok "corrupt API log carries no token" || bad "corrupt API log leaked token"
  [ "$(sha256sum "$CORRUPT_DB" | cut -d' ' -f1)" = "$CORRUPT_BEFORE_HASH" ] \
    && [ "$(stat -c '%s %Y %a' "$CORRUPT_DB")" = "$CORRUPT_BEFORE_STAT" ] \
    && ok "API left corrupt DB untouched" || bad "API modified corrupt DB"
  stop_api
fi

# doctor names the corrupt DB problem via the status-file seam
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
doctor_harness_build "$FIX/doctor-session-env.sh" --section session-env \
  || bad "doctor harness build failed"
mkdir -p "$FIX/doctor-home" "$FIX/doctor-run"
printf 'GH_TOKEN=%s\n' "$GH_VALUE" > "$FIX/doctor-run/env"
chmod 600 "$FIX/doctor-run/env"
OUT_CORRUPT="$(env HOME_DIR="$FIX/doctor-home" \
  SESSION_ENV_FILE="$FIX/doctor-run/env" \
  SETTINGS_API_STATUS_FILE="$STATUS3" \
  DOCTOR_HC_STATUS_JSON='{}' DOCTOR_HC_CORE_PID= DOCTOR_KEPLER_PID= \
  SESSION_ENV_HC_PROC_ROOT="$FIX/doctor-run/proc" \
  HC_REFRESH_LOCK_FILE="$FIX/doctor-run/no-lock" \
  bash "$FIX/doctor-session-env.sh" 2>&1)"; rc=$?
printf '%s' "$OUT_CORRUPT" | grep -q 'MISSING settings database' \
  && printf '%s' "$OUT_CORRUPT" | grep -qF -- "$CORRUPT_DB" \
  && [ "$rc" -ne 0 ] \
  && ok "doctor names the corrupt DB problem as MISSING" \
  || bad "doctor corrupt DB output (rc=$rc): $(redact "$OUT_CORRUPT")"
for secret in "$DEPLOY_TOKEN" "$OPENAI_VALUE" "$KEY_VALUE"; do
  printf '%s' "$OUT_CORRUPT" | grep -qF -- "$secret" \
    && bad "doctor output leaked a fixture secret"
done
ok "doctor output carries no token or key"

HEALTHY_STATUS="$FIX/publish/healthy-doctor-status.json"
printf '%s\n' '{"version":"2.0.0","ok":true,"problem":null}' > "$HEALTHY_STATUS"
chmod 600 "$HEALTHY_STATUS"
OUT_HEALTHY="$(env HOME_DIR="$FIX/doctor-home" \
  SESSION_ENV_FILE="$FIX/doctor-run/env" \
  SETTINGS_API_STATUS_FILE="$HEALTHY_STATUS" \
  DOCTOR_HC_STATUS_JSON='{}' DOCTOR_HC_CORE_PID= DOCTOR_KEPLER_PID= \
  SESSION_ENV_HC_PROC_ROOT="$FIX/doctor-run/proc" \
  HC_REFRESH_LOCK_FILE="$FIX/doctor-run/no-lock" \
  bash "$FIX/doctor-session-env.sh" 2>&1)"; rc=$?
printf '%s' "$OUT_HEALTHY" | grep -q 'OK    settings database healthy' \
  && ! printf '%s' "$OUT_HEALTHY" | grep -qi 'dashboard' \
  && ok "doctor reports a healthy status file without dashboard lines" \
  || bad "doctor healthy status line (rc=$rc): $(redact "$OUT_HEALTHY")"

# ---- 4. supervisor restart without touching SSH -----------------------------
echo "== supervisor restarts the API process =="
ROOT4="$FIX/vol4"
SUP_LOG="$FIX/supervisor.log"
SUP_PID_FILE="$FIX/supervisor/server.pid"
mkdir -p "$FIX/supervisor"
cat > "$FIX/server-wrapper.mjs" <<EOF
import { pathToFileURL } from 'node:url';
const server = await import(pathToFileURL('$DIR/docker/settings-api/server.mjs').href);
server.main(process.env, [
  '--host', '127.0.0.1', '--port', '0',
  '--volume-root', '$ROOT4',
  '--version-file', '$FIX/version',
  '--entrypoint', '$DIR/entrypoint.sh',
  '--session-env-file', '$ROOT4/session-env',
  '--status-file', '$ROOT4/status.json',
  '--read-token-mirror-file', '$FIX/api-read-token',
]);
EOF
bash "$DIR/docker/settings-api-supervisor.sh" \
  --server "$FIX/server-wrapper.mjs" \
  --pid-file "$SUP_PID_FILE" \
  --restart-delay 0.2 >"$SUP_LOG" 2>&1 &
SUP_PID=$!
settings_test_track_pid "$SUP_PID"
wait_supervisor_listen() { # <min-count>
  local want="$1" n=0 count port
  while [ "$n" -lt 120 ]; do
    if [ -s "$SUP_PID_FILE" ]; then
      count="$(grep -c 'listening on 127\.0\.0\.1:' "$SUP_LOG" 2>/dev/null || true)"
      if [ "${count:-0}" -ge "$want" ]; then
        port="$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$SUP_LOG" | tail -1)"
        [ -n "$port" ] && { SUP_PORT="$port"; return 0; }
      fi
    fi
    kill -0 "$SUP_PID" 2>/dev/null || return 1
    sleep 0.1
    n=$((n+1))
  done
  return 1
}
SUP_PORT=""
if wait_supervisor_listen 1; then
  ok "supervisor starts the API and logs its listening address"
  CHILD1="$(cat "$SUP_PID_FILE" 2>/dev/null || true)"
  [ -n "$CHILD1" ] && kill -0 "$CHILD1" 2>/dev/null \
    && ok "supervisor writes the current child pid" \
    || bad "supervisor child pid missing or dead"
  [ "$(stat -c '%a' "$SUP_PID_FILE" 2>/dev/null)" = 600 ] \
    && ok "supervisor pid file mode 0600" \
    || bad "supervisor pid file mode is $(stat -c '%a' "$SUP_PID_FILE" 2>/dev/null)"
  SUP_TOKEN="$(cat "$ROOT4/.dev-server/api/token" 2>/dev/null || true)"
  [ -n "$SUP_TOKEN" ] && SENSITIVE+=("$SUP_TOKEN")
  code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $SUP_TOKEN" \
    "http://127.0.0.1:$SUP_PORT/v1/status" 2>/dev/null || true)"
  [ "$code" = 200 ] && ok "API under supervisor answers status" \
    || bad "API under supervisor status code=$code"
  kill "$CHILD1" 2>/dev/null || true
  if wait_supervisor_listen 2; then
    CHILD2="$(cat "$SUP_PID_FILE" 2>/dev/null || true)"
    [ -n "$CHILD2" ] && [ "$CHILD2" != "$CHILD1" ] \
      && kill -0 "$CHILD2" 2>/dev/null \
      && ok "killed API process is restarted with a new pid" \
      || bad "supervisor did not replace killed child (old=$CHILD1 new=$CHILD2)"
    code="$(curl -sS -o /dev/null -w '%{http_code}' \
      -H "Authorization: Bearer $SUP_TOKEN" \
      "http://127.0.0.1:$SUP_PORT/v1/status" 2>/dev/null || true)"
    [ "$code" = 200 ] && ok "restarted API answers status" \
      || bad "restarted API status code=$code"
    grep -q 'restarting' "$SUP_LOG" \
      && ok "supervisor logs the restart" || bad "supervisor log lacks restart line"
  else
    bad "supervisor did not bring the API back after kill"
    show_file_redacted "$SUP_LOG"
  fi
else
  bad "supervisor did not start the API"
  show_file_redacted "$SUP_LOG"
fi
kill "$SUP_PID" 2>/dev/null || true
wait "$SUP_PID" 2>/dev/null || true
if [ -n "${CHILD1:-}${CHILD2:-}" ]; then
  for cpid in "${CHILD1:-}" "${CHILD2:-}"; do
    [ -n "$cpid" ] || continue
    n=0
    while kill -0 "$cpid" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n+1)); done
  done
  if [ -n "${CHILD2:-}" ] && kill -0 "$CHILD2" 2>/dev/null; then
    bad "API child survived supervisor stop"
    kill "$CHILD2" 2>/dev/null || true
  else
    ok "stopping supervisor stops its API child"
  fi
fi
! grep -qF -- "${SUP_TOKEN:-__none__}" "$SUP_LOG" \
  && ok "supervisor log carries no token" || bad "supervisor log leaked token"

# ---- 5. entrypoint / Dockerfile wiring -------------------------------------
echo "== entrypoint, supervisor and Dockerfile wiring =="
bash -n "$DIR/entrypoint.sh" && ok "entrypoint syntax valid" || bad "entrypoint syntax invalid"
bash -n "$DIR/docker/settings-api-supervisor.sh" \
  && ok "supervisor syntax valid" || bad "supervisor syntax invalid"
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
external_imports="$(grep -hE "^import .* from ['\"]" "$DIR"/docker/settings-api/*.mjs 2>/dev/null \
  | grep -vE "from ['\"](node:|\./)" || true)"
[ -z "$external_imports" ] \
  && ok "API modules use only Node built-ins and relative imports" \
  || bad "API modules import non-built-in modules: $external_imports"

pub_line="$(grep -n '^publish_settings_env "' "$DIR/entrypoint.sh" | tail -1 | cut -d: -f1)"
retire_line="$(grep -n 'dev_env_retire_legacy_file /config' "$DIR/entrypoint.sh" | tail -1 | cut -d: -f1)"
api_line="$(grep -n '^start_settings_api "' "$DIR/entrypoint.sh" | tail -1 | cut -d: -f1)"
sshd_line="$(grep -n 'starting sshd' "$DIR/entrypoint.sh" | head -1 | cut -d: -f1)"
[ -n "$pub_line" ] && [ -n "$retire_line" ] && [ -n "$api_line" ] && [ -n "$sshd_line" ] \
  && [ "$pub_line" -lt "$retire_line" ] && [ "$retire_line" -lt "$api_line" ] \
  && [ "$api_line" -lt "$sshd_line" ] \
  && ok "boot order: env publish -> legacy retire -> API supervisor -> sshd" \
  || bad "boot order lines: publish=$pub_line retire=$retire_line api=$api_line sshd=$sshd_line"
grep -qF -- '--entrypoint /usr/local/bin/entrypoint.sh' "$DIR/entrypoint.sh" \
  && grep -qF -- '/usr/local/lib/dev-server/settings-api/publish-env.mjs' "$DIR/entrypoint.sh" \
  && ok "entrypoint calls the shared boot env writer synchronously" \
  || bad "entrypoint boot env writer invocation missing"
grep -qF -- '/usr/local/bin/dev-server-settings-api' "$DIR/entrypoint.sh" \
  && ok "entrypoint starts the API supervisor" \
  || bad "entrypoint supervisor invocation missing"
if grep -qE 'SETTINGS_API_(HOST|PORT)=' "$DIR/entrypoint.sh"; then
  bad "entrypoint sets test-only SETTINGS_API_HOST/PORT"
else
  ok "entrypoint never sets SETTINGS_API_HOST/PORT"
fi

grep -qF -- 'COPY docker/settings-api/ /usr/local/lib/dev-server/settings-api/' "$DIR/Dockerfile" \
  && ok "Dockerfile copies settings API modules" || bad "Dockerfile module COPY missing"
grep -qF -- 'COPY docker/settings-api-supervisor.sh /usr/local/bin/dev-server-settings-api' "$DIR/Dockerfile" \
  && ok "Dockerfile copies the supervisor" || bad "Dockerfile supervisor COPY missing"
grep -qF -- 'chmod +x /usr/local/bin/dev-server-settings-api' "$DIR/Dockerfile" \
  && ok "Dockerfile makes the supervisor executable" \
  || bad "Dockerfile does not chmod the supervisor"
grep -qF -- 'for f in /usr/local/lib/dev-server/settings-api/*.mjs; do node --check "$f"; done' "$DIR/Dockerfile" \
  && ok "Dockerfile checks settings API modules with node --check" \
  || bad "Dockerfile node --check missing"
grep -q 'bash -n /usr/local/bin/dev-server-settings-api' "$DIR/Dockerfile" \
  && ok "Dockerfile checks supervisor syntax" \
  || bad "Dockerfile supervisor syntax check missing"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
