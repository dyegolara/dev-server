#!/usr/bin/env bash
# test-settings-patch.sh - PATCH /v1/settings validation, warnings, clears,
# optimistic revision and atomic refusal.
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
FIX="$(mktemp -d /tmp/test-settings-patch.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

TOKEN='patch-token-fixture-449'
SENSITIVE=("$TOKEN")

settings_test_cleanup_on_exit "$FIX"

export DEVSERVER_HOME="$FIX/volume-shell"
export HOME="$FIX/home"
export SESSION_ENV_FILE="$FIX/run/env"
export SETTINGS_API_STATUS_FILE="$FIX/run/status.json"
export SESSION_ENV_STATE="$FIX/run/dev-env-state.json"
export HC_REFRESH_LOCK_FILE="$FIX/run/hc-refresh-v2.lock"
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION DEVSERVER_VERSION_FILE \
  SETTINGS_API_HOST SETTINGS_API_PORT SETTINGS_API_MODELS_DEV_URL \
  SETTINGS_API_CACHE_TTL_MS SETTINGS_API_CLI_TIMEOUT_MS \
  SETTINGS_API_MODELS_DEV_TIMEOUT_MS 2>/dev/null || true

mkdir -p "$DEVSERVER_HOME" "$HOME" "$FIX/run" "$FIX/stub-state" "$FIX/bin" "$FIX/unit"
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"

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
      "no-reasoning": {"id":"no-reasoning","reasoning":false,"reasoning_options":[{"type":"effort","values":["low"]}]}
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
    "models": {
      "grok-4.7": {"id":"grok-4.7","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh"]}]}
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
if [ -e "\$state/opencode.fail" ]; then exit 1; fi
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
opencode/free
opencode-go/deepseek-v4.1-flash
opencode-go/deepseek-v4.1-flash-fast
opencode-go/glm-5.3
opencode-go/glm-5.3-fast
opencode-go/cli-only-model
opencode-go/no-reasoning
openrouter/anthropic/cli-openrouter-model
MODELS
: > "$FIX/stub-state/cli.log"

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
cli_count() { grep -c "^$1 " "$FIX/stub-state/cli.log" 2>/dev/null || true; }
db_refusal_digest() { # <db-path>: settings/cache/key state that a refusal must not change
  "$NODE_BIN" -e '
    const { DatabaseSync } = require("node:sqlite");
    const crypto = require("node:crypto");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const state = {
      slots: db.prepare("SELECT stage,position,agent,provider,model,effort,modes FROM slots ORDER BY stage,position").all(),
      warnings: db.prepare("SELECT stage,position,field,value,message FROM warnings ORDER BY stage,position,field").all(),
      provider_keys: db.prepare("SELECT provider FROM provider_keys ORDER BY provider").all(),
      catalog_cache: db.prepare("SELECT cache_key,source,fetched_at,payload,problem FROM catalog_cache ORDER BY cache_key").all(),
      meta: db.prepare("SELECT key,value FROM meta ORDER BY key").all().filter((row) => row.key === "revision" || row.key === "published_revision"),
    };
    db.close();
    process.stdout.write(crypto.createHash("sha256").update(JSON.stringify(state)).digest("hex"));
  ' "$1"
}
db_cache_count() { # <db-path>
  "$NODE_BIN" -e '
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const row = db.prepare("SELECT COUNT(*) AS n FROM catalog_cache").get();
    db.close();
    process.stdout.write(String(row.n));
  ' "$1"
}

# ---- API server helpers ------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }
start_api() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    DEVSERVER_API_TOKEN="$TOKEN" \
    PATH="$FIX/bin:/usr/bin:/bin" \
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
    --models-dev-url "http://127.0.0.1:$MODELS_PORT/api.json" \
    --cli-timeout-ms 500 \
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
patch() {
  cat > "$FIX/request.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/request.json"
}
patch_file() {
  do_request PATCH /v1/settings "$TOKEN" "$FIX/request.json"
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
    bad "$label: body=$(redact "$(head -c 600 "$HTTP_BODY" 2>/dev/null)")"
  fi
}
REV=0
rev_is() {
  local expected="$1" label="$2"
  if jq -e --argjson r "$expected" '.revision == $r' "$HTTP_BODY" >/dev/null 2>&1; then
    ok "$label"
  else
    bad "$label: expected revision $expected, body=$(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
  fi
}
rev_inc() { REV=$((REV+1)); rev_is "$REV" "$1 (revision $REV)"; }
rev_same() { rev_is "$REV" "$1 (revision $REV kept)"; }
expect_refused() { # <code> <field> <label>
  expect_code "$1" "$3 code"
  expect_field "$2" "$3 field"
}
get_settings() {
  do_request GET /v1/settings "$TOKEN"
  if [ "$HTTP_CODE" != 200 ]; then
    bad "GET /v1/settings failed with $HTTP_CODE"
  fi
}

if start_fixture; then
  ROOT1="$FIX/vol1"
  LOG1="$FIX/api1.log"
  if start_api "$ROOT1" "$LOG1"; then
    echo "== auth and initial shape =="
    printf '{}' > "$FIX/request.json"
    do_request PATCH /v1/settings - "$FIX/request.json"
    [ "$HTTP_CODE" = 401 ] && ok "PATCH requires the bearer token" \
      || bad "unauthenticated PATCH code=$HTTP_CODE"

    get_settings
    check "initial settings revision is 0 with no warnings" \
      '.revision == 0 and .warnings == [] and .stages.GRILL.primary == null'

    echo "== partial create, favored provider and independent stages =="
    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}
JSON
    expect_code 200 "PATCH creates a slot from agent only"
    rev_inc "PATCH creates a slot"
    check "agent without provider selects favored provider and leaves model empty" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":null,"effort":null,"modes":[]} and .warnings == []'

    patch <<'JSON'
{"revision":1,"stages":{"DEV_FLOW":{"primary":{"agent":"codex"}}}}
JSON
    expect_code 200 "PATCH creates another stage in the same position"
    rev_inc "PATCH creates another stage in the same position"
    check "two stages in the same position keep different agents and providers" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":null,"effort":null,"modes":[]}
       and .stages.DEV_FLOW.primary == {"agent":"codex","provider":"openai","model":null,"effort":null,"modes":[]}'

    patch <<'JSON'
{}
JSON
    expect_code 200 "empty PATCH is a no-op"
    rev_same "empty PATCH"

    patch <<'JSON'
{"revision":2}
JSON
    expect_code 200 "PATCH with only the current revision is a no-op"
    rev_same "PATCH with only current revision"

    echo "== set, clear, keep unsent values and cascading clears =="
    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]}}}}
JSON
    expect_code 200 "PATCH sets model, effort and modes on an existing slot"
    rev_inc "PATCH sets model, effort and modes"
    check "model, effort and modes stored while unsent agent/provider stay" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]} and .warnings == []'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"provider":"opencode-go","model":"glm-5.3","effort":"high","modes":["fast"]}}}}
JSON
    expect_code 200 "PATCH changing model keeps values sent in the same request"
    rev_inc "PATCH changing model keeps sent values"
    check "values sent with a model change are kept" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"glm-5.3","effort":"high","modes":["fast"]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"model":"deepseek-v4.1-flash"}}}}
JSON
    expect_code 200 "PATCH changing model without effort/modes clears them"
    rev_inc "PATCH changing model clears effort and modes"
    check "model change clears unsent effort and modes" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":null,"modes":[]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"effort":"high","modes":["fast"]}}}}
JSON
    expect_code 200 "PATCH sets effort and modes without sending model"
    rev_inc "PATCH sets effort and modes"
    check "unsent model stays when effort and modes change" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"high","modes":["fast"]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"effort":null}}}}
JSON
    expect_code 200 "null clears effort"
    rev_inc "null clears effort"
    check "effort clear keeps model and modes" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":null,"modes":["fast"]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"modes":[]}}}}
JSON
    expect_code 200 "empty array clears modes"
    rev_inc "empty array clears modes"
    check "modes clear keeps model and effort" \
      '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":null,"modes":[]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"effort":"high","modes":["fast"]}}}}
JSON
    expect_code 200 "PATCH repopulates effort and modes for clearing tests"
    rev_inc "PATCH repopulates effort and modes"

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}
JSON
    expect_code 200 "PATCH changing agent selects favored provider"
    rev_inc "PATCH changing agent"
    check "agent change clears model, effort and modes" \
      '.stages.GRILL.primary == {"agent":"pi","provider":"openrouter","model":null,"effort":null,"modes":[]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"provider":"opencode-go","model":"glm-5.3","effort":"high","modes":["fast"]}}}}
JSON
    expect_code 200 "PATCH changing provider keeps values sent in the same request"
    rev_inc "PATCH changing provider keeps sent values"
    check "provider change with sent values keeps them" \
      '.stages.GRILL.primary == {"agent":"pi","provider":"opencode-go","model":"glm-5.3","effort":"high","modes":["fast"]}'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"provider":"openrouter"}}}}
JSON
    expect_code 200 "PATCH changing provider without values clears them"
    rev_inc "PATCH changing provider clears model, effort, modes"
    check "provider change clears unsent model, effort and modes" \
      '.stages.GRILL.primary == {"agent":"pi","provider":"openrouter","model":null,"effort":null,"modes":[]}'

    echo "== revision conflicts, no-op, shape validation and atomic refusal =="
    STALE=$((REV-1))
    BEFORE_409="$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")"
    patch <<JSON
{"revision":$STALE,"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}
JSON
    expect_code 409 "stale revision returns 409"
    if jq -e --argjson rev "$REV" '.revision == $rev and (.error | type == "string") and (has("field") | not)' "$HTTP_BODY" >/dev/null 2>&1; then
      ok "409 body carries current revision and error without field"
    else
      bad "409 body: $(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
    fi
    check "stale PATCH response has no stages payload" 'has("stages") | not'
    [ "$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")" = "$BEFORE_409" ] \
      && ok "stale PATCH 409 left the DB logically unchanged" \
      || bad "stale PATCH 409 changed DB state"
    get_settings
    check "stale PATCH changed nothing" \
      '.stages.GRILL.primary == {"agent":"pi","provider":"openrouter","model":null,"effort":null,"modes":[]} and .revision == '"$REV"''

    patch <<'JSON'
{"revision":"1"}
JSON
    expect_refused 422 revision "non-integer revision"

    patch <<'JSON'
{"bogus":true}
JSON
    expect_refused 422 bogus "unknown top-level field"

    printf '[]' > "$FIX/request.json"
    patch_file
    expect_refused 422 body "array body"

    patch <<'JSON'
{"stages":[]}
JSON
    expect_refused 422 stages "stages is not an object"

    patch <<'JSON'
{"stages":{"NO_SUCH_STAGE":{"primary":null}}}
JSON
    expect_refused 422 "stages.NO_SUCH_STAGE" "unknown stage"

    patch <<'JSON'
{"stages":{"GRILL":{"middle":null}}}
JSON
    expect_refused 422 "stages.GRILL.middle" "unknown slot position"

    patch <<'JSON'
{"stages":{"GRILL":{"primary":"not-an-object"}}}
JSON
    expect_refused 422 "stages.GRILL.primary" "slot value must be object or null"

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","provider":"opencode-go","nope":1}}}}
JSON
    expect_refused 422 "stages.GRILL.primary.nope" "unknown field in slot"

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"mystery-agent"}}}}
JSON
    expect_refused 422 "stages.GRILL.primary.provider" "unknown agent without provider"

    patch <<'JSON'
{"stages":{"GRILL":{"fallback_1":{"provider":"openai"}}}}
JSON
    expect_refused 422 "stages.GRILL.fallback_1.agent" "provider without agent on a new slot"

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"codex","provider":"openrouter"}}}}
JSON
    expect_refused 422 "stages.GRILL.primary.provider" "known provider unsupported by known agent"

    BEFORE_422="$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")"
    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode"}},"BABYSIT_PR":{"primary":{"agent":"codex","provider":"openrouter"}}}}
JSON
    expect_refused 422 "stages.BABYSIT_PR.primary.provider" "refused request is atomic"
    [ "$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")" = "$BEFORE_422" ] \
      && ok "refused 422 PATCH left the DB logically unchanged" \
      || bad "refused 422 PATCH changed DB state"
    get_settings
    check "atomic refusal left valid sibling slot unchanged" \
      '.stages.GRILL.primary == {"agent":"pi","provider":"openrouter","model":null,"effort":null,"modes":[]}
       and .stages.BABYSIT_PR.primary == null and .revision == '"$REV"''

    echo "== unknown agent and provider warnings persist and clear =="
    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"mystery-agent","provider":"openai"}}}}
JSON
    expect_code 200 "unknown agent with explicit provider saves"
    rev_inc "PATCH unknown agent"
    check "unknown agent warning shape and value" \
      '.stages.GRILL.primary == {"agent":"mystery-agent","provider":"openai","model":null,"effort":null,"modes":[]}
       and (.warnings | length) == 1
       and (.warnings[0] | keys | sort == ["field","message","position","stage","value"])
       and .warnings[0].stage == "GRILL" and .warnings[0].position == "primary"
       and .warnings[0].field == "agent" and .warnings[0].value == "mystery-agent"
       and (.warnings[0].message | type == "string" and length > 0)'

    get_settings
    check "GET /v1/settings keeps showing the persisted unknown agent warning" \
      '(.warnings | length) == 1 and .warnings[0].field == "agent" and .warnings[0].value == "mystery-agent"'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"model":"unlisted-model"}}}}
JSON
    expect_code 200 "model for unknown agent saves with warning"
    rev_inc "PATCH model for unknown agent"
    check "unknown agent and unverifiable model both warn" \
      '(.warnings | map(.field) | sort) == ["agent","model"] and (.warnings[] | select(.field == "model") | .value) == "unlisted-model"'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"codex","provider":"openai"}}}}
JSON
    expect_code 200 "changing to known agent clears agent and model warnings"
    rev_inc "PATCH known agent clears warnings"
    check "known agent/provider clears old warnings and model" \
      '.stages.GRILL.primary == {"agent":"codex","provider":"openai","model":null,"effort":null,"modes":[]} and (.warnings | map(select(.stage == "GRILL" and .position == "primary")) | length) == 0'

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"primary":{"agent":"opencode","provider":"mystery-provider"}}}}
JSON
    expect_code 200 "unknown provider saves with a warning"
    rev_inc "PATCH unknown provider"
    check "unknown provider warning stored" \
      '.stages.IMPLEMENT_SPEC.primary == {"agent":"opencode","provider":"mystery-provider","model":null,"effort":null,"modes":[]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "primary")) | length) == 1
       and (.warnings[] | select(.stage == "IMPLEMENT_SPEC" and .position == "primary") | .field) == "provider"
       and (.warnings[] | select(.stage == "IMPLEMENT_SPEC" and .position == "primary") | .value) == "mystery-provider"'

    get_settings
    check "GET /v1/settings keeps showing the persisted unknown provider warning" \
      '(.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "primary" and .field == "provider")) | length) == 1'

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"primary":{"provider":"opencode-go"}}}}
JSON
    expect_code 200 "changing unknown provider to a supported provider clears the warning"
    rev_inc "PATCH fixes provider"
    check "provider warning cleared when provider becomes known and supported" \
      '.stages.IMPLEMENT_SPEC.primary == {"agent":"opencode","provider":"opencode-go","model":null,"effort":null,"modes":[]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "primary")) | length) == 0'

    patch <<'JSON'
{"stages":{"GRILL":{"primary":null}}}
JSON
    expect_code 200 "null clears a whole slot"
    rev_inc "null clears slot"
    check "cleared slot is null" '.stages.GRILL.primary == null'
    patch <<'JSON'
{"stages":{"GRILL":{"primary":null}}}
JSON
    expect_code 200 "clearing an already null slot is a no-op"
    rev_same "clearing an already null slot"

    echo "== model validation: refresh once, known-bad refused, unverifiable warns =="
    : > "$FIX/stub-state/cli.log"
    get_settings
    check "settings before model tests still has expected warnings" \
      '(.stages.GRILL.primary == null) and (.stages.DEV_FLOW.primary.agent == "codex")'
    # The settings GET above does not load the catalog; prewarm options now.
    do_request GET /v1/options "$TOKEN"
    expect_code 200 "GET /v1/options prewarms agent lists"
    check "prewarmed opencode list uses the CLI fixture" \
      '.agents[] | select(.id == "opencode") | .providers[] | select(.id == "opencode-go") | .source == "agent-cli"'
    OC_BASE="$(cli_count opencode)"
    MD_BASE="$(wc -l < "$FIX/modelsdev-requests.log" | tr -d ' ')"

    printf 'opencode-go/fresh-model\n' >> "$FIX/stub-state/opencode.models"
    patch <<'JSON'
{"stages":{"CODE_REVIEW_LOOP":{"primary":{"agent":"opencode","model":"fresh-model"}}}}
JSON
    expect_code 200 "new model in refreshed agent list is accepted"
    rev_inc "PATCH fresh model after refresh"
    check "fresh model saved with favored provider and no warnings" \
      '.stages.CODE_REVIEW_LOOP.primary == {"agent":"opencode","provider":"opencode-go","model":"fresh-model","effort":null,"modes":[]}
       and (.warnings | map(select(.stage == "CODE_REVIEW_LOOP" and .position == "primary")) | length) == 0'
    OC_NOW="$(cli_count opencode)"
    [ "$OC_NOW" = "$((OC_BASE+1))" ] && ok "model refusal check refreshed the agent list once" \
      || bad "opencode CLI count after fresh model was $OC_NOW (expected $((OC_BASE+1)))"
    MD_NOW="$(wc -l < "$FIX/modelsdev-requests.log" | tr -d ' ')"
    [ "$MD_NOW" = "$((MD_BASE+1))" ] && ok "model refresh ran one catalog refresh pass" \
      || bad "models.dev requests after refresh were $MD_NOW (expected $((MD_BASE+1)))"

    BEFORE_REFRESH_422="$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")"
    patch <<'JSON'
{"stages":{"CODE_REVIEW_LOOP":{"primary":{"model":"known-bad-model"}}}}
JSON
    expect_refused 422 "stages.CODE_REVIEW_LOOP.primary.model" "known-bad model refused after refresh"
    [ "$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")" = "$BEFORE_REFRESH_422" ] \
      && ok "refused model-refresh PATCH left DB and catalog_cache unchanged" \
      || bad "refused model-refresh PATCH changed DB state"
    get_settings
    check "known-bad model refusal changed nothing" \
      '.stages.CODE_REVIEW_LOOP.primary.model == "fresh-model" and .revision == '"$REV"''
    OC_NOW="$(cli_count opencode)"
    [ "$OC_NOW" = "$((OC_BASE+2))" ] && ok "known-bad model check refreshed the agent list once" \
      || bad "opencode CLI count after bad model was $OC_NOW (expected $((OC_BASE+2)))"

    OC_BEFORE_MULTI="$(cli_count opencode)"
    patch <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"opencode","model":"bad-a"}},"BABYSIT_PR":{"primary":{"agent":"opencode","model":"bad-b"}}}}
JSON
    expect_refused 422 "stages.CREATE_PR.primary.model" "multiple bad models refused"
    OC_NOW="$(cli_count opencode)"
    [ "$OC_NOW" = "$((OC_BEFORE_MULTI+1))" ] && ok "one refresh covers all bad models in a request" \
      || bad "opencode CLI count after multiple bad models was $OC_NOW (expected $((OC_BEFORE_MULTI+1)))"
    get_settings
    check "multiple bad models changed neither slot" \
      '.stages.CREATE_PR.primary == null and .stages.BABYSIT_PR.primary == null and .revision == '"$REV"''

    patch <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"pi","model":"unlisted-model"}}}}
JSON
    expect_code 200 "unverifiable model with no agent list saves with a warning"
    rev_inc "PATCH unverifiable model"
    check "unverifiable model warning stored with no model refusal" \
      '.stages.CREATE_PR.primary == {"agent":"pi","provider":"openrouter","model":"unlisted-model","effort":null,"modes":[]}
       and (.warnings | map(select(.stage == "CREATE_PR" and .position == "primary")) | length) == 1
       and (.warnings[] | select(.stage == "CREATE_PR" and .position == "primary") | .field) == "model"
       and (.warnings[] | select(.stage == "CREATE_PR" and .position == "primary") | .value) == "unlisted-model"'

    patch <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"model":"vendor/model-a"}}}}
JSON
    expect_code 200 "model present in models.dev clears the model warning"
    rev_inc "PATCH verified models.dev model"
    check "verified model is saved without model warning" \
      '.stages.CREATE_PR.primary.model == "vendor/model-a"
       and (.warnings | map(select(.stage == "CREATE_PR" and .position == "primary")) | length) == 0'

    echo "== effort validation =="
    patch <<'JSON'
{"stages":{"BABYSIT_PR":{"primary":{"agent":"claude-code","effort":"ultra"}}}}
JSON
    expect_refused 422 "stages.BABYSIT_PR.primary.effort" "effort unsupported by agent refused"

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_1":{"agent":"pi","model":"vendor/model-a","effort":"max"}}}}
JSON
    expect_refused 422 "stages.IMPLEMENT_SPEC.fallback_1.effort" "effort unsupported by model refused"

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_1":{"agent":"opencode","model":"cli-only-model","effort":"high"}}}}
JSON
    expect_code 200 "effort with unknown model metadata saves with warning"
    rev_inc "PATCH unknown effort support"
    check "unknown effort support warning stored and model verified by CLI list" \
      '.stages.IMPLEMENT_SPEC.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":"cli-only-model","effort":"high","modes":[]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_1")) | length) == 1
       and (.warnings[] | select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_1") | .field) == "effort"
       and (.warnings[] | select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_1") | .value) == "high"'

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_2":{"agent":"opencode","effort":"high"}}}}
JSON
    expect_code 200 "known supported effort without model saves without warning"
    rev_inc "PATCH supported effort without model"
    check "no spurious effort warning for known supported agent/provider" \
      '.stages.IMPLEMENT_SPEC.fallback_2 == {"agent":"opencode","provider":"opencode-go","model":null,"effort":"high","modes":[]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_2")) | length) == 0'

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_2":{"provider":"mystery-provider","effort":"high"}}}}
JSON
    expect_code 200 "unknown provider with effort warns on provider and effort"
    rev_inc "PATCH unknown provider effort"
    check "unknown provider effort support warning alongside provider warning" \
      '.stages.IMPLEMENT_SPEC.fallback_2 == {"agent":"opencode","provider":"mystery-provider","model":null,"effort":"high","modes":[]}
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and .position == "fallback_2") | .field) | sort) == ["effort","provider"]'

    patch <<'JSON'
{"stages":{"IMPLEMENT_SPEC":{"fallback_1":null,"fallback_2":null}}}
JSON
    expect_code 200 "clearing slots removes their warnings"
    rev_inc "PATCH clears warning slots"
    check "slot clear drops warnings" \
      '.stages.IMPLEMENT_SPEC.fallback_1 == null and .stages.IMPLEMENT_SPEC.fallback_2 == null
       and (.warnings | map(select(.stage == "IMPLEMENT_SPEC" and (.position == "fallback_1" or .position == "fallback_2"))) | length) == 0'

    echo "== no-op keeps revision and warnings =="
    patch <<'JSON'
{"stages":{"CREATE_PR":{"primary":{"agent":"pi","provider":"openrouter","model":"vendor/model-a","effort":null,"modes":[]}}}}
JSON
    expect_code 200 "PATCH with unchanged slot values is a no-op"
    rev_same "PATCH with unchanged slot values"

    echo "== values the session env cannot carry are refused =="
    for kind in newline cr hash backslash; do
      "$NODE_BIN" -e '
        const kind = process.argv[1];
        const values = { newline: "bad\nmodel", cr: "bad\rmodel", hash: "bad#model", backslash: "bad\\" };
        process.stdout.write(JSON.stringify({ stages: { GRILL: { fallback_1: {
          agent: "opencode", provider: "opencode-go", model: values[kind],
        } } } }));
      ' "$kind" > "$FIX/request.json"
      patch_file
      expect_refused 422 "stages.GRILL.fallback_1.model" "unencodable $kind model refused"
    done

    "$NODE_BIN" -e '
      process.stdout.write(JSON.stringify({ stages: { GRILL: { fallback_1: {
        agent: "opencode", provider: "opencode-go", model: "m".repeat(8200),
      } } } }));
    ' > "$FIX/request.json"
    patch_file
    expect_refused 422 "stages.GRILL.fallback_1.model" "over-long published model line refused"

    patch <<'JSON'
{"stages":{"GRILL":{"fallback_1":{"agent":"opencode","provider":"opencode-go","model":"glm-5.3","modes":["fast#bad"]}}}}
JSON
    expect_refused 422 "stages.GRILL.fallback_1.modes" "unencodable mode value refused"

    get_settings
    check "unencodable value refusals changed nothing" \
      '.stages.GRILL.fallback_1 == null and .revision == '"$REV"'
       and (.warnings | map(select(.stage == "GRILL" and .position == "fallback_1")) | length) == 0'

    echo "== canonical effort values =="
    patch <<'JSON'
{"stages":{"BABYSIT_PR":{"fallback_1":{"agent":"opencode","provider":"opencode-go","model":"glm-5.3","effort":"HIGH"}}}}
JSON
    expect_code 200 "uppercase effort is accepted and canonicalized"
    rev_inc "PATCH uppercase effort"
    check "uppercase effort stored in canonical catalog form" \
      '.stages.BABYSIT_PR.fallback_1 == {"agent":"opencode","provider":"opencode-go","model":"glm-5.3","effort":"high","modes":[]}
       and (.warnings | map(select(.stage == "BABYSIT_PR" and .position == "fallback_1")) | length) == 0'
    grep -qxF -- 'DEV_ENV_EFFORT_FALLBACK_1_BABYSIT_PR=high' "$FIX/run/env" 2>/dev/null \
      && ok "uppercase effort is published in canonical form" \
      || bad "uppercase effort was not published as high: $(grep 'DEV_ENV_EFFORT' "$FIX/run/env" 2>/dev/null | tr '\n' ' ')"
    ! grep -qF -- 'HIGH' "$FIX/run/env" 2>/dev/null \
      && ! grep -qF -- 'HIGH' "$HTTP_BODY" 2>/dev/null \
      && ok "HIGH never appears in the API response or session env file" \
      || bad "uppercase HIGH leaked into the response or session env file"

    patch <<'JSON'
{"stages":{"BABYSIT_PR":{"fallback_1":{"effort":"HIGH"}}}}
JSON
    expect_code 200 "uppercase effort matching stored canonical value is a no-op"
    rev_same "PATCH uppercase no-op"

    patch <<'JSON'
{"stages":{"BABYSIT_PR":{"fallback_2":{"agent":"opencode","provider":"opencode-go","effort":"OFF"}}}}
JSON
    expect_code 200 "off on an agent without an alias is accepted"
    rev_inc "PATCH off without alias"
    check "off on opencode stored as none" \
      '.stages.BABYSIT_PR.fallback_2 == {"agent":"opencode","provider":"opencode-go","model":null,"effort":"none","modes":[]}'
    grep -qxF -- 'DEV_ENV_EFFORT_FALLBACK_2_BABYSIT_PR=none' "$FIX/run/env" 2>/dev/null \
      && ok "off on opencode publishes none" \
      || bad "off on opencode did not publish none"

    patch <<'JSON'
{"stages":{"CREATE_PR":{"fallback_1":{"agent":"pi","provider":"openrouter","model":"vendor/model-a","effort":"OFF"}}}}
JSON
    expect_code 200 "off alias on pi is accepted with its model"
    rev_inc "PATCH pi alias effort"
    check "pi alias effort stored as off" \
      '.stages.CREATE_PR.fallback_1 == {"agent":"pi","provider":"openrouter","model":"vendor/model-a","effort":"off","modes":[]}
       and (.warnings | map(select(.stage == "CREATE_PR" and .position == "fallback_1")) | length) == 0'
    grep -qxF -- 'DEV_ENV_EFFORT_FALLBACK_1_CREATE_PR=off' "$FIX/run/env" 2>/dev/null \
      && ok "pi alias effort publishes off" \
      || bad "pi alias effort did not publish off"
    do_request GET /v1/options "$TOKEN"
    if [ "$HTTP_CODE" = 200 ] && jq -e '
      (.agents[] | select(.id == "pi") | .providers[]
       | select(.id == "openrouter") | .models[]
       | select(.id == "vendor/model-a") | .efforts) == ["off","low","high"]
    ' "$FIX/http.body" >/dev/null 2>&1; then
      ok "pi options expose the off alias that settings and publication use"
    else
      bad "pi options alias mismatch: $(redact "$(head -c 400 "$FIX/http.body" 2>/dev/null)")"
    fi

    patch <<'JSON'
{"stages":{"CREATE_PR":{"fallback_1":{"effort":"NONE"}}}}
JSON
    expect_code 200 "canonical none on pi is accepted as its off alias"
    rev_same "PATCH pi none alias maps to off"

    BEFORE_EFFORT_REFUSAL_DB="$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")"
    BEFORE_EFFORT_REFUSAL_ENV="$(sha256sum "$FIX/run/env" | cut -d' ' -f1)"
    patch <<'JSON'
{"stages":{"DEV_FLOW":{"fallback_1":{"agent":"claude-code","effort":"ULTRA"}}}}
JSON
    expect_refused 422 "stages.DEV_FLOW.fallback_1.effort" "uppercase unsupported effort is refused naming the field"
    [ "$(db_refusal_digest "$ROOT1/.dev-server/api/settings.db")" = "$BEFORE_EFFORT_REFUSAL_DB" ] \
      && [ "$(sha256sum "$FIX/run/env" | cut -d' ' -f1)" = "$BEFORE_EFFORT_REFUSAL_ENV" ] \
      && ok "refused uppercase effort changed neither DB nor session env" \
      || bad "refused uppercase effort changed DB or session env"
    get_settings
    check "refused uppercase effort left revision and slot unchanged" \
      '.revision == '"$REV"' and .stages.DEV_FLOW.fallback_1 == null'

    patch <<'JSON'
{"stages":{"DEV_FLOW":{"fallback_1":{"agent":"opencode","provider":"opencode-go","effort":"   "}}}}
JSON
    expect_refused 422 "stages.DEV_FLOW.fallback_1.effort" "blank effort is refused naming the field"

    "$NODE_BIN" -e '
      process.stdout.write(JSON.stringify({ stages: { DEV_FLOW: { fallback_1: {
        agent: "opencode", provider: "opencode-go", effort: "high\n",
      } } } }));
    ' > "$FIX/request.json"
    patch_file
    expect_refused 422 "stages.DEV_FLOW.fallback_1.effort" "unencodable effort is refused before canonicalization"

    get_settings
    check "settings shape still includes keys and warning objects" \
      '(.keys | keys | sort == ["anthropic","copilot","nousresearch/portal","openai","opencode-go","openrouter","xai"])
       and ([.stages | keys[]] | sort == ["BABYSIT_PR","CODE_REVIEW_LOOP","CREATE_PR","DEV_FLOW","GRILL","IMPLEMENT_SPEC"])'

    ! grep -qF -- "$TOKEN" "$LOG1" && ok "API log carries no token" \
      || bad "API log leaked token"

    stop_api

    echo "== fresh database model refusal fetches the agent list once =="
    : > "$FIX/stub-state/cli.log"
    ROOT3="$FIX/vol3"
    LOG3="$FIX/api3.log"
    if start_api "$ROOT3" "$LOG3"; then
      COLD_BEFORE="$(db_refusal_digest "$ROOT3/.dev-server/api/settings.db")"
      patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","model":"cold-bad-model"}}}}
JSON
      expect_refused 422 "stages.GRILL.primary.model" "cold-cache known-bad model refused"
      COLD_CLI="$(cli_count opencode)"
      [ "$COLD_CLI" = 1 ] && ok "cold-cache model refusal fetched the agent list once" \
        || bad "cold-cache model refusal ran opencode CLI $COLD_CLI times (expected 1)"
      [ "$(db_refusal_digest "$ROOT3/.dev-server/api/settings.db")" = "$COLD_BEFORE" ] \
        && [ "$(db_cache_count "$ROOT3/.dev-server/api/settings.db")" = 0 ] \
        && ok "cold-cache refused PATCH left DB and catalog_cache unchanged" \
        || bad "cold-cache refused PATCH wrote DB or catalog_cache"
      get_settings
      check "cold-cache model refusal changed nothing" \
        '.stages.GRILL.primary == null and .revision == 0 and .warnings == []'
    fi
    stop_api

    echo "== stale agent-cli cache with failed refresh saves with warning =="
    rm -f "$FIX/stub-state/opencode.fail"
    : > "$FIX/stub-state/cli.log"
    ROOT4="$FIX/vol4"
    LOG4="$FIX/api4.log"
    if start_api "$ROOT4" "$LOG4"; then
      do_request GET /v1/options "$TOKEN"
      expect_code 200 "options prewarms the agent-cli list for stale-cache test"
      DB4="$ROOT4/.dev-server/api/settings.db"
      "$NODE_BIN" -e '
        const { DatabaseSync } = require("node:sqlite");
        const db = new DatabaseSync(process.argv[1]);
        db.exec("PRAGMA busy_timeout = 5000");
        db.prepare("UPDATE catalog_cache SET fetched_at=?").run("2020-01-01T00:00:00.000Z");
        db.close();
      ' "$DB4"
      : > "$FIX/stub-state/cli.log"
      cp "$FIX/modelsdev.json" "$FIX/modelsdev.json.full"
      "$NODE_BIN" -e '
        const fs = require("node:fs");
        const p = process.argv[1];
        const data = JSON.parse(fs.readFileSync(p, "utf8"));
        delete data["opencode-go"];
        fs.writeFileSync(p, JSON.stringify(data));
      ' "$FIX/modelsdev.json"
      : > "$FIX/stub-state/opencode.fail"
      patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","model":"stale-bad-model"}}}}
JSON
      expect_code 200 "stale-cache model with failed refresh saves with warning"
      check "stale-cache unverifiable model saved with warning" \
        '.stages.GRILL.primary == {"agent":"opencode","provider":"opencode-go","model":"stale-bad-model","effort":null,"modes":[]}
         and .revision == 1
         and (.warnings | map(select(.stage == "GRILL" and .position == "primary" and .field == "model" and .value == "stale-bad-model")) | length) == 1'
      STALE_CLI="$(cli_count opencode)"
      [ "$STALE_CLI" = 1 ] && ok "stale agent-cli cache with failed refresh invoked the CLI once" \
        || bad "stale agent-cli cache with failed refresh invoked CLI $STALE_CLI times (expected 1)"

      do_request GET /v1/options "$TOKEN"
      expect_code 200 "options with failed agent refresh is 200"
      if jq -e '
        .agents[] | select(.id == "opencode") | .providers[]
        | select(.id == "opencode-go")
        | .source == "agent-cli"
          and .date == "2020-01-01T00:00:00.000Z"
          and (.problem | test("opencode models --standalone exited with status 1"))
          and (.problem | test("models\\.dev has no provider data for opencode-go"))
          and (.models | map(.id) | index("cli-only-model") != null)
      ' "$HTTP_BODY" >/dev/null 2>&1; then
        ok "options serves cached list with source, date and problem when refresh fails"
      else
        bad "options failed-refresh list: $(redact "$(head -c 600 "$HTTP_BODY" 2>/dev/null)")"
      fi

      cp "$FIX/modelsdev.json.full" "$FIX/modelsdev.json"
      rm -f "$FIX/stub-state/opencode.fail"
      printf 'ok\n' > "$FIX/modelsdev-mode"
      : > "$FIX/stub-state/cli.log"
      BEFORE_STALE_422="$(db_refusal_digest "$DB4")"
      patch <<'JSON'
{"stages":{"GRILL":{"fallback_1":{"agent":"opencode","model":"current-bad-model"}}}}
JSON
      expect_refused 422 "stages.GRILL.fallback_1.model" "model missing from a successful current agent list is refused"
      STALE_422_CLI="$(cli_count opencode)"
      [ "$STALE_422_CLI" = 1 ] && ok "successful current agent list refreshed once before refusal" \
        || bad "successful current agent list ran opencode CLI $STALE_422_CLI times (expected 1)"
      [ "$(db_refusal_digest "$DB4")" = "$BEFORE_STALE_422" ] \
        && ok "stale-cache refusal left the DB and catalog cache unchanged" \
        || bad "stale-cache refusal changed the DB"
      get_settings
      check "stale-cache refusal changed nothing" \
        '.stages.GRILL.primary.model == "stale-bad-model" and .stages.GRILL.fallback_1 == null
         and .revision == 1
         and (.warnings | map(select(.stage == "GRILL" and .position == "primary" and .field == "model")) | length) == 1'
    fi
    stop_api

    echo "== stale provider cache applies CLI refresh obtained by another provider of the same agent =="
    cp "$FIX/stub-state/opencode.models" "$FIX/opencode.models.full"
    rm -f "$FIX/stub-state/opencode.fail"
    : > "$FIX/stub-state/cli.log"
    ROOT5="$FIX/vol5"
    LOG5="$FIX/api5.log"
    if start_api "$ROOT5" "$LOG5"; then
      do_request GET /v1/options "$TOKEN"
      expect_code 200 "options prewarms opencode provider lists for cross-provider refresh test"
      DB5="$ROOT5/.dev-server/api/settings.db"
      "$NODE_BIN" -e '
        const { DatabaseSync } = require("node:sqlite");
        const db = new DatabaseSync(process.argv[1]);
        db.exec("PRAGMA busy_timeout = 5000");
        db.prepare("UPDATE catalog_cache SET fetched_at=? WHERE cache_key=?").run(
          "2020-01-01T00:00:00.000Z", "list:opencode:opencode-go"
        );
        db.close();
      ' "$DB5"
      : > "$FIX/stub-state/cli.log"
      printf 'openrouter/anthropic/new-router-model\n' >> "$FIX/stub-state/opencode.models"
      patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","provider":"openrouter","model":"anthropic/new-router-model"}}}}
JSON
      expect_code 200 "new model in refreshed CLI list accepted for a fresh-cached sibling provider"
      check "new openrouter model saved without model warning" \
        '.stages.GRILL.primary == {"agent":"opencode","provider":"openrouter","model":"anthropic/new-router-model","effort":null,"modes":[]}
         and (.warnings | map(select(.stage == "GRILL" and .position == "primary" and .field == "model")) | length) == 0'
      CROSS_CLI="$(cli_count opencode)"
      [ "$CROSS_CLI" = 1 ] && ok "cross-provider model refresh invoked the opencode CLI once" \
        || bad "cross-provider model refresh ran opencode CLI $CROSS_CLI times (expected 1)"
    fi
    stop_api

    echo "== stale provider cache with failed CLI refresh saves fresh-cached provider model with warning =="
    : > "$FIX/stub-state/cli.log"
    ROOT6="$FIX/vol6"
    LOG6="$FIX/api6.log"
    if start_api "$ROOT6" "$LOG6"; then
      do_request GET /v1/options "$TOKEN"
      expect_code 200 "options prewarms opencode provider lists for failed cross-provider refresh test"
      DB6="$ROOT6/.dev-server/api/settings.db"
      "$NODE_BIN" -e '
        const { DatabaseSync } = require("node:sqlite");
        const db = new DatabaseSync(process.argv[1]);
        db.exec("PRAGMA busy_timeout = 5000");
        db.prepare("UPDATE catalog_cache SET fetched_at=? WHERE cache_key=?").run(
          "2020-01-01T00:00:00.000Z", "list:opencode:opencode-go"
        );
        db.close();
      ' "$DB6"
      : > "$FIX/stub-state/cli.log"
      : > "$FIX/stub-state/opencode.fail"
      patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"opencode","provider":"openrouter","model":"anthropic/unverified-router-model"}}}}
JSON
      expect_code 200 "failed sibling-provider CLI refresh saves fresh-cached model with warning"
      check "fresh-cached openrouter model with failed CLI refresh saves warning, not refusal" \
        '.stages.GRILL.primary == {"agent":"opencode","provider":"openrouter","model":"anthropic/unverified-router-model","effort":null,"modes":[]}
         and (.warnings | map(select(.stage == "GRILL" and .position == "primary" and .field == "model" and .value == "anthropic/unverified-router-model")) | length) == 1'
      FAIL_CLI="$(cli_count opencode)"
      [ "$FAIL_CLI" = 1 ] && ok "failed cross-provider model refresh invoked the opencode CLI once" \
        || bad "failed cross-provider model refresh ran opencode CLI $FAIL_CLI times (expected 1)"
    fi
    stop_api
    rm -f "$FIX/stub-state/opencode.fail"
    cp "$FIX/opencode.models.full" "$FIX/stub-state/opencode.models"

    echo "== models.dev unavailable and no agent list still saves with warning =="
    printf 'fail\n' > "$FIX/modelsdev-mode"
    ROOT2="$FIX/vol2"
    LOG2="$FIX/api2.log"
    if start_api "$ROOT2" "$LOG2"; then
      patch <<'JSON'
{"stages":{"GRILL":{"primary":{"agent":"pi","model":"anything"}}}}
JSON
      expect_code 200 "unreachable models.dev with no agent list saves"
      rev_is 1 "unreachable models.dev save increments revision"
      check "unverifiable model warning returned when models.dev is unreachable" \
        '.stages.GRILL.primary == {"agent":"pi","provider":"openrouter","model":"anything","effort":null,"modes":[]}
         and (.warnings | map(select(.stage == "GRILL" and .position == "primary" and .field == "model")) | length) == 1
         and (.warnings[] | select(.field == "model") | .value) == "anything"'
      get_settings
      check "GET /v1/settings keeps the unreachable-model warning" \
        '(.warnings | map(select(.field == "model")) | length) == 1'
    fi
  fi
else
  bad "fixture models.dev server did not start"
fi

echo "== concurrent partial PATCHes keep unsent fields =="
cat > "$FIX/concurrency.mjs" <<'NODE'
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

let patchMod;
let catalogLists;
let storage;
let settingsMod;
try {
  patchMod = await import(pathToFileURL(path.join(dir, 'docker/settings-api/patch.mjs')).href);
  catalogLists = await import(pathToFileURL(path.join(dir, 'docker/settings-api/catalog-lists.mjs')).href);
  storage = await import(pathToFileURL(path.join(dir, 'docker/settings-api/storage.mjs')).href);
  settingsMod = await import(pathToFileURL(path.join(dir, 'docker/settings-api/settings.mjs')).href);
} catch (err) {
  console.log(`FAIL: patch concurrency imports - ${String(err.message).split('\n')[0]}`);
  process.exit(1);
}

const fixture = JSON.parse(fs.readFileSync(path.join(fix, 'modelsdev.json'), 'utf8'));
const now = new Date('2026-12-24T12:00:00.000Z');

await check('PATCH transaction boundary stays internal', () => {
  assert.equal(Object.hasOwn(patchMod, 'commitPatch'), false);
  assert.equal(typeof patchMod.patchSettings, 'function');
});
const cleanBin = path.join(fix, 'cleanbin-477');
fs.mkdirSync(cleanBin, { recursive: true });

await check('catalog session refresh retry reads committed rows through a fresh overlay', async () => {
  const { db, root } = freshDb('session-overlay');
  try {
    const staleAt = '2020-01-01T00:00:00.000Z';
    db.prepare(
      `INSERT INTO catalog_cache(cache_key, source, fetched_at, payload, problem)
       VALUES ('list:codex:openai', 'models.dev', ?, ?, NULL)`
    ).run(staleAt, JSON.stringify({ models: [{ id: 'committed-model' }] }));
    const session = catalogLists.createCatalogSession(db);
    assert.ok(Array.isArray(session.cacheOps));
    assert.ok(session.cliResolvedProviders instanceof Set);
    const env = envFor(root);
    const first = await session.loadCatalog({
      env,
      now,
      fetchFn: async () => ({ ok: true, status: 200, json: async () => fixture }),
    });
    const firstCodex = first.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.ok(firstCodex.models.some((model) => model.id === 'gpt-fixture'));
    const committed = db
      .prepare("SELECT payload FROM catalog_cache WHERE cache_key = 'list:codex:openai'")
      .get();
    assert.match(committed.payload, /committed-model/, 'first pass persisted before commit');
    assert.ok(session.cacheOps.length > 0);

    const second = await session.loadCatalog({
      env,
      now,
      refresh: true,
      fetchFn: async () => {
        throw new Error('refresh offline');
      },
    });
    const secondCodex = second.agents.find((agent) => agent.id === 'codex').providers[0];
    assert.deepEqual(secondCodex.models.map((model) => model.id), ['committed-model']);
    assert.equal(secondCodex.date, staleAt);
    assert.match(secondCodex.problem, /models\.dev unreachable: refresh offline/);
    assert.equal(Object.hasOwn(session, 'cache'), false, 'session exposes its cache overlay');
    assert.equal(Object.hasOwn(session, 'cliAttempts'), false, 'session exposes its CLI attempts');
  } finally {
    db.close();
  }
});

function freshDb(name) {
  const root = path.join(fix, 'unit-477', name);
  fs.rmSync(root, { recursive: true, force: true });
  const opened = storage.openSettingsDb({ volumeRoot: root, env: {} });
  assert.equal(opened.ok, true, 'db open failed');
  return { db: opened.db, root };
}

function envFor(root) {
  return {
    PATH: cleanBin,
    DEVSERVER_HOME: root,
    HOME: path.join(fix, 'unit-477-home'),
    SETTINGS_API_MODELS_DEV_URL: 'http://fixture.invalid/api.json',
  };
}

function seedSlot(db, { effort = null, modes = [] } = {}) {
  db.prepare(
    `INSERT INTO slots(stage, position, agent, provider, model, effort, modes)
     VALUES ('GRILL', 'primary', 'opencode', 'opencode-go', 'deepseek-v4.1-flash', ?, ?)`
  ).run(effort, JSON.stringify(modes));
}

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(predicate, timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await delay(1);
  }
  throw new Error('timed out waiting for condition');
}

function gatedFetch() {
  const pending = [];
  let calls = 0;
  let releasedAll = false;
  const fetchFn = () => new Promise((resolve) => {
    calls += 1;
    const entry = {
      resolve: () => resolve({ ok: true, status: 200, json: async () => fixture }),
    };
    if (releasedAll) entry.resolve();
    else pending.push(entry);
  });
  return {
    fetchFn,
    get calls() {
      return calls;
    },
    releaseOne(index) {
      const entry = pending[index];
      if (!entry) return;
      pending[index] = null;
      entry.resolve();
    },
    releaseAll() {
      releasedAll = true;
      for (const entry of pending) {
        if (entry) entry.resolve();
      }
      pending.length = 0;
    },
  };
}

async function startPair(db, env, gate, firstBody, secondBody) {
  const first = patchMod.patchSettings({ db, env, body: firstBody, now, fetchFn: gate.fetchFn });
  await waitFor(() => gate.calls >= 1);
  const second = patchMod.patchSettings({ db, env, body: secondBody, now, fetchFn: gate.fetchFn });
  return { first, second };
}

await check('concurrent partial PATCHes without revision keep both fields', async () => {
  const { db, root } = freshDb('merge');
  try {
    seedSlot(db);
    const env = envFor(root);
    const gate = gatedFetch();
    const { first, second } = await startPair(
      db,
      env,
      gate,
      { stages: { GRILL: { primary: { effort: 'high' } } } },
      { stages: { GRILL: { primary: { modes: ['fast'] } } } }
    );
    gate.releaseAll();
    const [firstResult, secondResult] = await Promise.all([first, second]);
    assert.equal(firstResult.status, 200, 'first PATCH status');
    assert.equal(secondResult.status, 200, 'second PATCH status');
    const settings = settingsMod.getSettings(db);
    assert.deepEqual(
      settings.stages.GRILL.primary,
      {
        agent: 'opencode',
        provider: 'opencode-go',
        model: 'deepseek-v4.1-flash',
        effort: 'high',
        modes: ['fast'],
      },
      `final slot lost a concurrent update: ${JSON.stringify(settings.stages.GRILL.primary)}`
    );
    assert.equal(settings.revision, 2);
    assert.deepEqual(settings.warnings, []);
    const noop = await patchMod.patchSettings({
      db,
      env,
      body: {
        revision: settings.revision,
        stages: { GRILL: { primary: { effort: 'high', modes: ['fast'] } } },
      },
      now,
      fetchFn: async () => {
        throw new Error('no-op must not load the catalog');
      },
    });
    assert.equal(noop.status, 200);
    assert.equal(noop.body.revision, 2, 'no-op keeps revision');
  } finally {
    db.close();
  }
});

await check('concurrent clear and field change keep both', async () => {
  const { db, root } = freshDb('clear');
  try {
    seedSlot(db, { effort: 'high', modes: [] });
    const env = envFor(root);
    const gate = gatedFetch();
    const { first, second } = await startPair(
      db,
      env,
      gate,
      { stages: { GRILL: { primary: { effort: null } } } },
      { stages: { GRILL: { primary: { modes: ['fast'] } } } }
    );
    gate.releaseAll();
    const [clearResult, changeResult] = await Promise.all([first, second]);
    assert.equal(clearResult.status, 200, 'clear PATCH status');
    assert.equal(changeResult.status, 200, 'change PATCH status');
    const settings = settingsMod.getSettings(db);
    assert.deepEqual(
      settings.stages.GRILL.primary,
      {
        agent: 'opencode',
        provider: 'opencode-go',
        model: 'deepseek-v4.1-flash',
        effort: null,
        modes: ['fast'],
      },
      `final slot lost the concurrent clear/change: ${JSON.stringify(settings.stages.GRILL.primary)}`
    );
    assert.equal(settings.revision, 2);
    assert.deepEqual(settings.warnings, []);
  } finally {
    db.close();
  }
});

await check('a refused concurrent PATCH changes nothing', async () => {
  const { db, root } = freshDb('refused');
  try {
    seedSlot(db);
    const env = envFor(root);
    const gate = gatedFetch();
    const { first, second } = await startPair(
      db,
      env,
      gate,
      { stages: { GRILL: { primary: { effort: 'high' } } } },
      {
        stages: {
          GRILL: { primary: { modes: ['fast'] } },
          DEV_FLOW: { primary: { agent: 'codex', provider: 'openrouter' } },
        },
      }
    );
    gate.releaseAll();
    const [validResult, refusedResult] = await Promise.all([first, second]);
    assert.equal(validResult.status, 200, 'valid PATCH status');
    assert.equal(refusedResult.status, 422, 'refused PATCH status');
    assert.equal(refusedResult.body.field, 'stages.DEV_FLOW.primary.provider');
    const settings = settingsMod.getSettings(db);
    assert.deepEqual(
      settings.stages.GRILL.primary,
      {
        agent: 'opencode',
        provider: 'opencode-go',
        model: 'deepseek-v4.1-flash',
        effort: 'high',
        modes: [],
      },
      `refused request changed or overwrote a field: ${JSON.stringify(settings.stages.GRILL.primary)}`
    );
    assert.equal(settings.stages.DEV_FLOW.primary, null, 'refused slot change must not be saved');
    assert.equal(settings.revision, 1);
    assert.deepEqual(settings.warnings, []);
  } finally {
    db.close();
  }
});

await check('a stale explicit revision answers 409 with the current revision', async () => {
  const { db, root } = freshDb('stale');
  try {
    seedSlot(db);
    const env = envFor(root);
    const gate = gatedFetch();
    const { first, second } = await startPair(
      db,
      env,
      gate,
      { stages: { GRILL: { primary: { effort: 'high' } } } },
      { revision: 0, stages: { GRILL: { primary: { modes: ['fast'] } } } }
    );
    gate.releaseOne(0);
    const firstResult = await first;
    assert.equal(firstResult.status, 200, 'first PATCH status');
    gate.releaseAll();
    const secondResult = await second;
    assert.equal(secondResult.status, 409, 'stale revision status');
    assert.equal(secondResult.body.revision, 1, '409 reports current revision');
    assert.equal(Object.hasOwn(secondResult.body, 'field'), false, '409 body has no field key');
    const settings = settingsMod.getSettings(db);
    assert.deepEqual(settings.stages.GRILL.primary, {
      agent: 'opencode',
      provider: 'opencode-go',
      model: 'deepseek-v4.1-flash',
      effort: 'high',
      modes: [],
    });
    assert.equal(settings.revision, 1);
  } finally {
    db.close();
  }
});

await check('PATCH queues are scoped per database', async () => {
  const a = freshDb('queue-a');
  const b = freshDb('queue-b');
  try {
    seedSlot(a.db);
    seedSlot(b.db);
    const gateA = gatedFetch();
    const gateB = gatedFetch();
    const first = patchMod.patchSettings({
      db: a.db,
      env: envFor(a.root),
      body: { stages: { GRILL: { primary: { effort: 'high' } } } },
      now,
      fetchFn: gateA.fetchFn,
    });
    await waitFor(() => gateA.calls >= 1);
    const second = patchMod.patchSettings({
      db: b.db,
      env: envFor(b.root),
      body: { stages: { GRILL: { primary: { effort: 'low' } } } },
      now,
      fetchFn: gateB.fetchFn,
    });
    let secondReachedFetch = true;
    try {
      await waitFor(() => gateB.calls >= 1, 500);
    } catch {
      secondReachedFetch = false;
    }
    gateA.releaseAll();
    gateB.releaseAll();
    const [firstResult, secondResult] = await Promise.all([first, second]);
    assert.equal(firstResult.status, 200, 'first database PATCH status');
    assert.equal(secondResult.status, 200, 'second database PATCH status');
    assert.equal(secondReachedFetch, true, 'second database PATCH waited behind the first database queue');
    assert.equal(settingsMod.getSettings(a.db).stages.GRILL.primary.effort, 'high');
    assert.equal(settingsMod.getSettings(b.db).stages.GRILL.primary.effort, 'low');
  } finally {
    a.db.close();
    b.db.close();
  }
});

process.exitCode = fail ? 1 : 0;
NODE
UNIT477_LOG="$FIX/unit477.log"
"$NODE_BIN" "$FIX/concurrency.mjs" "$DIR" "$FIX" >"$UNIT477_LOG" 2>&1
unit477_rc=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    *) redact "$line"; echo ;;
  esac
done < "$UNIT477_LOG"
if [ "$unit477_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT477_LOG"; then
  bad "concurrency unit test program exited $unit477_rc"
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
