#!/usr/bin/env bash
# settings-test-helpers.sh - shared helpers for the settings API shell tests:
# secret redaction, shared test digests, API fixture start/stop, HTTP requests
# and status wait. Source after defining ok/bad and DIR; tests add fake secrets
# to SENSITIVE before printing diagnostics.

# Every fake secret stays in this list and is redacted before diagnostics.
SENSITIVE=()

# Background processes tracked for cleanup on exit.
TRACKED_PIDS=()
settings_test_track_pid() {
  [ -n "${1:-}" ] && TRACKED_PIDS+=("$1")
}

# settings_test_cleanup <fixture-dir> - stop an optional test-defined
# settings_test_cleanup_hook, kill and reap tracked processes, then remove
# the fixture directory. settings_test_cleanup_on_exit installs it as the
# EXIT trap with the test's fixture path.
settings_test_cleanup() {
  local fix="${1:-${SETTINGS_TEST_FIXTURE:-${FIX:-}}}" pid
  if declare -F settings_test_cleanup_hook >/dev/null 2>&1; then
    settings_test_cleanup_hook
  fi
  for pid in "${TRACKED_PIDS[@]}"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  for pid in "${TRACKED_PIDS[@]}"; do
    [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
  done
  rm -rf "$fix"
}

settings_test_cleanup_on_exit() {
  SETTINGS_TEST_FIXTURE="${1:-${FIX:-}}"
  trap settings_test_cleanup EXIT
}

redact() {
  local text="$1" v
  for v in "${SENSITIVE[@]}"; do
    [ -n "$v" ] && text="${text//"$v"/[REDACTED]}"
  done
  printf '%s' "$text"
}
show_file_redacted() {
  [ -r "$1" ] || return 0
  redact "$(cat "$1")" >&2
}
content_redacted() {
  [ -r "$1" ] || return 0
  redact "$(cat "$1")"
}

# settings_api_stop <pid-var> <port-var>
settings_api_stop() {
  local pid_var="$1" port_var="$2" pid
  eval "pid=\${$pid_var:-}"
  if [ -n "$pid" ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  printf -v "$pid_var" '%s' ""
  printf -v "$port_var" '%s' ""
}

# settings_api_wait_listen <log> <pid> <port-var> [attempts]
settings_api_wait_listen() {
  local log="$1" pid="$2" port_var="$3" attempts="${4:-100}"
  local n=0 port=""
  while [ "$n" -lt "$attempts" ]; do
    kill -0 "$pid" 2>/dev/null || break
    port="$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$log" | tail -1)"
    [ -n "$port" ] && break
    sleep 0.1
    n=$((n+1))
  done
  [ -n "$port" ] || return 1
  printf -v "$port_var" '%s' "$port"
}

# settings_api_start <pid-var> <port-var> <log> <node> <server> [env assignment...] [-- server-arg...]
settings_api_start() {
  local pid_var="$1" port_var="$2" log="$3" node_bin="$4" server="$5"
  shift 5
  local -a env_args=() server_args=()
  local sep=0 arg
  for arg in "$@"; do
    if [ "$sep" -eq 1 ]; then
      server_args+=("$arg")
    elif [ "$arg" = "--" ]; then
      sep=1
    else
      env_args+=("$arg")
    fi
  done
  : > "$log"
  env "${env_args[@]}" "$node_bin" "$server" --host 127.0.0.1 --port 0 "${server_args[@]}" >"$log" 2>&1 &
  local pid=$!
  printf -v "$pid_var" '%s' "$pid"
  settings_test_track_pid "$pid"
  printf -v "$port_var" '%s' ""
  if ! settings_api_wait_listen "$log" "$pid" "$port_var"; then
    bad "settings API did not start listening ($log)"
    show_file_redacted "$log"
    settings_api_stop "$pid_var" "$port_var"
    return 1
  fi
}

# settings_api_start_fixture <pid-var> <port-var> <log> <node> <root>
#   <run-dir> <version-file> <entrypoint> <session-env-file> <mirror-file>
#   <hc-binary> [env assignment...] [-- server-arg...]
# Starts server.mjs with the flags shared by the settings shell tests; status,
# state and lock files live under <run-dir>.
settings_api_start_fixture() {
  local pid_var="$1" port_var="$2" log="$3" node_bin="$4" root="$5"
  local run_dir="$6" version_file="$7" entrypoint="$8" session_env_file="$9"
  local mirror_file="${10}" hc_binary="${11}"
  shift 11
  local -a env_args=() server_args=()
  local sep=0 arg
  for arg in "$@"; do
    if [ "$sep" -eq 1 ]; then
      server_args+=("$arg")
    elif [ "$arg" = "--" ]; then
      sep=1
    else
      env_args+=("$arg")
    fi
  done
  settings_api_start "$pid_var" "$port_var" "$log" "$node_bin" \
    "$DIR/docker/settings-api/server.mjs" \
    SETTINGS_API_HC_TIMEOUT_MS=500 SETTINGS_API_HC_RETRY_MS=60000 \
    "${env_args[@]}" \
    -- \
    --volume-root "$root" \
    --version-file "$version_file" \
    --entrypoint "$entrypoint" \
    --status-file "$run_dir/settings-api-status.json" \
    --session-env-file "$session_env_file" \
    --session-env-state "$run_dir/dev-env-state.json" \
    --hc-refresh-lock-file "$run_dir/hc-refresh-v2.lock" \
    --read-token-mirror-file "$mirror_file" \
    --test-harness --hc-binary "$hc_binary" \
    "${server_args[@]}"
}

# settings_api_http_request <body-file> <headers-file-or-dash> <method>
#   <path> <auth-or-dash> <body-literal-or-file-or-empty> [header...]
# Sends one request to 127.0.0.1:$PORT and sets HTTP_CODE.
settings_api_http_request() {
  local body_file="$1" headers_file="$2" method="$3" path="$4"
  local auth="$5" body="${6:-}"
  shift 6
  local -a args=(-sS -o "$body_file" -w '%{http_code}' -X "$method")
  if [ "$headers_file" != "-" ]; then
    args+=(-D "$headers_file")
  fi
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$body" ]; then
    if [ -f "$body" ]; then
      args+=(-H 'Content-Type: application/json' --data-binary "@$body")
    else
      args+=(-H 'Content-Type: application/json' --data-binary "$body")
    fi
  fi
  local h
  for h in "$@"; do args+=(-H "$h"); done
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
}

settings_api_body_size() { wc -c < "$1" | tr -d ' '; }

# settings_api_wait_status <port> <token> <out-file> <jq-filter> [attempts]
settings_api_wait_status() {
  local port="$1" token="$2" out="$3" filter="$4" attempts="${5:-200}"
  local i=0 body=""
  while [ "$i" -lt "$attempts" ]; do
    body="$(curl -sS -H "Authorization: Bearer $token" \
      "http://127.0.0.1:${port}/v1/status" 2>/dev/null || true)"
    if printf '%s' "$body" | jq -e "$filter" >/dev/null 2>&1; then
      printf '%s' "$body" > "$out"
      return 0
    fi
    sleep 0.05
    i=$((i+1))
  done
  printf '%s' "$body" > "$out"
  return 1
}

state_digest() { # <db-path>
  "$NODE_BIN" -e '
    const { DatabaseSync } = require("node:sqlite");
    const crypto = require("node:crypto");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    db.exec("PRAGMA busy_timeout = 5000");
    const state = {
      slots: db.prepare("SELECT stage,position,agent,provider,model,effort,modes FROM slots ORDER BY stage,position").all(),
      warnings: db.prepare("SELECT stage,position,field,value,message FROM warnings ORDER BY stage,position,field").all(),
      provider_keys: db.prepare("SELECT provider,key_value FROM provider_keys ORDER BY provider").all(),
      meta: db.prepare("SELECT key,value FROM meta ORDER BY key").all()
        .filter((row) => row.key === "revision" || row.key === "published_revision"),
    };
    db.close();
    process.stdout.write(crypto.createHash("sha256").update(JSON.stringify(state)).digest("hex"));
  ' "$1"
}
file_digest() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
no_secret_in() { # <label> <file> <secret...>
  local label="$1" file="$2" secret leaked=0
  shift 2
  for secret in "$@"; do
    [ -n "$secret" ] || continue
    grep -qF -- "$secret" "$file" 2>/dev/null && leaked=1
  done
  [ "$leaked" -eq 0 ] && ok "$label" || bad "$label"
}
