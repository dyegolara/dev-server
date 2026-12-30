#!/usr/bin/env bash
# test-settings-chains.sh - GET /v1/chains: chain identities, stages, states,
# filters, order, read-only behavior and sanitized failures.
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
FIX="$(mktemp -d /tmp/test-settings-chains.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
. "$DIR/scripts/lib/chains-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

chains_test_isolate_env

mkdir -p "$FIX/home" "$FIX/cleanbin" "$FIX/hc/bin" "$FIX/hc/get" "$FIX/hc/get_fail" \
  "$FIX/hc/get_malformed" "$FIX/proc" "$FIX/repos" "$FIX/worktrees" "$FIX/volume/run"
printf '{"hcRefreshRevision":0}\n' > "$FIX/volume/run/dev-env-state.json"
export HOME="$FIX/home"
printf '2.0.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"
TOKEN='tok-fixture-530-chains'
PLANTED_PROMPT='prompt-fixture-530-secret'
PLANTED_KEY='sk-fixture530-provider-key'
PLANTED_OUTPUT='terminal-output-fixture-530'
PLANTED_RESUME='resume-command-fixture-530'
PLANTED_CMD='command-line-fixture-530'
RAW_GET_ERROR='raw-get-error-fixture-530'
RAW_LS_ERROR='raw-ls-error-fixture-530'
SENSITIVE+=("$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_GET_ERROR" "$RAW_LS_ERROR")

chains_test_stub_tools

WT_A="$(make_repo repo-a 'https://github.com/fixture-owner/repo-a.git' feat/alpha)"
WT_B="$(make_repo repo-b 'git@github.com:fixture-owner/repo-b.git' fix/beta)"
WT_DETACHED="$(make_repo repo-detached 'https://github.com/fixture-owner/repo-detached.git' feat/detach)"
git -C "$WT_DETACHED" checkout -q --detach
WT_MISSING="$FIX/worktrees/gone-worktree"

# Fake hc: reads ls.json, get/<address>.json and read/<address>.json; control
# files under $FIX/hc make ls fail or a single get fail/malformed with raw
# stderr. Every call is logged so tests can assert only read-only ls/get/read
# calls happen.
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
    [ "\${3:-}" = --json ] || exit 3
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
  rm -rf "$FIX/hc/get" "$FIX/hc/get_fail" "$FIX/hc/get_malformed" "$FIX/proc"
  mkdir -p "$FIX/hc/get" "$FIX/hc/get_fail" "$FIX/hc/get_malformed" "$FIX/proc"
  rm -f "$FIX/hc/ls_fail" "$FIX/hc/unexpected.log"
  printf '{"hidden_finished":0,"terminals":[]}\n' > "$FIX/hc/ls.json"
  : > "$FIX/hc/calls.log"
}

HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
CHAIN_KEYS='["branch","preset","problem","repo","slot","spec","stage","stageStartedAt","startedAt","state","waitingUntil","worktree"]'
assert_get_called() { # <addr> <label>
  if grep -qE "^get ${1} " "$FIX/hc/calls.log" 2>/dev/null; then
    ok "$2"
  else
    bad "$2: hc get was not called"
  fi
}
assert_get_not_called() { # <addr> <label>
  if grep -qE "^get ${1} " "$FIX/hc/calls.log" 2>/dev/null; then
    bad "$2: hc get was called"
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

# ---- 1. auth, method guard, empty list and response shape -------------------
echo "== auth, method guard, empty list and response shape =="
do_request GET /v1/chains -
[ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
  && ok "missing token -> 401 with empty body on /v1/chains" \
  || bad "missing token on /v1/chains: code=$HTTP_CODE size=$(body_size)"
do_request GET /v1/chains wrong-token-fixture
[ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
  && ok "wrong token -> 401 with empty body on /v1/chains" \
  || bad "wrong token on /v1/chains: code=$HTTP_CODE size=$(body_size)"
do_request POST /v1/chains -
[ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
  && ok "auth runs before method guard on /v1/chains" \
  || bad "unauthenticated POST /v1/chains: code=$HTTP_CODE size=$(body_size)"

for method in POST PUT PATCH DELETE; do
  do_request "$method" /v1/chains "$TOKEN"
  [ "$HTTP_CODE" = 405 ] && jq -e '.error == "method not allowed"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "authenticated $method /v1/chains -> 405" \
    || bad "authenticated $method /v1/chains: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
done
do_request GET /v1/not-an-endpoint "$TOKEN"
[ "$HTTP_CODE" = 404 ] && jq -e '.error == "not found"' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "unknown path still answers 404" \
  || bad "unknown path: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

do_request GET /v1/chains "$TOKEN"
[ "$HTTP_CODE" = 200 ] \
  && ok "authenticated GET /v1/chains is 200" \
  || bad "GET /v1/chains code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
if jq -e '.checkedAt | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$")' "$HTTP_BODY" >/dev/null 2>&1 \
  && "$NODE_BIN" -e 'const t=Date.parse(process.argv[1]); if(!Number.isFinite(t)||Math.abs(Date.now()-t)>60000) process.exit(1)' \
    "$(jq -r '.checkedAt' "$HTTP_BODY")"; then
  ok "checkedAt is a current ISO UTC timestamp"
else
  bad "checkedAt is not ISO UTC: $(jq -r '.checkedAt // "missing"' "$HTTP_BODY" 2>/dev/null || true)"
fi
jq -e '. | keys | sort == ["chains","checkedAt"]' "$HTTP_BODY" >/dev/null 2>&1 \
  && jq -e '.chains == []' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "no hc terminals is 200 with checkedAt and chains []" \
  || bad "empty list shape: $(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
assert_hc_read_only "empty list"

# ---- 2. chains, stages, working/idle, ignored terminals, two repos ---------
echo "== chains: stages, working/idle, ignored terminals, two repos, missing worktree =="
reset_hc
T_600_DF=$((NOW_MS - 9*DAY))
T_600_IM=$((NOW_MS - 10*MIN))
T_601_A=$((NOW_MS - 20*MIN))
T_601_B=$((NOW_MS - 30*MIN))
T_602=$((NOW_MS - 40*MIN))
T_603=$((NOW_MS - 50*MIN))
T_604=$((NOW_MS - 60*MIN))

# Chain 600: dev-flow then implement-spec launched last, launch script running.
add_terminal t600-df chain-600-dev-flow "$WT_A" finished "$T_600_DF" 6100 0 '["bash"]'
add_terminal t600-im chain-600-implement-spec "$WT_A" live "$T_600_IM" 4100 4102 '["bash"]'
add_proc 4100 1 /bin/bash
add_proc 4101 4100 /bin/bash /tmp/skillbook-chain-fixture-600/launch.sh
add_proc 4102 4101 /usr/local/bin/opencode --provider opencode-go
# Ignored terminals newer than the current stage, plus an ignored-only spec.
add_terminal t600-status chain-600-status "$WT_A" live "$((NOW_MS - 5*MIN))" 0 0 '["bash"]'
add_terminal t600-grill chain-600-grill-with-spec "$WT_A" live "$((NOW_MS - 4*MIN))" 0 0 '["bash"]'
add_terminal t600-manual manual-agent "$WT_A" live "$((NOW_MS - 3*MIN))" 0 0 '["bash"]'
add_terminal t600-unnamed - "$WT_A" live "$((NOW_MS - 2*MIN))" 0 0 '["bash"]'
jq 'del(.name)' "$FIX/hc/get/t600-unnamed.json" > "$FIX/hc/get/t600-unnamed.tmp" \
  && mv "$FIX/hc/get/t600-unnamed.tmp" "$FIX/hc/get/t600-unnamed.json"
add_terminal t650-status chain-650-status "$WT_A" live "$((NOW_MS - 15*MIN))" 0 0 '["bash"]'
add_terminal t650-grill chain-650-grill-with-spec "$WT_A" live "$((NOW_MS - 14*MIN))" 0 0 '["bash"]'
add_terminal t650-manual hand-opened-650 "$WT_A" live "$((NOW_MS - 13*MIN))" 0 0 '["bash"]'
add_terminal t650-unnamed - "$WT_A" live "$((NOW_MS - 12*MIN))" 0 0 '["bash"]'

# Same spec number 601 in two repos/worktrees, one working and one idle.
add_terminal t601-a chain-601-create-pr "$WT_A" live "$T_601_A" 4400 4402 '["opencode"]'
add_proc 4400 1 /bin/bash
add_proc 4401 4400 /bin/bash /tmp/skillbook-chain-fixture-601/launch.sh
add_proc 4402 4401 /usr/local/bin/opencode --provider opencode-go
add_terminal t601-b chain-601-babysit-pr "$WT_B" live "$T_601_B" 4500 4501 '["bash"]'
add_proc 4500 1 /bin/bash
add_proc 4501 4500 /bin/bash -c 'sleep 300'

# Missing worktree, finished stage with a stale descendant, stopped live stage.
add_terminal t602 chain-602-code-review-loop "$WT_MISSING" live "$T_602" 4600 0 '["bash"]'
add_terminal t603 chain-603-dev-flow "$WT_A" finished "$T_603" 4700 0 '["bash"]'
add_proc 4700 1 /bin/bash
add_proc 4701 4700 /bin/bash /tmp/skillbook-chain-fixture-603/launch.sh
add_terminal t604 chain-604-babysit-pr "$WT_B" live "$T_604" 4800 4801 '["bash"]'
add_proc 4800 1 /bin/bash
add_proc 4801 4800 /bin/bash -c 'echo idle'

do_request GET /v1/chains "$TOKEN"
[ "$HTTP_CODE" = 200 ] \
  && ok "populated GET /v1/chains is 200" \
  || bad "populated GET /v1/chains code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
cp "$HTTP_BODY" "$FIX/chains-main.json"

jq -e --argjson keys "$CHAIN_KEYS" '
  (.chains | length) == 6
  and all(.chains[]; ((keys | sort) == $keys)
    and .slot == null and .preset == null
    and .waitingUntil == null and .problem == null)
' "$FIX/chains-main.json" >/dev/null 2>&1 \
  && ok "each chain has the exact chain fields with null slot/preset/waitingUntil/problem" \
  || bad "chain fields shape: $(redact "$(cat "$FIX/chains-main.json" 2>/dev/null)")"

jq -e --arg wtA "$WT_A" --arg wtB "$WT_B" --arg wtMissing "$WT_MISSING" \
  --arg repoA 'fixture-owner/repo-a' --arg repoB 'fixture-owner/repo-b' '
  [.chains[].spec] == [600,601,601,602,603,604]
  and [.chains[].stage] == ["IMPLEMENT_SPEC","CREATE_PR","BABYSIT_PR","CODE_REVIEW_LOOP","DEV_FLOW","BABYSIT_PR"]
  and [.chains[].state] == ["working","working","idle","idle","idle","idle"]
  and [.chains[].worktree] == [$wtA,$wtA,$wtB,$wtMissing,$wtA,$wtB]
  and [.chains[].repo] == [$repoA,$repoA,$repoB,null,$repoA,$repoB]
  and [.chains[].branch] == ["feat/alpha","feat/alpha","fix/beta",null,"feat/alpha","fix/beta"]
' "$FIX/chains-main.json" >/dev/null 2>&1 \
  && ok "chains show stages, states, two repos for spec 601, missing worktree nulls and newest-first order" \
  || bad "chain list values: $(redact "$(cat "$FIX/chains-main.json" 2>/dev/null)")"

jq -e --arg wt "$WT_A" --arg repo 'fixture-owner/repo-a' \
  --arg started "$(iso_ms "$T_600_DF")" --arg stageStarted "$(iso_ms "$T_600_IM")" '
  .chains[0] == {
    spec:600, repo:$repo, branch:"feat/alpha", worktree:$wt,
    state:"working", stage:"IMPLEMENT_SPEC",
    stageStartedAt:$stageStarted, startedAt:$started,
    slot:null, preset:null, waitingUntil:null, problem:null
  }
' "$FIX/chains-main.json" >/dev/null 2>&1 \
  && ok "chain 600 reports dev-flow startedAt, current implement-spec stageStartedAt and working" \
  || bad "chain 600 fields: $(jq -c '.chains[0]' "$FIX/chains-main.json" 2>/dev/null || true)"

jq -e --argjson keys "$CHAIN_KEYS" 'tostring | test("lastActivity|last_activity|last-activity"; "i") | not' \
  "$FIX/chains-main.json" >/dev/null 2>&1 \
  && ok "response has no last-activity field or value" \
  || bad "response mentions last activity: $(redact "$(cat "$FIX/chains-main.json" 2>/dev/null)")"
jq -e --argjson keys "$CHAIN_KEYS" '
  all(.chains[]; (keys | sort) == $keys)
' "$FIX/chains-main.json" >/dev/null 2>&1 \
  && ok "no extra fields leak onto chains" \
  || bad "extra chain fields present"
for addr in t600-df t600-im t601-a t601-b t602 t603 t604; do
  assert_get_called "$addr" "hc get is called for Stage terminal $addr"
done
for addr in t600-status t600-grill t600-manual t600-unnamed t650-status t650-grill t650-manual t650-unnamed; do
  assert_get_not_called "$addr" "hc get is not called for non-Stage terminal $addr"
done
assert_hc_read_only "main fixture"

# ---- 3. default 7-day filter, ?all=true and order ---------------------------
echo "== default 7-day filter and ?all=true =="
reset_hc
T_610=$((NOW_MS - 30*DAY))
T_611=$((NOW_MS - 6*DAY))
T_612=$((NOW_MS - 8*DAY))
add_terminal t610 chain-610-implement-spec "$WT_A" live "$T_610" 5100 5101 '["bash"]'
add_proc 5100 1 /bin/bash
add_proc 5101 5100 /bin/bash /tmp/skillbook-chain-fixture-610/launch.sh
add_terminal t611 chain-611-dev-flow "$WT_B" live "$T_611" 5200 0 '["bash"]'
add_terminal t612 chain-612-create-pr "$WT_A" finished "$T_612" 5300 0 '["bash"]'

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-default.json"
jq -e '[.chains[].spec] == [611,610] and [.chains[].state] == ["idle","working"]' \
  "$FIX/chains-default.json" >/dev/null 2>&1 \
  && ok "default list keeps recent non-working and old working chains, drops old idle, newest first" \
  || bad "default filter/order: $(redact "$(cat "$FIX/chains-default.json" 2>/dev/null)")"
jq -e '.chains[0].stage == "DEV_FLOW" and .chains[0].startedAt == .chains[0].stageStartedAt' \
  "$FIX/chains-default.json" >/dev/null 2>&1 \
  && ok "a Chain appears from dev-flow on" \
  || bad "dev-flow chain fields: $(redact "$(cat "$FIX/chains-default.json" 2>/dev/null)")"

do_request GET '/v1/chains?all=false' "$TOKEN"
jq -e '[.chains[].spec] == [611,610]' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "all=false keeps the default filter" \
  || bad "all=false order/filter: $(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

do_request GET '/v1/chains?all=true' "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-all.json"
jq -e '[.chains[].spec] == [611,612,610]' "$FIX/chains-all.json" >/dev/null 2>&1 \
  && ok "all=true includes old idle chain in newest-first order" \
  || bad "all=true filter/order: $(redact "$(cat "$FIX/chains-all.json" 2>/dev/null)")"
assert_hc_read_only "filter fixture"

# ---- 3b. detached HEAD (rebase in progress) reports branch null ------------
echo "== detached HEAD reports branch null =="
reset_hc
add_terminal t640 chain-640-dev-flow "$WT_DETACHED" live "$((NOW_MS - 2*MIN))" 6400 0 '["bash"]'
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-detached.json"
[ "$HTTP_CODE" = 200 ] && jq -e --arg wt "$WT_DETACHED" '
  (.chains | length) == 1
  and .chains[0].spec == 640
  and .chains[0].worktree == $wt
  and .chains[0].repo == "fixture-owner/repo-detached"
  and .chains[0].branch == null
' "$FIX/chains-detached.json" >/dev/null 2>&1 \
  && ok "a detached HEAD reports branch null, never HEAD" \
  || bad "detached HEAD values: $(redact "$(cat "$FIX/chains-detached.json" 2>/dev/null)")"
assert_hc_read_only "detached HEAD fixture"

# ---- 4. planted secrets and an unreadable chain among good ones ------------
echo "== planted secrets and unreadable chain containment =="
reset_hc
T_620=$((NOW_MS - 5*MIN))
add_terminal t620 chain-620-implement-spec "$WT_A" live "$T_620" 6000 6001 '["bash"]'
add_proc 6000 1 /bin/bash
add_proc 6001 6000 /bin/bash /tmp/skillbook-chain-planted/launch.sh \
  "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_CMD"
printf 'PLANTED_PROMPT=%s\0PLANTED_KEY=%s\0RESUME=%s\0OUTPUT=%s\0' \
  "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_RESUME" "$PLANTED_OUTPUT" \
  > "$FIX/proc/6001/environ"
jq --arg prompt "$PLANTED_PROMPT" --arg key "$PLANTED_KEY" --arg out "$PLANTED_OUTPUT" \
  --arg resume "$PLANTED_RESUME" --arg cmd "$PLANTED_CMD" '
  .title = $prompt
  | .labels = {title:$out, resume:$resume}
  | .reason = $resume
  | .output = $out
  | .foreground.argv = [$cmd, $prompt, $key]
  | .foreground.name = "bash"
' "$FIX/hc/get/t620.json" > "$FIX/hc/get/t620.tmp" \
  && mv "$FIX/hc/get/t620.tmp" "$FIX/hc/get/t620.json"

# Bad chain 621: hc get fails with raw stderr; bad chain 622: malformed get JSON.
add_terminal tbad1 chain-621-create-pr "$WT_A" live "$((NOW_MS - 4*MIN))" 6100 0 '["bash"]'
printf 'hc get exploded %s %s token=%s\n' "$RAW_GET_ERROR" "$PLANTED_PROMPT" "$PLANTED_KEY" \
  > "$FIX/hc/get_fail/tbad1"
add_terminal tbad2 chain-622-babysit-pr "$WT_A" live "$((NOW_MS - 3*MIN))" 6200 0 '["bash"]'
printf '{broken %s %s' "$RAW_GET_ERROR" "$PLANTED_OUTPUT" > "$FIX/hc/get_malformed/tbad2"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-unreadable.json"
[ "$HTTP_CODE" = 200 ] \
  && ok "unreadable chain still answers 200 for good chains" \
  || bad "unreadable chain code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '[.chains[].spec] == [620] and .chains[0].state == "working"' \
  "$FIX/chains-unreadable.json" >/dev/null 2>&1 \
  && ok "unreadable chains are contained and do not hide the good chain" \
  || bad "unreadable chain result: $(redact "$(cat "$FIX/chains-unreadable.json" 2>/dev/null)")"
assert_no_secrets_in "chains response carries no planted prompt/key/output/resume/cmd" \
  "$FIX/chains-unreadable.json" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_GET_ERROR"
assert_no_secrets_in "server log carries no planted or raw hc error text" \
  "$LOG" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_GET_ERROR"
assert_hc_read_only "unreadable fixture"

# ---- 5. hc down -> sanitized 503; other routes answer ----------------------
echo "== hc ls failure -> sanitized 503, other routes stay up =="
printf 'hc daemon exploded %s token=%s\n' "$RAW_LS_ERROR" "$PLANTED_KEY" > "$FIX/hc/ls_fail"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-down.json"
[ "$HTTP_CODE" = 503 ] \
  && ok "hc ls failure answers 503" \
  || bad "hc down code=$HTTP_CODE body=$(redact "$(cat "$FIX/chains-down.json" 2>/dev/null)")"
jq -e '(.problem | type == "string" and length > 0)
       and (.error | type == "string" and length > 0)' "$FIX/chains-down.json" >/dev/null 2>&1 \
  && ok "hc failure response carries a sanitized problem" \
  || bad "hc failure shape: $(redact "$(cat "$FIX/chains-down.json" 2>/dev/null)")"
assert_no_secrets_in "503 response carries no raw hc error text" \
  "$FIX/chains-down.json" "$RAW_LS_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT"
assert_no_secrets_in "server log carries no raw hc ls error text" \
  "$LOG" "$RAW_LS_ERROR" "$PLANTED_KEY" "$PLANTED_PROMPT"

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
[ "$HTTP_CODE" = 200 ] && jq -e '[.chains[].spec] == [620]' "$HTTP_BODY" >/dev/null 2>&1 \
  && ok "GET /v1/chains recovers after hc answers again" \
  || bad "chains recovery: code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

# ---- 6. read-only: no hc/worktree/git/DB/GitHub writes or setting changes ---
echo "== read-only: no hc, worktree, git, DB or GitHub side effects =="
reset_hc
add_terminal t630 chain-630-create-pr "$WT_A" live "$((NOW_MS - 2*MIN))" 6300 6301 '["bash"]'
add_proc 6300 1 /bin/bash
add_proc 6301 6300 /bin/bash /tmp/skillbook-chain-fixture-630/launch.sh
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
[ "$HTTP_CODE" = 200 ] && jq -e '[.chains[].spec] == [630]' "$FIX/chains-readonly.json" >/dev/null 2>&1 \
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
  && ok "worktrees and git repositories are unchanged (content hash)" \
  || bad "worktree or git repository changed during GET /v1/chains"
[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$WT_A" status --porcelain)" = "$git_status_before" ] \
  && [ "$(git -C "$WT_A" rev-parse HEAD)" = "$head_before" ] \
  && ok "git status and HEAD are unchanged" \
  || bad "git status or HEAD changed"
assert_hc_read_only "read-only fixture"
[ ! -s "$FIX/gh-calls.log" ] \
  && ok "no GitHub call was made (gh stub log empty)" \
  || bad "gh stub was called: $(cat "$FIX/gh-calls.log" 2>/dev/null)"

# ---- 7. unit: parsers, CLI flag, socket guard and no-auto-start -------------
echo "== unit: parsers, runtime flag, socket guard and production no-auto-start =="
cat > "$FIX/chains-unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
const chains = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains.mjs')).href);
const hc = await import(pathToFileURL(path.join(dir, 'docker/settings-api/chains-hc.mjs')).href);
const runtime = await import(pathToFileURL(path.join(dir, 'docker/settings-api/runtime.mjs')).href);
const seams = await import(pathToFileURL(path.join(dir, 'docker/settings-api/seams.mjs')).href);

// Stage terminal names map kebab stages to catalog keys and ignore non-stages.
assert.deepEqual(chains.parseStageTerminalName('chain-1-dev-flow'), { spec: 1, stage: 'DEV_FLOW' });
assert.deepEqual(chains.parseStageTerminalName('chain-602-implement-spec'), { spec: 602, stage: 'IMPLEMENT_SPEC' });
assert.deepEqual(chains.parseStageTerminalName('chain-3-code-review-loop'), { spec: 3, stage: 'CODE_REVIEW_LOOP' });
assert.deepEqual(chains.parseStageTerminalName('chain-4-create-pr'), { spec: 4, stage: 'CREATE_PR' });
assert.deepEqual(chains.parseStageTerminalName('chain-5-babysit-pr'), { spec: 5, stage: 'BABYSIT_PR' });
for (const ignored of ['chain-1-status', 'chain-1-grill-with-spec', 'chain-1-grill', 'manual-agent', '', undefined, null]) {
  assert.equal(chains.parseStageTerminalName(ignored), null, `unexpected stage parse for ${String(ignored)}`);
}

// Remote URL parsing to owner/repo, never returning credentials or the URL.
assert.equal(chains.parseRepoFromRemote('https://github.com/owner/repo.git'), 'owner/repo');
assert.equal(chains.parseRepoFromRemote('https://user:token@github.com/owner/repo'), 'owner/repo');
assert.equal(chains.parseRepoFromRemote('git@github.com:owner/repo.git'), 'owner/repo');
assert.equal(chains.parseRepoFromRemote('ssh://git@github.com/owner/repo.git'), 'owner/repo');
assert.equal(chains.parseRepoFromRemote('https://github.com/owner/repo/'), 'owner/repo');
assert.equal(chains.parseRepoFromRemote('not a remote'), null);
assert.equal(chains.parseRepoFromRemote(''), null);

// Launch-script detection traverses descendants of terminal and foreground
// pids in the fake proc root; a finished hc terminal is always idle.
const unitProc = path.join(fix, 'unit-proc');
for (const [pid, ppid, args] of [
  [100, 1, ['/bin/bash']],
  [101, 100, ['/bin/bash', '/tmp/skillbook-chain-unit-a/launch.sh', 'prompt', 'key']],
  [200, 1, ['/usr/local/bin/opencode']],
  [300, 200, ['/bin/bash']],
  [301, 300, ['/bin/bash', '/tmp/skillbook-chain-unit-b/launch.sh']],
  [400, 1, ['/bin/bash']],
  [401, 400, ['/bin/bash', '-c', 'sleep 30']],
]) {
  const dir = path.join(unitProc, String(pid));
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'stat'), `${pid} (fixture) S ${ppid} 1 1 1 0 -1\n`);
  fs.writeFileSync(path.join(dir, 'cmdline'), args.map((arg) => `${arg}\0`).join(''));
}
assert.equal(chains.isLaunchRunning({ procRoot: unitProc, roots: [100] }), true);
assert.equal(chains.isLaunchRunning({ procRoot: unitProc, roots: [200] }), true);
assert.equal(chains.isLaunchRunning({ procRoot: unitProc, roots: [400] }), false);
assert.equal(
  chains.resolveTerminalState({ terminal: { state: 'finished', pid: 100, foregroundPid: 101 }, procRoot: unitProc }).state,
  'idle'
);
assert.equal(
  chains.resolveTerminalState({ terminal: { state: 'live', pid: 100, foregroundPid: null }, procRoot: unitProc }).state,
  'working'
);

// New CLI override is a flag, default /proc, and not a deploy env knob.
assert.equal(runtime.DEFAULTS.chainsProcRoot, '/proc');
assert.equal(runtime.parseRuntimeOptions([]).chainsProcRoot, '/proc');
assert.equal(runtime.parseRuntimeOptions(['--chains-proc-root', '/fake/proc']).chainsProcRoot, '/fake/proc');
assert.throws(() => runtime.parseRuntimeOptions(['--chains-proc-root']));
assert.equal(seams.TEST_SEAM_ENV_KEYS.includes('CHAINS_PROC_ROOT'), false);

// hc socket path from core.lock or default.sock, and listener detection.
const homeDefault = path.join(fix, 'unit-home-default');
assert.equal(
  hc.hcSocketPath(homeDefault),
  path.join(homeDefault, '.local/state/herdr-core/default/default.sock')
);
const sockDir = path.join(fix, 'unit-socket');
fs.mkdirSync(sockDir, { recursive: true });
const sockPath = path.join(sockDir, 'default.sock');
const lockHome = path.join(fix, 'unit-home-lock');
fs.mkdirSync(path.join(lockHome, '.local/state/herdr-core/default'), { recursive: true });
fs.writeFileSync(path.join(lockHome, '.local/state/herdr-core/default/core.lock'), `${sockPath}\n`);
assert.equal(hc.hcSocketPath(lockHome), sockPath);

const server = net.createServer();
await new Promise((resolve, reject) => {
  server.once('error', reject);
  server.listen(sockPath, resolve);
});
const procNet = path.join(fix, 'unit-procnet');
const header = 'Num       RefCount Protocol Flags    Type St Inode Path\n';
fs.writeFileSync(procNet, `${header}0000000000000000: 00000002 00000000 00010000 0001 01 12345 ${sockPath}\n`);
assert.equal(hc.socketHasListener({ socketPath: sockPath, procNetUnixPath: procNet }), true);
assert.equal(hc.socketHasListener({ socketPath: path.join(sockDir, 'other.sock'), procNetUnixPath: procNet }), false);
fs.writeFileSync(procNet, `${header}0000000000000000: 00000002 00000000 00010000 0001 02 12345 ${sockPath}\n`);
assert.equal(hc.socketHasListener({ socketPath: sockPath, procNetUnixPath: procNet }), false);
fs.writeFileSync(procNet, `${header}0000000000000000: 00000002 00000000 00000000 0001 01 12345 ${sockPath}\n`);
assert.equal(hc.socketHasListener({ socketPath: sockPath, procNetUnixPath: procNet }), false);
await new Promise((resolve) => server.close(resolve));

// Production hc invocation uses the dev identity and no secrets; test harness
// skips the socket check and setpriv.
const identity = hc.hcDevIdentity({
  DEVSERVER_HOME: '/vol',
  DEVSERVER_USER: 'dev',
  DEVSERVER_UID: '1234',
  DEVSERVER_GID: '2345',
  PATH: '/usr/bin',
});
assert.equal(identity.volumeRoot, '/vol');
assert.equal(identity.user, 'dev');
assert.equal(identity.uid, 1234);
assert.equal(identity.gid, 2345);
const invoked = hc.hcInvocation({
  identity,
  binary: '/usr/local/bin/hc',
  isRoot: true,
  testHarness: false,
  env: { DEVSERVER_API_TOKEN: 'poison', OPENAI_API_KEY: 'poison', PATH: '/usr/bin' },
});
assert.equal(invoked.command, '/usr/bin/setpriv');
assert.deepEqual(invoked.args, ['--reuid=1234', '--regid=2345', '--clear-groups', '/usr/local/bin/hc']);
assert.equal(invoked.env.HOME, '/vol');
assert.equal(invoked.env.USER, 'dev');
assert.equal(invoked.env.LOGNAME, 'dev');
assert.equal(invoked.env.PATH, '/vol/.local/bin:/usr/local/bin:/usr/bin:/bin');
assert.equal(invoked.env.DEVSERVER_API_TOKEN, undefined);
assert.equal(invoked.env.OPENAI_API_KEY, undefined);
const nonRoot = hc.hcInvocation({
  identity,
  binary: '/usr/local/bin/hc',
  isRoot: false,
  testHarness: false,
  env: {},
});
assert.equal(nonRoot.command, '/usr/local/bin/hc');
assert.deepEqual(nonRoot.args, []);
assert.equal(nonRoot.env.HOME, '/vol');
const harness = hc.hcInvocation({
  identity,
  binary: '/fake/hc',
  isRoot: true,
  testHarness: true,
  env: { PATH: '/test/bin', HOME: '/test/home', DEVSERVER_HOME: '/test/volume' },
});
assert.equal(harness.command, '/fake/hc');
assert.deepEqual(harness.args, []);
assert.equal(harness.env.PATH, '/test/bin');

// Outside the test harness, no socket listener means a sanitized failure
// before hc is located or spawned (so hc cannot auto-start a stopped core).
const guardHome = path.join(fix, 'guard-home');
fs.mkdirSync(path.join(guardHome, '.local/state/herdr-core/default'), { recursive: true });
const guardProc = path.join(fix, 'guard-proc');
fs.mkdirSync(path.join(guardProc, 'net'), { recursive: true });
fs.writeFileSync(path.join(guardProc, 'net/unix'), header);
const marker = path.join(fix, 'guard-hc-called');
const guardBin = path.join(guardHome, '.local/bin');
fs.mkdirSync(guardBin, { recursive: true });
fs.writeFileSync(path.join(guardBin, 'hc'), `#!/bin/sh\necho called > '${marker}'\nprintf '{"terminals":[]}'\n`);
fs.chmodSync(path.join(guardBin, 'hc'), 0o755);
const service = chains.createChainsService({
  env: {
    DEVSERVER_HOME: guardHome,
    DEVSERVER_USER: 'dev',
    DEVSERVER_UID: '1000',
    DEVSERVER_GID: '1000',
    HC_REFRESH_LOCK_FILE: path.join(fix, 'no-such-refresh.lock'),
    PATH: guardBin,
  },
  procRoot: guardProc,
  testHarness: false,
});
let problem = null;
try {
  await service.listChains({ all: true });
} catch (err) {
  problem = err && err.problem;
}
assert.equal(problem, 'hc core not running');
assert.equal(fs.existsSync(marker), false, 'hc was spawned without a core listener');

console.log('chains unit ok');
NODE
if "$NODE_BIN" "$FIX/chains-unit.mjs" "$DIR" "$FIX" > "$FIX/chains-unit.log" 2>&1; then
  ok "unit checks cover stage names, repo parse, flag, socket guard and no-auto-start"
else
  bad "chains unit checks failed: $(grep -m1 -A8 -E 'AssertionError|Error' "$FIX/chains-unit.log" 2>/dev/null | tr '\n' ' ')"
fi

# ---- 8. final log sweep -----------------------------------------------------
echo "== final log sweep =="
assert_no_secrets_in "server log holds no token, planted secret or raw hc text" "$LOG" \
  "$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$RAW_GET_ERROR" "$RAW_LS_ERROR"

settings_api_stop ACTIVE_PID PORT
echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
