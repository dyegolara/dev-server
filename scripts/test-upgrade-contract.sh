#!/usr/bin/env bash
# test-upgrade-contract.sh - pins the shared upgrade contract module:
# source enum, snapshot document shape and per-source row schema, and the
# resume-record row schema.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v python3 >/dev/null 2>&1; then
  skipd "python3 not available"
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

check() { # <case-id> <what>
  if python3 - "$DIR" "$1" >/dev/null 2>&1 <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
case = sys.argv[2]
sys.path.insert(0, str(root / "scripts" / "lib"))
import upgrade_contract as c

if case == "sources":
    assert c.SOURCES == ("hc", "hc_shell", "kepler", "other")
    assert c.SOURCE_HC in c.HC_SOURCES and c.SOURCE_HC_SHELL in c.HC_SOURCES
    assert c.SOURCE_KEPLER not in c.HC_SOURCES and c.SOURCE_OTHER not in c.HC_SOURCES
    assert c.is_hc_source("hc") and c.is_hc_source("hc_shell")
    assert not c.is_hc_source("kepler") and not c.is_hc_source("other")
    assert c.is_kepler_source("kepler") and not c.is_kepler_source("hc")
    assert c.is_other_source("other") and not c.is_other_source("hc")
    assert c.row_is_hc({"source": "hc"}) and c.row_is_hc({"source": "hc_shell"})
    assert c.row_is_kepler({"source": "kepler"})
    assert c.row_is_other({"source": "other"})
    assert c.hc_source("shell") == c.SOURCE_HC_SHELL
    assert c.hc_source("tui") == c.SOURCE_HC
elif case == "document":
    assert c.DOCUMENT_FIELDS == ("container", "stamp", "counts", "live_agents", "agents")
    assert c.COUNT_FIELDS == ("kepler", "hc", "other", "shells")
    assert c.validate_snapshot_document({"agents": []})
    assert c.validate_snapshot_document({"container": "dev-box", "agents": [{"source": "hc"}]})
    assert not c.validate_snapshot_document([])
    assert not c.validate_snapshot_document({"agents": "no"})
    assert c.snapshot_agents({"agents": [{"source": "hc"}]}) == [{"source": "hc"}]
    assert c.snapshot_agents({}) == [] and c.snapshot_agents([]) == []
    assert c.snapshot_agents({"agents": None}) == []
    try:
        c.snapshot_agents({"agents": "not-a-list"})
    except ValueError:
        pass
    else:
        raise AssertionError("snapshot_agents accepted a non-list agents value")
    doc = c.snapshot_document("dev-box", "s", {"kepler": 0, "hc": 0, "other": 0, "shells": 0}, 0, [])
    assert tuple(doc) == c.DOCUMENT_FIELDS
    assert c.DEPLOY_REPORT_FIELDS == (
        "labeled", "live_agents", "bare_agents", "kepler_live", "chain_stages", "terminals"
    )
elif case == "schema":
    assert set(c.ROW_FIELDS) == set(c.SOURCES)
    assert set(c.ROW_FIELDS[c.SOURCE_HC]) == set(c.ROW_FIELDS[c.SOURCE_HC_SHELL])
    assert "address" in c.ROW_FIELDS[c.SOURCE_HC]
    assert "status" in c.ROW_FIELDS[c.SOURCE_HC] and "created_ms" in c.ROW_FIELDS[c.SOURCE_HC]
    assert {"kepler_id", "kepler_label"} <= set(c.ROW_FIELDS[c.SOURCE_KEPLER])
    assert "host_pid" in c.ROW_FIELDS[c.SOURCE_OTHER]
    assert "address" not in c.ROW_FIELDS[c.SOURCE_KEPLER]
    assert "address" not in c.ROW_FIELDS[c.SOURCE_OTHER]
    assert "sources" in c.ROW_MERGE_ADDED_FIELDS
    for source in c.SOURCES:
        assert "sources" in c.ROW_OPTIONAL_FIELDS[source]
    assert {"kepler_id", "chain_stage", "chain_launch_child", "live_address"} <= set(
        c.ROW_OPTIONAL_FIELDS[c.SOURCE_HC]
    )
    assert c.validate_snapshot_row(
        {"source": "hc", "address": "t1", "cwd": "/wt", "argv": ["claude"], "mode": "tui"}
    )
    assert c.validate_snapshot_row(
        {"source": "hc_shell", "address": "t2", "sources": ["hc_shell"], "live_address": "n2"}
    )
    assert not c.validate_snapshot_row({"source": "unknown"})
    assert not c.validate_snapshot_row({"source": "hc", "bogus": 1})
    assert not c.validate_snapshot_row([])
elif case == "builders":
    base = c.RowBase(
        pid=1, name="a", cwd="/wt", argv=["claude"], labels={}, resume_id=None, mode="tui",
    )
    hc = c.hc_row(base, address="t1", status="idle", created_ms=None)
    assert tuple(hc) == c.ROW_FIELDS[c.SOURCE_HC]
    assert hc["source"] == "hc" and c.validate_snapshot_row(hc)
    shell = c.hc_row(
        base._replace(pid=2, name=None, argv=["bash"], mode="shell"),
        address="t2", status="", created_ms=None,
    )
    assert tuple(shell) == c.ROW_FIELDS[c.SOURCE_HC_SHELL]
    assert shell["source"] == "hc_shell" and c.validate_snapshot_row(shell)
    kepler = c.kepler_row(
        base._replace(pid=3, name="grok", cwd="/k", argv=["grok"], resume_id="k1"),
        kepler_id="k1", kepler_label="work",
    )
    assert tuple(kepler) == c.ROW_FIELDS[c.SOURCE_KEPLER]
    assert kepler["source"] == "kepler" and c.validate_snapshot_row(kepler)
    other = c.other_row(
        base._replace(pid=4, name="bash", cwd="", argv=["bash"], mode="shell"),
        host_pid=40,
    )
    assert tuple(other) == c.ROW_FIELDS[c.SOURCE_OTHER]
    assert other["source"] == "other" and c.validate_snapshot_row(other)
elif case == "record":
    assert c.RECORD_REQUIRED_FIELDS == ("address", "agent", "cwd", "argv")
    assert c.RECORD_OPTIONAL_FIELDS == ("session_id", "labels", "name")
    assert c.RECORD_SHELL_OPTIONAL_FIELDS == ("labels", "name")
    assert set(c.RECORD_FIELDS) == {"agent", "shell"}
    assert "session_id" in c.RECORD_FIELDS["agent"]
    assert "session_id" not in c.RECORD_FIELDS["shell"]
    assert {"labels", "name"} <= set(c.RECORD_FIELDS["shell"])
    assert c.RECORD_LABEL_FIELDS == ("herdr.space", "herdr.tab")
    agent = {
        "address": "t1", "agent": "grok", "session_id": "s1", "cwd": "/wt",
        "argv": ["grok", "--resume", "s1"], "labels": {"herdr.space": "sp1"},
        "name": "wt-agent",
    }
    parsed_agent = c.parse_record_row(agent)
    assert parsed_agent["address"] == "t1" and parsed_agent["agent"] == "grok"
    assert parsed_agent["session_id"] == "s1" and parsed_agent["name"] == "wt-agent"
    assert parsed_agent["argv"] == ["grok", "--resume", "s1"]
    assert parsed_agent["labels"] == {"herdr.space": "sp1"}
    assert c.parse_record_row(
        {"address": "t2", "agent": "grok", "cwd": "/wt", "argv": ["grok"]}
    )["session_id"] is None
    parsed = c.parse_record_row(
        {"address": "t-old", "agent": "grok", "cwd": "/x",
         "argv": ["grok", "--resume", "legacy"],
         "labels": {"herdr.space": "sp1", "other": "dropped"}}
    )
    assert parsed["address"] == "t-old" and parsed["agent"] == "grok"
    assert parsed["session_id"] is None and parsed["cwd"] == "/x"
    assert parsed["argv"] == ["grok", "--resume", "legacy"]
    assert parsed["labels"] == {"herdr.space": "sp1"} and parsed["name"] == ""
    alias = {k: v for k, v in agent.items() if k != "session_id"}
    alias["resume_id"] = "r1"
    assert c.parse_record_row(alias)["session_id"] == "r1"
    shell = c.parse_record_row(
        {"address": "ts", "agent": "shell", "cwd": "/repo", "argv": ["bash"],
         "labels": {"herdr.space": "spRepo"}}
    )
    assert shell["agent"] == "shell" and shell["session_id"] is None
    assert shell["labels"] == {"herdr.space": "spRepo"}
    assert c.record_labels({"labels": {"herdr.space": "sp1", "herdr.tab": "tb1", "x": "y"}}) == {
        "herdr.space": "sp1", "herdr.tab": "tb1"
    }
    assert c.record_labels({}) == {}
elif case == "phases":
    assert c.PHASE_REPO_SPACE == "repo-space"
    assert c.PHASE_REST == "rest"
    assert c.PHASE_ATTACH == "attach"
elif case == "revived":
    assert c.NO_FALLBACK_EXIT == 4
    assert c.format_revived_line(2, 3) == "revived 2/3"
    assert c.parse_revived_line("revived 2/3") == (2, 3)
    assert c.parse_revived_line("[12:00:00] dev-box: revived 1/2") == (1, 2)
    assert c.parse_revived_line("revived 0/0") == (0, 0)
    for line in (
        "", "reconnect done", "revived x/2", "revived 2/", "revived 2",
        "revived  2/2", "revived\t0/0",
    ):
        assert c.parse_revived_line(line) is None, line
elif case == "revived-spacing":
    assert c.parse_revived_line("revived  2/2") is None
    assert c.parse_revived_line("revived\t2/2") is None
    assert c.parse_revived_line("revived 2/2") == (2, 2)
elif case == "cli":
    import subprocess

    mod = root / "scripts" / "lib" / "upgrade_contract.py"
    run = subprocess.run
    r = run([sys.executable, str(mod), "shell-vars"], capture_output=True, text=True, check=True)
    assert r.stdout.splitlines() == [
        "UPGRADE_LAUNCH_NO_FALLBACK=4",
        "UPGRADE_PHASE_REPO_SPACE=repo-space",
        "UPGRADE_PHASE_REST=rest",
        "UPGRADE_PHASE_ATTACH=attach",
    ], r.stdout
    r = run(
        [sys.executable, str(mod), "revived-line", "2", "3"],
        capture_output=True, text=True, check=True,
    )
    assert r.stdout == "revived 2/3\n", r.stdout
    for line, want in (
        ("revived 2/2", 0),
        ("revived  2/2", 1),
        ("revived\t2/2", 1),
        ("revived 1/2", 1),
        ("reconnect done", 1),
        ("", 1),
    ):
        r = run([sys.executable, str(mod), "revived-ok", line], capture_output=True, text=True)
        assert r.returncode == want, (line, r.returncode)
elif case == "goldens":
    rows = []
    for rel in ("snapshot-rows/agents.json", "resume-wrapper/agents.json"):
        doc = json.loads((root / "scripts" / "goldens" / rel).read_text(encoding="utf-8"))
        assert c.validate_snapshot_document(doc)
        rows.extend(c.snapshot_agents(doc))
    for path in sorted((root / "scripts" / "goldens" / "revive-phases").glob("*.jsonl")):
        rows.extend(json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line)
    assert {row["source"] for row in rows} == set(c.SOURCES)
    assert all(c.validate_snapshot_row(row) for row in rows)
    for rel in ("resume-record/agent-row.json", "resume-record/shell-row.json"):
        row = json.loads((root / "scripts" / "goldens" / rel).read_text(encoding="utf-8"))
        kind = "shell" if row["agent"] == "shell" else "agent"
        assert set(row) <= set(c.RECORD_FIELDS[kind]), row
        assert set(c.RECORD_REQUIRED_FIELDS) <= set(row), row
        assert c.parse_record_row(row)["address"] == row["address"]
else:
    raise AssertionError(f"unknown case {case}")
PY
  then ok "$2"; else bad "$2"; fi
}

check sources "contract owns the source enum and its predicates"
check document "contract owns the snapshot document shape and tolerates minimal snapshots"
check schema "contract owns per-source row fields, optional fields and merge-added fields"
check builders "contract row builders emit the schema fields with the source derived from mode"
check record "contract owns the resume-record row schema, parser and shell/legacy differences"
check phases "contract owns the revive phase names"
check revived "contract owns the revived N/M line format and the no-fallback exit"
check revived-spacing "revived N/M requires exactly one space after revived"
check cli "contract CLI emits the shell values, the revived line and the verdict exit"
check goldens "golden snapshot rows validate and record rows match the contract schema"

bash_contract_vars="$(bash -c 'set -u
  . "$1/scripts/lib/agent-upgrade.sh"
  printf "%s|%s|%s|%s\n" "$UPGRADE_LAUNCH_NO_FALLBACK" \
    "$UPGRADE_PHASE_REPO_SPACE" "$UPGRADE_PHASE_REST" "$UPGRADE_PHASE_ATTACH"' _ "$DIR" 2>&1)"
[ "$bash_contract_vars" = "4|repo-space|rest|attach" ] \
  && ok "bash upgrade lib reads the contract values at load time" \
  || bad "bash upgrade lib contract values: $bash_contract_vars"

fail_dir="$(mktemp -d)"
cp "$DIR/scripts/lib/agent-upgrade.sh" "$fail_dir/agent-upgrade.sh"
printf 'import sys\nsys.exit(1)\n' >"$fail_dir/upgrade_contract.py"
load_rc=0
load_out="$(bash -c 'set -u
  . "$1/agent-upgrade.sh"
  echo loaded' _ "$fail_dir" 2>&1)" || load_rc=$?
[ "$load_rc" -ne 0 ] && ! printf '%s\n' "$load_out" | grep -q '^loaded$' \
  && printf '%s\n' "$load_out" | grep -q 'shell-vars' \
  && ok "bash upgrade lib fails to load when shell-vars exits non-zero" \
  || bad "bash upgrade lib shell-vars load rc=$load_rc out=$load_out"
rm -rf "$fail_dir"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
