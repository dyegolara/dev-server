#!/usr/bin/env bash
# test-settings-api-docker.sh - settings API container contract:
# boot without a dashboard, base utilities on the built image (tmux on PATH
# for root and the container user, detached session on a throwaway socket),
# SSH login, every endpoint with/without the token, supervisor restart
# without closing SSH, settings/provider-key persistence across a container
# recreate with the same volume and old deploy env, compose pass-through of
# provider keys and DEV_ENV_* to first boot, and the corrupt database case.
#
# Throwaway containers from the local dev-server:<VERSION> image only. Without
# Docker or the image this SKIPs, except in CI where it fails: the criteria are
# proven there. SETTINGS_API_DOCKER_TEST_IMAGE names another image.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"

pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
finish() {
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  [ "$fail" -eq 0 ] && exit 0
  exit 1
}
unavailable() {
  if [ "${CI:-}" = true ]; then
    bad "settings-api-docker did not run: $1 (CI must run it)"
  else
    echo "SKIP: settings-api-docker did not run: $1"
    skip=$((skip+1))
  fi
  finish
}

command -v docker >/dev/null 2>&1 || unavailable "no docker"
docker info >/dev/null 2>&1 || unavailable "docker daemon unavailable"
command -v ssh >/dev/null 2>&1 || unavailable "no ssh client"
command -v ssh-keygen >/dev/null 2>&1 || unavailable "no ssh-keygen"
command -v python3 >/dev/null 2>&1 || unavailable "no python3"
command -v jq >/dev/null 2>&1 || unavailable "no jq"
IMG="${SETTINGS_API_DOCKER_TEST_IMAGE:-dev-server:$(cat "$DIR/VERSION")}"
docker image inspect "$IMG" >/dev/null 2>&1 || unavailable "no local image $IMG"

RUN_ID="$(date +%s)-$$"
C="devserver-settingsapi-test-$RUN_ID"
C_CORRUPT="devserver-settingsapi-corrupt-$RUN_ID"
C_COMPOSE="devserver-settingsapi-compose-$RUN_ID"
COMPOSE_PROJECT="devserver-settingsapi-compose-$RUN_ID"
COMPOSE_DIR=""
C_RECREATE="devserver-settingsapi-recreate-$RUN_ID"
C_CHAINS="devserver-settingsapi-chains-$RUN_ID"
CORRUPT_VOL="devserver-settingsapi-corrupt-vol-$RUN_ID"
RECREATE_VOL="devserver-settingsapi-recreate-vol-$RUN_ID"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/test-settings-api-docker.XXXXXX")"
API_TOKEN="settingsapi-token-fixture-454"
GH_VALUE="gh-fixture-454"
OPENAI_FIXTURE="sk-fixture-454-do-not-use"
IMPORTED_OPENAI_FIXTURE="sk-fixture-467-import-openai"
IMPORTED_OPENROUTER_FIXTURE="sk-fixture-467-import-openrouter"
API_OPENROUTER_FIXTURE="sk-fixture-467-api-openrouter"
API_ANTHROPIC_FIXTURE="sk-fixture-467-api-anthropic"
SSH_PID=""

cleanup() {
  if [ -n "$SSH_PID" ]; then
    kill "$SSH_PID" 2>/dev/null || true
    wait "$SSH_PID" 2>/dev/null || true
  fi
  if [ -n "$COMPOSE_DIR" ] && [ -f "$COMPOSE_DIR/docker-compose.yml" ]; then
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_DIR/docker-compose.yml" \
      -f "$COMPOSE_DIR/override.yml" down --remove-orphans >/dev/null 2>&1 || true
  fi
  docker rm -f "$C" "$C_CORRUPT" "$C_RECREATE" "$C_COMPOSE" "$C_CHAINS" >/dev/null 2>&1 || true
  docker volume rm "$CORRUPT_VOL" "$RECREATE_VOL" >/dev/null 2>&1 || true
  if [ -n "$COMPOSE_DIR" ] && [ -d "$WORK/compose-volume" ]; then
    # Container-created files under the bind mount are owned by the container user.
    docker run --rm -v "$WORK:/cleanup" --entrypoint sh "$IMG" \
      -c 'rm -rf /cleanup/* /cleanup/.[!.]* /cleanup/..?*' >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

pick_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(('127.0.0.1', 0))
print(s.getsockname()[1])
s.close()
PY
}

HOST_PORT="$(pick_port)"
HOST_PORT2="$(pick_port)"
while [ "$HOST_PORT2" = "$HOST_PORT" ]; do HOST_PORT2="$(pick_port)"; done
HOST_PORT3="$(pick_port)"
while [ "$HOST_PORT3" = "$HOST_PORT" ] || [ "$HOST_PORT3" = "$HOST_PORT2" ]; do HOST_PORT3="$(pick_port)"; done
ssh-keygen -q -t ed25519 -N '' -C devserver-settings-api-test -f "$WORK/id"
KEY_B64="$(base64 -w0 < "$WORK/id.pub")"

in_root() { docker exec "$C" "$@"; }
c_root() { docker exec "$C_CORRUPT" "$@"; }
r_root() { docker exec "$C_RECREATE" "$@"; }
c_dev() {
  docker exec -u dev -e HOME=/config \
    -e PATH=/config/.local/bin:/usr/local/bin:/usr/bin:/bin "$C_CORRUPT" "$@"
}
diagnose() {
  echo "--- $C log"; docker logs --tail 80 "$C" 2>&1
  echo "--- $C_CORRUPT log"; docker logs --tail 80 "$C_CORRUPT" 2>&1
  echo "--- $C_RECREATE log"; docker logs --tail 80 "$C_RECREATE" 2>&1
  echo "--- $C_CHAINS log"; docker logs --tail 80 "$C_CHAINS" 2>&1 || true
}
abort() { bad "$1"; diagnose; finish; }

wait_sshd() { # <container>
  local c="$1" i
  for i in $(seq 1 120); do
    case "$(docker exec "$c" ps -o args= -p 1 2>/dev/null || true)" in
      *sshd*) return 0 ;;
    esac
    sleep 2
  done
  return 1
}

api_fetch() { # <container> <method> <path> <token-or-dash> [body]
  local c="$1" method="$2" path="$3" auth="$4" body="${5:-}"
  local -a cargs=(-sS -w '\n%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    cargs+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$body" ]; then
    cargs+=(-H 'Content-Type: application/json' --data-binary "$body")
  fi
  local raw
  raw="$(docker exec "$c" curl "${cargs[@]}" "http://127.0.0.1:7322$path" 2>/dev/null || true)"
  API_CODE="${raw##*$'\n'}"
  API_BODY="${raw%$'\n'*}"
  [ "$raw" = "$API_CODE" ] && API_BODY=""
  API_SIZE="$(printf '%s' "$API_BODY" | wc -c | tr -d ' ')"
}

wait_api_healthy() { # <container> [token]
  local c="$1" token="${2:-$API_TOKEN}" i
  for i in $(seq 1 90); do
    api_fetch "$c" GET /v1/status "$token"
    if [ "$API_CODE" = 200 ] \
      && printf '%s' "$API_BODY" | jq -e '.ok == true' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_api_corrupt() { # <container>
  local c="$1" i
  for i in $(seq 1 90); do
    api_fetch "$c" GET /v1/status "$API_TOKEN"
    if [ "$API_CODE" = 200 ] \
      && printf '%s' "$API_BODY" | jq -e '.ok == false and ((.problem // "") | contains("settings.db"))' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

ssh_run() { # <port> <remote command>
  ssh -i "$WORK/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 \
    -o BatchMode=yes -o PreferredAuthentications=publickey \
    -p "$1" dev@127.0.0.1 "$2"
}

echo "settings-api-docker: RUNNING throwaway containers from $IMG"
# Default capabilities: no --cap-add, --privileged or --security-opt.
# The deploy env carries poison overrides for every internal test seam; the
# container command args are the test-only override path.
docker run -d --name "$C" \
  -p "127.0.0.1:${HOST_PORT}:22" \
  -e DEVSERVER_AUTHORIZED_KEYS_B64="$KEY_B64" \
  -e GH_TOKEN="$GH_VALUE" \
  -e SETTINGS_API_MODELS_DEV_URL="http://127.0.0.1:9/deploy-env.json" \
  -e SETTINGS_API_CACHE_TTL_MS=1 \
  -e SETTINGS_API_CLI_TIMEOUT_MS=1 \
  -e SETTINGS_API_MODELS_DEV_TIMEOUT_MS=1 \
  -e SETTINGS_API_HOST=127.0.0.1 \
  -e SETTINGS_API_PORT=9 \
  -e SESSION_ENV_FILE=/config/evil-env \
  -e SESSION_ENV_STATE=/config/evil-state.json \
  -e HC_REFRESH_LOCK_FILE=/config/evil-refresh.lock \
  -e SETTINGS_API_ENTRYPOINT=/config/evil-entrypoint.sh \
  -e SETTINGS_API_STATUS_FILE=/config/evil-status.json \
  -e SETTINGS_API_SERVER=/no/such/server.mjs \
  -e SETTINGS_API_NODE=/no/such/node \
  -e SETTINGS_API_PID_FILE=/config/evil-settings-api.pid \
  -e SETTINGS_API_RESTART_DELAY=99 \
  -e DEVSERVER_HOME=/config/evil-volume \
  -e DEVSERVER_VERSION_FILE=/config/evil-version \
  "$IMG" \
  --models-dev-url "http://127.0.0.1:18999/api.json" \
  --cli-timeout-ms 500 \
  --models-dev-timeout-ms 500 \
  --cache-ttl-ms 60000 >/dev/null || { bad "docker run $IMG"; finish; }
docker cp "$DIR/scripts/lib/modelsdev-fixture.mjs" "$C:/tmp/modelsdev-fixture.mjs" >/dev/null 2>&1 \
  || abort "could not copy models.dev fixture into the container"
docker exec -d "$C" node /tmp/modelsdev-fixture.mjs 18999 >/dev/null 2>&1 \
  || abort "could not start models.dev fixture in the container"
fixture_ready=0
for _ in $(seq 1 50); do
  if in_root curl -sf http://127.0.0.1:18999/api.json >/dev/null 2>&1; then
    fixture_ready=1; break
  fi
  sleep 0.1
done
[ "$fixture_ready" -eq 1 ] || abort "container models.dev fixture did not start"

wait_sshd "$C" || abort "container did not reach sshd"
API_TOKEN="$(in_root cat /config/.dev-server/api/token 2>/dev/null || true)"
[ -n "$API_TOKEN" ] || abort "fresh container did not generate the admin token file"
wait_api_healthy "$C" || abort "settings API did not become healthy"
docker logs "$C" 2>&1 | grep -qF -- 'listening on 0.0.0.0:7322' \
  && ok "container boots without any dashboard and the API answers healthy on 7322 despite deploy-env listen overrides" \
  || abort "API did not keep the fixed 0.0.0.0:7322 listen address"

! in_root test -e /usr/local/bin/dev-env-sync \
  && ! in_root sh -c "ps -eo args 2>/dev/null | grep -q '[d]ev-env-sync'" \
  && ok "no dev-env-sync command or loop runs in the container" \
  || abort "dev-env-sync still present in the container"

ssh_out="$(ssh_run "$HOST_PORT" 'printf "ssh-ok:%s\n" "${GH_TOKEN:-}"' 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s\n' "$ssh_out" | grep -qx "ssh-ok:$GH_VALUE" \
  && ok "SSH login works and the session env carries the deploy token despite deploy-env path overrides" \
  || abort "SSH login failed (rc=$rc): $ssh_out"

echo "== base utilities: tmux =="
tmux_probe() { # <label> <runner...>
  local tmux_label="$1"; shift
  local tmux_probe_out rc
  tmux_probe_out="$("$@" 'command -v tmux && tmux -V' 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && printf '%s\n' "$tmux_probe_out" | grep -q '/tmux$' \
    && printf '%s\n' "$tmux_probe_out" | grep -q '^tmux ' \
    && ok "tmux is on PATH for $tmux_label and tmux -V succeeds" \
    || bad "tmux as $tmux_label (rc=$rc): $tmux_probe_out"
}
tmux_probe root in_root sh -c
tmux_probe "the container user" ssh_run "$HOST_PORT"
tmux_sock="devserver-tmux-test-$$"
tmux_session="tmux-check"
tmux_out="$(ssh_run "$HOST_PORT" "tmux -L $tmux_sock new-session -d -s $tmux_session && tmux -L $tmux_sock list-sessions && tmux -L $tmux_sock kill-session -t $tmux_session && if tmux -L $tmux_sock has-session -t $tmux_session 2>/dev/null; then exit 1; fi" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s\n' "$tmux_out" | grep -q "^$tmux_session:" \
  && ok "detached tmux session created, listed and killed on a throwaway socket with no TTY" \
  || bad "tmux detached session (rc=$rc): $tmux_out"

! in_root test -e /config/evil-env \
  && ! in_root test -e /config/evil-state.json \
  && ! in_root test -e /config/evil-refresh.lock \
  && ! in_root test -e /config/evil-status.json \
  && ! in_root test -e /config/evil-volume \
  && ! in_root test -e /config/evil-settings-api.pid \
  && ok "deploy-env internal seam overrides created no files in the volume" \
  || abort "deploy-env internal seam path was used in the container"
in_root test -s /run/dev-server/settings-api.pid \
  && in_root test -s /run/dev-server/settings-api-status.json \
  && in_root test -f /config/.dev-server/api/settings.db \
  && ok "production paths hold the API pid, status and database" \
  || abort "production settings API files are missing"

echo "== every endpoint requires the token =="
for spec in "GET /v1/status" "GET /v1/settings" "GET /v1/options" \
  "PATCH /v1/settings" "PUT /v1/keys/openai" "DELETE /v1/keys/openai"; do
  method="${spec%% *}"; path="${spec#* }"
  api_fetch "$C" "$method" "$path" -
  [ "$API_CODE" = 401 ] && [ "$API_SIZE" = 0 ] \
    && ok "$method $path without a token is 401 with an empty body" \
    || bad "$method $path without a token: code=$API_CODE size=$API_SIZE"
done
api_fetch "$C" GET /v1/status wrong-token-fixture-454
[ "$API_CODE" = 401 ] && [ "$API_SIZE" = 0 ] \
  && ok "wrong token is 401 with an empty body" \
  || bad "wrong token: code=$API_CODE size=$API_SIZE"

echo "== every endpoint answers with the token =="
api_fetch "$C" GET /v1/status "$API_TOKEN"
[ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e '.ok == true and (.version | type) == "string"' >/dev/null 2>&1 \
  && ok "GET /v1/status answers 200 with the token" \
  || bad "GET /v1/status code=$API_CODE body=$API_BODY"

api_fetch "$C" GET /v1/settings "$API_TOKEN"
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '.revision == 0 and (.stages.GRILL.primary == null) and (.keys | type) == "object"' >/dev/null 2>&1 \
  && ok "GET /v1/settings answers the fresh settings shape" \
  || bad "GET /v1/settings code=$API_CODE body=$API_BODY"

api_fetch "$C" GET /v1/options "$API_TOKEN"
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '
    has("stages") and has("agents") and has("slotPositions")
    and [.agents[] | select(.id == "codex") | .providers[0].models[].id] == ["fixture-476-model"]
  ' >/dev/null 2>&1 \
  && ok "GET /v1/options answers 200 using the container-command models.dev URL, not the deploy-env URL" \
  || bad "GET /v1/options code=$API_CODE body=$API_BODY"

api_fetch "$C" PATCH /v1/settings "$API_TOKEN" '{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}'
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '.revision == 1 and .stages.GRILL.primary.agent == "opencode" and .stages.GRILL.primary.provider == "opencode-go"' >/dev/null 2>&1 \
  && ok "PATCH /v1/settings answers 200 and selects the favored provider" \
  || bad "PATCH /v1/settings code=$API_CODE body=$API_BODY"

KEY_FIXTURE='sk-fixture-454-api-docker-key'
api_fetch "$C" PUT /v1/keys/openai "$API_TOKEN" "{\"key\":\"$KEY_FIXTURE\"}"
[ "$API_CODE" = 200 ] \
  && ! printf '%s' "$API_BODY" | grep -qF "$KEY_FIXTURE" \
  && ok "PUT /v1/keys/openai answers 200 without echoing the key" \
  || bad "PUT /v1/keys/openai code=$API_CODE body=$API_BODY"

api_fetch "$C" DELETE /v1/keys/openai "$API_TOKEN"
[ "$API_CODE" = 200 ] \
  && ok "DELETE /v1/keys/openai answers 200" \
  || bad "DELETE /v1/keys/openai code=$API_CODE body=$API_BODY"

echo "== read token: root-only storage, dev-readable mirror, two-level REST auth =="
READ_TOKEN="$(in_root cat /config/.dev-server/api/read-token 2>/dev/null || true)"
printf '%s' "$READ_TOKEN" | grep -qE '^[0-9a-f]{64}$' \
  && [ "$READ_TOKEN" != "$API_TOKEN" ] \
  && ok "fresh boot generated a distinct 32-byte hex read token" \
  || bad "generated read token missing or wrong shape"
[ "$(in_root stat -c '%a %U' /config/.dev-server/api/token 2>/dev/null || true)" = "600 root" ] \
  && ok "generated admin token is root-only mode 0600" \
  || bad "generated admin token permissions are not root 0600"
[ "$(in_root stat -c '%a %U' /config/.dev-server/api/read-token 2>/dev/null || true)" = "600 root" ] \
  && ok "generated read token is root-only mode 0600" \
  || bad "generated read token permissions are not root 0600"
[ "$(in_root cat /run/dev-server/api-read-token 2>/dev/null || true)" = "$READ_TOKEN" ] \
  && [ "$(in_root stat -c '%a %U' /run/dev-server/api-read-token 2>/dev/null || true)" = "644 root" ] \
  && ok "active read token is mirrored to /run/dev-server/api-read-token" \
  || bad "read token mirror missing, wrong or wrong permissions"

dev_read_token="$(docker exec -u dev -e HOME=/config \
  -e PATH=/usr/local/bin:/usr/bin:/bin "$C" \
  cat /run/dev-server/api-read-token 2>/dev/null || true)"
[ "$dev_read_token" = "$READ_TOKEN" ] \
  && ok "the dev user can read the read token at its fixed path" \
  || bad "the dev user cannot read the read token at /run/dev-server/api-read-token"
if docker exec -u dev -e HOME=/config \
  -e PATH=/usr/local/bin:/usr/bin:/bin "$C" \
  cat /config/.dev-server/api/token >/dev/null 2>&1; then
  bad "the dev user could read the admin token without sudo"
else
  ok "the dev user cannot read the admin token without sudo"
fi
dev_sudo_token="$(docker exec -u dev -e HOME=/config \
  -e PATH=/usr/local/bin:/usr/bin:/bin "$C" \
  sudo -n cat /config/.dev-server/api/token 2>/dev/null || true)"
[ "$dev_sudo_token" = "$API_TOKEN" ] \
  && ok "the dev user can read the admin token with sudo" \
  || bad "the dev user cannot read the admin token even with sudo"

for path in /v1/status /v1/settings /v1/options; do
  api_fetch "$C" GET "$path" "$READ_TOKEN"
  [ "$API_CODE" = 200 ] \
    && ok "GET $path succeeds with the read token" \
    || bad "GET $path with the read token: code=$API_CODE"
done
api_fetch "$C" GET /v1/chains "$READ_TOKEN"
case "$API_CODE" in
  200|503) ok "GET /v1/chains passes authorization with the read token" ;;
  *) bad "GET /v1/chains with the read token: code=$API_CODE" ;;
esac

api_fetch "$C" GET /v1/settings "$API_TOKEN"
read_settings_before="$API_BODY"
api_fetch "$C" PATCH /v1/settings "$READ_TOKEN" '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}'
[ "$API_CODE" = 403 ] \
  && ok "PATCH /v1/settings with the read token is 403" \
  || bad "PATCH /v1/settings with the read token: code=$API_CODE"
api_fetch "$C" PUT /v1/keys/openai "$READ_TOKEN" '{"key":"sk-fixture-454-read-refused"}'
[ "$API_CODE" = 403 ] \
  && ok "PUT /v1/keys/openai with the read token is 403" \
  || bad "PUT /v1/keys/openai with the read token: code=$API_CODE"
api_fetch "$C" DELETE /v1/keys/openai "$READ_TOKEN"
[ "$API_CODE" = 403 ] \
  && ok "DELETE /v1/keys/openai with the read token is 403" \
  || bad "DELETE /v1/keys/openai with the read token: code=$API_CODE"
api_fetch "$C" GET /v1/settings "$API_TOKEN"
[ "$API_CODE" = 200 ] && [ "$API_BODY" = "$read_settings_before" ] \
  && ok "read token refusals changed nothing in the settings" \
  || bad "read token refusals changed settings: code=$API_CODE body=$API_BODY"

! in_root grep -qF -- "$API_TOKEN" /run/dev-server/settings-api-status.json \
  && ! in_root grep -qF -- "$READ_TOKEN" /run/dev-server/settings-api-status.json \
  && ! in_root grep -qF -- "$API_TOKEN" /run/dev-server/env \
  && ! in_root grep -qF -- "$READ_TOKEN" /run/dev-server/env \
  && ! docker logs "$C" 2>&1 | grep -qF -- "$API_TOKEN" \
  && ! docker logs "$C" 2>&1 | grep -qF -- "$READ_TOKEN" \
  && ok "status file, session env and container log carry neither token" \
  || bad "an API token leaked into the status file, session env or container log"

echo "== killing the API process restarts it without closing SSH =="
ssh -i "$WORK/id" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes \
  -o PreferredAuthentications=publickey -p "$HOST_PORT" dev@127.0.0.1 \
  'echo $$ > /tmp/ssh-session.pid; echo ssh-session-ready; exec sleep 300' \
  >"$WORK/ssh-session.out" 2>&1 &
SSH_PID=$!
session_ready=0
for _ in $(seq 1 60); do
  if grep -q '^ssh-session-ready$' "$WORK/ssh-session.out" 2>/dev/null; then
    session_ready=1; break
  fi
  sleep 0.5
done
[ "$session_ready" -eq 1 ] || abort "earlier SSH session did not start: $(cat "$WORK/ssh-session.out" 2>/dev/null)"
ssh_shell_pid="$(in_root cat /tmp/ssh-session.pid 2>/dev/null | tr -d '[:space:]')"
[ -n "$ssh_shell_pid" ] && in_root kill -0 "$ssh_shell_pid" 2>/dev/null \
  && ok "earlier SSH session is running" \
  || abort "earlier SSH session pid missing"

old_api_pid="$(in_root cat /run/dev-server/settings-api.pid 2>/dev/null | tr -d '[:space:]')"
case "$old_api_pid" in ''|*[!0-9]*) abort "no API pid file" ;; esac
in_root kill -0 "$old_api_pid" 2>/dev/null \
  && in_root cat "/proc/$old_api_pid/cmdline" 2>/dev/null | tr '\0' ' ' | grep -q 'server.mjs' \
  && ok "API pid file names the running server process" \
  || abort "API pid file does not name a running server process (pid=$old_api_pid)"
in_root kill "$old_api_pid" 2>/dev/null || true

new_api_pid=""
for _ in $(seq 1 80); do
  cand="$(in_root cat /run/dev-server/settings-api.pid 2>/dev/null | tr -d '[:space:]')"
  if [ -n "$cand" ] && [ "$cand" != "$old_api_pid" ] && in_root kill -0 "$cand" 2>/dev/null; then
    api_fetch "$C" GET /v1/status "$API_TOKEN"
    if [ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e '.ok == true' >/dev/null 2>&1; then
      new_api_pid="$cand"; break
    fi
  fi
  sleep 0.5
done
[ -n "$new_api_pid" ] && [ "$new_api_pid" != "$old_api_pid" ] \
  && ok "killing the API process brings a new process back and healthy" \
  || abort "API did not restart (old=$old_api_pid new=$new_api_pid)"
kill -0 "$SSH_PID" 2>/dev/null && in_root kill -0 "$ssh_shell_pid" 2>/dev/null \
  && ok "the SSH session stays open across the API restart" \
  || abort "SSH session died (client=$SSH_PID remote=$ssh_shell_pid)"
ssh_after="$(ssh_run "$HOST_PORT" 'printf after-restart-ok' 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$ssh_after" | grep -q 'after-restart-ok' \
  && ok "new SSH logins still work after the API restart" \
  || abort "SSH after API restart failed (rc=$rc): $ssh_after"
kill "$SSH_PID" 2>/dev/null || true
wait "$SSH_PID" 2>/dev/null || true
SSH_PID=""

echo "== recreate with the same volume: settings and keys survive, old deploy env is not re-imported =="
RECREATE_ENV_ARGS=(
  -e "DEVSERVER_API_TOKEN=$API_TOKEN"
  -e "DEVSERVER_AUTHORIZED_KEYS_B64=$KEY_B64"
  -e "DEV_ENV_AGENT_GRILL=opencode"
  -e "DEV_ENV_PROVIDER_GRILL=opencode-go"
  -e "OPENAI_API_KEY=$IMPORTED_OPENAI_FIXTURE"
  -e "OPENROUTER_API_KEY=$IMPORTED_OPENROUTER_FIXTURE"
  -e "GH_TOKEN=$GH_VALUE"
  -e "SETTINGS_API_MODELS_DEV_URL=http://127.0.0.1:9/deploy-env.json"
  -e "SETTINGS_API_CLI_TIMEOUT_MS=1"
  -e "SETTINGS_API_MODELS_DEV_TIMEOUT_MS=1"
  -e "SESSION_ENV_FILE=/config/evil-recreate-env"
  -e "SETTINGS_API_PID_FILE=/config/evil-recreate.pid"
)
run_recreate_container() {
  docker run -d --name "$C_RECREATE" \
    -p "127.0.0.1:${HOST_PORT3}:22" \
    -v "$RECREATE_VOL:/config" \
    "${RECREATE_ENV_ARGS[@]}" \
    "$IMG" \
    --models-dev-url "http://127.0.0.1:9/api.json" \
    --cli-timeout-ms 500 \
    --models-dev-timeout-ms 500 >/dev/null
}

docker volume create "$RECREATE_VOL" >/dev/null || abort "could not create recreate volume"
run_recreate_container || abort "docker run recreate container failed"
wait_sshd "$C_RECREATE" || abort "recreate container did not reach sshd"
wait_api_healthy "$C_RECREATE" || abort "recreate container API did not become healthy"

api_fetch "$C_RECREATE" GET /v1/settings "$API_TOKEN"
[ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e '
  .revision == 1
  and .stages.GRILL.primary.agent == "opencode"
  and .stages.GRILL.primary.provider == "opencode-go"
  and .keys.openai == true
  and .keys.openrouter == true
  and .keys.anthropic == false
' >/dev/null 2>&1 \
  && ok "first boot imports the old deploy env slot and provider keys" \
  || bad "recreate first boot import code=$API_CODE body=$API_BODY"

api_fetch "$C_RECREATE" PATCH /v1/settings "$API_TOKEN" '{"stages":{"GRILL":{"primary":{"agent":"pi","provider":"openrouter"}}}}'
[ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e '
  .stages.GRILL.primary.agent == "pi"
  and .stages.GRILL.primary.provider == "openrouter"
' >/dev/null 2>&1 \
  && ok "recreate setup: PATCH changes the slot through the API" \
  || bad "recreate PATCH code=$API_CODE body=$API_BODY"

api_fetch "$C_RECREATE" PUT /v1/keys/openrouter "$API_TOKEN" "{\"key\":\"$API_OPENROUTER_FIXTURE\"}"
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '.keys.openrouter == true and .keys.openai == true' >/dev/null 2>&1 \
  && ! printf '%s' "$API_BODY" | grep -qF -- "$API_OPENROUTER_FIXTURE" \
  && ok "recreate setup: PUT updates an imported provider key without echoing it" \
  || bad "recreate PUT openrouter code=$API_CODE body=$API_BODY"

api_fetch "$C_RECREATE" PUT /v1/keys/anthropic "$API_TOKEN" "{\"key\":\"$API_ANTHROPIC_FIXTURE\"}"
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '.keys.anthropic == true' >/dev/null 2>&1 \
  && ! printf '%s' "$API_BODY" | grep -qF -- "$API_ANTHROPIC_FIXTURE" \
  && ok "recreate setup: PUT saves a new provider key without echoing it" \
  || bad "recreate PUT anthropic code=$API_CODE body=$API_BODY"

api_fetch "$C_RECREATE" DELETE /v1/keys/openai "$API_TOKEN"
[ "$API_CODE" = 200 ] \
  && printf '%s' "$API_BODY" | jq -e '.keys.openai == false' >/dev/null 2>&1 \
  && ok "recreate setup: DELETE removes an imported provider key" \
  || bad "recreate DELETE openai code=$API_CODE body=$API_BODY"

api_fetch "$C_RECREATE" GET /v1/settings "$API_TOKEN"
before_rev="$(printf '%s' "$API_BODY" | jq -r '.revision // empty')"
[ "$API_CODE" = 200 ] && [ -n "$before_rev" ] \
  && printf '%s' "$API_BODY" | jq -e '
    .stages.GRILL.primary.agent == "pi"
    and .stages.GRILL.primary.provider == "openrouter"
    and .keys.openai == false
    and .keys.openrouter == true
    and .keys.anthropic == true
  ' >/dev/null 2>&1 \
  && ok "API state before recreate holds the slot change, saved key and deletion" \
  || bad "recreate pre-state code=$API_CODE body=$API_BODY"

settled=0
for _ in $(seq 1 90); do
  api_fetch "$C_RECREATE" GET /v1/status "$API_TOKEN"
  if [ "$API_CODE" = 200 ] \
    && printf '%s' "$API_BODY" | jq -e '
      (.hcRefresh.state // "") != "" and .hcRefresh.state != "pending"
    ' >/dev/null 2>&1; then
    settled=1; break
  fi
  sleep 1
done
[ "$settled" -eq 1 ] && ok "hc refresh settled in the recreate container before stop" \
  || abort "hc refresh did not settle in the recreate container before stop"

docker rm -f "$C_RECREATE" >/dev/null 2>&1 || abort "could not remove recreate container"
run_recreate_container || abort "could not recreate container with the same volume"
wait_sshd "$C_RECREATE" || abort "recreated container did not reach sshd"
wait_api_healthy "$C_RECREATE" || abort "recreated container API did not become healthy"
ok "container recreates with the same volume and the API answers healthy"

api_fetch "$C_RECREATE" GET /v1/settings "$API_TOKEN"
[ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e --argjson rev "$before_rev" '
  .revision == $rev
  and .stages.GRILL.primary.agent == "pi"
  and .stages.GRILL.primary.provider == "openrouter"
  and .keys.openai == false
  and .keys.openrouter == true
  and .keys.anthropic == true
' >/dev/null 2>&1 \
  && ok "slot change and saved provider key survive a recreate with the same volume" \
  || bad "recreate settings code=$API_CODE body=$API_BODY"

r_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' /run/dev-server/env 2>/dev/null \
  && r_root grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' /run/dev-server/env \
  && ! r_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' /run/dev-server/env \
  && ok "recreated session env keeps the API slot value instead of the old deploy env" \
  || bad "recreated session env lost the API slot value or re-imported the old deploy env"

r_root grep -qxF -- "OPENROUTER_API_KEY=$API_OPENROUTER_FIXTURE" /run/dev-server/env \
  && r_root grep -qxF -- "ANTHROPIC_API_KEY=$API_ANTHROPIC_FIXTURE" /run/dev-server/env \
  && ok "recreated session env keeps provider keys saved through the API" \
  || bad "recreated session env lost a provider key saved through the API"

! r_root grep -q '^OPENAI_API_KEY=' /run/dev-server/env \
  && ! r_root grep -qF -- "$IMPORTED_OPENAI_FIXTURE" /run/dev-server/env \
  && ok "deleted provider key stays deleted after recreate with the old deploy env" \
  || bad "deleted provider key came back after recreate with the old deploy env"

! r_root grep -qF -- "OPENROUTER_API_KEY=$IMPORTED_OPENROUTER_FIXTURE" /run/dev-server/env \
  && ok "old deploy env value does not overwrite a key saved through the API" \
  || bad "old deploy env overwrote a provider key saved through the API"

r_root grep -qxF -- "GH_TOKEN=$GH_VALUE" /run/dev-server/env \
  && ok "unmanaged deploy value GH_TOKEN still reaches the recreated session env" \
  || bad "recreated session env lost unmanaged GH_TOKEN"

ssh_out="$(ssh_run "$HOST_PORT3" 'printf "recreate-ssh:%s:%s:%s:%s\n" "${DEV_ENV_AGENT_GRILL:-}" "${DEV_ENV_PROVIDER_GRILL:-}" "${ANTHROPIC_API_KEY:+set}" "${OPENAI_API_KEY:+set}"' 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s\n' "$ssh_out" | grep -qx 'recreate-ssh:pi:openrouter:set:' \
  && ok "new SSH session after recreate sees the API slot and key, not the deleted key" \
  || bad "SSH after recreate failed (rc=$rc): $ssh_out"

echo "== corrupt database: untouched, SSH starts, API/doctor/log name it =="
corrupt_content="not a sqlite database fixture"
corrupt_file="$WORK/corrupt.db"
printf '%s\n' "$corrupt_content" > "$corrupt_file"
corrupt_sha="$(sha256sum "$corrupt_file" | cut -d' ' -f1)"
corrupt_size="$(wc -c < "$corrupt_file" | tr -d ' ')"
docker volume create "$CORRUPT_VOL" >/dev/null || abort "could not create corrupt DB volume"
docker run --rm -i -v "$CORRUPT_VOL:/config" --entrypoint bash "$IMG" -c \
  'mkdir -p /config/.dev-server/api && chmod 700 /config/.dev-server/api && cat > /config/.dev-server/api/settings.db && chmod 600 /config/.dev-server/api/settings.db && touch -d "2020-01-01 00:00:00 UTC" /config/.dev-server/api/settings.db' \
  < "$corrupt_file" || abort "could not seed corrupt DB volume"

docker run -d --name "$C_CORRUPT" \
  -p "127.0.0.1:${HOST_PORT2}:22" \
  -v "$CORRUPT_VOL:/config" \
  -e DEVSERVER_API_TOKEN="$API_TOKEN" \
  -e DEVSERVER_AUTHORIZED_KEYS_B64="$KEY_B64" \
  -e GH_TOKEN="$GH_VALUE" \
  -e DEV_ENV_PROVIDER=openai \
  -e OPENAI_API_KEY="$OPENAI_FIXTURE" \
  "$IMG" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 500 \
  --models-dev-timeout-ms 500 >/dev/null || abort "docker run corrupt container failed"

wait_sshd "$C_CORRUPT" || abort "corrupt DB container did not reach sshd"
wait_api_corrupt "$C_CORRUPT" || abort "corrupt DB API did not answer degraded status"
ok "corrupt DB container boots and API status names the database problem"
printf '%s' "$API_BODY" | jq -e '(.problem // "") | contains("/config/.dev-server/api/settings.db")' >/dev/null 2>&1 \
  && ok "degraded status names the corrupt database path" \
  || bad "degraded status problem: $API_BODY"

corrupt_ssh="$(ssh_run "$HOST_PORT2" 'printf corrupt-ssh-ok' 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$corrupt_ssh" | grep -q 'corrupt-ssh-ok' \
  && ok "SSH starts and logs in with a corrupt database" \
  || bad "SSH with corrupt DB failed (rc=$rc): $corrupt_ssh"

corrupt_env="$(c_root cat /run/dev-server/env 2>/dev/null || true)"
printf '%s\n' "$corrupt_env" | grep -qxF -- "GH_TOKEN=$GH_VALUE" \
  && ok "corrupt DB still publishes unmanaged deploy values to the session env" \
  || bad "corrupt DB session env missing GH_TOKEN: $corrupt_env"
if printf '%s\n' "$corrupt_env" | grep -qE '^(DEV_ENV_|OPENAI_API_KEY=|DEVSERVER_)'; then
  bad "corrupt DB session env contains managed or DEVSERVER_* names: $corrupt_env"
else
  ok "corrupt DB leaves managed names and DEVSERVER_* out of the session env"
fi

api_fetch "$C_CORRUPT" GET /v1/settings "$API_TOKEN"
[ "$API_CODE" = 503 ] \
  && printf '%s' "$API_BODY" | jq -e '(.problem // .error // "") | contains("/config/.dev-server/api/settings.db")' >/dev/null 2>&1 \
  && ok "corrupt DB API data route is 503 naming the problem" \
  || bad "corrupt DB settings code=$API_CODE body=$API_BODY"

doctor_out="$(c_dev doctor --section session-env 2>&1)"; doctor_rc=$?
[ "$doctor_rc" -ne 0 ] \
  && printf '%s\n' "$doctor_out" | grep -q 'MISSING settings database:' \
  && printf '%s\n' "$doctor_out" | grep -q '/config/.dev-server/api/settings.db' \
  && ok "doctor names the unreadable database problem as MISSING" \
  || bad "doctor corrupt DB (rc=$doctor_rc): $doctor_out"
! printf '%s\n' "$doctor_out" | grep -qi 'dashboard' \
  && ok "doctor corrupt DB output has no dashboard strings" \
  || bad "doctor corrupt DB output mentions dashboard: $doctor_out"
if printf '%s\n' "$doctor_out" | grep -qF -- "$API_TOKEN" \
  || printf '%s\n' "$doctor_out" | grep -qF -- "$OPENAI_FIXTURE"; then
  bad "doctor output leaked the API token or provider key"
else
  ok "doctor corrupt DB output carries no token or key"
fi

log_c="$(docker logs "$C_CORRUPT" 2>&1)"
printf '%s\n' "$log_c" | grep -q 'settings.db' \
  && printf '%s\n' "$log_c" | grep -qi 'unreadable' \
  && ok "container log names the corrupt database problem" \
  || bad "container log missing corrupt DB problem: $log_c"
if printf '%s\n' "$log_c" | grep -qF -- "$API_TOKEN" \
  || printf '%s\n' "$log_c" | grep -qF -- "$OPENAI_FIXTURE"; then
  bad "container log leaked the API token or provider key"
else
  ok "container log carries no token or key"
fi

stat_after="$(c_root stat -c '%s %Y %a' /config/.dev-server/api/settings.db 2>/dev/null || true)"
hash_after="$(c_root sha256sum /config/.dev-server/api/settings.db 2>/dev/null | awk '{print $1}')"
[ "$stat_after" = "$corrupt_size 1577836800 600" ] && [ "$hash_after" = "$corrupt_sha" ] \
  && ok "corrupt database file is untouched (bytes, mtime and mode)" \
  || bad "corrupt DB changed: stat=$stat_after expected=$corrupt_size 1577836800 600 hash=$hash_after expected=$corrupt_sha"
side_files="$(c_root sh -c 'ls /config/.dev-server/api/settings.db-* 2>/dev/null || true')"
[ -z "$side_files" ] \
  && ok "corrupt DB leaves no journal or side files" \
  || bad "corrupt DB side files created: $side_files"

if ! docker compose version >/dev/null 2>&1; then
  if [ "${CI:-}" = true ]; then
    bad "docker compose is unavailable in CI (compose pass-through must run)"
  else
    echo "SKIP: docker compose unavailable; compose pass-through not run"
    skip=$((skip+1))
  fi
else
  echo "== compose template passes documented provider keys and DEV_ENV_* to first boot =="
  COMPOSE_DIR="$WORK/compose"
  mkdir -p "$COMPOSE_DIR" "$WORK/compose-volume"
  cp "$DIR/docker-compose.yml" "$COMPOSE_DIR/docker-compose.yml"
  cat > "$COMPOSE_DIR/override.yml" <<EOF
services:
  devserver:
    image: "$IMG"
    command:
      - --models-dev-url
      - http://127.0.0.1:9/api.json
      - --cli-timeout-ms
      - "500"
      - --models-dev-timeout-ms
      - "500"
EOF
  COMPOSE_TOKEN="compose-token-fixture-464"
  COMPOSE_GH="compose-gh-fixture-464"
  COMPOSE_OPENCODE="sk-fixture-464-opencode"
  COMPOSE_ALIAS="sk-fixture-464-opencode-alias"
  COMPOSE_XAI="sk-fixture-464-xai"
  COMPOSE_COPILOT="sk-fixture-464-copilot"
  COMPOSE_SSH_PORT="$(pick_port)"
  COMPOSE_API_PORT="$(pick_port)"
  while [ "$COMPOSE_SSH_PORT" = "$COMPOSE_API_PORT" ] \
    || [ "$COMPOSE_SSH_PORT" = "$HOST_PORT" ] || [ "$COMPOSE_SSH_PORT" = "$HOST_PORT2" ] \
    || [ "$COMPOSE_API_PORT" = "$HOST_PORT" ] || [ "$COMPOSE_API_PORT" = "$HOST_PORT2" ] \
    || [ "$COMPOSE_API_PORT" = "$COMPOSE_SSH_PORT" ]; do
    COMPOSE_SSH_PORT="$(pick_port)"
    COMPOSE_API_PORT="$(pick_port)"
  done
  cat > "$COMPOSE_DIR/.env" <<EOF
CONTAINER_NAME=$C_COMPOSE
DEVSERVER_USER=dev
DEVSERVER_UID=1000
DEVSERVER_GID=1000
DEVSERVER_PORT=$COMPOSE_SSH_PORT
DEVSERVER_API_PORT=$COMPOSE_API_PORT
DEVSERVER_API_BIND=127.0.0.1
VOLUME_PATH=$WORK/compose-volume
DEVSERVER_AUTHORIZED_KEYS_B64=$KEY_B64
DEVSERVER_API_TOKEN=$COMPOSE_TOKEN
GH_TOKEN=$COMPOSE_GH
OPENCODE_API_KEY=$COMPOSE_OPENCODE
OPENCODE_GO_API_KEY=$COMPOSE_ALIAS
XAI_API_KEY=$COMPOSE_XAI
COPILOT_GITHUB_TOKEN=$COMPOSE_COPILOT
DEV_ENV_AGENT_GRILL=opencode
DEV_ENV_PROVIDER_GRILL=opencode-go
DEV_ENV_PROVIDER=xai
SESSION_ENV_FILE=/config/evil-compose-env
SETTINGS_API_STATUS_FILE=/config/evil-compose-status.json
SETTINGS_API_ENTRYPOINT=/config/evil-compose-entrypoint.sh
SETTINGS_API_SERVER=/no/such/server.mjs
SETTINGS_API_NODE=/no/such/node
SETTINGS_API_PID_FILE=/config/evil-compose.pid
DEVSERVER_HOME=/config/evil-compose-volume
EOF
  # Compose interpolation prefers the shell environment over --env-file;
  # drop CI's ambient token so the .env fixture wins.
  if ! (cd "$COMPOSE_DIR" && env -u GH_TOKEN -u GITHUB_TOKEN docker compose -p "$COMPOSE_PROJECT" \
    -f docker-compose.yml -f override.yml --env-file .env up -d --no-build) \
    >/dev/null 2>"$WORK/compose-up.err"; then
    bad "docker compose up failed: $(cat "$WORK/compose-up.err")"
    finish
  fi
  if ! wait_sshd "$C_COMPOSE"; then
    bad "compose-created container did not reach sshd"
    docker logs --tail 80 "$C_COMPOSE" 2>&1 || true
    finish
  fi
  if ! wait_api_healthy "$C_COMPOSE" "$COMPOSE_TOKEN"; then
    bad "compose-created container settings API did not become healthy"
    docker logs --tail 80 "$C_COMPOSE" 2>&1 || true
    finish
  fi
  ok "compose-created container boots with SSH and a healthy settings API"

  ! docker exec "$C_COMPOSE" test -e /config/evil-compose-env \
    && ! docker exec "$C_COMPOSE" test -e /config/evil-compose-status.json \
    && ! docker exec "$C_COMPOSE" test -e /config/evil-compose-volume \
    && ! docker exec "$C_COMPOSE" test -e /config/evil-compose.pid \
    && docker exec "$C_COMPOSE" test -s /run/dev-server/settings-api.pid \
    && docker exec "$C_COMPOSE" test -s /run/dev-server/settings-api-status.json \
    && ok "compose deploy-env internal seam overrides are ignored" \
    || bad "compose deploy-env internal seam path was used"

  api_pid="$(docker exec "$C_COMPOSE" cat /run/dev-server/settings-api.pid 2>/dev/null | tr -d '[:space:]')"
  case "$api_pid" in ''|*[!0-9]*) abort "compose settings API pid file is missing or invalid" ;; esac
  # PID 1 is sshd after the entrypoint exec and does not expose the deploy
  # env; read the API process the supervisor started with that environment.
  api_env="$(docker exec "$C_COMPOSE" sh -c 'tr "\0" "\n" < "/proc/$1/environ"' sh "$api_pid" 2>/dev/null || true)"
  for pair in \
    "OPENCODE_API_KEY=$COMPOSE_OPENCODE" \
    "OPENCODE_GO_API_KEY=$COMPOSE_ALIAS" \
    "XAI_API_KEY=$COMPOSE_XAI" \
    "COPILOT_GITHUB_TOKEN=$COMPOSE_COPILOT" \
    "DEV_ENV_AGENT_GRILL=opencode" \
    "DEV_ENV_PROVIDER_GRILL=opencode-go" \
    "DEV_ENV_PROVIDER=xai"; do
    name="${pair%%=*}"
    printf '%s\n' "$api_env" | grep -qxF -- "$pair" \
      && ok "compose container receives $name" \
      || bad "compose container did not receive $name"
  done

  api_fetch "$C_COMPOSE" GET /v1/settings "$COMPOSE_TOKEN"
  [ "$API_CODE" = 200 ] && printf '%s' "$API_BODY" | jq -e '
    .stages.GRILL.primary.agent == "opencode"
    and .stages.GRILL.primary.provider == "opencode-go"
    and .stages.DEV_FLOW.primary.agent == "grok-build"
    and .stages.DEV_FLOW.primary.provider == "xai"
    and .keys["opencode-go"] == true
    and .keys.xai == true
    and .keys.copilot == true
  ' >/dev/null 2>&1 \
    && ok "compose first boot imports DEV_ENV_* chain settings and provider keys from .env" \
    || bad "compose first boot settings: code=$API_CODE body=$API_BODY"

  compose_env="$(docker exec "$C_COMPOSE" cat /run/dev-server/env 2>/dev/null || true)"
  for pair in \
    "DEV_ENV_AGENT_GRILL=opencode" \
    "DEV_ENV_PROVIDER_GRILL=opencode-go" \
    "DEV_ENV_PROVIDER=xai" \
    "OPENCODE_API_KEY=$COMPOSE_OPENCODE" \
    "XAI_API_KEY=$COMPOSE_XAI" \
    "COPILOT_GITHUB_TOKEN=$COMPOSE_COPILOT" \
    "GH_TOKEN=$COMPOSE_GH"; do
    name="${pair%%=*}"
    printf '%s\n' "$compose_env" | grep -qxF -- "$pair" \
      && ok "compose session env publishes $name" \
      || bad "compose session env missing $name"
  done
  ! printf '%s\n' "$compose_env" | grep -q '^OPENCODE_GO_API_KEY=' \
    && ok "compose session env keeps the OPENCODE_GO_API_KEY import alias out" \
    || bad "compose session env published the OPENCODE_GO_API_KEY alias"
fi

echo "== chains: root without SYS_PTRACE reads dev-user Stage env through the helper =="
CHAINS_TOKEN="settingsapi-token-fixture-540"
CHAINS_SECRET="sk-fixture-540-env-secret"
CHAINS_PROMPT="prompt-fixture-540-env-secret"
CHAINS_T="/config/chains-test"
chains_root() { docker exec "$C_CHAINS" "$@"; }
chains_dev() {
  docker exec -u dev -e HOME=/config \
    -e PATH=/config/.local/bin:/usr/local/bin:/usr/bin:/bin "$C_CHAINS" "$@"
}
chains_fail() {
  bad "$1"
  docker logs --tail 100 "$C_CHAINS" 2>&1 || true
  finish
}
docker run -d --name "$C_CHAINS" \
  -e DEVSERVER_API_TOKEN="$CHAINS_TOKEN" \
  -e DEVSERVER_AUTHORIZED_KEYS_B64="$KEY_B64" \
  "$IMG" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 500 \
  --models-dev-timeout-ms 500 >/dev/null || chains_fail "docker run chains container failed"
wait_api_healthy "$C_CHAINS" "$CHAINS_TOKEN" || chains_fail "chains container API did not become healthy"
chains_caps="$(docker inspect --format '{{.HostConfig.Privileged}} {{json .HostConfig.CapAdd}}' "$C_CHAINS")"
chains_capeff="$(chains_root awk '/^CapEff:/ {print $2}' /proc/self/status)"
[ "$chains_caps" = "false null" ] && [ -n "$chains_capeff" ] \
  && [ $(((0x$chains_capeff >> 19) & 1)) -eq 0 ] \
  && ok "chains container runs with default capabilities, without SYS_PTRACE" \
  || chains_fail "chains container has capabilities (privileged/capadd=$chains_caps CapEff=$chains_capeff)"

docker exec -i "$C_CHAINS" bash -s -- "$CHAINS_T" <<'EOF' || chains_fail "could not set up chains fixture"
set -e
T="$1"
mkdir -p "$T/skillbook-chain-540" /config/.local/bin
chmod 777 "$T" "$T/skillbook-chain-540"
cat > "$T/skillbook-chain-540/launch.sh" <<'LAUNCH'
#!/bin/bash
echo $$ > /config/chains-test/launch.pid
/bin/bash -c 'exec -a opencode /usr/bin/python3 -c "import time; time.sleep(300)" run --model opencode-go/deepseek-v4.1-flash#max' &
echo $! > /config/chains-test/agent.pid
wait
LAUNCH
chmod 755 "$T/skillbook-chain-540/launch.sh"
rm -f /config/.local/bin/hc
cat > /config/.local/bin/hc <<'HC'
#!/bin/bash
T=/config/chains-test
printf '%s\n' "$*" >> "$T/hc-calls.log"
case "${1:-}" in
  ls)
    [ "${2:-}" = --json ] && [ "${3:-}" = --all ] || exit 3
    [ -s "$T/launch.pid" ] || { printf '{"hidden_finished":0,"terminals":[]}\n'; exit 0; }
    jq -n --arg cwd "$T" '{hidden_finished:0, terminals:[
      {address:"t540", name:"chain-540-implement-spec", cwd:$cwd, state:"live"},
      {address:"t999", name:"status", cwd:$cwd, state:"live"}
    ]}'
    exit 0
    ;;
  get)
    addr="${2:-}"
    [ "${3:-}" = --json ] || exit 3
    [ "$addr" = t540 ] || { printf 'hc: address not found\n' >&2; exit 1; }
    pid="$(cat "$T/launch.pid")"
    jq -n --argjson pid "$pid" --arg cwd "$T" '{
      address:"t540", name:"chain-540-implement-spec", cwd:$cwd,
      state:"live", created_ms:1790000000000, finished_ms:null, pid:$pid,
      foreground:{argv:["bash","/config/chains-test/skillbook-chain-540/launch.sh"],cwd:$cwd,name:"bash",pid:$pid}
    }'
    exit 0
    ;;
  read)
    jq -n --arg text "CHAIN-STAGE-START: chain #540 implement-spec" \
      '{text:$text, complete:true, how:"stitched"}'
    exit 0
    ;;
  *) exit 4 ;;
esac
HC
chmod 755 /config/.local/bin/hc
: > "$T/hc-calls.log"
chmod 666 "$T/hc-calls.log"
mkdir -p /config/.local/state/herdr-core/default
chmod 755 /config/.local /config/.local/state /config/.local/state/herdr-core /config/.local/state/herdr-core/default
printf '/config/chains-test/hc.sock\n' > /config/.local/state/herdr-core/default/core.lock
chmod 644 /config/.local/state/herdr-core/default/core.lock
EOF
docker exec -d "$C_CHAINS" python3 -c '
import os, socket, time
p = "/config/chains-test/hc.sock"
try: os.unlink(p)
except FileNotFoundError: pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(1)
time.sleep(300)
' >/dev/null 2>&1 || chains_fail "could not start container hc socket listener"
chains_socket_ready=0
for _ in $(seq 1 50); do
  if chains_root test -S "$CHAINS_T/hc.sock" 2>/dev/null; then chains_socket_ready=1; break; fi
  sleep 0.1
done
[ "$chains_socket_ready" -eq 1 ] || chains_fail "container hc socket listener did not start"
docker exec -d -u dev \
  -e HOME=/config \
  -e PATH=/config/.local/bin:/usr/local/bin:/usr/bin:/bin \
  -e DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode \
  -e DEV_ENV_PROVIDER_IMPLEMENT_SPEC=opencode-go \
  -e DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash \
  -e DEV_ENV_EFFORT_IMPLEMENT_SPEC=max \
  -e OPENAI_API_KEY="$CHAINS_SECRET" \
  -e PROMPT_TEXT="$CHAINS_PROMPT" \
  "$C_CHAINS" /bin/bash "$CHAINS_T/skillbook-chain-540/launch.sh" \
  >/dev/null 2>&1 || chains_fail "could not start dev-user Stage process"
chains_pids_ready=0
for _ in $(seq 1 100); do
  if chains_root test -s "$CHAINS_T/launch.pid" 2>/dev/null \
    && chains_root test -s "$CHAINS_T/agent.pid" 2>/dev/null; then
    chains_pids_ready=1
    break
  fi
  sleep 0.1
done
[ "$chains_pids_ready" -eq 1 ] || chains_fail "dev-user Stage process did not write its pid files"
chains_launch_pid="$(chains_root cat "$CHAINS_T/launch.pid" 2>/dev/null | tr -d '[:space:]')"
chains_agent_pid="$(chains_root cat "$CHAINS_T/agent.pid" 2>/dev/null | tr -d '[:space:]')"
chains_dev sh -c "kill -0 '$chains_launch_pid' && kill -0 '$chains_agent_pid'" 2>/dev/null \
  && chains_dev sh -c "tr '\\0' ' ' < /proc/$chains_agent_pid/cmdline" 2>/dev/null | grep -q '^opencode ' \
  && ok "dev-user Stage launch and Agent processes are alive" \
  || chains_fail "dev-user Stage processes missing or not opencode argv"

chains_refused="$(chains_root sh -c "cat /proc/$chains_agent_pid/environ >/dev/null" 2>&1)" \
  && chains_refused="" || true
case "$chains_refused" in
  *"Permission denied"*) ok "the kernel refuses root the dev-user process environ, so the test proves the dev drop" ;;
  *) chains_fail "root was not refused the dev-user process environ ('$chains_refused')" ;;
esac
chains_dev sh -c "tr '\\0' '\\n' < /proc/$chains_agent_pid/environ" 2>/dev/null \
  | grep -qxF -- 'DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode' \
  && ok "the dev-user process carries the allowlisted slot variables" \
  || chains_fail "dev-user process environment lacks the slot variables"

api_fetch "$C_CHAINS" GET /v1/chains "$CHAINS_TOKEN"
chains_body="$API_BODY"
chains_code="$API_CODE"
[ "$chains_code" = 200 ] && printf '%s' "$chains_body" | jq -e '
  (.chains | length) == 1
  and .chains[0].spec == 540
  and .chains[0].state == "working"
  and .chains[0].slot == {
    position:"primary", agent:"opencode", provider:"opencode-go",
    model:"deepseek-v4.1-flash", effort:"max", modes:[]
  }
  and .chains[0].preset.IMPLEMENT_SPEC.primary == {
    agent:"opencode", provider:"opencode-go",
    model:"deepseek-v4.1-flash", effort:"max", modes:[]
  }
' >/dev/null 2>&1 \
  && ok "GET /v1/chains as root without SYS_PTRACE returns non-null slot and preset from the dev-user process" \
  || chains_fail "chains response code=$chains_code body=$chains_body"
! printf '%s' "$chains_body" | grep -qF -- "$CHAINS_SECRET" \
  && ! printf '%s' "$chains_body" | grep -qF -- "$CHAINS_PROMPT" \
  && ok "chains response carries neither the planted secret nor the planted prompt" \
  || chains_fail "chains response leaked a planted environment value"
chains_log="$(docker logs "$C_CHAINS" 2>&1 || true)"
! printf '%s\n' "$chains_log" | grep -qF -- "$CHAINS_SECRET" \
  && ! printf '%s\n' "$chains_log" | grep -qF -- "$CHAINS_PROMPT" \
  && ok "chains container log carries neither the planted secret nor the planted prompt" \
  || chains_fail "chains container log leaked a planted environment value"
chains_helper_out="$(chains_dev node \
  /usr/local/lib/dev-server/settings-api/chains-env-helper.mjs \
  /proc "$chains_agent_pid" 2>/dev/null)"
printf '%s' "$chains_helper_out" | jq -e --arg pid "$chains_agent_pid" '
  .[$pid].status == "ok"
  and .[$pid].env.DEV_ENV_AGENT_IMPLEMENT_SPEC == "opencode"
  and .[$pid].env.DEV_ENV_MODEL_IMPLEMENT_SPEC == "opencode-go/deepseek-v4.1-flash"
' >/dev/null 2>&1 \
  && ! printf '%s' "$chains_helper_out" | grep -qF -- "$CHAINS_SECRET" \
  && ! printf '%s' "$chains_helper_out" | grep -qF -- "$CHAINS_PROMPT" \
  && ok "helper output carries the allowlisted slot values and neither planted secret nor prompt" \
  || chains_fail "helper output mismatch or leaked a planted environment value: $(printf '%s' "$chains_helper_out" | head -c 400)"
chains_calls="$(chains_root cat "$CHAINS_T/hc-calls.log" 2>/dev/null || true)"
printf '%s\n' "$chains_calls" | grep -q '^get t540 ' \
  && ! printf '%s\n' "$chains_calls" | grep -q '^get t999 ' \
  && ok "production GET /v1/chains calls hc get only for the Stage terminal" \
  || chains_fail "hc get calls: $chains_calls"

finish
