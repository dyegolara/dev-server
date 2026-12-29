#!/usr/bin/env bash
# test-session-env-doctor.sh - doctor --section session-env against a fixture home.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-session-env-doctor.XXXXXX)"
trap 'sudo rm -rf "$FIX" 2>/dev/null || rm -rf "$FIX" 2>/dev/null || true' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1 (no passwordless sudo here)"; skip=$((skip+1)); }
skip_precond() { echo "SKIP: $1 (missing /etc/dev-server-environment-contract)"; skip=$((skip+1)); }
skip_node() { echo "SKIP: $1 (node not installed here)"; skip=$((skip+1)); }

export HOME_DIR="$FIX/home"
mkdir -p "$HOME_DIR"
# Doctor's refresh-lock and settings-status checks must never point at real files here.
export HC_REFRESH_LOCK_FILE="$FIX/no-real-refresh-lock"
export SETTINGS_API_STATUS_FILE="$FIX/no-settings-status.json"

doctor_harness_build "$FIX/harness.sh" --section session-env \
  || bad "harness build failed"

ABSENT_SESSION_ENV_DIR="$FIX/absent-session-env"
mkdir -p "$ABSENT_SESSION_ENV_DIR"
ABSENT_SESSION_ENV_FILE="$ABSENT_SESSION_ENV_DIR/no-env-file"
out="$(HOME_DIR="$HOME_DIR" \
  SESSION_ENV_FILE="$ABSENT_SESSION_ENV_FILE" \
  SETTINGS_API_STATUS_FILE="$ABSENT_SESSION_ENV_DIR/no-status.json" \
  bash "$FIX/harness.sh" 2>&1)"; rc=$?
echo "$out" | grep -q 'session env PAM line present' \
  && ok "PAM line verdict printed" || bad "PAM line check missing (rc=$rc): $out"
echo "$out" | grep -q 'MISSING session env file root-owned mode 0600' \
  && ok "missing session env file is MISSING" || bad "session env file check (rc=$rc): $out"
echo "$out" | grep -q 'session env applied variables: 0' \
  && ok "prints applied variable count" || bad "applied count missing: $out"
echo "$out" | grep -q 'Kepler-for-dev-server stale check' \
  && ok "uses Kepler-for-dev-server vocabulary" || bad "stale check wording: $out"
! echo "$out" | grep -qi 'dashboard' \
  && ok "session-env section prints no dashboard lines" \
  || bad "dashboard line leaked into doctor output: $out"

touch "$HOME_DIR/.dev-env"
out2="$(bash "$FIX/harness.sh" 2>&1)"; rc2=$?
echo "$out2" | grep -q 'WARN  legacy ~/.dev-env still present in the home' \
  && ok "legacy ~/.dev-env is WARN" || bad "legacy dev-env WARN missing: $out2"
rm -f "$HOME_DIR/.dev-env"

echo "== settings API status: database, revisions and hc refresh =="
SETTINGS_STATUS="$FIX/settings-status.json"
export SETTINGS_API_STATUS_FILE="$SETTINGS_STATUS"

printf '%s\n' '{"version":"2.0.0","ok":false,"problem":"settings database unreadable at /run/fixture/settings.db: file is not a database"}' \
  > "$SETTINGS_STATUS"
out_db="$(bash "$FIX/harness.sh" 2>&1)"; rc_db=$?
echo "$out_db" | grep -q 'MISSING settings database: settings database unreadable at /run/fixture/settings.db: file is not a database' \
  && [ "$rc_db" -ne 0 ] \
  && ok "unreadable database status is MISSING with the problem" \
  || bad "unreadable DB status (rc=$rc_db): $out_db"
! echo "$out_db" | grep -qi 'dashboard' \
  && ok "unreadable DB output has no dashboard lines" \
  || bad "unreadable DB output mentions dashboard: $out_db"

printf '%s\n' '{"version":"2.0.0","ok":false,"problem":"session env write failed at /run/dev-server/env: fixture","problemKind":"publish","savedRevision":8,"publishedRevision":7,"hcRefresh":{"state":"problem","reason":"session env write failed at /run/dev-server/env: fixture"}}' \
  > "$SETTINGS_STATUS"
out_publish="$(bash "$FIX/harness.sh" 2>&1)"; rc_publish=$?
echo "$out_publish" | grep -q 'OK    settings database healthy' \
  && echo "$out_publish" | grep -q 'INFO  settings revisions: saved 8, published 7' \
  && echo "$out_publish" | grep -q 'WARN  hc refresh problem: session env write failed at /run/dev-server/env: fixture' \
  && echo "$out_publish" | grep -q 'MISSING session env publish: session env write failed at /run/dev-server/env: fixture' \
  && ! echo "$out_publish" | grep -q 'MISSING settings database' \
  && [ "$rc_publish" -ne 0 ] \
  && ok "publish failure is MISSING session env publish with a healthy database" \
  || bad "publish failure status (rc=$rc_publish): $out_publish"

printf '%s\n' '{"version":"2.0.0","ok":true,"savedRevision":4,"publishedRevision":4,"hcRefresh":{"state":"applied","reason":null}}' \
  > "$SETTINGS_STATUS"
out_ok="$(bash "$FIX/harness.sh" 2>&1)"; rc_ok=$?
echo "$out_ok" | grep -q 'OK    settings database healthy' \
  && echo "$out_ok" | grep -q 'INFO  settings revisions: saved 4, published 4' \
  && echo "$out_ok" | grep -q 'OK    hc refresh applied' \
  && ok "healthy status reports database, revisions and applied hc refresh" \
  || bad "healthy settings status (rc=$rc_ok): $out_ok"

printf '%s\n' '{"version":"2.0.0","ok":true,"savedRevision":5,"publishedRevision":5,"hcRefresh":{"state":"pending","reason":null}}' \
  > "$SETTINGS_STATUS"
out_pending="$(bash "$FIX/harness.sh" 2>&1)"; rc_pending=$?
echo "$out_pending" | grep -q 'INFO  hc refresh pending' \
  && ! echo "$out_pending" | grep -q 'hc refresh applied' \
  && ok "pending hc refresh is INFO" \
  || bad "pending hc refresh (rc=$rc_pending): $out_pending"

printf '%s\n' '{"version":"2.0.0","ok":true,"savedRevision":6,"publishedRevision":6,"hcRefresh":{"state":"problem","reason":"hc refresh timed out after 15000ms"}}' \
  > "$SETTINGS_STATUS"
out_problem="$(bash "$FIX/harness.sh" 2>&1)"; rc_problem=$?
echo "$out_problem" | grep -q 'WARN  hc refresh problem: hc refresh timed out after 15000ms' \
  && ok "hc refresh problem is WARN with its reason" \
  || bad "hc refresh problem (rc=$rc_problem): $out_problem"

printf '%s\n' 'not json' > "$SETTINGS_STATUS"
out_bad_status="$(bash "$FIX/harness.sh" 2>&1)"; rc_bad_status=$?
echo "$out_bad_status" | grep -q "MISSING settings database: settings API status unreadable at $SETTINGS_STATUS" \
  && ok "malformed settings status is MISSING settings database" \
  || bad "malformed settings status (rc=$rc_bad_status): $out_bad_status"
mkdir -p "$FIX/status-dir"
out_unreadable_status="$(SETTINGS_API_STATUS_FILE="$FIX/status-dir" bash "$FIX/harness.sh" 2>&1)"; rc_unreadable_status=$?
echo "$out_unreadable_status" | grep -q "MISSING settings database: settings API status unreadable at $FIX/status-dir" \
  && ok "unreadable settings status is MISSING settings database" \
  || bad "unreadable settings status (rc=$rc_unreadable_status): $out_unreadable_status"
export SETTINGS_API_STATUS_FILE="$FIX/no-settings-status.json"
out_missing_status="$(bash "$FIX/harness.sh" 2>&1)"; rc_missing_status=$?
echo "$out_missing_status" | grep -q "MISSING settings database: settings API status unreadable at $FIX/no-settings-status.json" \
  && ok "missing settings status is MISSING settings database" \
  || bad "missing settings status (rc=$rc_missing_status): $out_missing_status"

echo "== hc refresh problem and refused environ reads =="
REFUSE_FIX="$FIX/refused-environ"
# An environ that is a directory passes [ -r ] and fails the read, which is what
# root gets for another user's process without SYS_PTRACE.
mkdir -p "$REFUSE_FIX/proc/4242/environ"
printf '%s\n' 'DEV_ENV_PROVIDER=openai' > "$REFUSE_FIX/env"
printf '%s\n' '{"version":"2.0.0","ok":true,"savedRevision":7,"publishedRevision":7,"hcRefresh":{"state":"problem","reason":"hc core environ unreadable (fixture)"}}' \
  > "$REFUSE_FIX/settings-status.json"
out_refused="$(HOME_DIR="$HOME_DIR" \
  SESSION_ENV_FILE="$REFUSE_FIX/env" \
  SETTINGS_API_STATUS_FILE="$REFUSE_FIX/settings-status.json" \
  DOCTOR_HC_STATUS_JSON='{"pid":4242}' \
  DOCTOR_HC_CORE_PID= SESSION_ENV_HC_CORE_ENV_FILE= \
  DOCTOR_KEPLER_PID=4242 \
  SESSION_ENV_HC_PROC_ROOT="$REFUSE_FIX/proc" \
  bash "$FIX/harness.sh" 2>&1)"; rc_refused=$?
echo "$out_refused" | grep -q 'WARN  hc refresh problem: hc core environ unreadable (fixture)' \
  && ! echo "$out_refused" | grep -qi 'dashboard' \
  && ok "hc refresh problem is WARN from the settings status" \
  || bad "refresh problem WARN (rc=$rc_refused): $out_refused"
echo "$out_refused" | grep -q 'SKIP  hc core snapshot stale check (core environ not readable by this user)' \
  && ! echo "$out_refused" | grep -qE '(OK|WARN) +hc core snapshot' \
  && ok "refused hc core environ read is SKIP, not a verdict" \
  || bad "refused hc environ (rc=$rc_refused): $out_refused"
echo "$out_refused" | grep -q 'SKIP  Kepler-for-dev-server stale check (server environ not readable by this user)' \
  && ! echo "$out_refused" | grep -qE '(OK|WARN) +Kepler-for-dev-server' \
  && ok "refused kepler environ read is SKIP, not a verdict" \
  || bad "refused kepler environ (rc=$rc_refused): $out_refused"
echo "$out_refused" | grep -qiE 'permission denied|is a directory' \
  && bad "refused read leaks the error line: $out_refused" \
  || ok "refused environ read prints no error line"

echo "== inherited-fd refresh lock =="
LOCK_FIX="$FIX/inherited-fd-lock"
mkdir -p "$LOCK_FIX/proc/501/fd"
LOCK_FILE="$LOCK_FIX/hc-refresh-v2.lock"
: > "$LOCK_FILE"
LOCK_INO="$(stat -c '%i' "$LOCK_FILE")"
ln -s "$LOCK_FILE" "$LOCK_FIX/proc/501/fd/9"
printf '1: FLOCK  ADVISORY  WRITE 999999 00:00:%s 0 EOF\n' "$LOCK_INO" > "$LOCK_FIX/proc/locks"
ABSENT_STATUS="$LOCK_FIX/no-status.json"
out_inherited="$(HOME_DIR="$HOME_DIR" \
  SETTINGS_API_STATUS_FILE="$ABSENT_STATUS" \
  SESSION_ENV_HC_PROC_ROOT="$LOCK_FIX/proc" \
  HC_REFRESH_LOCK_FILE="$LOCK_FILE" \
  bash "$FIX/harness.sh" 2>&1)"; rc_inherited=$?
echo "$out_inherited" | grep -q 'WARN  refresh lock inherited-fd signature' \
  && echo "$out_inherited" | grep -q 'FLOCK WRITE' \
  && echo "$out_inherited" | grep -qF "$LOCK_FILE" \
  && echo "$out_inherited" | grep -q 'dead flock holder pid 999999' \
  && echo "$out_inherited" | grep -q 'live process' \
  && ok "dead FLOCK WRITE holder with a live open-fd process WARNs inherited-fd signature" \
  || bad "inherited-fd lock check (rc=$rc_inherited): $out_inherited"

mkdir -p "$LOCK_FIX/proc/999999"
out_alive="$(HOME_DIR="$HOME_DIR" \
  SETTINGS_API_STATUS_FILE="$ABSENT_STATUS" \
  SESSION_ENV_HC_PROC_ROOT="$LOCK_FIX/proc" \
  HC_REFRESH_LOCK_FILE="$LOCK_FILE" \
  bash "$FIX/harness.sh" 2>&1)"; rc_alive=$?
! echo "$out_alive" | grep -q 'WARN  refresh lock inherited-fd signature' \
  && ok "live FLOCK WRITE holder is not reported as inherited-fd" \
  || bad "alive lock holder (rc=$rc_alive): $out_alive"

rm -rf "$LOCK_FIX/proc/999999"
rm -f "$LOCK_FIX/proc/501/fd/9"
out_nofd="$(HOME_DIR="$HOME_DIR" \
  SETTINGS_API_STATUS_FILE="$ABSENT_STATUS" \
  SESSION_ENV_HC_PROC_ROOT="$LOCK_FIX/proc" \
  HC_REFRESH_LOCK_FILE="$LOCK_FILE" \
  bash "$FIX/harness.sh" 2>&1)"; rc_nofd=$?
! echo "$out_nofd" | grep -q 'WARN  refresh lock inherited-fd signature' \
  && ok "dead holder with no live process holding the lock open does not WARN" \
  || bad "inherited-fd lock without live open fd (rc=$rc_nofd): $out_nofd"

CAN_SUDO=0
if sudo -n true 2>/dev/null; then CAN_SUDO=1; fi
if [ "$CAN_SUDO" -eq 1 ]; then
  ROOT_FIX="$FIX/rootonly"
  mkdir -p "$ROOT_FIX/run"
  sudo chown root:root "$ROOT_FIX/run"
  sudo chmod 0700 "$ROOT_FIX/run"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' \
    | sudo tee "$ROOT_FIX/run/env" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env"
  sudo chmod 0600 "$ROOT_FIX/run/env"
  out3="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env" \
    bash "$FIX/harness.sh" 2>&1)"; rc3=$?
  echo "$out3" | grep -q 'OK    session env file root-owned mode 0600' \
    && ok "root-only session env file is OK" \
    || bad "root-only env file (rc=$rc3): $out3"
  echo "$out3" | grep -q 'session env applied variables: 2' \
    && ok "root-only file prints applied count" \
    || bad "root-only applied count: $out3"

  EMPTY_FIX="$FIX/empty-env"
  mkdir -p "$EMPTY_FIX/run"
  sudo chown root:root "$EMPTY_FIX/run"
  sudo chmod 0700 "$EMPTY_FIX/run"
  sudo touch "$EMPTY_FIX/run/env"
  sudo chown root:root "$EMPTY_FIX/run/env"
  sudo chmod 0600 "$EMPTY_FIX/run/env"
  out_empty="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$EMPTY_FIX/run/env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_empty=$?
  echo "$out_empty" | grep -q 'OK    session env file root-owned mode 0600' \
    && ok "empty root-only session env file is OK" \
    || bad "empty env file mode (rc=$rc_empty): $out_empty"
  applied_empty="$(printf '%s\n' "$out_empty" | grep 'session env applied variables:' || true)"
  [ "$applied_empty" = '  INFO  session env applied variables: 0' ] \
    && ok "empty file prints applied count 0 once" \
    || bad "empty applied count wrong (got $(printf '%q' "$applied_empty")): $out_empty"
  stray_zeros="$(printf '%s\n' "$out_empty" | grep -cx '0' || true)"
  [ "$stray_zeros" -eq 0 ] \
    && ok "empty file doctor emits no stray zero line" \
    || bad "stray zero line(s) in doctor output: $out_empty"

  KEPLER_FIXTURE_PID=
  start_kepler_fixture() {
    # Inherit only what /proc needs; the login session carries many DEV_ENV_* names.
    env -i HOME="${HOME:-/tmp}" PATH="${PATH:-/usr/bin:/bin}" USER="${USER:-test}" \
      "$@" bash -c 'sleep 30' /config/.kepler-server/server/index.js &
    KEPLER_FIXTURE_PID=$!
  }
  stop_kepler_fixture() {
    kill "$KEPLER_FIXTURE_PID" 2>/dev/null || true
    KEPLER_FIXTURE_PID=
  }

  HC_FIX="$FIX/hc-core"
  mkdir -p "$HC_FIX"
  HC_PROC_STUB="$HC_FIX/proc"
  write_hc_proc_environ() {
    local pid="$1"
    shift
    mkdir -p "$HC_PROC_STUB/$pid"
    printf '%s\0' "$@" > "$HC_PROC_STUB/$pid/environ"
  }
  printf '%s\n' '{"pid":4242}' > "$HC_FIX/status.json"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' \
    | sudo tee "$ROOT_FIX/run/env-hc-match" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-hc-match"
  sudo chmod 0600 "$ROOT_FIX/run/env-hc-match"
  printf '%s\0' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' \
    | tr '\0' '\n' > "$HC_FIX/core.env"
  out_hc_ok="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_ok=$?
  echo "$out_hc_ok" | grep -q 'OK    hc core snapshot matches the session env file' \
    && ok "matching hc core DEV_ENV_* map is OK" \
    || bad "hc core OK (rc=$rc_hc_ok): $out_hc_ok"
  printf '%s\n' '{"pid":4242,"holderPid":5555}' > "$HC_FIX/status-holder.json"
  write_hc_proc_environ 4242 \
    'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test'
  write_hc_proc_environ 5555 \
    'DEV_ENV_PROVIDER=anthropic' 'OPENAI_API_KEY=sk-holder-other'
  out_hc_holder_ok="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status-holder.json" \
    SESSION_ENV_HC_PROC_ROOT="$HC_PROC_STUB" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_holder_ok=$?
  echo "$out_hc_holder_ok" | grep -q 'OK    hc core snapshot matches the session env file' \
    && ok "hc staleness reads /proc top-level pid environ, not holderPid" \
    || bad "holder ignore OK (rc=$rc_hc_holder_ok): $out_hc_holder_ok"
  write_hc_proc_environ 4242 \
    'DEV_ENV_PROVIDER=anthropic' 'OPENAI_API_KEY=sk-test'
  write_hc_proc_environ 5555 \
    'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test'
  out_hc_holder_warn="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status-holder.json" \
    SESSION_ENV_HC_PROC_ROOT="$HC_PROC_STUB" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_holder_warn=$?
  echo "$out_hc_holder_warn" | grep -q 'WARN  hc core snapshot stale relative to the session env file' \
    && ok "core /proc environ mismatch is WARN when holder /proc environ would match" \
    || bad "holder core WARN (rc=$rc_hc_holder_warn): $out_hc_holder_warn"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' 'DEV_ENV_FILE_ONLY=' \
    | sudo tee "$ROOT_FIX/run/env-empty-only" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-empty-only"
  sudo chmod 0600 "$ROOT_FIX/run/env-empty-only"
  printf '%s\0' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' \
    | tr '\0' '\n' > "$HC_FIX/core-no-empty.env"
  out_hc_empty="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-empty-only" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core-no-empty.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_empty=$?
  echo "$out_hc_empty" | grep -q 'WARN  hc core snapshot stale relative to the session env file' \
    && ok "empty file-only DEV_ENV_* name is WARN" \
    || bad "empty file-only WARN (rc=$rc_hc_empty): $out_hc_empty"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' 'DEV_ENV_BOTH=' \
    | sudo tee "$ROOT_FIX/run/env-both-empty" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-both-empty"
  sudo chmod 0600 "$ROOT_FIX/run/env-both-empty"
  printf '%s\0' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' 'DEV_ENV_BOTH=' \
    | tr '\0' '\n' > "$HC_FIX/core-both-empty.env"
  out_hc_both_empty="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-both-empty" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core-both-empty.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_both_empty=$?
  echo "$out_hc_both_empty" | grep -q 'OK    hc core snapshot matches the session env file' \
    && ok "empty DEV_ENV_* on both sides is not a mismatch" \
    || bad "both-empty OK (rc=$rc_hc_both_empty): $out_hc_both_empty"
  printf '%s\0' 'DEV_ENV_PROVIDER=anthropic' 'OPENAI_API_KEY=sk-test' \
    | tr '\0' '\n' > "$HC_FIX/core.env"
  out_hc_warn="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_warn=$?
  echo "$out_hc_warn" | grep -q 'WARN  hc core snapshot stale relative to the session env file' \
    && ok "hc core DEV_ENV_* mismatch is WARN" \
    || bad "hc core WARN (rc=$rc_hc_warn): $out_hc_warn"
  printf '%s\0' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' 'DEVSERVER_API_TOKEN=leak' \
    | tr '\0' '\n' > "$HC_FIX/core-devserver.env"
  out_hc_devserver="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core-devserver.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_devserver=$?
  echo "$out_hc_devserver" | grep -q 'MISSING hc core environment must not carry DEVSERVER_' \
    && ok "DEVSERVER_* in the hc core environment is MISSING" \
    || bad "hc core DEVSERVER leak (rc=$rc_hc_devserver): $out_hc_devserver"
  : > "$HC_FIX/core-empty.env"
  out_hc_core_empty_warn="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core-empty.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_core_empty_warn=$?
  echo "$out_hc_core_empty_warn" | grep -q 'WARN  hc core snapshot stale relative to the session env file' \
    && ok "readable empty core environ is WARN when session file has DEV_ENV_* names" \
    || bad "empty core environ WARN (rc=$rc_hc_core_empty_warn): $out_hc_core_empty_warn"
  printf '%s\n' 'OPENAI_API_KEY=sk-test' \
    | sudo tee "$ROOT_FIX/run/env-no-dev-env" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-no-dev-env"
  sudo chmod 0600 "$ROOT_FIX/run/env-no-dev-env"
  out_hc_both_no_dev_env="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-no-dev-env" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status.json" \
    DOCTOR_HC_CORE_PID=4242 \
    SESSION_ENV_HC_CORE_ENV_FILE="$HC_FIX/core-empty.env" \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_both_no_dev_env=$?
  echo "$out_hc_both_no_dev_env" | grep -q 'OK    hc core snapshot matches the session env file' \
    && ok "readable empty core environ is OK when session file has no DEV_ENV_* names" \
    || bad "both sides without DEV_ENV_* OK (rc=$rc_hc_both_no_dev_env): $out_hc_both_no_dev_env"
  printf '%s\n' '{}' > "$HC_FIX/status-stopped.json"
  out_hc_skip="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON_FILE="$HC_FIX/status-stopped.json" \
    DOCTOR_HC_CORE_PID= SESSION_ENV_HC_CORE_ENV_FILE= \
    bash "$FIX/harness.sh" 2>&1)"; rc_hc_skip=$?
  echo "$out_hc_skip" | grep -q 'SKIP  hc core snapshot stale check (no running core or session env file)' \
    && ok "no hc core pid is SKIP" \
    || bad "hc core SKIP (rc=$rc_hc_skip): $out_hc_skip"
  rm -f "$HOME_DIR/.dev-env"
  out_legacy_ok="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-hc-match" \
    DOCTOR_HC_STATUS_JSON='{}' \
    bash "$FIX/harness.sh" 2>&1)"; rc_legacy_ok=$?
  echo "$out_legacy_ok" | grep -q 'OK    no legacy ~/.dev-env in the home' \
    && ok "legacy file OK after rename" \
    || bad "legacy OK (rc=$rc_legacy_ok): $out_legacy_ok"

  start_kepler_fixture DEV_ENV_PROVIDER=openai
  kp="$KEPLER_FIXTURE_PID"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'DEV_ENV_MODEL=gpt-4' 'OPENAI_API_KEY=sk-test' \
    | sudo tee "$ROOT_FIX/run/env-fileonly" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-fileonly"
  sudo chmod 0600 "$ROOT_FIX/run/env-fileonly"
  out_k1="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-fileonly" \
    DOCTOR_KEPLER_PID="$kp" \
    bash "$FIX/harness.sh" 2>&1)"; rc_k1=$?
  stop_kepler_fixture
  echo "$out_k1" | grep -q 'WARN  Kepler-for-dev-server environment stale relative to the session env file' \
    && ok "file-only DEV_ENV mismatch is WARN" \
    || bad "file-only stale (rc=$rc_k1): $out_k1"

  start_kepler_fixture DEV_ENV_PROVIDER=openai DEV_ENV_EXTRA=only-in-process
  kp="$KEPLER_FIXTURE_PID"
  printf '%s\n' 'DEV_ENV_PROVIDER=openai' 'OPENAI_API_KEY=sk-test' \
    | sudo tee "$ROOT_FIX/run/env-proconly" >/dev/null
  sudo chown root:root "$ROOT_FIX/run/env-proconly"
  sudo chmod 0600 "$ROOT_FIX/run/env-proconly"
  out_k2="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env-proconly" \
    DOCTOR_KEPLER_PID="$kp" \
    bash "$FIX/harness.sh" 2>&1)"; rc_k2=$?
  stop_kepler_fixture
  echo "$out_k2" | grep -q 'WARN  Kepler-for-dev-server environment stale relative to the session env file' \
    && ok "process-only DEV_ENV mismatch is WARN" \
    || bad "process-only stale (rc=$rc_k2): $out_k2"

  start_kepler_fixture DEV_ENV_PROVIDER=openai OPENAI_API_KEY=sk-test
  kp="$KEPLER_FIXTURE_PID"
  out_k3="$(HOME_DIR="$HOME_DIR" \
    SESSION_ENV_FILE="$ROOT_FIX/run/env" \
    DOCTOR_KEPLER_PID="$kp" \
    bash "$FIX/harness.sh" 2>&1)"; rc_k3=$?
  stop_kepler_fixture
  echo "$out_k3" | grep -q 'OK    Kepler-for-dev-server environment matches the session env file' \
    && ok "matching Kepler env is OK" \
    || bad "matching env (rc=$rc_k3): $out_k3"
else
  skipd "root-only session env fixture"
  skipd "Kepler stale fixtures"
  skipd "hc core snapshot fixtures"
fi

# Full run (not --section): session env checks must not ride on the extractor.
if [ ! -r /etc/dev-server-environment-contract ]; then
  skip_precond "full-run injected-key skip without extractor"
  skip_precond "full-run session env PAM verdict"
  skip_precond "full-run session-file-only home LEAK sweep"
else
  patched="$FIX/doctor-no-extractor.sh"
  sed 's|EXTRACTOR=/usr/local/lib/dev-server/extract-agent-keys.sh|EXTRACTOR=/nonexistent/extract-agent-keys.sh|' \
    "$DIR/docker/doctor.sh" > "$patched"
  out8="$(HOME_DIR="$HOME_DIR" SETTINGS_API_STATUS_FILE="$FIX/no-settings-status.json" \
    bash "$patched" --quick 2>&1)"; rc8=$?
  echo "$out8" | grep -q 'SKIP  injected-key checks (extractor unavailable)' \
    && ok "full run skips injected-key checks without extractor" \
    || bad "expected injected-key SKIP (rc=$rc8): $out8"
  echo "$out8" | grep -qE '(OK|MISSING)[[:space:]]+session env PAM line present' \
    && ok "full run still prints session env PAM verdict" \
    || bad "session env checks skipped with missing extractor (rc=$rc8): $out8"

  if [ "$CAN_SUDO" -eq 1 ]; then
    LEAK_FIX="$FIX/leak"
    mkdir -p "$LEAK_FIX/run"
    sudo chown root:root "$LEAK_FIX/run"
    sudo chmod 0700 "$LEAK_FIX/run"
    LEAK_SECRET="$(mktemp -u 'sk-session-file-only-XXXXXXXX')"
    printf '%s\n' "COPILOT_PROVIDER_API_KEY=$LEAK_SECRET" \
      | sudo tee "$LEAK_FIX/run/env" >/dev/null
    sudo chown root:root "$LEAK_FIX/run/env"
    sudo chmod 0600 "$LEAK_FIX/run/env"
    export DOCTOR_PID1_ENV_FILE="$LEAK_FIX/pid1.env"
    printf '%s\n' 'DEV_ENV_PROVIDER=openai' > "$DOCTOR_PID1_ENV_FILE"
    printf '%s\n' "$LEAK_SECRET" > "$HOME_DIR/leaked-provider-key.txt"
    printf '%s\n' '{"version":"2.0.0","ok":false,"problem":"settings database unreadable at /run/fixture/settings.db: fixture corrupt"}' \
      > "$FIX/corrupt-doctor-status.json"
    out7="$(HOME="$HOME_DIR" HOME_DIR="$HOME_DIR" \
      SESSION_ENV_FILE="$LEAK_FIX/run/env" \
      SETTINGS_API_STATUS_FILE="$FIX/corrupt-doctor-status.json" \
      DOCTOR_PID1_ENV_FILE="$DOCTOR_PID1_ENV_FILE" \
      DOCTOR_SWEEP_BUDGET=10 \
      bash "$DIR/docker/doctor.sh" 2>&1)"; rc7=$?
    echo "$out7" | grep -q 'MISSING settings database: settings database unreadable at /run/fixture/settings.db: fixture corrupt' \
      && ok "full doctor names an unreadable database problem" \
      || bad "expected MISSING settings database (rc=$rc7): $out7"
    echo "$out7" | grep -q 'LEAK  injected-key value found in the home:' \
      && echo "$out7" | grep -q 'leaked-provider-key.txt' \
      && ok "session-file-only provider key triggers home LEAK" \
      || bad "expected LEAK for session-env-only key (rc=$rc7): $out7"
    ! echo "$out7" | grep -qi 'dashboard' \
      && ok "full doctor output has no dashboard strings" \
      || bad "dashboard string leaked into full doctor output: $out7"
  else
    skipd "session-file-only home leak sweep"
  fi
fi

# Managed provider keys live in the root-only settings DB after first-boot
# import (ADR-0022). Deploy->session bridge checks must ignore them, and the
# home LEAK sweep must ignore only their expected values in the API's DB files
# while scanning those files and the rest of the home for unmanaged secrets.
# These fixtures need no sudo.
if ! command -v node >/dev/null 2>&1; then
  skip_node "managed provider key doctor fixtures"
elif [ -r /etc/dev-server-environment-contract ] && [ -r /usr/local/bin/entrypoint.sh ]; then
  echo "== managed provider keys: bridge, DB exclusion and leaked copies =="
  MD_FIX="$FIX/managed-doctor"
  MD_HOME="$MD_FIX/home"
  mkdir -p "$MD_HOME/.dev-server/api" "$MD_FIX/run"
  MD_NEW="sk-fixture-doctor-managed-new-9121"
  MD_OLD="sk-fixture-doctor-managed-old-9122"
  MD_DELETED="sk-fixture-doctor-managed-deleted-9123"
  MD_GH="gh-fixture-doctor-unmanaged-9124"
  MD_ENV="$MD_FIX/run/env"
  MD_PID1="$MD_FIX/pid1.env"
  printf 'OPENAI_API_KEY=%s\nGH_TOKEN=%s\n' "$MD_NEW" "$MD_GH" > "$MD_ENV"
  chmod 600 "$MD_ENV"
  printf 'OPENAI_API_KEY=%s\nANTHROPIC_API_KEY=%s\nGH_TOKEN=%s\n' \
    "$MD_OLD" "$MD_DELETED" "$MD_GH" > "$MD_PID1"
  MD_DB="$MD_HOME/.dev-server/api/settings.db"
  cat > "$MD_FIX/make-settings-db.cjs" <<'NODE'
const { DatabaseSync } = require('node:sqlite')
const [dbPath, ...values] = process.argv.slice(2)
const db = new DatabaseSync(dbPath)
db.exec('CREATE TABLE settings (name TEXT PRIMARY KEY, value TEXT)')
const insert = db.prepare('INSERT INTO settings (name, value) VALUES (?, ?)')
values.forEach((value, index) => insert.run(`row_${index}`, value))
db.close()
NODE
  make_settings_db() { # <db path> <row value>... : writes a real SQLite database
    local db_path="$1"; shift
    rm -f "$db_path" "$db_path-wal" "$db_path-shm" "$db_path-journal"
    node "$MD_FIX/make-settings-db.cjs" "$db_path" "$@" \
      || bad "real SQLite settings DB fixture failed"
  }
  make_settings_db "$MD_DB" "$MD_NEW" "$MD_OLD" "$MD_DELETED"
  for f in settings.db-wal settings.db-shm settings.db-journal; do
    printf '%s\n' "$MD_NEW" > "$MD_HOME/.dev-server/api/$f"
  done
  run_full_doctor_fixture() { # <home> <envfile> <pid1file>
    HOME="$1" HOME_DIR="$1" \
      SESSION_ENV_FILE="$2" \
      SETTINGS_API_STATUS_FILE="$FIX/no-settings-status.json" \
      DOCTOR_PID1_ENV_FILE="$3" \
      DOCTOR_HC_STATUS_JSON='{}' DOCTOR_HC_CORE_PID= DOCTOR_KEPLER_PID= \
      SESSION_ENV_HC_PROC_ROOT="$FIX/no-proc" \
      HC_REFRESH_LOCK_FILE="$FIX/no-lock" \
      DOCTOR_SWEEP_BUDGET=10 \
      bash "$DIR/docker/doctor.sh" 2>&1
  }
  md_out="$(run_full_doctor_fixture "$MD_HOME" "$MD_ENV" "$MD_PID1")"
  echo "$md_out" | grep -q 'OK    GH_TOKEN bridged deploy->session env file' \
    && ok "unmanaged deployed key GH_TOKEN still has a bridge verdict" \
    || bad "GH_TOKEN bridge verdict missing: $md_out"
  ! echo "$md_out" | grep -qE '(OK|MISSING|SKIP)[[:space:]]+(OPENAI_API_KEY|ANTHROPIC_API_KEY)([[:space:]]|$)' \
    && ok "changed/deleted managed provider keys have no deploy->session bridge verdict" \
    || bad "managed provider key bridge verdict appeared: $md_out"
  ! echo "$md_out" | grep -qE 'MISSING .*bridged deploy->session env file' \
    && ok "managed key change does not produce a MISSING bridge verdict" \
    || bad "MISSING bridge verdict for managed key: $md_out"
  echo "$md_out" | grep -q 'OK    no injected-key value in the home' \
    && ! echo "$md_out" | grep -q 'LEAK  injected-key value found in the home:' \
    && ok "managed key in API DB and SQLite side files does not trigger LEAK" \
    || bad "API DB files triggered LEAK: $md_out"
  ! echo "$md_out" | grep -qF -- "$MD_NEW" \
    && ! echo "$md_out" | grep -qF -- "$MD_OLD" \
    && ! echo "$md_out" | grep -qF -- "$MD_DELETED" \
    && ok "doctor output never prints a managed provider key value" \
    || bad "doctor output leaked a managed provider key value"

  printf '%s\n' "$MD_NEW" > "$MD_HOME/leaked-managed.txt"
  md_leak_out="$(run_full_doctor_fixture "$MD_HOME" "$MD_ENV" "$MD_PID1")"
  echo "$md_leak_out" | grep -q 'LEAK  injected-key value found in the home:' \
    && echo "$md_leak_out" | grep -q 'leaked-managed.txt' \
    && ok "managed key value copied elsewhere in the home still triggers LEAK" \
    || bad "managed key copy in home was not reported as LEAK: $md_leak_out"
  ! printf '%s\n' "$md_leak_out" | sed -n '/LEAK  injected-key value found in the home:/,+5p' \
      | grep -q 'settings.db' \
    && ok "LEAK report excludes the API settings DB files" \
    || bad "LEAK report named an API settings DB file: $md_leak_out"
  rm -f "$MD_HOME/leaked-managed.txt"

  make_settings_db "$MD_DB" "$MD_NEW" "$MD_GH"
  for f in settings.db-wal settings.db-shm settings.db-journal; do
    printf '%s\n' "$MD_NEW" > "$MD_HOME/.dev-server/api/$f"
  done
  md_db_unmanaged_out="$(run_full_doctor_fixture "$MD_HOME" "$MD_ENV" "$MD_PID1")"
  md_db_leak="$(printf '%s\n' "$md_db_unmanaged_out" | sed -n '/LEAK  injected-key value found in the home:/,+5p')"
  echo "$md_db_leak" | grep -qF -- "$MD_DB" \
    && ! echo "$md_db_leak" | grep -q -- '-wal' \
    && ok "unmanaged injected key in settings.db is LEAK while managed side files stay quiet" \
    || bad "unmanaged DB secret LEAK report wrong: $md_db_unmanaged_out"
  ! echo "$md_db_unmanaged_out" | grep -qF -- "$MD_GH" \
    && ok "doctor output never prints the unmanaged settings DB secret" \
    || bad "doctor output leaked the unmanaged settings DB secret"

  make_settings_db "$MD_DB" "$MD_NEW"
  printf '%s\n' "$MD_GH" > "$MD_DB-wal"
  md_wal_unmanaged_out="$(run_full_doctor_fixture "$MD_HOME" "$MD_ENV" "$MD_PID1")"
  md_wal_leak="$(printf '%s\n' "$md_wal_unmanaged_out" | sed -n '/LEAK  injected-key value found in the home:/,+5p')"
  echo "$md_wal_leak" | grep -qF -- "$MD_DB-wal" \
    && ok "unmanaged injected key in a settings DB side file is LEAK" \
    || bad "unmanaged side-file secret LEAK report wrong: $md_wal_unmanaged_out"

  UM_FIX="$FIX/unmanaged-doctor"
  UM_HOME="$UM_FIX/home"
  mkdir -p "$UM_HOME" "$UM_FIX/run"
  UM_SECRET="sk-fixture-doctor-unmanaged-9125"
  UM_ENV="$UM_FIX/run/env"
  UM_PID1="$UM_FIX/pid1.env"
  printf 'COPILOT_PROVIDER_API_KEY=%s\n' "$UM_SECRET" > "$UM_ENV"
  chmod 600 "$UM_ENV"
  printf 'DEV_ENV_PROVIDER=openai\n' > "$UM_PID1"
  printf '%s\n' "$UM_SECRET" > "$UM_HOME/leaked-unmanaged.txt"
  um_out="$(run_full_doctor_fixture "$UM_HOME" "$UM_ENV" "$UM_PID1")"
  echo "$um_out" | grep -q 'LEAK  injected-key value found in the home:' \
    && echo "$um_out" | grep -q 'leaked-unmanaged.txt' \
    && ok "unmanaged secret copied into the home still triggers LEAK" \
    || bad "unmanaged home leak missed: $um_out"
  ! echo "$um_out" | grep -qF -- "$UM_SECRET" \
    && ok "doctor output never prints the unmanaged leaked value" \
    || bad "doctor output leaked an unmanaged secret value"
else
  skip_precond "managed provider key doctor fixtures"
fi

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
exit "$fail"