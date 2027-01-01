#!/usr/bin/env bash
# test-settings-api-deploy-env.sh - internal settings API test seams are CLI
# flags only; deploy-env values for them are ignored.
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
FIX="$(mktemp -d /tmp/test-settings-api-deploy-env.XXXXXX)"
unset DEVSERVER_API_READ_TOKEN 2>/dev/null || true
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

NODE_BIN="$(command -v node)"
TOKEN='deploy-env-token-fixture-476'
GH_VALUE='gh-fixture-476-long-enough-to-exceed-poison-max-line'
KEY_FIXTURE='sk-fixture476-openai-key-long-enough'
SENSITIVE+=("$TOKEN" "$GH_VALUE" "$KEY_FIXTURE")

echo "== runtime env: internal seams dropped, SESSION_ENV_MAX_LINE deploy knob honored =="
cat > "$FIX/runtime-seams.mjs" <<'NODE'
import assert from 'node:assert/strict';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir] = process.argv.slice(2);
const runtime = await import(
  pathToFileURL(path.join(dir, 'docker/settings-api/runtime.mjs')).href
);
const seams = await import(
  pathToFileURL(path.join(dir, 'docker/settings-api/seams.mjs')).href
);
const newSeams = [
  'SESSION_ENV_HC_CORE_ENV_FILE',
  'SESSION_ENV_HC_PROC_ROOT',
  'HC_RESUME_CORE_RUNNING',
  'HC_RESUME_OUTLIVE',
  'DOCTOR_SWEEP_BUDGET',
  'TARGET_BIN_DIR',
  'env_source',
];
for (const key of newSeams) {
  assert.ok(seams.TEST_SEAM_ENV_KEYS.includes(key), `${key} missing from TEST_SEAM_ENV_KEYS`);
}
const poison = {};
for (const key of [...seams.TEST_SEAM_ENV_KEYS, ...newSeams]) poison[key] = 'poison-value';
const cliOptions = runtime.parseRuntimeOptions([
  '--volume-root', '/cli/volume',
  '--version-file', '/cli/version',
  '--session-env-file', '/cli/env',
  '--status-file', '/cli/status.json',
  '--max-line', '8191',
  '--toolchain-file', '/cli/toolchain',
]);
const out = runtime.buildRuntimeEnv(
  { ...poison, GH_TOKEN: 'gh-fixture-476', SESSION_ENV_MAX_LINE: '64' },
  cliOptions
);
for (const key of [...seams.TEST_SEAM_ENV_KEYS, ...newSeams]) {
  assert.notEqual(out[key], 'poison-value', `${key} survived the deploy env filter`);
}
assert.equal(out.GH_TOKEN, 'gh-fixture-476', 'unmanaged deploy value was dropped');
assert.equal(out.SESSION_ENV_MAX_LINE, '8191', 'CLI --max-line did not override deploy env');
assert.equal(out.DEV_SERVER_TOOLCHAIN, '/cli/toolchain', 'CLI --toolchain-file did not set the toolchain record');
const deployKnobOut = runtime.buildRuntimeEnv(
  { SESSION_ENV_MAX_LINE: '64', GH_TOKEN: 'gh-fixture-476', DEV_SERVER_TOOLCHAIN: '/poison/toolchain' },
  runtime.parseRuntimeOptions([])
);
assert.equal(deployKnobOut.SESSION_ENV_MAX_LINE, '64', 'deploy-env SESSION_ENV_MAX_LINE was dropped');
assert.equal(deployKnobOut.GH_TOKEN, 'gh-fixture-476', 'unmanaged deploy value was dropped');
assert.equal(deployKnobOut.DEV_SERVER_TOOLCHAIN, '/etc/dev-server-toolchain', 'deploy-env toolchain seam was not dropped');
NODE
RUNTIME_LOG="$FIX/runtime-seams.log"
"$NODE_BIN" "$FIX/runtime-seams.mjs" "$DIR" > "$RUNTIME_LOG" 2>&1
runtime_rc=$?
[ "$runtime_rc" -eq 0 ] \
  && ok "runtime env drops internal test seams and honors SESSION_ENV_MAX_LINE" \
  || bad "runtime env check failed: $(head -c 400 "$RUNTIME_LOG" 2>/dev/null)"

mkdir -p "$FIX/home" "$FIX/cleanbin" "$FIX/cli" "$FIX/evil" "$FIX/evil-fixtures" \
  "$FIX/vol-server" "$FIX/vol-publish" "$FIX/vol-supervisor"
export HOME="$FIX/home"
export PATH="$FIX/cleanbin:/usr/bin:/bin"
# Stub agent CLIs so catalog checks never run a real agent binary.
for tool in opencode pi grok claude copilot hermes codex; do
  printf '#!/bin/sh\nexit 1\n' > "$FIX/cleanbin/$tool"
  chmod 755 "$FIX/cleanbin/$tool"
done
printf '9.9.9-cli\n' > "$FIX/version"
printf '0.0.0-deploy-env\n' > "$FIX/evil-fixtures/version"
CLI_TOOLCHAIN="$FIX/cli/toolchain.env"
CLI_PONYTAIL='/opt/ponytail/.claude/skills/ponytail/SKILL.md'
printf '%s\n' 'PLAYWRIGHT_BROWSERS_PATH="/opt/ms-playwright"' \
  "PONYTAIL_SKILL_PATH=\"$CLI_PONYTAIL\"" > "$CLI_TOOLCHAIN"
printf '%s\n' 'PONYTAIL_SKILL_PATH="/deploy-env-poison/SKILL.md"' \
  > "$FIX/evil-fixtures/toolchain"
cat > "$FIX/entrypoint.sh" <<'SH'
#!/bin/sh
AGENT_ENV_VARS="GH_TOKEN PI_MODEL PONYTAIL_SKILL_PATH"
SH
cat > "$FIX/evil-fixtures/entrypoint.sh" <<'SH'
#!/bin/sh
AGENT_ENV_VARS="EVIL_ONLY"
SH
cat > "$FIX/hc-stub" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/hc-stub"

# models.dev fixture server for the CLI URL override.
"$NODE_BIN" "$DIR/scripts/lib/modelsdev-fixture.mjs" > "$FIX/modelsdev.port" 2>"$FIX/modelsdev.log" &
MODELS_PID=$!
settings_test_track_pid "$MODELS_PID"
MODELS_PORT=""
for _ in $(seq 1 100); do
  MODELS_PORT="$(cat "$FIX/modelsdev.port" 2>/dev/null || true)"
  [ -n "$MODELS_PORT" ] && break
  sleep 0.05
done
if [ -z "$MODELS_PORT" ]; then
  bad "models.dev fixture server did not start"
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi

# Poison every internal seam through the deploy environment. Tests pass the
# real scratch paths only as CLI flags.
deploy_env_poison() {
  printf '%s\n' \
    "DEVSERVER_HOME=$FIX/evil/volume" \
    "DEVSERVER_VERSION_FILE=$FIX/evil-fixtures/version" \
    "DEV_SERVER_TOOLCHAIN=$FIX/evil-fixtures/toolchain" \
    "SESSION_ENV_FILE=$FIX/evil/session-env" \
    "SESSION_ENV_STATE=$FIX/evil/session-state.json" \
    "HC_REFRESH_LOCK_FILE=$FIX/evil/hc-refresh-v2.lock" \
    "SETTINGS_API_ENTRYPOINT=$FIX/evil-fixtures/entrypoint.sh" \
    "SETTINGS_API_STATUS_FILE=$FIX/evil/status.json" \
    "SETTINGS_API_MODELS_DEV_URL=http://127.0.0.1:9/deploy-env.json" \
    "SETTINGS_API_CACHE_TTL_MS=1" \
    "SETTINGS_API_CLI_TIMEOUT_MS=1" \
    "SETTINGS_API_MODELS_DEV_TIMEOUT_MS=1" \
    "SETTINGS_API_SERVER=/no/such/server.mjs" \
    "SETTINGS_API_NODE=/no/such/node" \
    "SETTINGS_API_PID_FILE=$FIX/evil/settings-api.pid" \
    "SETTINGS_API_RESTART_DELAY=99" \
    "SESSION_ENV_HC_CORE_ENV_FILE=$FIX/evil-fixtures/core.env" \
    "SESSION_ENV_HC_PROC_ROOT=$FIX/evil/proc" \
    "HC_RESUME_CORE_RUNNING=1" \
    "HC_RESUME_OUTLIVE=1" \
    "HC_RESUME_RECORD_FILE=$FIX/evil/hc-resume.json" \
    "HC_RESUME_HC=$FIX/evil/hc" \
    "HC_RESUME_HOME=$FIX/evil/home" \
    "HC_RESUME_WATCHER_LIB=$FIX/evil/hc-resume-record.sh" \
    "DOCTOR_SWEEP_BUDGET=1" \
    "TARGET_BIN_DIR=$FIX/evil/bin" \
    "env_source=$FIX/evil/AGENTS.md" \
    "pg_bin=$FIX/evil/pg" \
    "skill_packs=$FIX/evil/skills" \
    "toolchain_file=$FIX/evil/toolchain"
}
DEPLOY_ENV_KNOB=("SESSION_ENV_MAX_LINE=8")
mapfile -t POISON < <(deploy_env_poison)

assert_no_evil_files() {
  local label="$1"
  if find "$FIX/evil" -mindepth 1 -type f | grep -q .; then
    bad "$label: deploy-env paths were written: $(find "$FIX/evil" -mindepth 1 -type f | tr '\n' ' ')"
  else
    ok "$label: deploy-env seam paths were never used"
  fi
}

# ---- 1. API process: CLI flags win, deploy env is ignored -------------------
echo "== API process: deploy env seam overrides are ignored =="
SERVER_LOG="$FIX/server.log"
env "${POISON[@]}" "${DEPLOY_ENV_KNOB[@]}" \
  DEVSERVER_API_TOKEN="$TOKEN" \
  GH_TOKEN="$GH_VALUE" \
  PI_MODEL=pi-fixture-476 \
  PONYTAIL_SKILL_PATH="$FIX/evil/deploy-SKILL.md" \
  DEV_ENV_AGENT_GRILL=opencode \
  DEV_ENV_PROVIDER_GRILL=opencode-go \
  OPENAI_API_KEY=sk-fixture476-imported \
  PATH="$FIX/cleanbin:/usr/bin:/bin" \
  "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
  --host 127.0.0.1 --port 0 \
  --volume-root "$FIX/vol-server" \
  --version-file "$FIX/version" \
  --entrypoint "$FIX/entrypoint.sh" \
  --session-env-file "$FIX/cli/server-env" \
  --session-env-state "$FIX/cli/server-state.json" \
  --hc-refresh-lock-file "$FIX/cli/server-refresh.lock" \
  --status-file "$FIX/cli/server-status.json" \
  --read-token-mirror-file "$FIX/cli/api-read-token" \
  --models-dev-url "http://127.0.0.1:$MODELS_PORT/api.json" \
  --cache-ttl-ms 60000 \
  --cli-timeout-ms 300 \
  --models-dev-timeout-ms 300 \
  --max-line 8191 \
  --toolchain-file "$CLI_TOOLCHAIN" \
  --test-harness --hc-binary "$FIX/hc-stub" \
  --verify-env-file "$FIX/cli/hc-verify.env" \
  >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
settings_test_track_pid "$SERVER_PID"
SERVER_PORT=""
for _ in $(seq 1 120); do
  SERVER_PORT="$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$SERVER_LOG" | tail -1)"
  [ -n "$SERVER_PORT" ] && break
  kill -0 "$SERVER_PID" 2>/dev/null || break
  sleep 0.05
done
if [ -z "$SERVER_PORT" ]; then
  bad "API did not start with CLI test flags: $(head -c 400 "$SERVER_LOG" 2>/dev/null)"
else
  ok "API starts with CLI test flags"
  status_json="$(curl -sS -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$SERVER_PORT/v1/status")"
  printf '%s' "$status_json" | jq -e '.ok == true and .version == "9.9.9-cli"' >/dev/null 2>&1 \
    && ok "API status uses the CLI version file, not the deploy-env one" \
    || bad "API status: $status_json"

  # PUT key triggers session env publish; poison max-line/paths must not apply.
  printf '{"key":"%s"}' "$KEY_FIXTURE" > "$FIX/key.json"
  code="$(curl -sS -o "$FIX/put.body" -w '%{http_code}' -X PUT \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    --data-binary @"$FIX/key.json" "http://127.0.0.1:$SERVER_PORT/v1/keys/openai")"
  [ "$code" = 200 ] \
    && ok "PUT key succeeds because CLI --max-line overrides deploy-env SESSION_ENV_MAX_LINE=8" \
    || bad "PUT key code=$code body=$(head -c 300 "$FIX/put.body" 2>/dev/null)"
  grep -qxF -- "GH_TOKEN=$GH_VALUE" "$FIX/cli/server-env" 2>/dev/null \
    && grep -qxF -- "OPENAI_API_KEY=$KEY_FIXTURE" "$FIX/cli/server-env" \
    && grep -qxF -- "PONYTAIL_SKILL_PATH=$CLI_PONYTAIL" "$FIX/cli/server-env" \
    && ! grep -qF -- 'deploy-SKILL.md' "$FIX/cli/server-env" \
    && ! grep -q '^EVIL_ONLY=' "$FIX/cli/server-env" \
    && ok "session env written to the CLI path from the CLI entrypoint with unmanaged GH_TOKEN and CLI toolchain record" \
    || bad "CLI session env missing expected values: $(head -c 400 "$FIX/cli/server-env" 2>/dev/null)"
  [ -f "$FIX/cli/server-status.json" ] \
    && jq -e '.ok == true and .version == "9.9.9-cli"' "$FIX/cli/server-status.json" >/dev/null 2>&1 \
    && ok "status file written at the CLI path with the CLI version" \
    || bad "CLI status file missing or wrong: $(head -c 300 "$FIX/cli/server-status.json" 2>/dev/null)"
  [ -f "$FIX/vol-server/.dev-server/api/settings.db" ] \
    && ok "settings DB lives at the CLI volume root" \
    || bad "settings DB missing at CLI volume root"
  [ ! -e "$FIX/evil/session-env" ] && [ ! -e "$FIX/evil/status.json" ] \
    && ok "no session env or status file at deploy-env paths" \
    || bad "deploy-env session env or status path was written"

  # options must fetch the CLI models.dev fixture URL, not the deploy env URL.
  code="$(curl -sS -o "$FIX/options.json" -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$SERVER_PORT/v1/options")"
  [ "$code" = 200 ] \
    && jq -e '[.agents[] | select(.id == "codex") | .providers[0].models[].id] == ["fixture-476-model"]' \
      "$FIX/options.json" >/dev/null 2>&1 \
    && ok "GET /v1/options uses the CLI models.dev URL, not the deploy-env URL" \
    || bad "options CLI URL check code=$code body=$(head -c 400 "$FIX/options.json" 2>/dev/null)"
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
fi
assert_no_evil_files "API process"

# ---- 2. boot writer: CLI flags win, deploy env is ignored -------------------
echo "== boot writer: deploy env seam overrides are ignored =="
env "${POISON[@]}" "${DEPLOY_ENV_KNOB[@]}" \
  DEVSERVER_API_TOKEN="$TOKEN" \
  GH_TOKEN="$GH_VALUE" \
  PI_MODEL=pi-fixture-476 \
  PONYTAIL_SKILL_PATH="$FIX/evil/deploy-SKILL.md" \
  DEV_ENV_AGENT_GRILL=opencode \
  DEV_ENV_PROVIDER_GRILL=opencode-go \
  OPENAI_API_KEY=sk-fixture476-imported \
  "$NODE_BIN" "$DIR/docker/settings-api/publish-env.mjs" \
  --volume-root "$FIX/vol-publish" \
  --version-file "$FIX/version" \
  --entrypoint "$FIX/entrypoint.sh" \
  --session-env-file "$FIX/cli/publish-env" \
  --status-file "$FIX/cli/publish-status.json" \
  --read-token-mirror-file "$FIX/cli/api-read-token" \
  --max-line 8191 \
  --toolchain-file "$CLI_TOOLCHAIN" \
  >"$FIX/publish.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] \
  && ok "boot writer exits 0 with CLI flags despite deploy-env overrides" \
  || bad "boot writer exit $rc: $(head -c 400 "$FIX/publish.log" 2>/dev/null)"
grep -qxF -- "GH_TOKEN=$GH_VALUE" "$FIX/cli/publish-env" 2>/dev/null \
  && grep -qxF -- 'PI_MODEL=pi-fixture-476' "$FIX/cli/publish-env" \
  && grep -qxF -- "PONYTAIL_SKILL_PATH=$CLI_PONYTAIL" "$FIX/cli/publish-env" \
  && ! grep -qF -- 'deploy-SKILL.md' "$FIX/cli/publish-env" \
  && ! grep -q '^EVIL_ONLY=' "$FIX/cli/publish-env" \
  && ok "boot writer uses the CLI entrypoint whitelist, toolchain record and CLI session env path" \
  || bad "CLI publish env mismatch: $(head -c 400 "$FIX/cli/publish-env" 2>/dev/null)"
[ -f "$FIX/cli/publish-status.json" ] \
  && jq -e '.ok == true and .version == "9.9.9-cli"' "$FIX/cli/publish-status.json" >/dev/null 2>&1 \
  && ok "boot writer writes the status file at the CLI path with the CLI version" \
  || bad "CLI publish status: $(head -c 300 "$FIX/cli/publish-status.json" 2>/dev/null)"
assert_no_evil_files "boot writer"

# A deploy env SESSION_ENV_MAX_LINE knob is not a test seam: without a CLI
# --max-line flag the boot writer must honor it.
echo "== boot writer honors deploy-env SESSION_ENV_MAX_LINE =="
KNOB_ENV="$FIX/cli/knob-env"
KNOB_STATUS="$FIX/cli/knob-status.json"
KNOB_LOG="$FIX/cli/knob.log"
env \
  SESSION_ENV_MAX_LINE=16 \
  GH_TOKEN=gh-ok \
  PI_MODEL=pi-value-too-long \
  "$NODE_BIN" "$DIR/docker/settings-api/publish-env.mjs" \
  --volume-root "$FIX/vol-knob" \
  --version-file "$FIX/version" \
  --entrypoint "$FIX/entrypoint.sh" \
  --session-env-file "$KNOB_ENV" \
  --status-file "$KNOB_STATUS" \
  --read-token-mirror-file "$FIX/cli/api-read-token" \
  --toolchain-file "$CLI_TOOLCHAIN" \
  >"$KNOB_LOG" 2>&1
rc=$?
[ "$rc" -eq 0 ] \
  && grep -qxF -- 'GH_TOKEN=gh-ok' "$KNOB_ENV" 2>/dev/null \
  && ! grep -q '^PI_MODEL=' "$KNOB_ENV" 2>/dev/null \
  && ! grep -q '^PONYTAIL_SKILL_PATH=' "$KNOB_ENV" 2>/dev/null \
  && ok "deploy-env SESSION_ENV_MAX_LINE=16 publishes only lines within the limit" \
  || bad "deploy-env SESSION_ENV_MAX_LINE check rc=$rc: $(head -c 300 "$KNOB_LOG" 2>/dev/null)"
assert_no_evil_files "boot writer deploy knob"

# ---- 3. supervisor: CLI flags win, deploy env is ignored --------------------
echo "== supervisor: deploy env seam overrides are ignored =="
SUP_PID_FILE="$FIX/cli/supervisor.pid"
SUP_LOG="$FIX/supervisor.log"
env "${POISON[@]}" "${DEPLOY_ENV_KNOB[@]}" \
  DEVSERVER_API_TOKEN="$TOKEN" \
  GH_TOKEN="$GH_VALUE" \
  PATH="$FIX/cleanbin:/usr/bin:/bin" \
  bash "$DIR/docker/settings-api-supervisor.sh" \
  --node "$NODE_BIN" \
  --server "$DIR/docker/settings-api/server.mjs" \
  --pid-file "$SUP_PID_FILE" \
  --restart-delay 0.2 \
  -- \
  --host 127.0.0.1 --port 0 \
  --volume-root "$FIX/vol-supervisor" \
  --version-file "$FIX/version" \
  --entrypoint "$FIX/entrypoint.sh" \
  --session-env-file "$FIX/cli/supervisor-env" \
  --session-env-state "$FIX/cli/supervisor-state.json" \
  --hc-refresh-lock-file "$FIX/cli/supervisor-refresh.lock" \
  --status-file "$FIX/cli/supervisor-status.json" \
  --read-token-mirror-file "$FIX/cli/api-read-token" \
  --toolchain-file "$CLI_TOOLCHAIN" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 200 \
  --models-dev-timeout-ms 200 \
  --test-harness --hc-binary "$FIX/hc-stub" \
  >"$SUP_LOG" 2>&1 &
SUP_PID=$!
settings_test_track_pid "$SUP_PID"
SUP_PORT=""
for _ in $(seq 1 120); do
  if [ -s "$SUP_PID_FILE" ]; then
    SUP_PORT="$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$SUP_LOG" | tail -1)"
    [ -n "$SUP_PORT" ] && break
  fi
  kill -0 "$SUP_PID" 2>/dev/null || break
  sleep 0.05
done
if [ -z "$SUP_PORT" ]; then
  bad "supervisor did not start the API with CLI flags: $(head -c 400 "$SUP_LOG" 2>/dev/null)"
else
  ok "supervisor starts the API with CLI flags despite deploy-env overrides"
  [ "$(stat -c '%a' "$SUP_PID_FILE" 2>/dev/null)" = 600 ] \
    && ok "supervisor writes the CLI pid file with mode 0600" \
    || bad "supervisor pid file mode is $(stat -c '%a' "$SUP_PID_FILE" 2>/dev/null)"
  code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$SUP_PORT/v1/status" 2>/dev/null || true)"
  [ "$code" = 200 ] \
    && ok "supervised API answers status" \
    || bad "supervised API status code=$code"
fi
kill "$SUP_PID" 2>/dev/null || true
wait "$SUP_PID" 2>/dev/null || true
assert_no_evil_files "supervisor"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
