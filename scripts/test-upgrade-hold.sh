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
REAL_CAT="$(command -v cat)"
REAL_BASH="$(command -v bash)"
REAL_PYTHON3="$(command -v python3)"
mkdir -p "$BIN" "$SLEEP_BIN" "$FIX/fixtures" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$HC_FIX/get"

cat >"$SLEEP_BIN/sleep" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$FIX/sleep.log"
if [ -f "$FIX/on-sleep.sh" ]; then bash "$FIX/on-sleep.sh" "\$@"; fi
exit 0
EOS
chmod +x "$SLEEP_BIN/sleep"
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
case "\$*" in
  *hc-upgrade-hold*) printf 'write\n' >>"$FIX/hold-action-seq.log" ;;
esac
exec '$REAL_MV' "\$@"
EOS
chmod +x "$BIN/mv"
cat >"$BIN/cat" <<EOS
#!$REAL_BASH
for a in "\$@"; do
  case "\$a" in */hc-upgrade-hold) printf 'read\n' >>"$FIX/hold-action-seq.log" ;; esac
done
exec '$REAL_CAT' "\$@"
EOS
chmod +x "$BIN/cat"
cat >"$BIN/bash" <<EOS
#!$REAL_BASH
case "\${1:-}" in
  */upgrade-hold-action.*)
    printf 'action %s\n' "\${2:-}" >>"$FIX/hold-action-seq.log" ;;
esac
exec '$REAL_BASH' "\$@"
EOS
chmod +x "$BIN/bash"

write_docker_wrapper() {
  cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
FIX='$FIX'
DIR='$DIR'
BIN='$BIN'
VOL='$FIX/vol'
HC_FIX='$HC_FIX'
REAL='$REAL_DOCKER'
advance_clock() {
  local n="\$1" now
  now="\$(cat "\$FIX/clock" 2>/dev/null || echo 0)"
  printf '%s\n' "\$((now + n))" >"\$FIX/clock"
}
record_hold_state() {
  local f="\$VOL/.dev-server/hc-upgrade-hold" line exp owner now st
  now="\$(cat "\$FIX/clock" 2>/dev/null || echo 0)"
  st=none
  if [ -f "\$f" ] && line="\$(cat "\$f" 2>/dev/null)"; then
    read -r exp owner <<<"\$line"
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
  HC_RESUME_HC="\$BIN/hc" HC_RESUME_HOME="\$FIX" HC_RESUME_CORE_RUNNING=1 \\
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="\$FIX/hc-refresh-v2.lock" \\
  HC_RESUME_REFRESH_LOCK_LIB="\$DIR/docker/hc-refresh-lock.sh" \\
  HC_RESUME_WATCHER_LIB="\$DIR/docker/hc-resume-record.sh" \\
    bash "\$DIR/docker/hc-resume-watcher.sh" --once --hold-file "\$VOL/.dev-server/hc-upgrade-hold" >>"\$FIX/watcher-tick.log" 2>&1 || true
}
save_after_watcher() {
  [ -f "\$FIX/after-watcher-save" ] || return 0
  if [ -f "\$VOL/.dev-server/hc-resume-record.json" ]; then
    cksum <"\$VOL/.dev-server/hc-resume-record.json" >"\$FIX/record-after-watcher"
  else
    printf 'missing\n' >"\$FIX/record-after-watcher"
  fi
  if [ -f "\$HC_FIX/docs/herdr-app.json" ]; then
    cksum <"\$HC_FIX/docs/herdr-app.json" >"\$FIX/docs-after-watcher"
  else
    printf 'missing\n' >"\$FIX/docs-after-watcher"
  fi
  if [ -f "\$FIX/reset-calls-after-watcher" ]; then : >"\$HC_FIX/calls.log"; fi
}
reconnect_session() {
  local sid="\$1"
  [ -n "\$sid" ] || return 0
  [ -f "\$FIX/fixtures/kepler-sessions.json" ] || return 0
  jq --arg sid "\$sid" 'map(if (.id|tostring) == \$sid then .process = {pid: 9000} else . end)' \\
    "\$FIX/fixtures/kepler-sessions.json" >"\$FIX/fixtures/kepler-sessions.json.tmp" \\
    && mv "\$FIX/fixtures/kepler-sessions.json.tmp" "\$FIX/fixtures/kepler-sessions.json" || true
}
args="\$*"
if [ -f "\$FIX/bad-mounts" ]; then
  case "\$args" in
    inspect*Mounts*) printf '%s\n' "\$FIX/no-host-vol"; exit 0 ;;
  esac
fi
case "\$args" in
  *" hc ls --json"*)
    if [ -f "\$FIX/advance-clock-on-hc-ls" ]; then
      advance_clock "\$(cat "\$FIX/advance-clock-on-hc-ls")"
    fi
    if [ -f "\$FIX/tick-after-hc-ls-on" ]; then
      lcount=0
      [ -f "\$FIX/hc-ls-wrap-count" ] && lcount="\$(cat "\$FIX/hc-ls-wrap-count")"
      lcount=\$((lcount + 1))
      printf '%s\n' "\$lcount" >"\$FIX/hc-ls-wrap-count"
      read -r lwant ldelta <"\$FIX/tick-after-hc-ls-on"
      if [ "\$lcount" -eq "\$lwant" ]; then
        rm -f "\$FIX/tick-after-hc-ls-on"
        advance_clock "\$ldelta"
        "\$REAL" "\$@"
        rrc=\$?
        run_watcher_tick
        exit \$rrc
      fi
    fi ;;
  *"agent/sessions"*)
    if [ -f "\$FIX/advance-clock-on-final-kepler" ]; then
      advance_clock "\$(cat "\$FIX/advance-clock-on-final-kepler")"
      rm -f "\$FIX/advance-clock-on-final-kepler"
    fi ;;
esac
case "\$args" in
  *"/config/.dev-server/hc-upgrade-hold"*)
    case "\$args" in
      *"bash -s --"*)
        action_args=()
        for a in "\$@"; do
          if [ "\$a" = "/config/.dev-server/hc-upgrade-hold" ]; then
            action_args+=("\$VOL/.dev-server/hc-upgrade-hold")
          else
            action_args+=("\$a")
          fi
        done
        set -- "\${action_args[@]}"
        printf 'exec-action %s\n' "\$args" >>"\$FIX/hold-exec.log"
        ;;
      *)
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
    esac ;;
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
    rcount=0
    [ -f "\$FIX/reconnect-wrap-count" ] && rcount="\$(cat "\$FIX/reconnect-wrap-count")"
    rcount=\$((rcount + 1))
    printf '%s\n' "\$rcount" >"\$FIX/reconnect-wrap-count"
    if [ -f "\$FIX/advance-reconnect-on" ]; then
      read -r rwant rdelta <"\$FIX/advance-reconnect-on"
      if [ "\$rcount" -eq "\$rwant" ]; then
        advance_clock "\$rdelta"
        rm -f "\$FIX/advance-reconnect-on"
      fi
    fi
    sid=""
    for a in "\$@"; do sid="\$a"; done
    i=0
    while [ "\$i" -lt "\$n" ]; do
      if [ -f "\$FIX/advance-reconnect" ]; then advance_clock "\$(cat "\$FIX/advance-reconnect")"; fi
      if [ -f "\$FIX/advance-reconnect-once" ]; then
        advance_clock "\$(cat "\$FIX/advance-reconnect-once")"
        rm -f "\$FIX/advance-reconnect-once"
      fi
      if [ -f "\$FIX/hold-state-on-reconnect" ]; then record_hold_state; fi
      if [ -f "\$FIX/tick-on-reconnect" ]; then run_watcher_tick; fi
      reconnect_session "\$sid"
      i=\$((i + 1))
    done ;;
  *" hc run --help "*)
    ;;
  *" hc run "*)
    hcount=0
    [ -f "\$FIX/hc-run-wrap-count" ] && hcount="\$(cat "\$FIX/hc-run-wrap-count")"
    hcount=\$((hcount + 1))
    printf '%s\n' "\$hcount" >"\$FIX/hc-run-wrap-count"
    if [ -f "\$FIX/advance-hc-run" ]; then advance_clock "\$(cat "\$FIX/advance-hc-run")"; fi
    if [ -f "\$FIX/advance-hc-run-on" ]; then
      read -r hwant hdelta <"\$FIX/advance-hc-run-on"
      if [ "\$hcount" -eq "\$hwant" ]; then
        advance_clock "\$hdelta"
        rm -f "\$FIX/advance-hc-run-on"
      fi
    fi
    if [ -f "\$FIX/advance-hc-run-once" ]; then
      advance_clock "\$(cat "\$FIX/advance-hc-run-once")"
      rm -f "\$FIX/advance-hc-run-once"
    fi
    if [ -f "\$FIX/hold-state-on-hc-run" ]; then record_hold_state; fi
    if [ -f "\$FIX/tick-on-hc-run" ]; then run_watcher_tick; fi
    if [ -f "\$FIX/tick-after-hc-run-on" ]; then
      read -r twant <"\$FIX/tick-after-hc-run-on"
      if [ "\$hcount" -eq "\$twant" ]; then
        "\$REAL" "\$@"
        rrc=\$?
        run_watcher_tick
        save_after_watcher
        exit \$rrc
      fi
    fi
    if [ -f "\$FIX/tick-after-hc-run-once" ]; then
      rm -f "\$FIX/tick-after-hc-run-once"
      "\$REAL" "\$@"
      rrc=\$?
      run_watcher_tick
      save_after_watcher
      exit \$rrc
    fi ;;
  *"--adopt-login-path"*)
    printf 'start\n' >>"\$FIX/kepler-start.log" ;;
esac
exec "\$REAL" "\$@"
EOF
  chmod +x "$BIN/docker"
}

reset_fixtures() {
  [ -d "$FIX/no-host-vol" ] && chmod 700 "$FIX/no-host-vol" 2>/dev/null || true
  rm -rf "$HC_FIX" "$VOL" "$FIX/bk" "$FIX/inst" "$FIX/fixtures" \
    "$FIX/sleep.log" "$FIX/docker.log" "$FIX/top.txt" "$FIX/clock" \
    "$FIX/ticks.log" "$FIX/watcher-tick.log" "$FIX/reconnect-steps.log" \
    "$FIX/hold-states.log" "$FIX/fail-hold-forever" "$FIX/fail-hold-count" \
    "$FIX/advance-reconnect" "$FIX/reconnect-many" "$FIX/tick-on-reconnect" \
    "$FIX/hold-state-on-reconnect" "$FIX/advance-hc-run" "$FIX/hold-state-on-hc-run" \
    "$FIX/tick-on-hc-run" "$FIX/manual-bk" "$FIX/hold-exec.log" \
    "$FIX/kepler-start.log" "$FIX/advance-reconnect-once" \
    "$FIX/advance-hc-run-once" "$FIX/tick-after-hc-run-once" \
    "$FIX/after-watcher-save" "$FIX/reset-calls-after-watcher" \
    "$FIX/record-after-watcher" "$FIX/docs-after-watcher" "$FIX/hold-at-recreate" \
    "$FIX/deploy.seen" "$FIX/hold-seen" "$FIX/deploy-owner" "$FIX/race-hold" \
    "$FIX/stop-deploy" "$FIX/no-host-vol" "$FIX/advance-reconnect-on" \
    "$FIX/advance-hc-run-on" "$FIX/tick-after-hc-run-on" \
    "$FIX/reconnect-wrap-count" "$FIX/hc-run-wrap-count" "$FIX/hold-before-deploy" \
    "$FIX/on-sleep.sh" "$FIX/bad-mounts" "$FIX/advance-clock-on-hc-ls" \
    "$FIX/advance-clock-on-final-kepler" "$FIX/tick-after-hc-ls-on" \
    "$FIX/hc-ls-wrap-count" "$FIX/on-fallback-builder.sh" \
    "$FIX/hold-at-hc-run" "$FIX/hold-action-seq.log"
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
  : >"$FIX/deploy.seen"
  : >"$FIX/hold-exec.log"
  : >"$FIX/kepler-start.log"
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

run_watcher_once() {
  PATH="$BIN:$PATH" \
  HC_RESUME_RECORD_FILE="$VOL/.dev-server/hc-resume-record.json" \
  HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \
    bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$VOL/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1 || true
}

write_hold() {
  local expiry="$1" owner="$2"
  mkdir -p "$VOL/.dev-server"
  printf '%s %s\n' "$expiry" "$owner" >"$VOL/.dev-server/hc-upgrade-hold"
}

write_hold_expired() {
  write_hold "$(( $(clock_now) - 10 ))" "$1"
}

clock_now() {
  cat "$CLOCK" 2>/dev/null || echo 0
}

advance_clock() {
  local n="$1"
  printf '%s\n' "$(( $(clock_now) + n ))" >"$CLOCK"
}

hold_owner() {
  local line owner
  line="$(cat "$VOL/.dev-server/hc-upgrade-hold" 2>/dev/null)" || return 1
  read -r _ owner <<<"$line"
  printf '%s\n' "$owner"
}

write_kepler_sessions_upcoming() {
  python3 - "$FIX/fixtures/kepler-sessions.json" "$@" <<'PY'
import json, sys
path = sys.argv[1]
rows = []
for sid in sys.argv[2:]:
    rows.append({"id": sid, "adapterId": "grok", "state": "idle", "label": ""})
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
  local -a hold_env=()
  [ -z "${RUN_HOLD_FILE:-}" ] || hold_env=(UPGRADE_HOLD_FILE="$RUN_HOLD_FILE")
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u UPGRADE_HOST_PROC -u DEVSERVER_ACK_UNREVIVABLE \
    -u UPGRADE_HOLD_FILE -u UPGRADE_HOLD_CONTAINER -u UPGRADE_HOLD_WARN_FILE \
    -u UPGRADE_HOLD_LOST_FILE -u UPGRADE_HOLD_LOST -u UPGRADE_HOLD_OWNER \
    -u UPGRADE_HOLD_RENEW_WARNED "${hold_env[@]}" \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_SKIP_RUNTIME_LIMITS=1 UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_STAMP=teststamp REPO="$DIR" \
    UPGRADE_HOLD_TTL="${TTL:-1800}" \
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
  && ! printf '%s\n' "$out" | grep -Eiq 'upgrade hold|hc-upgrade-hold' \
  && ! grep -q 'hc-upgrade-hold' "$FIX/docker.log" 2>/dev/null \
  && printf '%s\n' "$out" | grep -q 'revived 1/1' \
  && ok "manual revive leaves no hold file and says nothing about a hold" \
  || bad "manual revive rc=$rc hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"


echo "== watcher stands aside under a valid owner and logs a line without a valid owner as unreadable =="
reset_fixtures
seed_record "$(record_row t-dead sess-hold /config/wt '{"herdr.space":"spH","herdr.tab":"tbH"}')"
write_hold "$(( $(clock_now) + 600 ))" owner-valid
run_watcher_once
calls_n="$(grep -c . "$HC_FIX/calls.log" || true)"
warn_n="$(grep -c 'ignoring upgrade hold' "$FIX/watcher-tick.log" || true)"
[ "$calls_n" -eq 0 ] && [ "$warn_n" -eq 0 ] \
  && ok "watcher stands aside under a valid hold with owner" \
  || bad "valid owner watcher calls=$calls_n warns=$warn_n log=$(tr '\n' '|' <"$FIX/watcher-tick.log")"
printf '%s\n' "$(( $(clock_now) + 600 ))" >"$VOL/.dev-server/hc-upgrade-hold"
seed_record "$(record_row t-dead sess-hold /config/wt '{"herdr.space":"spH","herdr.tab":"tbH"}')"
: >"$FIX/watcher-tick.log"
: >"$HC_FIX/calls.log"
: >"$HC_FIX/run.log"
run_watcher_once
log_n="$(grep -c 'hc-resume-watcher: ignoring upgrade hold: unreadable' "$FIX/watcher-tick.log" || true)"
run_n="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
[ "$log_n" -eq 1 ] && [ "$run_n" -eq 1 ] \
  && ok "watcher logs a hold line without a valid owner as unreadable and works" \
  || bad "invalid owner watcher log_n=$log_n run_n=$run_n log=$(tr '\n' '|' <"$FIX/watcher-tick.log") calls=$(tr '\n' '|' <"$HC_FIX/calls.log")"

run_lost_launch_case() {
  local mode="$1" want_rc="$2" rc labels rec_labels out loss_n wait_sleeps
  local run_n live_n runs dup_argv record_ok docs_ok post_calls
  reset_fixtures
  if [ "$mode" = label ]; then
    labels='{"herdr.space":"spA","herdr.tab":"tbA","title":"keep"}'
    rec_labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
  else
    labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
    rec_labels="$labels"
  fi
  add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
  add_live_term t2 - /config/wt '["claude","--resume","s2"]' "$labels"
  add_live_term t3 - /config/wt '["claude","--resume","s3"]' "$labels"
  if [ "$mode" = missing ]; then
    add_live_term t4 - /config/wt '["claude","--resume","s4"]' "$rec_labels"
  fi
  seed_record \
    "$(record_row t1 s1 /config/wt "$rec_labels")" \
    "$(record_row t2 s2 /config/wt "$rec_labels")" \
    "$(record_row t3 s3 /config/wt "$rec_labels")"
  printf '2 300\n' >"$FIX/advance-hc-run-on"
  printf '2\n' >"$FIX/tick-after-hc-run-on"
  touch "$FIX/after-watcher-save" "$FIX/reset-calls-after-watcher"
  write_clear_deploy "$FIX/deploy-clear.sh"
  rc=0
  out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=10 run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
  loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
  wait_sleeps="$(grep -c '^5$' "$FIX/sleep.log" || true)"
  runs="$(grep -c . "$HC_FIX/run.log" 2>/dev/null || true)"
  live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
  post_calls="$(cat "$HC_FIX/calls.log" 2>/dev/null || true)"
  dup_argv="$(
    for a in $(jq -r '.terminals[].address' "$HC_FIX/ls.json" 2>/dev/null); do
      jq -r '.foreground.argv | join(" ")' "$HC_FIX/get/$a.json" 2>/dev/null
    done | sort | uniq -d
  )"
  record_ok=1
  if [ -f "$VOL/.dev-server/hc-resume-record.json" ]; then
    [ "$(cksum <"$VOL/.dev-server/hc-resume-record.json")" = "$(cat "$FIX/record-after-watcher" 2>/dev/null)" ] || record_ok=0
  else
    [ "$(cat "$FIX/record-after-watcher" 2>/dev/null)" = missing ] || record_ok=0
  fi
  docs_ok=1
  if [ -f "$HC_FIX/docs/herdr-app.json" ]; then
    [ "$(cksum <"$HC_FIX/docs/herdr-app.json")" = "$(cat "$FIX/docs-after-watcher" 2>/dev/null)" ] || docs_ok=0
  else
    [ "$(cat "$FIX/docs-after-watcher" 2>/dev/null)" = missing ] || docs_ok=0
  fi
  [ "$rc" -eq "$want_rc" ] && [ "$loss_n" -eq 1 ] \
    && ! printf '%s\n' "$post_calls" | grep -Eq '^(run |label |connect)' \
    && [ "$record_ok" -eq 1 ] && [ "$docs_ok" -eq 1 ] \
    && [ "$runs" -eq 3 ] && [ "$live_n" -eq 3 ] && [ -z "$dup_argv" ] \
    && ok "hold lost during an hc launch ($mode): rc=$want_rc, loss logged once, no later launch or watcher write" \
    || bad "lost launch $mode rc=$rc want=$want_rc loss=$loss_n runs=$runs live=$live_n dup=[$dup_argv] record_ok=$record_ok docs_ok=$docs_ok post_calls=$(printf '%s' "$post_calls" | tr '\n' '|') wake=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"
  [ "$wait_sleeps" -eq "$([ "$mode" = missing ] && echo 2 || echo 1)" ] \
    && ok "wait after lost hold ($mode): sleeps=$wait_sleeps" \
    || bad "wait after lost hold $mode sleeps=$wait_sleeps sleep_log=$(tr '\n' '|' <"$FIX/sleep.log")"
}

echo "== hold expires during one hc launch: watcher relaunches the rest, script stops, three verdicts =="
run_lost_launch_case normal 0
run_lost_launch_case missing 40
run_lost_launch_case label 41

echo "== hold expires during the adoption live read before hc run: watcher relaunches once, script launches nothing =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
seed_record "$(record_row t1 s1 /config/wt "$labels")"
# The 5th hc ls after deploy is the adoption live read of the rest row.
cat >"$FIX/deploy-adopt-race.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
rm -f "$FIX/hc-ls-wrap-count"
printf '5 300\n' >"$FIX/tick-after-hc-ls-on"
exit 0
EOS
chmod +x "$FIX/deploy-adopt-race.sh"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-adopt-race.sh" .env.fake dev-box dev 2>&1)" || rc=$?
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
wrap_runs="$(cat "$FIX/hc-run-wrap-count" 2>/dev/null || echo 0)"
runs="$(grep -c . "$HC_FIX/run.log" 2>/dev/null || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
ticks="$(grep -c . "$FIX/ticks.log" 2>/dev/null || true)"
ls_count="$(cat "$FIX/hc-ls-wrap-count" 2>/dev/null || echo 0)"
dup_argv="$(
  for a in $(jq -r '.terminals[].address' "$HC_FIX/ls.json" 2>/dev/null); do
    jq -r '.foreground.argv | join(" ")' "$HC_FIX/get/$a.json" 2>/dev/null
  done | sort | uniq -d
)"
[ "$rc" -eq 0 ] && [ "$loss_n" -eq 1 ] && [ "$wrap_runs" -eq 0 ] \
  && [ "$runs" -eq 1 ] && [ "$live_n" -eq 1 ] && [ "$ticks" -eq 1 ] \
  && [ "$ls_count" -eq 5 ] && [ -z "$dup_argv" ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold expires during the adoption live read: watcher relaunches once, script does not launch the row" \
  || bad "adoption race rc=$rc loss=$loss_n wrap_runs=$wrap_runs runs=$runs live=$live_n ticks=$ticks ls_count=$ls_count dup=[$dup_argv] hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== hold expires before the fallback relaunch after the settle wait: watcher relaunches once, fallback launches nothing =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude"]' "$labels"
seed_record "$(jq -nc --argjson l "$labels" '{address:"t1",agent:"claude",cwd:"/config/wt",argv:["claude"],labels:$l}')"
printf -- '--continue' >"$HC_FIX/run_exits_in"
# Expire the hold while the fallback argv is built, after the loop-top check;
# drop run_exits_in first so the real watcher's relaunch stays live.
cat >"$FIX/on-fallback-builder.sh" <<EOS
#!/usr/bin/env bash
rm -f "$HC_FIX/run_exits_in"
printf '%s\n' "\$(( \$(cat "$CLOCK") + 300 ))" >"$CLOCK"
printf 'tick\n' >>"$FIX/ticks.log"
PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
HC_RESUME_RECORD_FILE="$VOL/.dev-server/hc-resume-record.json" \
HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \
HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \
HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \
  bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$VOL/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1 || true
exit 0
EOS
chmod +x "$FIX/on-fallback-builder.sh"
cat >"$BIN/python3" <<EOS
#!/usr/bin/env bash
case " \$* " in
  *"upgrade_revive.py fallback-cmd "*)
    if [ -f '$FIX/on-fallback-builder.sh' ]; then
      bash '$FIX/on-fallback-builder.sh'
      rm -f '$FIX/on-fallback-builder.sh'
    fi ;;
esac
exec '$REAL_PYTHON3' "\$@"
EOS
chmod +x "$BIN/python3"
write_clear_deploy "$FIX/deploy-clear.sh"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$BIN/python3"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
wrap_runs="$(cat "$FIX/hc-run-wrap-count" 2>/dev/null || echo 0)"
runs="$(grep -c . "$HC_FIX/run.log" 2>/dev/null || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
ticks="$(grep -c . "$FIX/ticks.log" 2>/dev/null || true)"
dup_argv="$(
  for a in $(jq -r '.terminals[].address' "$HC_FIX/ls.json" 2>/dev/null); do
    jq -r '.foreground.argv | join(" ")' "$HC_FIX/get/$a.json" 2>/dev/null
  done | sort | uniq -d
)"
[ "$rc" -eq 0 ] && [ "$loss_n" -eq 1 ] && [ "$wrap_runs" -eq 1 ] \
  && [ "$runs" -eq 2 ] && [ "$live_n" -eq 1 ] && [ "$ticks" -eq 1 ] \
  && [ -z "$dup_argv" ] && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold expires before the fallback relaunch: watcher relaunches once, script launches no fallback" \
  || bad "fallback race rc=$rc loss=$loss_n wrap_runs=$wrap_runs runs=$runs live=$live_n ticks=$ticks dup=[$dup_argv] hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

python_clock_hook() {
  local subcmd="$1" delta="$2"
  cat >"$BIN/python3" <<EOS
#!/usr/bin/env bash
if [ -f "$FIX/hook-once" ]; then
  case " \$* " in
    *"upgrade_revive.py $subcmd"*)
      rm -f "$FIX/hook-once"
      printf '%s\n' "\$(( \$(cat '$CLOCK') + $delta ))" >'$CLOCK' ;;
  esac
fi
exec '$REAL_PYTHON3' "\$@"
EOS
  chmod +x "$BIN/python3"
  : >"$FIX/hook-once"
}

write_keep_deploy() {
  cat >"$1" <<EOS
#!/usr/bin/env bash
exit 0
EOS
  chmod +x "$1"
}

seed_layout_t1() {
  fake_hc_doc_seed "$HC_FIX" herdr-app "$(jq -nc '{
    spaces: [{id:"spA", name:"work", folder:"/config/wt", color:"teal",
      tabs: [{id:"tbA", name:"main",
        root:{id:"tbA", type:"row", children:[
          {id:"pA", type:"block", content:{terminal:"t1"}}]}}]}]
  }')" 152
}

echo "== hold expires during record rekey: no rekey write, loss logged once =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
seed_record "$(record_row t1 s1 /config/wt "$labels")" \
  "$(record_row t-old sess-stale /config/wt '{"herdr.space":"spA","herdr.tab":"tbB"}')"
record_before="$(cat "$VOL/.dev-server/hc-resume-record.json")"
write_keep_deploy "$FIX/deploy-keep.sh"
python_clock_hook rekey-record 300
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-keep.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$BIN/python3" "$FIX/hook-once"
record_after="$(cat "$VOL/.dev-server/hc-resume-record.json")"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$loss_n" -eq 1 ] && [ "$record_after" = "$record_before" ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold expiry during rekey stops the record write and logs loss once" \
  || bad "rekey expiry rc=$rc loss=$loss_n same=$([ "$record_after" = "$record_before" ] && echo yes || echo no) hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== hold expires during record rewrite: no rewrite write, loss logged once =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
seed_record "$(record_row t1 s1 /config/wt "$labels")" \
  "$(record_row t-old sess-stale /config/wt '{"herdr.space":"spA","herdr.tab":"tbB"}')"
write_keep_deploy "$FIX/deploy-keep.sh"
python_clock_hook rewrite-record 300
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-keep.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$BIN/python3" "$FIX/hook-once"
stale_rows="$(jq '[.rows[] | select(.address | startswith("preupgrade-"))] | length' "$VOL/.dev-server/hc-resume-record.json" 2>/dev/null || echo 0)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$loss_n" -eq 1 ] && [ "$stale_rows" -eq 2 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold expiry during rewrite stops the record write and logs loss once" \
  || bad "rewrite expiry rc=$rc loss=$loss_n rekeyed_rows=$stale_rows hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== hold expires during final N/N: no record/label/layout write, loss logged once =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA","title":"keep"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')" \
  "$(record_row t-old sess-stale /config/wt '{"herdr.space":"spA","herdr.tab":"tbB"}')"
seed_layout_t1
doc_before="$(cat "$HC_FIX/docs/herdr-app.json")"
write_keep_deploy "$FIX/deploy-keep.sh"
python_clock_hook verify-nn 300
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-keep.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$BIN/python3" "$FIX/hook-once"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
rekeyed_rows="$(jq '[.rows[] | select(.address | startswith("preupgrade-"))] | length' "$VOL/.dev-server/hc-resume-record.json" 2>/dev/null || echo 0)"
doc_after="$(cat "$HC_FIX/docs/herdr-app.json")"
[ "$loss_n" -eq 1 ] && [ "$rekeyed_rows" -eq 2 ] \
  && [ "$doc_after" = "$doc_before" ] \
  && ok "hold expiry during final N/N skips record rewrite, labels and layout, logs loss once" \
  || bad "nn expiry rc=$rc loss=$loss_n rows=$rekeyed_rows doc_same=$([ "$doc_after" = "$doc_before" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== hold expires between labels: no later hc label, loss logged once =="
reset_fixtures
full_labels='{"herdr.space":"spA","herdr.tab":"tbA","title":"keep","where":"worktree"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$full_labels"
write_clear_deploy "$FIX/deploy-clear.sh"
cat >"$FIX/deploy-labels-t9.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
jq -nc '{address:"t9",cwd:"/config/wt",name:null,
  labels:{"herdr.space":"spA","herdr.tab":"tbA"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","s1"]}}' \
  >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-labels-t9.sh"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = label ] && [ -f "$FIX/advance-on-label" ]; then
  rm -f "$FIX/advance-on-label"
  printf '%s\n' "\$(( \$(cat '$CLOCK') + 300 ))" >'$CLOCK'
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
: >"$FIX/advance-on-label"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-labels-t9.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/advance-on-label"
label_calls="$(grep -c '^label ' "$HC_FIX/calls.log" 2>/dev/null || true)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$loss_n" -eq 1 ] && [ "$label_calls" -eq 1 ] && [ "$rc" -eq 41 ] \
  && ok "hold expiry between labels stops the next hc label, logs loss once, exits 41" \
  || bad "label expiry rc=$rc loss=$loss_n labels=$label_calls labels_json=$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== hold expires before the layout write: no layout document write, loss logged once =="
reset_fixtures
labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
add_live_term t1 - /config/wt '["claude","--resume","s1"]' "$labels"
seed_layout_t1
doc_before="$(cat "$HC_FIX/docs/herdr-app.json")"
cat >"$FIX/deploy-layout-t9.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
jq -nc '{address:"t9",cwd:"/config/wt",name:null,
  labels:{"herdr.space":"spA","herdr.tab":"tbA"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","s1"]}}' \
  >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-layout-t9.sh"
python_clock_hook label-check 300
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-layout-t9.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$BIN/python3" "$FIX/hook-once"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
doc_after="$(cat "$HC_FIX/docs/herdr-app.json")"
[ "$loss_n" -eq 1 ] && [ "$doc_after" = "$doc_before" ] \
  && ok "hold expiry before layout write skips the document write and logs loss once" \
  || bad "layout expiry rc=$rc loss=$loss_n doc_same=$([ "$doc_after" = "$doc_before" ] && echo yes || echo no) doc_term=$(jq -r '.value.spaces[0].tabs[0].root.children[0].content.terminal' "$HC_FIX/docs/herdr-app.json" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== hold expires during one Kepler reconnect: no later reconnect, revived N/M last, exit 40 =="
reset_fixtures
touch "$FIX/fixtures/kepler-running"
write_kepler_sessions sess1 sess2 sess3
cat >"$FIX/deploy-drop-kepler.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
jq 'map(del(.process))' "$FIX/fixtures/kepler-sessions.json" >"$FIX/fixtures/kepler-sessions.json.tmp" \\
  && mv "$FIX/fixtures/kepler-sessions.json.tmp" "$FIX/fixtures/kepler-sessions.json"
exit 0
EOS
chmod +x "$FIX/deploy-drop-kepler.sh"
printf '2 300\n' >"$FIX/advance-reconnect-on"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-drop-kepler.sh" .env.fake dev-box dev 2>&1)" || rc=$?
revive_log="$FIX/bk/dev-box-preupgrade-teststamp/revive.log"
steps="$(wc -l <"$FIX/reconnect-steps.log" | tr -d ' ')"
last_revive="$(tail -n 1 "$revive_log" 2>/dev/null)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$rc" -eq 40 ] && [ "$steps" -eq 2 ] && [ "$last_revive" = "revived 2/3" ] \
  && [ "$loss_n" -eq 1 ] \
  && ok "hold expires during a Kepler reconnect: later reconnects skipped, revived 2/3 last, exit 40" \
  || bad "kepler lost rc=$rc steps=$steps last=[$last_revive] loss=$loss_n revive=$(tr '\n' '|' <"$revive_log" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== hold expires between deploy and first renewal: script launches nothing =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
record_before="$(cksum <"$VOL/.dev-server/hc-resume-record.json")"
cat >"$FIX/deploy-expire-hold.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$(( \$(cat "$CLOCK") + 300 ))" >"$CLOCK"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-expire-hold.sh"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-expire-hold.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c . "$HC_FIX/run.log" 2>/dev/null || true)"
labels_calls="$(grep -c '^label ' "$HC_FIX/calls.log" 2>/dev/null || true)"
kepler_starts="$(grep -c . "$FIX/kepler-start.log" 2>/dev/null || true)"
record_after="$(cksum <"$VOL/.dev-server/hc-resume-record.json")"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost: expired' || true)"
[ "$rc" -eq 40 ] && [ "$runs" -eq 0 ] && [ "$labels_calls" -eq 0 ] \
  && [ "$kepler_starts" -eq 0 ] && [ "$record_after" = "$record_before" ] \
  && [ "$loss_n" -eq 1 ] && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold expired between deploy and first renewal: launches nothing, no record/label write, exit 40" \
  || bad "between deploy rc=$rc runs=$runs labels=$labels_calls kepler=$kepler_starts record_same=$([ "$record_after" = "$record_before" ] && echo yes || echo no) loss=$loss_n hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"


echo "== a build longer than the short TTL gets a fresh hold with the run owner right before recreate and ends 0 =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
cat >"$FIX/deploy-build-guard.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$(( \$(cat "$CLOCK") + 200 ))" >"$CLOCK"
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-before-deploy" 2>/dev/null || true
printf '%s' "\${DEVSERVER_UPGRADE_HOLD_OWNER:-}" >"$FIX/deploy-owner"
unset UPGRADE_HOLD_FILE UPGRADE_HOLD_CONTAINER UPGRADE_HOLD_OWNER
UPGRADE_HOLD_OWNER="\${DEVSERVER_UPGRADE_HOLD_OWNER:-}"
export UPGRADE_HOLD_OWNER UPGRADE_NO_SUDO=1
. "$DIR/scripts/lib/agent-upgrade.sh"
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
deploy_snapshot_renew_upgrade_hold dev-box "$DIR" || exit \$?
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-at-recreate"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-build-guard.sh"
rc=0
out="$(TTL=50 run_upgrade "$FIX/deploy-build-guard.sh" .env.fake dev-box dev 2>&1)" || rc=$?
read -r rec_exp rec_owner <"$FIX/hold-at-recreate" 2>/dev/null || rec_owner=""
read -r before_exp before_owner <"$FIX/hold-before-deploy" 2>/dev/null || before_owner=""
deploy_owner="$(cat "$FIX/deploy-owner" 2>/dev/null || true)"
now="$(clock_now)"
owner_ok=0
[[ "$rec_owner" =~ ^[A-Za-z0-9._-]+$ ]] && owner_ok=1
[ "$rc" -eq 0 ] && [ "$owner_ok" -eq 1 ] \
  && [ "$rec_owner" = "$deploy_owner" ] && [ "$before_owner" = "$deploy_owner" ] \
  && [ -n "$rec_exp" ] && [ "$rec_exp" -gt "$now" ] && [ "$rec_exp" -le $((now + 50)) ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] && [ ! -s "$FIX/hold-exec.log" ] \
  && ok "short-TTL build: deploy guard writes a fresh hold with the run owner before recreate and upgrade exits 0" \
  || bad "build guard rc=$rc rec=[$rec_exp $rec_owner] before=[$before_exp $before_owner] deploy_owner=[$deploy_owner] now=$now hold_left=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) exec=$(tr '\n' '|' <"$FIX/hold-exec.log") out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== failed first hold write lets deploy write the hold; first renewal reads and renews it =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
printf '%s\n' 1 >"$FIX/fail-hold-count"
cat >"$HC_FIX/run_hook" <<EOS
#!/usr/bin/env bash
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-at-hc-run" 2>/dev/null || true
exit 0
EOS
chmod +x "$HC_FIX/run_hook"
cat >"$FIX/deploy-first-write-fail.sh" <<EOS
#!/usr/bin/env bash
if [ -e "$VOL/.dev-server/hc-upgrade-hold" ]; then echo present >"$FIX/hold-before-deploy"; else echo absent >"$FIX/hold-before-deploy"; fi
rm -f "$FIX/fail-hold-count"
unset UPGRADE_HOLD_FILE UPGRADE_HOLD_CONTAINER UPGRADE_HOLD_OWNER
UPGRADE_HOLD_OWNER="\${DEVSERVER_UPGRADE_HOLD_OWNER:-}"
export UPGRADE_HOLD_OWNER UPGRADE_NO_SUDO=1
. "$DIR/scripts/lib/agent-upgrade.sh"
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
deploy_snapshot_renew_upgrade_hold dev-box "$DIR" || exit \$?
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-at-recreate"
: >"$FIX/hold-action-seq.log"
printf '%s\n' "\$(( \$(cat "$CLOCK") + 40 ))" >"$CLOCK"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-first-write-fail.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-first-write-fail.sh" .env.fake dev-box dev 2>&1)" || rc=$?
rec_exp="" rec_owner="" run_exp="" run_owner=""
if [ -f "$FIX/hold-at-recreate" ]; then read -r rec_exp rec_owner <"$FIX/hold-at-recreate"; fi
if [ -f "$FIX/hold-at-hc-run" ]; then read -r run_exp run_owner <"$FIX/hold-at-hc-run"; fi
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
first_actions="$(head -n 3 "$FIX/hold-action-seq.log" 2>/dev/null | tr '\n' ',')"
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/hold-before-deploy" 2>/dev/null)" = absent ] \
  && [ "$first_actions" = "action renew,read,write," ] \
  && [ -n "$rec_exp" ] && [ -n "$rec_owner" ] && [ "$run_owner" = "$rec_owner" ] \
  && [ -n "$run_exp" ] && [ "$run_exp" -eq $((rec_exp + 40)) ] \
  && [ "$live_n" -eq 1 ] \
  && ! printf '%s\n' "$out" | grep -q 'busy, nothing changed' \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "failed first hold write continues to deploy; deploy writes the hold and the first renewal reads and renews it" \
  || bad "first write fail rc=$rc actions=[$first_actions] before=$(cat "$FIX/hold-before-deploy" 2>/dev/null) deploy=[$rec_exp $rec_owner] hcrun=[$run_exp $run_owner] live=$live_n hold_left=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== after deploy writes an expired hold, first renewal reads and loses it instead of taking it =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
printf '%s\n' 1 >"$FIX/fail-hold-count"
cat >"$FIX/deploy-expire-after-write.sh" <<EOS
#!/usr/bin/env bash
if [ -e "$VOL/.dev-server/hc-upgrade-hold" ]; then echo present >"$FIX/hold-before-deploy"; else echo absent >"$FIX/hold-before-deploy"; fi
rm -f "$FIX/fail-hold-count"
unset UPGRADE_HOLD_FILE UPGRADE_HOLD_CONTAINER UPGRADE_HOLD_OWNER
UPGRADE_HOLD_OWNER="\${DEVSERVER_UPGRADE_HOLD_OWNER:-}"
export UPGRADE_HOLD_OWNER UPGRADE_NO_SUDO=1
. "$DIR/scripts/lib/agent-upgrade.sh"
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
deploy_snapshot_renew_upgrade_hold dev-box "$DIR" || exit \$?
printf '%s\n' "\$(( \$(cat "$CLOCK") + 300 ))" >"$CLOCK"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-expire-after-write.sh"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-expire-after-write.sh" .env.fake dev-box dev 2>&1)" || rc=$?
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost: expired' || true)"
runs="$(grep -c . "$HC_FIX/run.log" 2>/dev/null || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
[ "$rc" -eq 40 ] && [ "$(cat "$FIX/hold-before-deploy" 2>/dev/null)" = absent ] \
  && [ "$loss_n" -eq 1 ] && [ "$runs" -eq 0 ] && [ "$live_n" -eq 0 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "deploy-written expired hold is lost by the first renewal, never re-taken" \
  || bad "expired after deploy rc=$rc before=$(cat "$FIX/hold-before-deploy" 2>/dev/null) loss=$loss_n runs=$runs live=$live_n hold_left=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== an unexpired hold of another run stops the upgrade with 10 at the start =="
reset_fixtures
write_hold "$(( $(clock_now) + 600 ))" other-run-1
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
cat >"$FIX/deploy-race-start.sh" <<EOS
#!/usr/bin/env bash
echo ran >"$FIX/deploy.seen"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-race-start.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-race-start.sh" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && printf '%s\n' "$out" | grep -q 'another upgrade holds it' \
  && printf '%s\n' "$out" | grep -q 'busy, nothing changed' \
  && [ ! -s "$FIX/deploy.seen" ] \
  && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
  && ! grep -q 'rm -f dev-box' "$FIX/docker.log" 2>/dev/null \
  && ok "unexpired hold of another run at the start stops with 10, nothing changed, hold byte-for-byte same" \
  || bad "other hold start rc=$rc seen=$(cat "$FIX/deploy.seen" 2>/dev/null) same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== read failure on an existing regular hold refuses before deploy, hold byte-identical =="
reset_fixtures
write_hold "$(( $(clock_now) + 600 ))" other-run-read
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-readable"
chmod 000 "$VOL/.dev-server/hc-upgrade-hold"
cat >"$FIX/deploy-read-fail.sh" <<EOS
#!/usr/bin/env bash
echo ran >"$FIX/deploy.seen"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-read-fail.sh"
rc=0
out="$(TTL=250 run_upgrade "$FIX/deploy-read-fail.sh" .env.fake dev-box dev 2>&1)" || rc=$?
chmod 644 "$VOL/.dev-server/hc-upgrade-hold"
retries="$(grep -c '^0\.2$' "$FIX/sleep.log" 2>/dev/null || true)"
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.seen" ] \
  && [ "$retries" -ge 2 ] \
  && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-readable" \
  && printf '%s\n' "$out" | grep -q 'cannot read hold' \
  && printf '%s\n' "$out" | grep -q 'busy, nothing changed' \
  && ! grep -q 'rm -f dev-box' "$FIX/docker.log" 2>/dev/null \
  && ok "read failure on another run's hold retries, refuses with 10 before deploy and leaves the file byte-identical" \
  || bad "read fail hold rc=$rc retries=$retries seen=$(cat "$FIX/deploy.seen" 2>/dev/null) same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-readable" && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== deploy guard read failure on a regular hold refuses with 10 and leaves it byte-identical =="
reset_fixtures
write_hold "$(( $(clock_now) + 600 ))" other-run-guard
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-guard"
chmod 000 "$VOL/.dev-server/hc-upgrade-hold"
rc=0
out="$(
  export UPGRADE_NO_SUDO=1 UPGRADE_HOLD_OWNER=own-run UPGRADE_HOLD_TTL=250 \
    UPGRADE_HOLD_FILE="$VOL/.dev-server/hc-upgrade-hold"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/agent-upgrade.sh"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/deploy-snapshot-guard.sh"
  deploy_snapshot_renew_upgrade_hold dev-box "$DIR"
)" 2>&1 || rc=$?
chmod 644 "$VOL/.dev-server/hc-upgrade-hold"
[ "$rc" -eq 10 ] && printf '%s\n' "$out" | grep -q 'cannot read hold' \
  && printf '%s\n' "$out" | grep -q 'busy, nothing changed' \
  && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-guard" \
  && ok "deploy guard read failure refuses with 10, logs the reason and keeps the hold byte-identical" \
  || bad "guard read fail rc=$rc same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold-guard" && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "== readable empty or bad-content hold is replaced by a fresh own hold before deploy =="
for content in empty bad; do
  reset_fixtures
  mkdir -p "$VOL/.dev-server"
  if [ "$content" = empty ]; then : >"$VOL/.dev-server/hc-upgrade-hold"; else printf 'bad content\n' >"$VOL/.dev-server/hc-upgrade-hold"; fi
  cat >"$FIX/deploy-see-hold.sh" <<EOS
#!/usr/bin/env bash
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-seen" 2>/dev/null || true
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
  chmod +x "$FIX/deploy-see-hold.sh"
  rc=0
  out="$(TTL=250 run_upgrade "$FIX/deploy-see-hold.sh" .env.fake dev-box dev 2>&1)" || rc=$?
  read -r seen_exp seen_owner <"$FIX/hold-seen" 2>/dev/null || seen_owner=""
  [ "$rc" -eq 0 ] && [[ "$seen_owner" =~ ^[A-Za-z0-9._-]+$ ]] \
    && [ -n "$seen_exp" ] && [ "$seen_exp" -gt "$(clock_now)" ] \
    && ok "readable $content hold is overwritten with a fresh own hold before deploy" \
    || bad "bad hold $content rc=$rc seen=[$seen_exp $seen_owner] out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"
done

echo "== an unexpired hold of another run that appears during the build stops with 10 =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-race-build.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$(( \$(cat "$CLOCK") + 200 ))" >"$CLOCK"
printf '%s other-run-2\n' "\$(( \$(cat "$CLOCK") + 600 ))" >"$VOL/.dev-server/hc-upgrade-hold"
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
unset UPGRADE_HOLD_FILE UPGRADE_HOLD_CONTAINER UPGRADE_HOLD_OWNER
UPGRADE_HOLD_OWNER="\${DEVSERVER_UPGRADE_HOLD_OWNER:-}"
export UPGRADE_HOLD_OWNER UPGRADE_NO_SUDO=1
. "$DIR/scripts/lib/agent-upgrade.sh"
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
deploy_snapshot_renew_upgrade_hold dev-box "$DIR" || exit \$?
echo should-not-reach >"$FIX/deploy.seen"
exit 0
EOS
chmod +x "$FIX/deploy-race-build.sh"
rc=0
out="$(TTL=50 run_upgrade "$FIX/deploy-race-build.sh" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && printf '%s\n' "$out" | grep -q 'another upgrade holds it' \
  && printf '%s\n' "$out" | grep -q 'busy, nothing changed' \
  && [ ! -s "$FIX/deploy.seen" ] \
  && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
  && ! grep -q 'rm -f dev-box' "$FIX/docker.log" 2>/dev/null \
  && ok "unexpired hold of another run during the build stops with 10, nothing changed, hold byte-for-byte same" \
  || bad "other hold build rc=$rc seen=$(cat "$FIX/deploy.seen" 2>/dev/null) same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== another run's hold after the recreate is not renewed and survives every exit =="
for variant in normal failed signal; do
  reset_fixtures
  add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
  seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
  clear_live=0
  [ "$variant" = failed ] && clear_live=1
  signal=0
  [ "$variant" = signal ] && signal=1
  cat >"$FIX/deploy-other-after.sh" <<EOS
#!/usr/bin/env bash
printf '%s other-after\n' "\$(( \$(cat "$CLOCK") + 600 ))" >"$VOL/.dev-server/hc-upgrade-hold"
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
if [ "$clear_live" = 1 ]; then jq -n '{terminals:[]}' >"$HC_FIX/ls.json"; fi
if [ "$signal" = 1 ]; then
  kill -TERM "\$PPID"
  /bin/sleep 0.2
fi
exit 0
EOS
  chmod +x "$FIX/deploy-other-after.sh"
  rc=0
  out="$(UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-other-after.sh" .env.fake dev-box dev 2>&1)" || rc=$?
  want=0
  [ "$variant" = failed ] && want=40
  [ "$variant" = signal ] && want=143
  [ "$rc" -eq "$want" ] \
    && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
    && ok "another run's hold after recreate is not renewed and stays after $variant exit ($want)" \
    || bad "other hold after $variant rc=$rc want=$want same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" && echo yes || echo no) hold=$(cat "$VOL/.dev-server/hc-upgrade-hold" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"
done

echo "== docker exec path writes, renews and releases the hold; host path never uses docker exec =="
reset_fixtures
mkdir -p "$FIX/no-host-vol"; chmod 500 "$FIX/no-host-vol"
touch "$FIX/bad-mounts"
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
cat >"$FIX/deploy-exec-probe.sh" <<EOS
#!/usr/bin/env bash
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/hold-seen" 2>/dev/null || true
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-exec-probe.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-exec-probe.sh" .env.fake dev-box dev 2>&1)" || rc=$?
seen_owner="$(cut -d' ' -f2 "$FIX/hold-seen" 2>/dev/null || true)"
exec_actions="$(grep -c '^exec-action ' "$FIX/hold-exec.log" 2>/dev/null || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
[ "$rc" -eq 0 ] && [ "$live_n" -eq 1 ] \
  && [[ "$seen_owner" =~ ^[A-Za-z0-9._-]+$ ]] \
  && [ "$exec_actions" -ge 3 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "docker exec path writes, conditionally renews and releases the hold end to end" \
  || bad "exec path rc=$rc live=$live_n seen_owner=[$seen_owner] exec_actions=$exec_actions hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

hold_lib_call() {
  local file="$1" c="$2" lost="$3" warn="$4" fn="$5"; shift 5
  ( export UPGRADE_NO_SUDO=1 UPGRADE_HOLD_CONTAINER="$c" UPGRADE_HOLD_FILE="$file" \
      UPGRADE_HOLD_OWNER=run-direct UPGRADE_HOLD_LOST_FILE="$lost" \
      UPGRADE_HOLD_WARN_FILE="$warn" UPGRADE_HOLD_TTL=100 PATH="$BIN:$PATH"
    . "$DIR/scripts/lib/agent-upgrade.sh"
    "$fn" "$@" )
}

for side in host exec; do
  reset_fixtures
  if [ "$side" = host ]; then
    side_file="$VOL/.dev-server/hc-upgrade-hold"
  else
    side_file="$FIX/no-host-vol/.dev-server/hc-upgrade-hold"
  fi
  lost_file="$FIX/lost-$side"
  warn_file="$FIX/warn-$side"
  write_hold "$(( $(clock_now) + 50 ))" run-direct
  advance_clock 20
  out="$(hold_lib_call "$side_file" dev-box "$lost_file" "$warn_file" upgrade_upgrade_hold_renew 2>&1)" || true
  read -r own_exp own_owner <"$VOL/.dev-server/hc-upgrade-hold" 2>/dev/null || own_owner=""
  [ "$own_exp" = "$(( $(clock_now) + 100 ))" ] && [ "$own_owner" = run-direct ] \
    && [ ! -e "$lost_file" ] \
    && ok "$side path conditional renewal renews an active own hold" \
    || bad "$side renew own exp=[$own_exp] owner=[$own_owner] lost=$([ -e "$lost_file" ] && echo yes || echo no) out=$out"
  write_hold "$(( $(clock_now) + 100 ))" other-owner
  cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
  rc=0
  out="$(hold_lib_call "$side_file" dev-box "$lost_file" "$warn_file" upgrade_upgrade_hold_renew 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] && [ -e "$lost_file" ] \
    && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
    && ok "$side path conditional renewal refuses another owner without touching it" \
    || bad "$side renew other rc=$rc lost=$([ -e "$lost_file" ] && echo yes || echo no) same=$(cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" && echo yes || echo no) out=$out"
  rm -f "$lost_file" "$warn_file"
  write_hold "$(( $(clock_now) + 100 ))" run-direct
  hold_lib_call "$side_file" dev-box "$lost_file" "$warn_file" upgrade_upgrade_hold_release_file "$side_file" >/dev/null 2>&1 || true
  [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
    && ok "$side path release removes an own hold" \
    || bad "$side release own hold still present"
  write_hold "$(( $(clock_now) + 100 ))" other-owner
  cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
  hold_lib_call "$side_file" dev-box "$lost_file" "$warn_file" upgrade_upgrade_hold_release_file "$side_file" >/dev/null 2>&1 || true
  cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
    && ok "$side path release leaves another owner's hold" \
    || bad "$side release removed another owner's hold"
  if [ "$side" = exec ]; then
    [ -s "$FIX/hold-exec.log" ] && ok "exec path used docker exec for the hold" \
      || bad "exec path did not use docker exec"
  else
    [ ! -s "$FIX/hold-exec.log" ] && ok "host path did not use docker exec for the hold" \
      || bad "host path used docker exec for the hold"
  fi
done

echo "== a late loss (after the last Kepler step) still waits for the watcher before the final check =="
reset_fixtures
touch "$FIX/fixtures/kepler-running"
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
write_kepler_sessions sess1
cat >"$FIX/deploy-late-loss.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
jq 'map(del(.process))' "$FIX/fixtures/kepler-sessions.json" >"$FIX/fixtures/kepler-sessions.json.tmp" \\
  && mv "$FIX/fixtures/kepler-sessions.json.tmp" "$FIX/fixtures/kepler-sessions.json"
printf '%s\\n' 300 >"$FIX/advance-clock-on-final-kepler"
exit 0
EOS
chmod +x "$FIX/deploy-late-loss.sh"
rc=0
out="$(TTL=250 UPGRADE_HOLD_LOST_WAIT_SEC=10 run_upgrade "$FIX/deploy-late-loss.sh" .env.fake dev-box dev 2>&1)" || rc=$?
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
wait_sleeps="$(grep -c '^5$' "$FIX/sleep.log" || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
[ "$rc" -eq 0 ] && [ "$loss_n" -eq 1 ] && [ "$wait_sleeps" -eq 1 ] && [ "$live_n" -eq 1 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "late hold loss detected by the final renewal still runs the bounded wait, then exits 0" \
  || bad "late loss rc=$rc loss=$loss_n wait_sleeps=$wait_sleeps live=$live_n hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== wait bound also uses elapsed time when a live read moves the clock =="
reset_fixtures
add_live_term t1 one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-other-clock.sh" <<EOS
#!/usr/bin/env bash
printf '%s other-clock\n' "\$(( \$(cat "$CLOCK") + 600 ))" >"$VOL/.dev-server/hc-upgrade-hold"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
printf '%s\\n' 100 >"$FIX/advance-clock-on-hc-ls"
exit 0
EOS
chmod +x "$FIX/deploy-other-clock.sh"
rc=0
out="$(UPGRADE_HOLD_LOST_WAIT_SEC=10 run_upgrade "$FIX/deploy-other-clock.sh" .env.fake dev-box dev 2>&1)" || rc=$?
wait_sleeps="$(grep -c '^5$' "$FIX/sleep.log" || true)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$rc" -eq 40 ] && [ "$loss_n" -eq 1 ] && [ "$wait_sleeps" -eq 0 ] \
  && ok "a live read that moves the clock past the bound ends the wait without sleeping" \
  || bad "clock bound rc=$rc loss=$loss_n wait_sleeps=$wait_sleeps sleep_log=$(tr '\n' '|' <"$FIX/sleep.log") out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== approved-plan wait uses verify-final so an approved loss that stays away ends the wait early =="
reset_fixtures
add_live_term t1 - /config/wt '["claude","--resume","s1","--newopt","x"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
write_clear_deploy "$FIX/deploy-clear.sh"
dry_rc=0
dry="$(run_upgrade "$FIX/deploy-clear.sh" --dry-run .env.fake dev-box dev 2>&1)" || dry_rc=$?
plan_line="$(printf '%s\n' "$dry" | grep '^plan: ' | tail -1)"
printf '%s\n' "${plan_line#plan: }" >"$FIX/plan.json"
plan_ok=0
if jq -e '.cannot_come_back | length >= 1' "$FIX/plan.json" >/dev/null 2>&1; then plan_ok=1; fi
cat >"$FIX/deploy-other-approved.sh" <<EOS
#!/usr/bin/env bash
printf '%s other-approved\n' "\$(( \$(cat "$CLOCK") + 600 ))" >"$VOL/.dev-server/hc-upgrade-hold"
cp "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-other-approved.sh"
rc=0
out="$(UPGRADE_HOLD_LOST_WAIT_SEC=15 run_upgrade "$FIX/deploy-other-approved.sh" \
  --approved-plan "$FIX/plan.json" .env.fake dev-box dev 2>&1)" || rc=$?
wait_sleeps="$(grep -c '^5$' "$FIX/sleep.log" || true)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$plan_ok" -eq 1 ] && [ "$rc" -eq 0 ] && [ "$loss_n" -eq 1 ] && [ "$wait_sleeps" -eq 1 ] \
  && printf '%s\n' "$out" | grep -q '^approved losses:' \
  && cmp -s "$VOL/.dev-server/hc-upgrade-hold" "$FIX/race-hold" \
  && ok "approved-plan wait ends early for an approved loss that is not back" \
  || bad "approved wait plan_ok=$plan_ok rc=$rc loss=$loss_n wait_sleeps=$wait_sleeps plan=$(cat "$FIX/plan.json" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== failed reads lose the hold, then release it before the wait so the watcher can relaunch =="
reset_fixtures
add_live_term t1 - /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
seed_record "$(record_row t1 s1 /config/wt '{"herdr.space":"spA","herdr.tab":"tbA"}')"
cat >"$FIX/deploy-unreadable.sh" <<EOS
#!/usr/bin/env bash
chmod 000 "$VOL/.dev-server/hc-upgrade-hold"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-unreadable.sh"
cat >"$FIX/on-sleep.sh" <<EOS
#!/usr/bin/env bash
n="\$(awk '\$0 == "0.2" {c++} END {print c+0}' "$FIX/sleep.log" 2>/dev/null)"
if [ "\$n" -ge 3 ]; then chmod 644 "$VOL/.dev-server/hc-upgrade-hold" 2>/dev/null || true; fi
if [ "\$1" = 5 ] && [ ! -f "$FIX/watcher-during-wait" ]; then
  : >"$FIX/watcher-during-wait"
  if [ -f "$VOL/.dev-server/hc-upgrade-hold" ]; then
    printf 'hold-present\\n' >"$FIX/hold-at-watcher"
  else
    printf 'hold-gone\\n' >"$FIX/hold-at-watcher"
  fi
  PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \\
  HC_RESUME_RECORD_FILE="$VOL/.dev-server/hc-resume-record.json" \\
  HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \\
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \\
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \\
  HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \\
    bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$VOL/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1 || true
fi
exit 0
EOS
chmod +x "$FIX/on-sleep.sh"
rc=0
out="$(TTL=1800 UPGRADE_HOLD_LOST_WAIT_SEC=20 run_upgrade "$FIX/deploy-unreadable.sh" .env.fake dev-box dev 2>&1)" || rc=$?
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null || echo 0)"
at_watcher="$(cat "$FIX/hold-at-watcher" 2>/dev/null || true)"
watch_warn="$(grep -c 'ignoring upgrade hold' "$FIX/watcher-tick.log" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && [ "$loss_n" -eq 1 ] && [ "$live_n" -eq 1 ] \
  && [ "$at_watcher" = hold-gone ] && [ "$watch_warn" -eq 0 ] \
  && [ ! -e "$VOL/.dev-server/hc-upgrade-hold" ] \
  && ok "hold lost on failed reads is released before the wait and a real watcher tick relaunches" \
  || bad "read fail release rc=$rc loss=$loss_n live=$live_n at_watcher=[$at_watcher] watch_warn=$watch_warn hold=$([ -e "$VOL/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) sleep=$(tr '\n' '|' <"$FIX/sleep.log") watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log") out=$(printf '%s\n' "$out" | tail -10 | tr '\n' '|')"

echo "== container hold code ignores ambient test env; watcher takes its hold path as a flag =="
cli_hold="$FIX/cli-hold"
printf '%s %s\n' "$(( $(date +%s) + 600 ))" owner-flag >"$cli_hold"
reset_fixtures
seed_record "$(record_row t-dead sess-cli /config/wt '{"herdr.space":"spH","herdr.tab":"tbH"}')"
: >"$HC_FIX/calls.log"
: >"$FIX/watcher-tick.log"
env HC_UPGRADE_HOLD_FILE="$FIX/no-such-ambient-hold" HC_UPGRADE_HOLD_TTL=7 \
  PATH="$BIN:$PATH" HC_RESUME_RECORD_FILE="$VOL/.dev-server/hc-resume-record.json" \
  HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \
  bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$cli_hold" \
  >>"$FIX/watcher-tick.log" 2>&1 || true
flag_calls="$(grep -c . "$HC_FIX/calls.log" || true)"
ambient_hits="$(grep -nE 'HC_UPGRADE_HOLD_(FILE|TTL)' \
  "$DIR/docker/hc-upgrade-hold.sh" "$DIR/docker/hc-resume-record.sh" \
  "$DIR/docker/hc-resume-watcher.sh" "$DIR/scripts/lib/agent-upgrade.sh" 2>/dev/null || true)"
[ "$flag_calls" -eq 0 ] && [ -z "$ambient_hits" ] \
  && ok "container hold code ignores ambient HC_UPGRADE_* env and watcher takes --hold-file" \
  || bad "hold env flag_calls=$flag_calls hits=$(printf '%s' "$ambient_hits" | tr '\n' '|') log=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null)"

echo "== check-consistency fails when a hold consumer does not use the parser or formatter =="
. "$DIR/scripts/lib/copy-repo.sh"
make_consistency_fixture() {
  local dest="$FIX/consistency-$1"
  copy_repo_without_git_and_scratch "$DIR" "$dest"
  printf '%s\n' "$dest"
}
base="$(make_consistency_fixture base)"
if out="$(bash "$base/scripts/check-consistency.sh" 2>&1)"; then
  ok "check-consistency passes on the current repository"
else
  bad "check-consistency fails on the current repository: $out"
fi
for case in watcher-parser agent-formatter inline-parser; do
  f="$(make_consistency_fixture "$case")"
  case "$case" in
    watcher-parser)
      sed -i 's/hc_upgrade_hold_parse/hc_upgrade_hold_parse_REMOVED/g' "$f/docker/hc-resume-record.sh"
      want_err='upgrade hold parser use (watcher)' ;;
    agent-formatter)
      sed -i 's/hc_upgrade_hold_format/hc_upgrade_hold_format_REMOVED/g' "$f/scripts/lib/agent-upgrade.sh"
      want_err='upgrade hold formatter use' ;;
    inline-parser)
      printf '%s\n' 'inline_parsed=$((10#$content))' >>"$f/scripts/lib/agent-upgrade.sh"
      want_err='parses or formats the upgrade hold inline' ;;
  esac
  if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
    bad "check-consistency accepted mutation $case"
  elif printf '%s\n' "$out" | grep -qF -- "$want_err"; then
    ok "check-consistency rejects mutation $case"
  else
    bad "check-consistency failed for the wrong reason ($case): $out"
  fi
done

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
