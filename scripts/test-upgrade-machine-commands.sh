#!/usr/bin/env bash
# test-upgrade-machine-commands.sh - after a recreate the upgrade prints the
# exact hc machine rm/add commands on every exit code, never runs them, and a
# run that changed nothing prints neither (spec #45, ticket #61).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
FIX="$(mktemp -d /tmp/test-upgrade-machine.XXXXXX)"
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
SLEEP_BIN="$FIX/sleep-bin"
HC_FIX="$FIX/fixtures/hc"
mkdir -p "$BIN" "$SLEEP_BIN" "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/fixtures"
write_fake_sleep "$SLEEP_BIN/sleep" "$FIX/sleep.log"
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" \
  log="$FIX/docker.log" top="$FIX/top.txt" version=1.18.10 uid=2100 gid=2101 \
  started_at=2020-01-01T00:00:00Z inspect_id=cid-0 readlink=/wt

reset_fixtures() {
  rm -rf "$HC_FIX" "$FIX/bk" "$FIX/inst" "$FIX/vol" \
    "$FIX/sleep.log" "$FIX/docker.log" "$FIX/top.txt" "$FIX/fixtures"
  mkdir -p "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/fixtures"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  jq -n '{address:"t1",cwd:"/config/wt",name:"claude",
    labels:{"herdr.space":"sp11111111111111111111111111111111","herdr.tab":"tb11111111"},
    status:{state:"idle"},
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-abc-1"],pid:99}}' \
    >"$HC_FIX/get/t1.json"
  jq -n '{terminals:[{address:"t1"}]}' >"$HC_FIX/ls.json"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  : >"$FIX/sleep.log"
  : >"$FIX/docker.log"
  : >"$FIX/fixtures/fake-container-dynamic"
  printf 'cid-0' >"$FIX/fixtures/fake-container-id"
  printf 'DEVSERVER_PORT=2222\n' >"$FIX/upgrade.env"
}

run_upgrade() {
  local deploy="$1"; shift
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u UPGRADE_HOST_PROC -u DEVSERVER_ACK_UNREVIVABLE \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_SKIP_RUNTIME_LIMITS=1 UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_STAMP=teststamp REPO="$DIR" \
    UPGRADE_DEPLOY_CMD="$deploy" PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

write_recreate_deploy() {
  local path="$1" rc="${2:-0}"
  cat >"$path" <<EOS
#!/usr/bin/env bash
docker rm -f dev-box >/dev/null 2>&1 || true
docker run -d --name dev-box --restart always -v "$FIX/vol:/config" dev-server:dev >/dev/null
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit $rc
EOS
  chmod +x "$path"
}

has_hc_machine_payload() {
  local out="$1" want_add="$2"
  printf '%s\n' "$out" | grep -qx 'hc machine rm <machine-name>' \
    && printf '%s\n' "$out" | grep -qxF "$want_add" \
    && [ "$(printf '%s\n' "$out" | grep -c '^hc machine rm ' || true)" -eq 1 ] \
    && [ "$(printf '%s\n' "$out" | grep -c '^hc machine add ' || true)" -eq 1 ]
}

no_hc_machine_payload() {
  ! printf '%s\n' "$1" | grep -q '^hc machine '
}

has_not_run_hc_machine() {
  ! grep -q '^machine ' "$HC_FIX/calls.log" 2>/dev/null
}

echo "== printed after a recreate on every exit code, never run =="
reset_fixtures
write_recreate_deploy "$FIX/recreate-ok.sh" 0
rc=0
out="$(run_upgrade "$FIX/recreate-ok.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && has_hc_machine_payload "$out" 'hc machine add dev@<host>:2222 --name <machine-name>' \
  && has_not_run_hc_machine \
  && ok "success exit 0 prints the exact commands with known user and port and never runs them" \
  || bad "success rc=$rc out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

reset_fixtures
write_recreate_deploy "$FIX/recreate-fail.sh" 1
rc=0
out="$(run_upgrade "$FIX/recreate-fail.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && has_hc_machine_payload "$out" 'hc machine add dev@<host>:2222 --name <machine-name>' \
  && has_not_run_hc_machine \
  && ok "failed deploy after recreate exits 20 and prints the exact commands" \
  || bad "deploy failure rc=$rc out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

reset_fixtures
: >"$HC_FIX/block_run"
write_recreate_deploy "$FIX/recreate-fail.sh" 0
rc=0
out="$(run_upgrade "$FIX/recreate-fail.sh" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && has_hc_machine_payload "$out" 'hc machine add dev@<host>:<port> --name <machine-name>' \
  && has_not_run_hc_machine \
  && ok "failed revive after recreate exits 40 and placeholders only the unknown port" \
  || bad "revive failure rc=$rc out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

reset_fixtures
jq '.labels = {}' "$HC_FIX/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$HC_FIX/get/t1.json"
cat >"$FIX/recreate-keep.sh" <<EOS
#!/usr/bin/env bash
docker rm -f dev-box >/dev/null 2>&1 || true
docker run -d --name dev-box --restart always -v "$FIX/vol:/config" dev-server:dev >/dev/null
exit 0
EOS
chmod +x "$FIX/recreate-keep.sh"
rc=0
out="$(run_upgrade "$FIX/recreate-keep.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && has_hc_machine_payload "$out" 'hc machine add dev@<host>:2222 --name <machine-name>' \
  && has_not_run_hc_machine \
  && ok "failed layout check after recreate exits 41 and prints the exact commands" \
  || bad "layout failure rc=$rc out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

reset_fixtures
cat >"$FIX/recreate-signal.sh" <<EOS
#!/usr/bin/env bash
docker rm -f dev-box >/dev/null 2>&1 || true
docker run -d --name dev-box --restart always -v "$FIX/vol:/config" dev-server:dev >/dev/null
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
kill -TERM "\$PPID"
/bin/sleep 0.2
exit 0
EOS
chmod +x "$FIX/recreate-signal.sh"
rc=0
out="$(run_upgrade "$FIX/recreate-signal.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 143 ] && has_hc_machine_payload "$out" 'hc machine add dev@<host>:2222 --name <machine-name>' \
  && has_not_run_hc_machine \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "signal exit 143 after recreate still prints the exact commands" \
  || bad "signal rc=$rc out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "== a run that changed nothing prints neither command =="
reset_fixtures
rc=0
out="$(run_upgrade "$FIX/no-such-deploy.sh" --dry-run "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && no_hc_machine_payload "$out" \
  && ok "dry-run prints neither command" \
  || bad "dry-run rc=$rc out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

reset_fixtures
cat >"$FIX/pre-recreate-fail.sh" <<'EOS'
#!/usr/bin/env bash
echo "deploy: build failed"
exit 1
EOS
chmod +x "$FIX/pre-recreate-fail.sh"
rc=0
out="$(run_upgrade "$FIX/pre-recreate-fail.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && no_hc_machine_payload "$out" \
  && ok "deploy failure before the recreate prints neither command" \
  || bad "pre-recreate failure rc=$rc out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

reset_fixtures
cat >"$FIX/noop-deploy.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/noop-deploy.sh"
rc=0
out="$(run_upgrade "$FIX/noop-deploy.sh" "$FIX/upgrade.env" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && no_hc_machine_payload "$out" \
  && ok "a deploy that exits 0 without recreating prints neither command" \
  || bad "noop deploy rc=$rc out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

echo "== upgrade documentation carries the same step =="
grep -qF 'hc machine rm <machine-name>' "$DIR/docs/upgrade-reference.md" 2>/dev/null \
  && grep -qF 'hc machine add <user>@<host>:<port> --name <machine-name>' "$DIR/docs/upgrade-reference.md" \
  && ok "docs/upgrade-reference.md documents the hc machine rm and add step" \
  || bad "docs/upgrade-reference.md lacks the hc machine rm and add step"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
