#!/usr/bin/env bash
# test-hc-resume-record-golden.sh - the hc resume-record row contract golden (ADR-0019).
# Pins the bash writer's agent and shell rows, the Python watcher plan built
# from those rows and the shared snapshot/record row mode derivation. Goldens
# live in scripts/goldens/resume-record/.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
GOLD="$DIR/scripts/goldens/resume-record"
FIX="$(mktemp -d /tmp/test-hc-resume-record-golden.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

mkdir -p "$FIX/bin"
PATH="$FIX/bin:/bin:/usr/bin"
export PATH

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"

export HC_RESUME_RECORD_FILE="$FIX/record.json"
export HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh"
export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"
export HC_RESUME_HC="$FIX/bin/hc"
export HC_RESUME_HOME="$FIX"
export HC_RESUME_CORE_RUNNING=1
export HC_RESUME_OUTLIVE=1
write_fake_hc_resume_fixtures "$HC_RESUME_HC" "$FIX/fixtures"

# shellcheck disable=SC1091
. "$DIR/docker/hc-resume-record.sh"

write_ls() {
  printf '%s\n' "$1" >"$FIX/fixtures/ls.json"
}

write_get() {
  local addr="$1" body="$2"
  printf '%s\n' "$body" >"$FIX/fixtures/get/${addr}.json"
}

sync_rows() {
  local rc=0
  hc_resume_sync_from_hc || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  hc_resume_read_rows
}

echo "== writer emits the agent and shell record rows =="
write_ls '{"terminals":[{"address":"t1"},{"address":"ts"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",name:"wt-agent",cwd:"/config/wt",
   labels:{"herdr.space":"spA","herdr.tab":"tbA","other.label":"dropped"},
   foreground:{name:"grok",cwd:"/config/wt",
     argv:["grok","--resume","sess-golden-1"]}}')"
write_get ts "$(jq -nc '
  {address:"ts",cwd:"/config/repo",
   labels:{"herdr.space":"spRepo"},
   foreground:{name:"bash",cwd:"/config/repo",argv:["bash"]}}')"
rows=""
rows_rc=0
rows="$(sync_rows)" || rows_rc=$?
if [ "$rows_rc" -eq 0 ] && [ "$(jq 'length' <<<"$rows" 2>/dev/null)" = 2 ]; then
  ok "writer sync produced two rows"
else
  bad "writer sync produced two rows (rc=$rows_rc rows=$rows)"
fi

jq -S '.[0]' <<<"$rows" >"$FIX/agent-row.json" 2>/dev/null
jq -S '.[1]' <<<"$rows" >"$FIX/shell-row.json" 2>/dev/null
golden_check "agent record row matches golden" "$GOLD/agent-row.json" "$FIX/agent-row.json"
golden_check "shell record row matches golden" "$GOLD/shell-row.json" "$FIX/shell-row.json"

echo "== reader returns the committed golden rows =="
jq -nc --slurpfile a "$GOLD/agent-row.json" --slurpfile s "$GOLD/shell-row.json" \
  '{rows:[$a[0],$s[0]]}' >"$HC_RESUME_RECORD_FILE"
read_rows="$(hc_resume_read_rows)"
expected_rows="$(jq -ncS --slurpfile a "$GOLD/agent-row.json" --slurpfile s "$GOLD/shell-row.json" \
  '[$a[0],$s[0]]')"
actual_rows="$(jq -cS . <<<"$read_rows")"
if [ "$actual_rows" = "$expected_rows" ]; then
  ok "reader returns the committed golden rows unchanged"
else
  bad "reader rows drifted: $actual_rows"
fi

echo "== watcher plans from the committed golden rows =="
jq -ncS --slurpfile a "$GOLD/agent-row.json" --slurpfile s "$GOLD/shell-row.json" \
  '[$a[0],$s[0]]' >"$FIX/rows.json"
jq -nc '
  {t9:{address:"t9",name:"wt-agent",cwd:"/config/wt",
       labels:{"herdr.space":"spLive","herdr.tab":"tbLive"},
       foreground:{name:"grok",cwd:"/config/wt",
         argv:["grok","--resume","sess-golden-1"]}}}' >"$FIX/live-gets.json"
plan_rc=0
HC_RESUME_LIVE_GETS_FILE="$FIX/live-gets.json" python3 "$DIR/scripts/lib/hc_resume_watcher.py" plan \
  <"$FIX/rows.json" >"$FIX/plan.jsonl" || plan_rc=$?
if [ "$plan_rc" -ne 0 ]; then
  bad "watcher plan exited $plan_rc"
else
  golden_check "watcher plan matches golden" "$GOLD/plan.jsonl" "$FIX/plan.jsonl"
fi

echo "== writer omits labels and name when the terminal has none =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"tu"}]}'
write_get tu "$(jq -nc '
  {address:"tu",cwd:"/config/plain",
   foreground:{name:"claude",cwd:"/config/plain",
     argv:["claude","--resume","s-plain"]}}')"
plain_rows=""
plain_rc=0
plain_rows="$(sync_rows)" || plain_rc=$?
if [ "$plain_rc" -eq 0 ] \
  && jq -e 'length == 1 and .[0].agent == "claude"
            and (.[0] | keys) == ["address","agent","argv","cwd","session_id"]' \
       <<<"$plain_rows" >/dev/null 2>&1; then
  ok "agent row omits labels and name when absent"
else
  bad "agent row optional fields (rc=$plain_rc rows=$plain_rows)"
fi

echo "== snapshot and record rows share the print/tui/shell mode derivation =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r
from upgrade_hc_shared import resume_row_as_agent, terminal_mode

wrapper = ["bash", "-lc", "claude --resume w1; exec bash -l"]
for argv, agent, want in [
    (["claude", "--resume", "s1"], "claude", "tui"),
    (["claude", "-p", "fix it"], "claude", "print"),
    (["bash"], "shell", "shell"),
    (wrapper, "shell", "tui"),
    (wrapper, "claude", "tui"),
]:
    assert terminal_mode(argv, agent) == want, (argv, agent, want)

for argv, mode, agent, resume in [
    (["claude", "--resume", "s1"], "tui", "claude", "s1"),
    (["claude", "-p", "fix it"], "print", "claude", None),
    (["bash"], "shell", "shell", None),
    (wrapper, "tui", "claude", "w1"),
]:
    row = resume_row_as_agent(
        {"agent": agent, "argv": argv, "cwd": "/wt", "labels": {"herdr.space": "sp1"},
         "name": "n", "session_id": resume})
    term = r._terminal_agent(
        {"foreground": {"argv": argv, "cwd": "/wt", "name": agent},
         "labels": {"herdr.space": "sp1"}, "cwd": "/wt", "name": "n"})
    assert (row["mode"], row["agent"], row["resume_id"]) == (mode, agent, resume), row
    assert (term["mode"], term["agent"], term["resume_id"]) == (mode, agent, resume), term
    assert row["labels"] == term["labels"] and row["cwd"] == term["cwd"] and row["name"] == term["name"]

legacy = resume_row_as_agent({"agent": "shell", "argv": wrapper, "cwd": "/wt"})
assert (legacy["mode"], legacy["agent"], legacy["session_id"]) == ("tui", "claude", "w1"), legacy
assert resume_row_as_agent({"agent": "shell", "argv": ["claude", "--resume", "s1"], "cwd": "/wt"})["mode"] == "shell"
assert resume_row_as_agent({"agent": "claude", "argv": ["bash"], "cwd": "/wt"})["mode"] == "tui"
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "snapshot and record rows share the print/tui/shell mode derivation" \
  || bad "mode derivation: $got"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
