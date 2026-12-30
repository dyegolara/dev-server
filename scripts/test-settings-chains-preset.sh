#!/usr/bin/env bash
# test-settings-chains-preset.sh - GET /v1/chains preset from the Stage process
# environment and slot from the Agent process or step-down lines.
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
FIX="$(mktemp -d /tmp/test-settings-chains-preset.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
. "$DIR/scripts/lib/chains-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

chains_test_isolate_env

mkdir -p "$FIX/home" "$FIX/cleanbin" "$FIX/hc/bin" "$FIX/hc/get" "$FIX/hc/read" \
  "$FIX/hc/read_fail" "$FIX/proc" "$FIX/repos" "$FIX/worktrees" "$FIX/volume/run"
printf '{"hcRefreshRevision":0}\n' > "$FIX/volume/run/dev-env-state.json"
export HOME="$FIX/home"
printf '2.3.0\n' > "$FIX/version"
NODE_BIN="$(command -v node)"
TOKEN='tok-fixture-532-chains-preset'
PLANTED_PROMPT='prompt-fixture-532-secret'
PLANTED_KEY='sk-fixture532-provider-key'
PLANTED_OUTPUT='terminal-output-fixture-532'
PLANTED_RESUME='resume-command-fixture-532'
PLANTED_CMD='command-line-fixture-532'
PLANTED_RAW_READ='raw-read-error-fixture-532'
PLANTED_KEY_ENV='key-env-fixture-532'
SENSITIVE+=("$TOKEN" "$PLANTED_PROMPT" "$PLANTED_KEY" "$PLANTED_OUTPUT" \
  "$PLANTED_RESUME" "$PLANTED_CMD" "$PLANTED_RAW_READ" "$PLANTED_KEY_ENV")

chains_test_stub_tools

WT_A="$(make_repo repo-a 'https://github.com/fixture-owner/repo-a.git' feat/preset)"

# Fake hc: read-only ls/get/read over fixture files. Every call is logged so
# tests can assert only read-only queries happen.
cat > "$FIX/hc/bin/hc" <<EOF
#!/usr/bin/env bash
set -u
HC_DIR="$FIX/hc"
printf '%s\n' "\$*" >> "\$HC_DIR/calls.log"
case "\${1:-}" in
  ls)
    [ "\${2:-}" = --json ] && [ "\${3:-}" = --all ] || exit 3
    cat "\$HC_DIR/ls.json"
    exit 0
    ;;
  get)
    addr="\${2:-}"
    [ "\${3:-}" = --json ] || exit 3
    if [ -f "\$HC_DIR/get/\$addr.json" ]; then
      cat "\$HC_DIR/get/\$addr.json"
      exit 0
    fi
    printf 'hc: address not found\n' >&2
    exit 1
    ;;
  read)
    addr="\${2:-}"
    if [ -f "\$HC_DIR/read_fail/\$addr" ]; then
      cat "\$HC_DIR/read_fail/\$addr" >&2
      exit 1
    fi
    if [ -f "\$HC_DIR/read/\$addr.json" ]; then
      cat "\$HC_DIR/read/\$addr.json"
      exit 0
    fi
    printf 'hc: address not found\n' >&2
    exit 1
    ;;
  *)
    printf '%s\n' "\$*" >> "\$HC_DIR/unexpected.log"
    exit 4
    ;;
esac
EOF
chmod 755 "$FIX/hc/bin/hc"

reset_hc() {
  rm -rf "$FIX/hc/get" "$FIX/hc/read" "$FIX/hc/read_fail" "$FIX/proc"
  mkdir -p "$FIX/hc/get" "$FIX/hc/read" "$FIX/hc/read_fail" "$FIX/proc"
  rm -f "$FIX/hc/unexpected.log"
  printf '{"hidden_finished":0,"terminals":[]}\n' > "$FIX/hc/ls.json"
  : > "$FIX/hc/calls.log"
}

set_read_text() { # <addr> <text>
  jq -n --arg text "$2" '{text:$text,complete:true,how:"stitched"}' \
    > "$FIX/hc/read/$1.json"
}

write_env_raw() { # <pid> <NAME=VALUE>...
  local pid="$1"; shift
  mkdir -p "$FIX/proc/$pid"
  "$NODE_BIN" -e '
    const fs = require("node:fs");
    const [out, ...entries] = process.argv.slice(1);
    fs.writeFileSync(out, entries.join("\0") + (entries.length ? "\0" : ""));
  ' "$FIX/proc/$pid/environ" "$@"
}

write_env_from_file() { # <pid> <env-file> <extra NAME=VALUE>...
  local pid="$1" env_file="$2"; shift 2
  mkdir -p "$FIX/proc/$pid"
  "$NODE_BIN" -e '
    const fs = require("node:fs");
    const [out, envFile, ...extra] = process.argv.slice(1);
    const entries = [];
    const text = fs.readFileSync(envFile, "utf8");
    for (const line of text.split(/\r?\n/)) {
      if (!line || line.startsWith("#")) continue;
      const eq = line.indexOf("=");
      if (eq <= 0) continue;
      const name = line.slice(0, eq);
      if (!name.startsWith("DEV_ENV_")) continue;
      entries.push(line);
    }
    for (const item of extra) entries.push(item);
    fs.writeFileSync(out, entries.join("\0") + (entries.length ? "\0" : ""));
  ' "$FIX/proc/$pid/environ" "$env_file" "$@"
}

write_planted_env() { # <pid> <env-file-or-dash>
  local pid="$1" env_file="$2"
  local -a extras=("OPENAI_API_KEY=$PLANTED_KEY" "PROMPT_TEXT=$PLANTED_PROMPT" \
    "GITHUB_TOKEN=$PLANTED_KEY_ENV" "DEV_ENV_PROVIDER=anthropic")
  if [ "$env_file" = "-" ]; then
    write_env_raw "$pid" "${extras[@]}"
  else
    write_env_from_file "$pid" "$env_file" "${extras[@]}"
  fi
}

# Seed the settings database directly after boot created its schema. The API
# publishes the session env from these rows on the next boot, so the fixture
# process environments carry the real published slot variables.
cat > "$FIX/seed-db.mjs" <<'NODE'
import fs from 'node:fs';
import { DatabaseSync } from 'node:sqlite';

const [dbPath, seedPath] = process.argv.slice(2);
const seed = JSON.parse(fs.readFileSync(seedPath, 'utf8'));
const db = new DatabaseSync(dbPath);
db.exec('PRAGMA busy_timeout = 5000');
db.exec('BEGIN IMMEDIATE');
try {
  db.exec('DELETE FROM slots');
  db.exec('DELETE FROM warnings');
  const insert = db.prepare(
    'INSERT INTO slots(stage, position, agent, provider, model, effort, modes) VALUES (?, ?, ?, ?, ?, ?, ?)'
  );
  for (const slot of seed.slots) {
    insert.run(
      slot.stage,
      slot.position,
      slot.agent,
      slot.provider,
      slot.model ?? null,
      slot.effort ?? null,
      JSON.stringify(slot.modes ?? [])
    );
  }
  const revision = String(seed.revision ?? 1);
  const setMeta = db.prepare(
    'INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value'
  );
  setMeta.run('revision', revision);
  setMeta.run('published_revision', revision);
  setMeta.run('hc_refresh_revision', revision);
  setMeta.run('hc_refresh_state', 'applied');
  setMeta.run('hc_refresh_reason', '');
  db.exec('COMMIT');
} catch (err) {
  try { db.exec('ROLLBACK'); } catch {}
  db.close();
  throw err;
}
db.close();
NODE

seed_db() { # <seed-json>
  local seed="$1" revision
  "$NODE_BIN" "$FIX/seed-db.mjs" "$FIX/volume/.dev-server/api/settings.db" "$seed" \
    >/dev/null 2>&1 || bad "seed-db failed for $(basename "$seed")"
  revision="$(jq -r '.revision // 1' "$seed")"
  printf '{"hcRefreshRevision":%s}\n' "$revision" > "$FIX/volume/run/dev-env-state.json"
}

cat > "$FIX/seed-initial.json" <<'JSON'
{
  "revision": 1,
  "slots": [
    {"stage":"GRILL","position":"primary","agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"max","modes":["fast"]},
    {"stage":"DEV_FLOW","position":"primary","agent":"pi","provider":"opencode-go","model":"glm-5.3","effort":"none","modes":["fast"]},
    {"stage":"DEV_FLOW","position":"fallback_1","agent":"codex","provider":"openai","model":"gpt-6.3-astra","effort":"high","modes":["fast"]},
    {"stage":"IMPLEMENT_SPEC","position":"primary","agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"max","modes":[]},
    {"stage":"IMPLEMENT_SPEC","position":"fallback_1","agent":"grok-build","provider":"xai","model":"grok-4.7","effort":"high","modes":[]},
    {"stage":"IMPLEMENT_SPEC","position":"fallback_2","agent":"claude-code","provider":"anthropic","model":"claude-opus-5-5","effort":"high","modes":["fast","ultracode"]},
    {"stage":"CODE_REVIEW_LOOP","position":"primary","agent":"pi","provider":"openrouter","model":"vendor/model-a","effort":"off","modes":[]},
    {"stage":"CREATE_PR","position":"primary","agent":"copilot","provider":"copilot","model":"copilot-fixture","effort":"medium","modes":[]}
  ]
}
JSON

cat > "$FIX/seed-changed.json" <<'JSON'
{
  "revision": 2,
  "slots": [
    {"stage":"GRILL","position":"primary","agent":"opencode","provider":"opencode-go","model":"deepseek-v4.1-flash","effort":"max","modes":["fast"]},
    {"stage":"DEV_FLOW","position":"primary","agent":"pi","provider":"opencode-go","model":"glm-5.3","effort":"none","modes":["fast"]},
    {"stage":"DEV_FLOW","position":"fallback_1","agent":"codex","provider":"openai","model":"gpt-6.3-astra","effort":"high","modes":["fast"]},
    {"stage":"IMPLEMENT_SPEC","position":"primary","agent":"opencode","provider":"opencode-go","model":"glm-5.3","effort":"high","modes":[]},
    {"stage":"IMPLEMENT_SPEC","position":"fallback_1","agent":"grok-build","provider":"xai","model":"grok-4.7","effort":"high","modes":[]},
    {"stage":"IMPLEMENT_SPEC","position":"fallback_2","agent":"claude-code","provider":"anthropic","model":"claude-opus-5-5","effort":"high","modes":["fast","ultracode"]},
    {"stage":"CODE_REVIEW_LOOP","position":"primary","agent":"pi","provider":"openrouter","model":"vendor/model-a","effort":"off","modes":[]},
    {"stage":"CREATE_PR","position":"primary","agent":"copilot","provider":"copilot","model":"copilot-fixture","effort":"medium","modes":[]},
    {"stage":"BABYSIT_PR","position":"primary","agent":"hermes","provider":"nousresearch/portal","model":"hermes-model","effort":null,"modes":[]}
  ]
}
JSON

api_round() {
  local log="$1"
  shift
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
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
    --chains-proc-root "$FIX/proc"
}
API_ROUND=0
ACTIVE_PID=""
PORT=""
LOG=""
start_api() {
  API_ROUND=$((API_ROUND + 1))
  LOG="$FIX/server-$API_ROUND.log"
  api_round "$LOG" "$@"
}
stop_api() { settings_api_stop ACTIVE_PID PORT; }
restart_api() {
  stop_api
  if ! start_api; then
    echo "PASS=$pass FAIL=$fail"
    exit 1
  fi
}

HTTP_BODY="$FIX/http.body"
HTTP_CODE=""
# Write one running Stage chain: terminal shell pid, launch script pid and one
# Agent pid, with the Stage env on the launch and Agent processes.
add_stage_chain() { # <addr> <spec> <kebab> <created_ms> <pidbase> <env-file> <agent-arg...>
  local addr="$1" spec="$2" kebab="$3" created="$4" base="$5" env_file="$6"
  shift 6
  local tpid="$base" lpid=$((base + 1)) apid=$((base + 2))
  local launch="/tmp/skillbook-chain-fixture-$spec/launch.sh"
  add_proc "$tpid" 1 /bin/bash
  add_proc "$lpid" "$tpid" /bin/bash "$launch" "$PLANTED_PROMPT"
  add_proc "$apid" "$lpid" "$@"
  write_planted_env "$lpid" "$env_file"
  write_planted_env "$apid" "$env_file"
  local fgargv
  fgargv="$(jq -cn --arg l "$launch" '["bash", $l]')"
  add_terminal "$addr" "chain-$spec-$kebab" "$WT_A" live "$created" "$tpid" "$lpid" "$fgargv"
  set_read_text "$addr" "output $PLANTED_OUTPUT $PLANTED_RESUME"
}

# Start once to create the schema, seed settings, then boot again so the API
# publishes the real session env file from those rows.
reset_hc
if ! start_api; then
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi
stop_api
seed_db "$FIX/seed-initial.json"
if ! start_api; then
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi
cp "$FIX/volume/run/env" "$FIX/env-initial"
if grep -qx 'DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode' "$FIX/env-initial" \
  && grep -qx 'DEV_ENV_MODEL_GRILL=opencode-go/deepseek-v4.1-flash-fast' "$FIX/env-initial" \
  && ! grep -q '^DEV_ENV_MODES_GRILL=' "$FIX/env-initial"; then
  ok "fixture starts from the published session env of the seeded Settings"
else
  bad "fixture session env does not hold the published slot variables"
fi

NOW_MS="$("$NODE_BIN" -e 'process.stdout.write(String(Date.now()))')"
MIN=60000

# ---- 1. preset matches GET /v1/settings; primary slot from Agent argv -------
echo "== preset matches GET /v1/settings, six Stages and model-id representation =="
reset_hc
T_700=$((NOW_MS - 5*MIN))
add_proc 7000 1 /bin/bash
add_proc 7001 7000 /bin/bash /tmp/skillbook-chain-fixture-700/launch.sh "$PLANTED_PROMPT" "$PLANTED_KEY"
add_proc 7002 7001 /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max \
  "$PLANTED_PROMPT" "$PLANTED_KEY"
# The launch process has planted data only; the Agent process carries the
# published Stage env, proving the Agent process is the env source.
write_planted_env 7001 -
write_planted_env 7002 "$FIX/env-initial"
add_terminal t700 chain-700-implement-spec "$WT_A" live "$T_700" 7000 7001 \
  '["bash","/tmp/skillbook-chain-fixture-700/launch.sh"]'
set_read_text t700 "old output $PLANTED_OUTPUT $PLANTED_RESUME"

do_request GET /v1/settings "$TOKEN"
cp "$HTTP_BODY" "$FIX/settings-initial.json"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-scenario1.json"
[ "$HTTP_CODE" = 200 ] && ok "GET /v1/chains is 200 for a seeded Stage" \
  || bad "GET /v1/chains code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

jq -e --slurpfile settings "$FIX/settings-initial.json" '
  def filled_stages: .stages | with_entries(.value |= with_entries(select(.value != null)));
  (.chains | length) == 1
  and .chains[0].spec == 700 and .chains[0].stage == "IMPLEMENT_SPEC"
  and .chains[0].state == "working"
  and .chains[0].slot == {
    position:"primary", agent:"opencode", provider:"opencode-go",
    model:"deepseek-v4.1-flash", effort:"max", modes:[]
  }
  and (.chains[0].preset | keys | sort)
    == ["BABYSIT_PR","CODE_REVIEW_LOOP","CREATE_PR","DEV_FLOW","GRILL","IMPLEMENT_SPEC"]
  and .chains[0].preset == ($settings[0] | filled_stages)
  and (.chains[0].preset.GRILL | keys) == ["primary"]
  and .chains[0].preset.GRILL == {
    primary:{agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:["fast"]}
  }
  and .chains[0].preset.DEV_FLOW == {
    primary:{agent:"pi",provider:"opencode-go",model:"glm-5.3",effort:"off",modes:["fast"]},
    fallback_1:{agent:"codex",provider:"openai",model:"gpt-6.3-astra",effort:"high",modes:["fast"]}
  }
  and .chains[0].preset.IMPLEMENT_SPEC == {
    primary:{agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]},
    fallback_1:{agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]},
    fallback_2:{agent:"claude-code",provider:"anthropic",model:"claude-opus-5-5",effort:"high",modes:["fast","ultracode"]}
  }
  and .chains[0].preset.CODE_REVIEW_LOOP == {
    primary:{agent:"pi",provider:"openrouter",model:"vendor/model-a",effort:"off",modes:[]}
  }
  and .chains[0].preset.CREATE_PR == {
    primary:{agent:"copilot",provider:"copilot",model:"copilot-fixture",effort:"medium",modes:[]}
  }
  and .chains[0].preset.BABYSIT_PR == {}
  and (.chains[0].preset.GRILL.primary | keys | sort) == ["agent","effort","model","modes","provider"]
  and ([.chains[0].preset | to_entries[] | .value | keys[]] | all(. == "primary" or . == "fallback_1" or . == "fallback_2"))
' "$FIX/chains-scenario1.json" >/dev/null 2>&1 \
  && ok "preset has all six Stages, only filled positions, and equals GET /v1/settings stages" \
  || bad "preset mismatch: $(redact "$(head -c 1500 "$FIX/chains-scenario1.json" 2>/dev/null)")"

jq -e '.chains[0].preset.GRILL.primary == {agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:["fast"]}
  and .chains[0].preset.DEV_FLOW.fallback_1.modes == ["fast"]' \
  "$FIX/chains-scenario1.json" >/dev/null 2>&1 \
  && ok "model-id fast folds to base model plus fast mode; modes-variable modes stay verbatim" \
  || bad "fast folding mismatch: $(redact "$(head -c 800 "$FIX/chains-scenario1.json" 2>/dev/null)")"
assert_no_secrets_in "scenario 1 response has no planted secrets" "$FIX/chains-scenario1.json"
assert_hc_read_only "scenario 1"
# Running Stage chains are read for state detection even when Agent
# argv settled the slot.
grep -q '^read ' "$FIX/hc/calls.log" \
  && ok "running Stage terminal is read for state detection" \
  || bad "hc read was not called for running Stage state"

# ---- 2. every Agent argv shape settles its slot -----------------------------
echo "== Agent argv shapes: fallback, pi/codex/claude/grok/copilot and fast model ids =="
restart_api
reset_hc
add_stage_chain t710 710 implement-spec "$((NOW_MS - 11*MIN))" 7100 "$FIX/env-initial" \
  /usr/local/bin/grok -p --model grok-4.7 --effort high "$PLANTED_PROMPT" "$PLANTED_KEY"
add_stage_chain t711 711 implement-spec "$((NOW_MS - 12*MIN))" 7110 "$FIX/env-initial" \
  /usr/local/bin/claude -p --model claude-opus-5-5 --effort high "$PLANTED_PROMPT"
add_stage_chain t712 712 code-review-loop "$((NOW_MS - 13*MIN))" 7120 "$FIX/env-initial" \
  /usr/local/bin/pi --print --provider openrouter --model openrouter/vendor/model-a --thinking off "$PLANTED_PROMPT"
add_stage_chain t713 713 dev-flow "$((NOW_MS - 14*MIN))" 7130 "$FIX/env-initial" \
  /usr/local/bin/pi --print --provider opencode-go --model opencode-go/glm-5.3-fast --thinking off "$PLANTED_PROMPT"
add_stage_chain t714 714 dev-flow "$((NOW_MS - 15*MIN))" 7140 "$FIX/env-initial" \
  /usr/local/bin/codex exec --model gpt-6.3-astra -c model_reasoning_effort=high "$PLANTED_PROMPT"
add_stage_chain t715 715 create-pr "$((NOW_MS - 16*MIN))" 7150 "$FIX/env-initial" \
  /usr/local/bin/copilot --model copilot-fixture --reasoning-effort medium -p "$PLANTED_PROMPT"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-scenario2.json"
[ "$HTTP_CODE" = 200 ] && ok "multi-chain Agent argv request is 200" \
  || bad "scenario 2 code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '
  (.chains | sort_by(.spec)) as $chains
  | ($chains | map({spec, position: .slot.position, agent: .slot.agent, provider: .slot.provider,
      model: .slot.model, effort: .slot.effort, modes: .slot.modes})) == [
    {spec:710,position:"fallback_1",agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]},
    {spec:711,position:"fallback_2",agent:"claude-code",provider:"anthropic",model:"claude-opus-5-5",effort:"high",modes:["fast","ultracode"]},
    {spec:712,position:"primary",agent:"pi",provider:"openrouter",model:"vendor/model-a",effort:"off",modes:[]},
    {spec:713,position:"primary",agent:"pi",provider:"opencode-go",model:"glm-5.3",effort:"off",modes:["fast"]},
    {spec:714,position:"fallback_1",agent:"codex",provider:"openai",model:"gpt-6.3-astra",effort:"high",modes:["fast"]},
    {spec:715,position:"primary",agent:"copilot",provider:"copilot",model:"copilot-fixture",effort:"medium",modes:[]}
  ]
  and ([$chains[].preset.IMPLEMENT_SPEC] | all(. == {
    primary:{agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]},
    fallback_1:{agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]},
    fallback_2:{agent:"claude-code",provider:"anthropic",model:"claude-opus-5-5",effort:"high",modes:["fast","ultracode"]}
  }))
' "$FIX/chains-scenario2.json" >/dev/null 2>&1 \
  && ok "grok/claude/pi/codex/copilot argv settle fallback and primary slots including fast model ids" \
  || bad "scenario 2 slots: $(jq -c '[.chains[]? | {spec,slot}]' "$FIX/chains-scenario2.json" 2>/dev/null | head -c 1200)"
assert_no_secrets_in "scenario 2 response has no planted secrets" "$FIX/chains-scenario2.json"

# ---- 3. step-down lines after the latest sentinel settle the fallback slot --
echo "== step-down lines: fallback, latest sentinel, mismatch and malformed =="
restart_api
reset_hc
add_stepdown_chain() { # <addr> <spec> <pid> <created_ms> <read-text>
  local addr="$1" spec="$2" base="$3" created="$4" text="$5"
  local tpid="$base" lpid=$((base + 1))
  local launch="/tmp/skillbook-chain-fixture-$spec/launch.sh"
  add_proc "$tpid" 1 /bin/bash
  add_proc "$lpid" "$tpid" /bin/bash "$launch"
  write_planted_env "$lpid" "$FIX/env-initial"
  add_terminal "$addr" "chain-$spec-implement-spec" "$WT_A" live "$created" "$tpid" "$lpid" \
    "$(jq -cn --arg l "$launch" '["bash", $l]')"
  set_read_text "$addr" "$text"
}
add_stepdown_chain t720 720 7200 "$((NOW_MS - 21*MIN))" \
  "CHAIN-STAGE-START: chain #720 implement-spec
some output $PLANTED_OUTPUT
FAILED: provider 'opencode-go': exited 1 before work began $PLANTED_KEY
FAILED: resume with: $PLANTED_RESUME"
add_stepdown_chain t721 721 7210 "$((NOW_MS - 22*MIN))" \
  "CHAIN-STAGE-START: chain #721 implement-spec
FAILED: provider 'opencode-go': exited 1 before work began
FAILED: provider 'xai': exited 1 before work began"
add_stepdown_chain t722 722 7220 "$((NOW_MS - 23*MIN))" \
  "CHAIN-STAGE-START: chain #722 implement-spec
FAILED: provider 'opencode-go': old line
FAILED: provider 'xai': old line
CHAIN-STAGE-START: chain #722 implement-spec
FAILED: provider 'opencode-go': current line"
add_stepdown_chain t723 723 7230 "$((NOW_MS - 24*MIN))" \
  "CHAIN-STAGE-START: chain #723 implement-spec
FAILED: provider 'xai': wrong provider for the primary slot"
add_stepdown_chain t724 724 7240 "$((NOW_MS - 25*MIN))" \
  "CHAIN-STAGE-START: chain #724 implement-spec
only output $PLANTED_OUTPUT"
add_stepdown_chain t725 725 7250 "$((NOW_MS - 26*MIN))" \
  "CHAIN-STAGE-START: chain #725 implement-spec
FAILED: chain #725 implement-spec gave up on provider 'opencode-go'
FAILED: launch error: $PLANTED_KEY
FAILED: resume with: $PLANTED_RESUME"
add_stepdown_chain t726 726 7260 "$((NOW_MS - 27*MIN))" \
  "FAILED: provider 'opencode-go': before any sentinel"
add_stepdown_chain t727 727 7270 "$((NOW_MS - 28*MIN))" \
  "CHAIN-STAGE-START: chain #727 implement-spec"
printf 'hc read exploded %s token=%s\n' "$PLANTED_RAW_READ" "$PLANTED_KEY" \
  > "$FIX/hc/read_fail/t727"
add_stepdown_chain t728 728 7280 "$((NOW_MS - 29*MIN))" ""
printf '{broken %s %s' "$PLANTED_RAW_READ" "$PLANTED_OUTPUT" > "$FIX/hc/read/t728.json"
add_stepdown_chain t729 729 7290 "$((NOW_MS - 30*MIN))" \
  "CHAIN-STAGE-START: chain #729 implement-spec
FAILED: provider 'opencode-go': first step
FAILED: provider 'anthropic': wrong second provider"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-scenario3.json"
[ "$HTTP_CODE" = 200 ] && ok "step-down fixture request is 200" \
  || bad "scenario 3 code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '
  (.chains | sort_by(.spec)) as $chains
  | ($chains | map({spec, state, slot})) == [
    {spec:720,state:"working",slot:{position:"fallback_1",agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]}},
    {spec:721,state:"working",slot:{position:"fallback_2",agent:"claude-code",provider:"anthropic",model:"claude-opus-5-5",effort:"high",modes:["fast","ultracode"]}},
    {spec:722,state:"working",slot:{position:"fallback_1",agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]}},
    {spec:723,state:"working",slot:null},
    {spec:724,state:"working",slot:null},
    {spec:725,state:"failed",slot:null},
    {spec:726,state:"working",slot:null},
    {spec:729,state:"working",slot:null}
  ]
  and ([$chains[].spec] | index(727) == null)
  and ([$chains[].spec] | index(728) == null)
  and ([$chains[].preset] | all(.IMPLEMENT_SPEC == {
    primary:{agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]},
    fallback_1:{agent:"grok-build",provider:"xai",model:"grok-4.7",effort:"high",modes:[]},
    fallback_2:{agent:"claude-code",provider:"anthropic",model:"claude-opus-5-5",effort:"high",modes:["fast","ultracode"]}
  }))
' "$FIX/chains-scenario3.json" >/dev/null 2>&1 \
  && ok "step-down lines report the fallback slot; missing/mismatched/malformed output stays null" \
  || bad "scenario 3 slots: $(jq -c '[.chains[]? | {spec,slot}]' "$FIX/chains-scenario3.json" 2>/dev/null | head -c 1600)"
assert_no_secrets_in "scenario 3 response has no raw output, resume, key or prompt" "$FIX/chains-scenario3.json"
assert_hc_read_only "scenario 3"

# ---- 3b. identical Slot positions settle via step-down or first filled -----
echo "== identical primary and fallback slots: step-down settles, else first filled =="
restart_api
reset_hc
cat > "$FIX/env-dup" <<'EOF'
DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode
DEV_ENV_PROVIDER_IMPLEMENT_SPEC=opencode-go
DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash
DEV_ENV_EFFORT_IMPLEMENT_SPEC=max
DEV_ENV_AGENT_FALLBACK_1_IMPLEMENT_SPEC=opencode
DEV_ENV_PROVIDER_FALLBACK_1_IMPLEMENT_SPEC=opencode-go
DEV_ENV_MODEL_FALLBACK_1_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash
DEV_ENV_EFFORT_FALLBACK_1_IMPLEMENT_SPEC=max
DEV_ENV_AGENT_FALLBACK_2_IMPLEMENT_SPEC=grok-build
DEV_ENV_PROVIDER_FALLBACK_2_IMPLEMENT_SPEC=xai
DEV_ENV_MODEL_FALLBACK_2_IMPLEMENT_SPEC=xai/grok-4.7
DEV_ENV_EFFORT_FALLBACK_2_IMPLEMENT_SPEC=high
EOF
add_stage_chain t750 750 implement-spec "$((NOW_MS - 38*MIN))" 7500 "$FIX/env-dup" \
  /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max "$PLANTED_PROMPT"
set_read_text t750 "CHAIN-STAGE-START: chain #750 implement-spec
FAILED: provider 'opencode-go': exited 1 before work began"
add_stage_chain t751 751 implement-spec "$((NOW_MS - 39*MIN))" 7510 "$FIX/env-dup" \
  /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max "$PLANTED_PROMPT"
set_read_text t751 "CHAIN-STAGE-START: chain #751 implement-spec"
add_stage_chain t752 752 implement-spec "$((NOW_MS - 40*MIN))" 7520 "$FIX/env-dup" \
  /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max "$PLANTED_PROMPT"
set_read_text t752 "CHAIN-STAGE-START: chain #752 implement-spec
FAILED: provider 'opencode-go': exited 1
FAILED: provider 'opencode-go': exited 1 again"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-scenario3b.json"
[ "$HTTP_CODE" = 200 ] && ok "identical-slot fixture request is 200" \
  || bad "scenario 3b code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '
  (.chains | sort_by(.spec)) as $chains
  | ($chains | map({spec, state, slot})) == [
    {spec:750,state:"working",slot:{position:"fallback_1",agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]}},
    {spec:751,state:"working",slot:{position:"primary",agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]}},
    {spec:752,state:"working",slot:null}
  ]
  and ([$chains[].preset.IMPLEMENT_SPEC.primary | {agent,provider,model,effort,modes}] | all(. == {
    agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]
  }))
  and ([$chains[].preset.IMPLEMENT_SPEC.fallback_1 | {agent,provider,model,effort,modes}] | all(. == {
    agent:"opencode",provider:"opencode-go",model:"deepseek-v4.1-flash",effort:"max",modes:[]
  }))
' "$FIX/chains-scenario3b.json" >/dev/null 2>&1 \
  && ok "duplicate Agent pin matches settle via step-down; no step-down line means the first filled position ran; invalid step-down stays null" \
  || bad "scenario 3b slots: $(jq -c '[.chains[]? | {spec,slot}]' "$FIX/chains-scenario3b.json" 2>/dev/null | head -c 1200)"
assert_no_secrets_in "scenario 3b response has no planted secrets" "$FIX/chains-scenario3b.json"
assert_hc_read_only "scenario 3b"

# ---- 4. malformed Agent argv keeps slot null; ended live Stage reads its shell
echo "== malformed argv, finished terminal and ended live shell =="
restart_api
reset_hc
add_stage_chain t730 730 implement-spec "$((NOW_MS - 31*MIN))" 7300 "$FIX/env-initial" \
  /usr/local/bin/opencode run --model openai/wrong-model#low "$PLANTED_PROMPT"
set_read_text t730 "CHAIN-STAGE-START: chain #730 implement-spec"
add_stage_chain t731 731 implement-spec "$((NOW_MS - 32*MIN))" 7310 "$FIX/env-initial" \
  /usr/local/bin/opencode run --model
set_read_text t731 "CHAIN-STAGE-START: chain #731 implement-spec"
add_stage_chain t732 732 implement-spec "$((NOW_MS - 33*MIN))" 7320 "$FIX/env-initial" \
  /bin/bash -c 'sleep 30'
set_read_text t732 "CHAIN-STAGE-START: chain #732 implement-spec"
add_stage_chain t733 733 implement-spec "$((NOW_MS - 34*MIN))" 7330 "$FIX/env-initial" \
  /usr/local/bin/claude -p --model unknown-model --effort high "$PLANTED_PROMPT"
set_read_text t733 "CHAIN-STAGE-START: chain #733 implement-spec"
add_stage_chain t734 734 implement-spec "$((NOW_MS - 35*MIN))" 7340 "$FIX/env-initial" \
  /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#low "$PLANTED_PROMPT"
set_read_text t734 "CHAIN-STAGE-START: chain #734 implement-spec"

# Finished terminal still has a stale launch script and Agent process tree.
add_proc 7350 1 /bin/bash
add_proc 7351 7350 /bin/bash /tmp/skillbook-chain-fixture-735/launch.sh
add_proc 7352 7351 /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max "$PLANTED_PROMPT"
write_planted_env 7350 "$FIX/env-initial"
write_planted_env 7351 "$FIX/env-initial"
write_planted_env 7352 "$FIX/env-initial"
add_terminal t735 chain-735-implement-spec "$WT_A" finished "$((NOW_MS - 36*MIN))" 7350 0 '["bash"]'
set_read_text t735 "CHAIN-STAGE-START: chain #735 implement-spec"

# Bare shell live terminal with Stage env and the Stage's start line: the Stage
# ended but the terminal is still live, so its shell environment reports values.
add_proc 7360 1 /bin/bash
write_planted_env 7360 "$FIX/env-initial"
add_terminal t736 chain-736-implement-spec "$WT_A" live "$((NOW_MS - 37*MIN))" 7360 0 '["bash"]'
set_read_text t736 "CHAIN-STAGE-START: chain #736 implement-spec"

# Live shell recreated by an instance upgrade: no start line in its output, so
# its environment could carry newer settings and must not be reported.
add_proc 7370 1 /bin/bash
write_planted_env 7370 "$FIX/env-initial"
add_terminal t737 chain-737-implement-spec "$WT_A" live "$((NOW_MS - 37*MIN))" 7370 0 '["bash"]'
set_read_text t737 "upgrade shell $PLANTED_OUTPUT"

# Live shell whose Stage stepped down before ending: step-down line settles
# the fallback slot.
add_proc 7380 1 /bin/bash
write_planted_env 7380 "$FIX/env-initial"
add_terminal t738 chain-738-implement-spec "$WT_A" live "$((NOW_MS - 37*MIN))" 7380 0 '["bash"]'
set_read_text t738 "CHAIN-STAGE-START: chain #738 implement-spec
FAILED: provider 'opencode-go': exited 1 before work began"

# Running Stage with a mismatched Agent candidate and valid step-down lines:
# the Agent mismatch keeps slot null without step-down (t730), but valid
# step-down lines still settle the fallback.
add_stage_chain t739 739 implement-spec "$((NOW_MS - 31*MIN))" 7390 "$FIX/env-initial" \
  /usr/local/bin/opencode run --model openai/wrong-model#low "$PLANTED_PROMPT"
set_read_text t739 "CHAIN-STAGE-START: chain #739 implement-spec
FAILED: provider 'opencode-go': exited 1 before work began"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-scenario4.json"
[ "$HTTP_CODE" = 200 ] && ok "malformed/ended fixture request is 200" \
  || bad "scenario 4 code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"
jq -e '
  (.chains | sort_by(.spec)) as $chains
  | ([$chains[] | select(.spec <= 734) | .slot] | all(. == null))
  and ([$chains[] | select(.spec <= 734) | .preset.IMPLEMENT_SPEC.primary.model] | all(. == "deepseek-v4.1-flash"))
  and ([$chains[] | select(.spec == 735 or .spec == 737) | {spec, slot, preset}] == [
    {spec:735,slot:null,preset:null},
    {spec:737,slot:null,preset:null}
  ])
  and ([$chains[] | select(.spec == 736)][0] | (.slot == {
      position:"primary",agent:"opencode",provider:"opencode-go",
      model:"deepseek-v4.1-flash",effort:"max",modes:[]
    }) and .preset.IMPLEMENT_SPEC.primary.model == "deepseek-v4.1-flash")
  and ([$chains[] | select(.spec == 738)][0] | (.slot == {
      position:"fallback_1",agent:"grok-build",provider:"xai",
      model:"grok-4.7",effort:"high",modes:[]
    }) and .preset.IMPLEMENT_SPEC.fallback_1.model == "grok-4.7")
  and ([$chains[] | select(.spec == 739)][0] | .slot == {
      position:"fallback_1",agent:"grok-build",provider:"xai",
      model:"grok-4.7",effort:"high",modes:[]
    })
  and ([$chains[] | select(.spec >= 735 and .spec <= 738) | .state] | all(. == "idle"))
' "$FIX/chains-scenario4.json" >/dev/null 2>&1 \
  && ok "malformed/mismatched Agent argv leaves slot null without step-down; valid step-down still settles its fallback; ended live Stage with its start line reports shell values; recreated shell and finished terminal stay null" \
  || bad "scenario 4 result: $(jq -c '[.chains[]? | {spec,state,slot,preset}]' "$FIX/chains-scenario4.json" 2>/dev/null | head -c 1600)"
jq -e 'tostring | test("deepseek-v4.1-flash-fast|hermes-model") | not' \
  "$FIX/chains-scenario4.json" >/dev/null 2>&1 \
  && ok "ended terminals are not filled in from current Settings" \
  || bad "scenario 4 leaked current Settings into ended terminal"
assert_no_secrets_in "scenario 4 response has no planted secrets from malformed argv" "$FIX/chains-scenario4.json"

# ---- 4b. refused process environment logs one sanitized line per snapshot -
echo "== refused process environment logs one sanitized line per snapshot =="
if [ "$(id -u)" -eq 0 ]; then
  echo "UNIT: root bypasses mode 000; refusal log covered by the unit injection check"
else
  restart_api
  reset_hc
  for base in 7600 7610; do
    spec=$((base / 10))
    add_proc "$base" 1 /bin/bash
    write_planted_env "$base" -
    chmod 000 "$FIX/proc/$base/environ"
    add_terminal "t$spec" "chain-$spec-implement-spec" "$WT_A" live "$((NOW_MS - 36*MIN))" "$base" 0 '["bash"]'
    set_read_text "t$spec" "CHAIN-STAGE-START: chain #$spec implement-spec"
  done
  do_request GET /v1/chains "$TOKEN"
  cp "$HTTP_BODY" "$FIX/chains-refused.json"
  [ "$HTTP_CODE" = 200 ] && jq -e '
    (.chains | map(.spec) | sort) == [760,761]
    and all(.chains[]; .state == "idle" and .slot == null and .preset == null)
  ' "$FIX/chains-refused.json" >/dev/null 2>&1 \
    && ok "refused environments report slot and preset null without failing the request" \
    || bad "refused fixture: code=$HTTP_CODE body=$(redact "$(cat "$FIX/chains-refused.json" 2>/dev/null)")"
  refusal_count="$(grep -c 'environment read refused' "$LOG" 2>/dev/null || true)"
  refusal_lines="$(grep 'environment read refused' "$LOG" 2>/dev/null || true)"
  [ "$refusal_count" = 1 ] \
    && ok "multiple refused reads log exactly one sanitized line per snapshot" \
    || bad "refusal log count=$refusal_count lines=$(redact "$refusal_lines")"
  if printf '%s\n' "$refusal_lines" | grep -qE 'DEV_ENV_|OPENAI_API_KEY|PROMPT_TEXT|GITHUB_TOKEN|/proc/|Permission'; then
    bad "refusal log line leaked a variable name, path or raw error"
  else
    ok "refusal log line carries no variable names, paths or raw error text"
  fi
  chmod 600 "$FIX/proc/7600/environ" "$FIX/proc/7610/environ" 2>/dev/null || true
fi

# ---- 5. Settings change during a Stage; next Stage reports its own env ------
echo "== Settings change during a Stage; next Stage reports its own process env =="
restart_api
reset_hc
# Old Stage 740 keeps the old process env while the Settings DB changes.
add_stage_chain t740 740 implement-spec "$((NOW_MS - 41*MIN))" 7400 "$FIX/env-initial" \
  /usr/local/bin/opencode run --model opencode-go/deepseek-v4.1-flash#max "$PLANTED_PROMPT"
do_request GET /v1/settings "$TOKEN"
cp "$HTTP_BODY" "$FIX/settings-old.json"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-before-change.json"
jq '.chains[] | select(.spec == 740) | {slot, preset}' "$FIX/chains-before-change.json" \
  > "$FIX/stage740-before.json"
jq -e '.slot.position == "primary" and .slot.model == "deepseek-v4.1-flash"
  and .preset.IMPLEMENT_SPEC.primary.model == "deepseek-v4.1-flash"' \
  "$FIX/stage740-before.json" >/dev/null 2>&1 \
  && ok "old Stage 740 starts on the old Settings preset" \
  || bad "stage 740 before change: $(redact "$(cat "$FIX/stage740-before.json" 2>/dev/null)")"

stop_api
seed_db "$FIX/seed-changed.json"
if ! start_api; then
  echo "PASS=$pass FAIL=$fail"
  exit 1
fi
cp "$FIX/volume/run/env" "$FIX/env-new"
do_request GET /v1/settings "$TOKEN"
cp "$HTTP_BODY" "$FIX/settings-new.json"
jq -e '.stages.IMPLEMENT_SPEC.primary.model == "glm-5.3"
  and .stages.BABYSIT_PR.primary.model == "hermes-model"' "$FIX/settings-new.json" >/dev/null 2>&1 \
  && ok "Settings DB changed mid-Stage to a new IMPLEMENT_SPEC primary and BABYSIT_PR hermes" \
  || bad "settings new: $(redact "$(head -c 600 "$FIX/settings-new.json" 2>/dev/null)")"

# 740 keeps its old process env; 741 and 742 are launched later with the new
# published session env.
add_stage_chain t741 741 implement-spec "$((NOW_MS - 42*MIN))" 7410 "$FIX/env-new" \
  /usr/local/bin/opencode run --model opencode-go/glm-5.3#high "$PLANTED_PROMPT"
add_stage_chain t742 742 babysit-pr "$((NOW_MS - 43*MIN))" 7420 "$FIX/env-new" \
  /usr/local/bin/hermes chat --provider nous --model hermes-model -q "$PLANTED_PROMPT"

do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-after-change.json"
[ "$HTTP_CODE" = 200 ] && ok "post-change GET /v1/chains is 200" \
  || bad "after-change code=$HTTP_CODE body=$(redact "$(cat "$HTTP_BODY" 2>/dev/null)")"

jq '.chains[] | select(.spec == 740) | {slot, preset}' "$FIX/chains-after-change.json" \
  > "$FIX/stage740-after.json"
cmp -s "$FIX/stage740-before.json" "$FIX/stage740-after.json" \
  && ok "Settings change during a Stage changes neither its slot nor its preset" \
  || bad "stage 740 changed after Settings change: $(redact "$(head -c 600 "$FIX/stage740-after.json" 2>/dev/null)")"

jq -e --slurpfile settings "$FIX/settings-new.json" '
  def filled_stages: .stages | with_entries(.value |= with_entries(select(.value != null)));
  (.chains[] | select(.spec == 741)) as $new
  | ($new.slot == {
      position:"primary",agent:"opencode",provider:"opencode-go",
      model:"glm-5.3",effort:"high",modes:[]
    })
  and $new.preset == ($settings[0] | filled_stages)
  and $new.preset.IMPLEMENT_SPEC.primary.model == "glm-5.3"
  and $new.preset.BABYSIT_PR.primary == {
    agent:"hermes",provider:"nousresearch/portal",model:"hermes-model",effort:null,modes:[]
  }
' "$FIX/chains-after-change.json" >/dev/null 2>&1 \
  && ok "next Stage 741 reports what its new process env received and matches new GET /v1/settings" \
  || bad "stage 741 result: $(jq -c '.chains[]? | select(.spec == 741) | {slot,preset}' "$FIX/chains-after-change.json" 2>/dev/null | head -c 1200)"

jq -e '
  (.chains[] | select(.spec == 742)) as $hermes
  | $hermes.slot == {
      position:"primary",agent:"hermes",provider:"nousresearch/portal",
      model:"hermes-model",effort:null,modes:[]
    }
  and $hermes.preset.BABYSIT_PR == {
    primary:{agent:"hermes",provider:"nousresearch/portal",model:"hermes-model",effort:null,modes:[]}
  }
' "$FIX/chains-after-change.json" >/dev/null 2>&1 \
  && ok "hermes Agent argv settles its slot with the slash provider and bare model" \
  || bad "stage 742 hermes: $(jq -c '.chains[]? | select(.spec == 742) | {slot,preset}' "$FIX/chains-after-change.json" 2>/dev/null | head -c 1000)"
assert_no_secrets_in "post-change response carries no planted secrets" "$FIX/chains-after-change.json"

# ---- 6. read-only: no writes to hc, worktree, DB or GitHub and log sweep ----
echo "== read-only checks and final log sweep =="
: > "$FIX/gh-calls.log"
DB="$FIX/volume/.dev-server/api/settings.db"
STATUS_FILE="$FIX/volume/run/settings-api-status.json"
ENV_FILE="$FIX/volume/run/env"
db_hash_before="$(sha256sum "$DB" | awk '{print $1}')"
status_hash_before="$(sha256sum "$STATUS_FILE" | awk '{print $1}')"
env_hash_before="$(sha256sum "$ENV_FILE" | awk '{print $1}')"
head_before="$(git -C "$WT_A" rev-parse HEAD)"
repos_before="$(repo_snapshot)"
: > "$FIX/hc/calls.log"
do_request GET /v1/chains "$TOKEN"
cp "$HTTP_BODY" "$FIX/chains-readonly.json"
[ "$HTTP_CODE" = 200 ] && ok "read-only GET /v1/chains is 200" \
  || bad "read-only code=$HTTP_CODE"
[ "$(sha256sum "$DB" | awk '{print $1}')" = "$db_hash_before" ] \
  && [ "$(sha256sum "$STATUS_FILE" | awk '{print $1}')" = "$status_hash_before" ] \
  && [ "$(sha256sum "$ENV_FILE" | awk '{print $1}')" = "$env_hash_before" ] \
  && ok "DB, status file and published session env are unchanged by GET /v1/chains" \
  || bad "read-only fixture wrote DB/status/env"
[ "$(repo_snapshot)" = "$repos_before" ] \
  && [ "$(git -C "$WT_A" rev-parse HEAD)" = "$head_before" ] \
  && ok "worktrees and git state are unchanged (content hash and HEAD)" \
  || bad "read-only fixture wrote worktree or git state"
assert_no_secrets_in "read-only response has no planted secrets" "$FIX/chains-readonly.json"
assert_hc_read_only "read-only"
[ ! -s "$FIX/gh-calls.log" ] \
  && ok "no GitHub call was made (gh stub log empty)" \
  || bad "gh stub was called: $(cat "$FIX/gh-calls.log" 2>/dev/null)"

# Unit checks for the allowlist, preset mapping, Agent argv parser and sentinel parser.
cat > "$FIX/unit.mjs" <<'NODE'
import assert from 'node:assert/strict';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

import fs from 'node:fs';
const [dir, fix] = process.argv.slice(2);
const load = (name) => import(pathToFileURL(path.join(dir, 'docker/settings-api', name)).href);
let envMod;
let presetMod;
let settingsMod;
let catalogMod;
let chainsMod;
const setupErrors = [];
for (const [key, name] of [
  ['envMod', 'chains-env.mjs'],
  ['presetMod', 'chains-preset.mjs'],
  ['settingsMod', 'settings.mjs'],
  ['catalogMod', 'catalog.mjs'],
  ['chainsMod', 'chains.mjs'],
]) {
  try {
    const mod = await load(name);
    if (key === 'envMod') envMod = mod;
    else if (key === 'presetMod') presetMod = mod;
    else if (key === 'settingsMod') settingsMod = mod;
    else if (key === 'chainsMod') chainsMod = mod;
    else catalogMod = mod;
  } catch (err) {
    setupErrors.push(`${name}: ${String(err && err.message ? err.message : err).split('\n')[0]}`);
  }
}

if (setupErrors.length > 0) {
  console.log(`FAIL: modules import - ${setupErrors.join('; ')}`);
  process.exit(0);
}

async function check(name, fn) {
  try {
    await fn();
    console.log(`PASS: ${name}`);
  } catch (err) {
    const message = String(err && err.message ? err.message : err).split('\n')[0];
    console.log(`FAIL: ${name} - ${message}`);
  }
}

await check('slot env allowlist has the 90 settings.mjs names', () => {
  assert.equal(envMod.SLOT_ENV_NAMES.length, 90);
  assert.equal(new Set(envMod.SLOT_ENV_NAMES).size, 90);
  const pattern = /^DEV_ENV_(AGENT|PROVIDER|MODEL|EFFORT|MODES)_(?:(?:FALLBACK_[12]_)?(?:GRILL|DEV_FLOW|IMPLEMENT_SPEC|CODE_REVIEW_LOOP|CREATE_PR|BABYSIT_PR))$/;
  for (const name of envMod.SLOT_ENV_NAMES) assert.match(name, pattern);
  assert.ok(envMod.SLOT_ENV_NAMES.includes('DEV_ENV_AGENT_IMPLEMENT_SPEC'));
  assert.ok(envMod.SLOT_ENV_NAMES.includes('DEV_ENV_MODES_FALLBACK_2_GRILL'));
  for (const stage of catalogMod.STAGES) {
    for (const position of catalogMod.SLOT_POSITIONS) {
      for (const field of ['AGENT', 'PROVIDER', 'MODEL', 'EFFORT', 'MODES']) {
        assert.ok(envMod.SLOT_ENV_NAMES.includes(settingsMod.slotEnvName(field, stage, position)));
      }
    }
  }
});

await check('process env parser keeps only allowlisted names and drops planted vars', () => {
  const raw = [
    'DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode',
    'DEV_ENV_PROVIDER_IMPLEMENT_SPEC=opencode-go',
    'DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash',
    'OPENAI_API_KEY=sk-secret-fixture',
    'PROMPT_TEXT=prompt-secret-fixture',
    'DEV_ENV_PROVIDER=anthropic',
    'DEV_ENV_AGENT_FAKE=x',
    'NO_EQUALS',
    '=empty-name',
  ].join('\0');
  const parsed = envMod.parseAllowedEnv(raw);
  assert.equal(parsed.size, 3);
  assert.equal(parsed.get('DEV_ENV_AGENT_IMPLEMENT_SPEC'), 'opencode');
  assert.equal(parsed.has('OPENAI_API_KEY'), false);
  assert.equal(parsed.has('PROMPT_TEXT'), false);
  assert.equal(parsed.has('DEV_ENV_PROVIDER'), false);
  assert.equal(parsed.has('DEV_ENV_AGENT_FAKE'), false);
  assert.equal(JSON.stringify([...parsed]).includes('secret-fixture'), false);
});

await check('preset maps six Stages, filled positions only, canonical effort and fast folding', () => {
  const name = settingsMod.slotEnvName;
  const values = new Map([
    [name('AGENT', 'GRILL', 'primary'), 'opencode'],
    [name('PROVIDER', 'GRILL', 'primary'), 'opencode-go'],
    [name('MODEL', 'GRILL', 'primary'), 'opencode-go/deepseek-v4.1-flash-fast'],
    [name('EFFORT', 'GRILL', 'primary'), 'max'],
    [name('AGENT', 'DEV_FLOW', 'primary'), 'pi'],
    [name('PROVIDER', 'DEV_FLOW', 'primary'), 'opencode-go'],
    [name('MODEL', 'DEV_FLOW', 'primary'), 'opencode-go/glm-5.3-fast'],
    [name('EFFORT', 'DEV_FLOW', 'primary'), 'none'],
    [name('MODES', 'DEV_FLOW', 'primary'), 'fast,ultracode'],
    [name('AGENT', 'CREATE_PR', 'primary'), 'claude-code'],
    [name('PROVIDER', 'CREATE_PR', 'primary'), 'anthropic'],
    [name('MODEL', 'CREATE_PR', 'primary'), 'anthropic/claude-opus-5-5-fast'],
    [name('AGENT', 'BABYSIT_PR', 'primary'), 'hermes'],
    [name('PROVIDER', 'BABYSIT_PR', 'primary'), 'nousresearch/portal'],
    [name('MODEL', 'BABYSIT_PR', 'primary'), 'nousresearch/portal/hermes-model'],
    [name('PROVIDER', 'IMPLEMENT_SPEC', 'primary'), 'xai'],
    [name('AGENT', 'CODE_REVIEW_LOOP', 'primary'), 'pi'],
  ]);
  const preset = envMod.buildPresetFromEnv(values);
  assert.deepEqual(Object.keys(preset), [
    'GRILL', 'DEV_FLOW', 'IMPLEMENT_SPEC', 'CODE_REVIEW_LOOP', 'CREATE_PR', 'BABYSIT_PR',
  ]);
  assert.deepEqual(preset.GRILL.primary, {
    agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash',
    effort: 'max', modes: ['fast'],
  });
  assert.deepEqual(preset.DEV_FLOW.primary, {
    agent: 'pi', provider: 'opencode-go', model: 'glm-5.3',
    effort: 'off', modes: ['fast', 'ultracode'],
  });
  assert.deepEqual(preset.CREATE_PR.primary, {
    agent: 'claude-code', provider: 'anthropic', model: 'claude-opus-5-5-fast',
    effort: null, modes: [],
  });
  assert.deepEqual(preset.BABYSIT_PR.primary, {
    agent: 'hermes', provider: 'nousresearch/portal', model: 'hermes-model',
    effort: null, modes: [],
  });
  assert.deepEqual(preset.IMPLEMENT_SPEC, {});
  assert.deepEqual(preset.CODE_REVIEW_LOOP, {});
  assert.deepEqual(preset.DEV_FLOW.fallback_1, undefined);
  // The published env cannot distinguish base+fast from a direct <base>-fast
  // model with modes []; the deterministic fold reports base model + fast mode.
  const directFast = envMod.buildPresetFromEnv(new Map([
    [name('AGENT', 'GRILL', 'primary'), 'opencode'],
    [name('PROVIDER', 'GRILL', 'primary'), 'opencode-go'],
    [name('MODEL', 'GRILL', 'primary'), 'opencode-go/deepseek-v4.1-flash-fast'],
  ]));
  assert.deepEqual(directFast.GRILL.primary, {
    agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash',
    effort: null, modes: ['fast'],
  });
});

await check('Agent argv parser follows every agent-commands.mjs shape without echoing pointers', () => {
  const parse = presetMod.parseAgentArgv;
  assert.deepEqual(
    parse('opencode', ['opencode', 'run', '--model', 'opencode-go/deepseek-v4.1-flash#max', 'PROMPT-SECRET', 'KEY-SECRET']),
    { agent: 'opencode', provider: 'opencode-go', model: 'deepseek-v4.1-flash', effort: 'max' }
  );
  assert.deepEqual(
    parse('pi', ['pi', '--print', '--provider', 'openrouter', '--model', 'openrouter/vendor/model-a', '--thinking', 'off', 'PROMPT-SECRET']),
    { agent: 'pi', provider: 'openrouter', model: 'vendor/model-a', effort: 'off' }
  );
  assert.deepEqual(
    parse('codex', ['codex', 'exec', '--model', 'openai/gpt-6.3-astra', '-c', 'model_reasoning_effort=high', 'PROMPT-SECRET']),
    { agent: 'codex', provider: null, model: 'gpt-6.3-astra', effort: 'high' }
  );
  assert.deepEqual(
    parse('claude-code', ['claude', '-p', '--model', 'anthropic/claude-opus-5-5', '--effort', 'high', 'PROMPT-SECRET']),
    { agent: 'claude-code', provider: null, model: 'claude-opus-5-5', effort: 'high' }
  );
  assert.deepEqual(
    parse('grok-build', ['grok', '-p', '--model', 'xai/grok-4.7', '--effort', 'high', 'PROMPT-SECRET']),
    { agent: 'grok-build', provider: null, model: 'grok-4.7', effort: 'high' }
  );
  assert.deepEqual(
    parse('copilot', ['copilot', '--model', 'copilot/copilot-fixture', '--reasoning-effort', 'medium', '-p', 'PROMPT-SECRET']),
    { agent: 'copilot', provider: null, model: 'copilot-fixture', effort: 'medium' }
  );
  assert.deepEqual(
    parse('hermes', ['hermes', 'chat', '--provider', 'nous', '--model', 'nousresearch/portal/hermes-model', '-q', 'PROMPT-SECRET']),
    { agent: 'hermes', provider: 'nousresearch/portal', model: 'hermes-model', effort: null }
  );
  const malformed = parse('opencode', ['opencode', 'run', '--model']);
  assert.equal(malformed.model, null);
  assert.equal(JSON.stringify(malformed).includes('PROMPT-SECRET'), false);
  assert.equal(parse('unknown-agent', ['x', '--model', 'a']), null);
});

await check('step-down parser uses the latest sentinel and validates providers', () => {
  const parse = presetMod.parseStepDownSlot;
  const filled = [
    { position: 'primary', agent: 'opencode', provider: 'opencode-go', model: 'm1', effort: 'max', modes: [] },
    { position: 'fallback_1', agent: 'grok-build', provider: 'xai', model: 'm2', effort: 'high', modes: [] },
    { position: 'fallback_2', agent: 'claude-code', provider: 'anthropic', model: 'm3', effort: 'high', modes: ['fast', 'ultracode'] },
  ];
  const sentinel = 'CHAIN-STAGE-START: chain #720 implement-spec';
  const opts = { spec: 720, stage: 'IMPLEMENT_SPEC', filledSlots: filled };
  assert.deepEqual(parse(`${sentinel}\nFAILED: provider 'opencode-go': exited 1\n`, opts), filled[1]);
  assert.deepEqual(parse(`old output\nFAILED: provider 'opencode-go': old\n${sentinel}\nFAILED: provider 'opencode-go': current\nFAILED: provider 'xai': current\n`, opts), filled[2]);
  assert.equal(parse(`\u001b[31m${sentinel}\u001b[0m\nFAILED: provider 'opencode-go': exited 1\n`, opts).provider, 'xai');
  assert.equal(parse(`${sentinel}\n`, opts), null);
  assert.equal(parse(`${sentinel}\nFAILED: resume with: resume-secret\n`, opts), null);
  assert.equal(parse(`${sentinel}\nFAILED: chain #720 implement-spec gave up on provider 'opencode-go'\n`, opts), null);
  assert.equal(parse(`${sentinel}\nFAILED: provider 'xai': wrong order\n`, opts), null);
  assert.equal(parse(`FAILED: provider 'opencode-go': no sentinel\n`, opts), null);
  assert.equal(parse(`CHAIN-STAGE-START: chain #999 implement-spec\nFAILED: provider 'opencode-go': wrong spec\n`, opts), null);
  assert.equal(parse(`${sentinel}\nFAILED: provider 'opencode-go': one\nFAILED: provider 'xai': two\nFAILED: provider 'anthropic': three\n`, opts), null);
  assert.equal(parse(`${sentinel}\nFAILED: provider 'opencode-go': one\nFAILED: provider 'anthropic': wrong second\n`, opts), null);
});

await check('env helper filters to allowlisted slot names and hides secrets', async () => {
  const procRoot = path.join(fix, 'unit-helper-proc');
  const pid = 9901;
  fs.mkdirSync(path.join(procRoot, String(pid)), { recursive: true });
  fs.writeFileSync(
    path.join(procRoot, String(pid), 'environ'),
    [
      'DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode',
      'DEV_ENV_PROVIDER_IMPLEMENT_SPEC=opencode-go',
      'DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash',
      'OPENAI_API_KEY=secret-helper-fixture',
      'PROMPT_TEXT=prompt-helper-fixture',
      'DEV_ENV_PROVIDER=anthropic',
    ].join('\0') + '\0'
  );
  const { execFileSync } = await import('node:child_process');
  const helper = path.join(dir, 'docker/settings-api/chains-env-helper.mjs');
  const out = execFileSync(process.execPath, [helper, procRoot, String(pid), '999999'], {
    encoding: 'utf8',
  });
  const parsed = JSON.parse(out);
  assert.equal(parsed[String(pid)].status, 'ok');
  assert.deepEqual(parsed[String(pid)].env, {
    DEV_ENV_AGENT_IMPLEMENT_SPEC: 'opencode',
    DEV_ENV_PROVIDER_IMPLEMENT_SPEC: 'opencode-go',
    DEV_ENV_MODEL_IMPLEMENT_SPEC: 'opencode-go/deepseek-v4.1-flash',
  });
  assert.equal(out.includes('secret-helper-fixture'), false);
  assert.equal(out.includes('prompt-helper-fixture'), false);
  assert.equal(parsed['999999'].status, 'missing');
});

await check('env helper invocation drops to the dev identity only as root outside the test harness', () => {
  const identity = {
    volumeRoot: '/vol',
    user: 'dev',
    uid: 1234,
    gid: 2345,
    path: '/vol/.local/bin:/usr/local/bin:/usr/bin:/bin',
  };
  const helper = path.join(dir, 'docker/settings-api/chains-env-helper.mjs');
  const rootInv = envMod.stageEnvInvocation({
    identity,
    nodeBinary: '/usr/bin/node',
    procRoot: '/proc',
    pids: [10, 11],
    isRoot: true,
    testHarness: false,
  });
  assert.equal(rootInv.command, '/usr/bin/setpriv');
  assert.deepEqual(rootInv.args.slice(0, 4), [
    '--reuid=1234', '--regid=2345', '--clear-groups', '/usr/bin/node',
  ]);
  assert.equal(rootInv.args[4], helper);
  assert.deepEqual(rootInv.args.slice(5), ['/proc', '10', '11']);
  const harnessInv = envMod.stageEnvInvocation({
    identity,
    nodeBinary: '/usr/bin/node',
    procRoot: '/proc',
    pids: [10],
    isRoot: true,
    testHarness: true,
  });
  assert.equal(harnessInv.command, '/usr/bin/node');
  assert.deepEqual(harnessInv.args, [helper, '/proc', '10']);
  const nonRootInv = envMod.stageEnvInvocation({
    identity,
    nodeBinary: '/usr/bin/node',
    procRoot: '/proc',
    pids: [10],
    isRoot: false,
    testHarness: false,
  });
  assert.equal(nonRootInv.command, '/usr/bin/node');
  assert.deepEqual(nonRootInv.args, [helper, '/proc', '10']);
});

await check('collectChains reads all Stage envs once and logs one refusal line per snapshot', async () => {
  const procRoot = path.join(fix, 'unit-batch-proc');
  const wt = path.join(fix, 'unit-batch-wt');
  fs.mkdirSync(wt, { recursive: true });
  const addProc = (pid, ppid, argv) => {
    const dirPath = path.join(procRoot, String(pid));
    fs.mkdirSync(dirPath, { recursive: true });
    fs.writeFileSync(path.join(dirPath, 'stat'), `${pid} (fixture) S ${ppid} 1 1 1 0 -1\n`);
    fs.writeFileSync(path.join(dirPath, 'cmdline'), argv.map((arg) => `${arg}\0`).join(''));
  };
  const slotRaw = [
    'DEV_ENV_AGENT_IMPLEMENT_SPEC=opencode',
    'DEV_ENV_PROVIDER_IMPLEMENT_SPEC=opencode-go',
    'DEV_ENV_MODEL_IMPLEMENT_SPEC=opencode-go/deepseek-v4.1-flash',
    'DEV_ENV_EFFORT_IMPLEMENT_SPEC=max',
    'OPENAI_API_KEY=secret-batch-fixture',
  ].join('\0') + '\0';
  const chains = [
    { spec: 101, addr: 'tb1', base: 8100, text: 'CHAIN-STAGE-START: chain #101 implement-spec\n' },
    { spec: 102, addr: 'tb2', base: 8200, text: 'CHAIN-STAGE-START: chain #102 implement-spec\n' },
  ];
  for (const item of chains) {
    addProc(item.base, 1, ['/bin/bash']);
    addProc(item.base + 1, item.base, ['/bin/bash', `/tmp/skillbook-chain-${item.spec}/launch.sh`]);
    addProc(item.base + 2, item.base + 1, [
      '/usr/local/bin/opencode', 'run', '--model', 'opencode-go/deepseek-v4.1-flash#max',
    ]);
    fs.writeFileSync(path.join(procRoot, String(item.base + 2), 'environ'), slotRaw);
  }
  const created = Date.now() - 60000;
  const bodies = Object.fromEntries(chains.map((item) => [item.addr, {
    address: item.addr,
    name: `chain-${item.spec}-implement-spec`,
    cwd: wt,
    state: 'live',
    created_ms: created,
    finished_ms: null,
    pid: item.base,
    foreground: {
      argv: ['bash', `/tmp/skillbook-chain-${item.spec}/launch.sh`],
      cwd: wt,
      name: 'bash',
      pid: item.base + 1,
    },
  }]));
  const fakeHc = {
    async list() {
      return {
        ok: true,
        stdout: JSON.stringify({
          terminals: chains.map((item) => ({
            address: item.addr,
            name: `chain-${item.spec}-implement-spec`,
            cwd: wt,
            state: 'live',
          })),
        }),
      };
    },
    async get(address) {
      return { ok: true, stdout: JSON.stringify(bodies[address]) };
    },
    async read(address) {
      const item = chains.find((entry) => entry.addr === address);
      return {
        ok: true,
        stdout: JSON.stringify({ text: item ? item.text : '', complete: true, how: 'stitched' }),
      };
    },
  };
  const envMap = envMod.parseAllowedEnv(slotRaw);
  const calls = [];
  const logs = [];
  const result = await chainsMod.collectChains({
    all: true,
    hc: fakeHc,
    procRoot,
    env: {},
    testHarness: true,
    now: new Date(),
    gitRunner: async () => ({ repo: null, branch: null }),
    readEnvs: async ({ pids }) => {
      calls.push(pids);
      return { envs: new Map(chains.map((item) => [item.base + 2, envMap])), refused: 2 };
    },
    log: (line) => logs.push(line),
  });
  assert.equal(calls.length, 1, 'one env read per snapshot for all Stages');
  assert.equal(calls[0].includes(8102) && calls[0].includes(8202), true);
  assert.equal(result.chains.length, 2);
  for (const chain of result.chains) {
    assert.equal(chain.slot.position, 'primary');
    assert.equal(chain.slot.model, 'deepseek-v4.1-flash');
    assert.equal(chain.preset.IMPLEMENT_SPEC.primary.model, 'deepseek-v4.1-flash');
  }
  assert.equal(logs.length, 1, 'one refusal log line per snapshot');
  assert.match(logs[0], /refused/);
  assert.equal(logs[0].includes('secret-batch-fixture'), false);
  assert.equal(logs[0].includes('DEV_ENV_'), false);
});

await check('finished terminal returns null slot and preset from resolveSlotPreset', async () => {
  if (typeof presetMod.resolveSlotPreset !== 'function') {
    throw new Error('resolveSlotPreset not exported');
  }
  const result = await presetMod.resolveSlotPreset({
    terminal: { state: 'finished', pid: 100, foregroundPid: null },
    procRoot: '/nonexistent-proc-root',
    tree: new Map(),
    roots: [100],
    hc: { read: async () => { throw new Error('read must not run'); } },
    address: 't1',
    spec: 1,
    stage: 'IMPLEMENT_SPEC',
  });
  assert.deepEqual(result, { slot: null, preset: null });
});
NODE

UNIT_LOG="$FIX/unit.log"
"$NODE_BIN" "$FIX/unit.mjs" "$DIR" "$FIX" >"$UNIT_LOG" 2>&1
unit_rc=$?
while IFS= read -r line; do
  line="$(redact "$line")"
  case "$line" in
    PASS:*) echo "$line"; pass=$((pass+1)) ;;
    FAIL:*) echo "$line"; fail=$((fail+1)) ;;
    *) [ -n "$line" ] && echo "UNIT: $line" ;;
  esac
done < "$UNIT_LOG"
if [ "$unit_rc" -ne 0 ] && ! grep -q '^FAIL:' "$UNIT_LOG"; then
  bad "unit test program exited $unit_rc"
fi

cat "$FIX"/server-*.log > "$FIX/all-server-logs.txt" 2>/dev/null || true
assert_no_secrets_in "final sweep: server logs hold no token, planted key, prompt, output, resume or raw hc text" \
  "$FIX/all-server-logs.txt"

settings_api_stop ACTIVE_PID PORT
echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
