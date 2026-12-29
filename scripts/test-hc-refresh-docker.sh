#!/usr/bin/env bash
# test-hc-refresh-docker.sh - settings API PATCHes refresh the hc core through
# the verified `hc server restart --fresh` path in a real container with
# default capabilities.
#
# The container is a throwaway from the local dev-server:<VERSION> image, with
# the image's own entrypoint, settings API, hc core and session env file. Root
# there has no SYS_PTRACE, so the kernel refuses it the dev user's
# /proc/<pid>/environ. The only stand-ins are the local hc wrapper that records
# calls and a lock holder for the blocked-refresh case.
#
# Without Docker or the image this SKIPs, except in CI, where it fails: the
# criterion is only proven there. HC_REFRESH_DOCKER_TEST_IMAGE names another
# image.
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
    bad "hc-refresh-docker did not run: $1 (CI must run it)"
  else
    echo "SKIP: hc-refresh-docker did not run: $1"
    skip=$((skip+1))
  fi
  finish
}

# Parsing logic shared with the in-container check and its local fixture.
snapshot_agent_awk='/^---$/ { last = cur; cur = ""; next } /^DEV_ENV_AGENT_GRILL=/ { cur = $0 } END { print last }'
parse_last_snapshot_agent() { awk "$snapshot_agent_awk" "$1"; }
snapshot_check_ok=1
got="$(parse_last_snapshot_agent <(printf '%s\n' \
  'DEV_ENV_AGENT_GRILL=old' '---' 'DEV_ENV_AGENT_GRILL=new' '---'))"
[ "$got" = 'DEV_ENV_AGENT_GRILL=new' ] \
  && ok "last_snapshot_agent reads the agent of the last complete snapshot" \
  || { bad "last_snapshot_agent fixture: expected DEV_ENV_AGENT_GRILL=new got '$got'"; snapshot_check_ok=0; }
got="$(parse_last_snapshot_agent <(printf '%s\n' \
  'DEV_ENV_AGENT_GRILL=old' '---' 'HOME=/config' '---'))"
[ -z "$got" ] \
  && ok "last_snapshot_agent returns empty when the last complete snapshot has no agent line" \
  || { bad "last_snapshot_agent empty fixture: expected empty got '$got'"; snapshot_check_ok=0; }
[ "$snapshot_check_ok" -eq 1 ] || finish

command -v docker >/dev/null 2>&1 || unavailable "no docker"
docker info >/dev/null 2>&1 || unavailable "docker daemon unavailable"
command -v jq >/dev/null 2>&1 || unavailable "no jq"
IMG="${HC_REFRESH_DOCKER_TEST_IMAGE:-dev-server:$(cat "$DIR/VERSION")}"
docker image inspect "$IMG" >/dev/null 2>&1 || unavailable "no local image $IMG"

C="devserver-hcrefresh-test-$(date +%s)-$$"
T=/config/hc-refresh-test
API_TOKEN="hcrefresh-token-fixture-453"
STATUS_OUT="/tmp/hc-refresh-docker-status.$$.json"
trap 'docker rm -f -v "$C" >/dev/null 2>&1 || true; rm -f "$STATUS_OUT"' EXIT

in_root() { docker exec "$C" "$@"; }
in_dev() {
  docker exec -u dev -e HOME=/config \
    -e PATH=/config/.local/bin:/usr/local/bin:/usr/bin:/bin "$C" "$@"
}
diagnose() {
  echo "--- container log"; docker logs --tail 80 "$C" 2>&1
  echo "--- hc calls"; in_root tail -n 60 "$T/hc-calls.log" 2>&1
  echo "--- restart snapshots"; in_root cat "$T/restart-env.log" 2>&1
  echo "--- status"; api_status 2>&1
  echo "--- status file"; in_root cat /run/dev-server/settings-api-status.json 2>&1
}
abort() { bad "$1"; diagnose; finish; }

api_curl() { # <method> <path> [json-body]
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    printf '%s' "$body" | docker exec -i "$C" curl -sS \
      -H "Authorization: Bearer $API_TOKEN" \
      -H 'Content-Type: application/json' \
      -X "$method" --data-binary @- "http://127.0.0.1:7322$path" 2>/dev/null
  else
    in_root curl -sS -H "Authorization: Bearer $API_TOKEN" -X "$method" \
      "http://127.0.0.1:7322$path" 2>/dev/null
  fi
}
api_status() { api_curl GET /v1/status; }
wait_api() {
  local i
  for i in $(seq 1 90); do
    if api_status | jq -e '.ok == true' >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  return 1
}
wait_status() { # <jq filter> [tries]
  local filter="$1" tries="${2:-60}" i body=""
  for i in $(seq 1 "$tries"); do
    body="$(api_status)"
    if printf '%s' "$body" | jq -e "$filter" >/dev/null 2>&1; then
      printf '%s' "$body" > "$STATUS_OUT"
      return 0
    fi
    sleep 1
  done
  printf '%s' "$body" > "$STATUS_OUT"
  return 1
}
wait_file() { # <container-path>
  local i
  for i in $(seq 1 60); do
    in_root test -f "$1" && return 0
    sleep 0.5
  done
  return 1
}
restart_count() {
  local n
  n="$(in_root sh -c "grep -c '^server restart --fresh\$' $T/hc-calls.log 2>/dev/null || true" | tr -d ' ')"
  printf '%s' "${n:-0}"
}
snapshot_count() { # <exact line>
  in_root sh -c "grep -c -x -F -- '$1' $T/restart-env.log 2>/dev/null || true" | tr -d ' '
}
last_snapshot_agent() {
  in_root sh -c "awk '$snapshot_agent_awk' $T/restart-env.log"
}
core_pid() { in_dev sh -c 'hc server status --json 2>/dev/null | jq -r ".pid // empty"'; }
open_terminal() { # <name> -> prints hc run JSON on stdout
  in_dev sh -c "cd $T && env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \
    hc run --bg --outlive-parent --cwd $T -- /bin/sh $T/terminal.sh $1"
}

echo "hc-refresh-docker: RUNNING a throwaway container from $IMG"
# Default capabilities: no --cap-add, --privileged or --security-opt.
docker run -d --name "$C" \
  -e DEVSERVER_API_TOKEN="$API_TOKEN" \
  -e SETTINGS_API_HC_TIMEOUT_MS=2000 \
  -e SETTINGS_API_HC_RETRY_MS=300 \
  -e SETTINGS_API_MODELS_DEV_URL="http://127.0.0.1:9/deploy-env.json" \
  -e SETTINGS_API_CLI_TIMEOUT_MS=1 \
  -e SETTINGS_API_MODELS_DEV_TIMEOUT_MS=1 \
  "$IMG" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 500 \
  --models-dev-timeout-ms 500 >/dev/null || { bad "docker run $IMG"; finish; }

# `docker run -d` returns early; sshd as PID 1 marks the end of boot.
booted=0
for _ in $(seq 1 120); do
  case "$(in_root ps -o args= -p 1 2>/dev/null || true)" in *sshd*) booted=1; break ;; esac
  sleep 2
done
[ "$booted" -eq 1 ] || abort "container did not finish booting"

caps="$(docker inspect --format '{{.HostConfig.Privileged}} {{json .HostConfig.CapAdd}}' "$C")"
capeff="$(in_root awk '/^CapEff:/ {print $2}' /proc/self/status)"
[ "$caps" = "false null" ] && [ -n "$capeff" ] && [ $(((0x$capeff >> 19) & 1)) -eq 0 ] \
  && ok "container runs with default capabilities, without SYS_PTRACE" \
  || abort "not default capabilities (privileged/capadd=$caps CapEff=$capeff)"

# Record every hc call and the clean env a restart receives, then run the same
# binary the refresh path runs.
docker exec -i "$C" bash -s -- "$T" <<'EOF' || abort "could not set up the throwaway"
set -e
T="$1"
mkdir -p "$T"
chmod 777 "$T"
test -x /config/.local/bin/herdr-core
: >"$T/hc-calls.log"
: >"$T/restart-env.log"
chmod 666 "$T/hc-calls.log" "$T/restart-env.log"
rm -f /config/.local/bin/hc
cat >/config/.local/bin/hc <<EOS
#!/bin/bash
printf '%s\n' "\$*" >>"$T/hc-calls.log"
if [ "\${1:-} \${2:-} \${3:-}" = "server restart --fresh" ]; then
  env | grep -E '^(DEV_ENV_|OPENAI_API_KEY=|HOME=|USER=|PATH=|DEVSERVER_)' | sort >> "$T/restart-env.log" || true
  printf '%s\n' '---' >> "$T/restart-env.log"
fi
exec -a hc /config/.local/bin/herdr-core "\$@"
EOS
chmod 755 /config/.local/bin/hc
cat >"$T/terminal.sh" <<'EOS'
#!/bin/sh
name="$1"
echo $$ > "/config/hc-refresh-test/$name.pid"
env > "/config/hc-refresh-test/$name.env"
sleep 300
EOS
chmod 755 "$T/terminal.sh"
EOF

wait_api || abort "settings API did not become healthy"
do_rev1="$(api_curl PATCH /v1/settings '{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}')"
[ "$(jq -r '.revision // empty' <<<"$do_rev1")" = 1 ] \
  && ok "settings API PATCH saves revision 1" \
  || abort "PATCH rev1: $do_rev1"
wait_status '.savedRevision == 1 and .publishedRevision == 1 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 30 \
  && ok "revision 1 background refresh reaches applied" \
  || abort "revision 1 status: $(cat "$STATUS_OUT" 2>/dev/null)"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' /run/dev-server/env \
  && in_root grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=opencode-go' /run/dev-server/env \
  && ok "session env file carries the new values for new SSH sessions" \
  || abort "session env file missing revision 1 values"
[ "$(restart_count)" = 1 ] \
  && ok "revision 1 restarts the hc core exactly once" \
  || abort "revision 1 restarts=$(restart_count)"
sleep 2
[ "$(restart_count)" = 1 ] \
  && ok "applied revision 1 does not restart the core again" \
  || abort "revision 1 restarted again: $(restart_count)"
in_root grep -qxF -- 'DEVSERVER_API_TOKEN=' /run/dev-server/env \
  && abort "API token leaked into the session env file" \
  || ok "API token stays out of the session env file"
in_root grep -q '^DEV_ENV_AGENT_GRILL=opencode$' "$T/restart-env.log" \
  && ok "refresh gave the hc core the session env values" \
  || abort "restart snapshot missing revision 1 values"
in_root grep -qxF -- "HOME=/config" "$T/restart-env.log" \
  && in_root grep -qxF -- 'USER=dev' "$T/restart-env.log" \
  && ok "hc clean env uses the dev user and volume home" \
  || abort "hc clean env identity missing"
! in_root grep -q '^DEVSERVER_' "$T/restart-env.log" \
  && ! in_root grep -qF -- "$API_TOKEN" "$T/restart-env.log" \
  && ok "hc clean env carries no DEVSERVER_* name or API token" \
  || abort "hc clean env leaked a DEVSERVER_* name or token"

pid="$(core_pid)"
[ -n "$pid" ] || abort "no hc core pid"
refused="$(in_root cat "/proc/$pid/environ" 2>&1 >/dev/null)" && refused=""
case "$refused" in
  *"Permission denied"*) ok "the kernel refuses root the core environ, so the refresh read it as dev" ;;
  *) abort "root was not refused the core environ ('$refused'): the test proves nothing" ;;
esac
in_dev cat "/proc/$pid/environ" >/dev/null \
  && ok "the dev user reads the core environ" \
  || abort "dev cannot read the core environ"

# Open an hc terminal on revision 1; it must stay alive after later refreshes.
old_json="$(open_terminal old)" || abort "could not open the earlier hc terminal"
old_addr="$(jq -r '.address // empty' <<<"$old_json")"
[ -n "$old_addr" ] && ok "earlier hc terminal opened on revision 1" \
  || abort "hc run did not return an address: $old_json"
wait_file "$T/old.pid" && wait_file "$T/old.env" || abort "earlier terminal did not start"
old_pid="$(in_root cat "$T/old.pid" | tr -d '[:space:]')"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' "$T/old.env" \
  && ok "earlier terminal inherited revision 1 values" \
  || abort "earlier terminal env missing revision 1 values"

do_rev2="$(api_curl PATCH /v1/settings '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}')"
[ "$(jq -r '.revision // empty' <<<"$do_rev2")" = 2 ] \
  && ok "settings API PATCH saves revision 2" \
  || abort "PATCH rev2: $do_rev2"
wait_status '.savedRevision == 2 and .publishedRevision == 2 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 30 \
  && ok "revision 2 background refresh reaches applied" \
  || abort "revision 2 status: $(cat "$STATUS_OUT" 2>/dev/null)"
[ "$(restart_count)" = 2 ] \
  && ok "revision 2 restarts the hc core exactly once" \
  || abort "revision 2 restarts=$(restart_count)"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' /run/dev-server/env \
  && in_root grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' /run/dev-server/env \
  && ok "session env file carries revision 2 values" \
  || abort "session env file missing revision 2 values"

in_root sh -c "kill -0 $old_pid 2>/dev/null" \
  && ok "earlier hc terminal is still alive after the refresh" \
  || abort "earlier hc terminal died (pid $old_pid)"
in_dev hc ls --json | jq -e --arg a "$old_addr" '.terminals | map(.address) | index($a) != null' >/dev/null 2>&1 \
  && ok "earlier hc terminal stays listed after the refresh" \
  || abort "earlier terminal disappeared from hc ls"
in_dev sh -c "tr '\0' '\n' < /proc/$old_pid/environ" | grep -qxF -- 'DEV_ENV_AGENT_GRILL=opencode' \
  && ok "earlier terminal process keeps its old environment" \
  || abort "earlier terminal environment changed"

new_json="$(open_terminal new)" || abort "could not open the new hc terminal"
new_addr="$(jq -r '.address // empty' <<<"$new_json")"
[ -n "$new_addr" ] || abort "new hc terminal did not open: $new_json"
wait_file "$T/new.pid" && wait_file "$T/new.env" || abort "new terminal did not start"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$T/new.env" \
  && in_root grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$T/new.env" \
  && ok "new hc terminal sees the new values" \
  || abort "new hc terminal env: $(in_root cat "$T/new.env" 2>&1 | head -40)"

out="$(in_dev doctor --section session-env 2>&1)"
printf '%s\n' "$out" | grep -q 'OK    hc core snapshot matches the session env file' \
  && ok "doctor as dev verifies the core snapshot" \
  || bad "doctor as dev: $out"
in_dev sudo -n cat /proc/1/environ >/dev/null \
  && ok "PID 1 environ stays readable through sudo" \
  || bad "PID 1 environ not readable through sudo"
pid="$(core_pid)"
[ -n "$pid" ] || abort "no live hc core pid for the root doctor check"
out="$(docker exec -e HOME=/config -e DOCTOR_HC_CORE_PID="$pid" "$C" doctor --section session-env 2>&1)"
printf '%s\n' "$out" | grep -qF 'SKIP  hc core snapshot stale check (core environ not readable by this user)' \
  && ! printf '%s\n' "$out" | grep -q 'Permission denied' \
  && ok "doctor as root skips the snapshot check instead of judging an empty environ" \
  || bad "doctor as root: $out"

# Status never contains the API token.
status_json="$(api_status)"
! grep -qF -- "$API_TOKEN" <<<"$status_json" \
  && ! in_root grep -qF -- "$API_TOKEN" /run/dev-server/settings-api-status.json \
  && ok "status response and status file carry no token" \
  || abort "status leaked the API token"

# Block the refresh lock: the API still answers and saves, status names the
# timeout problem, and later saves collapse into the latest revision.
docker exec -d "$C" sh -c "echo \$\$ > $T/lock-holder.pid; exec flock -x -o /config/.dev-server/hc-refresh-v2.lock sh -c 'echo held > $T/lock-held; sleep 30'"
wait_file "$T/lock-held" || abort "lock holder did not take the refresh lock"
do_rev3="$(api_curl PATCH /v1/settings '{"stages":{"GRILL":{"primary":{"agent":"claude-code"}}}}')"
[ "$(jq -r '.revision // empty' <<<"$do_rev3")" = 3 ] \
  && ok "PATCH succeeds while the hc refresh lock is blocked" \
  || abort "blocked PATCH rev3: $do_rev3"
wait_status '.savedRevision == 3 and .publishedRevision == 3 and .hcRefresh.state == "problem" and (.hcRefresh.reason // "" | contains("timed out"))' 30 \
  && ok "blocked refresh reports a timeout problem in status" \
  || abort "blocked status: $(cat "$STATUS_OUT" 2>/dev/null)"
api_curl GET /v1/settings >/dev/null 2>&1 \
  && ok "API still answers reads while the refresh is blocked" \
  || abort "GET settings failed while refresh blocked"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=claude-code' /run/dev-server/env \
  && ok "blocked refresh still publishes the session env" \
  || abort "session env missing blocked save"

do_rev4="$(api_curl PATCH /v1/settings '{"stages":{"GRILL":{"primary":{"agent":"codex"}}}}')"
do_rev5="$(api_curl PATCH /v1/settings '{"stages":{"GRILL":{"primary":{"agent":"grok-build"}}}}')"
[ "$(jq -r '.revision // empty' <<<"$do_rev4")" = 4 ] \
  && [ "$(jq -r '.revision // empty' <<<"$do_rev5")" = 5 ] \
  && ok "two quick saves during the block both commit" \
  || abort "quick saves rev4=$do_rev4 rev5=$do_rev5"
holder_pid="$(in_root cat "$T/lock-holder.pid" | tr -d '[:space:]')"
in_root sh -c "kill $holder_pid 2>/dev/null || true"
wait_status '.savedRevision == 5 and .publishedRevision == 5 and .hcRefresh.state == "applied" and .hcRefresh.reason == null' 40 \
  && ok "released lock lets the latest revision 5 apply" \
  || abort "after unlock status: $(cat "$STATUS_OUT" 2>/dev/null)"
in_root grep -qxF -- 'DEV_ENV_AGENT_GRILL=grok-build' /run/dev-server/env \
  && in_root grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=xai' /run/dev-server/env \
  && ok "session env file ends at the latest revision 5" \
  || abort "session env file not latest after quick saves"
[ "$(last_snapshot_agent)" = "DEV_ENV_AGENT_GRILL=grok-build" ] \
  && ok "last hc restart carries the latest revision" \
  || abort "last restart snapshot: $(last_snapshot_agent)"
for agent in opencode pi claude-code codex grok-build; do
  n="$(snapshot_count "DEV_ENV_AGENT_GRILL=$agent")"
  [ "${n:-0}" -le 1 ] || abort "agent $agent restarted twice in snapshots"
done
[ "$(snapshot_count 'DEV_ENV_AGENT_GRILL=opencode')" -ge 1 ] \
  && [ "$(snapshot_count 'DEV_ENV_AGENT_GRILL=pi')" -ge 1 ] \
  && [ "$(snapshot_count 'DEV_ENV_AGENT_GRILL=grok-build')" -ge 1 ] \
  && ok "each applied revision restarted the core at most once" \
  || abort "per-revision restart snapshots wrong: $(in_root cat "$T/restart-env.log")"
total_restarts="$(restart_count)"
[ "$total_restarts" -ge 3 ] && [ "$total_restarts" -le 4 ] \
  && ok "coalesced saves restarted the core once per applied revision" \
  || abort "unexpected total restarts: $total_restarts"
in_root sh -c "kill -0 $old_pid 2>/dev/null" \
  && ok "earlier hc terminal survives all later refreshes" \
  || abort "earlier hc terminal died after later refreshes"
pid="$(core_pid)"
out="$(in_dev doctor --section session-env 2>&1)"
printf '%s\n' "$out" | grep -q 'OK    hc core snapshot matches the session env file' \
  && ok "final core snapshot matches the final session env file" \
  || bad "final doctor as dev: $out"

log="$(docker logs "$C" 2>&1)"
case "$log" in
  *"environ: Permission denied"*) abort "container log carries the refused read" ;;
  *) ok "container log carries no refused environ read" ;;
esac
! grep -qF -- "$API_TOKEN" <<<"$log" \
  && ok "container log carries no API token" \
  || abort "container log leaked the API token"

finish
