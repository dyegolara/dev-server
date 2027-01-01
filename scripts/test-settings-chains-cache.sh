#!/usr/bin/env bash
# test-settings-chains-cache.sh - GET /v1/chains: in-memory 10s cache,
# shared in-flight reads, hc process-group timeout, sanitized 503s and
# read-only behavior.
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
FIX="$(mktemp -d /tmp/test-settings-chains-cache.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
. "$DIR/scripts/lib/chains-test-helpers.sh"

pid_running() { # <pid>
  local pid="$1" state
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  state="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null || true)"
  [ "$state" != "Z" ]
}

settings_test_cleanup_hook() {
  local f pid
  for f in "$FIX"/hc-hang-*.pid; do
    [ -f "$f" ] || continue
    pid="$(cat "$f" 2>/dev/null || true)"
    [ -n "$pid" ] || continue
    if pid_running "$pid"; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  return 0
}
settings_test_cleanup_on_exit "$FIX"

chains_test_isolate_env

mkdir -p "$FIX/home" "$FIX/cleanbin" "$FIX/hc/bin" "$FIX/hc/get" \
  "$FIX/hc/get_fail" "$FIX/hc/get_malformed" "$FIX/hc/get_hang" \
  "$FIX/proc" "$FIX/repos" "$FIX/worktrees" "$FIX/volume/run" \
  "$FIX/default-volume/run"
printf '{"hcRefreshRevision":0}\n' > "$FIX/volume/run/dev-env-state.json"
printf '{"hcRefreshRevision":0}\n' > "$FIX/default-volume/run/dev-env-state.json"
export HOME="$FIX/home"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"
TOKEN='tok-fixture-533-cache'
PLANTED_PROMPT='prompt-fixture-533-secret'
PLANTED_KEY='sk-fixture533-provider-key'
PLANTED_OUTPUT='terminal-output-fixture-533'
PLANTED_RESUME='resume-command-fixture-533'
PLANTED_CMD='command-line-fixture-533'
RAW_LS_ERROR='raw-ls-error-fixture-533'
RAW_GET_ERROR='raw-get-error-fixture-533'
RAW_TIMEOUT_ERROR='raw-timeout-error-fixture-533'
SENSITIVE+=("$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_LS_ERROR" "$RAW_GET_ERROR" \
  "$RAW_TIMEOUT_ERROR")

chains_test_stub_tools

WT_MAIN="$(make_repo repo-cache 'https://github.com/fixture-owner/repo-cache.git' feat/cache)"

# Fake hc: reads ls.json, get/<address>.json and an empty terminal read;
# control files under $FIX/hc make ls fail/malformed/delay/hang, a single get
# fail/malformed/hang or a read fail. Every call is logged so tests can assert
# only read-only ls/get/read calls happen.
cat > "$FIX/hc/bin/hc" <<EOF
#!/usr/bin/env bash
set -u
HC_DIR="$FIX/hc"
printf '%s\n' "\$*" >> "\$HC_DIR/calls.log"
case "\${1:-}" in
  ls)
    if [ "\${2:-}" != --json ] || [ "\${3:-}" != --all ]; then
      printf '%s\n' "\$*" >> "\$HC_DIR/unexpected.log"
      exit 4
    fi
    if [ -f "\$HC_DIR/ls_hang" ]; then
      printf 'hc stuck $RAW_TIMEOUT_ERROR token=$PLANTED_KEY\n' >&2
      printf '%s\n' "\$\$" > "$FIX/hc-hang-ls-main.pid"
      ( trap '' TERM; sleep 300 ) &
      printf '%s\n' "\$!" > "$FIX/hc-hang-ls-child.pid"
      sleep 300
      exit 0
    fi
    if [ -f "\$HC_DIR/ls_fail" ]; then
      cat "\$HC_DIR/ls_fail" >&2
      exit 7
    fi
    if [ -f "\$HC_DIR/ls_malformed" ]; then
      cat "\$HC_DIR/ls_malformed"
      exit 0
    fi
    if [ -f "\$HC_DIR/ls_delay" ]; then
      sleep 0.25
    fi
    cat "\$HC_DIR/ls.json"
    exit 0
    ;;
  get)
    addr="\${2:-}"
    if [ "\${3:-}" != --json ]; then
      printf '%s\n' "\$*" >> "\$HC_DIR/unexpected.log"
      exit 4
    fi
    if [ -f "\$HC_DIR/get_hang/\$addr" ]; then
      printf 'hc get stuck $RAW_TIMEOUT_ERROR token=$PLANTED_KEY\n' >&2
      printf '%s\n' "\$\$" > "$FIX/hc-hang-get-main.pid"
      ( trap '' TERM; sleep 300 ) &
      printf '%s\n' "\$!" > "$FIX/hc-hang-get-child.pid"
      sleep 300
      exit 0
    fi
    if [ -f "\$HC_DIR/get_fail/\$addr" ]; then
      cat "\$HC_DIR/get_fail/\$addr" >&2
      exit 1
    fi
    if [ -f "\$HC_DIR/get_malformed/\$addr" ]; then
      cat "\$HC_DIR/get_malformed/\$addr"
      exit 0
    fi
    if [ -f "\$HC_DIR/get/\$addr.json" ]; then
      cat "\$HC_DIR/get/\$addr.json"
      exit 0
    fi
    printf 'hc: address not found\n' >&2
    exit 1
    ;;
  read)
    addr="\${2:-}"
    if [ -z "\$addr" ] || [ "\${3:-}" != --json ] \
      || [ "\${4:-}" != --lines ] || [ "\${5:-}" != 500 ]; then
      printf '%s\n' "\$*" >> "\$HC_DIR/unexpected.log"
      exit 4
    fi
    if [ -f "\$HC_DIR/read_fail/\$addr" ]; then
      cat "\$HC_DIR/read_fail/\$addr" >&2
      exit 1
    fi
    printf '{"text":"","complete":true,"how":"stitched"}\n'
    exit 0
    ;;
  *)
    printf '%s\n' "\$*" >> "\$HC_DIR/unexpected.log"
    exit 4
    ;;
esac
EOF
chmod 755 "$FIX/hc/bin/hc"

reset_hc() {
  rm -rf "$FIX/hc/get" "$FIX/hc/get_fail" "$FIX/hc/get_malformed" \
    "$FIX/hc/get_hang" "$FIX/hc/read_fail" "$FIX/proc"
  mkdir -p "$FIX/hc/get" "$FIX/hc/get_fail" "$FIX/hc/get_malformed" \
    "$FIX/hc/get_hang" "$FIX/hc/read_fail" "$FIX/proc"
  rm -f "$FIX/hc/ls_fail" "$FIX/hc/ls_malformed" "$FIX/hc/ls_hang" \
    "$FIX/hc/ls_delay" "$FIX/hc/unexpected.log" "$FIX"/hc-hang-*.pid
  printf '{"hidden_finished":0,"terminals":[]}\n' > "$FIX/hc/ls.json"
  : > "$FIX/hc/calls.log"
}

seed_working_chain() { # <spec> <addr> <created_ms> <base-pid> <stage-kebab> [worktree]
  local spec="$1" addr="$2" created="$3" base="$4" stage="$5" wt="${6:-$WT_MAIN}"
  add_terminal "$addr" "chain-$spec-$stage" "$wt" live "$created" "$base" "$((base + 2))"
  mkdir -p "$FIX/proc/$base" "$FIX/proc/$((base + 1))" "$FIX/proc/$((base + 2))"
  printf '%s (fixture) S 1 1 1 1 0 -1 0 0 0 0 0 0 0 20 0 0 0 0 0\n' "$base" \
    > "$FIX/proc/$base/stat"
  printf '%s (fixture) S %s 1 1 1 0 -1 0 0 0 0 0 0 0 20 0 0 0 0 0\n' "$((base + 1))" "$base" \
    > "$FIX/proc/$((base + 1))/stat"
  printf '%s (fixture) S %s 1 1 1 0 -1 0 0 0 0 0 0 0 20 0 0 0 0 0\n' "$((base + 2))" "$((base + 1))" \
    > "$FIX/proc/$((base + 2))/stat"
  : > "$FIX/proc/$base/cmdline"
  : > "$FIX/proc/$base/environ"
  printf '/bin/bash\0/tmp/skillbook-chain-%s/launch.sh\0' "$spec" \
    > "$FIX/proc/$((base + 1))/cmdline"
  : > "$FIX/proc/$((base + 1))/environ"
  printf '/usr/local/bin/opencode\0' > "$FIX/proc/$((base + 2))/cmdline"
  : > "$FIX/proc/$((base + 2))/environ"
}

HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
HTTP_TIME_MS=0
LAST_BG_PID=""
start_timed_request() { # <out-prefix> <path>
  local out="$1" path="$2"
  (
    local start end code
    start="$(date +%s%N)"
    code="$(curl -sS --max-time 6 -o "$out.body" -w '%{http_code}' \
      -H "Authorization: Bearer $TOKEN" \
      "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
    end="$(date +%s%N)"
    printf '%s' "$code" > "$out.code"
    printf '%s' "$(( (end - start) / 1000000 ))" > "$out.ms"
  ) &
  LAST_BG_PID=$!
  settings_test_track_pid "$LAST_BG_PID"
}

hc_count() { # <line-regex>
  local n
  n="$(grep -cE -- "$1" "$FIX/hc/calls.log" 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}

wait_pid_file() { # <file> [attempts]
  local file="$1" attempts="${2:-50}" n=0
  while [ "$n" -lt "$attempts" ]; do
    [ -s "$file" ] && return 0
    sleep 0.02
    n=$((n + 1))
  done
  return 1
}

wait_pid_gone() { # <pid> [attempts]
  local pid="$1" attempts="${2:-60}" n=0
  while [ "$n" -lt "$attempts" ]; do
    if ! pid_running "$pid"; then return 0; fi
    sleep 0.05
    n=$((n + 1))
  done
  return 1
}

volume_snapshot() {
  find "$FIX/volume" -type f -print0 \
    | LC_ALL=C sort -z | xargs -0 -r sha256sum
  find "$FIX/volume" -type d | LC_ALL=C sort
}
NOW_MS="$("$NODE_BIN" -e 'process.stdout.write(String(Date.now()))')"
MIN=60000
DAY=86400000
CACHE_TTL_MS=300
HC_TIMEOUT_MS=800

# ---- main API process with short CLI cache TTL and hc timeout --------------
# Poison the deploy env with guessed chain override names; CLI flags must win
# and unknown env names must have no effect.
reset_hc
LOG="$FIX/server.log"
ACTIVE_PID=""
PORT=""
if ! settings_api_start ACTIVE_PID PORT "$LOG" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
  HOME="$FIX/home" \
  DEVSERVER_USER=dev \
  DEVSERVER_API_TOKEN="$TOKEN" \
  SETTINGS_API_CHAINS_CACHE_TTL_MS=1 \
  SETTINGS_API_CHAINS_HC_TIMEOUT_MS=1 \
  CHAINS_CACHE_TTL_MS=1 \
  CHAINS_HC_TIMEOUT_MS=1 \
  CHAINS_PROC_ROOT="$FIX/evil-proc" \
  SETTINGS_API_CHAINS_PROC_ROOT="$FIX/evil-proc" \
  PATH="$FIX/cleanbin:/usr/local/bin:/usr/bin:/bin" \
  -- \
  --volume-root "$FIX/volume" \
  --version-file "$FIX/version" \
  --entrypoint "$DIR/entrypoint.sh" \
  --status-file "$FIX/volume/run/settings-api-status.json" \
  --session-env-file "$FIX/volume/run/env" \
  --session-env-state "$FIX/volume/run/dev-env-state.json" \
  --hc-refresh-lock-file "$FIX/volume/run/hc-refresh-v2.lock" \
  --read-token-mirror-file "$FIX/api-read-token" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 200 \
  --models-dev-timeout-ms 200 \
  --chains-proc-root "$FIX/proc" \
  --chains-cache-ttl-ms "$CACHE_TTL_MS" \
  --chains-hc-timeout-ms "$HC_TIMEOUT_MS" \
  --test-harness --hc-binary "$FIX/hc/bin/hc"; then
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi

# ---- 1. cache window, shared default/all snapshot, checkedAt, expiry -------
echo "== cache: default/all share one read, checkedAt, expiry after TTL =="
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
add_terminal t701 chain-701-create-pr "$WT_MAIN" finished "$((NOW_MS - 10 * DAY))" 7200 0

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/cache-default.json"
first_code="$HTTP_CODE"
do_request GET '/v1/chains?all=true' "$TOKEN"
cp "$HTTP_BODY" "$FIX/cache-all.json"
second_code="$HTTP_CODE"
[ "$first_code" = 200 ] \
  && jq -e '[.chains[].spec] == [700] and .chains[0].state == "working"' \
    "$FIX/cache-default.json" >/dev/null 2>&1 \
  && ok "first chains request returns 200 with the recent working chain" \
  || bad "first chains request: code=$first_code body=$(redact "$(cat "$FIX/cache-default.json" 2>/dev/null)")"
OLD_CHECKED="$(jq -r '.checkedAt // ""' "$FIX/cache-default.json" 2>/dev/null || true)"
[ "$second_code" = 200 ] \
  && jq --arg checked "$OLD_CHECKED" \
    '[.chains[].spec] == [700,701] and .checkedAt == $checked' \
    "$FIX/cache-all.json" >/dev/null 2>&1 \
  && ok "?all=true within the window reuses the snapshot checkedAt and applies only its own filter" \
  || bad "all=true cached snapshot: code=$second_code body=$(redact "$(cat "$FIX/cache-all.json" 2>/dev/null)")"
[ "$(hc_count '^ls ')" = 1 ] && [ "$(hc_count '^get ')" = 2 ] \
  && ok "two requests within the cache window cause one hc ls and one get per terminal" \
  || bad "hc reads inside cache window: ls=$(hc_count '^ls ') get=$(hc_count '^get ')"
assert_hc_read_only "cached default/all"

sleep 0.5
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/cache-expired.json"
NEW_CHECKED="$(jq -r '.checkedAt // ""' "$FIX/cache-expired.json" 2>/dev/null || true)"
[ "$HTTP_CODE" = 200 ] && [ "$(hc_count '^ls ')" = 2 ] \
  && [ -n "$NEW_CHECKED" ] && [ "$NEW_CHECKED" != "$OLD_CHECKED" ] \
  && ok "after the cache window a new hc read happens with a new checkedAt" \
  || bad "cache expiry: code=$HTTP_CODE ls=$(hc_count '^ls ') checked old=$OLD_CHECKED new=$NEW_CHECKED"

# ---- 2. concurrent requests share one in-flight read ----------------------
echo "== single-flight: concurrent requests share one in-flight read =="
sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
: > "$FIX/hc/ls_delay"
CONC_PIDS=()
for i in 1 2 3 4; do
  if [ $((i % 2)) -eq 0 ]; then
    path='/v1/chains?all=true'
  else
    path='/v1/chains'
  fi
  start_timed_request "$FIX/conc$i" "$path"
  CONC_PIDS+=("$LAST_BG_PID")
done
for pid in "${CONC_PIDS[@]}"; do
  wait "$pid" 2>/dev/null || true
done
all_200=1
for i in 1 2 3 4; do
  [ "$(cat "$FIX/conc$i.code" 2>/dev/null || true)" = 200 ] || all_200=0
done
[ "$all_200" = 1 ] \
  && ok "four concurrent chains requests all answer 200" \
  || bad "concurrent codes: $(for i in 1 2 3 4; do cat "$FIX/conc$i.code" 2>/dev/null; printf ' '; done)"
checked_list="$(for i in 1 2 3 4; do jq -r '.checkedAt // ""' "$FIX/conc$i.body" 2>/dev/null; done | sort -u)"
[ "$(printf '%s\n' "$checked_list" | wc -l | tr -d ' ')" = 1 ] && [ -n "$checked_list" ] \
  && ok "concurrent requests share one snapshot checkedAt" \
  || bad "concurrent checkedAt values: $checked_list"
[ "$(hc_count '^ls ')" = 1 ] && [ "$(hc_count '^get ')" = 1 ] \
  && ok "concurrent requests cause one in-flight hc read" \
  || bad "concurrent hc reads: ls=$(hc_count '^ls ') get=$(hc_count '^get ')"
assert_hc_read_only "concurrent read"
rm -f "$FIX/hc/ls_delay"

# ---- 3. hc get timeout does not hang or hide good chains -------------------
echo "== hc get timeout: good chain survives, get call is cut off =="
sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
add_terminal t702 chain-702-create-pr "$WT_MAIN" live "$((NOW_MS - 5 * MIN))" 7300 0
: > "$FIX/hc/get_hang/t702"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/get-timeout.json"
cp_time="$HTTP_TIME_MS"
[ "$HTTP_CODE" = 200 ] \
  && jq -e '[.chains[].spec] == [700]' "$FIX/get-timeout.json" >/dev/null 2>&1 \
  && ok "a hung hc get times out and does not hide the good chain" \
  || bad "get timeout response: code=$HTTP_CODE body=$(redact "$(cat "$FIX/get-timeout.json" 2>/dev/null)")"
[ "$cp_time" -ge 600 ] && [ "$cp_time" -le 4000 ] \
  && ok "hc get was cut off by the configured timeout (${cp_time}ms)" \
  || bad "hc get timeout elapsed ${cp_time}ms outside 600..4000"
wait_pid_file "$FIX/hc-hang-get-main.pid" && wait_pid_file "$FIX/hc-hang-get-child.pid" \
  && get_main_pid="$(cat "$FIX/hc-hang-get-main.pid")" \
  && get_child_pid="$(cat "$FIX/hc-hang-get-child.pid")" \
  && wait_pid_gone "$get_main_pid" && wait_pid_gone "$get_child_pid" \
  && ok "timed-out hc get process group (main and pipe-holding child) is gone" \
  || bad "hc get timeout left a process or never recorded pids"
assert_no_secrets_in "get timeout response/log carry no raw hc error text" \
  "$FIX/get-timeout.json" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
assert_no_secrets_in "server log carries no timeout error text" \
  "$LOG" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
assert_hc_read_only "get timeout"

# ---- 4. no chains 200 []; hc down 503 sanitized; other routes answer ------
echo "== no chains 200 []; hc down 503 sanitized; other routes answer =="
sleep 0.5
reset_hc
do_request GET /v1/chains "$TOKEN"
[ "$HTTP_CODE" = 200 ] \
  && jq -e '. | keys | sort == ["chains","checkedAt"]' "$HTTP_BODY" >/dev/null 2>&1 \
  && jq -e '.chains == []' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "a valid hc read with no Chains is 200 with chains []" \
  || bad "empty chain list: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

sleep 0.5
printf 'hc daemon exploded %s token=%s prompt=%s\n' \
  "$RAW_LS_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT" > "$FIX/hc/ls_fail"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/down-exit.json"
[ "$HTTP_CODE" = 503 ] \
  && jq -e '.error == "hc ls failed (exit 7)" and .problem == "hc ls failed (exit 7)" and (has("chains") | not)' \
    "$FIX/down-exit.json" >/dev/null 2>&1 \
  && ok "hc nonzero exit answers 503 with a short fixed sanitized reason, never an empty list" \
  || bad "hc exit 503: code=$HTTP_CODE body=$(redact "$(cat "$FIX/down-exit.json" 2>/dev/null)")"
assert_no_secrets_in "503 exit response carries no raw hc error text" \
  "$FIX/down-exit.json" "$RAW_LS_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT"

do_request GET /v1/status "$TOKEN"
[ "$HTTP_CODE" = 200 ] && jq -e '.ok == true and (.version | type == "string")' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "GET /v1/status still answers 200 while hc is down" \
  || bad "status while hc down: code=$HTTP_CODE"
do_request GET /v1/settings "$TOKEN"
[ "$HTTP_CODE" = 200 ] && jq -e '.stages | type == "object"' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "GET /v1/settings still answers 200 while hc is down" \
  || bad "settings while hc down: code=$HTTP_CODE"

rm -f "$FIX/hc/ls_fail"
do_request GET /v1/chains "$TOKEN"
[ "$HTTP_CODE" = 200 ] && jq -e '.chains == []' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "a failed read is not cached: next request recovers immediately" \
  || bad "chains recovery after failure: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

sleep 0.5
printf '{broken %s %s' "$RAW_LS_ERROR" "$PLANTED_OUTPUT" > "$FIX/hc/ls_malformed"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/down-malformed.json"
[ "$HTTP_CODE" = 503 ] \
  && jq -e '.problem == "hc ls returned invalid JSON" and .error == "hc ls returned invalid JSON" and (has("chains") | not)' \
    "$FIX/down-malformed.json" >/dev/null 2>&1 \
  && ok "malformed hc ls JSON answers 503 with a short fixed reason" \
  || bad "hc malformed 503: code=$HTTP_CODE body=$(redact "$(cat "$FIX/down-malformed.json" 2>/dev/null)")"
assert_no_secrets_in "503 malformed response/log carry no raw hc text" \
  "$FIX/down-malformed.json" "$RAW_LS_ERROR" "$PLANTED_OUTPUT"
assert_no_secrets_in "server log carries no raw hc malformed text" \
  "$LOG" "$RAW_LS_ERROR" "$PLANTED_OUTPUT"
rm -f "$FIX/hc/ls_malformed"

echo "== stuck hc ls: timeout, status answers meanwhile, process group killed =="
: > "$FIX/hc/ls_hang"
start_timed_request "$FIX/hang" "/v1/chains"
HANG_PID="$LAST_BG_PID"
sleep 0.15
do_request GET /v1/status "$TOKEN"
status_code="$HTTP_CODE"
status_ms="$HTTP_TIME_MS"
[ "$status_code" = 200 ] && [ "$status_ms" -lt 600 ] \
  && ok "GET /v1/status answers promptly (${status_ms}ms) while a chains read is stuck" \
  || bad "status while chains stuck: code=$status_code elapsed=${status_ms}ms"
wait "$HANG_PID" 2>/dev/null || true
hang_code="$(cat "$FIX/hang.code" 2>/dev/null || true)"
hang_ms="$(cat "$FIX/hang.ms" 2>/dev/null || true)"
hang_problem="$(jq -r '.problem // ""' "$FIX/hang.body" 2>/dev/null || true)"
[ "$hang_code" = 503 ] && [ "$hang_problem" = "hc ls timed out" ] \
  && jq -e '.error == "hc ls timed out" and (has("chains") | not)' "$FIX/hang.body" >/dev/null 2>&1 \
  && ok "stuck hc ls answers 503 with the fixed timeout reason" \
  || bad "stuck hc ls: code=$hang_code body=$(redact "$(cat "$FIX/hang.body" 2>/dev/null)")"
[ -n "$hang_ms" ] && [ "$hang_ms" -ge 600 ] && [ "$hang_ms" -le 4000 ] \
  && ok "stuck hc ls was cut off by the configured timeout (${hang_ms}ms)" \
  || bad "stuck hc ls elapsed ${hang_ms}ms outside 600..4000"
assert_no_secrets_in "timeout response/log carry no raw hc error text" \
  "$FIX/hang.body" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
assert_no_secrets_in "server log carries no timeout error text" \
  "$LOG" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
wait_pid_file "$FIX/hc-hang-ls-main.pid" && wait_pid_file "$FIX/hc-hang-ls-child.pid" \
  && ls_main_pid="$(cat "$FIX/hc-hang-ls-main.pid")" \
  && ls_child_pid="$(cat "$FIX/hc-hang-ls-child.pid")" \
  && wait_pid_gone "$ls_main_pid" && wait_pid_gone "$ls_child_pid" \
  && ok "timed-out hc ls process group (main and pipe-holding child) is gone" \
  || bad "hc ls timeout left a process or never recorded pids"
assert_hc_read_only "stuck hc ls"
rm -f "$FIX/hc/ls_hang" "$FIX"/hc-hang-*.pid

# ---- 4b. every chain read fails -> sanitized 503 ---------------------------
echo "== hc get/read failure for every Chain answers 503, never 200 [] =="
sleep 0.5
reset_hc
add_terminal t710 chain-710-implement-spec "$WT_MAIN" live "$((NOW_MS - 4 * MIN))" 7500 0
add_terminal t711 chain-711-create-pr "$WT_MAIN" live "$((NOW_MS - 3 * MIN))" 7600 0
printf 'hc get exploded %s %s token=%s\n' \
  "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY" > "$FIX/hc/get_fail/t710"
printf 'hc get exploded %s %s token=%s\n' \
  "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY" > "$FIX/hc/get_fail/t711"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/all-get-fail.json"
[ "$HTTP_CODE" = 503 ] \
  && jq -e '.error == "hc could not read any Chain" and .problem == "hc could not read any Chain" and (has("chains") | not)' \
    "$FIX/all-get-fail.json" >/dev/null 2>&1 \
  && ok "all chain hc get failures answer 503 with a sanitized reason, not 200 []" \
  || bad "all get fail: code=$HTTP_CODE body=$(redact "$(cat "$FIX/all-get-fail.json" 2>/dev/null)")"
assert_no_secrets_in "all-get-fail response carries no raw hc error or planted secret" \
  "$FIX/all-get-fail.json" "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY"
assert_no_secrets_in "server log carries no raw hc get text after all-get-fail" \
  "$LOG" "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY"
assert_hc_read_only "all get fail"

sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
printf 'hc read exploded %s token=%s\n' "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY" \
  > "$FIX/hc/read_fail/t700"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/all-read-fail.json"
[ "$HTTP_CODE" = 503 ] \
  && jq -e '.error == "hc could not read any Chain" and .problem == "hc could not read any Chain" and (has("chains") | not)' \
    "$FIX/all-read-fail.json" >/dev/null 2>&1 \
  && ok "all running chain hc read failures answer 503 with a sanitized reason, not 200 []" \
  || bad "all read fail: code=$HTTP_CODE body=$(redact "$(cat "$FIX/all-read-fail.json" 2>/dev/null)")"
assert_no_secrets_in "all-read-fail response carries no raw hc error or planted secret" \
  "$FIX/all-read-fail.json" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
assert_no_secrets_in "server log carries no raw hc read text after all-read-fail" \
  "$LOG" "$RAW_TIMEOUT_ERROR" "$PLANTED_KEY"
assert_hc_read_only "all read fail"

# ---- 4c. hc refresh lock: held lock answers 503 immediately with no hc calls -
echo "== hc refresh lock: held lock answers 503 with no hc calls =="
LOCK_FILE="$FIX/volume/run/hc-refresh-v2.lock"
LOCK_HOLDER=""
cat > "$FIX/lock-holder.sh" <<'EOF'
#!/usr/bin/env bash
exec 9>>"$1" || exit 1
flock -x 9 || exit 1
echo $$ > "$2"
: > "$3"
while [ ! -f "$4" ]; do sleep 0.02; done
EOF
cat > "$FIX/inherit-holder.sh" <<'EOF'
#!/usr/bin/env bash
exec 9>>"$1" || exit 1
flock -n 9 || exit 1
sh -c 'echo $$ > "$1"; : > "$2"; exec sleep 30' _ "$2" "$3" &
exit 0
EOF
start_lock_holder() { # <lock-file> <tag>
  local lock="$1" tag="$2" n=0
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  rm -f "$FIX/$tag-held" "$FIX/$tag-release" "$FIX/$tag.pid"
  bash "$FIX/lock-holder.sh" "$lock" "$FIX/$tag.pid" "$FIX/$tag-held" "$FIX/$tag-release" &
  LOCK_HOLDER=$!
  settings_test_track_pid "$LOCK_HOLDER"
  while [ "$n" -lt 100 ] && [ ! -f "$FIX/$tag-held" ]; do sleep 0.02; n=$((n+1)); done
  [ -f "$FIX/$tag-held" ]
}
stop_lock_holder() { # <tag>
  local tag="$1"
  : > "$FIX/$tag-release"
  if [ -n "$LOCK_HOLDER" ]; then
    wait "$LOCK_HOLDER" 2>/dev/null || true
  fi
  LOCK_HOLDER=""
}
start_inherit_holder() { # <lock-file> <tag>
  local lock="$1" tag="$2" n=0 cpid
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  rm -f "$FIX/$tag-held" "$FIX/$tag.pid"
  bash "$FIX/inherit-holder.sh" "$lock" "$FIX/$tag.pid" "$FIX/$tag-held"
  while [ "$n" -lt 100 ] && [ ! -f "$FIX/$tag-held" ]; do sleep 0.02; n=$((n+1)); done
  cpid="$(cat "$FIX/$tag.pid" 2>/dev/null || true)"
  [ -n "$cpid" ] && settings_test_track_pid "$cpid"
  [ -f "$FIX/$tag-held" ]
}
stop_inherit_holder() { # <tag>
  local cpid
  cpid="$(cat "$FIX/$1.pid" 2>/dev/null || true)"
  [ -n "$cpid" ] && kill "$cpid" 2>/dev/null || true
  sleep 0.1
}

sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
if start_lock_holder "$LOCK_FILE" flush; then
  do_request GET /v1/chains "$TOKEN"
  cp "$HTTP_BODY" "$FIX/lock-held.json"
  held_ms="$HTTP_TIME_MS"
  [ "$HTTP_CODE" = 503 ] \
    && jq -e '.error == "hc refresh in progress" and .problem == "hc refresh in progress" and (has("chains") | not)' \
      "$FIX/lock-held.json" >/dev/null 2>&1 \
    && ok "held hc refresh lock answers 503 with a short sanitized reason" \
    || bad "held lock response: code=$HTTP_CODE body=$(redact "$(cat "$FIX/lock-held.json" 2>/dev/null)")"
  [ "$held_ms" -lt 1500 ] \
    && ok "held lock answers immediately without waiting (${held_ms}ms)" \
    || bad "held lock waited ${held_ms}ms"
  [ ! -s "$FIX/hc/calls.log" ] \
    && ok "held lock makes no hc ls/get/read calls" \
    || bad "held lock still called hc: $(cat "$FIX/hc/calls.log" 2>/dev/null)"
  stop_lock_holder flush
  sleep 0.05
  do_request GET /v1/chains "$TOKEN"
  [ "$HTTP_CODE" = 200 ] && jq -e '[.chains[].spec] == [700]' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "released refresh lock lets the next request read hc again" \
    || bad "after lock release: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
else
  bad "could not start the hc refresh lock holder"
fi

echo "== hc refresh lock: inherited-fd holder is still honoured =="
sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
if start_inherit_holder "$LOCK_FILE" inherit; then
  do_request GET /v1/chains "$TOKEN"
  [ "$HTTP_CODE" = 503 ] && [ ! -s "$FIX/hc/calls.log" ] \
    && ok "an inherited-fd refresh lock answers 503 with no hc calls" \
    || bad "inherited-fd lock: code=$HTTP_CODE hc_calls=$(wc -l < "$FIX/hc/calls.log" 2>/dev/null || echo 0)"
  stop_inherit_holder inherit
else
  bad "could not start the inherited-fd lock holder"
fi
sleep 0.5

# ---- 5. one unreadable chain does not hide good chains --------------------
echo "== unreadable chain containment =="
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
add_terminal t703 chain-703-create-pr "$WT_MAIN" live "$((NOW_MS - 2 * MIN))" 7400 0
printf 'hc get exploded %s %s token=%s\n' \
  "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY" > "$FIX/hc/get_fail/t703"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/unreadable.json"
[ "$HTTP_CODE" = 200 ] && jq -e '[.chains[].spec] == [700]' "$FIX/unreadable.json" >/dev/null 2>&1 \
  && ok "an unreadable chain is contained and the good chain is still returned" \
  || bad "unreadable chain: code=$HTTP_CODE body=$(redact "$(cat "$FIX/unreadable.json" 2>/dev/null)")"
assert_no_secrets_in "response carries no raw hc get error or planted secret" \
  "$FIX/unreadable.json" "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY"
assert_no_secrets_in "server log carries no raw hc get error or planted secret" \
  "$LOG" "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY"
assert_hc_read_only "unreadable chain"

# ---- 6. read-only, in-memory cache, no secrets, no GitHub ----------------
echo "== read-only: no DB/file/worktree/hc writes, no GitHub, no planted secrets =="
sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
jq --arg prompt "$PLANTED_PROMPT" --arg key "$PLANTED_KEY" \
  --arg out "$PLANTED_OUTPUT" --arg resume "$PLANTED_RESUME" --arg cmd "$PLANTED_CMD" '
  .title = $prompt
  | .labels = {title:$out, resume:$resume}
  | .reason = $resume
  | .output = $out
  | .foreground.argv = [$cmd, $prompt, $key]
' "$FIX/hc/get/t700.json" > "$FIX/hc/get/t700.tmp" \
  && mv "$FIX/hc/get/t700.tmp" "$FIX/hc/get/t700.json"
printf '/bin/bash\0/tmp/skillbook-chain-700/launch.sh\0%s\0%s\0%s\0' \
  "$PLANTED_CMD" "$PLANTED_PROMPT" "$PLANTED_KEY" > "$FIX/proc/7101/cmdline"
printf 'PLANTED_PROMPT=%s\0PLANTED_KEY=%s\0RESUME=%s\0OUTPUT=%s\0' \
  "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_RESUME" "$PLANTED_OUTPUT" \
  > "$FIX/proc/7101/environ"
rm -f "$FIX/gh-calls.log"
volume_before="$(volume_snapshot)"
repos_before="$(repo_snapshot)"
git_status_before="$(GIT_OPTIONAL_LOCKS=0 git -C "$WT_MAIN" status --porcelain)"
head_before="$(git -C "$WT_MAIN" rev-parse HEAD)"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/readonly-first.json"
first_code="$HTTP_CODE"
do_request GET '/v1/chains?all=true' "$TOKEN"
cp "$HTTP_BODY" "$FIX/readonly-second.json"
second_code="$HTTP_CODE"

[ "$first_code" = 200 ] && [ "$second_code" = 200 ] \
  && jq -e '[.chains[].spec] == [700]' "$FIX/readonly-first.json" >/dev/null 2>&1 \
  && jq -e '[.chains[].spec] == [700]' "$FIX/readonly-second.json" >/dev/null 2>&1 \
  && ok "read-only fixture returns the working chain for both cached requests" \
  || bad "read-only request: codes=$first_code/$second_code"
[ "$(hc_count '^ls ')" = 1 ] && [ "$(hc_count '^get ')" = 1 ] \
  && ok "second request inside the window is served from memory without hc calls" \
  || bad "read-only cache hc calls: ls=$(hc_count '^ls ') get=$(hc_count '^get ')"

[ "$(volume_snapshot)" = "$volume_before" ] \
  && ok "cache is in memory only: volume files (DB, status, env) are unchanged" \
  || bad "volume files changed during GET /v1/chains"
[ "$(repo_snapshot)" = "$repos_before" ] \
  && ok "worktrees and git repositories are unchanged by GET /v1/chains" \
  || bad "worktree or git repository changed during GET /v1/chains"
[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$WT_MAIN" status --porcelain)" = "$git_status_before" ] \
  && [ "$(git -C "$WT_MAIN" rev-parse HEAD)" = "$head_before" ] \
  && ok "git status and HEAD are unchanged" \
  || bad "git status or HEAD changed"
[ ! -s "$FIX/gh-calls.log" ] \
  && ok "no GitHub call was made (gh stub log empty)" \
  || bad "gh stub was called: $(cat "$FIX/gh-calls.log" 2>/dev/null)"
assert_hc_read_only "read-only fixture"

assert_no_secrets_in "response carries no planted prompt/key/output/resume/cmd" \
  "$FIX/readonly-first.json" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD"
assert_no_secrets_in "response carries no planted secret on cached default/all" \
  "$FIX/readonly-second.json" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD"
assert_no_secrets_in "server log carries no planted secret" \
  "$LOG" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD"

# ---- 7. default server: 10s cache default, deploy env cannot override -----
echo "== default server: 10s cache default, deploy env cannot override =="
settings_api_stop ACTIVE_PID PORT
sleep 0.5
reset_hc
seed_working_chain 700 t700 "$((NOW_MS - 60000))" 7100 implement-spec
DEF_PID=""
DEF_PORT=""
DEF_LOG="$FIX/default-server.log"
if settings_api_start DEF_PID DEF_PORT "$DEF_LOG" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
  HOME="$FIX/home" \
  DEVSERVER_USER=dev \
  DEVSERVER_API_TOKEN="$TOKEN" \
  SETTINGS_API_CHAINS_CACHE_TTL_MS=1 \
  SETTINGS_API_CHAINS_HC_TIMEOUT_MS=1 \
  CHAINS_CACHE_TTL_MS=1 \
  CHAINS_HC_TIMEOUT_MS=1 \
  CHAINS_PROC_ROOT="$FIX/evil-proc" \
  SETTINGS_API_CHAINS_PROC_ROOT="$FIX/evil-proc" \
  PATH="$FIX/cleanbin:/usr/local/bin:/usr/bin:/bin" \
  -- \
  --volume-root "$FIX/default-volume" \
  --version-file "$FIX/version" \
  --entrypoint "$DIR/entrypoint.sh" \
  --status-file "$FIX/default-volume/run/settings-api-status.json" \
  --session-env-file "$FIX/default-volume/run/env" \
  --session-env-state "$FIX/default-volume/run/dev-env-state.json" \
  --hc-refresh-lock-file "$FIX/default-volume/run/hc-refresh-v2.lock" \
  --read-token-mirror-file "$FIX/api-read-token" \
  --models-dev-url "http://127.0.0.1:9/api.json" \
  --cli-timeout-ms 200 \
  --models-dev-timeout-ms 200 \
  --chains-proc-root "$FIX/proc" \
  --test-harness --hc-binary "$FIX/hc/bin/hc"; then
  PORT="$DEF_PORT"
  do_request GET /v1/chains "$TOKEN"
  cp "$HTTP_BODY" "$FIX/default-first.json"
  default_first_code="$HTTP_CODE"
  do_request GET '/v1/chains?all=true' "$TOKEN"
  cp "$HTTP_BODY" "$FIX/default-second.json"
  default_second_code="$HTTP_CODE"
  [ "$default_first_code" = 200 ] && [ "$default_second_code" = 200 ] \
    && jq -e '.chains[0].spec == 700 and .chains[0].state == "working"' \
      "$FIX/default-first.json" >/dev/null 2>&1 \
    && jq -e '.chains[0].spec == 700' "$FIX/default-second.json" >/dev/null 2>&1 \
    && ok "default server serves both requests with CLI proc root and ignores deploy env proc root" \
    || bad "default server response: codes=$default_first_code/$default_second_code"
  first_checked="$(jq -r '.checkedAt // ""' "$FIX/default-first.json" 2>/dev/null || true)"
  second_checked="$(jq -r '.checkedAt // ""' "$FIX/default-second.json" 2>/dev/null || true)"
  [ "$(hc_count '^ls ')" = 1 ] && [ -n "$first_checked" ] && [ "$first_checked" = "$second_checked" ] \
    && ok "default 10s cache serves two requests from one hc read despite deploy env TTL=1" \
    || bad "default cache: ls=$(hc_count '^ls ') checked=$first_checked/$second_checked"
  default_lock="$FIX/default-volume/run/hc-refresh-v2.lock"
  if start_lock_holder "$default_lock" cached; then
    do_request GET /v1/chains "$TOKEN"
    cp "$HTTP_BODY" "$FIX/default-cached-lock.json"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e --arg checked "$first_checked" \
        '.checkedAt == $checked and .chains[0].spec == 700 and .chains[0].state == "working"' \
        "$FIX/default-cached-lock.json" >/dev/null 2>&1 \
      && [ "$(hc_count '^ls ')" = 1 ] && [ "$(hc_count '^get ')" = 1 ] \
      && ok "a cached snapshot is served while the refresh lock is held, with no hc calls" \
      || bad "cached lock response: code=$HTTP_CODE ls=$(hc_count '^ls ') get=$(hc_count '^get ') body=$(redact "$(cat "$FIX/default-cached-lock.json" 2>/dev/null)")"
    stop_lock_holder cached
  else
    bad "could not start the refresh lock holder for the cached snapshot check"
  fi
  assert_hc_read_only "default server"
else
  bad "default API server did not start"
fi
settings_api_stop DEF_PID DEF_PORT
PORT=""

# ---- 8. unit: cache, filter, defaults, flags, missing hc binary ----------
echo "== unit: cache, filter, defaults, CLI flags and missing hc binary =="
cat > "$FIX/chains-cache-unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
const fs = await import('node:fs');
const chains = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains.mjs')).href);
const cacheModule = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains-cache.mjs')).href);
const lockModule = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains-lock.mjs')).href);
const runtime = await import(pathToFileURL(path.join(dir, 'docker/settings-api/runtime.mjs')).href);
const seams = await import(pathToFileURL(path.join(dir, 'docker/settings-api/seams.mjs')).href);

// Runtime defaults and CLI flags for cache TTL and hc timeout.
assert.equal(runtime.DEFAULTS.chainsCacheTtlMs, 10000);
assert.equal(runtime.DEFAULTS.chainsHcTimeoutMs, 5000);
const defaults = runtime.parseRuntimeOptions([]);
assert.equal(defaults.chainsCacheTtlMs, 10000);
assert.equal(defaults.chainsHcTimeoutMs, 5000);
assert.equal(defaults.chainsProcRoot, '/proc');
const overridden = runtime.parseRuntimeOptions([
  '--chains-cache-ttl-ms', '250',
  '--chains-hc-timeout-ms=900',
  '--chains-proc-root', '/fake/proc',
]);
assert.equal(overridden.chainsCacheTtlMs, 250);
assert.equal(overridden.chainsHcTimeoutMs, 900);
assert.equal(overridden.chainsProcRoot, '/fake/proc');
for (const argv of [
  ['--chains-cache-ttl-ms', '0'],
  ['--chains-cache-ttl-ms', 'abc'],
  ['--chains-cache-ttl-ms'],
  ['--chains-cache-ttl-ms=0'],
  ['--chains-hc-timeout-ms', '0'],
  ['--chains-hc-timeout-ms', '-5'],
  ['--chains-hc-timeout-ms'],
  ['--chains-cache-ttl'],
  ['--chains-hc-timeout'],
]) {
  assert.throws(() => runtime.parseRuntimeOptions(argv), `accepted ${argv.join(' ')}`);
}
for (const name of [
  'SETTINGS_API_CHAINS_CACHE_TTL_MS',
  'SETTINGS_API_CHAINS_HC_TIMEOUT_MS',
  'SETTINGS_API_CHAINS_PROC_ROOT',
  'CHAINS_CACHE_TTL_MS',
  'CHAINS_HC_TIMEOUT_MS',
  'CHAINS_PROC_ROOT',
]) {
  assert.equal(seams.TEST_SEAM_ENV_KEYS.includes(name), false, `${name} must not be a seam`);
}

// Filter applies the default 7-day rule over one full snapshot.
const windowMs = chains.CHAIN_HISTORY_WINDOW_MS;
const nowMs = 1_000_000_000_000;
const checkedAt = new Date(nowMs).toISOString();
const entry = (spec, state, ageMs) => ({
  spec,
  state,
  stageStartedAt: new Date(nowMs - ageMs).toISOString(),
});
const snapshot = {
  checkedAt,
  chains: [
    entry(1, 'working', 10 * windowMs),
    entry(2, 'waiting_limit', 10 * windowMs),
    entry(3, 'failed', windowMs + 1),
    entry(4, 'idle', windowMs),
    entry(5, 'idle', windowMs + 1),
  ],
};
const selectedDefault = chains.filterChainsSnapshot(snapshot, { all: false });
const selectedAll = chains.filterChainsSnapshot(snapshot, { all: true });
assert.deepEqual(selectedDefault, {
  checkedAt,
  chains: [snapshot.chains[0], snapshot.chains[1], snapshot.chains[3]],
});
assert.deepEqual(selectedAll, { checkedAt, chains: snapshot.chains });
assert.equal(snapshot.chains.length, 5, 'filter must not mutate the cached snapshot');

// In-memory TTL cache: shared in-flight read, expiry, no cached failures.
let clock = 1000;
let reads = 0;
const resolvers = [];
const cache = cacheModule.createChainsCache({
  ttlMs: 10000,
  now: () => clock,
  read: () => {
    reads += 1;
    return new Promise((resolve, reject) => resolvers.push({ resolve, reject }));
  },
});
const first = cache.get();
const second = cache.get();
assert.equal(reads, 1, 'concurrent gets share one read');
resolvers.shift().resolve('one');
assert.equal(await first, 'one');
assert.equal(await second, 'one');
assert.equal(await cache.get(), 'one');
assert.equal(reads, 1);
clock += 9999;
assert.equal(await cache.get(), 'one');
assert.equal(reads, 1, 'cached value is served inside the TTL');
clock += 1;
const third = cache.get();
const fourth = cache.get();
assert.equal(reads, 2, 'expired cache starts a new shared read');
resolvers.shift().resolve('two');
assert.equal(await third, 'two');
assert.equal(await fourth, 'two');
clock += 10001;
const failed = cache.get();
resolvers.shift().reject(new Error('boom'));
await assert.rejects(failed, /boom/);
const retried = cache.get();
const retriedShare = cache.get();
assert.equal(reads, 4, 'failures are not cached; the next get retries and shares');
resolvers.shift().resolve('three');
assert.equal(await retried, 'three');
assert.equal(await retriedShare, 'three');
assert.throws(() => cacheModule.createChainsCache({ ttlMs: 0, read: () => {} }));
assert.throws(() => cacheModule.createChainsCache({ ttlMs: -1, read: () => {} }));
assert.throws(() => cacheModule.createChainsCache({ ttlMs: 100, read: null }));

// Refresh lock detection follows ADR-0016: flock semantics, /proc/locks
// fallback and the inherited-fd signature.
const lockProc = path.join(fix, 'unit-lock-proc');
fs.mkdirSync(path.join(lockProc, '4242'), { recursive: true });
const lockPath = path.join(fix, 'unit-refresh.lock');
fs.writeFileSync(lockPath, '');
const lockIno = fs.statSync(lockPath).ino;
const locksHeader = '1: FLOCK  ADVISORY  WRITE 4242 00:00:';
fs.writeFileSync(path.join(lockProc, 'locks'), `${locksHeader}${lockIno} 0 EOF\n`);
assert.equal(
  lockModule.lockHeldFromProc({ lockFile: lockPath, inode: lockIno, procRoot: lockProc }),
  true
);
// A live process holding an inherited fd keeps the lock active even when
// /proc/locks has no entry for it; fdinfo still shows the FLOCK WRITE.
fs.rmSync(path.join(lockProc, '4242'), { recursive: true, force: true });
fs.mkdirSync(path.join(lockProc, '5151', 'fd'), { recursive: true });
fs.mkdirSync(path.join(lockProc, '5151', 'fdinfo'), { recursive: true });
fs.symlinkSync(lockPath, path.join(lockProc, '5151', 'fd', '9'));
fs.writeFileSync(
  path.join(lockProc, '5151', 'fdinfo', '9'),
  `pos:\t0\nlock:\t1: FLOCK  ADVISORY  WRITE 0 00:00:${lockIno} 0 EOF\n`
);
fs.writeFileSync(path.join(lockProc, 'locks'), '');
assert.equal(
  lockModule.lockHeldFromProc({ lockFile: lockPath, inode: lockIno, procRoot: lockProc }),
  true
);
// A readable idle lock file merely open elsewhere is not held.
fs.mkdirSync(path.join(lockProc, '5152', 'fd'), { recursive: true });
fs.symlinkSync(lockPath, path.join(lockProc, '5152', 'fd', '9'));
fs.rmSync(path.join(lockProc, '5151'), { recursive: true, force: true });
assert.equal(
  lockModule.lockHeldFromProc({ lockFile: lockPath, inode: lockIno, procRoot: lockProc }),
  false
);
if (typeof process.getuid === 'function' && process.getuid() !== 0) {
  fs.chmodSync(lockPath, 0o000);
  assert.equal(
    lockModule.lockHeldFromProc({ lockFile: lockPath, inode: lockIno, procRoot: lockProc }),
    true
  );
  fs.rmSync(path.join(lockProc, '5152'), { recursive: true, force: true });
  assert.equal(
    lockModule.lockHeldFromProc({ lockFile: lockPath, inode: lockIno, procRoot: lockProc }),
    false
  );
  fs.chmodSync(lockPath, 0o600);
}

// Missing hc binary yields the fixed sanitized problem, not a path.
const service = chains.createChainsService({
  env: { PATH: '/usr/bin', HC_REFRESH_LOCK_FILE: path.join(fix, 'no-such-lock') },
  procRoot: path.join(fix, 'empty-proc'),
  testHarness: true,
  hcBinary: path.join(fix, 'no-such-hc-binary'),
});
let missingProblem = null;
try {
  await service.listChains({ all: true });
} catch (err) {
  missingProblem = err && err.problem;
  assert.equal(err.message, 'hc binary unavailable');
  assert.equal(String(err.message).includes('no-such-hc-binary'), false);
}
assert.equal(missingProblem, 'hc binary unavailable');

console.log('chains cache unit ok');
NODE
if "$NODE_BIN" "$FIX/chains-cache-unit.mjs" "$DIR" "$FIX" > "$FIX/unit.log" 2>&1; then
  ok "unit checks cover cache single-flight/expiry/failure, filter, CLI flags defaults and missing hc"
else
  bad "chains cache unit failed: $(grep -m1 -A8 -E 'AssertionError|Error' "$FIX/unit.log" 2>/dev/null | tr '\n' ' ')"
fi

# ---- 9. final log sweep ---------------------------------------------------
echo "== final log sweep =="
assert_no_secrets_in "main server log holds no token, planted secret or raw hc text" "$LOG" \
  "$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_LS_ERROR" "$RAW_GET_ERROR" \
  "$RAW_TIMEOUT_ERROR"
assert_no_secrets_in "default server log holds no token, planted secret or raw hc text" \
  "$DEF_LOG" "$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_LS_ERROR" "$RAW_GET_ERROR" \
  "$RAW_TIMEOUT_ERROR"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
