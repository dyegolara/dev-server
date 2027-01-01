#!/usr/bin/env bash
# test-settings-chains-states.sh - GET /v1/chains states: working,
# waiting_limit with waitingUntil, failed with a short sanitized problem,
# idle, stalled-marker freshness and stale terminal lines.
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
FIX="$(mktemp -d /tmp/test-settings-chains-states.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
. "$DIR/scripts/lib/chains-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

chains_test_isolate_env

mkdir -p "$FIX/home" "$FIX/cleanbin" "$FIX/hc/bin" "$FIX/hc/get" "$FIX/hc/get_fail" \
  "$FIX/hc/get_malformed" "$FIX/hc/read" "$FIX/hc/read_fail" "$FIX/hc/read_malformed" \
  "$FIX/proc" "$FIX/repos" "$FIX/worktrees" "$FIX/volume/run"
printf '{"hcRefreshRevision":0}\n' > "$FIX/volume/run/dev-env-state.json"
export HOME="$FIX/home"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"
TOKEN='tok-fixture-531-chains-states'
PLANTED_PROMPT='prompt-fixture-531-secret'
PLANTED_KEY='sk-fixture531-provider-key'
PLANTED_OUTPUT='terminal-output-fixture-531'
PLANTED_RESUME='resume-command-fixture-531'
PLANTED_CMD='command-line-fixture-531'
PLANTED_ENV='env-var-fixture-531'
PLANTED_REASON='marker-reason-fixture-531'
PLANTED_HANDOFF='marker-handoff-fixture-531'
PLANTED_PROVIDER='provider-fixture-531'
RAW_GET_ERROR='raw-get-error-fixture-531'
RAW_READ_ERROR='raw-read-error-fixture-531'
RAW_LS_ERROR='raw-ls-error-fixture-531'
SENSITIVE+=("$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$PLANTED_ENV" "$PLANTED_REASON" \
  "$PLANTED_HANDOFF" "$PLANTED_PROVIDER" "$RAW_GET_ERROR" "$RAW_READ_ERROR" \
  "$RAW_LS_ERROR")

chains_test_stub_tools

WT_A="$(make_repo repo-a 'https://github.com/fixture-owner/repo-a.git' feat/alpha)"
WT_B="$(make_repo repo-b 'git@github.com:fixture-owner/repo-b.git' fix/beta)"

# Fake hc: reads ls.json, get/<address>.json and read/<address>.json; control
# files under $FIX/hc make ls/get/read fail or return malformed JSON with raw
# secrets. Every call is logged so tests assert only read-only commands and
# which chains needed a terminal read.
cat > "$FIX/hc/bin/hc" <<EOF
#!/usr/bin/env bash
set -u
HC_DIR="$FIX/hc"
printf '%s\n' "\$*" >> "\$HC_DIR/calls.log"
case "\${1:-}" in
  ls)
    [ "\${2:-}" = --json ] && [ "\${3:-}" = --all ] || exit 3
    if [ -f "\$HC_DIR/ls_fail" ]; then
      cat "\$HC_DIR/ls_fail" >&2
      exit 1
    fi
    cat "\$HC_DIR/ls.json"
    exit 0
    ;;
  get)
    addr="\${2:-}"
    [ "\${3:-}" = --json ] || exit 3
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
    [ "\${3:-}" = --json ] && [ "\${4:-}" = --lines ] && [ "\${5:-}" = 500 ] || exit 3
    if [ -f "\$HC_DIR/read_fail/\$addr" ]; then
      cat "\$HC_DIR/read_fail/\$addr" >&2
      exit 1
    fi
    if [ -f "\$HC_DIR/read_malformed/\$addr" ]; then
      cat "\$HC_DIR/read_malformed/\$addr"
      exit 0
    fi
    if [ -f "\$HC_DIR/read/\$addr.json" ]; then
      cat "\$HC_DIR/read/\$addr.json"
      exit 0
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
    "$FIX/hc/read" "$FIX/hc/read_fail" "$FIX/hc/read_malformed" "$FIX/proc"
  mkdir -p "$FIX/hc/get" "$FIX/hc/get_fail" "$FIX/hc/get_malformed" \
    "$FIX/hc/read" "$FIX/hc/read_fail" "$FIX/hc/read_malformed" "$FIX/proc"
  rm -f "$FIX/hc/ls_fail" "$FIX/hc/unexpected.log"
  rm -rf "$WT_A/.scratch" "$WT_B/.scratch"
  printf '{"hidden_finished":0,"terminals":[]}\n' > "$FIX/hc/ls.json"
  : > "$FIX/hc/calls.log"
}

set_read_text() { # <addr> <text-file>
  jq -Rs '{text: ., complete: true, how: "stitched"}' "$2" \
    > "$FIX/hc/read/$1.json"
}

set_terminal_meta() { # <addr> <jq-filter>
  local addr="$1" filter="$2"
  jq "$filter" "$FIX/hc/get/$addr.json" > "$FIX/hc/get/$addr.json.meta" \
    && mv "$FIX/hc/get/$addr.json.meta" "$FIX/hc/get/$addr.json"
}

write_marker() { # <worktree> <spec> <stage> <at> <reason> [extra-json]
  local wt="$1" spec="$2" stage="$3" at="$4" reason="$5" extra="${6:-}"
  [ -n "$extra" ] || extra='{}'
  mkdir -p "$wt/.scratch/software-factory"
  jq -n --arg stage "$stage" --arg at "$at" --arg reason "$reason" \
    --argjson extra "$extra" '{stage:$stage,reason:$reason,at:$at} + $extra' \
    > "$wt/.scratch/software-factory/stalled-$spec.json"
}

HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
assert_read_called() { # <addr> <label>
  if grep -qE "^read ${1} " "$FIX/hc/calls.log" 2>/dev/null; then
    ok "$2"
  else
    bad "$2: hc read was not called"
  fi
}

assert_read_not_called() { # <addr> <label>
  if grep -qE "^read ${1} " "$FIX/hc/calls.log" 2>/dev/null; then
    bad "$2: hc read was called unnecessarily"
  else
    ok "$2"
  fi
}

# Start one API process on a fresh volume. Fixtures are mutated per scenario.
reset_hc
LOG="$FIX/server.log"
ACTIVE_PID=""
PORT=""
if ! settings_api_start ACTIVE_PID PORT "$LOG" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
  HOME="$FIX/home" \
  DEVSERVER_USER=dev \
  DEVSERVER_API_TOKEN="$TOKEN" \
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
  --test-harness --hc-binary "$FIX/hc/bin/hc" \
  --chains-proc-root "$FIX/proc" \
  --chains-cache-ttl-ms 1; then
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi

NOW_MS="$("$NODE_BIN" -e 'process.stdout.write(String(Date.now()))')"
MIN=60000
HOUR=3600000
DAY=86400000

# ---- 1. auth still 401 ------------------------------------------------------
echo "== auth =="
do_request GET /v1/chains -
[ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
  && ok "missing token -> 401 with empty body on /v1/chains" \
  || bad "missing token: code=$HTTP_CODE size=$(body_size)"
do_request GET /v1/chains wrong-token-fixture
[ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
  && ok "wrong token -> 401 with empty body on /v1/chains" \
  || bad "wrong token: code=$HTTP_CODE size=$(body_size)"

# ---- 2. four states, waitingUntil only waiting_limit, problem only failed --
echo "== four states and state fields =="
reset_hc
T_710=$((NOW_MS - 10*MIN))
T_711=$((NOW_MS - 9*MIN))
T_712=$((NOW_MS - 8*MIN))
T_713=$((NOW_MS - 7*MIN))
T_714=$((NOW_MS - 6*MIN))
T_715=$((NOW_MS - 5*MIN))
WAIT_ISO_711='2030-01-02T03:04:05.000Z'

# 710: launch running with an Agent descendant; an old WAITING line is still
# in the output, but a running Agent means working, not waiting_limit.
add_terminal t710 chain-710-implement-spec "$WT_A" live "$T_710" 7100 7101 '["bash","/tmp/skillbook-chain-710/launch.sh"]'
add_proc 7100 1 /bin/bash
add_proc 7101 7100 /bin/bash /tmp/skillbook-chain-710/launch.sh "$PLANTED_PROMPT" "$PLANTED_CMD"
add_proc 7102 7101 /usr/local/bin/opencode --provider opencode-go
add_environ 7102 "EXTRA_SECRET=$PLANTED_ENV" "OPENAI_API_KEY=$PLANTED_KEY" "PROMPT=$PLANTED_PROMPT"
cat > "$FIX/read-710.txt" <<EOF
CHAIN-STAGE-START: chain #710 implement-spec
WAITING: chain #710 implement-spec on xai usage limit until 2030-01-01T00:00:00.000Z
EOF
set_read_text t710 "$FIX/read-710.txt"

# 711: launch running and waiting: launch wrapper plus sleep child, no Agent.
add_terminal t711 chain-711-create-pr "$WT_A" live "$T_711" 7200 7201 '["bash","/tmp/skillbook-chain-711/launch.sh"]'
add_proc 7200 1 /bin/bash
add_proc 7201 7200 /bin/bash /tmp/skillbook-chain-711/launch.sh
add_proc 7202 7201 /bin/sleep 300
cat > "$FIX/read-711.txt" <<EOF
CHAIN-STAGE-START: chain #711 create-pr
WAITING: chain #711 create-pr on opencode-go usage limit until $WAIT_ISO_711
EOF
set_read_text t711 "$FIX/read-711.txt"

# 712: fresh stalled marker, same stage, launch not running; no hc read needed.
add_terminal t712 chain-712-implement-spec "$WT_A" live "$T_712" 7300 0 '["bash"]'
write_marker "$WT_A" 712 implement-spec "$(iso_ms $((T_712 + MIN)))" retries-exhausted \
  "$(jq -n --arg resume "$PLANTED_RESUME" --arg handoff "$PLANTED_HANDOFF" \
    '{resumeCommand:$resume,handoffPath:$handoff}')"

# 713: current give-up output after the sentinel, launch still running, with
# planted prompt/key/output/resume/provider text in the terminal.
add_terminal t713 chain-713-babysit-pr "$WT_A" live "$T_713" 7400 7401 '["bash","/tmp/skillbook-chain-713/launch.sh"]'
add_proc 7400 1 /bin/bash
add_proc 7401 7400 /bin/bash /tmp/skillbook-chain-713/launch.sh
add_proc 7402 7401 /bin/sleep 300
add_environ 7401 "EXTRA_SECRET=$PLANTED_ENV" "PROMPT=$PLANTED_PROMPT"
cat > "$FIX/read-713.txt" <<EOF
CHAIN-STAGE-START: chain #713 babysit-pr
prompt: $PLANTED_PROMPT key: $PLANTED_KEY
FAILED: provider 'xai': $PLANTED_OUTPUT
FAILED: chain #713 babysit-pr gave up on provider '$PLANTED_PROVIDER'
FAILED: launch error: exited 1 after 5 attempts $PLANTED_OUTPUT
FAILED: resume with: $PLANTED_RESUME
EOF
set_read_text t713 "$FIX/read-713.txt"

# 714: idle finished Chain; hc read is not needed (and a read failure must not
# hide it).
add_terminal t714 chain-714-dev-flow "$WT_A" finished "$T_714" 7500 0 '["bash"]'
printf 'raw read fail %s %s\n' "$RAW_READ_ERROR" "$PLANTED_KEY" > "$FIX/hc/read_fail/t714"

# 715: idle live Chain stopped halfway; launch not running, no read needed.
add_terminal t715 chain-715-code-review-loop "$WT_A" live "$T_715" 7600 7601 '["bash"]'
add_proc 7600 1 /bin/bash
add_proc 7601 7600 /bin/bash -c 'echo stopped halfway'
printf 'raw read fail %s %s\n' "$RAW_READ_ERROR" "$PLANTED_OUTPUT" > "$FIX/hc/read_fail/t715"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-states.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "four-state fixture answers 200" \
  || bad "four-state fixture code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e --arg iso "$WAIT_ISO_711" '
  (.chains | map(.spec) | sort) == [710,711,712,713,714,715]
  and ([.chains[] | select(.state == "working") | .spec]) == [710]
  and ([.chains[] | select(.state == "waiting_limit") | .spec]) == [711]
  and ([.chains[] | select(.state == "failed") | .spec] | sort) == [712,713]
  and ([.chains[] | select(.state == "idle") | .spec] | sort) == [714,715]
  and all(.chains[]; (.waitingUntil != null) == (.spec == 711))
  and all(.chains[]; (.problem != null) == (.spec == 712 or .spec == 713))
  and all(.chains[]; (.problem == null) or ((.problem | type) == "string"
    and (.problem | length) > 0 and (.problem | length) <= 300))
  and all(.chains[]; .slot == null and (.preset == null or all(.preset[]; length == 0)))
  and ([.chains[] | select(.spec == 711)][0].waitingUntil) == $iso
  and ([.chains[] | select(.spec == 712)][0].problem) == "retries exhausted"
  and ([.chains[] | select(.spec == 713)][0].problem) == "retries exhausted"
' "$FIX/chains-states.json" >/dev/null 2>&1 \
  && ok "states, waitingUntil only waiting_limit and problem only failed" \
  || bad "four-state values: $(redact "$(cat "$FIX/chains-states.json" 2>/dev/null)")"
assert_read_called t710 "running working chain is read"
assert_read_called t711 "running waiting_limit chain is read"
assert_read_called t712 "fresh stalled marker chain is read for its Stage start line"
assert_read_called t713 "running chain with give-up output is read"
assert_read_not_called t714 "finished idle chain does not call hc read"
assert_read_called t715 "ended live Stage terminal is read for its Stage start line"
assert_no_secrets_in "four-state response carries no planted secret or raw text" \
  "$FIX/chains-states.json" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$PLANTED_ENV" "$PLANTED_REASON" \
  "$PLANTED_HANDOFF" "$PLANTED_PROVIDER" "$RAW_READ_ERROR"
assert_hc_read_only "four-state fixture"

# ---- 3. stalled marker freshness and stage match ---------------------------
echo "== stalled marker freshness and stage match =="
reset_hc
T_720=$((NOW_MS - 16*MIN))
T_721=$((NOW_MS - 15*MIN))
T_722=$((NOW_MS - 14*MIN))
T_723=$((NOW_MS - 13*MIN))
T_724=$((NOW_MS - 12*MIN))
T_725=$((NOW_MS - 11*MIN))
T_726=$((NOW_MS - 10*MIN))
T_727=$((NOW_MS - 9*MIN))
T_728=$((NOW_MS - 8*MIN))
T_729=$((NOW_MS - 7*MIN))

# 720: relaunched Stage with an old stalled marker for the same stage; it is
# running, so working, never failed.
add_terminal t720 chain-720-implement-spec "$WT_A" live "$T_720" 7800 7801 '["bash","/tmp/skillbook-chain-720/launch.sh"]'
add_proc 7800 1 /bin/bash
add_proc 7801 7800 /bin/bash /tmp/skillbook-chain-720/launch.sh
add_proc 7802 7801 /usr/local/bin/opencode
write_marker "$WT_A" 720 implement-spec "$(iso_ms $((T_720 - 1000)))" retries-exhausted
printf 'CHAIN-STAGE-START: chain #720 implement-spec\n' > "$FIX/read-720.txt"
set_read_text t720 "$FIX/read-720.txt"

# 721: fresh marker newer than the Stage start, kebab stage matches catalog.
add_terminal t721 chain-721-implement-spec "$WT_A" live "$T_721" 7900 0 '["bash"]'
write_marker "$WT_A" 721 implement-spec "$(iso_ms $((T_721 + 1000)))" retries-exhausted

# 722: fresh marker for another Stage is ignored.
add_terminal t722 chain-722-create-pr "$WT_A" live "$T_722" 8000 0 '["bash"]'
write_marker "$WT_A" 722 IMPLEMENT_SPEC "$(iso_ms $((T_722 + 1000)))" retries-exhausted

# 723: marker at exactly the Stage start is not strictly newer; ignored.
add_terminal t723 chain-723-implement-spec "$WT_A" live "$T_723" 8100 0 '["bash"]'
write_marker "$WT_A" 723 implement-spec "$(iso_ms "$T_723")" retries-exhausted

# 724: malformed marker JSON with planted secrets is ignored without leaking.
add_terminal t724 chain-724-implement-spec "$WT_A" live "$T_724" 8200 0 '["bash"]'
mkdir -p "$WT_A/.scratch/software-factory"
printf '{"stage":"implement-spec","reason":"%s","resumeCommand":"%s" broken' \
  "$PLANTED_REASON" "$PLANTED_RESUME" > "$WT_A/.scratch/software-factory/stalled-724.json"

# 725: fresh marker, catalog Stage key matches; its free-text reason, resume
# command and handoff path are never echoed.
add_terminal t725 chain-725-create-pr "$WT_A" live "$T_725" 8300 0 '["bash"]'
write_marker "$WT_A" 725 CREATE_PR "$(iso_ms $((T_725 + 1000)))" "$PLANTED_REASON" \
  "$(jq -n --arg resume "$PLANTED_RESUME" --arg handoff "$PLANTED_HANDOFF" \
    '{resumeCommand:$resume,handoffPath:$handoff}')"

# 726: invalid timestamp with a planted secret is ignored.
add_terminal t726 chain-726-implement-spec "$WT_A" live "$T_726" 8400 0 '["bash"]'
write_marker "$WT_A" 726 implement-spec "not-a-date-$PLANTED_REASON" retries-exhausted

# 727: marker without at is ignored.
add_terminal t727 chain-727-implement-spec "$WT_A" live "$T_727" 8500 0 '["bash"]'
mkdir -p "$WT_A/.scratch/software-factory"
jq -n '{stage:"implement-spec",reason:"retries-exhausted"}' \
  > "$WT_A/.scratch/software-factory/stalled-727.json"

# 728: finished terminal with a fresh stalled marker written after the Stage
# start but before finished_ms; finished_ms is not the Stage start.
add_terminal t728 chain-728-implement-spec "$WT_A" finished "$T_728" 8550 0 '["bash"]'
write_marker "$WT_A" 728 implement-spec "$(iso_ms $((T_728 + 500)))" retries-exhausted

# 729: finished terminal with a marker before the Stage start stays idle.
add_terminal t729 chain-729-implement-spec "$WT_A" finished "$T_729" 8560 0 '["bash"]'
write_marker "$WT_A" 729 implement-spec "$(iso_ms $((T_729 - 1000)))" retries-exhausted

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-markers.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "marker fixture answers 200" \
  || bad "marker fixture code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e \
  --arg created728 "$(iso_ms "$T_728")" \
  --arg created729 "$(iso_ms "$T_729")" '
  (.chains | map(.spec) | sort) == [720,721,722,723,724,725,726,727,728,729]
  and ([.chains[] | select(.state == "working") | .spec]) == [720]
  and ([.chains[] | select(.state == "failed") | .spec] | sort) == [721,725,728]
  and ([.chains[] | select(.state == "idle") | .spec] | sort) == [722,723,724,726,727,729]
  and all(.chains[]; .waitingUntil == null)
  and ([.chains[] | select(.spec == 721)][0].problem) == "retries exhausted"
  and ([.chains[] | select(.spec == 725)][0].problem) == "stage failed"
  and ([.chains[] | select(.spec == 728)][0].problem) == "retries exhausted"
  and ([.chains[] | select(.spec == 728)][0].stageStartedAt) == $created728
  and ([.chains[] | select(.spec == 729)][0].stageStartedAt) == $created729
  and ([.chains[] | select(.spec == 729)][0].problem) == null
  and all(.chains[]; (.problem == null) or ((.problem | type) == "string"
    and (.problem | length) > 0 and (.problem | length) <= 300))
' "$FIX/chains-markers.json" >/dev/null 2>&1 \
  && ok "old, other-stage, equal-start, malformed and invalid markers never mark failed; fresh marker on finished terminal does" \
  || bad "marker freshness/stage values: $(redact "$(cat "$FIX/chains-markers.json" 2>/dev/null)")"
assert_read_called t720 "running relaunched chain is read"
assert_read_called t721 "fresh failed marker chain is read for its Stage start line"
assert_no_secrets_in "marker response carries no planted reason/resume/handoff/secret" \
  "$FIX/chains-markers.json" "$PLANTED_REASON" "$PLANTED_RESUME" "$PLANTED_HANDOFF" \
  "$PLANTED_KEY" "$PLANTED_PROMPT"
assert_hc_read_only "marker fixture"

# ---- 4. waiting line freshness in reused terminals -------------------------
echo "== waiting line freshness and parsing =="
reset_hc
T_730=$((NOW_MS - 10*MIN))
T_731=$((NOW_MS - 9*MIN))
T_732=$((NOW_MS - 8*MIN))
T_733=$((NOW_MS - 7*MIN))
T_734=$((NOW_MS - 6*MIN))
T_735=$((NOW_MS - 5*MIN))
T_736=$((NOW_MS - 4*MIN))
T_737=$((NOW_MS - 3*MIN))
OLD_ISO='2029-01-01T00:00:00.000Z'
CAT_ISO='2030-05-06T07:08:09Z'
NO_SENTINEL_ISO='2031-01-01T00:00:00.000Z'
MID_ISO='2032-02-02T02:02:02.000Z'
NEW_ISO='2033-03-03T03:03:03.000Z'
WAIT_ISO_737='2034-01-01T00:00:00.000Z'

# 730: a reused terminal still shows an old WAITING line before the latest
# sentinel; it does not count.
add_terminal t730 chain-730-create-pr "$WT_A" live "$T_730" 8600 8601 '["bash","/tmp/skillbook-chain-730/launch.sh"]'
add_proc 8600 1 /bin/bash
add_proc 8601 8600 /bin/bash /tmp/skillbook-chain-730/launch.sh
add_proc 8602 8601 /bin/sleep 300
cat > "$FIX/read-730.txt" <<EOF
CHAIN-STAGE-START: chain #730 create-pr
WAITING: chain #730 create-pr on openai usage limit until $OLD_ISO
CHAIN-STAGE-START: chain #730 create-pr
running again
EOF
set_read_text t730 "$FIX/read-730.txt"

# 731: current WAITING line with the catalog Stage key and ANSI escapes.
add_terminal t731 chain-731-create-pr "$WT_A" live "$T_731" 8700 8701 '["bash","/tmp/skillbook-chain-731/launch.sh"]'
add_proc 8700 1 /bin/bash
add_proc 8701 8700 /bin/bash /tmp/skillbook-chain-731/launch.sh
add_proc 8702 8701 /bin/sleep 300
{
  printf '\033[32mCHAIN-STAGE-START: chain #731 create-pr\033[0m\n'
  printf '\033[33mWAITING: chain #731 CREATE_PR on anthropic usage limit until %s\033[0m\n' "$CAT_ISO"
} > "$FIX/read-731.txt"
set_read_text t731 "$FIX/read-731.txt"

# 732: no sentinel in fake output still parses the WAITING line.
add_terminal t732 chain-732-dev-flow "$WT_A" live "$T_732" 8800 8801 '["bash","/tmp/skillbook-chain-732/launch.sh"]'
add_proc 8800 1 /bin/bash
add_proc 8801 8800 /bin/bash /tmp/skillbook-chain-732/launch.sh
add_proc 8802 8801 /bin/sleep 300
cat > "$FIX/read-732.txt" <<EOF
WAITING: chain #732 dev-flow on openai usage limit until $NO_SENTINEL_ISO
EOF
set_read_text t732 "$FIX/read-732.txt"

# 733: invalid ISO reset time is ignored, and planted text is not echoed.
add_terminal t733 chain-733-create-pr "$WT_A" live "$T_733" 8900 8901 '["bash","/tmp/skillbook-chain-733/launch.sh"]'
add_proc 8900 1 /bin/bash
add_proc 8901 8900 /bin/bash /tmp/skillbook-chain-733/launch.sh
add_proc 8902 8901 /bin/sleep 300
cat > "$FIX/read-733.txt" <<EOF
CHAIN-STAGE-START: chain #733 create-pr
WAITING: chain #733 create-pr on openai usage limit until not-a-date-$PLANTED_OUTPUT
EOF
set_read_text t733 "$FIX/read-733.txt"

# 734: WAITING lines for another spec or stage are ignored.
add_terminal t734 chain-734-create-pr "$WT_A" live "$T_734" 9000 9001 '["bash","/tmp/skillbook-chain-734/launch.sh"]'
add_proc 9000 1 /bin/bash
add_proc 9001 9000 /bin/bash /tmp/skillbook-chain-734/launch.sh
add_proc 9002 9001 /bin/sleep 300
cat > "$FIX/read-734.txt" <<EOF
CHAIN-STAGE-START: chain #734 create-pr
WAITING: chain #999 create-pr on openai usage limit until $OLD_ISO
WAITING: chain #734 implement-spec on openai usage limit until $OLD_ISO
EOF
set_read_text t734 "$FIX/read-734.txt"

# 735: after the latest sentinel the latest valid WAITING line wins.
add_terminal t735 chain-735-babysit-pr "$WT_A" live "$T_735" 9100 9101 '["bash","/tmp/skillbook-chain-735/launch.sh"]'
add_proc 9100 1 /bin/bash
add_proc 9101 9100 /bin/bash /tmp/skillbook-chain-735/launch.sh
add_proc 9102 9101 /bin/sleep 300
cat > "$FIX/read-735.txt" <<EOF
CHAIN-STAGE-START: chain #735 babysit-pr
WAITING: chain #735 babysit-pr on openai usage limit until $OLD_ISO
CHAIN-STAGE-START: chain #735 babysit-pr
WAITING: chain #735 babysit-pr on openai usage limit until $MID_ISO
WAITING: chain #735 babysit-pr on openai usage limit until $NEW_ISO
EOF
set_read_text t735 "$FIX/read-735.txt"

# 736: a WAITING line followed by later agent output is stale even when no
# Agent process runs (the launch script is in a backoff sleep): working.
add_terminal t736 chain-736-create-pr "$WT_A" live "$T_736" 9360 9361 '["bash","/tmp/skillbook-chain-736/launch.sh"]'
add_proc 9360 1 /bin/bash
add_proc 9361 9360 /bin/bash /tmp/skillbook-chain-736/launch.sh
add_proc 9362 9361 /bin/sleep 300
cat > "$FIX/read-736.txt" <<EOF
CHAIN-STAGE-START: chain #736 create-pr
WAITING: chain #736 create-pr on openai usage limit until $OLD_ISO
retrying after wait $PLANTED_OUTPUT
EOF
set_read_text t736 "$FIX/read-736.txt"

# 737: a WAITING line remains current with only blank/ANSI-only lines after it.
add_terminal t737 chain-737-create-pr "$WT_A" live "$T_737" 9370 9371 '["bash","/tmp/skillbook-chain-737/launch.sh"]'
add_proc 9370 1 /bin/bash
add_proc 9371 9370 /bin/bash /tmp/skillbook-chain-737/launch.sh
add_proc 9372 9371 /bin/sleep 300
cat > "$FIX/read-737.txt" <<EOF
CHAIN-STAGE-START: chain #737 create-pr
WAITING: chain #737 create-pr on openai usage limit until $WAIT_ISO_737

$(printf '\033[0m')
EOF
set_read_text t737 "$FIX/read-737.txt"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-waiting.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "waiting freshness fixture answers 200" \
  || bad "waiting fixture code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e --arg cat "$CAT_ISO" --arg noSent "$NO_SENTINEL_ISO" --arg new "$NEW_ISO" \
  --arg wait737 "$WAIT_ISO_737" '
  ([.chains[] | select(.spec == 730)][0] | .state == "working" and .waitingUntil == null)
  and ([.chains[] | select(.spec == 731)][0] | .state == "waiting_limit" and .waitingUntil == $cat)
  and ([.chains[] | select(.spec == 732)][0] | .state == "waiting_limit" and .waitingUntil == $noSent)
  and ([.chains[] | select(.spec == 733)][0] | .state == "working" and .waitingUntil == null)
  and ([.chains[] | select(.spec == 734)][0] | .state == "working" and .waitingUntil == null)
  and ([.chains[] | select(.spec == 735)][0] | .state == "waiting_limit" and .waitingUntil == $new)
  and ([.chains[] | select(.spec == 736)][0] | .state == "working" and .waitingUntil == null)
  and ([.chains[] | select(.spec == 737)][0] | .state == "waiting_limit" and .waitingUntil == $wait737)
  and all(.chains[]; .problem == null)
' "$FIX/chains-waiting.json" >/dev/null 2>&1 \
  && ok "latest sentinel and WAITING line rule, stale wait cleared, catalog stage, ANSI and invalid ISO handled" \
  || bad "waiting freshness values: $(redact "$(cat "$FIX/chains-waiting.json" 2>/dev/null)")"
assert_no_secrets_in "waiting response carries no planted output" \
  "$FIX/chains-waiting.json" "$PLANTED_OUTPUT" "$PLANTED_KEY"
assert_hc_read_only "waiting fixture"

# ---- 4b. launch order in reused terminals and corrected start time ---
echo "== launch order, reused terminals and corrected start time =="
reset_hc
T_760_OLD=$((NOW_MS - 30*MIN))
T_760_IM=$((NOW_MS - 10*MIN))
T_760_LAUNCH=$(( (NOW_MS - 5*MIN) / 10 * 10 ))
T_761_OLD=$((NOW_MS - 30*MIN))
T_761_MARKER=$((NOW_MS - 10*MIN))
T_761_LAUNCH=$(( (NOW_MS - 4*MIN) / 10 * 10 ))
T_762_IM_LAUNCH=$(( (NOW_MS - 20*MIN) / 10 * 10 ))
T_762_CR_LAUNCH=$(( (NOW_MS - 3*MIN) / 10 * 10 ))
T_763_OLD=$((NOW_MS - 20*MIN))
T_763_IM=$((NOW_MS - 10*MIN))
T_763_STATUS=$((NOW_MS - 6*MIN))
T_764_OLD=$((NOW_MS - 30*DAY))
T_764_STATUS=$((NOW_MS - 7*MIN))
T_764_MARKER=$((NOW_MS - 10*MIN))
T_765=$((NOW_MS - 8*MIN))
T_766_OLD=$((NOW_MS - 20*MIN))
T_766_IM=$((NOW_MS - 10*MIN))
T_766_STATUS=$((NOW_MS - 2*MIN))
T_766_MARKER=$((NOW_MS - 4*MIN))
T_767_OLD=$((NOW_MS - 20*MIN))
T_767_IM=$((NOW_MS - 10*MIN))
T_767_FINISHED=$((NOW_MS - 1*MIN))
T_768_OLD=$((NOW_MS - 25*MIN))
T_768_IM=$((NOW_MS - 9*MIN))
T_768_MARKER=$((T_768_IM + 1000))
T_768_FINISHED=$((NOW_MS - 1*MIN))

# 760: older code-review-loop terminal with a running launch script vs a newer
# ended implement-spec terminal. Running wins; stageStartedAt is the launch
# script process start time; slot comes from the Agent env and argv.
add_terminal t760-cr chain-760-code-review-loop "$WT_A" live "$T_760_OLD" 76100 76101 \
  '["bash","/tmp/skillbook-chain-760/launch.sh"]'
add_proc 76100 1 /bin/bash
add_proc 76101 76100 /bin/bash /tmp/skillbook-chain-760/launch.sh
add_proc 76102 76101 /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max
set_proc_start_ms 76101 "$T_760_LAUNCH"
add_environ 76102 \
  "DEV_ENV_AGENT_CODE_REVIEW_LOOP=opencode" \
  "DEV_ENV_PROVIDER_CODE_REVIEW_LOOP=opencode-go" \
  "DEV_ENV_MODEL_CODE_REVIEW_LOOP=opencode-go/deepseek-v4.1-flash" \
  "DEV_ENV_EFFORT_CODE_REVIEW_LOOP=max" \
  "OPENAI_API_KEY=$PLANTED_KEY"
printf 'CHAIN-STAGE-START: chain #760 code-review-loop\nrunning\n' > "$FIX/read-760.txt"
set_read_text t760-cr "$FIX/read-760.txt"
add_terminal t760-im chain-760-implement-spec "$WT_A" live "$T_760_IM" 76200 0 '["bash"]'

# 761: stalled marker from the first round, second round running in the same
# reused terminal after the marker (acceptance test).
add_terminal t761 chain-761-implement-spec "$WT_A" live "$T_761_OLD" 76300 76301 \
  '["bash","/tmp/skillbook-chain-761/launch.sh"]'
add_proc 76300 1 /bin/bash
add_proc 76301 76300 /bin/bash /tmp/skillbook-chain-761/launch.sh
add_proc 76302 76301 /bin/sleep 300
set_proc_start_ms 76301 "$T_761_LAUNCH"
printf 'CHAIN-STAGE-START: chain #761 implement-spec\nsecond round\n' > "$FIX/read-761.txt"
set_read_text t761 "$FIX/read-761.txt"
write_marker "$WT_A" 761 implement-spec "$(iso_ms "$T_761_MARKER")" retries-exhausted

# 762: two running launch scripts; the later launch process wins even though
# its terminal was created earlier.
add_terminal t762-im chain-762-implement-spec "$WT_A" live "$T_760_OLD" 76400 76401 \
  '["bash","/tmp/skillbook-chain-762a/launch.sh"]'
add_proc 76400 1 /bin/bash
add_proc 76401 76400 /bin/bash /tmp/skillbook-chain-762a/launch.sh
add_proc 76402 76401 /bin/sleep 300
set_proc_start_ms 76401 "$T_762_IM_LAUNCH"
printf 'CHAIN-STAGE-START: chain #762 implement-spec\n' > "$FIX/read-762a.txt"
set_read_text t762-im "$FIX/read-762a.txt"
add_terminal t762-cr chain-762-code-review-loop "$WT_A" live "$T_760_OLD" 76500 76501 \
  '["bash","/tmp/skillbook-chain-762b/launch.sh"]'
add_proc 76500 1 /bin/bash
add_proc 76501 76500 /bin/bash /tmp/skillbook-chain-762b/launch.sh
add_proc 76502 76501 /bin/sleep 300
set_proc_start_ms 76501 "$T_762_CR_LAUNCH"
printf 'CHAIN-STAGE-START: chain #762 code-review-loop\n' > "$FIX/read-762b.txt"
set_read_text t762-cr "$FIX/read-762b.txt"

# 763: older ended code-review-loop terminal whose status_ms proves later
# activity than the newer ended implement-spec terminal.
add_terminal t763-cr chain-763-code-review-loop "$WT_A" live "$T_763_OLD" 76600 0 '["bash"]'
set_terminal_meta t763-cr ".status_ms = $T_763_STATUS"
add_terminal t763-im chain-763-implement-spec "$WT_A" live "$T_763_IM" 76700 0 '["bash"]'

# 764: terminal created 30 days ago but reused with a recent status_ms: the
# 7-day window and order use the corrected start time; a marker written before
# that launch is stale. 765 is a plain recent ended Stage for the same order.
add_terminal t764 chain-764-code-review-loop "$WT_A" live "$T_764_OLD" 76800 0 '["bash"]'
set_terminal_meta t764 ".status_ms = $T_764_STATUS"
write_marker "$WT_A" 764 code-review-loop "$(iso_ms "$T_764_MARKER")" retries-exhausted
add_terminal t765 chain-765-create-pr "$WT_A" live "$T_765" 76900 0 '["bash"]'

# 766: older ended code-review-loop terminal with a fresh-status timestamp;
# its stalled marker from before that time is ignored.
add_terminal t766-cr chain-766-code-review-loop "$WT_A" live "$T_766_OLD" 77000 0 '["bash"]'
set_terminal_meta t766-cr ".status_ms = $T_766_STATUS"
write_marker "$WT_A" 766 code-review-loop "$(iso_ms "$T_766_MARKER")" retries-exhausted
add_terminal t766-im chain-766-implement-spec "$WT_A" live "$T_766_IM" 77100 0 '["bash"]'

# 767: older finished code-review-loop terminal whose finished_ms is newer than
# the newer ended implement-spec terminal's creation; the later start selects
# the newer Stage and finished_ms never sets stageStartedAt.
add_terminal t767-cr chain-767-code-review-loop "$WT_A" finished "$T_767_OLD" 77200 0 '["bash"]'
set_terminal_meta t767-cr ".finished_ms = $T_767_FINISHED"
add_terminal t767-im chain-767-implement-spec "$WT_A" live "$T_767_IM" 77300 0 '["bash"]'

# 768: older finished code-review-loop terminal closing after the newer failed
# implement-spec Stage start; the newer Stage stays current and keeps its
# failed marker.
add_terminal t768-cr chain-768-code-review-loop "$WT_A" finished "$T_768_OLD" 77400 0 '["bash"]'
set_terminal_meta t768-cr ".finished_ms = $T_768_FINISHED"
add_terminal t768-im chain-768-implement-spec "$WT_A" live "$T_768_IM" 77500 0 '["bash"]'
write_marker "$WT_A" 768 implement-spec "$(iso_ms "$T_768_MARKER")" retries-exhausted

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-launch-order.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "launch-order fixture answers 200" \
  || bad "launch-order fixture code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e \
  --arg launch760 "$(iso_ms "$T_760_LAUNCH")" \
  --arg launch762 "$(iso_ms "$T_762_CR_LAUNCH")" \
  --arg status763 "$(iso_ms "$T_763_STATUS")" \
  --arg status764 "$(iso_ms "$T_764_STATUS")" \
  --arg status766 "$(iso_ms "$T_766_STATUS")" \
  --arg started767 "$(iso_ms "$T_767_IM")" \
  --arg started768 "$(iso_ms "$T_768_IM")" '
  [.chains[].spec] == [766,762,761,760,763,764,765,768,767]
  and ([.chains[] | select(.spec == 760)][0] | .state == "working"
    and .stage == "CODE_REVIEW_LOOP" and .stageStartedAt == $launch760
    and .slot == {position:"primary",agent:"opencode",provider:"opencode-go",
      model:"deepseek-v4.1-flash",effort:"max",modes:[]})
  and ([.chains[] | select(.spec == 761)][0] | .state == "working"
    and .problem == null)
  and ([.chains[] | select(.spec == 762)][0] | .state == "working"
    and .stage == "CODE_REVIEW_LOOP" and .stageStartedAt == $launch762)
  and ([.chains[] | select(.spec == 763)][0] | .state == "idle"
    and .stage == "CODE_REVIEW_LOOP" and .stageStartedAt == $status763)
  and ([.chains[] | select(.spec == 764)][0] | .state == "idle"
    and .stage == "CODE_REVIEW_LOOP" and .stageStartedAt == $status764
    and .problem == null)
  and ([.chains[] | select(.spec == 765)][0] | .stage == "CREATE_PR")
  and ([.chains[] | select(.spec == 766)][0] | .state == "idle"
    and .stage == "CODE_REVIEW_LOOP" and .stageStartedAt == $status766
    and .problem == null)
  and ([.chains[] | select(.spec == 767)][0] | .state == "idle"
    and .stage == "IMPLEMENT_SPEC" and .stageStartedAt == $started767)
  and ([.chains[] | select(.spec == 768)][0] | .state == "failed"
    and .stage == "IMPLEMENT_SPEC" and .stageStartedAt == $started768
    and .problem == "retries exhausted")
' "$FIX/chains-launch-order.json" >/dev/null 2>&1 \
  && ok "running Stage wins, later launch wins, status_ms sets start, later start orders ended Stages and a later finish never hides a failed Stage" \
  || bad "launch-order values: $(redact "$(cat "$FIX/chains-launch-order.json" 2>/dev/null)")"
assert_no_secrets_in "launch-order response carries no planted secret" \
  "$FIX/chains-launch-order.json" "$PLANTED_KEY"
assert_hc_read_only "launch-order fixture"

# ---- 5. unreadable Chain containment ---------------------------------------
echo "== unreadable Chain containment =="
reset_hc
T_740=$((NOW_MS - 10*MIN))
T_741=$((NOW_MS - 9*MIN))
T_742=$((NOW_MS - 8*MIN))
T_743=$((NOW_MS - 7*MIN))
T_744=$((NOW_MS - 6*MIN))

# 740: good running chain.
add_terminal t740 chain-740-implement-spec "$WT_A" live "$T_740" 9200 9201 '["bash","/tmp/skillbook-chain-740/launch.sh"]'
add_proc 9200 1 /bin/bash
add_proc 9201 9200 /bin/bash /tmp/skillbook-chain-740/launch.sh
add_proc 9202 9201 /usr/local/bin/opencode
printf 'CHAIN-STAGE-START: chain #740 implement-spec\n' > "$FIX/read-740.txt"
set_read_text t740 "$FIX/read-740.txt"

# 741: hc read fails with raw secret stderr on a running chain.
add_terminal t741 chain-741-create-pr "$WT_A" live "$T_741" 9300 9301 '["bash","/tmp/skillbook-chain-741/launch.sh"]'
add_proc 9300 1 /bin/bash
add_proc 9301 9300 /bin/bash /tmp/skillbook-chain-741/launch.sh
add_proc 9302 9301 /bin/sleep 300
printf 'hc read exploded %s token=%s %s\n' "$RAW_READ_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT" \
  > "$FIX/hc/read_fail/t741"

# 742: hc read returns malformed JSON with raw secret text.
add_terminal t742 chain-742-babysit-pr "$WT_A" live "$T_742" 9400 9401 '["bash","/tmp/skillbook-chain-742/launch.sh"]'
add_proc 9400 1 /bin/bash
add_proc 9401 9400 /bin/bash /tmp/skillbook-chain-742/launch.sh
add_proc 9402 9401 /bin/sleep 300
printf '{broken %s %s' "$RAW_READ_ERROR" "$PLANTED_OUTPUT" > "$FIX/hc/read_malformed/t742"

# 743: hc get fails with raw secret stderr.
add_terminal t743 chain-743-babysit-pr "$WT_A" live "$T_743" 9500 0 '["bash"]'
printf 'hc get exploded %s %s\n' "$RAW_GET_ERROR" "$PLANTED_PROMPT" > "$FIX/hc/get_fail/t743"

# 744: idle non-running chain whose read would fail; read is not called.
add_terminal t744 chain-744-dev-flow "$WT_A" live "$T_744" 9600 9601 '["bash"]'
add_proc 9600 1 /bin/bash
add_proc 9601 9600 /bin/bash -c 'echo stopped'
printf 'raw read fail %s\n' "$RAW_READ_ERROR" > "$FIX/hc/read_fail/t744"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-unreadable.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "unreadable chains still answer 200 for good chains" \
  || bad "unreadable chains code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '
  (.chains | map(.spec) | sort) == [740,744]
  and ([.chains[] | select(.spec == 740)][0].state) == "working"
  and ([.chains[] | select(.spec == 744)][0].state) == "idle"
  and all(.chains[]; .waitingUntil == null and .problem == null)
' "$FIX/chains-unreadable.json" >/dev/null 2>&1 \
  && ok "hc read/get failures skip only their Chain and an unread idle Chain stays" \
  || bad "unreadable containment values: $(redact "$(cat "$FIX/chains-unreadable.json" 2>/dev/null)")"
assert_read_called t740 "good running chain is read"
assert_read_called t741 "failing running chain is read and skipped"
assert_read_called t742 "malformed-read running chain is read and skipped"
assert_read_called t744 "ended live idle chain is read for its Stage start line even if that read fails"
assert_no_secrets_in "unreadable response carries no raw error text or secret" \
  "$FIX/chains-unreadable.json" "$RAW_GET_ERROR" "$RAW_READ_ERROR" "$PLANTED_KEY" \
  "$PLANTED_PROMPT" "$PLANTED_OUTPUT"
assert_no_secrets_in "server log carries no raw error text or secret after skip" \
  "$LOG" "$RAW_GET_ERROR" "$RAW_READ_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT" "$PLANTED_OUTPUT"
assert_hc_read_only "unreadable fixture"

# ---- 6. read-only: no hc/worktree/DB/GitHub writes or setting changes ------
echo "== read-only: no hc, worktree, DB or GitHub side effects =="
reset_hc
T_750=$((NOW_MS - 4*MIN))
T_751=$((NOW_MS - 3*MIN))
add_terminal t750 chain-750-create-pr "$WT_A" live "$T_750" 9700 9701 '["bash","/tmp/skillbook-chain-750/launch.sh"]'
add_proc 9700 1 /bin/bash
add_proc 9701 9700 /bin/bash /tmp/skillbook-chain-750/launch.sh
add_proc 9702 9701 /bin/sleep 300
cat > "$FIX/read-750.txt" <<EOF
CHAIN-STAGE-START: chain #750 create-pr
WAITING: chain #750 create-pr on xai usage limit until $OLD_ISO
EOF
set_read_text t750 "$FIX/read-750.txt"
add_terminal t751 chain-751-implement-spec "$WT_B" live "$T_751" 9800 0 '["bash"]'
write_marker "$WT_B" 751 implement-spec "$(iso_ms $((T_751 + 1000)))" retries-exhausted \
  "$(jq -n --arg resume "$PLANTED_RESUME" --arg handoff "$PLANTED_HANDOFF" \
    '{resumeCommand:$resume,handoffPath:$handoff}')"
rm -f "$FIX/gh-calls.log"

do_request GET /v1/status "$TOKEN"
[ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/status-before.json"
do_request GET /v1/settings "$TOKEN"
[ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/settings-before.json"
[ ! -s "$FIX/hc/calls.log" ] \
  && ok "status and settings reads do not call hc" \
  || bad "status/settings unexpectedly called hc: $(cat "$FIX/hc/calls.log" 2>/dev/null)"

DB="$FIX/volume/.dev-server/api/settings.db"
STATUS_FILE="$FIX/volume/run/settings-api-status.json"
ENV_FILE="$FIX/volume/run/env"
db_hash_before="$(sha256sum "$DB" | awk '{print $1}')"
status_hash_before="$(sha256sum "$STATUS_FILE" | awk '{print $1}')"
env_hash_before="$(sha256sum "$ENV_FILE" | awk '{print $1}')"
api_listing_before="$(find "$FIX/volume/.dev-server/api" -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)"
repos_before="$(repo_snapshot)"
git_status_before="$(GIT_OPTIONAL_LOCKS=0 git -C "$WT_A" status --porcelain)"
head_before="$(git -C "$WT_A" rev-parse HEAD)"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-readonly.json"
[ "$HTTP_CODE" = 200 ] && jq -e '
  (.chains | map(.spec) | sort) == [750,751]
  and ([.chains[] | select(.spec == 750)][0].state) == "waiting_limit"
  and ([.chains[] | select(.spec == 751)][0].state) == "failed"
' "$FIX/chains-readonly.json" >/dev/null 2>&1 \
  && ok "read-only fixture request succeeds" \
  || bad "read-only fixture request: code=$HTTP_CODE body=$(redact "$(cat "$FIX/chains-readonly.json" 2>/dev/null)")"

[ "$(sha256sum "$DB" | awk '{print $1}')" = "$db_hash_before" ] \
  && [ "$(find "$FIX/volume/.dev-server/api" -maxdepth 1 -type f -printf '%f\n' | LC_ALL=C sort)" = "$api_listing_before" ] \
  && ok "settings database and its files are unchanged by GET /v1/chains" \
  || bad "settings database changed during GET /v1/chains"
[ "$(sha256sum "$STATUS_FILE" | awk '{print $1}')" = "$status_hash_before" ] \
  && [ "$(sha256sum "$ENV_FILE" | awk '{print $1}')" = "$env_hash_before" ] \
  && ok "status file and published session env are unchanged" \
  || bad "status file or session env changed during GET /v1/chains"

do_request GET /v1/settings "$TOKEN"
cmp -s "$HTTP_BODY" "$FIX/settings-before.json" \
  && ok "GET /v1/settings answer is unchanged after GET /v1/chains" \
  || bad "GET /v1/settings answer changed"
do_request GET /v1/status "$TOKEN"
cmp -s "$HTTP_BODY" "$FIX/status-before.json" \
  && ok "GET /v1/status answer is unchanged after GET /v1/chains" \
  || bad "GET /v1/status answer changed"

[ "$(repo_snapshot)" = "$repos_before" ] \
  && ok "worktrees, markers and git repositories are unchanged (content hash)" \
  || bad "worktree, marker or git repository changed during GET /v1/chains"
[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$WT_A" status --porcelain)" = "$git_status_before" ] \
  && [ "$(git -C "$WT_A" rev-parse HEAD)" = "$head_before" ] \
  && ok "git status and HEAD are unchanged" \
  || bad "git status or HEAD changed"
assert_hc_read_only "read-only fixture"
[ ! -s "$FIX/gh-calls.log" ] \
  && ok "no GitHub call was made (gh stub log empty)" \
  || bad "gh stub was called: $(cat "$FIX/gh-calls.log" 2>/dev/null)"

# ---- 7. unit: output parser, marker reader and hc read args -----------------
echo "== unit: state parser, marker reader and hc read call =="
cat > "$FIX/chains-states-unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
const state = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains-state.mjs')).href);
const hc = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains-hc.mjs')).href);

assert.equal(state.normalizeStage('implement-spec'), 'IMPLEMENT_SPEC');
assert.equal(state.normalizeStage('IMPLEMENT_SPEC'), 'IMPLEMENT_SPEC');
assert.equal(state.normalizeStage('create-pr'), 'CREATE_PR');
assert.equal(state.normalizeStage('GRill'), null);
assert.equal(state.normalizeStage('status'), null);
assert.equal(state.normalizeStage(123), null);

const base = { spec: 42, stage: 'IMPLEMENT_SPEC' };
const waiting = [
  'CHAIN-STAGE-START: chain #42 implement-spec',
  'WAITING: chain #42 implement-spec on xai usage limit until 2030-01-02T03:04:05.000Z',
].join('\n');
assert.deepEqual(state.parseTerminalOutput(waiting, base), {
  failed: false,
  problem: null,
  waitingUntil: '2030-01-02T03:04:05.000Z',
});
assert.equal(
  state.parseTerminalOutput(
    'WAITING: chain #42 IMPLEMENT_SPEC on xai usage limit until 2030-01-02T03:04:05Z',
    base
  ).waitingUntil,
  '2030-01-02T03:04:05Z'
);
assert.equal(
  state.parseTerminalOutput(
    'WAITING: chain #42 implement-spec on xai usage limit until not-a-date',
    base
  ).waitingUntil,
  null
);
assert.equal(
  state.parseTerminalOutput(
    'CHAIN-STAGE-START: chain #42 implement-spec\nWAITING: chain #42 implement-spec on xai usage limit until 2030-01-01T00:00:00Z\nCHAIN-STAGE-START: chain #42 implement-spec\n',
    base
  ).waitingUntil,
  null
);
assert.equal(
  state.parseTerminalOutput(
    '\u001b[32mWAITING: chain #42 implement-spec on xai usage limit until 2030-01-02T03:04:05Z\u001b[0m',
    base
  ).waitingUntil,
  '2030-01-02T03:04:05Z'
);
assert.equal(
  state.parseTerminalOutput(
    'WAITING: chain #99 implement-spec on xai usage limit until 2030-01-02T03:04:05Z',
    base
  ).waitingUntil,
  null
);
assert.equal(
  state.parseTerminalOutput(
    'WAITING: chain #42 create-pr on xai usage limit until 2030-01-02T03:04:05Z',
    base
  ).waitingUntil,
  null
);
assert.equal(
  state.parseTerminalOutput(
    'CHAIN-STAGE-START: chain #42 implement-spec\nWAITING: chain #42 implement-spec on xai usage limit until 2030-01-02T03:04:05Z\nlater agent output\n',
    base
  ).waitingUntil,
  null
);
assert.equal(
  state.parseTerminalOutput(
    'CHAIN-STAGE-START: chain #42 implement-spec\nWAITING: chain #42 implement-spec on xai usage limit until 2030-01-02T03:04:05Z\n\n\u001b[0m\n',
    base
  ).waitingUntil,
  '2030-01-02T03:04:05Z'
);

const failed = state.parseTerminalOutput(
  [
    'CHAIN-STAGE-START: chain #42 implement-spec',
    "FAILED: launch error: exited 1 after 5 attempts planted-secret-text",
  ].join('\n'),
  base
);
assert.equal(failed.failed, true);
assert.equal(failed.problem, 'retries exhausted');
assert.equal(failed.problem.includes('planted-secret-text'), false);
const oldFailed = state.parseTerminalOutput(
  [
    'CHAIN-STAGE-START: chain #42 implement-spec',
    "FAILED: chain #42 implement-spec gave up on provider 'xai'",
    'CHAIN-STAGE-START: chain #42 implement-spec',
  ].join('\n'),
  base
);
assert.equal(oldFailed.failed, false);
assert.equal(
  state.parseTerminalOutput(
    [
      'CHAIN-STAGE-START: chain #42 implement-spec',
      'FAILED: provider \'xai\': pre-work failure',
      'FAILED: resume with: resume-secret',
    ].join('\n'),
    base
  ).failed,
  false
);
const unnamed = state.parseTerminalOutput(
  [
    'CHAIN-STAGE-START: chain #42 implement-spec',
    "FAILED: chain #42 implement-spec gave up on provider 'xai'",
  ].join('\n'),
  base
);
assert.equal(unnamed.failed, true);
assert.equal(unnamed.problem, 'stage gave up');
const otherFailed = state.parseTerminalOutput(
  [
    'CHAIN-STAGE-START: chain #42 implement-spec',
    "FAILED: chain #99 implement-spec gave up on provider 'xai'",
  ].join('\n'),
  base
);
assert.equal(otherFailed.failed, false);

const markerDir = path.join(fix, 'unit-marker');
const markerPath = path.join(markerDir, '.scratch/software-factory/stalled-42.json');
fs.mkdirSync(path.dirname(markerPath), { recursive: true });
const started = 1_000_000;
fs.writeFileSync(markerPath, JSON.stringify({
  stage: 'implement-spec',
  reason: 'retries-exhausted',
  at: new Date(started + 1000).toISOString(),
}));
assert.deepEqual(state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'IMPLEMENT_SPEC',
  stageStartedMs: started,
}), { failed: true, problem: 'retries exhausted' });
// Not strictly newer than the Stage start.
assert.equal(state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'IMPLEMENT_SPEC',
  stageStartedMs: started + 1000,
}).failed, false);
// Another Stage.
assert.equal(state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'CREATE_PR',
  stageStartedMs: started,
}).failed, false);
// Unknown free-text reason maps to a fixed safe category.
fs.writeFileSync(markerPath, JSON.stringify({
  stage: 'IMPLEMENT_SPEC',
  reason: 'planted-secret-reason',
  resumeCommand: 'planted-secret-resume',
  at: new Date(started + 2000).toISOString(),
}));
const generic = state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'IMPLEMENT_SPEC',
  stageStartedMs: started,
});
assert.equal(generic.failed, true);
assert.equal(generic.problem.length > 0 && generic.problem.length <= 300, true);
assert.equal(generic.problem.includes('planted-secret'), false);
// Malformed JSON and missing invalid fields are ignored without throwing.
fs.writeFileSync(markerPath, '{broken "planted-secret"');
assert.equal(state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'IMPLEMENT_SPEC',
  stageStartedMs: started,
}).failed, false);
fs.writeFileSync(markerPath, JSON.stringify({ stage: 'implement-spec', reason: 'x', at: 'nope' }));
assert.equal(state.readStalledMarker({
  worktree: markerDir,
  spec: 42,
  stage: 'IMPLEMENT_SPEC',
  stageStartedMs: started,
}).failed, false);

// hc client read calls hc read <address> --json --lines 500 and returns stdout.
let captured = null;
const client = hc.createHcClient({
  env: {},
  testHarness: true,
  hcBinary: '/fake/hc',
  spawnImpl(command, args) {
    captured = { command, args };
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    child.stderr = new EventEmitter();
    process.nextTick(() => {
      child.stdout.emit('data', Buffer.from('{"text":"output","complete":true,"how":"stitched"}'));
      child.emit('close', 0);
    });
    return child;
  },
});
const readResult = await client.read('t9');
assert.deepEqual(captured, { command: '/fake/hc', args: ['read', 't9', '--json', '--lines', '500'] });
assert.equal(readResult.ok, true);
assert.equal(readResult.stdout.includes('output'), true);

console.log('chains states unit ok');
NODE
if "$NODE_BIN" "$FIX/chains-states-unit.mjs" "$DIR" "$FIX" > "$FIX/chains-states-unit.log" 2>&1; then
  ok "unit checks cover output parser, stalled marker freshness and hc read arguments"
else
  bad "states unit checks failed: $(grep -m1 -A8 -E 'AssertionError|Error' "$FIX/chains-states-unit.log" 2>/dev/null | tr '\n' ' ')"
fi

# ---- 8. final log sweep -----------------------------------------------------
echo "== final log sweep =="
assert_no_secrets_in "server log holds no token, planted secret or raw hc text" "$LOG" \
  "$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$PLANTED_ENV" "$PLANTED_REASON" \
  "$PLANTED_HANDOFF" "$PLANTED_PROVIDER" "$RAW_GET_ERROR" "$RAW_READ_ERROR" \
  "$RAW_LS_ERROR"

settings_api_stop ACTIVE_PID PORT
echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
