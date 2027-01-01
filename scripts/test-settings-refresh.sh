#!/usr/bin/env bash
# test-settings-refresh.sh - background hc refresh after settings commits:
# clean env, coalescing, timeout/retry, restart recovery and status.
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
FIX="$(mktemp -d /tmp/test-settings-refresh.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"

# shellcheck disable=SC1091
. "$DIR/scripts/lib/cleanup-recorded-pids.sh"
FAKE_CORE_PIDS="$FIX/fake-core.pids"
SPAWNED_CORE_PIDS="$FIX/spawned-core.pids"
ACTIVE_PID=""
settings_test_cleanup_hook() {
  local pid
  if [ -n "${ACTIVE_PID:-}" ] && kill -0 "$ACTIVE_PID" 2>/dev/null; then
    kill "$ACTIVE_PID" 2>/dev/null || true
    wait "$ACTIVE_PID" 2>/dev/null || true
  fi
  cleanup_recorded_pids "$FAKE_CORE_PIDS"
  cleanup_recorded_pids "$SPAWNED_CORE_PIDS"
  if [ -f "$FIX/control/hang.pid" ]; then
    pid="$(cat "$FIX/control/hang.pid" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  return 0
}
settings_test_cleanup_on_exit "$FIX"

# Isolate from host pins/credentials.
for _var in $(compgen -e); do
  case "$_var" in
    DEV_ENV_*|OPENROUTER_API_KEY|OPENCODE_API_KEY|OPENAI_API_KEY|XAI_API_KEY|\
    ANTHROPIC_API_KEY|COPILOT_GITHUB_TOKEN|OPENCODE_GO_API_KEY|GH_TOKEN|\
    GITHUB_TOKEN|GEMINI_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|COPILOT_PROVIDER_*|\
    COPILOT_MODEL|PI_*|DEVSERVER_*|SETTINGS_API_*|HC_REFRESH_LOCK_FILE|\
    SESSION_ENV_FILE|SESSION_ENV_STATE|DEV_ENV_SYNC_*|\
    DEV_ENV_HC_REFRESH_*|HC_RESUME_CORE_RUNNING|HC_RESUME_REFRESH_LOCK_LIB)
      unset "$_var" 2>/dev/null || true
      ;;
  esac
done

mkdir -p "$FIX/home" "$FIX/unit" "$FIX/cleanbin" "$FIX/bin" "$FIX/control"
export HOME="$FIX/home"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"

# Stub every agent binary so no test path runs a real agent CLI.
for _tool in opencode pi grok claude copilot hermes codex; do
  cat > "$FIX/cleanbin/$_tool" <<'SH'
#!/bin/sh
exit 1
SH
  chmod 755 "$FIX/cleanbin/$_tool"
done

TOKEN='tok-fixture-453-refresh'
OPENAI_KEY='sk-fixture453-openai'
GH_VALUE='gh-fixture453-token'
SENSITIVE+=("$TOKEN" "$OPENAI_KEY" "$GH_VALUE")

# Tiny models.dev fixture server: savable without network delays.
cat > "$FIX/modelsdev.mjs" <<'NODE'
import http from 'node:http';
const srv = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end('{}');
});
srv.listen(0, '127.0.0.1', () => console.log(srv.address().port));
NODE
"$NODE_BIN" "$FIX/modelsdev.mjs" > "$FIX/modelsdev.port" 2>"$FIX/modelsdev.log" &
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
MODELS_URL="http://127.0.0.1:$MODELS_PORT/api.json"

# hc stub. It records every call and the clean environment hc receives on
# restart. Control files under $FIX/control change its behavior per case.
cat > "$FIX/bin/hc" <<EOF
#!/usr/bin/env bash
set -u
CTRL="$FIX/control"
printf '%s\n' "\$*" >> "\$CTRL/calls.log"
case "\${1:-}" in
  server)
    case "\${2:-}" in
      restart)
        [ "\${3:-}" = --fresh ] || exit 3
        printf 'restart\n' >> "\$CTRL/restart.log"
        count=0
        [ -f "\$CTRL/restart.count" ] && count="\$(cat "\$CTRL/restart.count")"
        count=\$((count + 1))
        printf '%s\n' "\$count" > "\$CTRL/restart.count"
        if [ -e "\$CTRL/hang" ]; then
          printf '%s\n' "\$\$" > "\$CTRL/hang.pid"
          sleep 300
          exit 0
        fi
        if [ -e "\$CTRL/fail" ]; then
          exit 1
        fi
        env > "\$CTRL/restart-env.\$count"
        for name in DEV_ENV_AGENT_GRILL DEV_ENV_PROVIDER_GRILL DEV_ENV_MODEL_GRILL OPENAI_API_KEY; do
          val="\$(printenv "\$name" 2>/dev/null || true)"
          printf '%s=%s\n' "\$name" "\$val"
        done > "\$CTRL/snapshot.\$count"
        if [ -e "\$CTRL/mismatch-env" ]; then
          printf 'DEV_ENV_AGENT_GRILL=stale\n' > "$FIX/control/hc.env"
        elif [ -e "\$CTRL/no-verify-env" ]; then
          rm -f "$FIX/control/hc.env"
        else
          cp "\$CTRL/restart-env.\$count" "$FIX/control/hc.env"
        fi
        if [ -e "\$CTRL/spawn-core" ]; then
          ( sleep 300 ) </dev/null >/dev/null 2>&1 &
          printf '%s\n' "\$!" >> "$FIX/spawned-core.pids"
        fi
        printf '{"pid":424242}\n'
        exit 0
        ;;
      status)
        [ "\${3:-}" = --json ] || exit 3
        printf '{"pid":424242}\n'
        exit 0
        ;;
    esac
    exit 3
    ;;
esac
exit 0
EOF
chmod 755 "$FIX/bin/hc"

CURRENT_ROOT=""
CURRENT_ENV_FILE=""
CURRENT_STATE_FILE=""
CURRENT_STATUS_FILE=""
CURRENT_LOCK_FILE=""
ACTIVE_PORT=""
HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
HTTP_TIME_MS=""

control_clear() {
  rm -rf "$FIX/control"
  mkdir -p "$FIX/control"
  : > "$FIX/control/calls.log"
}

control_set() { # <name>
  : > "$FIX/control/$1"
}
control_unset() { rm -f "$FIX/control/$1"; }
restart_count() { cat "$FIX/control/restart.count" 2>/dev/null || echo 0; }
restart_calls() {
  if [ -f "$FIX/control/restart.log" ]; then
    wc -l < "$FIX/control/restart.log" | tr -d ' '
  else
    printf '0'
  fi
}
snapshot_count_with() { # <exact line>
  ls "$FIX/control"/snapshot.* >/dev/null 2>&1 || { printf '0'; return; }
  grep -l -xF -- "$1" "$FIX/control"/snapshot.* 2>/dev/null | wc -l | tr -d ' '
}
last_snapshot_has() { # <exact line>
  local last
  last="$(ls "$FIX/control"/snapshot.* 2>/dev/null | sort -V | tail -1)"
  [ -n "$last" ] && grep -qxF -- "$1" "$last"
}

stop_api() { settings_api_stop ACTIVE_PID ACTIVE_PORT; }

start_api() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  stop_api
  CURRENT_ROOT="$root"
  CURRENT_ENV_FILE="$root/run/env"
  CURRENT_STATE_FILE="$root/run/dev-env-state.json"
  CURRENT_STATUS_FILE="$root/run/settings-api-status.json"
  CURRENT_LOCK_FILE="$root/run/hc-refresh-v2.lock"
  mkdir -p "$root/volume" "$root/run"
  settings_api_start ACTIVE_PID ACTIVE_PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    DEVSERVER_USER=dev \
    DEVSERVER_API_TOKEN="$TOKEN" \
    SETTINGS_API_HC_TIMEOUT_MS=1500 \
    SETTINGS_API_HC_RETRY_MS=100 \
    GH_TOKEN="$GH_VALUE" \
    PATH="$FIX/cleanbin:/usr/local/bin:/usr/bin:/bin" \
    "$@" \
    -- \
    --volume-root "$root/volume" \
    --version-file "$FIX/version" \
    --status-file "$CURRENT_STATUS_FILE" \
    --session-env-file "$CURRENT_ENV_FILE" \
    --session-env-state "$CURRENT_STATE_FILE" \
    --hc-refresh-lock-file "$CURRENT_LOCK_FILE" \
    --read-token-mirror-file "$FIX/api-read-token" \
    --entrypoint "$DIR/entrypoint.sh" \
    --models-dev-url "$MODELS_URL" \
    --cli-timeout-ms 200 \
    --models-dev-timeout-ms 200 \
    --test-harness --hc-binary "$FIX/bin/hc" \
    --verify-env-file "$FIX/control/hc.env" \
    --verify-status-json '{"pid":424242}'
}

do_request() { # <method> <path> <auth-or-dash> [body-file]
  local method="$1" path="$2" auth="$3" bodyfile="${4:-}"
  local -a args=(-sS -o "$HTTP_BODY" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$bodyfile" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$bodyfile")
  fi
  local start_ns end_ns
  start_ns="$(date +%s%N)"
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${ACTIVE_PORT}${path}" 2>/dev/null || true)"
  end_ns="$(date +%s%N)"
  HTTP_TIME_MS=$(( (end_ns - start_ns) / 1000000 ))
}

get_status() {
  curl -sS -H "Authorization: Bearer $TOKEN" \
    "http://127.0.0.1:${ACTIVE_PORT}/v1/status" 2>/dev/null || true
}

wait_status() { # <jq filter> [attempts]
  settings_api_wait_status "$ACTIVE_PORT" "$TOKEN" "$FIX/last-status.json" "$@"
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

patch_agent() { # <agent> <body-file>
  printf '{"stages":{"GRILL":{"primary":{"agent":"%s"}}}}' "$1" > "$2"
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

# ---- 1. PATCH triggers refresh, clean env, earlier core stays alive --------
echo "== PATCH triggers background refresh; clean env reaches hc; earlier core alive =="
control_clear
control_set spawn-core
sleep 300 &
FAKE_CORE_PID=$!
printf '%s\n' "$FAKE_CORE_PID" >> "$FAKE_CORE_PIDS"
ROOT1="$FIX/vol1"
if start_api "$ROOT1" "$FIX/api1.log"; then
  wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 100 \
    && ok "fresh status starts applied at revision 0" \
    || bad "fresh status: $(content_redacted "$FIX/last-status.json")"
  base_restarts="$(restart_count)"

  patch_agent opencode "$FIX/patch-opencode.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/patch-opencode.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "PATCH saving a slot succeeds" \
    || bad "PATCH code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$CURRENT_ENV_FILE" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=opencode-go' "$CURRENT_ENV_FILE" \
    && ok "PATCH rewrites the session env file before the response" \
    || bad "session env missing PATCH values"

  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 200 \
    && ok "background refresh verifies revision 1 and reports applied" \
    || bad "refresh did not apply revision 1: $(content_redacted "$FIX/last-status.json")"
  [ "$(db_meta "$ROOT1/volume/.dev-server/api/settings.db" hc_refresh_state)" = applied ] \
    && [ "$(db_meta "$ROOT1/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 1 ] \
    && [ "$(db_meta "$ROOT1/volume/.dev-server/api/settings.db" hc_refresh_reason)" = "" ] \
    && ok "DB meta persists applied state and refreshed revision 1" \
    || bad "DB meta hc fields wrong after rev1"
  jq -e '.hcRefresh.state == "applied" and .savedRevision == 1 and .publishedRevision == 1' \
    "$CURRENT_STATUS_FILE" >/dev/null 2>&1 \
    && ok "status file reports applied revision 1" \
    || bad "status file: $(content_redacted "$CURRENT_STATUS_FILE")"
  jq -e '.hcRefreshRevision == 1' "$CURRENT_STATE_FILE" >/dev/null 2>&1 \
    && ok "SESSION_ENV_STATE records hcRefreshRevision 1" \
    || bad "state file: $(cat "$CURRENT_STATE_FILE" 2>/dev/null)"

  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=opencode-go' "$FIX/control/hc.env" \
    && grep -qxF -- "GH_TOKEN=$GH_VALUE" "$FIX/control/hc.env" \
    && ok "hc refresh receives the session env values" \
    || bad "hc env missing session values: $(content_redacted "$FIX/control/hc.env")"
  grep -qxF -- "HOME=$ROOT1/volume" "$FIX/control/hc.env" \
    && grep -qxF -- 'USER=dev' "$FIX/control/hc.env" \
    && grep -qxF -- "PATH=$ROOT1/volume/.local/bin:/usr/local/bin:/usr/bin:/bin" "$FIX/control/hc.env" \
    && ok "hc clean env sets volume HOME, dev USER and volume-first PATH" \
    || bad "hc clean env identity wrong: $(content_redacted "$FIX/control/hc.env")"
  ! grep -q '^DEVSERVER_' "$FIX/control/hc.env" 2>/dev/null \
    && ! grep -qF -- "$TOKEN" "$FIX/control/hc.env" \
    && ok "hc clean env carries no DEVSERVER_* name or API token" \
    || bad "hc clean env leaked a DEVSERVER_* name or token"
  [ "$(restart_count)" = "$((base_restarts + 1))" ] \
    && ok "revision 1 restarted the hc core once" \
    || bad "revision 1 restarts=$(restart_count) base=$base_restarts"
  sleep 0.35
  [ "$(restart_count)" = "$((base_restarts + 1))" ] \
    && ok "verified revision 1 does not restart the core again" \
    || bad "revision 1 restarted again after verification ($(restart_count)) base=$base_restarts"
  kill -0 "$FAKE_CORE_PID" 2>/dev/null \
    && ok "earlier core process stays alive across the refresh" \
    || bad "earlier core process was killed by the refresh"

  # Provider key changes also schedule a background refresh.
  "$NODE_BIN" -e 'require("node:fs").writeFileSync(process.argv[1], JSON.stringify({ key: process.argv[2] }))' \
    "$FIX/key.json" "$OPENAI_KEY"
  do_request PUT /v1/keys/openai "$TOKEN" "$FIX/key.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "key PUT succeeds and bumps revision" \
    || bad "key PUT code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
  wait_status '.savedRevision == 2 and .publishedRevision == 2 and .hcRefresh.state == "applied"' 200 \
    && ok "key PUT refreshes hc and reports applied revision 2" \
    || bad "key PUT refresh: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY" "$FIX/control/hc.env" 2>/dev/null \
    && ok "hc refresh receives the provider key from the session env" \
    || bad "hc env missing provider key"
  sleep 0.25
  [ "$(restart_count)" = "$((base_restarts + 2))" ] \
    && ok "revision 2 restarted the core once" \
    || bad "revision 2 restarts=$(restart_count) base=$base_restarts"
  kill -0 "$FAKE_CORE_PID" 2>/dev/null \
    && ok "earlier core process still alive after the second refresh" \
    || bad "earlier core process died after second refresh"
  if HC_REFRESH_LOCK_FILE="$CURRENT_LOCK_FILE" bash -c '. "$1"; hc_refresh_lock_active' _ \
      "$DIR/docker/hc-refresh-lock.sh" >/dev/null 2>&1; then
    bad "refresh lock still held after the refresh"
  else
    ok "refresh lock is free after the refresh"
  fi
  lock_fds="$(ls -l "/proc/$FAKE_CORE_PID/fd" 2>/dev/null | grep -F -- "$CURRENT_LOCK_FILE" || true)"
  [ -z "$lock_fds" ] \
    && ok "living core process inherited no refresh lock descriptor" \
    || bad "core holds the refresh lock: $lock_fds"
  spawned_pid="$(tail -1 "$SPAWNED_CORE_PIDS" 2>/dev/null || true)"
  if [ -n "$spawned_pid" ] && kill -0 "$spawned_pid" 2>/dev/null; then
    ok "refreshed core stand-in lives after the refresh command exits"
  else
    bad "refreshed core stand-in did not survive (pid=${spawned_pid:-none})"
  fi
  spawned_fds="$(ls -l "/proc/$spawned_pid/fd" 2>/dev/null | grep -F -- "$CURRENT_LOCK_FILE" || true)"
  [ -n "$spawned_pid" ] && [ -z "$spawned_fds" ] \
    && ok "refreshed core stand-in holds no refresh lock descriptor" \
    || bad "refreshed core stand-in inherited the refresh lock: $spawned_fds"

  assert_no_secrets_in "status response carries no secret" "$FIX/last-status.json" \
    "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"
  assert_no_secrets_in "status file carries no secret" "$CURRENT_STATUS_FILE" \
    "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"
  assert_no_secrets_in "API log carries no secret" "$FIX/api1.log" \
    "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"
  assert_no_secrets_in "hc refresh env carries no API token" "$FIX/control/hc.env" "$TOKEN"

  # A new save after an applied refresh becomes pending until refreshed again.
  control_set hang
  patch_agent pi "$FIX/patch-pi.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/patch-pi.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 3' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "new save after applied succeeds" \
    || bad "new save after applied code=$HTTP_CODE"
  status_body="$(get_status)"
  printf '%s' "$status_body" | jq -e '
    .savedRevision == 3 and .publishedRevision == 3
    and .hcRefresh.state == "pending" and .hcRefresh.reason == null
  ' >/dev/null 2>&1 \
    && ok "new save reports pending until the hc refresh verifies it" \
    || bad "status after new save: $(redact "$status_body")"
  control_unset hang
  wait_status '.savedRevision == 3 and .publishedRevision == 3 and .hcRefresh.state == "applied"' 250 \
    && ok "pending refresh after the new save eventually applies" \
    || bad "new save refresh: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$FIX/control/hc.env" 2>/dev/null \
    && ok "latest save reaches the hc refresh env" \
    || bad "hc env missing latest agent pi"
fi
stop_api

# ---- 2. two quick saves coalesce, each revision restarts at most once -------
echo "== two quick saves coalesce to the latest revision =="
control_clear
ROOT2="$FIX/vol2"
if start_api "$ROOT2" "$FIX/api2.log"; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    && ok "second root starts applied at revision 0" \
    || bad "second root initial status"
  base_restarts="$(restart_count)"
  patch_agent opencode "$FIX/q1.json"
  patch_agent pi "$FIX/q2.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/q1.json"
  code1="$HTTP_CODE"; rev1="$(jq -r '.revision // empty' "$HTTP_BODY" 2>/dev/null || true)"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/q2.json"
  code2="$HTTP_CODE"; rev2="$(jq -r '.revision // empty' "$HTTP_BODY" 2>/dev/null || true)"
  [ "$code1" = 200 ] && [ "$code2" = 200 ] && [ "$rev1" = 1 ] && [ "$rev2" = 2 ] \
    && ok "two quick PATCH saves commit revisions 1 and 2" \
    || bad "quick saves code1=$code1 rev1=$rev1 code2=$code2 rev2=$rev2"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$CURRENT_ENV_FILE" 2>/dev/null \
    && ok "session env file ends at the latest save" \
    || bad "session env file not latest"
  wait_status '.savedRevision == 2 and .publishedRevision == 2 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
    && ok "latest revision 2 is applied after two quick saves" \
    || bad "quick saves final status: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$FIX/control/hc.env" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$FIX/control/hc.env" \
    && ok "hc refresh core env ends at the latest save" \
    || bad "hc env not latest after quick saves"
  last_snapshot_has 'DEV_ENV_AGENT_GRILL=pi' \
    && ok "last hc restart snapshot carries the latest revision" \
    || bad "last restart snapshot is stale"
  opencode_restarts="$(snapshot_count_with 'DEV_ENV_AGENT_GRILL=opencode')"
  pi_restarts="$(snapshot_count_with 'DEV_ENV_AGENT_GRILL=pi')"
  total_restarts="$(( $(restart_count) - base_restarts ))"
  [ "$opencode_restarts" -le 1 ] && [ "$pi_restarts" -le 1 ] && [ "$total_restarts" -ge 1 ] \
    && [ "$total_restarts" -le 2 ] \
    && ok "each revision restarted the core at most once (total=$total_restarts opencode=$opencode_restarts pi=$pi_restarts)" \
    || bad "per-revision restarts (total=$total_restarts opencode=$opencode_restarts pi=$pi_restarts base=$base_restarts)"
  sleep 0.35
  [ "$(restart_count)" = "$((base_restarts + total_restarts))" ] \
    && ok "no extra restart after coalescing settled" \
    || bad "restarts grew after settle ($(restart_count) != $((base_restarts + total_restarts)))"
  [ "$(db_meta "$ROOT2/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 2 ] \
    && ok "DB meta refreshed revision is the latest 2" \
    || bad "DB meta revision is $(db_meta "$ROOT2/volume/.dev-server/api/settings.db" hc_refresh_revision)"
fi
stop_api

# ---- 3. hanging hc stub times out; API still answers and saves --------------
echo "== hanging hc stub times out without blocking the API =="
control_clear
ROOT3="$FIX/vol3"
if start_api "$ROOT3" "$FIX/api3.log" SETTINGS_API_HC_TIMEOUT_MS=1000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "timed-out root initial status"
  control_set hang
  patch_agent opencode "$FIX/t1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/t1.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && [ "$HTTP_TIME_MS" -lt 900 ] \
    && ok "PATCH returns quickly while hc refresh is blocked (${HTTP_TIME_MS}ms)" \
    || bad "blocked PATCH code=$HTTP_CODE time=${HTTP_TIME_MS}ms"
  do_request GET /v1/settings "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1 and .stages.GRILL.primary.agent == "opencode"' "$HTTP_BODY" >/dev/null 2>&1 \
    && [ "$HTTP_TIME_MS" -lt 500 ] \
    && ok "API still answers reads while hc refresh is blocked (${HTTP_TIME_MS}ms)" \
    || bad "blocked GET code=$HTTP_CODE time=${HTTP_TIME_MS}ms"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$CURRENT_ENV_FILE" 2>/dev/null \
    && ok "blocked hc refresh does not stop the session env update" \
    || bad "session env missing blocked save"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("timed out"))' 150 \
    && ok "blocked refresh reports problem with a timeout reason" \
    || bad "blocked status: $(content_redacted "$FIX/last-status.json")"
  if [ -f "$FIX/control/hang.pid" ]; then
    hang_pid="$(cat "$FIX/control/hang.pid" 2>/dev/null || true)"
    for _ in $(seq 1 40); do
      [ -n "$hang_pid" ] && kill -0 "$hang_pid" 2>/dev/null || break
      sleep 0.05
    done
    if [ -n "$hang_pid" ] && kill -0 "$hang_pid" 2>/dev/null; then
      bad "timed-out hc child $hang_pid was not killed"
    else
      ok "timed-out hc child process was killed"
    fi
  else
    bad "hanging stub did not start"
  fi
  assert_no_secrets_in "problem status carries no secret" "$FIX/last-status.json" \
    "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"
  assert_no_secrets_in "problem status file carries no secret" "$CURRENT_STATUS_FILE" \
    "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"

  # A later save while the refresh is still blocked is accepted and saved.
  patch_agent pi "$FIX/t2.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/t2.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && [ "$HTTP_TIME_MS" -lt 900 ] \
    && ok "later save succeeds while hc refresh is blocked (${HTTP_TIME_MS}ms)" \
    || bad "blocked later PATCH code=$HTTP_CODE time=${HTTP_TIME_MS}ms"
  wait_status '.savedRevision == 2 and .publishedRevision == 2 and .hcRefresh.state == "problem"' 150 \
    && ok "later save still reports a problem while blocked" \
    || bad "blocked later status: $(content_redacted "$FIX/last-status.json")"
  control_unset hang
  wait_status '.savedRevision == 2 and .publishedRevision == 2 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
    && ok "unblocked retry eventually applies the latest revision" \
    || bad "unblocked status: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$FIX/control/hc.env" 2>/dev/null \
    && ok "unblocked refresh carries the latest env" \
    || bad "unblocked hc env missing latest save"
fi
stop_api

# ---- 4. failed refresh is retried and eventually applied --------------------
echo "== failed hc refresh retries and eventually applies =="
control_clear
ROOT4="$FIX/vol4"
if start_api "$ROOT4" "$FIX/api4.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "failed-refresh root initial status"
  control_clear
  control_set fail
  patch_agent opencode "$FIX/f1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/f1.json"
  [ "$HTTP_CODE" = 200 ] \
    && ok "PATCH succeeds with a failing hc stub" \
    || bad "failing stub PATCH code=$HTTP_CODE"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("restart"))' 150 \
    && ok "failed hc restart reports a problem naming the failure" \
    || bad "failed refresh status: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$CURRENT_ENV_FILE" 2>/dev/null \
    && ok "session env still published when hc refresh fails" \
    || bad "session env missing after failed refresh"
  do_request GET /v1/settings "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "API still answers while hc refresh retries" \
    || bad "API read during retry code=$HTTP_CODE"
  failed_calls="$(restart_calls)"
  [ "$failed_calls" -ge 1 ] \
    && ok "failed hc refresh was attempted" \
    || bad "no hc restart attempted"
  control_unset fail
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
    && ok "retry applies the revision after hc recovers" \
    || bad "retry status: $(content_redacted "$FIX/last-status.json")"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
    && ok "recovered hc env carries the saved value" \
    || bad "recovered hc env missing value"
  retries_after_apply="$(restart_count)"
  sleep 0.35
  [ "$(restart_count)" = "$retries_after_apply" ] \
    && ok "verified retry does not restart again" \
    || bad "restart repeated after retry success"
fi
stop_api

# ---- 5. unreadable core environ retries verification without restarting -----
echo "== unverified core retries verification without restarting same revision =="
control_clear
ROOT5="$FIX/vol5"
if start_api "$ROOT5" "$FIX/api5.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "unverified root initial status"
  base_restarts="$(restart_count)"
  control_set no-verify-env
  patch_agent opencode "$FIX/v1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/v1.json"
  [ "$HTTP_CODE" = 200 ] \
    && ok "PATCH succeeds with unreadable core environ" \
    || bad "unreadable-environ PATCH code=$HTTP_CODE"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("verif"))' 150 \
    && ok "unreadable core environ reports a problem" \
    || bad "unreadable environ status: $(content_redacted "$FIX/last-status.json")"
  [ "$(restart_count)" = "$((base_restarts + 1))" ] \
    && ok "unreadable environ restarted the core once" \
    || bad "unreadable environ restarts=$(restart_count) base=$base_restarts"
  [ "$(db_meta "$ROOT5/volume/.dev-server/api/settings.db" hc_restart_revision)" = 1 ] \
    && ok "DB meta records the successful restart revision 1" \
    || bad "DB meta restart revision is $(db_meta "$ROOT5/volume/.dev-server/api/settings.db" hc_restart_revision)"
  jq -e '.hcRestartRevision == 1' "$CURRENT_STATE_FILE" >/dev/null 2>&1 \
    && ok "state file records hcRestartRevision 1" \
    || bad "state file restart field: $(cat "$CURRENT_STATE_FILE" 2>/dev/null)"
  [ "$(db_meta "$ROOT5/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 0 ] \
    && ok "unverified core did not update refreshed revision" \
    || bad "refreshed revision updated before verification"
  # The environ becomes readable (same content as the session env file).
  cp "$CURRENT_ENV_FILE" "$FIX/control/hc.env"
  chmod 600 "$FIX/control/hc.env"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
    && ok "later verification succeeds and applies the revision" \
    || bad "verification retry status: $(content_redacted "$FIX/last-status.json")"
  [ "$(restart_count)" = "$((base_restarts + 1))" ] \
    && ok "verification retry did not restart the core again" \
    || bad "verification retry restarted the core ($(restart_count)) base=$base_restarts"
fi
stop_api

# ---- 6. API restart resumes a pending refresh --------------------------------
echo "== API restart resumes a pending hc refresh =="
control_clear
ROOT6="$FIX/vol6"
if start_api "$ROOT6" "$FIX/api6a.log" SETTINGS_API_HC_TIMEOUT_MS=5000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "restart root initial status"
  control_set hang
  patch_agent opencode "$FIX/r1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/r1.json"
  [ "$HTTP_CODE" = 200 ] \
    && ok "PATCH succeeds before the API restart" \
    || bad "pre-restart PATCH code=$HTTP_CODE"
  status_body="$(get_status)"
  printf '%s' "$status_body" | jq -e '
    .savedRevision == 1 and .publishedRevision == 1
    and .hcRefresh.state == "pending" and .hcRefresh.reason == null
  ' >/dev/null 2>&1 \
    && ok "pending state persists before the API restart" \
    || bad "pre-restart status: $(redact "$status_body")"
  # Refresh starts asynchronously after the response; wait for the stub pid
  # within less than the 5000 ms hc timeout before stopping the API.
  hang_pid=""
  for _ in $(seq 1 40); do
    hang_pid="$(cat "$FIX/control/hang.pid" 2>/dev/null || true)"
    [ -n "$hang_pid" ] && break
    sleep 0.1
  done
  stop_api
  if [ -n "$hang_pid" ]; then
    for _ in $(seq 1 60); do
      kill -0 "$hang_pid" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$hang_pid" 2>/dev/null; then
      bad "API stop did not end the in-flight hc child"
    else
      ok "API stop ends the in-flight hc child"
    fi
  else
    bad "API restart fixture did not start a hanging hc child"
  fi
  jq -e '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "pending"' \
    "$CURRENT_STATUS_FILE" >/dev/null 2>&1 \
    && ok "status file keeps pending state across API stop" \
    || bad "restart status file: $(content_redacted "$CURRENT_STATUS_FILE")"
  control_unset hang
  if start_api "$ROOT6" "$FIX/api6b.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
      && ok "restarted API resumes and applies the pending refresh" \
      || bad "restarted API status: $(content_redacted "$FIX/last-status.json")"
    grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
      && ok "resumed refresh carries the saved env" \
      || bad "resumed refresh hc env missing value"
  fi
fi
stop_api

# ---- 6b. failed first-boot import then API restart publishes and refreshes ---
echo "== API restart after failed import publishes and refreshes without PATCH =="
control_clear
ROOT_IMPORT="$FIX/vol-import-retry"
mkdir -p "$ROOT_IMPORT/volume" "$ROOT_IMPORT/run"
cat > "$FIX/import-retry-db.mjs" <<'NODE'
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
"$NODE_BIN" "$FIX/import-retry-db.mjs" "$DIR" "$ROOT_IMPORT/volume" create-failing \
  && ok "prepared existing DB whose first import fails before its marker" \
  || bad "could not prepare failed-import DB"
IMPORT_ENV=("DEV_ENV_PROVIDER=openai" "OPENAI_API_KEY=$OPENAI_KEY")
if start_api "$ROOT_IMPORT" "$FIX/api-import-a.log" "${IMPORT_ENV[@]}"; then
  wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    && ok "failed import API start leaves saved and published revision at 0" \
    || bad "failed import API status: $(content_redacted "$FIX/last-status.json")"
  import_base_restarts="$(restart_count)"
  [ "$(db_meta "$ROOT_IMPORT/volume/.dev-server/api/settings.db" imported)" = "" ] \
    && ok "failed import leaves no imported marker" \
    || bad "failed import committed marker"
  stop_api
  "$NODE_BIN" "$FIX/import-retry-db.mjs" "$DIR" "$ROOT_IMPORT/volume" drop-failing \
    && ok "dropped failing import trigger" \
    || bad "could not drop failing import trigger"
  if start_api "$ROOT_IMPORT" "$FIX/api-import-b.log" "${IMPORT_ENV[@]}"; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
      && ok "API restart after failed import publishes revision 1 and refreshes hc" \
      || bad "import restart status: $(content_redacted "$FIX/last-status.json")"
    grep -qxF -- 'DEV_ENV_AGENT_GRILL=codex' "$CURRENT_ENV_FILE" 2>/dev/null \
      && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openai' "$CURRENT_ENV_FILE" \
      && grep -qxF -- 'DEV_ENV_AGENT_BABYSIT_PR=codex' "$CURRENT_ENV_FILE" \
      && grep -qxF -- 'DEV_ENV_PROVIDER=openai' "$CURRENT_ENV_FILE" \
      && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY" "$CURRENT_ENV_FILE" \
      && grep -qxF -- "GH_TOKEN=$GH_VALUE" "$CURRENT_ENV_FILE" \
      && ok "imported slots, provider key and unmanaged deploy values are published" \
      || bad "import restart session env mismatch: $(content_redacted "$CURRENT_ENV_FILE")"
    [ "$(db_meta "$ROOT_IMPORT/volume/.dev-server/api/settings.db" revision)" = 1 ] \
      && [ "$(db_meta "$ROOT_IMPORT/volume/.dev-server/api/settings.db" published_revision)" = 1 ] \
      && ok "import restart records saved and published revision 1" \
      || bad "import restart revisions saved=$(db_meta "$ROOT_IMPORT/volume/.dev-server/api/settings.db" revision) published=$(db_meta "$ROOT_IMPORT/volume/.dev-server/api/settings.db" published_revision)"
    jq -e '.ok == true and .savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied"' "$CURRENT_STATUS_FILE" >/dev/null 2>&1 \
      && ok "import restart status file reports applied revision 1" \
      || bad "import restart status file: $(content_redacted "$CURRENT_STATUS_FILE")"
    grep -qxF -- 'DEV_ENV_AGENT_GRILL=codex' "$FIX/control/hc.env" 2>/dev/null \
      && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openai' "$FIX/control/hc.env" \
      && grep -qxF -- "OPENAI_API_KEY=$OPENAI_KEY" "$FIX/control/hc.env" \
      && ok "background hc refresh receives imported settings and key" \
      || bad "hc env missing imported values: $(content_redacted "$FIX/control/hc.env")"
    [ "$(restart_count)" = "$((import_base_restarts + 1))" ] \
      && ok "background hc refresh restarted the core once for revision 1" \
      || bad "import restart restart count=$(restart_count) base=$import_base_restarts"
  fi
fi
stop_api

# ---- 7. stale state file cannot mark a failed current verification applied --
echo "== stale state file cannot mark a failed current verification applied =="
control_clear
ROOT7="$FIX/vol7"
if start_api "$ROOT7" "$FIX/api7a.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "stale-state verify=2 root initial status"
  control_set fail
  patch_agent opencode "$FIX/s2-1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/s2-1.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "stale-state verify=2 setup PATCH commits revision 1" \
    || bad "stale-state verify=2 setup PATCH code=$HTTP_CODE"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("restart"))' 150 \
    && ok "failed setup refresh leaves revision 1 unrefreshed" \
    || bad "stale-state verify=2 setup status: $(content_redacted "$FIX/last-status.json")"
  stop_api
  # An earlier run verified revision 1 in the state file and the DB never
  # recorded it. The current run skips the restart and cannot read the core
  # environ (verify=2).
  printf '{"hcRefreshRevision":1,"hcRestartRevision":1}\n' > "$CURRENT_STATE_FILE"
  chmod 600 "$CURRENT_STATE_FILE"
  control_clear
  if start_api "$ROOT7" "$FIX/api7b.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("could not be verified"))' 150 \
      && ok "stale state does not mark an unverifiable current run applied" \
      || bad "stale-state verify=2 status: $(content_redacted "$FIX/last-status.json")"
    [ "$(db_meta "$ROOT7/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 0 ] \
      && ok "stale state does not advance the DB refreshed revision" \
      || bad "DB refreshed revision after verify=2 is $(db_meta "$ROOT7/volume/.dev-server/api/settings.db" hc_refresh_revision)"
    [ "$(restart_count)" = 0 ] \
      && ok "stale hcRestartRevision keeps the retry on verification only" \
      || bad "verify=2 retry restarted the core $(restart_count) times"
    cp "$CURRENT_ENV_FILE" "$FIX/control/hc.env"
    chmod 600 "$FIX/control/hc.env"
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
      && ok "retry after failed verification re-verifies and applies revision 1" \
      || bad "stale-state verify=2 recovery: $(content_redacted "$FIX/last-status.json")"
    [ "$(db_meta "$ROOT7/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 1 ] \
      && ok "recovered verification records refreshed revision 1" \
      || bad "recovered DB refreshed revision is $(db_meta "$ROOT7/volume/.dev-server/api/settings.db" hc_refresh_revision)"
    jq -e '.hcRefreshRevision == 1' "$CURRENT_STATE_FILE" >/dev/null 2>&1 \
      && ok "recovered state file records verified revision 1" \
      || bad "recovered state file: $(cat "$CURRENT_STATE_FILE" 2>/dev/null)"
  fi
fi
stop_api

control_clear
ROOT8="$FIX/vol8"
if start_api "$ROOT8" "$FIX/api8a.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    || bad "stale-state verify=1 root initial status"
  control_set fail
  patch_agent opencode "$FIX/s1-1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/s1-1.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "stale-state verify=1 setup PATCH commits revision 1" \
    || bad "stale-state verify=1 setup PATCH code=$HTTP_CODE"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("restart"))' 150 \
    && ok "verify=1 setup leaves revision 1 unrefreshed" \
    || bad "stale-state verify=1 setup status: $(content_redacted "$FIX/last-status.json")"
  stop_api
  # An earlier run verified revision 1 in the state file; the current run
  # writes a mismatching core environ (verify=1).
  printf '{"hcRefreshRevision":1}\n' > "$CURRENT_STATE_FILE"
  chmod 600 "$CURRENT_STATE_FILE"
  control_clear
  control_set mismatch-env
  if start_api "$ROOT8" "$FIX/api8b.log" SETTINGS_API_HC_TIMEOUT_MS=2000 SETTINGS_API_HC_RETRY_MS=100; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("mismatch"))' 150 \
      && ok "stale state does not mark a mismatched current run applied" \
      || bad "stale-state verify=1 status: $(content_redacted "$FIX/last-status.json")"
    [ "$(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 0 ] \
      && ok "stale state does not advance the DB refreshed revision on mismatch" \
      || bad "DB refreshed revision after verify=1 is $(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_refresh_revision)"
    sleep 0.6
    [ "$(restart_count)" = 1 ] \
      && ok "persistent verify=1 mismatch does not restart revision 1 again" \
      || bad "persistent verify=1 mismatch restarted the core $(restart_count) times (expected 1)"
    [ "$(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_restart_revision)" = 1 ] \
      && ok "DB keeps restart revision 1 across mismatch retries" \
      || bad "DB restart revision after verify=1 mismatch retries is $(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_restart_revision)"
    control_unset mismatch-env
    cp "$CURRENT_ENV_FILE" "$FIX/control/hc.env"
    chmod 600 "$FIX/control/hc.env"
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 250 \
      && ok "retry after mismatch recovery applies revision 1" \
      || bad "stale-state verify=1 recovery: $(content_redacted "$FIX/last-status.json")"
    [ "$(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_refresh_revision)" = 1 ] \
      && ok "mismatch recovery records refreshed revision 1" \
      || bad "mismatch recovery DB refreshed revision is $(db_meta "$ROOT8/volume/.dev-server/api/settings.db" hc_refresh_revision)"
    [ "$(restart_count)" = 1 ] \
      && ok "mismatch recovery verifies without restarting revision 1 again" \
      || bad "mismatch recovery restarted revision 1 ($(restart_count) times)"
  fi
fi
stop_api

# ---- 7c. applied refresh belongs to one container ---------------------------
echo "== applied refresh belongs to one container =="
control_clear
ROOT_C="$FIX/vol-percontainer"
if start_api "$ROOT_C" "$FIX/api-container-1.log"; then
  wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state == "applied"' 100 \
    && ok "per-container root starts applied at revision 0" \
    || bad "per-container root initial status: $(content_redacted "$FIX/last-status.json")"
  patch_agent opencode "$FIX/pc1.json"
  do_request PATCH /v1/settings "$TOKEN" "$FIX/pc1.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '.revision == 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "per-container setup PATCH commits revision 1" \
    || bad "per-container setup PATCH code=$HTTP_CODE"
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied"' 250 \
    && ok "per-container setup refresh applies revision 1" \
    || bad "per-container setup status: $(content_redacted "$FIX/last-status.json")"
  same_container_restarts="$(restart_count)"
  stop_api
  if start_api "$ROOT_C" "$FIX/api-container-2.log"; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied"' 100 \
      && ok "API restart in the same container stays applied with a matching core" \
      || bad "same-container restart status: $(content_redacted "$FIX/last-status.json")"
    sleep 0.25
    [ "$(restart_count)" = "$same_container_restarts" ] \
      && ok "API restart in the same container restarts nothing" \
      || bad "same-container restart restarted the core ($(restart_count) != $same_container_restarts)"
  fi
  stop_api
  # A plain docker restart keeps /run while the entrypoint clears the two hc
  # revisions, so the stored state no longer proves the core has the env.
  printf 'DEV_ENV_AGENT_GRILL=stale\n' > "$FIX/control/hc.env"
  if SESSION_ENV_STATE="$CURRENT_STATE_FILE" bash -c '. "$1"; session_env_clear_hc_revisions' _ \
      "$DIR/docker/session-env.sh"; then
    ok "entrypoint clear helper runs on the stored refresh state"
  else
    bad "entrypoint clear helper failed"
  fi
  jq -e '(has("hcRefreshRevision") | not) and (has("hcRestartRevision") | not)' \
    "$CURRENT_STATE_FILE" >/dev/null 2>&1 \
    && ok "docker restart clears both stored hc revisions before the API starts" \
    || bad "stored hc revisions remained: $(cat "$CURRENT_STATE_FILE" 2>/dev/null)"
  control_set hang
  before_docker_restart="$(restart_count)"
  if start_api "$ROOT_C" "$FIX/api-container-2b.log"; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' 100 \
      && ok "docker restart reports not applied before the new core is refreshed" \
      || bad "docker restart pre-refresh status: $(content_redacted "$FIX/last-status.json")"
    control_unset hang
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 300 \
      && ok "docker restart refreshes the new core and reports applied" \
      || bad "docker restart refresh status: $(content_redacted "$FIX/last-status.json")"
    after_docker_restart="$(restart_count)"
    [ "$after_docker_restart" -gt "$before_docker_restart" ] \
      && ok "docker restart refreshes the core despite the stored applied revision" \
      || bad "docker restart did not restart hc (before=$before_docker_restart after=$after_docker_restart)"
    stop_api
    if start_api "$ROOT_C" "$FIX/api-container-2c.log"; then
      wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied"' 100 \
        && ok "API process restart after docker restart stays applied" \
        || bad "post-docker-restart API restart status: $(content_redacted "$FIX/last-status.json")"
      sleep 0.25
      [ "$(restart_count)" = "$after_docker_restart" ] \
        && ok "API process restart after docker restart restarts nothing" \
        || bad "post-docker-restart API restart restarted hc ($(restart_count) != $after_docker_restart)"
    fi
  fi
  stop_api
  # A recreated container has a fresh /run while the volume keeps the applied DB.
  cp "$CURRENT_ENV_FILE" "$FIX/published-env-copy"
  rm -rf "$ROOT_C/run"
  mkdir -p "$ROOT_C/run"
  printf 'DEV_ENV_AGENT_GRILL=stale\n' > "$FIX/control/hc.env"
  control_set hang
  before_new="$(restart_count)"
  if start_api "$ROOT_C" "$FIX/api-container-3.log"; then
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' 100 \
      && ok "new container reports not applied before hc refresh verification" \
      || bad "new container status before refresh: $(content_redacted "$FIX/last-status.json")"
    control_unset hang
    wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 300 \
      && ok "new container API refreshes a mismatched core and reports applied" \
      || bad "new container refresh status: $(content_redacted "$FIX/last-status.json")"
    after_new="$(restart_count)"
    [ "$after_new" -gt "$before_new" ] \
      && ok "new container refreshes the core once its env does not match" \
      || bad "new container did not restart hc (before=$before_new after=$after_new)"
    grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
      && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=opencode-go' "$FIX/control/hc.env" \
      && ok "new container refresh puts the published session env into the core" \
      || bad "new container hc env missing published values: $(content_redacted "$FIX/control/hc.env")"
    jq -e '.hcRefreshRevision == 1' "$CURRENT_STATE_FILE" >/dev/null 2>&1 \
      && ok "new container state file records verified refresh revision 1" \
      || bad "new container state file: $(cat "$CURRENT_STATE_FILE" 2>/dev/null)"
    stop_api
    if start_api "$ROOT_C" "$FIX/api-container-4.log"; then
      wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied"' 100 \
        && ok "second API start in the new container stays applied" \
        || bad "new-container second API status: $(content_redacted "$FIX/last-status.json")"
      sleep 0.25
      [ "$(restart_count)" = "$after_new" ] \
        && ok "second API start in the same new container restarts nothing" \
        || bad "second new-container API start restarted the core ($(restart_count) != $after_new)"
      grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
        && ok "relaunched terminal env keeps published session variables" \
        || bad "published session env lost after second API start"
    fi
  fi
fi
stop_api

control_clear
ROOT_NC="$FIX/vol-percontainer-nocore"
mkdir -p "$ROOT_NC/volume" "$ROOT_NC/run"
cp -a "$ROOT_C/volume/." "$ROOT_NC/volume/"
rm -f "$FIX/control/hc.env"
control_set hang
before_nc="$(restart_count)"
start_api "$ROOT_NC" "$FIX/api-container-nocore.log"
nc_started=$?
if [ "$nc_started" -eq 0 ]; then
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state != "applied"' 100 \
    && ok "new container with no core reports not applied before refresh" \
    || bad "no-core new container status before refresh: $(content_redacted "$FIX/last-status.json")"
  control_unset hang
  wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 300 \
    && ok "new container with no core refreshes and reports applied" \
    || bad "no-core new container refresh status: $(content_redacted "$FIX/last-status.json")"
  after_nc="$(restart_count)"
  [ "$after_nc" -gt "$before_nc" ] \
    && ok "new container with no core restarts hc" \
    || bad "new container with no core did not restart hc (before=$before_nc after=$after_nc)"
  grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$FIX/control/hc.env" 2>/dev/null \
    && ok "no-core refresh carries the published session env" \
    || bad "no-core hc env missing published values: $(content_redacted "$FIX/control/hc.env")"
fi
stop_api

# ---- 8. driver result contract: verify only 0|1|2, no -1 ----------------------
echo "== driver verify result contract =="
DRV_FIX="$FIX/driver"
mkdir -p "$DRV_FIX/run" "$DRV_FIX/volume"
printf 'DEV_ENV_PROVIDER=openai\n' > "$DRV_FIX/run/env"
chmod 600 "$DRV_FIX/run/env"
cat > "$FIX/bin/hc-fail" <<'SH'
#!/bin/sh
exit 1
SH
chmod 755 "$FIX/bin/hc-fail"
run_refresh_driver() { # <hc-path-or-empty>
  env HOME="$FIX/home" DEVSERVER_HOME="$DRV_FIX/volume" DEVSERVER_USER=dev \
    SESSION_ENV_FILE="$DRV_FIX/run/env" \
    SESSION_ENV_STATE="$DRV_FIX/run/state.json" \
    HC_REFRESH_LOCK_FILE="$DRV_FIX/run/lock" \
    DEV_ENV_SYNC_TEST_HARNESS=1 DEV_ENV_SYNC_HC="$1" \
    PATH="$FIX/cleanbin:/usr/local/bin:/usr/bin:/bin" \
    bash "$DIR/docker/settings-api/hc-refresh-driver.sh" 1 "" 2>&1
}
drv_unavail="$(run_refresh_driver "")"
printf '%s\n' "$drv_unavail" | grep -q '^SETTINGS_HC_REFRESH restarted=0 verify=2 restart_rc=0 unavailable=1$' \
  && ok "driver unavailable hc reports verify=2 (no undocumented -1)" \
  || bad "driver unavailable result: $drv_unavail"
drv_fail="$(run_refresh_driver "$FIX/bin/hc-fail")"
printf '%s\n' "$drv_fail" | grep -q '^SETTINGS_HC_REFRESH restarted=0 verify=2 restart_rc=1 unavailable=0$' \
  && ok "driver failed restart reports verify=2 with restart_rc" \
  || bad "driver failed restart result: $drv_fail"
! printf '%s\n' "$drv_unavail$drv_fail" | grep -q 'verify=-1' \
  && ok "driver never emits verify=-1" \
  || bad "driver emitted verify=-1"

# ---- 8b. retry backoff caps at 30000 ms regardless of configured base ------
echo "== retry backoff caps at 30000 ms regardless of configured base =="
cat > "$FIX/retry-backoff-unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir] = process.argv.slice(2);
const refresh = await import(pathToFileURL(path.join(dir, 'docker/settings-api/refresh.mjs')).href);
assert.equal(refresh.DEFAULT_HC_RETRY_MS, 2000);
assert.equal(refresh.MAX_HC_RETRY_MS, 30000);
assert.equal(typeof refresh.retryDelayMs, 'function');
const delays = (baseMs, count) =>
  Array.from({ length: count }, (_, index) => refresh.retryDelayMs(index + 1, baseMs));
assert.deepEqual(delays(2000, 6), [2000, 4000, 8000, 16000, 30000, 30000]);
assert.deepEqual(delays(30000, 3), [30000, 30000, 30000]);
assert.deepEqual(delays(45000, 2), [30000, 30000]);
assert.deepEqual(delays(60000, 4), [30000, 30000, 30000, 30000]);
console.log('retry backoff unit ok');
NODE
if "$NODE_BIN" "$FIX/retry-backoff-unit.mjs" "$DIR" >"$FIX/retry-backoff-unit.log" 2>&1; then
  ok "retry backoff caps at 30000 ms for bases at, above and below the cap"
else
  bad "retry backoff clamp: $(grep -m1 -A8 -E 'AssertionError|Error' "$FIX/retry-backoff-unit.log" 2>/dev/null | tr '\n' ' ')"
fi

# ---- 8c. dead sync-loop helpers are gone ------------------------------------
echo "== dead hc refresh sync-loop helpers are gone =="
REFRESH_LIB="$DIR/docker/dev-env-hc-refresh.sh"
dead_defined=""
for fn in dev_env_hc_refresh_needed dev_env_hc_refresh_problem \
  dev_env_maybe_refresh_hc dev_env_maybe_refresh_hc_locked; do
  grep -qE "^$fn\(\) \{" "$REFRESH_LIB" && dead_defined="$dead_defined $fn"
done
[ -z "$dead_defined" ] \
  && ok "four obsolete hc refresh sync-loop helpers are removed" \
  || bad "obsolete hc refresh helpers still defined:$dead_defined"
dead_calls="$(grep -rnE --exclude=test-settings-refresh.sh \
  --exclude-dir=.git --exclude-dir=.scratch \
  '(^|[^A-Za-z0-9_])(dev_env_maybe_refresh_hc_locked|dev_env_maybe_refresh_hc|dev_env_hc_refresh_needed|dev_env_hc_refresh_problem)([^A-Za-z0-9_]|$)' \
  "$DIR/docker" "$DIR/scripts" "$DIR/entrypoint.sh" "$DIR/Dockerfile" 2>/dev/null || true)"
[ -z "$dead_calls" ] \
  && ok "no shell script or test calls the removed hc refresh helpers" \
  || bad "removed hc refresh helpers still referenced: $dead_calls"
live_missing=""
for fn in dev_env_hc_refresh_identity dev_env_hc_bin dev_env_hc_refresh_path \
  dev_env_hc_refresh_env_cmd dev_env_hc_refresh_env_pairs \
  dev_env_hc_verify_core dev_env_invoke_hc_refresh; do
  grep -qE "^$fn\(\) \{" "$REFRESH_LIB" || live_missing="$live_missing $fn"
done
[ -z "$live_missing" ] \
  && ok "shared hc refresh helpers used by the driver and revive remain" \
  || bad "shared hc refresh helpers missing:$live_missing"

# ---- 9. no secret in refresh status or logs across all roots -----------------
echo "== refresh status and logs never contain a secret =="
leaked=""
for f in "$FIX"/api*.log "$FIX"/vol*/run/settings-api-status.json; do
  [ -r "$f" ] || continue
  for secret in "$TOKEN" "$OPENAI_KEY" "$GH_VALUE"; do
    [ -n "$secret" ] || continue
    if grep -qF -- "$secret" "$f" 2>/dev/null; then
      leaked="$leaked $f"
    fi
  done
done
[ -z "$leaked" ] \
  && ok "no refresh response, status file or API log contains a secret" \
  || bad "secret leaked in$leaked"

# ---- 10. revision 0 verifies a new container's core --------------------------
echo "== revision 0 verifies or refreshes a new container's core =="
control_clear
control_set hang
ROOT_R0="$FIX/vol-rev0"
before_r0="$(restart_count)"
if start_api "$ROOT_R0" "$FIX/api-rev0-a.log" SETTINGS_API_HC_TIMEOUT_MS=200 SETTINGS_API_HC_RETRY_MS=100; then
  wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state != "applied"' 100 \
    && ok "revision 0 reports not applied before core verification" \
    || bad "revision 0 initial status: $(content_redacted "$FIX/last-status.json")"
  control_unset hang
  wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 300 \
    && ok "revision 0 refreshes the core and reports applied" \
    || bad "revision 0 refresh status: $(content_redacted "$FIX/last-status.json")"
  after_r0="$(restart_count)"
  [ "$after_r0" -gt "$before_r0" ] \
    && ok "revision 0 refreshed the unverified core" \
    || bad "revision 0 did not refresh the core (before=$before_r0 after=$after_r0)"
  stop_api
  if start_api "$ROOT_R0" "$FIX/api-rev0-b.log"; then
    wait_status '.savedRevision == 0 and .publishedRevision == 0 and .hcRefresh.state == "applied"' 100 \
      && ok "second API start in the same container stays applied at revision 0" \
      || bad "revision 0 second start status: $(content_redacted "$FIX/last-status.json")"
    sleep 0.25
    [ "$(restart_count)" = "$after_r0" ] \
      && ok "second API start with a matching core at revision 0 restarts nothing" \
      || bad "revision 0 second API start restarted the core ($(restart_count) != $after_r0)"
  fi
fi
stop_api

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
