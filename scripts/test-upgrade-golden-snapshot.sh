#!/usr/bin/env bash
# test-upgrade-golden-snapshot.sh - pins upgrade_snapshot.py build rows and source vocabulary.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
GOLDEN="$DIR/scripts/goldens/snapshot-rows/agents.json"
FIX="$(mktemp -d /tmp/test-upgrade-golden-snapshot.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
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

mkdir -p "$FIX/bin"

cat >"$FIX/hc-gets.json" <<'EOF'
{
  "t1": {
    "address": "t1",
    "name": "agent-a",
    "labels": {"herdr.space": "spAgent", "herdr.tab": "tbAgent"},
    "status": {"state": "running"},
    "foreground": {
      "name": "claude",
      "pid": 101,
      "cwd": "/config/a",
      "argv": ["claude", "--resume", "s1"]
    }
  },
  "t2": {
    "address": "t2",
    "labels": {"herdr.space": "spShell"},
    "status": {"state": "idle"},
    "foreground": {
      "name": "bash",
      "pid": 102,
      "cwd": "/config/shell",
      "argv": ["bash"]
    }
  }
}
EOF

cat >"$FIX/kepler.json" <<'EOF'
[
  {
    "id": "k1",
    "adapterId": "grok",
    "label": "work",
    "process": {
      "pid": 201,
      "cwd": "/config/k",
      "argv": ["grok", "--resume", "k1"]
    }
  }
]
EOF

cat >"$FIX/docker-top.txt" <<'EOF'
PID ARGS
1 /sbin/init
301 claude --resume b1
EOF

echo "== snapshot rows golden =="
rc=0
env PATH="$FIX/bin:/bin:/usr/bin" \
  UPGRADE_HC_GETS_FILE="$FIX/hc-gets.json" \
  UPGRADE_KEPLER_FILE="$FIX/kepler.json" \
  UPGRADE_DOCKER_TOP_FILE="$FIX/docker-top.txt" \
  UPGRADE_CONTAINER_PID_301=401 \
  UPGRADE_PROC_CWD_301=/config/b \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box teststamp \
  >"$FIX/actual.json" 2>"$FIX/stderr.txt" || rc=$?
if [ "$rc" -ne 0 ]; then
  bad "snapshot build failed rc=$rc: $(cat "$FIX/stderr.txt")"
else
  golden_check "snapshot rows golden (sources hc, hc_shell, kepler, other)" \
    "$GOLDEN" "$FIX/actual.json"
fi

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
