#!/usr/bin/env bash
# test-upgrade-subcommands.sh - entry-point contracts for the python
# subcommands the shared upgrade lib calls in place of inline JSON snippets.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SNAP="$DIR/scripts/lib/upgrade_snapshot.py"
PLAN="$DIR/scripts/lib/upgrade_plan.py"
FIX="$(mktemp -d /tmp/test-upgrade-subcommands.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v python3 >/dev/null 2>&1; then
  skipd "python3 not available"
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

cat >"$FIX/agents.json" <<'EOF'
{
  "container": "dev-box",
  "stamp": "s",
  "counts": {"kepler": 0, "hc": 0, "other": 0, "shells": 0},
  "live_agents": 0,
  "agents": [
    {"source": "hc", "address": "t1", "kepler_id": "k-overlap", "cwd": "/config/a", "argv": ["claude"], "mode": "tui"},
    {"source": "hc_shell", "address": "t2", "kepler_id": "k-shell", "cwd": "/config/a", "argv": ["bash"], "mode": "shell"},
    {"source": "hc", "address": "t3", "cwd": "/config/b", "argv": ["grok"], "mode": "tui"}
  ]
}
EOF
cat >"$FIX/kepler.json" <<'EOF'
[
  {"id": "k1", "adapterId": "grok", "state": "idle", "label": "first message",
   "process": {"pid": 201, "cwd": "/config/k", "argv": ["grok", "--resume", "k1"]}},
  {"id": "k-overlap", "adapterId": "claude-code", "state": "idle", "label": "overlap",
   "process": {"pid": 101, "cwd": "/config/a", "argv": ["claude", "--resume", "s1"]}},
  {"id": "k-shell", "adapterId": "bash", "state": "idle", "label": "shell winner",
   "process": {"pid": 102, "cwd": "/config/a", "argv": ["bash"]}},
  {"id": "k-no-proc", "adapterId": "grok", "state": "idle", "label": "no process", "process": null},
  {"id": "k-comma", "adapterId": "opencode", "state": "idle", "label": "PROMPT, with, commas",
   "process": {"pid": 203, "cwd": "/config/k2", "argv": ["opencode", "--session", "s2"]}}
]
EOF
cat >"$FIX/expected-kepler.csv" <<'EOF'
id,adapter,state,label
k1,grok,idle,first message
k-comma,opencode,idle,PROMPT  with  commas
EOF
: >"$FIX/empty"

echo "== upgrade_snapshot.py kepler-csv =="
rc=0
python3 "$SNAP" kepler-csv "$FIX/agents.json" <"$FIX/kepler.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-kepler.csv"; then
  ok "kepler-csv prints hc winners excluded and label commas as spaces"
else
  bad "kepler-csv rc=$rc err=$(cat "$FIX/err") out=$(cat "$FIX/out")"
fi
printf '%s\n' 'id,adapter,state,label' >"$FIX/expected-header.csv"
rc=0
python3 "$SNAP" kepler-csv "$FIX/agents.json" <"$FIX/empty" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-header.csv"; then
  ok "kepler-csv treats an empty session body as no Kepler server"
else
  bad "kepler-csv empty rc=$rc err=$(cat "$FIX/err") out=$(cat "$FIX/out")"
fi
printf '%s' '{not-json' >"$FIX/bad.json"
rc=0
python3 "$SNAP" kepler-csv "$FIX/agents.json" <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py kepler-csv' "$FIX/err" && [ -s "$FIX/err" ]; then
  ok "kepler-csv fails malformed sessions with the subcommand named"
else
  bad "kepler-csv malformed rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
fi
rc=0
python3 "$SNAP" kepler-csv "$FIX/bad.json" <"$FIX/kepler.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py kepler-csv' "$FIX/err"; then
  ok "kepler-csv fails a malformed snapshot file with the subcommand named"
else
  bad "kepler-csv bad snapshot rc=$rc err=$(cat "$FIX/err")"
fi
printf '%s' '[{"id":"k1","adapterId":"grok","process":{"pid":1}}]' >"$FIX/kepler-missing.json"
rc=0
python3 "$SNAP" kepler-csv "$FIX/agents.json" <"$FIX/kepler-missing.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py kepler-csv' "$FIX/err"; then
  ok "kepler-csv fails a session row missing a field with the subcommand named"
else
  bad "kepler-csv missing row field rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
fi

echo "== upgrade_snapshot.py txt =="
cat >"$FIX/views-snapshot.json" <<'EOF'
{
  "container": "dev-box",
  "stamp": "s",
  "counts": {"kepler": 1, "hc": 1, "other": 1, "shells": 1},
  "live_agents": 3,
  "agents": [
    {"source": "hc", "pid": 101, "address": "t1", "name": "agent-a", "kepler_id": "k-overlap",
     "cwd": "/config/a", "argv": ["claude", "--resume", "s1"],
     "labels": {"herdr.space": "spAgent", "herdr.tab": "tbAgent"},
     "resume_id": "s1", "mode": "tui", "status": "idle", "created_ms": 1},
    {"source": "hc_shell", "pid": 102, "address": "t2", "name": null, "kepler_id": "k-shell",
     "cwd": "/config/shell", "argv": ["bash"], "labels": {"herdr.space": "spShell"},
     "resume_id": null, "mode": "shell", "status": "idle", "created_ms": 2},
    {"source": "kepler", "pid": 201, "kepler_id": "k1", "name": "grok", "cwd": "/config/k",
     "argv": ["grok", "--resume", "k1"], "labels": {}, "resume_id": "k1", "mode": "tui",
     "kepler_label": "first message"},
    {"source": "other", "pid": 301, "host_pid": 301, "name": "claude", "cwd": "/config/b",
     "argv": ["claude"], "labels": {}, "resume_id": "b1", "mode": "tui"}
  ]
}
EOF
cat >"$FIX/expected-views-agents.txt" <<'EOF'
t1	agent-a	pid=101	mode=tui	resume=s1	herdr.space=spAgent	herdr.tab=tbAgent	cwd=/config/a	argv=claude --resume s1
t2	None	pid=102	mode=shell	resume=-	herdr.space=spShell	herdr.tab=-	cwd=/config/shell	argv=bash
-	grok	pid=201	mode=tui	resume=k1	herdr.space=-	herdr.tab=-	cwd=/config/k	argv=grok --resume k1
-	claude	pid=301	mode=tui	resume=b1	herdr.space=-	herdr.tab=-	cwd=/config/b	argv=claude
EOF
rc=0
python3 "$SNAP" txt "$FIX/out-agents.txt" <"$FIX/views-snapshot.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$FIX/out" ] && cmp -s "$FIX/expected-views-agents.txt" "$FIX/out-agents.txt"; then
  ok "txt emits agents.txt from the snapshot"
else
  bad "txt rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err") agents=$(cat "$FIX/out-agents.txt" 2>/dev/null)"
fi
rc=0
python3 "$SNAP" txt "$FIX/txt-bad.txt" <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py txt' "$FIX/err" && [ ! -e "$FIX/txt-bad.txt" ]; then
  ok "txt fails malformed JSON with the subcommand named and writes no file"
else
  bad "txt malformed rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err") file=$([ -e "$FIX/txt-bad.txt" ] && echo yes)"
fi

echo "== upgrade_snapshot.py validate-hc-get =="
cat >"$FIX/hcget.json" <<'EOF'
{"address": "t1", "foreground": {"pid": 101}}
EOF
rc=0
python3 "$SNAP" validate-hc-get "$FIX/hcget.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$FIX/out" ] && ok "validate-hc-get accepts a JSON object" \
  || bad "validate-hc-get valid rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-hc-get "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-hc-get' "$FIX/err" \
  && ok "validate-hc-get fails malformed JSON naming the subcommand" \
  || bad "validate-hc-get malformed rc=$rc err=$(cat "$FIX/err")"
printf '%s' '[]' >"$FIX/array.json"
rc=0
python3 "$SNAP" validate-hc-get "$FIX/array.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-hc-get' "$FIX/err" \
  && ok "validate-hc-get fails a non-object naming the subcommand" \
  || bad "validate-hc-get non-object rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py validate-kepler =="
printf '%s' '[]' >"$FIX/kepler-empty.json"
rc=0
python3 "$SNAP" validate-kepler "$FIX/kepler-empty.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "validate-kepler accepts a JSON session list" \
  || bad "validate-kepler valid rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-kepler "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-kepler' "$FIX/err" \
  && ok "validate-kepler fails malformed JSON naming the subcommand" \
  || bad "validate-kepler malformed rc=$rc err=$(cat "$FIX/err")"
printf '%s' '{"sessions": []}' >"$FIX/kepler-object.json"
rc=0
python3 "$SNAP" validate-kepler "$FIX/kepler-object.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-kepler' "$FIX/err" \
  && ok "validate-kepler fails a non-list naming the subcommand" \
  || bad "validate-kepler non-list rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py validate-snapshot =="
rc=0
python3 "$SNAP" validate-snapshot "$FIX/agents.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "validate-snapshot accepts a snapshot document file" \
  || bad "validate-snapshot file rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-snapshot - <"$FIX/agents.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "validate-snapshot accepts a snapshot document on stdin" \
  || bad "validate-snapshot stdin rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-snapshot "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-snapshot' "$FIX/err" \
  && ok "validate-snapshot fails malformed JSON naming the subcommand" \
  || bad "validate-snapshot malformed rc=$rc err=$(cat "$FIX/err")"
printf '%s' '{"agents": "no"}' >"$FIX/agents-bad.json"
rc=0
python3 "$SNAP" validate-snapshot - <"$FIX/agents-bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-snapshot' "$FIX/err" \
  && ok "validate-snapshot fails a document without an agents list naming the subcommand" \
  || bad "validate-snapshot shape rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py validate-issues =="
cat >"$FIX/issues.json" <<'EOF'
[{"kind": "tmp_handoff", "old": "/tmp/handoff-a.md", "new": "/config/.dev-server/preupgrade-s/tmp/handoff-a.md", "detail": "d"}]
EOF
rc=0
python3 "$SNAP" validate-issues "$FIX/issues.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "validate-issues accepts a JSON issue list" \
  || bad "validate-issues valid rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-issues "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py validate-issues' "$FIX/err" \
  && ok "validate-issues fails malformed JSON naming the subcommand" \
  || bad "validate-issues malformed rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" validate-issues "$FIX/array.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "validate-issues accepts an empty issue list" \
  || bad "validate-issues empty rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_plan.py check-plan =="
cat >"$FIX/plan.json" <<'EOF'
{"format": 1, "container": "dev-box", "stops": [], "comes_back": [], "cannot_come_back": [],
 "unknown": [], "busy": false, "busy_reasons": []}
EOF
rc=0
python3 "$PLAN" check-plan "$FIX/plan.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "check-plan accepts a plan JSON object" \
  || bad "check-plan valid rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$PLAN" check-plan "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_plan.py check-plan' "$FIX/err" \
  && ok "check-plan fails malformed JSON naming the subcommand" \
  || bad "check-plan malformed rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$PLAN" check-plan "$FIX/empty" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_plan.py check-plan' "$FIX/err" \
  && ok "check-plan fails an empty plan naming the subcommand" \
  || bad "check-plan empty rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$PLAN" check-plan "$FIX/array.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_plan.py check-plan' "$FIX/err" \
  && ok "check-plan fails a non-object naming the subcommand" \
  || bad "check-plan non-object rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py snapshot-cwds =="
cat >"$FIX/cwds.json" <<'EOF'
{"agents": [
  {"source": "hc", "cwd": "/config/a"},
  {"source": "hc", "cwd": "/config/a"},
  {"source": "hc", "cwd": ""},
  {"source": "hc", "cwd": "/config/b"}
]}
EOF
printf '%s\n' '/config/a' '/config/a' '/config/b' >"$FIX/expected-cwds.txt"
rc=0
python3 "$SNAP" snapshot-cwds <"$FIX/cwds.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-cwds.txt" \
  && ok "snapshot-cwds keeps every non-empty cwd in order" \
  || bad "snapshot-cwds rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s\n' '/config/a' '/config/b' >"$FIX/expected-unique.txt"
rc=0
python3 "$SNAP" snapshot-cwds --unique <"$FIX/cwds.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-unique.txt" \
  && ok "snapshot-cwds --unique removes duplicate cwds in order" \
  || bad "snapshot-cwds unique rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" snapshot-cwds <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py snapshot-cwds' "$FIX/err" \
  && ok "snapshot-cwds fails malformed JSON naming the subcommand" \
  || bad "snapshot-cwds malformed rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py cwd-ok-json =="
printf '/config/a\t1\n/config/b\t0\n\n' >"$FIX/cwd-ok.tsv"
printf '%s\n' '{"/config/a": true, "/config/b": false}' >"$FIX/expected-cwd-ok.json"
rc=0
python3 "$SNAP" cwd-ok-json "$FIX/cwd-ok.tsv" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-cwd-ok.json" \
  && ok "cwd-ok-json prints the cwd availability map" \
  || bad "cwd-ok-json rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '/config/a\n' >"$FIX/cwd-ok-bad.tsv"
rc=0
python3 "$SNAP" cwd-ok-json "$FIX/cwd-ok-bad.tsv" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py cwd-ok-json' "$FIX/err" \
  && ok "cwd-ok-json fails a malformed line naming the subcommand" \
  || bad "cwd-ok-json malformed rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py copy-issue-rows =="
cat >"$FIX/copy-issues.json" <<'EOF'
[
  {"kind": "tmp_handoff", "old": "/tmp/handoff-a.md", "new": "/config/.dev-server/preupgrade-s/tmp/handoff-a.md", "detail": "d"},
  {"kind": "missing_cwd", "entry": {"cwd": "/gone"}, "detail": "cwd missing"},
  {"kind": "tmp_argv", "old": "/tmp/argv-b", "new": "/config/.dev-server/preupgrade-s/tmp/argv-b"},
  {"old": "/tmp/no-kind", "new": "/config/.dev-server/preupgrade-s/tmp/no-kind"}
]
EOF
printf 'tmp_handoff\t/tmp/handoff-a.md\t/config/.dev-server/preupgrade-s/tmp/handoff-a.md\ntmp_argv\t/tmp/argv-b\t/config/.dev-server/preupgrade-s/tmp/argv-b\n\t/tmp/no-kind\t/config/.dev-server/preupgrade-s/tmp/no-kind\n' \
  >"$FIX/expected-copy-rows.txt"
rc=0
python3 "$SNAP" copy-issue-rows <"$FIX/copy-issues.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-copy-rows.txt" \
  && ok "copy-issue-rows prints kind old new rows with old and new" \
  || bad "copy-issue-rows rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" copy-issue-rows <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py copy-issue-rows' "$FIX/err" \
  && ok "copy-issue-rows fails malformed JSON naming the subcommand" \
  || bad "copy-issue-rows malformed rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py cwd-main-map =="
printf '%s\n' '{"/config/a": "/config/repo", "/config/b": "/config/repo2"}' >"$FIX/expected-pairs.json"
rc=0
python3 "$SNAP" cwd-main-map /config/a /config/repo /config/b /config/repo2 >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-pairs.json" \
  && ok "cwd-main-map prints the cwd to main checkout map" \
  || bad "cwd-main-map rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s\n' '{}' >"$FIX/expected-empty.json"
rc=0
python3 "$SNAP" cwd-main-map >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-empty.json" \
  && ok "cwd-main-map prints an empty map for no pairs" \
  || bad "cwd-main-map empty rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" cwd-main-map /config/a >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py cwd-main-map' "$FIX/err" \
  && ok "cwd-main-map fails an odd argument list naming the subcommand" \
  || bad "cwd-main-map odd rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py snapshot document and deploy report readers =="
rc=0
python3 "$SNAP" snapshot-matches-container "$FIX/agents.json" dev-box >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "snapshot-matches-container accepts the matching container with agents" \
  || bad "snapshot-matches-container rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" snapshot-matches-container "$FIX/agents.json" other-c >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "snapshot-matches-container rejects another container silently" \
  || bad "snapshot-matches-container mismatch rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '{"container":"dev-box","agents":[]}' >"$FIX/agents-empty.json"
rc=0
python3 "$SNAP" snapshot-matches-container "$FIX/agents-empty.json" dev-box >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$FIX/out" ] \
  && ok "snapshot-matches-container rejects an empty agents list" \
  || bad "snapshot-matches-container empty rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '{"container":"dev-box","agents":"x"}' >"$FIX/agents-nonlist.json"
rc=0
python3 "$SNAP" snapshot-matches-container "$FIX/agents-nonlist.json" dev-box >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "snapshot-matches-container rejects a non-list agents value silently" \
  || bad "snapshot-matches-container non-list rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" snapshot-matches-container "$FIX/bad.json" dev-box >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py snapshot-matches-container' "$FIX/err" \
  && ok "snapshot-matches-container fails malformed JSON naming the subcommand" \
  || bad "snapshot-matches-container malformed rc=$rc err=$(cat "$FIX/err")"
printf '%s' '{"stamp":"s-1","agents":[]}' >"$FIX/stamp.json"
rc=0
python3 "$SNAP" snapshot-stamp "$FIX/stamp.json" "" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/out")" = s-1 ] \
  && ok "snapshot-stamp prints a present stamp" \
  || bad "snapshot-stamp rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" snapshot-stamp "$FIX/agents-empty.json" deploy >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/out")" = deploy ] \
  && ok "snapshot-stamp prints the fallback when the stamp is absent" \
  || bad "snapshot-stamp fallback rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" snapshot-stamp "$FIX/bad.json" "" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py snapshot-stamp' "$FIX/err" \
  && ok "snapshot-stamp fails malformed JSON naming the subcommand" \
  || bad "snapshot-stamp malformed rc=$rc err=$(cat "$FIX/err")"
printf '%s' '{"labeled":false,"live_agents":0,"bare_agents":0,"kepler_live":0,"chain_stages":0,"terminals":[]}' \
  >"$FIX/report-zero.json"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/report-zero.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 1 ] && ok "deploy-report-needs-guard reports 1 when live work is absent" \
  || bad "report needs guard zero rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '{"chain_stages":1}' >"$FIX/report-chain.json"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/report-chain.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && ok "deploy-report-needs-guard reports 0 for a chain stage" \
  || bad "report needs guard chain rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/missing-report.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "deploy-report-needs-guard returns 2 silently for a missing report" \
  || bad "report needs guard missing rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "deploy-report-needs-guard returns 2 silently for invalid report JSON" \
  || bad "report needs guard invalid rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '[]' >"$FIX/report-nonobject.json"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/report-nonobject.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "deploy-report-needs-guard returns 2 silently for a non-object report" \
  || bad "report needs guard non-object rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '{"live_agents":"many"}' >"$FIX/report-wrongtype.json"
rc=0
python3 "$SNAP" deploy-report-needs-guard "$FIX/report-wrongtype.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ] \
  && ok "deploy-report-needs-guard returns 2 silently for a wrong-typed report" \
  || bad "report needs guard wrong type rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
printf '%s' '{"terminals":[
  {"address":"t1","name":"a1","labels":{"herdr.space":"sp1","x":"y"},"cwd":"/wt","argv":["claude","--resume","s1"]},
  {"address":"t2","labels":{},"argv":[]}
]}' >"$FIX/report-print.json"
cat >"$FIX/expected-report-block.txt" <<'EOF'
deploy: refusing recreate without a fresh upgrade snapshot for this container
deploy: snapshot must include hc terminals with labels and live agent counts
  terminal t1 name=a1 labels=herdr.space=sp1,x=y cwd=/wt argv=claude --resume s1
  terminal t2 name=- labels=- cwd= argv=
EOF
rc=0
python3 "$SNAP" deploy-report-block "$FIX/report-print.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && cmp -s "$FIX/out" "$FIX/expected-report-block.txt" \
  && ok "deploy-report-block prints the refusal block from report fields" \
  || bad "report block rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"

echo "== upgrade_snapshot.py line and argv-tmp name malformed stdin =="
rc=0
python3 "$SNAP" line "$FIX/bk" <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py line' "$FIX/err" \
  && ok "line fails malformed JSON naming the subcommand" \
  || bad "line malformed rc=$rc err=$(cat "$FIX/err")"
rc=0
python3 "$SNAP" argv-tmp <"$FIX/bad.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py argv-tmp' "$FIX/err" \
  && ok "argv-tmp fails malformed JSON naming the subcommand" \
  || bad "argv-tmp malformed rc=$rc err=$(cat "$FIX/err")"

echo "== upgrade_write_snapshot_files derives both views from one snapshot =="
mkdir -p "$FIX/views-ok"
rc=0
bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_write_snapshot_files "$2" "$(cat "$3")" "$(cat "$4")"
' _ "$DIR" "$FIX/views-ok" "$FIX/views-snapshot.json" "$FIX/kepler.json" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$FIX/views-snapshot.json" "$FIX/views-ok/agents.json" \
  && cmp -s "$FIX/expected-kepler.csv" "$FIX/views-ok/live-sessions.csv" \
  && cmp -s "$FIX/expected-views-agents.txt" "$FIX/views-ok/agents.txt"; then
  ok "upgrade_write_snapshot_files writes agents.json, live-sessions.csv and agents.txt"
else
  bad "write snapshot files rc=$rc err=$(cat "$FIX/err") files=$(ls "$FIX/views-ok" 2>/dev/null | tr '\n' ' ')"
fi
mkdir -p "$FIX/views-unknown"
printf '{"container":"dev-box","agents":[]}\n' >"$FIX/views-unknown/agents.json"
printf 'id,adapter,state,label\n' >"$FIX/views-unknown/live-sessions.csv"
printf 'hc\tdown\n' >"$FIX/unknown.tsv"
rc=0
bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_write_snapshot_files "$2" "$(cat "$3")" "$(cat "$4")" "$5"
' _ "$DIR" "$FIX/views-unknown" "$FIX/views-snapshot.json" "$FIX/kepler.json" "$FIX/unknown.tsv" >"$FIX/out" 2>"$FIX/err" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$FIX/views-unknown/agents.json" ] \
  && [ ! -e "$FIX/views-unknown/live-sessions.csv" ] \
  && cmp -s "$FIX/expected-views-agents.txt" "$FIX/views-unknown/agents.txt"; then
  ok "upgrade_write_snapshot_files removes trusted files under unknown and still writes agents.txt"
else
  bad "write snapshot unknown rc=$rc err=$(cat "$FIX/err") files=$(ls "$FIX/views-unknown" 2>/dev/null | tr '\n' ' ')"
fi

echo "== bash lib surfaces subcommand failures =="
mkdir -p "$FIX/bin"
printf '#!/bin/sh\nexit 1\n' >"$FIX/bin/docker"
chmod +x "$FIX/bin/docker"
rc=0
UPGRADE_NO_SUDO=1 PATH="$FIX/bin:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_git_worktree_map dev-box dev "$2"
' _ "$DIR" '{"agents":[' >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py snapshot-cwds' "$FIX/err" && [ ! -s "$FIX/out" ] \
  && ok "upgrade_git_worktree_map fails a malformed snapshot instead of swallowing it" \
  || bad "git map malformed rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rc=0
UPGRADE_NO_SUDO=1 PATH="$FIX/bin:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_report_unrevivable dev-box dev teststamp "$2"
' _ "$DIR" '{"agents":[' >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py snapshot-cwds' "$FIX/err" \
  && ok "upgrade_report_unrevivable fails a malformed snapshot instead of swallowing it" \
  || bad "report malformed rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
mkdir -p "$FIX/bk"
rc=0
bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_write_snapshot_files "$2" "$3" "{"
' _ "$DIR" "$FIX/bk" "$(cat "$FIX/agents.json")" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'upgrade_snapshot.py kepler-csv' "$FIX/err" \
  && ok "upgrade_write_snapshot_files fails malformed Kepler JSON instead of writing a header" \
  || bad "write snapshot malformed kepler rc=$rc out=$(cat "$FIX/out") err=$(cat "$FIX/err")"
rm -rf "$FIX/bk"
mkdir -p "$FIX/bk"
rc=0
bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_write_snapshot_files "$2" "$3" ""
' _ "$DIR" "$FIX/bk" "$(cat "$FIX/agents.json")" >"$FIX/out" 2>"$FIX/err" || rc=$?
[ "$rc" -eq 0 ] && printf '%s\n' 'id,adapter,state,label' | cmp -s - "$FIX/bk/live-sessions.csv" \
  && ok "upgrade_write_snapshot_files keeps an empty Kepler body as a header-only CSV" \
  || bad "write snapshot empty kepler rc=$rc err=$(cat "$FIX/err") csv=$(cat "$FIX/bk/live-sessions.csv" 2>/dev/null)"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
