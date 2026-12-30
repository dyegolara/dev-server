#!/usr/bin/env bash
# test-upgrade-hold.sh - ticket #87: the upgrade hold is renewed by progress
# through the Kepler revive and each hc row, a failed renewal is logged once
# with its reason, and a manual revive has no hold.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-upgrade-hold.XXXXXX)"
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
VOL="$FIX/vol"
CLOCK="$FIX/clock"
REAL_DOCKER="$BIN/docker.real"
REAL_DATE="$(command -v date)"
REAL_MV="$(command -v mv)"
mkdir -p "$BIN" "$SLEEP_BIN" "$FIX/fixtures" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$HC_FIX/get"

write_fake_sleep "$SLEEP_BIN/sleep" "$FIX/sleep.log"
write_fake_sudo "$BIN/sudo"
cat >"$BIN/date" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then cat '$CLOCK'; exit 0; fi
exec '$REAL_DATE' "\$@"
EOS
chmod +x "$BIN/date"
cat >"$BIN/mv" <<EOS
#!/usr/bin/env bash
if [ -f '$FIX/fail-hold-forever' ] || { [ -f '$FIX/fail-hold-count' ] && [ "\$(cat '$FIX/fail-hold-count' 2>/dev/null || echo 0)" -gt 0 ]; }; then
  case "\$*" in
    *hc-upgrade-hold*)
      echo "simulated hold write failure" >&2
      exit 1 ;;
  esac
fi
exec '$REAL_MV' "\$@"
EOS
chmod +x "$BIN/mv"

write_docker_wrapper() {
  cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
FIX='$FIX'
DIR='$DIR'
BIN='$BIN'
VOL='$FIX/vol'
REAL='$REAL_DOCKER'
advance_clock() {
  local n="\$1" now
  now="\$(cat "\$FIX/clock" 2>/dev/null || echo 0)"
  printf '%s\n' "\$((now + n))" >"\$FIX/clock"
}
record_hold_state() {
  local f="\$VOL/.dev-server/hc-upgrade-hold" exp now st
  now="\$(cat "\$FIX/clock" 2>/dev/null || echo 0)"
  st=none
  if [ -f "\$f" ] && exp="\$(cat "\$f" 2>/dev/null)"; then
    case "\$exp" in
      ''|*[!0-9]*) ;;
      *) if [ "\$exp" -gt "\$now" ]; then st=active; else st=expired; fi ;;
    esac
  fi
  printf '%s\n' "\$st" >>"\$FIX/hold-states.log"
}
run_watcher_tick() {
  printf 'tick\n' >>"\$FIX/ticks.log"
  HC_RESUME_RECORD_FILE="\$VOL/.dev-server/hc-resume-record.json" \\
  HC_UPGRADE_HOLD_FILE="\$VOL/.dev-server/hc-upgrade-hold" \\
  HC_UPGRADE_HOLD_TTL="\${HC_UPGRADE_HOLD_TTL:-1800}" \\
  HC_RESUME_HC="\$BIN/hc" HC_RESUME_HOME="\$FIX" HC_RESUME_CORE_RUNNING=1 \\
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="\$FIX/hc-refresh-v2.lock" \\
  HC_RESUME_REFRESH_LOCK_LIB="\$DIR/docker/hc-refresh-lock.sh" \\
  HC_RESUME_WATCHER_LIB="\$DIR/docker/hc-resume-record.sh" \\
    bash "\$DIR/docker/hc-resume-watcher.sh" --once >>"\$FIX/watcher-tick.log" 2>&1 || true
}
args="\$*"
case "\$args" in
  *"/config/.dev-server/hc-upgrade-hold"*)
    if [ -f "\$FIX/fail-hold-forever" ]; then
      echo "simulated hold write failure" >&2
      exit 1
    fi
    if [ -f "\$FIX/fail-hold-count" ]; then
      n="\$(cat "\$FIX/fail-hold-count" 2>/dev/null || echo 0)"
      if [ "\$n" -gt 0 ]; then
        printf '%s\n' "\$((n - 1))" >"\$FIX/fail-hold-count"
        echo "simulated hold write failure" >&2
        exit 1
      fi
    fi
    echo "unexpected hold write through docker" >&2
    exit 1 ;;
esac
if [ -f "\$FIX/fixtures/fail-hold-at-revive-pgrep" ]; then
  case "\$args" in
    *"pgrep -f kepler-server/server/index.js"*)
      rm -f "\$FIX/fixtures/fail-hold-at-revive-pgrep"
      printf '%s\n' 3 >"\$FIX/fail-hold-count" ;;
  esac
fi
case "\$args" in
  *"/agent/reconnect"*)
    printf 'step\n' >>"\$FIX/reconnect-steps.log"
    n=1
    case "\$args" in
      *"for id in"*) [ -f "\$FIX/reconnect-many" ] && n="\$(cat "\$FIX/reconnect-many")" ;;
    esac
    i=0
    while [ "\$i" -lt "\$n" ]; do
      if [ -f "\$FIX/advance-reconnect" ]; then advance_clock "\$(cat "\$FIX/advance-reconnect")"; fi
      if [ -f "\$FIX/hold-state-on-reconnect" ]; then record_hold_state; fi
      if [ -f "\$FIX/tick-on-reconnect" ]; then run_watcher_tick; fi
      i=\$((i + 1))
    done ;;
  *" hc run --help "*)
    ;;
  *" hc run "*)
    if [ -f "\$FIX/advance-hc-run" ]; then advance_clock "\$(cat "\$FIX/advance-hc-run")"; fi
    if [ -f "\$FIX/hold-state-on-hc-run" ]; then record_hold_state; fi
    if [ -f "\$FIX/tick-on-hc-run" ]; then run_watcher_tick; fi ;;
esac
exec "\$REAL" "\$@"
EOF
  chmod +x "$BIN/docker"
}

reset_fixtures() {
  rm -rf "$HC_FIX" "$VOL" "$FIX/bk" "$FIX/inst" "$FIX/fixtures" \
    "$FIX/sleep.log" "$FIX/docker.log" "$FIX/top.txt" "$FIX/clock" \
    "$FIX/ticks.log" "$FIX/watcher-tick.log" "$FIX/reconnect-steps.log" \
    "$FIX/hold-states.log" "$FIX/fail-hold-forever" "$FIX/fail-hold-count" \
    "$FIX/advance-reconnect" "$FIX/reconnect-many" "$FIX/tick-on-reconnect" \
    "$FIX/hold-state-on-reconnect" "$FIX/advance-hc-run" "$FIX/hold-state-on-hc-run" \
    "$FIX/tick-on-hc-run" "$FIX/manual-bk"
  mkdir -p "$HC_FIX/get" "$VOL" "$FIX/bk" "$FIX/inst" "$FIX/fixtures"
  printf '%s\n' 1000000 >"$CLOCK"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  write_fake_docker "$REAL_DOCKER" "$FIX" \
    log="$FIX/docker.log" top="$FIX/top.txt" version=1.18.10 uid=2100 gid=2101 \
    started_at=2020-01-01T00:00:00Z inspect_id=fakeid readlink=/wt
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
  : >"$FIX/sleep.log"
  : >"$FIX/docker.log"
  : >"$FIX/ticks.log"
  : >"$FIX/watcher-tick.log"
  : >"$FIX/reconnect-steps.log"
  : >"$FIX/hold-states.log"
}
write_docker_wrapper

term_json() {
  local addr="$1" name="$2" cwd="$3" argv="$4" labels="$5"
  jq -nc --arg a "$addr" --arg n "$name" --arg c "$cwd" \
    --argjson v "$argv" --argjson l "$labels" \
    '($v[0] | split("/") | last) as $prog |
     {address:$a, cwd:$c, name:(if $n == "-" or $n == "" then null else $n end),
      labels:$l, status:{state:"idle"},
      foreground:{name:$prog, cwd:$c, argv:$v}}'
}

add_live_term() {
  local addr="$1"
  term_json "$@" >"$HC_FIX/get/$addr.json"
  if [ -f "$HC_FIX/ls.json" ]; then
    jq --arg a "$addr" '.terminals += [{address:$a}]' "$HC_FIX/ls.json" \
      >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
  else
    jq -n --arg a "$addr" '{terminals:[{address:$a}]}' >"$HC_FIX/ls.json"
  fi
}

record_row() {
  local addr="$1" sid="$2" cwd="$3" labels="$4"
  jq -nc --arg a "$addr" --arg s "$sid" --arg c "$cwd" --argjson l "$labels" \
    '{address:$a,agent:"claude",session_id:$s,cwd:$c,
      argv:["claude","--resume",$s],labels:$l}'
}

seed_record() {
  local rows='[]' row
  for row in "$@"; do
    rows="$(jq -c --argjson r "$row" '. + [$r]' <<<"$rows")"
  done
  mkdir -p "$VOL/.dev-server"
  jq -nc --argjson rows "$rows" '{rows:$rows}' >"$VOL/.dev-server/hc-resume-record.json"
}

write_kepler_sessions() {
  python3 - "$FIX/fixtures/kepler-sessions.json" "$@" <<'PY'
import json, sys
path = sys.argv[1]
rows = []
for i, sid in enumerate(sys.argv[2:], start=41):
    rows.append({"id": sid, "adapterId": "grok", "state": "idle", "label": "",
                 "process": {"pid": i}})
with open(path, "w", encoding="utf-8") as f:
    json.dump(rows, f)
PY
}

write_clear_deploy() {
  cat >"$1" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
  chmod +x "$1"
}

run_upgrade() {
  local deploy="$1"; shift
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u UPGRADE_HOST_PROC -u DEVSERVER_ACK_UNREVIVABLE \
    -u UPGRADE_HOLD_FILE -u UPGRADE_HOLD_CONTAINER -u UPGRADE_HOLD_WARN_FILE \
    -u UPGRADE_HOLD_RENEW_WARNED \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_SKIP_RUNTIME_LIMITS=1 UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_STAMP=teststamp REPO="$DIR" \
    HC_UPGRADE_HOLD_TTL="${TTL:-1800}" \
    UPGRADE_DEPLOY_CMD="$deploy" PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

run_manual_revive() {
  local bk="$1"
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u UPGRADE_HOST_PROC -u DEVSERVER_ACK_UNREVIVABLE \
    -u UPGRADE_HOLD_FILE -u UPGRADE_HOLD_CONTAINER -u UPGRADE_HOLD_WARN_FILE \
    -u UPGRADE_HOLD_RENEW_WARNED \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_HOST_PROC="$FIX/proc" \
    HC_UPGRADE_HOLD_FILE="$VOL/.dev-server/hc-upgrade-hold" \
    DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/revive-sessions.sh" dev-box dev "$bk/live-sessions.csv" "$bk"
}

echo "== hold renewed before each Kepler reconnect; watcher ticks launch nothing =="
reset_fixtures
touch "$FIX/fixtures/kepler-running"
write_kepler_sessions sess1 sess2 sess3 sess4
seed_record "$(record_row t-old sess-stale /config/wt '{"herdr.space":"spS","herdr.tab":"tbS"}')"
printf '%s\n' 100 >"$FIX/advance-reconnect"
printf '%s\n' 4 >"$FIX/reconnect-many"
touch "$FIX/tick-on-reconnect" "$FIX/hold-state-on-reconnect"
write_clear_deploy "$FIX/deploy-clear.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
steps="$(wc -l <"$FIX/reconnect-steps.log" | tr -d ' ')"
ticks="$(wc -l <"$FIX/ticks.log" | tr -d ' ')"
states="$(cat "$FIX/hold-states.log")"
runs="$(wc -l <"$HC_FIX/run.log" | tr -d ' ')"
[ "$rc" -eq 0 ] && [ "$steps" -eq 4 ] && [ "$ticks" -eq 4 ] \
  && [ "$states" = $'active\nactive\nactive\nactive' ] && [ "$runs" -eq 0 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold renewed before each Kepler reconnect; watcher ticks during reconnects launch nothing" \
  || bad "kepler reconnect rc=$rc steps=$steps ticks=$ticks states=$(printf '%s' "$states" | tr '\n' ',') runs=$runs hold_left=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "== no renewal by heartbeat: a single step lasting longer than the TTL expires the hold =="
reset_fixtures
add_live_term t1 - /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
printf '%s\n' 400 >"$FIX/advance-hc-run"
touch "$FIX/hold-state-on-hc-run"
write_clear_deploy "$FIX/deploy-clear.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
state="$(tr '\n' ',' <"$FIX/hold-states.log")"
[ "$rc" -eq 0 ] && [ "$state" = expired, ] \
  && ok "one step lasting longer than the TTL finds the hold expired during that step" \
  || bad "heartbeat rc=$rc state=$state out=$(printf '%s\n' "$out" | tail -5 | tr '\n' '|')"

echo "== failed renewal logs once with reason across several hc rows and keeps the exit code =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t2 two /config/wt '["claude","--resume","s2"]' '{"herdr.space":"spA","herdr.tab":"tbB"}'
add_live_term t3 three /config/wt '["claude","--resume","s3"]' '{"herdr.space":"spA","herdr.tab":"tbC"}'
cat >"$FIX/deploy-fail-hold.sh" <<EOS
#!/usr/bin/env bash
rm -f "$VOL/.dev-server/hc-upgrade-hold"
mkdir -p "$VOL/.dev-server/hc-upgrade-hold"
touch "$FIX/fail-hold-forever"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-fail-hold.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-fail-hold.sh" .env.fake dev-box dev 2>&1)" || rc=$?
lines="$(printf '%s\n' "$out" | grep -c 'upgrade hold renewal failed' || true)"
fails="$(grep -c 'simulated hold write failure' <<<"$out" || true)"
live="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$lines" -eq 1 ] && [ "$fails" -eq 1 ] && [ "$live" -eq 3 ] \
  && [ ! -s "$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl" ] \
  && ok "failed renewal over several hc rows logs one line with the reason, launches all rows, exit 0" \
  || bad "failed renewal rc=$rc lines=$lines fails=$fails live=$live out=$(printf '%s\n' "$out" | grep -E 'hold|rc=' | tail -5 | tr '\n' '|')"

reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t2 two /config/wt '["claude","--resume","s2"]' '{"herdr.space":"spA","herdr.tab":"tbB"}'
touch "$HC_FIX/block_run"
cat >"$FIX/deploy-fail-hold.sh" <<EOS
#!/usr/bin/env bash
rm -f "$VOL/.dev-server/hc-upgrade-hold"
mkdir -p "$VOL/.dev-server/hc-upgrade-hold"
touch "$FIX/fail-hold-forever"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-fail-hold.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-fail-hold.sh" .env.fake dev-box dev 2>&1)" || rc=$?
lines="$(printf '%s\n' "$out" | grep -c 'upgrade hold renewal failed' || true)"
[ "$rc" -eq 40 ] && [ "$lines" -eq 1 ] \
  && ok "failed renewal leaves a failing run exit 40 and logs once" \
  || bad "failed renewal 40 rc=$rc lines=$lines out=$(printf '%s\n' "$out" | tail -5 | tr '\n' '|')"

echo "== failed renewal inside the Kepler revive reaches the upgrade log, revived N/M stays last =="
reset_fixtures
touch "$FIX/fixtures/kepler-running"
write_kepler_sessions sess1 sess2 sess3
cat >"$FIX/deploy-fail-revive.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
touch "$FIX/fixtures/fail-hold-at-revive-pgrep"
exit 0
EOS
chmod +x "$FIX/deploy-fail-revive.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-fail-revive.sh" .env.fake dev-box dev 2>&1)" || rc=$?
revive_log="$FIX/bk/dev-box-preupgrade-teststamp/revive.log"
revive_fail_lines="$(grep -c 'upgrade hold renewal failed' "$revive_log" 2>/dev/null || true)"
out_fail_lines="$(printf '%s\n' "$out" | grep -c 'upgrade hold renewal failed' || true)"
last_revive="$(tail -n 1 "$revive_log" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$revive_fail_lines" -eq 1 ] && [ "$out_fail_lines" -eq 1 ] \
  && [ "$last_revive" = "revived 3/3" ] \
  && grep -q 'simulated hold write failure' "$revive_log" \
  && ok "renewal failure in Kepler revive logs once in upgrade log with reason; last revive line is revived 3/3" \
  || bad "kepler renewal failure rc=$rc revive_lines=$revive_fail_lines out_lines=$out_fail_lines last=[$last_revive] revive_log=$(tr '\n' '|' <"$revive_log" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== several hc terminals: short TTL, watcher ticks between launches, no duplicate =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
add_live_term t2 - /config/wt '["claude","--resume","s2"]' "$labels"
add_live_term t3 - /config/wt '["claude","--resume","s3"]' "$labels"
add_live_term t4 - /config/wt '["claude","--resume","s4"]' "$labels"
seed_record \
  "$(record_row t1 s1 /config/wt "$labels")" \
  "$(record_row t2 s2 /config/wt "$labels")" \
  "$(record_row t3 s3 /config/wt "$labels")" \
  "$(record_row t4 s4 /config/wt "$labels")"
printf '%s\n' 100 >"$FIX/advance-hc-run"
touch "$FIX/tick-on-hc-run" "$FIX/hold-state-on-hc-run"
write_clear_deploy "$FIX/deploy-clear.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
snap_n="$(jq '.agents | length' "$bk/agents.json" 2>/dev/null)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
runs="$(wc -l <"$HC_FIX/run.log" | tr -d ' ')"
ticks="$(wc -l <"$FIX/ticks.log" | tr -d ' ')"
states="$(cat "$FIX/hold-states.log")"
[ "$rc" -eq 0 ] && [ "$snap_n" -eq 4 ] && [ "$live_n" -eq 4 ] && [ "$runs" -eq 4 ] \
  && [ "$ticks" -eq 4 ] && [ "$states" = $'active\nactive\nactive\nactive' ] \
  && [ ! -s "$bk/revive-errors.jsonl" ] \
  && ok "three-plus hc terminals revive over a short TTL with watcher ticks between launches and no duplicate" \
  || bad "hc rows rc=$rc snap=$snap_n live=$live_n runs=$runs ticks=$ticks states=$(printf '%s' "$states" | tr '\n' ',') errors=$(tr '\n' '|' <"$bk/revive-errors.jsonl" 2>/dev/null) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== manual revive has no hold: creates none, renews none, logs nothing about the hold =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
touch "$FIX/fixtures/kepler-running"
write_kepler_sessions sess1
touch "$FIX/fail-hold-forever"
mkdir -p "$FIX/manual-bk"
jq -n '{container:"dev-box",agents:[{
  address:"t1",source:"hc",mode:"tui",name:"work",cwd:"/config/wt",
  argv:["claude","--resume","s1"],resume_id:"s1",
  labels:{"herdr.space":"spA","herdr.tab":"tbA"}}]}' >"$FIX/manual-bk/agents.json"
printf 'id,adapter,state,label\nsess1,grok,idle,\n' >"$FIX/manual-bk/live-sessions.csv"
rc=0
out="$(run_manual_revive "$FIX/manual-bk" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ! printf '%s\n' "$out" | grep -qi 'hold' \
  && ! grep -q 'hc-upgrade-hold' "$FIX/docker.log" 2>/dev/null \
  && printf '%s\n' "$out" | grep -q 'revived 1/1' \
  && ok "manual revive leaves no hold file and says nothing about a hold" \
  || bad "manual revive rc=$rc hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
