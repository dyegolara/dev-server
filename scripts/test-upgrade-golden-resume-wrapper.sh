#!/usr/bin/env bash
# test-upgrade-golden-resume-wrapper.sh - characterization goldens for the
# herdr-resume wrapper terminal.
#
# The herdr-resume wrapper terminal
# `bash -lc '<agent> --resume <id>; exec bash -l'` is one hc agent row with its
# inner resume id and its agent child is absorbed by process ancestry.
# The deploy guard's post-recreate N/N still reports the wrapper
# row missing before the revive (exit 51), and the revive launches it again so
# the upgrade exits 0 with no unrevivable item.
# Any other golden drift is a failure. Do not fix the behaviour here.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
GOLD="$DIR/scripts/goldens/resume-wrapper"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-resume-wrapper.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3 diff; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

unset DEVSERVER_ACK_UNREVIVABLE UPGRADE_DEPLOY_CMD UPGRADE_HC_OUTLIVE_FLAG
BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/revive-bin" "$FIX/vol" "$FIX/bk" "$FIX/inst"

# Settle: the fake sleep logs and returns at once. The driver and the deploy
# guard are driven by the documented settle knobs, never a real sleep.
write_fake_sleep "$FIX/revive-bin/sleep" "$FIX/fixtures/sleep.log"

# No fixture path calls sudo (UPGRADE_NO_SUDO=1); one that does fails here
# instead of reaching the host.
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" log="$FIX/fixtures/docker.log" detach=run \
  tmp_fixture="$FIX/fixtures/hc"

# The deploy step recreates the container: it clears hc and then runs the real
# post-recreate N/N guard, which exits 51 for the wrapper's snapshot rows.
cat >"$FIX/deploy-guard-51.sh" <<EOS
#!/usr/bin/env bash
set -u
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
DEVSERVER_USER=dev
deploy_snapshot_pre_recreate dev-box "$DIR" "\${DEVSERVER_DEPLOY_SNAPSHOT:-}" 0 || exit \$?
# The guard's own N/N path is what this golden covers; hide the upgrade hold
# from the guard only, then restore the same hold for the upgrade.
hold="$FIX/vol/.dev-server/hc-upgrade-hold"
saved="\$(mktemp)"
cp "\$hold" "\$saved" 2>/dev/null || true
rm -f "\$hold"
echo recreated >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 deploy_snapshot_post_verify dev-box dev "$DIR" "\$DEVSERVER_DEPLOY_SNAPSHOT" || rc=\$?
if [ -s "\$saved" ]; then mkdir -p "$FIX/vol/.dev-server"; cp "\$saved" "\$hold"; fi
rm -f "\$saved"
exit \$rc
EOS
chmod +x "$FIX/deploy-guard-51.sh"

# reset_fixtures: one hc wrapper terminal (foreground pid 99) whose bash -lc
# string starts the agent with --resume, plus the wrapper's agent child in
# docker top at a different pid (host 4100050 -> container pid 50).
reset_fixtures() {
  rm -rf "$FIX/fixtures/hc" "$FIX/bk" "$FIX/vol/.dev-server"
  mkdir -p "$FIX/fixtures/hc/get" "$FIX/bk" "$FIX/proc/4100050"
  write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"
  jq -n '{address:"t1",cwd:"/config/wt",name:null,
    labels:{"herdr.space":"spW","herdr.tab":"tbW"},
    status:{state:"idle"},
    foreground:{name:"bash",cwd:"/config/wt",
      argv:["bash","-lc","claude --resume w1; exec bash -l"],pid:99}}' \
    >"$FIX/fixtures/hc/get/t1.json"
  jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
  printf '%s\n' 'PID PPID ARGS' \
    '4100099 1 bash -lc claude --resume w1; exec bash -l' \
    '4100050 4100099 claude --resume w1' >"$FIX/fixtures/docker-top.txt"
  mkdir -p "$FIX/proc/4100099" "$FIX/proc/4100050"
  printf 'Name:\tbash\nPid:\t4100099\nNSpid:\t4100099\t99\n' >"$FIX/proc/4100099/status"
  printf 'Name:\tclaude\nPid:\t4100050\nNSpid:\t4100050\t50\n' >"$FIX/proc/4100050/status"
  rm -f "$FIX/proc/4100099/cwd" "$FIX/proc/4100050/cwd"
  ln -s /config/wt "$FIX/proc/4100099/cwd"
  ln -s /config/wt "$FIX/proc/4100050/cwd"
  rm -f "$FIX/fixtures/kepler-sessions.json"
  : >"$FIX/deploy.record"
  : >"$FIX/fixtures/docker.log"
  : >"$FIX/fixtures/sleep.log"
}

run_upgrade() {
  env FIX="$FIX" UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" \
    UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 \
    UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-51.sh" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 \
    UPGRADE_HOST_PROC="$FIX/proc" \
    UPGRADE_HC_SETTLE_SEC=0.01 \
    DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
    REPO="$DIR" PATH="$FIX/revive-bin:$BIN:/bin:/usr/bin" \
    UPGRADE_STAMP=teststamp bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

echo "== wrapper terminal is one hc agent row and upgrades cleanly =="
reset_fixtures
BK="$FIX/bk/dev-box-preupgrade-teststamp"
rc=0
out="$(run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
printf '%s\n' "$out" >"$FIX/driver.raw"
{
  golden_normalize "$FIX/driver.raw" "$FIX" "<FIX>"
  printf 'exit=%s\n' "$rc"
} >"$FIX/actual-driver.txt"
golden_check "wrapper driver output: deploy 51, revive succeeds, exit 0" \
  "$GOLD/driver-0.log" "$FIX/actual-driver.txt"
golden_check "snapshot rows: wrapper is one hc agent row with inner resume id" \
  "$GOLD/agents.json" "$BK/agents.json"
golden_normalize "$BK/deploy.log" "$FIX" "<FIX>" >"$FIX/actual-deploy-51.txt"
golden_check "deploy post-recreate missing line for the wrapper row (exit 51)" \
  "$GOLD/deploy-51.txt" "$FIX/actual-deploy-51.txt"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
