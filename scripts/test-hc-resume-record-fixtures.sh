#!/usr/bin/env bash
# test-hc-resume-record-fixtures.sh - pins the record-row fixture builders in
# scripts/lib/hc-fixtures.sh to the upgrade_contract resume-record schema.
# The golden writer test pins the jq writer to scripts/goldens/resume-record/;
# this check and test-upgrade-contract.sh keep the fixtures and goldens on the
# same schema the watcher parses.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

# shellcheck disable=SC1091
. "$DIR/scripts/lib/hc-fixtures.sh"
FIX="$(mktemp -d /tmp/test-hc-resume-record-fixtures.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT

hc_record_row t-min grok /wt '["grok","fix the login bug"]' >"$FIX/rows.jsonl"
hc_record_row t-labels grok /wt '["grok","--resume","s1"]' \
  '{"herdr.space":"sp1","herdr.tab":"tb1"}' >>"$FIX/rows.jsonl"
hc_record_row t-shell shell /repo '["bash"]' '{"herdr.space":"spRepo"}' >>"$FIX/rows.jsonl"
hc_wrapper_record_row t-wrap claude sess-w /wt '{"herdr.space":"sp1"}' >>"$FIX/rows.jsonl"
hc_legacy_wrapper_shell_row t-legacy /wt claude sess-l '{}' >>"$FIX/rows.jsonl"
hc_pair_rows plain-first '{"herdr.space":"spP"}' '{}' | jq -c '.[]' >>"$FIX/rows.jsonl"
hc_pair_rows continue-first '{}' '{"herdr.tab":"tbC"}' | jq -c '.[]' >>"$FIX/rows.jsonl"
cp "$DIR/scripts/goldens/resume-record/agent-row.json" "$FIX/golden-agent.json"
cp "$DIR/scripts/goldens/resume-record/shell-row.json" "$FIX/golden-shell.json"

if python3 - "$DIR" "$FIX" >/dev/null 2>&1 <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
fix = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(root / "scripts" / "lib"))
import upgrade_contract as c

rows = [json.loads(line) for line in (fix / "rows.jsonl").read_text(encoding="utf-8").splitlines()]
rows.append(json.loads((fix / "golden-agent.json").read_text(encoding="utf-8")))
rows.append(json.loads((fix / "golden-shell.json").read_text(encoding="utf-8")))
assert any(row["agent"] == "shell" for row in rows)
assert any(row["agent"] != "shell" and "session_id" in row for row in rows)
for row in rows:
    kind = "shell" if row["agent"] == "shell" else "agent"
    fields = c.RECORD_FIELDS[kind]
    assert all(field in fields for field in row), row
    assert all(field in row for field in c.RECORD_REQUIRED_FIELDS), row
    assert isinstance(row["address"], str) and isinstance(row["cwd"], str), row
    assert isinstance(row["argv"], list) and all(isinstance(a, str) for a in row["argv"]), row
    assert c.parse_record_row(row)["labels"] == row.get("labels", {}), row
    if "name" in row:
        assert isinstance(row["name"], str), row
    if kind == "shell":
        assert "session_id" not in row, row
    if "labels" in row:
        assert isinstance(row["labels"], dict), row
        assert set(row["labels"]) <= set(c.RECORD_LABEL_FIELDS), row
PY
then
  ok "fixture builder and golden record rows match the contract schema"
else
  bad "fixture builder or golden record rows drifted from the contract schema"
fi

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
