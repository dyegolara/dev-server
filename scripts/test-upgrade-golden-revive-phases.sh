#!/usr/bin/env bash
# test-upgrade-golden-revive-phases.sh - golden contracts for the revive phases
# (repo-space, rest, attach) and the `revived N/M` summary hand-off between
# revive-sessions.sh and upgrade-instance.sh.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-upgrade-golden-revive.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/tmp"
export TMPDIR="$FIX/tmp"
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

GOLD_PHASES="$DIR/scripts/goldens/revive-phases"
GOLD_SUMMARY="$DIR/scripts/goldens/revive-summary"
REVIVE="$DIR/scripts/lib/upgrade_revive.py"
SNAPSHOT="$DIR/scripts/lib/upgrade_snapshot.py"
BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/revive-bin"

write_fake_sleep "$FIX/revive-bin/sleep" "$FIX/fixtures/sleep.log"
write_fake_sudo "$BIN/sudo"
cat >"$BIN/sqlite3" <<'EOS'
#!/bin/sh
exit 0
EOS
chmod +x "$BIN/sqlite3"
write_fake_docker "$BIN/docker" "$FIX" log="$FIX/fixtures/docker.log" detach=run

# Records the driver's revive phase invocations in order, then runs real python3.
REAL_PYTHON3="$(command -v python3)"
cat >"$BIN/python3" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = "$REVIVE" ]; then
  case "\${2:-}" in
    revive-rows)
      printf 'upgrade_revive.py revive-rows %s\n' "\${3:-}" >>"$FIX/revive-invocations.log" ;;
    attach-plan|attach-sync)
      printf 'upgrade_revive.py %s\n' "\$2" >>"$FIX/revive-invocations.log" ;;
  esac
fi
exec "$REAL_PYTHON3" "\$@"
EOS
chmod +x "$BIN/python3"

cat >"$FIX/deploy-clear-hc.sh" <<EOS
#!/usr/bin/env bash
echo deploy-ok
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
cat >"$FIX/deploy-short-kepler.sh" <<EOS
#!/usr/bin/env bash
echo deploy-ok
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
cp "$FIX/kepler-short.json" "$FIX/fixtures/kepler-sessions.json"
exit 0
EOS
chmod +x "$FIX/deploy-clear-hc.sh" "$FIX/deploy-short-kepler.sh"

reset_fixtures() {
  while IFS= read -r v; do unset "$v"; done < <(env | sed -n 's/^\(UPGRADE_[^=]*\)=.*/\1/p')
  unset DEVSERVER_ACK_UNREVIVABLE HC_RESUME_CORE_RUNNING HC_RESUME_REFRESH_LOCK_LIB UPGRADE_LIB_DIR 2>/dev/null || true
  rm -rf "$FIX/fixtures" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/proc" "$FIX/tmp"
  rm -f "$FIX/kepler-short.json"
  mkdir -p "$FIX/fixtures/hc/get" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/proc" "$FIX/tmp"
  export UPGRADE_HC_SETTLE_SEC=0.01
  export UPGRADE_HOST_PROC="$FIX/proc"
  write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"
  : >"$FIX/fixtures/docker.log"
  : >"$FIX/fixtures/sleep.log"
  touch "$FIX/fixtures/kepler-running"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
  : >"$FIX/fixtures/hc/calls.log"
  : >"$FIX/fixtures/hc/run.log"
  : >"$FIX/fixtures/hc/ls.log"
  : >"$FIX/fixtures/hc/send.log"
  : >"$FIX/revive-invocations.log"
}

run_upgrade() {
  local deploy="$1"; shift
  env UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_DEPLOY_CMD="$deploy" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 REPO="$DIR" UPGRADE_STAMP=teststamp \
    PATH="$FIX/revive-bin:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

run_revive_sessions() {
  local bk="$1"
  env UPGRADE_NO_SUDO=1 TMPDIR="$FIX/tmp" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 \
    PATH="$FIX/revive-bin:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/revive-sessions.sh" dev-box dev "$bk/live-sessions.csv" "$bk"
}

echo "== revive phase plans =="
cat >"$FIX/phase-hc-gets.json" <<'EOF'
{
  "t2": {"address":"t2","cwd":"/config/repo","name":null,"labels":{"herdr.space":"spRepo","herdr.tab":"tbRepo"},"foreground":{"name":"bash","cwd":"/config/repo","argv":["bash"],"pid":52}},
  "t3": {"address":"t3","cwd":"/config/wt","name":"attacher","labels":{"herdr.space":"spW","herdr.tab":"tbB"},"foreground":{"name":"hc","cwd":"/config/wt","argv":["hc","attach","t1"],"pid":53}},
  "t1": {"address":"t1","cwd":"/config/wt","name":"claude","labels":{"herdr.space":"spW","herdr.tab":"tbA"},"foreground":{"name":"claude","cwd":"/config/wt","argv":["claude","--resume","s1"],"pid":51}}
}
EOF
env -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP_FILE \
  UPGRADE_HC_GETS_FILE="$FIX/phase-hc-gets.json" \
  UPGRADE_DOCKER_TOP=$'PID ARGS\n1 /sbin/init' \
  python3 "$SNAPSHOT" build dev-box s >"$FIX/phase-snap.json"
cat >"$FIX/phase-live.json" <<'EOF'
{
  "t1": {"address":"t1","cwd":"/config/repo","name":null,"labels":{"herdr.space":"spRepo","herdr.tab":"tbRepo"},"foreground":{"name":"bash","cwd":"/config/repo","argv":["bash"]}},
  "t2": {"address":"t2","cwd":"/config/wt","name":"claude","labels":{"herdr.space":"spW","herdr.tab":"tbA"},"foreground":{"name":"claude","cwd":"/config/wt","argv":["claude","--resume","s1"]}}
}
EOF
git_map='{"/config/repo":"/config/repo","/config/wt":"/config/repo"}'
UPGRADE_GIT_MAP="$git_map" python3 "$REVIVE" revive-rows repo-space \
  <"$FIX/phase-snap.json" >"$FIX/phase-repo-space.jsonl"
UPGRADE_GIT_MAP="$git_map" python3 "$REVIVE" revive-rows rest \
  <"$FIX/phase-snap.json" >"$FIX/phase-rest.jsonl"
UPGRADE_GIT_MAP="$git_map" python3 "$REVIVE" revive-rows other \
  <"$FIX/phase-snap.json" >"$FIX/phase-unknown.jsonl"
UPGRADE_LIVE_GETS_FILE="$FIX/phase-live.json" python3 "$REVIVE" attach-plan \
  <"$FIX/phase-snap.json" >"$FIX/phase-plan.json"
UPGRADE_ATTACH_PLAN="$FIX/phase-plan.json" python3 "$REVIVE" revive-rows attach \
  <"$FIX/phase-snap.json" >"$FIX/phase-attach.jsonl"
golden_check "revive-rows repo-space plan golden" \
  "$GOLD_PHASES/repo-space.jsonl" "$FIX/phase-repo-space.jsonl"
golden_check "revive-rows rest plan golden" \
  "$GOLD_PHASES/rest.jsonl" "$FIX/phase-rest.jsonl"
golden_check "unknown revive-rows phase behaves as rest" \
  "$GOLD_PHASES/rest.jsonl" "$FIX/phase-unknown.jsonl"
golden_check "attach-plan golden" \
  "$GOLD_PHASES/attach-plan.json" "$FIX/phase-plan.json"
golden_check "revive-rows attach plan golden" \
  "$GOLD_PHASES/attach.jsonl" "$FIX/phase-attach.jsonl"

echo "== revive phase driver order =="
reset_fixtures
touch "$FIX/fixtures/git_worktree" "$FIX/fixtures/hc/run_addr_from_ls"
jq -n '{address:"t2",cwd:"/config/repo",name:null,labels:{"herdr.space":"spRepo","herdr.tab":"tbRepo"},status:{state:"idle"},foreground:{name:"bash",cwd:"/config/repo",argv:["bash"],pid:52}}' \
  >"$FIX/fixtures/hc/get/t2.json"
jq -n '{address:"t3",cwd:"/config/wt",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbB"},status:{state:"idle"},foreground:{name:"hc",cwd:"/config/wt",argv:["hc","attach","t1"],pid:53}}' \
  >"$FIX/fixtures/hc/get/t3.json"
jq -n '{address:"t1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbA"},status:{state:"idle"},foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","s1"],pid:51}}' \
  >"$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t2"},{address:"t3"},{address:"t1"}]}' \
  >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(run_upgrade "$FIX/deploy-clear-hc.sh" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ok "driver revive phases run end-to-end" \
  || bad "driver revive rc=$rc out=$out"
grep '^run ' "$FIX/fixtures/hc/calls.log" >"$FIX/driver-order.raw" || true
golden_normalize "$FIX/driver-order.raw" "$FIX/bk/dev-box-preupgrade-teststamp" '$BK' "$FIX" '$FIX' \
  >"$FIX/driver-order.txt"
golden_check "driver revive launch order golden" \
  "$GOLD_PHASES/order.txt" "$FIX/driver-order.txt"
golden_check "driver revive phase invocations golden" \
  "$GOLD_PHASES/phases.txt" "$FIX/revive-invocations.log"

echo "== manual revive-sessions phase order =="
reset_fixtures
touch "$FIX/fixtures/git_worktree" "$FIX/fixtures/hc/run_addr_from_ls"
mkdir -p "$FIX/bk-manual"
printf 'id,adapter,state,label\n' >"$FIX/bk-manual/live-sessions.csv"
jq -n '{agents:[
  {address:"t2",cwd:"/config/repo",name:null,labels:{"herdr.space":"spRepo","herdr.tab":"tbRepo"},argv:["bash"],mode:"shell",source:"hc_shell",sources:["hc_shell"],resume_id:null,pid:52},
  {address:"t1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["claude","--resume","s1"],mode:"tui",source:"hc",sources:["hc"],resume_id:"s1",pid:51},
  {address:"t3",cwd:"/config/wt",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbB"},argv:["hc","attach","t1"],mode:"other",source:"hc",sources:["hc"],resume_id:null,pid:53}
]}' >"$FIX/bk-manual/agents.json"
rc=0
run_revive_sessions "$FIX/bk-manual" >"$FIX/manual.raw" 2>&1 || rc=$?
[ "$rc" -eq 0 ] && grep -qx 'revived 0/0' "$FIX/manual.raw" \
  && ok "revive-sessions hc rows revive end-to-end" \
  || bad "revive-sessions manual rc=$rc out=$(cat "$FIX/manual.raw")"
golden_check "revive-sessions phase invocations golden" \
  "$GOLD_PHASES/phases.txt" "$FIX/revive-invocations.log"

echo "== revived N/M summary =="
reset_fixtures
mkdir -p "$FIX/bk-complete"
printf 'id,adapter,state,label\nsess1,grok,idle,\n' >"$FIX/bk-complete/live-sessions.csv"
printf '%s' '{"agents":[]}' >"$FIX/bk-complete/agents.json"
printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
rc=0
run_revive_sessions "$FIX/bk-complete" >"$FIX/complete.raw" 2>&1 || rc=$?
golden_normalize "$FIX/complete.raw" "$FIX/bk-complete" '$BK' "$FIX" '$FIX' >"$FIX/complete.txt"
[ "$rc" -eq 0 ] && ok "revive-sessions complete run exits 0" \
  || bad "complete rc=$rc out=$(cat "$FIX/complete.raw")"
golden_check "revive-sessions complete summary golden" \
  "$GOLD_SUMMARY/complete.txt" "$FIX/complete.txt"

reset_fixtures
mkdir -p "$FIX/bk-short"
printf 'id,adapter,state,label\nsess1,grok,idle,\nsess2,grok,idle,\n' \
  >"$FIX/bk-short/live-sessions.csv"
printf '%s' '{"agents":[]}' >"$FIX/bk-short/agents.json"
printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}},{"id":"sess2","adapterId":"grok","state":"idle"}]' \
  >"$FIX/fixtures/kepler-sessions.json"
rc=0
run_revive_sessions "$FIX/bk-short" >"$FIX/short.raw" 2>&1 || rc=$?
golden_normalize "$FIX/short.raw" "$FIX/bk-short" '$BK' "$FIX" '$FIX' >"$FIX/short.txt"
[ "$rc" -eq 0 ] && ok "revive-sessions short run reports the partial count" \
  || bad "short rc=$rc out=$(cat "$FIX/short.raw")"
golden_check "revive-sessions short summary golden" \
  "$GOLD_SUMMARY/short.txt" "$FIX/short.txt"

echo "== short revived count verdict =="
reset_fixtures
jq -n '[{id:"sess1",adapterId:"grok",state:"idle",label:"one",process:{pid:42,cwd:"/config/k",argv:["grok","chat"]}},{id:"sess2",adapterId:"grok",state:"idle",label:"two",process:{pid:43,cwd:"/config/k",argv:["grok","chat"]}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
jq -n '[{id:"sess1",adapterId:"grok",state:"idle",process:{pid:42}},{id:"sess2",adapterId:"grok",state:"idle"}]' \
  >"$FIX/kepler-short.json"
rc=0
run_upgrade "$FIX/deploy-short-kepler.sh" .env.fake dev-box dev \
  >"$FIX/driver-short.raw" 2>&1 || rc=$?
golden_normalize "$FIX/driver-short.raw" "$FIX/bk/dev-box-preupgrade-teststamp" '$BK' "$FIX" '$FIX' \
  >"$FIX/driver-short.log"
[ "$rc" -eq 40 ] && ok "short revive count yields the incomplete verdict exit 40" \
  || bad "short verdict rc=$rc out=$(cat "$FIX/driver-short.raw")"
golden_check "driver short-verdict output golden" \
  "$GOLD_SUMMARY/driver-short.log" "$FIX/driver-short.log"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
