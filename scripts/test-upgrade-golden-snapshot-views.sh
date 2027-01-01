#!/usr/bin/env bash
# test-upgrade-golden-snapshot-views.sh - golden contracts for the snapshot's
# derived views live-sessions.csv and agents.txt, emitted by upgrade-instance.sh
# from one snapshot (SNAPSHOT_ONLY=1). Goldens live in
# scripts/goldens/snapshot-views/.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
GOLD="$DIR/scripts/goldens/snapshot-views"
FIX="$(mktemp -d /tmp/test-upgrade-golden-snapshot-views.XXXXXX)"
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

BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/fixtures/hc/get" "$FIX/revive-bin" "$FIX/inst"

write_fake_sleep "$FIX/revive-bin/sleep" "$FIX/fixtures/sleep.log"
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" log="$FIX/fixtures/docker.log"
write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"

# t1: an hc agent terminal. t2: an hc shell terminal. k1 and k-comma: Kepler
# sessions with a process. k-overlap shares t1's process pid, so hc wins it
# and it stays out of live-sessions.csv. k-no-proc has no process and is not
# part of the snapshot or the CSV.
jq -n '{address:"t1",cwd:"/config/a",name:"agent-a",
  labels:{"herdr.space":"spAgent","herdr.tab":"tbAgent"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/a",argv:["claude","--resume","s1"],pid:101}}' \
  >"$FIX/fixtures/hc/get/t1.json"
jq -n '{address:"t2",cwd:"/config/shell",name:null,
  labels:{"herdr.space":"spShell"},
  status:{state:"idle"},
  foreground:{name:"bash",cwd:"/config/shell",argv:["bash"],pid:102}}' \
  >"$FIX/fixtures/hc/get/t2.json"
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
jq -n '[
  {id:"k1",adapterId:"grok",state:"idle",label:"first message",
   process:{pid:201,cwd:"/config/k",argv:["grok","--resume","k1"]}},
  {id:"k-overlap",adapterId:"claude-code",state:"idle",label:"overlap",
   process:{pid:101,cwd:"/config/a",argv:["claude","--resume","s1"]}},
  {id:"k-no-proc",adapterId:"grok",state:"idle",label:"no process",process:null},
  {id:"k-comma",adapterId:"opencode",state:"idle",label:"PROMPT, with comma",
   process:{pid:203,cwd:"/config/k2",argv:["opencode","--session","s2"]}}
]' >"$FIX/fixtures/kepler-sessions.json"
touch "$FIX/fixtures/kepler-running"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"

rc=0
out="$(env UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" \
  UPGRADE_INSTANCES_BASE="$FIX/inst" UPGRADE_HC_OUTLIVE_FLAG=0 \
  UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_CORE_RUNNING=1 REPO="$DIR" UPGRADE_STAMP=teststamp \
  SNAPSHOT_ONLY=1 PATH="$FIX/revive-bin:$BIN:/bin:/usr/bin" \
  bash "$DIR/scripts/upgrade-instance.sh" .env.fake dev-box dev 2>&1)" || rc=$?
BK="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$rc" -eq 0 ] && ok "SNAPSHOT_ONLY=1 emits the snapshot views" \
  || bad "SNAPSHOT_ONLY rc=$rc out=$out"
if [ "$rc" -eq 0 ] && [ -f "$BK/live-sessions.csv" ] && [ -f "$BK/agents.txt" ]; then
  golden_check "live-sessions.csv golden: Kepler rows with a process, hc winners excluded, label commas spaces" \
    "$GOLD/live-sessions.csv" "$BK/live-sessions.csv"
  golden_check "agents.txt golden: one line per snapshot row" \
    "$GOLD/agents.txt" "$BK/agents.txt"
else
  bad "snapshot view files missing: $(ls "$BK" 2>/dev/null | tr '\n' ' ')"
fi

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
