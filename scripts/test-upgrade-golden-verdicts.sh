#!/usr/bin/env bash
# test-upgrade-golden-verdicts.sh - ADR-0021 operator verdict goldens.
# Driver/guard/seam goldens start with `exit=<code>` followed by the normalized
# output; the builder-failure golden names each seam command and its exit code.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-upgrade-golden-verdicts.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
GOLDENS="$DIR/scripts/goldens/verdicts"
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
  fi
done
if [ "$skip" -gt 0 ]; then
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/fixtures" "$FIX/vol" "$FIX/bk" "$FIX/inst"
export FIX BIN DIR
# Fixture bins first, then /bin:/usr/bin only: never a host hc or other PATH entry.
export PATH="$BIN:/bin:/usr/bin"

# No real sudo: the upgrade driver and deploy guard run with UPGRADE_NO_SUDO=1.
write_fake_sudo "$BIN/sudo"
# No real sleeps: revive settle and deploy guard waits are intercepted.
write_fake_sleep "$BIN/sleep" "$FIX/fixtures/sleep.log"
write_fake_docker "$BIN/docker" "$FIX" log="$FIX/fixtures/docker.log" detach=run

reset_fixtures() {
  rm -rf "$FIX/fixtures/hc" "$FIX/bk" "$FIX/vol"
  mkdir -p "$FIX/fixtures/hc/get" "$FIX/bk" "$FIX/vol"
  write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  rm -f "$FIX/fixtures/git_worktree" \
    "$FIX/fixtures/kepler-sessions.json"
  : >"$FIX/fixtures/sleep.log"
  : >"$FIX/fixtures/docker.log"
}

write_hc_term() {
  local addr="$1" cwd="$2" name="$3" sp="$4" tb="$5" argv="$6"
  jq -n --arg a "$addr" --arg cwd "$cwd" --arg name "$name" \
    --arg sp "$sp" --arg tb "$tb" --argjson argv "$argv" \
    '{address:$a,cwd:$cwd,name:$name,labels:{"herdr.space":$sp,"herdr.tab":$tb},
      status:{state:"idle"},
      foreground:{name:($argv[0]|split("/")|last),cwd:$cwd,argv:$argv}}' \
    >"$FIX/fixtures/hc/get/$addr.json"
}

write_ls() {
  local json='[]' a
  for a in "$@"; do
    json="$(jq -c --arg a "$a" '. + [{address:$a}]' <<<"$json")"
  done
  jq -n --argjson terminals "$json" '{terminals:$terminals}' >"$FIX/fixtures/hc/ls.json"
}

run_pre_recreate() {
  local snap="${1:-}"
  (
    export PATH="$BIN:/bin:/usr/bin" DEVSERVER_USER=dev \
      UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
      HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
      HC_RESUME_CORE_RUNNING=1
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/deploy-snapshot-guard.sh"
    deploy_snapshot_pre_recreate dev-box "$DIR" "$snap" 0
  ) 2>&1
}

run_post_verify() {
  local snap="$1"
  (
    export PATH="$BIN:/bin:/usr/bin" DEVSERVER_USER=dev \
      UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
      HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
      HC_RESUME_CORE_RUNNING=1 DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/deploy-snapshot-guard.sh"
    deploy_snapshot_post_verify dev-box dev "$DIR" "$snap"
  ) 2>&1
}

run_upgrade() {
  env UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 \
    UPGRADE_DEPLOY_CMD="${UPGRADE_DEPLOY_CMD:-}" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_HC_SETTLE_SEC=0.01 \
    DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 REPO="$DIR" \
    PATH="$BIN:/bin:/usr/bin" UPGRADE_STAMP=teststamp \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

verdict_actual() { # <rc> <out-string> <actual-file>
  local rc="$1" out="$2" actual="$3"
  printf 'exit=%s\n' "$rc" >"$actual"
  if [ -n "$out" ]; then
    printf '%s\n' "$out" >"$actual.raw"
    golden_normalize "$actual.raw" "$FIX" "<FIX>" >>"$actual"
    rm -f "$actual.raw"
  fi
}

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

echo "== snapshot gate refuses recreate (exit 50) =="
reset_fixtures
write_hc_term t1 /wt a1 sp1 tb1 '["grok","--resume","s1"]'
write_ls t1
rc=0
out="$(run_pre_recreate "")" || rc=$?
verdict_actual "$rc" "$out" "$FIX/refuse-50.actual"
golden_check_rc "snapshot gate refuses recreate with exit 50" \
  "$GOLDENS/refuse-50.txt" "$FIX/refuse-50.actual" 50 "$rc"

echo "== post-recreate N/N mismatch (deploy exit 51) =="
reset_fixtures
write_ls
snap="$FIX/bk/direct-51"
mkdir -p "$snap"
jq -n '{container:"dev-box",agents:[{
  address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  cwd:"/wt",argv:["grok","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"
}]}' >"$snap/agents.json"
rc=0
out="$(run_post_verify "$snap")" || rc=$?
verdict_actual "$rc" "$out" "$FIX/deploy-51.actual"
golden_check_rc "post-recreate N/N mismatch exits 51 with missing line" \
  "$GOLDENS/deploy-51.txt" "$FIX/deploy-51.actual" 51 "$rc"

echo "== deploy exit 51 read as watcher incomplete; own revive succeeds (exit 0) =="
reset_fixtures
write_hc_term t1 /config/wt review-1 sp1 tb1 '["claude","--resume","sess-abc-1"]'
write_ls t1
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-51.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
verdict_actual "$rc" "$out" "$FIX/driver-watcher-ok.actual"
golden_check_rc "watcher-incomplete driver revives and exits 0" \
  "$GOLDENS/driver-watcher-ok.log" "$FIX/driver-watcher-ok.actual" 0 "$rc"

echo "== deploy exit 51 escape; own revive leaves row missing (exit 40) =="
reset_fixtures
write_hc_term t1 /config/wt review-1 sp1 tb1 '["claude","--resume","sess-abc-1"]'
write_ls t1
printf 'review-1' >"$FIX/fixtures/hc/name_taken"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-51.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
verdict_actual "$rc" "$out" "$FIX/driver-escape-40.actual"
golden_check_rc "deploy 51 escape exits 40 with print-missing output" \
  "$GOLDENS/driver-escape-40.log" "$FIX/driver-escape-40.actual" 40 "$rc"

echo "== no snapshot-form fallback (exit 4) =="
reset_fixtures
same_row='{"address":"t1","cwd":"/wt","argv":["claude","--continue"],"labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"mode":"tui","source":"hc","name":"claude"}'
jq -nc --argjson a "$same_row" '{agents:[$a]}' >"$FIX/no-fallback-snap.json"
rc=0
out="$(printf '%s' "$same_row" | UPGRADE_SNAPSHOT_FILE="$FIX/no-fallback-snap.json" UPGRADE_HC_OUTLIVE=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd 2>&1)" || rc=$?
verdict_actual "$rc" "$out" "$FIX/no-fallback-4.actual"
golden_check_rc "revive fallback-cmd reports no fallback with exit 4" \
  "$GOLDENS/no-fallback-4.txt" "$FIX/no-fallback-4.actual" 4 "$rc"

echo "== launch-argv builder failures name their reason =="
reset_fixtures
row1='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"argv":["claude"],"mode":"tui","source":"hc"}'
row2='{"address":"t2","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude"],"mode":"tui","source":"hc"}'
errs="$FIX/builder-errors.jsonl"
: >"$errs"
rc1=0
out1="$(printf '%s' "$row1" | UPGRADE_BUILDER_SUBCMD=hc-cmd UPGRADE_BUILDER_RC=7 UPGRADE_BUILDER_STDERR=boom \
  UPGRADE_REVIVE_ERRORS="$errs" python3 "$DIR/scripts/lib/upgrade_revive.py" builder-error 2>&1)" || rc1=$?
rc2=0
out2="$(printf '%s' "$row2" | UPGRADE_REVIVE_ERRORS="$errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" no-argv-error 2>&1)" || rc2=$?
rc3=0
out3="$(jq -n --argjson a "$row1" --argjson b "$row2" '{missing:[$a,$b]}' \
  | UPGRADE_REVIVE_ERRORS="$errs" python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade 2>&1)" || rc3=$?
{
  printf 'builder-error exit=%s\n' "$rc1"
  if [ -n "$out1" ]; then
    printf '%s\n' "$out1" >"$FIX/builder-error.raw"
    golden_normalize "$FIX/builder-error.raw"
  fi
  printf 'no-argv-error exit=%s\n' "$rc2"
  if [ -n "$out2" ]; then
    printf '%s\n' "$out2" >"$FIX/no-argv-error.raw"
    golden_normalize "$FIX/no-argv-error.raw"
  fi
  printf 'print-missing upgrade exit=%s\n' "$rc3"
  if [ -n "$out3" ]; then
    printf '%s\n' "$out3" >"$FIX/print-missing.raw"
    golden_normalize "$FIX/print-missing.raw"
  fi
} >"$FIX/builder-failure.actual.txt"
golden_check "builder-error and no-argv reasons stay distinct from no-fallback" \
  "$GOLDENS/builder-failure.txt" "$FIX/builder-failure.actual.txt"

echo "== dry-run Herdr layout post-check failure (exit 41) =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
write_hc_term r1 /config/repo repo-shell spR tbR '["bash"]'
write_hc_term a1 /config/wt work-a sp1 tb1 '["claude","--resume","s1"]'
write_hc_term a2 /config/wt work-b sp2 tb2 '["claude","--resume","s2"]'
write_ls r1 a1 a2
mkdir -p "$FIX/drytmp"
rc=0
out="$(TMPDIR="$FIX/drytmp" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
verdict_actual "$rc" "$out" "$FIX/layout-41.actual"
golden_check_rc "dry-run Herdr layout post-check failure exits 41" \
  "$GOLDENS/layout-41.log" "$FIX/layout-41.actual" 41 "$rc"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
