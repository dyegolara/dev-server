#!/usr/bin/env bash
# test-hc-resume-record.sh - hc resume record sync and watcher (ADR-0019).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/hc-fixtures.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/cleanup-recorded-pids.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-core-refresh.sh"
FIX="$(mktemp -d /tmp/test-hc-resume.XXXXXX)"
CORE_PIDS_FILE="$FIX/core-pids"
listener_pid=
LIVE_BASE=""
live_stop() {
  if [ -n "$LIVE_BASE" ]; then
    env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \
      HOME="$LIVE_HOME" \
      XDG_CONFIG_HOME="$LIVE_BASE/config" \
      XDG_STATE_HOME="$LIVE_BASE/state" \
      XDG_CACHE_HOME="$LIVE_BASE/cache" \
      XDG_RUNTIME_DIR="$LIVE_BASE/run" \
      XDG_DATA_HOME="$LIVE_BASE/data" \
      HC_SESSION="$LIVE_SESSION" \
      HC_SOCKET="$LIVE_BASE/run/core.sock" \
      hc server stop >/dev/null 2>&1 || true
    rm -rf "$LIVE_BASE"
    LIVE_BASE=""
  fi
}
cleanup() {
  if [ -n "${listener_pid:-}" ]; then
    kill "$listener_pid" 2>/dev/null || true
    wait "$listener_pid" 2>/dev/null || true
  fi
  cleanup_recorded_pids "$CORE_PIDS_FILE"
  live_stop
  rm -rf "$FIX"
}
trap cleanup EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v jq >/dev/null 2>&1; then
  skipd "jq not available"
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

export HC_RESUME_RECORD_FILE="$FIX/record.json"
export HC_UPGRADE_HOLD_FILE="$FIX/hc-upgrade-hold"
export HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh"
export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"
export HC_RESUME_HC="$FIX/bin/hc"
export HC_RESUME_HOME="$FIX"
export HC_RESUME_WATCHER_INTERVAL=9999
mkdir -p "$FIX/bin" "$FIX/fixtures/get"
write_fake_hc_resume_fixtures "$HC_RESUME_HC" "$FIX/fixtures"

# shellcheck disable=SC1091
. "$DIR/docker/hc-resume-record.sh"

# Fixture hc has no socket. Cases pretend the core is up unless they set this
# to 0 or leave it unset and provide a real listener on the hc socket.
export HC_RESUME_CORE_RUNNING=1
export HC_RESUME_OUTLIVE=1

write_ls() {
  printf '%s\n' "$1" >"$FIX/fixtures/ls.json"
}

write_get() {
  local addr="$1" body="$2"
  printf '%s\n' "$body" >"$FIX/fixtures/get/${addr}.json"
}

sync_and_rows() {
  : >"$FIX/fixtures/send.log"
  hc_resume_sync_from_hc
  hc_resume_read_rows
}

declare -gA HC_RESUME_PENDING=()

tick() {
  hc_resume_watcher_tick HC_RESUME_PENDING
}

lock_holder_ready="$FIX/lock-holder.ready"
lock_holder_release="$FIX/lock-holder.release"
start_lock_holder() {
  local lock_file="$1"
  rm -f "$lock_holder_ready" "$lock_holder_release"
  (
    flock -x 9
    : >"$lock_holder_ready"
    while [ ! -f "$lock_holder_release" ]; do sleep 0.02; done
  ) 9>>"$lock_file" &
}

release_lock_holder() {
  : >"$lock_holder_release"
}

wait_lock_holder_ready() {
  local i=0
  while [ "$i" -lt 300 ]; do
    [ -f "$lock_holder_ready" ] && return 0
    sleep 0.02
    i=$((i + 1))
  done
  return 1
}

echo "== grok --resume writes one row =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",cwd:"/config/wt",
   foreground:{name:"grok",cwd:"/config/wt",
     argv:["grok","--resume","sess-grok-1"]}}')"
rows="$(sync_and_rows)"
count="$(jq 'length' <<<"$rows")"
[ "$count" -eq 1 ] \
  && jq -e '.[0] | .address=="t1" and .agent=="grok" and .session_id=="sess-grok-1"
        and .cwd=="/config/wt" and .argv==["grok","--resume","sess-grok-1"]' <<<"$rows" >/dev/null \
  && ok "grok --resume row fields" \
  || bad "grok row (count=$count json=$rows)"

echo "== claude --resume writes argv =="
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"claude",argv:["claude","--resume","sess-claude-2"],cwd:"/x"}}')"
rows="$(sync_and_rows)"
jq -e '.[0].argv==["claude","--resume","sess-claude-2"] and .[0].agent=="claude"' <<<"$rows" >/dev/null \
  && ok "claude --resume row" \
  || bad "claude row: $rows"

echo "== herdr labels and name on agent row =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",name:"my-grok",cwd:"/config/wt",
   labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
   foreground:{name:"grok",cwd:"/config/wt",argv:["grok","--resume","s1"]}}')"
rows="$(sync_and_rows)"
jq -e '.[0].labels["herdr.space"]=="sp1" and .[0].labels["herdr.tab"]=="tb1" and .[0].name=="my-grok"' \
  <<<"$rows" >/dev/null && ok "agent row carries herdr labels and name" || bad "labels/name: $rows"

echo "== labeled shell recorded as shell agent =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"ts"}]}'
write_get ts "$(jq -nc '
  {address:"ts",cwd:"/config/repo",
   labels:{"herdr.space":"sp-repo"},
   foreground:{name:"bash",argv:["bash"],cwd:"/config/repo"}}')"
rows="$(sync_and_rows)"
jq -e '.[0].agent=="shell" and (.[0]|has("session_id")|not) and .[0].argv==["bash"] and .[0].labels["herdr.space"]=="sp-repo"' \
  <<<"$rows" >/dev/null && ok "labeled shell row shape" || bad "labeled shell: $rows"

echo "== shell foreground writes no row =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t2"}]}'
write_get t2 "$(jq -nc '
  {address:"t2",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
rows="$(sync_and_rows)"
[ "$(jq 'length' <<<"$rows")" -eq 0 ] && ok "unlabeled shell writes no row" || bad "shell left a row: $rows"

echo "== claude and grok without a session id write no row =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"tc"},{"address":"tg"}]}'
write_get tc "$(jq -nc '
  {address:"tc",cwd:"/config/wt",
   foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--continue"]}}')"
write_get tg "$(jq -nc '
  {address:"tg",cwd:"/config/wt",
   foreground:{name:"grok",cwd:"/config/wt",argv:["grok","fix the bug"]}}')"
rows="$(sync_and_rows)"
[ "$(jq 'length' <<<"$rows")" -eq 0 ] \
  && ok "claude and grok without a session id write no row" \
  || bad "sessionless agent wrote rows: $rows"

echo "== -- prompt shapes record no session id =="
while IFS='|' read -r agent argv _lookalike; do
  [ -n "$agent" ] || continue
  rm -f "$HC_RESUME_RECORD_FILE"
  write_ls '{"terminals":[{"address":"t1"}]}'
  write_get t1 "$(jq -nc --arg a "$agent" --argjson v "$argv" \
    '{address:"t1",cwd:"/wt",foreground:{name:$a,cwd:"/wt",argv:$v}}')"
  rows="$(sync_and_rows)"
  [ "$(jq 'length' <<<"$rows")" -eq 0 ] \
    && ok "$agent -- prompt terminal records no row" \
    || bad "$agent -- prompt record: $rows"
done < <(hc_dash_prompt_cases)

echo "== legacy 1.15 row without labels still loads =="
jq -nc '{rows:[{address:"t-old",agent:"grok",session_id:"legacy",cwd:"/x",argv:["grok","--resume","legacy"]}]}' \
  >"$HC_RESUME_RECORD_FILE"
rows="$(hc_resume_read_rows)"
jq -e '.[0].session_id=="legacy" and (.[0]|has("labels")|not)' <<<"$rows" >/dev/null \
  && ok "legacy row without labels key" || bad "legacy load: $rows"

echo "== watcher match keeps the ADR-0019 live-row rule =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",cwd:"/config/wt",
   labels:{"herdr.space":"sp-live","herdr.tab":"tb-live"},
   foreground:{name:"grok",argv:["grok","--resume","sess-w"],cwd:"/config/wt"}}')"
jq -nc '{rows:[{address:"t1",agent:"grok",session_id:"sess-w",cwd:"/config/wt",
  argv:["grok","--resume","sess-w"],labels:{"herdr.space":"sp-saved","herdr.tab":"tb-saved"}}]}' \
  >"$HC_RESUME_RECORD_FILE"
: >"$FIX/fixtures/calls.log"
tick
! grep -q '^run ' "$FIX/fixtures/calls.log" \
  && ok "watcher match keeps the ADR-0019 live-row rule" \
  || bad "watcher relaunched live row: $(tr '\n' ' ' <"$FIX/fixtures/calls.log")"

echo "== large resume row list still relaunches =="
pad_big="$(head -c 1800 /dev/zero | tr '\0' w)"
rows_json="$(python3 -c 'import json,sys
pad=sys.argv[1]
rows=[{"address":"t-%d" % i,"agent":"grok","session_id":"s-%d" % i,"cwd":"/z/%d" % i,
  "argv":["grok","--resume","s-%d" % i, pad]} for i in range(90)]
print(json.dumps({"rows":rows}))' "$pad_big")"
printf '%s' "$rows_json" >"$HC_RESUME_RECORD_FILE"
[ "$(wc -c <"$HC_RESUME_RECORD_FILE")" -ge 128000 ] || bad "resume record fixture too small"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[]}'
tick
grep -q 'run --bg' "$FIX/fixtures/calls.log" \
  && ! echo "$(cat "$FIX/fixtures/calls.log" 2>/dev/null)" | grep -q 'Argument list too long' \
  && ok "large resume row list still relaunches" \
  || bad "large rows tick: $(tr '\n' ' ' <"$FIX/fixtures/calls.log")"

echo "== legacy 1.15 row without labels still revives =="
: >"$FIX/fixtures/calls.log"
: >"$FIX/fixtures/run.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[{address:"t-old",agent:"grok",session_id:"legacy",cwd:"/x",argv:["grok","--resume","legacy"]}]}' \
  >"$HC_RESUME_RECORD_FILE"
tick
grep -q 'run --bg' "$FIX/fixtures/calls.log" \
  && grep -q -- 'grok --resume legacy' "$FIX/fixtures/calls.log" \
  && ok "legacy 1.15 row without labels still revives" \
  || bad "legacy revive calls: $(tr '\n' ' ' <"$FIX/fixtures/calls.log")"

echo "== shell keeps an existing row for relaunch =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","keep-me"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
rows="$(sync_and_rows)"
jq -e '.[0].session_id=="keep-me"' <<<"$rows" >/dev/null \
  && ok "shell keeps prior agent row" \
  || bad "row lost on shell foreground: $rows"

echo "== replacing foreground agent replaces the row =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","one"],cwd:"/a"}}')"
sync_and_rows >/dev/null
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"claude",argv:["claude","--resume","two"],cwd:"/b"}}')"
rows="$(sync_and_rows)"
jq -e '.[0].agent=="claude" and .[0].session_id=="two"' <<<"$rows" >/dev/null \
  && ok "agent replacement updates row" \
  || bad "replacement row: $rows"

echo "== terminal missing from ls keeps row for watcher relaunch =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","gone"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_ls '{"terminals":[]}'
rows="$(sync_and_rows)"
jq -e '.[0].session_id=="gone"' <<<"$rows" >/dev/null \
  && ok "absent terminal keeps row for relaunch" \
  || bad "row dropped when terminal gone: $rows"

echo "== hermes writes no row without binary =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"th"}]}'
write_get th "$(jq -nc '
  {address:"th",foreground:{name:"hermes",argv:["hermes","--resume","x"],cwd:"/"}}')"
rows="$(sync_and_rows)"
[ "$(jq 'length' <<<"$rows")" -eq 0 ] && ok "hermes skipped when binary absent" || bad "hermes row invented: $rows"

echo "== watcher does not start or stop hc server =="
! grep -qE 'server[[:space:]]+(start|stop)' "$DIR/docker/hc-resume-watcher.sh" \
     "$DIR/docker/hc-resume-record.sh" \
  && ok "watcher scripts avoid hc server start/stop" \
  || bad "watcher invokes hc server start/stop"

grep -q 'start_hc_resume_watcher' "$DIR/entrypoint.sh" \
  && grep -q 'hc-resume-watcher' "$DIR/entrypoint.sh" \
  && ok "entrypoint starts hc resume watcher" \
  || bad "entrypoint missing hc resume watcher starter"

grep -q 'postgres_run_as DEV_USER_IDENTITY /usr/local/bin/hc-resume-watcher' "$DIR/entrypoint.sh" \
  && ok "entrypoint starts watcher as dev user" \
  || bad "entrypoint watcher missing dev-user postgres_run_as"

echo "== stopped core keeps rows and skips hc ls =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_ls '{"terminals":[]}'
export HC_RESUME_CORE_RUNNING=0
: >"$FIX/fixtures/ls.log"
rows="$(sync_and_rows)"
ls_calls=$(wc -l <"$FIX/fixtures/ls.log" || echo 0)
jq -e '.[0].session_id=="parked"' <<<"$rows" >/dev/null \
  && [ "$ls_calls" -eq 0 ] \
  && ok "core down leaves record and does not call hc ls" \
  || bad "core down sync (ls=$ls_calls rows=$rows)"

echo "== stopped core watcher tick keeps rows and skips hc client commands =="
: >"$FIX/fixtures/calls.log"
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/send.log"
declare -gA HC_RESUME_PENDING=()
tick
rows="$(hc_resume_read_rows)"
client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
jq -e '.[0].session_id=="parked"' <<<"$rows" >/dev/null \
  && [ "$client_calls" -eq 0 ] \
  && ok "core down tick leaves rows and does not call hc" \
  || bad "core down tick (calls=$client_calls rows=$rows log=$(tr '\n' ' ' <"$FIX/fixtures/calls.log"))"
unset HC_RESUME_CORE_RUNNING
export HC_RESUME_CORE_RUNNING=1
rows="$(sync_and_rows)"
jq -e '.[0].session_id=="parked"' <<<"$rows" >/dev/null \
  && ok "live empty hc list keeps volume rows for watcher" \
  || bad "live empty list wiped rows: $rows"
unset HC_RESUME_CORE_RUNNING
export HC_RESUME_CORE_RUNNING=1

echo "== refresh lock blocks watcher hc client calls =="
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
start_lock_holder "$HC_REFRESH_LOCK_FILE"
lock_holder=$!
wait_lock_holder_ready || bad "refresh lock holder did not take flock"
declare -gA HC_RESUME_PENDING=()
tick
ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
[ "$ls_calls" -eq 0 ] && [ "$client_calls" -eq 0 ] \
  && ok "watcher skips hc client calls while the refresh lock is held" \
  || bad "lock held but hc ran (ls=$ls_calls client=$client_calls)"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true

echo "== watcher tick does nothing under a valid upgrade hold =="
rm -f "$HC_UPGRADE_HOLD_FILE"
printf '%s %s\n' "$(( $(date +%s) + 600 ))" owner-watcher >"$HC_UPGRADE_HOLD_FILE"
write_ls '{"terminals":[]}'
jq -nc '{rows:[{address:"t-dead",agent:"grok",session_id:"s-hold",cwd:"/wt",
  argv:["grok","--resume","s-hold"],labels:{"herdr.space":"spHold","herdr.tab":"tbHold"}}]}' \
  >"$HC_RESUME_RECORD_FILE"
fake_hc_doc_seed "$FIX/fixtures" herdr-app '{"spaces":[]}' 7
record_before="$(cat "$HC_RESUME_RECORD_FILE")"
doc_before="$(cat "$FIX/fixtures/docs/herdr-app.json")"
: >"$FIX/fixtures/calls.log"
: >"$FIX/fixtures/send.log"
: >"$FIX/fixtures/ls.log"
rm -f "$FIX/fixtures/connect.log"
declare -gA HC_RESUME_PENDING=()
hold_err="$FIX/hold-err"
tick 2>"$hold_err"
hold_rc=$?
[ "$hold_rc" -eq 0 ] && [ ! -s "$FIX/fixtures/calls.log" ] \
  && [ ! -s "$FIX/fixtures/send.log" ] && [ ! -s "$FIX/fixtures/ls.log" ] \
  && [ "$(cat "$HC_RESUME_RECORD_FILE")" = "$record_before" ] \
  && [ "$(cat "$FIX/fixtures/docs/herdr-app.json")" = "$doc_before" ] \
  && [ ! -s "$hold_err" ] \
  && ok "watcher tick under a valid upgrade hold does nothing" \
  || bad "hold tick rc=$hold_rc calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log") record_changed=$([ "$(cat "$HC_RESUME_RECORD_FILE")" = "$record_before" ] && echo no || echo yes) err=$(cat "$hold_err" 2>/dev/null)"

echo "== watcher sees no hold and runs again after it is removed =="
rm -f "$HC_UPGRADE_HOLD_FILE"
: >"$FIX/fixtures/calls.log"
declare -gA HC_RESUME_PENDING=()
tick
grep -q '^run ' "$FIX/fixtures/calls.log" \
  && ok "watcher runs again after the hold is removed" \
  || bad "no run after hold removed: $(tr '\n' '|' <"$FIX/fixtures/calls.log")"

for hold_state in expired empty unreadable; do
  rm -f "$HC_UPGRADE_HOLD_FILE"
  case "$hold_state" in
    expired) printf '%s %s\n' "$(( $(date +%s) - 10 ))" owner-old >"$HC_UPGRADE_HOLD_FILE" ;;
    empty) : >"$HC_UPGRADE_HOLD_FILE" ;;
    unreadable) printf '%s %s\n' "$(( $(date +%s) + 600 ))" 'bad/owner' >"$HC_UPGRADE_HOLD_FILE" ;;
  esac
  write_ls '{"terminals":[]}'
  jq -nc '{rows:[{address:"t-dead",agent:"grok",session_id:"s-hold",cwd:"/wt",
    argv:["grok","--resume","s-hold"],labels:{"herdr.space":"spHold","herdr.tab":"tbHold"}}]}' \
    >"$HC_RESUME_RECORD_FILE"
  : >"$FIX/fixtures/calls.log"
  : >"$FIX/fixtures/send.log"
  : >"$FIX/fixtures/ls.log"
  : >"$FIX/fixtures/run.log"
  declare -gA HC_RESUME_PENDING=()
  err_file="$FIX/hold-$hold_state.err"
  tick 2>"$err_file"
  tick 2>>"$err_file"
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  logs="$(grep -c 'ignoring upgrade hold' "$err_file" || true)"
  [ "$runs" -eq 1 ] && [ "$logs" -eq 1 ] \
    && grep -q "ignoring upgrade hold: $hold_state" "$err_file" \
    && ok "watcher ignores a $hold_state hold, logs it once and works again" \
    || bad "$hold_state hold runs=$runs logs=$logs err=$(cat "$err_file" 2>/dev/null) calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done
rm -f "$HC_UPGRADE_HOLD_FILE"
rm -rf "$FIX/fixtures/docs" "$FIX/fixtures/connect.log"

echo "== refresh lock releases after wrapped command's core stays alive =="
: >"$CORE_PIDS_FILE"
rm -f "$HC_REFRESH_LOCK_FILE"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/calls.log"
hc_refresh_lock_with bash -c '. "$1"; fake_core_start "$2"' _ \
  "$DIR/scripts/lib/fake-core-refresh.sh" "$CORE_PIDS_FILE"
fake_core_assert_released "$CORE_PIDS_FILE" "$HC_REFRESH_LOCK_FILE" \
  "$DIR/docker/hc-refresh-lock.sh" "$DIR/docker/hc-resume-record.sh" \
  "$FIX/bin/hc" "$FIX"
[ ! -e "/proc/$$/fd/9" ] \
  && ok "refresh lock probe leaves no fd 9 open in its caller shell" \
  || bad "refresh lock probe left fd 9 open in caller shell"
declare -gA HC_RESUME_PENDING=()
tick
ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
[ "$ls_calls" -ge 1 ] \
  && ok "resume watcher calls hc again after refresh while core is alive" \
  || bad "resume watcher still gated after refresh (ls=$ls_calls)"
: >"$FIX/fixtures/calls.log"
printf '%s' '{"terminals":[{"address":"t1"}]}' | \
  python3 "$DIR/scripts/lib/hc_resume_watcher.py" live-gets >/dev/null
get_calls=$(grep -cE '^get ' "$FIX/fixtures/calls.log" 2>/dev/null) || get_calls=0
[ "${get_calls:-0}" -ge 1 ] \
  && ok "python resume client reaches hc after refresh while core is alive" \
  || bad "python resume client still gated after refresh (gets=$get_calls)"
cleanup_recorded_pids "$CORE_PIDS_FILE"
: >"$CORE_PIDS_FILE"

echo "== refresh lock defaults under /config for dev-user observation =="
grep -q '/config/.dev-server/hc-refresh-v2.lock' "$DIR/docker/hc-refresh-lock.sh" \
  && ok "refresh lock defaults under the volume" \
  || bad "refresh lock not under /config"

echo "== root-created idle refresh lock is free for the watcher =="
LOCK_ROOT_FIX="$FIX/lock-root-idle"
mkdir -p "$LOCK_ROOT_FIX"
ROOT_IDLE_LOCK="$LOCK_ROOT_FIX/hc-refresh-v2.lock"
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
export HC_REFRESH_LOCK_FILE="$ROOT_IDLE_LOCK"
if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  sudo rm -f "$ROOT_IDLE_LOCK" 2>/dev/null || true
  sudo touch "$ROOT_IDLE_LOCK"
  sudo chown root:root "$ROOT_IDLE_LOCK"
  sudo chmod 0644 "$ROOT_IDLE_LOCK"
  declare -gA HC_RESUME_PENDING=()
  tick
  ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
  client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
  sudo rm -f "$ROOT_IDLE_LOCK" 2>/dev/null || true
  [ "$ls_calls" -ge 1 ] || [ "$client_calls" -ge 1 ] \
    && ok "watcher runs hc client calls past a root-owned idle lock" \
    || bad "root-owned idle lock blocked hc (ls=$ls_calls client=$client_calls)"
else
  # Simulate production: readable, not openable RW, no flock.
  touch "$ROOT_IDLE_LOCK"
  chmod 0444 "$ROOT_IDLE_LOCK" 2>/dev/null || true
  if exec 9<>"$ROOT_IDLE_LOCK" 2>/dev/null; then
    exec 9<&-
    skipd "root-owned idle lock fixture (lock openable as test user)"
  else
    declare -gA HC_RESUME_PENDING=()
    tick
    ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
    client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
    rm -f "$ROOT_IDLE_LOCK"
    [ "$ls_calls" -ge 1 ] || [ "$client_calls" -ge 1 ] \
      && ok "watcher runs hc client calls past an unopenable idle lock" \
      || bad "unopenable idle lock blocked hc (ls=$ls_calls client=$client_calls)"
  fi
fi
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"

echo "== idle unreadable refresh lock with no flock is free =="
# shellcheck disable=SC1091
. "$DIR/docker/hc-refresh-lock.sh"
IDLE_000_LOCK="$FIX/idle-000.lock"
touch "$IDLE_000_LOCK"
chmod 000 "$IDLE_000_LOCK" 2>/dev/null || true
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
export HC_REFRESH_LOCK_FILE="$IDLE_000_LOCK"
if hc_refresh_lock_active; then
  bad "idle mode 000 lock with no flock counts as held"
else
  declare -gA HC_RESUME_PENDING=()
  tick
  ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
  client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
  [ "$ls_calls" -ge 1 ] || [ "$client_calls" -ge 1 ] \
    && ok "watcher runs hc client calls past an idle unreadable lock" \
    || bad "idle unreadable lock blocked hc (ls=$ls_calls client=$client_calls)"
fi
rm -f "$IDLE_000_LOCK"
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"

echo "== refresh lock probe outcomes are named =="
PROBE_FIX="$FIX/lock-probe"
mkdir -p "$PROBE_FIX"
PROBE_FREE_LOCK="$PROBE_FIX/free.lock"
: > "$PROBE_FREE_LOCK"
probe_free="$(_hc_refresh_lock_probe "$PROBE_FREE_LOCK")"
[ "$probe_free" = free ] \
  && ok "free lock probe reports free" \
  || bad "free lock probe outcome: '$probe_free'"
PROBE_HELD_LOCK="$PROBE_FIX/held.lock"
: > "$PROBE_HELD_LOCK"
start_lock_holder "$PROBE_HELD_LOCK"
lock_holder=$!
wait_lock_holder_ready || bad "held lock holder did not take flock"
probe_held="$(_hc_refresh_lock_probe "$PROBE_HELD_LOCK")"
[ "$probe_held" = held ] \
  && ok "held lock probe reports held" \
  || bad "held lock probe outcome: '$probe_held'"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true
PROBE_UNOPENABLE="$PROBE_FIX/missing-dir/hc-refresh-v2.lock"
probe_unopenable="$(_hc_refresh_lock_probe "$PROBE_UNOPENABLE")"
[ "$probe_unopenable" = unopenable ] \
  && ok "unopenable lock probe reports unopenable" \
  || bad "unopenable lock probe outcome: '$probe_unopenable'"
if HC_REFRESH_LOCK_FILE="$PROBE_UNOPENABLE" hc_refresh_lock_active; then
  bad "missing lock file counts as held"
else
  ok "missing lock file does not block watcher"
fi

echo "== inherited-fd helpers take proc root only as an explicit parameter =="
PROC_FIX="$FIX/proc-root-hook"
mkdir -p "$PROC_FIX/proc/501/fd"
PROC_LOCK="$PROC_FIX/hc-refresh-v2.lock"
: > "$PROC_LOCK"
PROC_INO="$(stat -c '%i' "$PROC_LOCK")"
ln -s "$PROC_LOCK" "$PROC_FIX/proc/501/fd/9"
printf '1: FLOCK  ADVISORY  WRITE 999999 00:00:%s 0 EOF\n' "$PROC_INO" > "$PROC_FIX/proc/locks"
if HC_REFRESH_LOCK_PROC_ROOT="$PROC_FIX/proc" _hc_refresh_lock_held_by_open_fd "$PROC_LOCK"; then
  bad "open-fd helper still reads HC_REFRESH_LOCK_PROC_ROOT"
else
  ok "open-fd helper ignores HC_REFRESH_LOCK_PROC_ROOT"
fi
if HC_REFRESH_LOCK_PROC_ROOT="$PROC_FIX/proc" _hc_refresh_lock_inherited_fd_pid "$PROC_LOCK" >/dev/null 2>&1; then
  bad "inherited-fd helper still reads HC_REFRESH_LOCK_PROC_ROOT"
else
  ok "inherited-fd helper ignores HC_REFRESH_LOCK_PROC_ROOT"
fi
if _hc_refresh_lock_held_by_open_fd "$PROC_LOCK" "$PROC_FIX/proc"; then
  ok "open-fd helper accepts explicit proc root"
else
  bad "open-fd helper did not find live open fd via explicit proc root"
fi
proc_holder="$(_hc_refresh_lock_inherited_fd_pid "$PROC_LOCK" "$PROC_FIX/proc" 2>/dev/null || true)"
[ "$proc_holder" = 999999 ] \
  && ok "inherited-fd helper accepts explicit proc root" \
  || bad "inherited-fd helper explicit proc root pid: '$proc_holder'"

echo "== unopenable refresh lock while flock held blocks watcher =="
: >"$FIX/fixtures/ls.log"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","parked"],cwd:"/config"}}')"
chmod 600 "$HC_REFRESH_LOCK_FILE" 2>/dev/null || touch "$HC_REFRESH_LOCK_FILE"
start_lock_holder "$HC_REFRESH_LOCK_FILE"
lock_holder=$!
wait_lock_holder_ready || bad "unopenable lock holder did not take flock"
chmod 000 "$HC_REFRESH_LOCK_FILE" 2>/dev/null || true
declare -gA HC_RESUME_PENDING=()
tick
ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
client_calls=$(wc -l <"$FIX/fixtures/calls.log" | tr -d ' ')
[ "$ls_calls" -eq 0 ] && [ "$client_calls" -eq 0 ] \
  && ok "watcher skips hc while flock held on an unopenable lock file" \
  || bad "unopenable lock held but hc ran (ls=$ls_calls client=$client_calls)"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true
chmod 600 "$HC_REFRESH_LOCK_FILE" 2>/dev/null || true

echo "== live emit honors lock and down core =="
export HC_LIVE_SPY_LOG="$FIX/live-hc-spy.log"
: >"$HC_LIVE_SPY_LOG"
cat >"$FIX/bin/hc-live-spy" <<'SPY'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HC_LIVE_SPY_LOG:?}"
case "$1" in
  get) printf '%s\n' '{"address":"t5","rows":24,"cols":80}'
    exit 0 ;;
  attach) exit 0 ;;
esac
exit 1
SPY
chmod +x "$FIX/bin/hc-live-spy"
: >"$HC_REFRESH_LOCK_FILE"
export HC_RESUME_HC="$FIX/bin/hc-live-spy"
export HC_RESUME_CORE_RUNNING=1
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
hc_resume_write_rows "$(jq -nc '[{address:"t5",agent:"grok",session_id:"s",cwd:"/c",argv:["grok","--resume","s"]}]')"
export HC_RESUME_CORE_RUNNING=1
hc_resume_emit_argv t5 "grok --resume s" >/dev/null 2>&1 || true
live_calls=$(wc -l <"$HC_LIVE_SPY_LOG" | tr -d ' ')
[ "$live_calls" -ge 1 ] \
  && ok "live emit reaches hc on the non-fixture path when core is up and lock is free" \
  || bad "live emit baseline (calls=$live_calls)"
: >"$HC_LIVE_SPY_LOG"
start_lock_holder "$HC_REFRESH_LOCK_FILE"
lock_holder=$!
wait_lock_holder_ready || bad "live emit lock holder did not take flock"
hc_resume_emit_argv t5 "grok --resume s" >/dev/null 2>&1 || true
live_calls=$(wc -l <"$HC_LIVE_SPY_LOG" | tr -d ' ')
[ "$live_calls" -eq 0 ] \
  && ok "live emit skips hc while the refresh lock is held" \
  || bad "live emit during lock (calls=$live_calls)"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true
: >"$HC_LIVE_SPY_LOG"
export HC_RESUME_CORE_RUNNING=0
hc_resume_emit_argv t5 "grok --resume s" >/dev/null 2>&1 || true
live_calls=$(wc -l <"$HC_LIVE_SPY_LOG" | tr -d ' ')
[ "$live_calls" -eq 0 ] \
  && ok "live emit skips hc while the core is down" \
  || bad "live emit while core down (calls=$live_calls)"
export HC_RESUME_HC="$FIX/bin/hc"
export HC_RESUME_CORE_RUNNING=1

echo "== live-gets skips hc get while the refresh lock is held =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","s"],cwd:"/c"}}')"
: >"$FIX/fixtures/calls.log"
export HC_RESUME_HC="$FIX/bin/hc"
: >"$HC_REFRESH_LOCK_FILE"
start_lock_holder "$HC_REFRESH_LOCK_FILE"
lock_holder=$!
wait_lock_holder_ready || bad "live-gets lock holder did not take flock"
printf '%s' '{"terminals":[{"address":"t1"}]}' | python3 "$DIR/scripts/lib/hc_resume_watcher.py" live-gets >/dev/null
get_calls=$(grep -cE '^get ' "$FIX/fixtures/calls.log" 2>/dev/null) || get_calls=0
[ "${get_calls:-0}" -eq 0 ] \
  && ok "live-gets skips hc get while the refresh lock is held" \
  || bad "live-gets during lock (get_calls=$get_calls log=$(tr '\n' '|' <"$FIX/fixtures/calls.log"))"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true

echo "== live-gets skips hc get while the core is down =="
: >"$FIX/fixtures/calls.log"
export HC_RESUME_CORE_RUNNING=0
printf '%s' '{"terminals":[{"address":"t1"}]}' | python3 "$DIR/scripts/lib/hc_resume_watcher.py" live-gets >/dev/null
get_calls=$(grep -cE '^get ' "$FIX/fixtures/calls.log" 2>/dev/null) || get_calls=0
[ "${get_calls:-0}" -eq 0 ] \
  && ok "live-gets skips hc get while the core is down" \
  || bad "live-gets while core down (get_calls=$get_calls log=$(tr '\n' '|' <"$FIX/fixtures/calls.log"))"
export HC_RESUME_CORE_RUNNING=1

echo "== production live-gets skips hc get while the refresh lock is held =="
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(jq -nc '
  {address:"t1",foreground:{name:"grok",argv:["grok","--resume","s"],cwd:"/c"}}')"
: >"$FIX/fixtures/calls.log"
export HC_RESUME_HC="$FIX/bin/hc"
: >"$HC_REFRESH_LOCK_FILE"
start_lock_holder "$HC_REFRESH_LOCK_FILE"
lock_holder=$!
wait_lock_holder_ready || bad "production live-gets lock holder did not take flock"
(
  unset HC_RESUME_WATCHER_LIB HC_RESUME_REFRESH_LOCK_LIB
  printf '%s' '{"terminals":[{"address":"t1"}]}' | python3 "$DIR/scripts/lib/hc_resume_watcher.py" live-gets >/dev/null
)
get_calls=$(grep -cE '^get ' "$FIX/fixtures/calls.log" 2>/dev/null) || get_calls=0
[ "${get_calls:-0}" -eq 0 ] \
  && ok "production live-gets skips hc get while the refresh lock is held" \
  || bad "production live-gets during lock (get_calls=$get_calls log=$(tr '\n' '|' <"$FIX/fixtures/calls.log"))"
release_lock_holder
wait "$lock_holder" 2>/dev/null || true

echo "== production live-gets skips hc get while the core is down =="
: >"$FIX/fixtures/calls.log"
export HC_RESUME_CORE_RUNNING=0
(
  unset HC_RESUME_WATCHER_LIB HC_RESUME_REFRESH_LOCK_LIB
  printf '%s' '{"terminals":[{"address":"t1"}]}' | python3 "$DIR/scripts/lib/hc_resume_watcher.py" live-gets >/dev/null
)
get_calls=$(grep -cE '^get ' "$FIX/fixtures/calls.log" 2>/dev/null) || get_calls=0
[ "${get_calls:-0}" -eq 0 ] \
  && ok "production live-gets skips hc get while the core is down" \
  || bad "production live-gets while core down (get_calls=$get_calls log=$(tr '\n' '|' <"$FIX/fixtures/calls.log"))"
export HC_RESUME_CORE_RUNNING=1

echo "== labeled shell without foreground is recorded =="
write_ls '{"terminals":[{"address":"t-sh"}]}'
write_get t-sh "$(jq -nc '
  {address:"t-sh",cwd:"/wt",labels:{"herdr.space":"sp-shell","herdr.tab":"tb-sh"},argv:["bash"]}')"
jq -nc '{rows:[]}' >"$HC_RESUME_RECORD_FILE"
rows="$(sync_and_rows)"
jq -e 'length == 1 and .[0].agent == "shell" and .[0].labels["herdr.space"] == "sp-shell"' <<<"$rows" >/dev/null \
  && ok "labeled shell without foreground is recorded" \
  || bad "labeled shell no fg rows=$rows"

echo "== resume agent without foreground is recorded =="
write_ls '{"terminals":[{"address":"t-ag"}]}'
write_get t-ag "$(jq -nc '
  {address:"t-ag",cwd:"/wt",argv:["grok","--resume","s-nofg"]}')"
jq -nc '{rows:[]}' >"$HC_RESUME_RECORD_FILE"
rows="$(sync_and_rows)"
jq -e 'length == 1 and .[0].agent == "grok" and .[0].session_id == "s-nofg"' <<<"$rows" >/dev/null \
  && ok "resume agent without foreground is recorded" \
  || bad "resume agent no fg rows=$rows"

echo "== watcher tick updates the resume record from a live hc list =="
if ! command -v python3 >/dev/null 2>&1; then
  skipd "live hc list tick (python3 not available)"
else
  unset HC_RESUME_CORE_RUNNING
  sock="$FIX/.local/state/herdr-core/default/default.sock"
  mkdir -p "$(dirname "$sock")"
  python3 - "$sock" <<'PY' &
import os, socket, sys, time
path = sys.argv[1]
try:
    os.unlink(path)
except FileNotFoundError:
    pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
while True:
    time.sleep(3600)
PY
  listener_pid=$!
  ready=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if [ -S "$sock" ] && awk -v sock="$sock" '$4 == "00010000" && $6 == "01" && $NF == sock { found = 1 } END { exit !found }' /proc/net/unix; then
      ready=1
      break
    fi
    sleep 0.05
  done
  if [ "$ready" -ne 1 ]; then
    bad "live socket listener did not appear"
  else
    jq -nc '{rows:[
      {address:"t-live",agent:"claude",session_id:"old",cwd:"/old",argv:["claude","--resume","old"]}
    ]}' >"$HC_RESUME_RECORD_FILE"
    write_ls '{"terminals":[{"address":"t-live"}]}'
    write_get t-live "$(jq -nc '{address:"t-live",cwd:"/config/wt",foreground:{name:"grok",cwd:"/config/wt",argv:["grok","--resume","live-1"]}}')"
    : >"$FIX/fixtures/ls.log"
    : >"$FIX/fixtures/send.log"
    declare -gA HC_RESUME_PENDING=()
    tick
    ls_calls=$(wc -l <"$FIX/fixtures/ls.log" | tr -d ' ')
    rows="$(hc_resume_read_rows)"
    jq -e 'length==1 and .[0].address=="t-live" and .[0].agent=="grok" and .[0].session_id=="live-1" and .[0].cwd=="/config/wt" and .[0].argv==["grok","--resume","live-1"]' <<<"$rows" >/dev/null \
      && [ "$ls_calls" -ge 1 ] \
      && ok "tick follows live hc list without a core-up override" \
      || bad "live list tick (ls=$ls_calls rows=$rows)"
  fi
  kill "$listener_pid" 2>/dev/null || true
  wait "$listener_pid" 2>/dev/null || true
  listener_pid=
  export HC_RESUME_CORE_RUNNING=1
fi

# Type bytes into a live hc terminal through hc attach. Payload is base64 so
# a draft can include a carriage return or the detach byte.
live_type() {
  python3 - "$1" "$2" << 'PY'
import base64, fcntl, json, os, pty, select, struct, subprocess, sys, termios, time
addr = sys.argv[1]
payload = base64.b64decode(sys.argv[2])
info = json.loads(subprocess.check_output(["hc", "get", addr, "--json"]))
rows, cols = int(info["rows"]), int(info["cols"])
addr = info["address"]
pid, fd = pty.fork()
if pid == 0:
    os.environ.pop("HC_TERMINAL_ID", None)
    os.environ.pop("HC_TERMINAL_SOCKET", None)
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    os.execvp("hc", ["hc", "attach", addr])
time.sleep(0.15)
os.write(fd, payload)
deadline = time.time() + 2
buf = b""
while time.time() < deadline:
    ready, _, _ = select.select([fd], [], [], 0.05)
    if not ready:
        continue
    try:
        chunk = os.read(fd, 8192)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if b"detached" in buf:
        break
os.close(fd)
_, status = os.waitpid(pid, 0)
if not (os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0):
    sys.stderr.write(buf.decode("utf-8", "replace")[-400:] + "\n")
    sys.exit(1)
PY
}

echo "== emit submits during an unfinished draft and the quiet pause =="
if ! command -v hc >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  skipd "live draft submit (hc or python3 not installed)"
else
  saved_hc_resume_hc="$HC_RESUME_HC"
  LIVE_BASE="$(mktemp -d /tmp/test-hc-resume-live.XXXXXX)"
  LIVE_HOME="$LIVE_BASE/home"
  LIVE_SESSION="resume-live-$$"
  mkdir -p "$LIVE_HOME" "$LIVE_BASE/config" "$LIVE_BASE/state" "$LIVE_BASE/cache" \
    "$LIVE_BASE/run" "$LIVE_BASE/data" "$LIVE_BASE/work"
  export HOME="$LIVE_HOME"
  export XDG_CONFIG_HOME="$LIVE_BASE/config"
  export XDG_STATE_HOME="$LIVE_BASE/state"
  export XDG_CACHE_HOME="$LIVE_BASE/cache"
  export XDG_RUNTIME_DIR="$LIVE_BASE/run"
  export XDG_DATA_HOME="$LIVE_BASE/data"
  export HC_SESSION="$LIVE_SESSION"
  export HC_SOCKET="$LIVE_BASE/run/core.sock"
  unset HC_TERMINAL_ID HC_TERMINAL_SOCKET || true
  export HC_RESUME_HC="$(command -v hc)"
  if hc server start >/dev/null 2>&1; then
    run_json="$(hc run --bg --cwd "$LIVE_BASE/work" sh -c 'IFS= read -r line; printf "%s\n" "$line" > draft-out.txt; sleep 30')"
    draft_addr="$(jq -r '.address' <<<"$run_json")"
    live_type "$draft_addr" "$(printf 'DRAFT\034' | base64 -w0)"
    timeout 2 bash -c '
      set -u
      # shellcheck disable=SC1090
      . "$1"
      hc_resume_emit_argv "$2" "$3"
    ' _ "$DIR/docker/hc-resume-record.sh" "$draft_addr" "grok --resume sess-live" || draft_rc=$?
    draft_rc=${draft_rc:-0}
    draft_line=""
    [ -f "$LIVE_BASE/work/draft-out.txt" ] && draft_line="$(cat "$LIVE_BASE/work/draft-out.txt")"
    if [ "$draft_line" = "grok --resume sess-live" ]; then
      ok "unfinished draft runs the saved argv alone"
    else
      bad "draft submit (timeout=$draft_rc line=$(printf %q "$draft_line"))"
    fi

    run_json="$(hc run --bg --cwd "$LIVE_BASE/work" sh -c 'IFS= read -r line; printf "%s\n" "$line" > quiet-out.txt; sleep 30')"
    quiet_addr="$(jq -r '.address' <<<"$run_json")"
    # A key and a backspace leave no draft, and the quiet pause is still running.
    live_type "$quiet_addr" "$(printf 'x\177\034' | base64 -w0)"
    timeout 2 bash -c '
      set -u
      # shellcheck disable=SC1090
      . "$1"
      hc_resume_emit_argv "$2" "$3"
    ' _ "$DIR/docker/hc-resume-record.sh" "$quiet_addr" "grok --resume sess-quiet" || quiet_rc=$?
    quiet_rc=${quiet_rc:-0}
    quiet_line=""
    [ -f "$LIVE_BASE/work/quiet-out.txt" ] && quiet_line="$(cat "$LIVE_BASE/work/quiet-out.txt")"
    if [ "$quiet_line" = "grok --resume sess-quiet" ]; then
      ok "quiet pause receives the saved argv without waiting it out"
    else
      bad "quiet submit (timeout=$quiet_rc line=$(printf %q "$quiet_line"))"
    fi
  else
    bad "live hc core did not start"
  fi
  live_stop
  export HC_RESUME_HC="$saved_hc_resume_hc"
  export HC_RESUME_HOME="$FIX"
  unset HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR XDG_DATA_HOME HC_SESSION HC_SOCKET || true
fi

# Real hc restart cases. An isolated core under one mktemp dir, the
# recipe of the draft submit cases above. The watcher runs as the image runs
# it: docker/hc-resume-watcher.sh --once. A restart SIGKILLs the core, its
# holders and its terminals (what a container recreate does), then starts a
# fresh core on the same state dir.
if ! command -v hc >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 \
   || ! command -v cc >/dev/null 2>&1; then
  skipd "real hc restart cases (hc, python3 or cc not installed)"
else
  LIVE_BASE="$(mktemp -d /tmp/test-hc-resume-rs.XXXXXX)"
  LIVE_HOME="$LIVE_BASE/home"
  LIVE_SESSION="resume-rs-$$"
  mkdir -p "$LIVE_HOME" "$LIVE_BASE/config" "$LIVE_BASE/state" "$LIVE_BASE/cache" \
    "$LIVE_BASE/run" "$LIVE_BASE/data" "$LIVE_BASE/w1" "$LIVE_BASE/w2" "$LIVE_BASE/bin"
  printf '#include <unistd.h>\nint main(void){for(;;)pause();}\n' >"$LIVE_BASE/bin/claude.c"
  cc -o "$LIVE_BASE/bin/claude" "$LIVE_BASE/bin/claude.c"
  stub="$LIVE_BASE/bin/claude"
  # The core and its holder take the cwd of the hc call that starts them;
  # both hc entry points cd into the test dir so the restart can check
  # that every pid it kills belongs to this test.
  rs_hc() {
    (cd "$LIVE_BASE" && env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \
      HOME="$LIVE_HOME" XDG_CONFIG_HOME="$LIVE_BASE/config" \
      XDG_STATE_HOME="$LIVE_BASE/state" XDG_CACHE_HOME="$LIVE_BASE/cache" \
      XDG_RUNTIME_DIR="$LIVE_BASE/run" XDG_DATA_HOME="$LIVE_BASE/data" \
      HC_SESSION="$LIVE_SESSION" HC_SOCKET="$LIVE_BASE/run/core.sock" hc "$@")
  }
  # The watcher's hc: logs each call, then runs the isolated core's hc.
  cat >"$LIVE_BASE/hcw" <<HCW
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$LIVE_BASE/hc-calls.log"
cd "$LIVE_BASE" || exit 1
exec env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET \\
  HOME="$LIVE_HOME" XDG_CONFIG_HOME="$LIVE_BASE/config" \\
  XDG_STATE_HOME="$LIVE_BASE/state" XDG_CACHE_HOME="$LIVE_BASE/cache" \\
  XDG_RUNTIME_DIR="$LIVE_BASE/run" XDG_DATA_HOME="$LIVE_BASE/data" \\
  HC_SESSION="$LIVE_SESSION" HC_SOCKET="$LIVE_BASE/run/core.sock" hc "\$@"
HCW
  chmod +x "$LIVE_BASE/hcw"
  rs_record="$LIVE_BASE/record.json"
  rs_tick() {
    HC_RESUME_HC="$LIVE_BASE/hcw" HC_RESUME_RECORD_FILE="$rs_record" \
      HC_RESUME_HOME="$LIVE_HOME" HC_RESUME_CORE_RUNNING=1 \
      bash "$DIR/docker/hc-resume-watcher.sh" --once >/dev/null 2>&1
    sleep 1
  }
  # One JSON line per live terminal: address, argv, cwd, labels.
  rs_live() {
    rs_hc ls --json | jq -r '.terminals[].address' | while read -r a; do
      rs_hc get "$a" --json | jq -c '{address,argv:(.foreground.argv // .argv),
        cwd:(.foreground.cwd // .cwd),labels:(.labels // {})}'
    done
  }
  rs_restart() {
    local st pids p
    st="$(rs_hc server status --json)"
    pids="$(jq -r '.pid, (.holders[]?.pid)' <<<"$st") $(rs_hc ls --json \
      | jq -r '.terminals[].address' | while read -r a; do rs_hc get "$a" --json | jq -r .pid; done)"
    for p in $pids; do
      case "$(readlink "/proc/$p/cwd" 2>/dev/null)" in
        "$LIVE_BASE"*) ;;
        *) echo "pid $p is not under $LIVE_BASE; not killed" >&2; return 1 ;;
      esac
    done
    # shellcheck disable=SC2086
    kill -9 $pids
    sleep 1
    rs_hc server start >/dev/null 2>&1
    sleep 1
  }
  rs_reset() {
    rs_hc ls --json | jq -r '.terminals[].address' | while read -r a; do
      rs_hc kill "$a" >/dev/null 2>&1 || true
    done
    sleep 0.5
    rm -f "$rs_record"
    : >"$LIVE_BASE/hc-calls.log"
  }
  if rs_hc server start >/dev/null 2>&1; then
    echo "== agent row comes back after a core restart =="
    rs_reset
    rs_hc run --bg --outlive-parent --label herdr.space=spC --label herdr.tab=tbC \
      --cwd "$LIVE_BASE/w2" -- "$stub" --resume sess-2 >/dev/null
    sleep 1
    rs_tick
    rs_restart
    rs_tick
    live="$(rs_live)"
    n="$(grep -c . <<<"$live" || true)"
    [ "$n" -eq 1 ] && jq -se --arg stub "$stub" --arg cwd "$LIVE_BASE/w2" '
        .[0].argv == [$stub,"--resume","sess-2"] and .[0].cwd == $cwd
        and .[0].labels["herdr.space"] == "spC" and .[0].labels["herdr.tab"] == "tbC"' \
        <<<"$live" >/dev/null \
      && ok "agent row comes back after a core restart" \
      || bad "agent restart (n=$n live=$live calls=$(tr '\n' '|' <"$LIVE_BASE/hc-calls.log"))"

    echo "== second restart launches each row once =="
    rs_reset
    rs_hc run --bg --outlive-parent --label herdr.space=spC --label herdr.tab=tbC \
      --cwd "$LIVE_BASE/w2" -- "$stub" --resume sess-2 >/dev/null
    rs_hc run --bg --outlive-parent --label herdr.space=spR \
      --cwd "$LIVE_BASE/w1" -- bash >/dev/null
    sleep 1
    rs_tick
    rs_restart
    rs_tick
    rs_restart
    rs_tick
    live="$(rs_live)"
    n="$(grep -c . <<<"$live" || true)"
    tabs="$(jq -r '.labels["herdr.tab"] // empty' <<<"$live" | sort -u | grep -c . || true)"
    [ "$n" -eq 2 ] && [ "$tabs" -eq 2 ] \
      && ok "second restart launches each row once" \
      || bad "second restart (n=$n tabs=$tabs live=$live)"

    echo "== closed shell stays closed =="
    rs_reset
    rs_hc run --bg --outlive-parent --label herdr.space=spZ --label herdr.tab=tbZ \
      --cwd "$LIVE_BASE/w1" -- bash >/dev/null
    sleep 1
    rs_tick
    recorded="$(jq '.rows | length' "$rs_record" 2>/dev/null || echo 0)"
    x="$(rs_hc ls --json | jq -r '.terminals[0].address')"
    rs_hc kill "$x" >/dev/null 2>&1
    sleep 0.5
    rs_tick
    rs_tick
    n="$(rs_hc ls --json | jq '.terminals | length')"
    rows_left="$(jq '.rows | length' "$rs_record" 2>/dev/null || echo missing)"
    [ "$recorded" -eq 1 ] && [ "$n" -eq 0 ] && [ "$rows_left" = 0 ] \
      && ok "closed shell stays closed" \
      || bad "closed shell (recorded=$recorded live=$n rows=$rows_left)"

    echo "== ordinary tick does not relabel =="
    rs_reset
    rs_hc run --bg --outlive-parent --cwd "$LIVE_BASE/w2" -- "$stub" --resume sess-9 >/dev/null
    rs_hc run --bg --outlive-parent --label herdr.space=spQ --cwd "$LIVE_BASE/w1" -- bash >/dev/null
    sleep 1
    before="$(rs_live | jq -sc 'sort_by(.address) | map({address,labels})')"
    rs_tick
    after="$(rs_live | jq -sc 'sort_by(.address) | map({address,labels})')"
    labels_called="$(grep -c '^label ' "$LIVE_BASE/hc-calls.log" || true)"
    runs="$(grep -c '^run ' "$LIVE_BASE/hc-calls.log" || true)"
    [ "$before" = "$after" ] && [ "$labels_called" -eq 0 ] && [ "$runs" -eq 0 ] \
      && ok "ordinary tick does not relabel" \
      || bad "relabel (before=$before after=$after label=$labels_called run=$runs)"

    echo "== watcher-restored terminals satisfy N/N =="
    rs_reset
    # docker as the product calls it: exec reaches the isolated core's hc.
    mkdir -p "$LIVE_BASE/dbin" "$LIVE_BASE/bk" "$LIVE_BASE/vol"
    cat >"$LIVE_BASE/dbin/docker" <<DOCKER
#!/usr/bin/env bash
LIVE_BASE='$LIVE_BASE'
case "\$1" in
  exec)
    shift
    while [ \$# -gt 0 ]; do
      case "\$1" in
        -u) shift 2 ;;
        -e) export "\$2"; shift 2 ;;
        -w) shift 2 ;;
        -i|-d) shift ;;
        *) break ;;
      esac
    done
  c="\$1"; shift
    case "\$1" in
      hc) shift; exec "\$LIVE_BASE/hcw" "\$@" ;;
      bash) shift; exec bash "\$@" ;;
      ps) echo "sshd -D" ;;
      test) exit 0 ;;
    esac
    exit 0 ;;
  top) echo "PID ARGS" ;;
  inspect)
    shift
    if [ "\${1:-}" = -f ]; then
      shift
      tmpl="\${1:-}"
      case "\$tmpl" in
        *Mounts*Destination*|*"/config"*)
          echo "\$LIVE_BASE/vol"
          ;;
        *StartedAt*)
          date -u +%Y-%m-%dT%H:%M:%SZ
          ;;
        *Config.Env*)
          printf 'DEVSERVER_USER=dev\n'
          ;;
        *)
          echo "\$LIVE_BASE/vol"
          ;;
      esac
      exit 0
    fi
    printf '{}\n'
    exit 0
    ;;
esac
exit 0
DOCKER
    chmod +x "$LIVE_BASE/dbin/docker"
    rs_hc run --bg --outlive-parent --label herdr.space=spA --label herdr.tab=tbA --label "where=w2 / 1" \
      --cwd "$LIVE_BASE/w2" -- "$stub" --resume sess-nn >/dev/null
    rs_hc run --bg --outlive-parent --label herdr.space=spS --label "where=w1 / 1" \
      --cwd "$LIVE_BASE/w1" -- bash >/dev/null
    sleep 1
    rs_tick
    nn_rc=0
    # Snapshot with the product, restart the core, tick, then the product N/N.
    nn_out="$(
      export PATH="$LIVE_BASE/dbin:$PATH" UPGRADE_NO_SUDO=1 UPGRADE_HOST_PROC="$LIVE_BASE/noproc"
      HC_RESUME_CORE_RUNNING=1
      UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
      HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
      . "$DIR/scripts/lib/agent-upgrade.sh"
      . "$DIR/scripts/lib/deploy-snapshot-guard.sh"
      upgrade_collect_snapshot rs-box dev "$LIVE_BASE/bk" nn "[]" >/dev/null || exit 90
      rs_restart || exit 91
      rs_tick
      DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 deploy_snapshot_post_verify rs-box dev "$DIR" "$LIVE_BASE/bk"
    ) 2>&1)" || nn_rc=$?
    snap_rows="$(jq '.agents | length' "$LIVE_BASE/bk/agents.json" 2>/dev/null || echo 0)"
    live="$(rs_live)"
    n="$(grep -c . <<<"$live" || true)"
    [ "$nn_rc" -eq 0 ] && [ "$snap_rows" -eq 2 ] && [ "$n" -eq 2 ] \
      && ok "watcher-restored terminals satisfy N/N" \
      || bad "restored N/N (rc=$nn_rc rows=$snap_rows n=$n out=$nn_out live=$live)"
    rs_reset
  else
    bad "isolated hc core for restart cases did not start"
  fi
  live_stop
fi

grep -q 'hc attach' "$DIR/docker/hc-resume-record.sh" \
  && ok "library documents hc attach draft submit" \
  || bad "missing hc attach emit note in hc-resume-record.sh"

echo "== shell foreground emits saved argv once =="
: >"$FIX/fixtures/send.log"
HC_RESUME_PENDING=()
write_ls '{"terminals":[{"address":"t5"}]}'
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"grok",argv:["grok","--resume","sess-5"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
tick
grep -q $'t5\tgrok --resume sess-5' "$FIX/fixtures/send.log" \
  && ok "watcher attach emit with saved argv" \
  || bad "send log: $(cat "$FIX/fixtures/send.log" 2>/dev/null || true)"
tick
send_lines=$(grep -c $'^t5\t' "$FIX/fixtures/send.log" || true)
[ "$send_lines" -eq 1 ] \
  && ok "second look at same shell sends nothing more" \
  || bad "second send count ($send_lines)"

echo "== known agent foreground emits nothing =="
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"grok",argv:["grok","--resume","sess-5"],cwd:"/config"}}')"
tick
send_lines=$(grep -c $'^t5\t' "$FIX/fixtures/send.log" || true)
[ "$send_lines" -eq 1 ] \
  && ok "agent foreground skips emit" \
  || bad "emit while agent fg (sends=$send_lines)"

echo "== other program foreground waits =="
: >"$FIX/fixtures/send.log"
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"vim",argv:["vim"],cwd:"/config"}}')"
declare -gA HC_RESUME_PENDING=()
tick
send_lines=$(grep -c $'^t5\t' "$FIX/fixtures/send.log" || true)
[ "$send_lines" -eq 0 ] \
  && ok "non-shell non-agent foreground waits" \
  || bad "unexpected send on vim fg"

echo "== failed send does not retry on another tick =="
: >"$FIX/fixtures/send.log"
export HC_FIXTURE_SEND_RC=1
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
declare -gA HC_RESUME_PENDING=()
hc_resume_watcher_tick HC_RESUME_PENDING
hc_resume_watcher_tick HC_RESUME_PENDING
send_lines=$(grep -c $'^t5\t' "$FIX/fixtures/send.log" || true)
unset HC_FIXTURE_SEND_RC
[ "$send_lines" -eq 1 ] \
  && ok "failed argv does not retry while shell stays" \
  || bad "retry count ($send_lines)"

echo "== pending clears when agent becomes foreground =="
: >"$FIX/fixtures/send.log"
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"grok",argv:["grok","--resume","sess-5"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
declare -gA HC_RESUME_PENDING=()
hc_resume_watcher_tick HC_RESUME_PENDING
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"grok",argv:["grok","--resume","sess-5"],cwd:"/config"}}')"
hc_resume_watcher_tick HC_RESUME_PENDING
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
hc_resume_watcher_tick HC_RESUME_PENDING
send_lines=$(grep -c $'^t5\t' "$FIX/fixtures/send.log" || true)
[ "$send_lines" -eq 2 ] \
  && ok "emit again after agent was foreground" \
  || bad "re-launch count ($send_lines)"

echo "== watcher hc run passes saved labels =="
rm -f "$HC_RESUME_RECORD_FILE"
: >"$FIX/fixtures/calls.log"
: >"$FIX/fixtures/run.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"t-dead",agent:"grok",session_id:"s-w",cwd:"/wt",
   labels:{"herdr.space":"spw","herdr.tab":"tbw"},
   argv:["grok","--resume","s-w"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
grep -q 'herdr.space=spw' "$FIX/fixtures/calls.log" \
  && grep -q 'herdr.tab=tbw' "$FIX/fixtures/calls.log" \
  && ok "watcher hc run includes herdr labels" \
  || bad "label launch: $(tr '\n' ' ' <"$FIX/fixtures/calls.log")"

echo "== watcher launches repo shell before worktree =="
: >"$FIX/fixtures/run.log"
: >"$FIX/fixtures/calls.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"t-wt",agent:"grok",session_id:"s1",cwd:"/wt",
   labels:{"herdr.space":"spwt","herdr.tab":"tb1"},
   argv:["grok","--resume","s1"]},
  {address:"t-rs",agent:"shell",cwd:"/repo",labels:{"herdr.space":"spr"},
   argv:["bash"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
first_line="$(grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null || true)"
second_line="$(grep '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed -n '2p')"
echo "$first_line" | grep -q -- '--cwd /repo' \
  && echo "$second_line" | grep -q -- '--cwd /wt' \
  && ok "repo-space shell launched before worktree" \
  || bad "launch order calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== two rows on one cwd keep one space and two tabs =="
: >"$FIX/fixtures/run.log"
: >"$FIX/fixtures/calls.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"a1",agent:"grok",session_id:"s1",cwd:"/wt",
   labels:{"herdr.space":"spg","herdr.tab":"tb1"},argv:["grok","--resume","s1"]},
  {address:"a2",agent:"grok",session_id:"s2",cwd:"/wt",
   labels:{"herdr.space":"spg","herdr.tab":"tb2"},argv:["grok","--resume","s2"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
sp_count="$(grep -c 'herdr.space=spg' "$FIX/fixtures/calls.log" || true)"
tb1="$(grep -c 'herdr.tab=tb1' "$FIX/fixtures/calls.log" || true)"
tb2="$(grep -c 'herdr.tab=tb2' "$FIX/fixtures/calls.log" || true)"
[ "$sp_count" -ge 2 ] && [ "$tb1" -ge 1 ] && [ "$tb2" -ge 1 ] \
  && ok "shared space id and distinct tab ids on launch" \
  || bad "space/tab counts sp=$sp_count tb1=$tb1 tb2=$tb2"

echo "== live terminal is not launched again =="
: >"$FIX/fixtures/run.log"
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t-live"}]}'
write_get t-live "$(jq -nc '
  {address:"t-live",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",
   foreground:{name:"grok",argv:["grok","--resume","s-live"],cwd:"/wt"}}')"
jq -nc '{rows:[
  {address:"t-live",agent:"grok",session_id:"s-live",cwd:"/wt",
   labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
   argv:["grok","--resume","s-live"]}
]}' >"$HC_RESUME_RECORD_FILE"
before_run="$(wc -l <"$FIX/fixtures/run.log" 2>/dev/null | tr -d ' ')"
declare -gA HC_RESUME_PENDING=()
tick
after_run="$(wc -l <"$FIX/fixtures/run.log" 2>/dev/null | tr -d ' ')"
[ "${before_run:-0}" = "${after_run:-0}" ] && ok "live row skipped hc run" || bad "re-launched live (before=$before_run after=$after_run)"

echo "== unlabeled rows on one cwd get one space and two tabs =="
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"u1",agent:"grok",session_id:"s1",cwd:"/wt",labels:{},argv:["grok","--resume","s1"]},
  {address:"u2",agent:"grok",session_id:"s2",cwd:"/wt",labels:{},argv:["grok","--resume","s2"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
spaces="$(grep -o 'herdr.space=[^ ]*' "$FIX/fixtures/calls.log" | sort -u | wc -l)"
tabs="$(grep -o 'herdr.tab=[^ ]*' "$FIX/fixtures/calls.log" | sort -u | wc -l)"
[ "$spaces" -eq 1 ] && [ "$tabs" -eq 2 ] \
  && ok "unlabeled rows on one cwd get one space and two tabs" \
  || bad "spaces=$spaces tabs=$tabs log=$(cat "$FIX/fixtures/calls.log")"

echo "== two shells on one cwd relaunch with their own tabs =="
: >"$FIX/fixtures/calls.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"s1",agent:"shell",cwd:"/config/repo",labels:{"herdr.space":"spR","herdr.tab":"tbA"},argv:["bash"]},
  {address:"s2",agent:"shell",cwd:"/config/repo",labels:{"herdr.space":"spR","herdr.tab":"tbB"},argv:["bash"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
runs="$(grep '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$(grep -c -- '--label herdr.tab=tbA ' <<<"$runs")" -eq 1 ] \
  && [ "$(grep -c -- '--label herdr.tab=tbB ' <<<"$runs")" -eq 1 ] \
  && ok "two shells on one cwd relaunch with their own tabs" \
  || bad "shell tabs runs=$(tr '\n' '|' <<<"$runs")"

echo "== two untabbed shells on one cwd get two tabs =="
: >"$FIX/fixtures/calls.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc '{rows:[
  {address:"s1",agent:"shell",cwd:"/config/repo",labels:{"herdr.space":"spR"},argv:["bash"]},
  {address:"s2",agent:"shell",cwd:"/config/repo",labels:{"herdr.space":"spR"},argv:["bash"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
tabs="$(grep '^run ' "$FIX/fixtures/calls.log" | grep -o 'herdr.tab=[^ ]*' | sort -u | grep -c . || true)"
runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$runs" -eq 2 ] && [ "$tabs" -eq 2 ] \
  && ok "two untabbed shells on one cwd get two tabs" \
  || bad "untabbed shells runs=$runs tabs=$tabs log=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== dead row is launched with hc run =="
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t-live"}]}'
write_get t-live "$(jq -nc '{address:"t-live",labels:{"herdr.tab":"tb-live"},cwd:"/wt",foreground:{name:"grok",argv:["grok","--resume","s-live"],cwd:"/wt"}}')"
jq -nc '{rows:[
  {address:"t-dead",agent:"grok",session_id:"s-dead",cwd:"/wt",labels:{"herdr.tab":"tb-dead"},argv:["grok","--resume","s-dead"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
grep -q 'run --bg' "$FIX/fixtures/calls.log" && ! grep -q 'label t-dead' "$FIX/fixtures/calls.log" \
  && ok "dead row is launched with hc run" || bad "dead row calls=$(cat "$FIX/fixtures/calls.log")"

echo "== terminal without a foreground yet still backs its row =="
# Real hc 0.1.23 omits foreground right after hc run; the launch argv stands in.
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t-new"}]}'
write_get t-new "$(jq -nc '{address:"t-new",cwd:"/wt",labels:{"herdr.space":"spn","herdr.tab":"tbn"},
  argv:["/opt/bin/grok","--resume","s-new"]}')"
jq -nc '{rows:[{address:"t-gone",agent:"grok",session_id:"s-new",cwd:"/wt",
  labels:{"herdr.space":"spn","herdr.tab":"tbn"},argv:["grok","--resume","s-new"]}]}' >"$HC_RESUME_RECORD_FILE"
tick
rows="$(hc_resume_read_rows)"
! grep -q '^run ' "$FIX/fixtures/calls.log" \
  && jq -e 'length == 1 and .[0].address == "t-new"' <<<"$rows" >/dev/null \
  && ok "terminal without a foreground yet still backs its row" \
  || bad "no-foreground rows=$rows calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== live shell with herdr.space is not relaunched =="
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t-sh"}]}'
write_get t-sh "$(jq -nc '
  {address:"t-sh",labels:{"herdr.space":"sp1"},cwd:"/wt",
   foreground:{name:"bash",argv:["bash"],cwd:"/wt"}}')"
jq -nc '{rows:[
  {address:"t-sh",agent:"shell",cwd:"/wt",labels:{"herdr.space":"sp1"},argv:["bash"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
label_calls="$(grep -c '^label ' "$FIX/fixtures/calls.log" || true)"
run_calls="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$label_calls" -eq 0 ] && [ "$run_calls" -eq 0 ] \
  && ok "live shell with herdr.space is not relaunched or relabeled" \
  || bad "label=$label_calls run=$run_calls log=$(cat "$FIX/fixtures/calls.log")"

echo "== agent row is not labeled onto a live shell =="
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t-sh"}]}'
write_get t-sh "$(jq -nc '{address:"t-sh",labels:{},cwd:"/wt",foreground:{name:"bash",argv:["bash"],cwd:"/wt"}}')"
jq -nc '{rows:[{address:"t-g",agent:"grok",session_id:"sg",cwd:"/wt",labels:{"herdr.space":"spg","herdr.tab":"tbg"},argv:["grok","--resume","sg"]}]}' >"$HC_RESUME_RECORD_FILE"
tick
grep -q 'run --bg' "$FIX/fixtures/calls.log" && ! grep -q 'label t-sh' "$FIX/fixtures/calls.log" \
  && ok "agent row is not labeled onto a live shell" || bad "shell label calls=$(cat "$FIX/fixtures/calls.log")"

echo "== unset git map still launches the repo shell first =="
repo="$FIX/gitrepo"
wt="$FIX/worktree"
rm -rf "$repo" "$wt"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.email t@test.example
git -C "$repo" config user.name t
printf init >"$repo/README"
git -C "$repo" add README && git -C "$repo" commit -q -m init
git -C "$repo" worktree add -q "$wt" -b wtbranch
unset HC_RESUME_GIT_MAP
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[]}'
jq -nc --arg wt "$wt" --arg repo "$repo" '{rows:[
  {address:"t-wt",agent:"shell",cwd:$wt,labels:{"herdr.space":"spwt"},argv:["bash"]},
  {address:"t-repo",agent:"shell",cwd:$repo,labels:{"herdr.space":"spr"},argv:["bash"]}
]}' >"$HC_RESUME_RECORD_FILE"
tick
first="$(grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null || true)"
second="$(grep '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed -n '2p')"
echo "$first" | grep -q -- "--cwd $repo" \
  && echo "$second" | grep -q -- "--cwd $wt" \
  && ok "unset git map still launches the repo shell first" \
  || bad "order first=$first second=$second"

echo "== shared fake hc removes an exited terminal and frees its name =="
FH="$FIX/fake-hc-run"
rm -rf "$FH"; mkdir -p "$FH"
write_fake_hc_resume_fixtures "$FH/hc" "$FH/fixtures"
jq -n '{terminals:[]}' >"$FH/fixtures/ls.json"
live_out="$("$FH/hc" run --bg --name same --cwd /config/wt -- bash 2>&1)"
live_rc=$?
dup_out="$("$FH/hc" run --bg --name same --cwd /config/other -- bash 2>&1)" && dup_rc=0 || dup_rc=$?
rm -rf "$FH/fixtures"; mkdir -p "$FH/fixtures"
write_fake_hc_resume_fixtures "$FH/hc" "$FH/fixtures"
jq -n '{terminals:[]}' >"$FH/fixtures/ls.json"
printf '/config/wt' >"$FH/fixtures/run_exits_in"
first_out="$("$FH/hc" run --bg --name same --cwd /config/wt -- bash 2>&1)"
rc1=$?
gone="$(jq '.terminals | length' "$FH/fixtures/ls.json")"
second_out="$("$FH/hc" run --bg --name same --cwd /config/other -- bash 2>&1)"
rc2=$?
kept="$(jq '.terminals | length' "$FH/fixtures/ls.json")"
[ "$live_rc" -eq 0 ] && echo "$live_out" | jq -e '.address' >/dev/null \
  && [ "$dup_rc" -ne 0 ] && echo "$dup_out" | grep -q name_taken \
  && [ "$rc1" -eq 0 ] && echo "$first_out" | jq -e '.address' >/dev/null \
  && [ "$gone" -eq 0 ] \
  && [ "$rc2" -eq 0 ] && echo "$second_out" | jq -e '.address' >/dev/null \
  && [ "$kept" -eq 1 ] \
  && ok "shared fake hc removes an exited terminal and frees its name" \
  || bad "live_rc=$live_rc dup_rc=$dup_rc dup=$dup_out rc1=$rc1 first=$first_out gone=$gone rc2=$rc2 second=$second_out kept=$kept"

# --- Herdr app layout document ---
# wdoc <A's terminal> <B's terminal> <C's agent> <C's other>: the herdr-app
# document (herdr-app src/mirror.rs): one space per cwd, a block pane per tab.
wdoc() {
  jq -nc --arg a "$1" --arg b "$2" --arg c1 "$3" --arg c2 "$4" '
    def tab($id; $p; $t): {id:$id,name:"",root:{id:$id,type:"row",children:[{id:$p,type:"block",content:{terminal:$t}}]}};
    {spaces:[
      {id:"spA",name:"",folder:"/w/a",tabs:[tab("tbA";"pA";$a)]},
      {id:"spB",name:"",folder:"/w/b",tabs:[tab("tbB";"pB";$b)]},
      {id:"spC",name:"",folder:"/w/c",tabs:[tab("tbC1";"pC1";$c1),tab("tbC2";"pC2";$c2)]}]}'
}
wdoc_methods() { jq -sc 'map(.method)' "$FIX/fixtures/connect.log" 2>/dev/null; }
wdoc_stored() { jq -c . "$FIX/fixtures/docs/herdr-app.json" 2>/dev/null; }
# After a restart: t3 (C's agent, a record row) and t9 (C's opencode, no row)
# are live; A's t1 and B's t2 are gone. hc hands A the freed t2, then B t5.
wdoc_fixture() {
  rm -rf "$FIX/fixtures/docs"
  rm -f "$FIX/fixtures/connect.log" "$FIX/fixtures/connect_fails" "$FIX/fixtures/connect_raw" \
    "$FIX/fixtures/doc_set_races" "$FIX/fixtures/get/"t[1-9].json
  : >"$FIX/fixtures/calls.log"
  : >"$FIX/fixtures/run.log"
  printf '%s\n' t2 t5 >"$FIX/fixtures/run_addrs"
  declare -gA HC_RESUME_PENDING=()
  write_ls '{"terminals":[{"address":"t3"},{"address":"t9"}]}'
  write_get t3 "$(jq -nc '{address:"t3",cwd:"/w/c",labels:{"herdr.space":"spC","herdr.tab":"tbC1"},
    foreground:{name:"grok",argv:["grok","--resume","s-z"],cwd:"/w/c"}}')"
  write_get t9 "$(jq -nc '{address:"t9",cwd:"/w/c",labels:{"herdr.space":"spC","herdr.tab":"tbC2"},
    foreground:{name:"opencode",argv:["opencode"],cwd:"/w/c"}}')"
  jq -nc '{rows:[
    {address:"t1",agent:"grok",session_id:"s-x",cwd:"/w/a",labels:{"herdr.space":"spA","herdr.tab":"tbA"},argv:["grok","--resume","s-x"]},
    {address:"t2",agent:"grok",session_id:"s-y",cwd:"/w/b",labels:{"herdr.space":"spB","herdr.tab":"tbB"},argv:["grok","--resume","s-y"]},
    {address:"t3",agent:"grok",session_id:"s-z",cwd:"/w/c",labels:{"herdr.space":"spC","herdr.tab":"tbC1"},argv:["grok","--resume","s-z"]}
  ]}' >"$HC_RESUME_RECORD_FILE"
}
# The tick minus the layout document: hc calls other than connect, and the runs.
wdoc_tick_trace() { grep -v '^connect' "$FIX/fixtures/calls.log" || true; echo ---; cat "$FIX/fixtures/run.log"; }

echo "== watcher: panes follow relaunched rows, a freed address included =="
wdoc_fixture
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_stored)" = "{\"value\":$(wdoc t2 t5 t3 t9),\"version\":153}" ] \
  && ok "A's pane on t2 (B's old address), B's on t5, C's kept, version 153" \
  || bad "remap rc=$rc doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"
[ "$(wdoc_methods)" = '["doc.get","doc.get","doc.set"]' ] \
  && [ "$(jq -sc '.[2].params.version' "$FIX/fixtures/connect.log")" = 152 ] \
  && ok "document read once before the launches, then the write's own read and set" \
  || bad "connect.log: $(cat "$FIX/fixtures/connect.log" 2>/dev/null)"
first_connect="$(grep -n -m1 '^connect' "$FIX/fixtures/calls.log" | cut -d: -f1 || true)"
first_run="$(grep -n -m1 '^run ' "$FIX/fixtures/calls.log" | cut -d: -f1 || true)"
[ -n "$first_connect" ] && [ -n "$first_run" ] && [ "$first_connect" -lt "$first_run" ] \
  && ok "the document is read before any relaunch" \
  || bad "order connect=$first_connect run=$first_run calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
grep -q 'herdr layout rewritten to live addresses (version 153)' "$FIX/wdoc.err" \
  && ok "the watcher logs the rewrite" || bad "err=$(cat "$FIX/wdoc.err")"
wdoc_trace_doc="$(wdoc_tick_trace)"

echo "== watcher: no document or a failed read leaves the tick as it was =="
for mode in none null fails; do
  wdoc_fixture
  case "$mode" in
    null) fake_hc_doc_seed "$FIX/fixtures" herdr-app null 4 ;;
    fails) fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152; touch "$FIX/fixtures/connect_fails" ;;
  esac
  rc=0
  tick 2>"$FIX/wdoc.err" || rc=$?
  [ "$rc" -eq 0 ] && [ "$(wdoc_tick_trace)" = "$wdoc_trace_doc" ] \
    && [ "$(jq -c '[.rows[].address] | sort' "$HC_RESUME_RECORD_FILE")" != '["t1","t2","t3"]' ] \
    && ! grep -q '"doc.set"' "$FIX/fixtures/connect.log" 2>/dev/null \
    && ok "$mode: same hc calls and launches, no doc.set" \
    || bad "$mode rc=$rc trace=$(wdoc_tick_trace | tr '\n' '|') connect=$(cat "$FIX/fixtures/connect.log" 2>/dev/null)"
done
[ "$(jq -c .version "$FIX/fixtures/docs/herdr-app.json")" = 152 ] \
  && ok "a failed read writes nothing" || bad "doc=$(wdoc_stored)"
# The loop ends on the failed read, so wdoc.err is that tick's log.
[ "$(grep 'herdr layout' "$FIX/wdoc.err")" = 'hc-resume-watcher: herdr layout not read: doc.get failed: connect: hc: cannot reach the core' ] \
  && ok "a failed read logs one prefixed line" || bad "err=$(cat "$FIX/wdoc.err")"

echo "== watcher: identity map, no doc.set =="
wdoc_fixture
# The document shows only C's terminals: the launches change no pane.
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t3 t9 t3 t9)" 152
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_methods)" = '["doc.get"]' ] && [ "$(jq -c .version "$FIX/fixtures/docs/herdr-app.json")" = 152 ] \
  && [ "$(grep -c . "$FIX/fixtures/run.log")" -eq 2 ] \
  && ok "two launches, no pane moved: one read, nothing written" \
  || bad "identity rc=$rc connect=$(wdoc_methods) runs=$(cat "$FIX/fixtures/run.log")"
wdoc_fixture
rm -f "$FIX/fixtures/run_addrs"
write_ls '{"terminals":[{"address":"t1"},{"address":"t2"},{"address":"t3"},{"address":"t9"}]}'
for a in t1:/w/a:s-x t2:/w/b:s-y; do
  IFS=: read -r ad cw ss <<<"$a"
  write_get "$ad" "$(jq -nc --arg a "$ad" --arg c "$cw" --arg s "$ss" \
    '{address:$a,cwd:$c,foreground:{name:"grok",argv:["grok","--resume",$s],cwd:$c}}')"
done
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
tick 2>"$FIX/wdoc.err"
[ ! -s "$FIX/fixtures/connect.log" ] && [ ! -s "$FIX/fixtures/run.log" ] \
  && ok "every row live: no hc connect at all" \
  || bad "all live connect=$(cat "$FIX/fixtures/connect.log" 2>/dev/null) runs=$(cat "$FIX/fixtures/run.log")"

echo "== watcher: a remap that changes nothing keeps an edit made during the tick =="
wdoc_fixture
# The document shows only C's terminals: the launches change no pane. The app
# closes a tab during the tick, after the watcher read the document.
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t3 t9 t3 t9)" 152
wdoc_edit="$(jq -c '{value:(del(.spaces[0])),version:153}' <<<"$(wdoc t3 t9 t3 t9)")"
printf '%s' "$wdoc_edit" >"$FIX/wdoc-edit.json"
cat >"$FIX/bin/hc-app-edits" <<EOS
#!/usr/bin/env bash
[ "\$1" = run ] && cp "$FIX/wdoc-edit.json" "$FIX/fixtures/docs/herdr-app.json"
exec "$FIX/bin/hc" "\$@"
EOS
chmod +x "$FIX/bin/hc-app-edits"
rc=0
HC_RESUME_HC="$FIX/bin/hc-app-edits" tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(grep -c . "$FIX/fixtures/run.log")" -eq 2 ] \
  && ! grep -q '"doc.set"' "$FIX/fixtures/connect.log" && [ "$(wdoc_stored)" = "$wdoc_edit" ] \
  && ok "nothing to remap: no doc.set, the app's edit stays" \
  || bad "mid-tick edit rc=$rc connect=$(wdoc_methods) doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"

echo "== watcher: one doc.set conflict re-reads and retries once =="
wdoc_fixture
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
echo 1 >"$FIX/fixtures/doc_set_races"
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_methods)" = '["doc.get","doc.get","doc.set","doc.get","doc.set"]' ] \
  && [ "$(wdoc_stored)" = "{\"value\":$(wdoc t2 t5 t3 t9),\"version\":154}" ] \
  && ok "conflict once: re-read at 153, written at 154" \
  || bad "retry rc=$rc connect=$(wdoc_methods) doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"

echo "== watcher: a second conflict is logged, the tick completes =="
wdoc_fixture
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
echo 2 >"$FIX/fixtures/doc_set_races"
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_methods)" = '["doc.get","doc.get","doc.set","doc.get","doc.set"]' ] \
  && [ "$(jq -c .value "$FIX/fixtures/docs/herdr-app.json")" = "$(wdoc t1 t2 t3 t9)" ] \
  && grep -q 'herdr layout not rewritten: doc.set conflict after one retry: document "herdr-app" is at version 154, not 153$' "$FIX/wdoc.err" \
  && [ "$(wdoc_tick_trace)" = "$wdoc_trace_doc" ] \
  && ok "second conflict: one log line, document untouched, launches as before" \
  || bad "second conflict rc=$rc connect=$(wdoc_methods) doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"

echo "== watcher: an unresolved row keeps its pane while its address is free =="
# A (t1) is still in flight from an earlier tick; B launches on the same tick.
wdoc_fixture
HC_RESUME_PENDING[t1]=1
printf '%s\n' t5 >"$FIX/fixtures/run_addrs"
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_stored)" = "{\"value\":$(wdoc t1 t5 t3 t9),\"version\":153}" ] \
  && ok "in flight: A's pane stays on t1, B's moves to t5" \
  || bad "in flight rc=$rc doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"
# The same tick hands A's old t1 to B: A's pane must not show B's terminal.
wdoc_fixture
HC_RESUME_PENDING[t1]=1
printf '%s\n' t1 >"$FIX/fixtures/run_addrs"
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
rc=0
tick 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_stored)" = "{\"value\":$(wdoc t1 t1 t3 t9 | jq -c 'del(.spaces[0])'),\"version\":153}" ] \
  && ok "address handed to B: A's pane goes, B's moves to t1" \
  || bad "handed rc=$rc doc=$(wdoc_stored) err=$(cat "$FIX/wdoc.err")"

echo "== watcher: hc connect is gated like every hc call =="
wdoc_fixture
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
for gate in core lock; do
  rm -f "$FIX/wdoc-gated.json" "$FIX/fixtures/connect.log"
  if [ "$gate" = lock ]; then start_lock_holder "$HC_REFRESH_LOCK_FILE"; wait_lock_holder_ready; core=1; else core=0; fi
  HC_RESUME_CORE_RUNNING=$core python3 "$DIR/scripts/lib/hc_resume_watcher.py" read-layout "$FIX/wdoc-gated.json" 2>/dev/null || true
  [ "$gate" = lock ] && release_lock_holder && wait "$!"
  [ ! -e "$FIX/wdoc-gated.json" ] && [ ! -s "$FIX/fixtures/connect.log" ] \
    && ok "$gate gate closed: no hc connect" \
    || bad "$gate gate: connect=$(cat "$FIX/fixtures/connect.log" 2>/dev/null)"
done
rm -f "$FIX/wdoc-gated.json"
HC_RESUME_CORE_RUNNING=1 python3 "$DIR/scripts/lib/hc_resume_watcher.py" read-layout "$FIX/wdoc-gated.json" \
  && [ "$(jq -c .version "$FIX/wdoc-gated.json" 2>/dev/null)" = 152 ] \
  && ok "gates open: the document is read" || bad "open gate: $(cat "$FIX/wdoc-gated.json" 2>/dev/null)"

echo "== watcher: write-layout takes the tick's change as one record =="
wdoc_fixture
fake_hc_doc_seed "$FIX/fixtures" herdr-app "$(wdoc t1 t2 t3 t9)" 152
rc=0
printf '%s' '{"live_before":["t3","t9"],"moves":{"t2":"t5"},"unresolved":["t1"]}' \
  | HC_RESUME_CORE_RUNNING=1 python3 "$DIR/scripts/lib/hc_resume_watcher.py" write-layout "$FIX/wdoc-gated.json" \
    >"$FIX/wdoc.out" 2>"$FIX/wdoc.err" || rc=$?
[ "$rc" -eq 0 ] && [ "$(wdoc_stored)" = "{\"value\":$(wdoc t1 t5 t3 t9),\"version\":153}" ] \
  && ok "one record: live kept, row moved, unresolved kept" \
  || bad "record rc=$rc doc=$(wdoc_stored) err=$(tail -3 "$FIX/wdoc.err")"
rm -f "$FIX/wdoc-gated.json"
rm -f "$FIX/fixtures/run_addrs" "$FIX/fixtures/doc_set_races"
rm -rf "$FIX/fixtures/docs"

echo "== watcher matcher reads labels in the {key,val} list shape =="
jq -nc '{t9:{address:"t9",cwd:"/wt",labels:[{key:"herdr.space",val:"sp1"}],
  foreground:{name:"bash",cwd:"/wt",argv:["bash"]}}}' >"$FIX/list-live.json"
got="$(jq -nc '[{address:"t1",agent:"shell",cwd:"/wt",argv:["bash"],labels:{"herdr.space":"sp1"}}]' \
  | HC_RESUME_LIVE_GETS_FILE="$FIX/list-live.json" python3 "$DIR/scripts/lib/hc_resume_watcher.py" plan | jq -r .action)"
[ "$got" = rebind ] && ok "list labels: the live shell is rebound, not launched again" || bad "list labels plan=$got"

echo "== watcher runs from the image layout =="
# Lay out /usr/local/lib/dev-server/ exactly as the Dockerfile COPY lines do,
# then run the watcher against that dir instead of the repo.
img="$FIX/image-lib"
rm -rf "$img"; mkdir -p "$img"
while read -r src dst; do
  cp "$DIR/$src" "$img/${dst##*/}"
done < <(awk '$1=="COPY" && $3 ~ "^/usr/local/lib/dev-server/[^/]+$" {print $2, $3}' "$DIR/Dockerfile")
: >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[]}'
jq -nc '{rows:[{address:"t-dead",agent:"grok",session_id:"s-img",cwd:"/wt",
  labels:{"herdr.space":"spi","herdr.tab":"tbi"},argv:["grok","--resume","s-img"]}]}' >"$HC_RESUME_RECORD_FILE"
HC_RESUME_WATCHER_LIB="$img/hc-resume-record.sh" bash "$DIR/docker/hc-resume-watcher.sh" --once \
  >"$FIX/img.out" 2>"$FIX/img.err" && rc=0 || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] \
  && ok "watcher runs from the image layout" \
  || bad "image layout watcher rc=$rc runs=$runs err=$(tail -3 "$FIX/img.err")"

echo "== watcher rebinds a prompt-started row to its --continue terminal =="
# plan_actions <rows-json> <live-gets-json>: one "address action to" per row.
plan_actions() {
  printf '%s' "$2" >"$FIX/plan-live.json"
  # The plan command reads a list of rows; a single row is wrapped.
  jq -c 'if type == "array" then . else [.] end' <<<"$1" | HC_RESUME_LIVE_GETS_FILE="$FIX/plan-live.json" \
    python3 "$DIR/scripts/lib/hc_resume_watcher.py" plan \
    | jq -r '[.row.address, .action, (.to // "-")] | join(" ")'
}
# prompt_row <agent> <argv-json>: a record row with no session id.
prompt_row() {
  hc_record_row t-dead "$1" /wt "$2"
}
for agent in grok claude opencode; do
  if [ "$agent" = opencode ]; then
    row="$(prompt_row opencode '["opencode","--prompt","fix the login bug"]')"
  else
    row="$(prompt_row "$agent" "$(jq -nc --arg a "$agent" '[$a,"fix the login bug"]')")"
  fi
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$(jq -nc --arg a "$agent" '[$a,"--continue"]')")" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead rebind t9" ] && ok "$agent row with no session id rebinds to the --continue terminal" \
    || bad "$agent rebind: $got"
done

echo "== watcher does not rebind a prompt-started row to a different prompt or agent =="
row="$(prompt_row grok '["grok","fix the login bug"]')"
live="$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--continue","other prompt"]')" '{t9:$t}')"
[ "$(plan_actions "$row" "$live")" = "t-dead launch -" ] && ok "different prompt plans as launch" \
  || bad "different prompt: $(plan_actions "$row" "$live")"
live="$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--continue","fix the login bug"]')" '{t9:$t}')"
[ "$(plan_actions "$row" "$live")" = "t-dead launch -" ] && ok "old prompt-replaying form plans as launch" \
  || bad "old prompt form: $(plan_actions "$row" "$live")"
live="$(jq -nc --argjson t "$(hc_get_body t9 /wt '["claude","--continue","fix the login bug"]')" '{t9:$t}')"
[ "$(plan_actions "$row" "$live")" = "t-dead launch -" ] && ok "different agent plans as launch" \
  || bad "different agent: $(plan_actions "$row" "$live")"

echo "== watcher still matches a session id in any form =="
row="$(jq -nc '{address:"t-dead",agent:"claude",session_id:"r1",cwd:"/wt",argv:["claude","--resume","r1"],labels:{}}')"
for form in '["claude","--resume","r1"]' '["claude","--resume=r1"]' '["claude","--session-id","r1"]'; do
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$form")" '{t9:$t}')"
  [ "$(plan_actions "$row" "$live")" = "t-dead rebind t9" ] && ok "session id matches $form" \
    || bad "session id $form: $(plan_actions "$row" "$live")"
done
live="$(jq -nc --argjson t "$(hc_get_body t9 /wt '["claude","--resume","other"]')" '{t9:$t}')"
[ "$(plan_actions "$row" "$live")" = "t-dead launch -" ] && ok "a different session id plans as launch" \
  || bad "different session id: $(plan_actions "$row" "$live")"

echo "== watcher resume row does not match -- prompt words as a session id =="
while IFS='|' read -r agent argv lookalike; do
  [ -n "$agent" ] || continue
  sid="$(jq -r '.[-1]' <<<"$lookalike")"
  row="$(jq -nc --arg a "$agent" --arg s "$sid" --argjson v "$lookalike" \
    '{address:"t-dead",agent:$a,session_id:$s,cwd:"/wt",labels:{},argv:$v}')"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$argv")" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead launch -" ] \
    && ok "$agent resume row does not match a -- prompt terminal" \
    || bad "$agent -- prompt live match: $got"
done < <(hc_dash_prompt_cases)

echo "== watcher still matches a shell row by cwd and argv =="
row="$(jq -nc '{address:"t-dead",agent:"shell",cwd:"/repo",argv:["bash"],labels:{"herdr.space":"sp1"}}')"
live="$(jq -nc --argjson t "$(hc_get_body t9 /repo '["bash"]')" '{t9:$t}')"
[ "$(plan_actions "$row" "$live")" = "t-dead rebind t9" ] && ok "shell row rebinds" \
  || bad "shell row: $(plan_actions "$row" "$live")"

echo "== watcher enforces Herdr labels on agent rows =="
row="$(jq -nc '{address:"t-dead",agent:"grok",cwd:"/wt",argv:["grok","fix the login bug"],
  labels:{"herdr.space":"spA","herdr.tab":"tbA"}}')"
for spec in \
  'different space|{"herdr.space":"spB","herdr.tab":"tbA"}' \
  'different tab|{"herdr.space":"spA","herdr.tab":"tbB"}' \
  'different space and tab|{"herdr.space":"spB","herdr.tab":"tbB"}'; do
  IFS='|' read -r what labels <<<"$spec"
  for form in exact launched; do
    if [ "$form" = exact ]; then
      argv='["grok","fix the login bug"]'
    else
      argv='["grok","--continue"]'
    fi
    live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$argv" "$labels")" '{t9:$t}')"
    got="$(plan_actions "$row" "$live")"
    [ "$got" = "t-dead launch -" ] \
      && ok "labeled agent row with $what does not rebind to $form terminal" \
      || bad "agent $what $form: $got"
  done
done
live="$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--continue"]' \
  '{"herdr.space":"spA","herdr.tab":"tbA"}')" '{t9:$t}')"
got="$(plan_actions "$row" "$live")"
[ "$got" = "t-dead rebind t9" ] && ok "labeled agent row matches a terminal with the same labels" \
  || bad "agent same labels: $got"

echo "== watcher enforces Herdr labels on shell rows =="
row="$(jq -nc '{address:"t-dead",agent:"shell",cwd:"/repo",argv:["bash"],
  labels:{"herdr.space":"spA","herdr.tab":"tbA"}}')"
for spec in \
  'different space|{"herdr.space":"spB","herdr.tab":"tbA"}' \
  'different tab|{"herdr.space":"spA","herdr.tab":"tbB"}' \
  'different space and tab|{"herdr.space":"spB","herdr.tab":"tbB"}'; do
  IFS='|' read -r what labels <<<"$spec"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /repo '["bash"]' "$labels")" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead launch -" ] \
    && ok "shell row with $what does not match" \
    || bad "shell $what: $got"
done
live="$(jq -nc --argjson t "$(hc_get_body t9 /repo '["bash"]' \
  '{"herdr.space":"spA","herdr.tab":"tbA"}')" '{t9:$t}')"
got="$(plan_actions "$row" "$live")"
[ "$got" = "t-dead rebind t9" ] && ok "shell row with the same labels rebinds" \
  || bad "shell same labels: $got"

echo "== watcher matches a session row without a label check =="
row="$(jq -nc '{address:"t-dead",agent:"claude",session_id:"r1",cwd:"/wt",argv:["claude","--resume","r1"],
  labels:{"herdr.space":"spA","herdr.tab":"tbA"}}')"
holder="$(jq -c '.address="t9"' <<<"$row")"
for spec in \
  'no labels|{}' \
  'another space|{"herdr.space":"spB","herdr.tab":"tbA"}' \
  'another tab|{"herdr.space":"spA","herdr.tab":"tbB"}'; do
  IFS='|' read -r what labels <<<"$spec"
  term="$(hc_get_body t9 /wt '["claude","--resume","r1"]' "$labels")"
  live="$(jq -nc --argjson t "$term" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead rebind t9" ] && ok "session row rebinds to a terminal with $what" \
    || bad "session row, $what: $got"
  got="$(plan_actions "$(jq -nc --argjson h "$holder" --argjson r "$row" '[$h,$r]')" "$live" | tr '\n' ' ')"
  [ "$got" = "t9 live - t-dead drop - " ] && ok "session row drops when a row holds the terminal with $what" \
    || bad "session row held, $what: $got"
  : >"$FIX/fixtures/calls.log"
  declare -gA HC_RESUME_PENDING=()
  write_ls '{"terminals":[{"address":"t9"}]}'
  write_get t9 "$term"
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  tick
  rows="$(hc_resume_read_rows)"
  ! grep -q '^run ' "$FIX/fixtures/calls.log" \
    && jq -e 'length == 1 and .[0].address == "t9" and .[0].session_id == "r1"' <<<"$rows" >/dev/null \
    && ok "watcher tick keeps one row and launches nothing for a terminal with $what" \
    || bad "session row tick, $what: rows=$rows calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done
for spec in \
  'cwd|/other|["claude","--resume","r1"]' \
  'agent|/wt|["grok","--resume","r1"]' \
  'session id|/wt|["claude","--resume","other"]'; do
  IFS='|' read -r what cwd argv <<<"$spec"
  live="$(jq -nc --argjson t "$(hc_get_body t9 "$cwd" "$argv" '{}')" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead launch -" ] && ok "session row does not match another $what" \
    || bad "session row, another $what: $got"
done

echo "== legacy rows with no labels to compare still match =="
for spec in 'agent missing|grok|/wt|["grok","fix the login bug"]|["grok","--continue"]|-' \
  'agent empty|grok|/wt|["grok","fix the login bug"]|["grok","--continue"]|{}' \
  'shell missing|shell|/repo|["bash"]|["bash"]|-' \
  'shell empty|shell|/repo|["bash"]|["bash"]|{}'; do
  IFS='|' read -r what agent cwd row_argv live_argv labels <<<"$spec"
  if [ "$labels" = '-' ]; then
    row="$(jq -nc --arg a "$agent" --arg c "$cwd" --argjson v "$row_argv" \
      '{address:"t-dead",agent:$a,cwd:$c,argv:$v}')"
  else
    row="$(jq -nc --arg a "$agent" --arg c "$cwd" --argjson v "$row_argv" --argjson l "$labels" \
      '{address:"t-dead",agent:$a,cwd:$c,argv:$v,labels:$l}')"
  fi
  live="$(jq -nc --argjson t "$(hc_get_body t9 "$cwd" "$live_argv" \
    '{"herdr.space":"spLive","herdr.tab":"tbLive"}')" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead rebind t9" ] \
    && ok "legacy $what row matches (nothing to compare)" \
    || bad "legacy $what: $got"
done

echo "== watcher prefers the exact snapshot argv over the launched form =="
for live_order in pc cp; do
  got="$(plan_actions "$(jq -c '.[0]' <<<"$(hc_pair_rows plain-first)")" "$(hc_pair_live_gets "$live_order")")"
  [ "$got" = "a1 rebind p" ] \
    && ok "plain row takes its exact terminal with live order $live_order" \
    || bad "plain row exact preference ($live_order): $got"
done

echo "== plain and --continue rows in one cwd keep their own terminals =="
for live_order in pc cp; do
  live="$(hc_pair_live_gets "$live_order")"
  got="$(plan_actions "$(hc_pair_rows plain-first)" "$live" | tr '\n' ' ')"
  [ "$got" = "a1 rebind p a2 rebind c " ] \
    && ok "both live ($live_order), plain row first: each row keeps its own terminal" \
    || bad "pair plain first ($live_order): $got"
  got="$(plan_actions "$(hc_pair_rows continue-first)" "$live" | tr '\n' ' ')"
  [ "$got" = "a2 rebind c a1 rebind p " ] \
    && ok "both live ($live_order), --continue row first: each row keeps its own terminal" \
    || bad "pair continue first ($live_order): $got"
done

echo "== only the --continue terminal live: the exact row takes it =="
only="$(hc_pair_live_gets only-c)"
got="$(plan_actions "$(hc_pair_rows plain-first)" "$only" | tr '\n' ' ')"
[ "$got" = "a1 drop - a2 rebind c " ] \
  && ok "only --continue terminal, plain row first: plain row drops, --continue row rebinds" \
  || bad "only terminal, plain first: $got"
got="$(plan_actions "$(hc_pair_rows continue-first)" "$only" | tr '\n' ' ')"
[ "$got" = "a2 rebind c a1 drop - " ] \
  && ok "only --continue terminal, --continue row first: --continue row rebinds, plain row drops" \
  || bad "only terminal, continue first: $got"

echo "== watcher prefers more Herdr labels over exact argv =="
plain_more='{"herdr.space":"spPlain","herdr.tab":"tbPlain"}'
live_plain_labels="$(hc_pair_live_gets only-c "$plain_more")"
got="$(plan_actions "$(hc_pair_rows plain-first "$plain_more" '{}')" "$live_plain_labels" | tr '\n' ' ')"
[ "$got" = "a1 rebind c a2 drop - " ] \
  && ok "plain row with more Herdr labels, plain row first: plain row rebinds, --continue row drops" \
  || bad "more labels, plain first: $got"
got="$(plan_actions "$(hc_pair_rows continue-first "$plain_more" '{}')" "$live_plain_labels" | tr '\n' ' ')"
[ "$got" = "a2 drop - a1 rebind c " ] \
  && ok "plain row with more Herdr labels, --continue row first: plain row rebinds, --continue row drops" \
  || bad "more labels, continue first: $got"

echo "== watcher ranks one Herdr label between zero and two =="
one_label='{"herdr.space":"spPlain"}'
two_labels='{"herdr.space":"spPlain","herdr.tab":"tbPlain"}'
for spec in "one label beats zero|$one_label|{}" "two labels beat one|$two_labels|$one_label"; do
  IFS='|' read -r what plain_labels continue_labels <<<"$spec"
  live="$(hc_pair_live_gets only-c "$plain_labels")"
  got="$(plan_actions "$(hc_pair_rows plain-first "$plain_labels" "$continue_labels")" "$live" | tr '\n' ' ')"
  [ "$got" = "a1 rebind c a2 drop - " ] \
    && ok "watcher: $what, plain row first" \
    || bad "watcher $what plain first: $got"
  got="$(plan_actions "$(hc_pair_rows continue-first "$plain_labels" "$continue_labels")" "$live" | tr '\n' ' ')"
  [ "$got" = "a2 drop - a1 rebind c " ] \
    && ok "watcher: $what, --continue row first" \
    || bad "watcher $what continue first: $got"
done

echo "== watcher launch agrees with the shared --continue rule =="
# watcher_launch_argv <row-json>: run one watcher tick with the row dead and
# print the argv the watcher hands hc run.
watcher_launch_argv() {
  : >"$FIX/fixtures/calls.log"
  : >"$FIX/fixtures/run.log"
  declare -gA HC_RESUME_PENDING=()
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$1" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  tick
  grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed 's/.* -- //' || true
}
for agent in grok claude opencode; do
  if [ "$agent" = opencode ]; then
    row="$(prompt_row opencode '["opencode","--prompt","fix the login bug"]')"
  else
    row="$(prompt_row "$agent" "$(jq -nc --arg a "$agent" '[$a,"fix the login bug"]')")"
  fi
  launched="$(watcher_launch_argv "$row")"
  [ "$launched" = "$agent --continue" ] \
    && ok "$agent prompt-started row launches with --continue without the prompt" \
    || bad "$agent launch argv: $launched"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$(jq -nc --arg a "$agent" '[$a,"--continue"]')")" '{t9:$t}')"
  [ "$(plan_actions "$row" "$live")" = "t-dead rebind t9" ] \
    && ok "$agent prompt-started row matches the argv it launches" \
    || bad "$agent launched match: $(plan_actions "$row" "$live")"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$(jq -nc --arg a "$agent" '[$a,"--continue","fix the login bug"]')")" '{t9:$t}')"
  [ "$(plan_actions "$row" "$live")" = "t-dead launch -" ] \
    && ok "$agent prompt-started row does not match the old prompt-replaying form" \
    || bad "$agent old prompt match: $(plan_actions "$row" "$live")"
done

echo "== watcher launch leaves resume-id and other agent rows unchanged =="
for spec in \
  'claude resume-id|claude|r1|["claude","--resume","r1"]|claude --resume r1' \
  'grok resume-id|grok|r2|["grok","--resume","r2"]|grok --resume r2'; do
  IFS='|' read -r what agent sid argv want <<<"$spec"
  row="$(jq -nc --arg a "$agent" --arg s "$sid" --argjson v "$argv" \
    '{address:"t-dead",agent:$a,session_id:$s,cwd:"/wt",labels:{},argv:$v}')"
  launched="$(watcher_launch_argv "$row")"
  [ "$launched" = "$want" ] \
    && ok "$what row keeps its argv on watcher launch" \
    || bad "$what launch argv: $launched"
done
row="$(prompt_row codex '["codex","p one"]')"
launched="$(watcher_launch_argv "$row")"
[ -z "$launched" ] \
  && ok "codex row with arguments is not launched by the watcher" \
  || bad "codex launch argv: $launched"
row="$(prompt_row codex '["codex"]')"
launched="$(watcher_launch_argv "$row")"
[ "$launched" = "codex" ] \
  && ok "codex row without arguments launches unchanged" \
  || bad "codex no-arg launch argv: $launched"

# Print-job rows: what|agent|session-id (may be empty)|argv-json|prompt-marker.
cat >"$FIX/print-job-cases" <<'CASES'
claude -p resume id|claude|r3|["claude","-p","hi printprompt","--resume","r3"]|printprompt
claude --print resume id|claude|r3p|["claude","--print","hi printprompt","--resume","r3p"]|printprompt
claude -p|claude||["claude","-p","hi printprompt"]|printprompt
claude --print|claude||["claude","--print","hi printprompt"]|printprompt
grok -p resume id|grok|r4p|["grok","-p","hi printprompt","--resume","r4p"]|printprompt
grok --single resume id|grok|r4|["grok","--single","hi printprompt","--resume","r4"]|printprompt
grok --prompt-file resume id|grok|r5|["grok","--prompt-file","/config/p.txt","--resume","r5"]|/config/p.txt
grok --prompt-json resume id|grok|r6|["grok","--prompt-json","/config/p.json","--resume","r6"]|/config/p.json
grok -p|grok||["grok","-p","hi printprompt"]|printprompt
grok --single|grok||["grok","--single","hi printprompt"]|printprompt
grok --prompt-file|grok||["grok","--prompt-file","/config/p.txt"]|/config/p.txt
grok --prompt-json|grok||["grok","--prompt-json","/config/p.json"]|/config/p.json
opencode run|opencode||["opencode","run","hi printprompt"]|printprompt
opencode run session id|opencode|s7|["opencode","run","hi printprompt","--session","s7"]|printprompt
opencode global flag run|opencode||["opencode","--standalone","run","hi printprompt"]|printprompt
opencode global value run|opencode||["opencode","--server","localhost","run","hi printprompt"]|printprompt
opencode auto run|opencode||["opencode","--auto","run","hi printprompt"]|printprompt
pi -p|pi||["pi","-p","hi printprompt"]|printprompt
pi --print|pi||["pi","--print","hi printprompt"]|printprompt
CASES
print_case_row() { # <address> <agent> <session-id> <argv-json>
  jq -nc --arg addr "$1" --arg a "$2" --arg s "$3" --argjson v "$4" \
    '{address:$addr,agent:$a,cwd:"/wt",labels:{},argv:$v}
     + (if $s != "" then {session_id:$s} else {} end)'
}

echo "== watcher never relaunches or types a dead print-job row =="
while IFS='|' read -r what agent sid argv marker; do
  [ -n "$what" ] || continue
  row="$(print_case_row t-dead "$agent" "$sid" "$argv")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  sends="$(grep -c '^send ' "$FIX/fixtures/calls.log" || true)"
  [ "$runs" -eq 0 ] && [ "$sends" -eq 0 ] \
    && [ ! -s "$FIX/fixtures/run.log" ] && [ ! -s "$FIX/fixtures/send.log" ] \
    && ! grep -qF -- "$marker" "$FIX/fixtures/calls.log" \
    && ok "dead print-job row ($what) issues no hc run and no send" \
    || bad "dead print $what runs=$runs sends=$sends send=$(cat "$FIX/fixtures/send.log") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done <"$FIX/print-job-cases"

echo "== watcher typed command refuses a print-job row with a reason =="
while IFS='|' read -r what agent sid argv marker; do
  [ -n "$what" ] || continue
  row="$(print_case_row t5 "$agent" "$sid" "$argv")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/send.log"
  rc=0
  out="$(printf '%s' "$row" | HC_RESUME_ALL_ROWS='[]' \
    python3 "$DIR/scripts/lib/hc_resume_watcher.py" typed-command 2>"$FIX/tc.err")" || rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] \
    && grep -qF 'print job (not relaunched)' "$FIX/tc.err" \
    && [ ! -s "$FIX/fixtures/send.log" ] && ! grep -q '^send ' "$FIX/fixtures/calls.log" \
    && ok "typed command refuses print-job row ($what)" \
    || bad "typed $what rc=$rc out=$out err=$(cat "$FIX/tc.err")"
done <"$FIX/print-job-cases"

echo "== watcher tick types nothing for a print-job row at a live shell =="
while IFS='|' read -r what agent sid argv marker; do
  [ -n "$what" ] || continue
  row="$(print_case_row t5 "$agent" "$sid" "$argv")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[{"address":"t5"}]}'
  write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  sends="$(grep -c '^send ' "$FIX/fixtures/calls.log" || true)"
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  [ "$sends" -eq 0 ] && [ "$runs" -eq 0 ] \
    && [ ! -s "$FIX/fixtures/send.log" ] && [ ! -s "$FIX/fixtures/run.log" ] \
    && ! grep -qF -- "$marker" "$FIX/fixtures/send.log" \
    && ok "live shell print-job row ($what) types nothing and launches nothing" \
    || bad "typed print $what sends=$sends runs=$runs send=$(cat "$FIX/fixtures/send.log") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done <"$FIX/print-job-cases"

echo "== watcher still matches/rebinds a live print-job terminal =="
while IFS='|' read -r what agent sid argv marker; do
  [ -n "$what" ] || continue
  row="$(print_case_row t-dead "$agent" "$sid" "$argv")"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$argv")" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  row_live="$(jq -c '.address="t9"' <<<"$row")"
  got_live="$(plan_actions "$row_live" "$live")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[{"address":"t9"}]}'
  write_get t9 "$(hc_get_body t9 /wt "$argv")"
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  rows="$(hc_resume_read_rows)"
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  sends="$(grep -c '^send ' "$FIX/fixtures/calls.log" || true)"
  [ "$got" = "t-dead rebind t9" ] && [ "$got_live" = "t9 live -" ] \
    && [ "$runs" -eq 0 ] && [ "$sends" -eq 0 ] \
    && [ ! -s "$FIX/fixtures/run.log" ] && [ ! -s "$FIX/fixtures/send.log" ] \
    && jq -e 'length == 1 and .[0].address == "t9"' <<<"$rows" >/dev/null \
    && ok "live print-job terminal ($what) matches/rebinds its row without a launch" \
    || bad "live print $what got=$got got_live=$got_live rows=$rows calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log") send=$(cat "$FIX/fixtures/send.log")"
done <"$FIX/print-job-cases"

echo "== watcher uses shared print-job classification for print rows =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  [ "$mode" = print ] || continue
  row="$(hc_record_row t-dead "$agent" /wt "$argv")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  sends="$(grep -c '^send ' "$FIX/fixtures/calls.log" || true)"
  rc=0
  out="$(printf '%s' "$row" | HC_RESUME_ALL_ROWS='[]' \
    python3 "$DIR/scripts/lib/hc_resume_watcher.py" typed-command 2>"$FIX/tc.err")" || rc=$?
  [ "$runs" -eq 0 ] && [ "$sends" -eq 0 ] && [ "$rc" -ne 0 ] && [ -z "$out" ] \
    && grep -qF 'print job (not relaunched)' "$FIX/tc.err" \
    && ! grep -qF -- "$(jq -r 'join(" ")' <<<"$argv")" "$FIX/fixtures/calls.log" \
    && ok "shared print row ($what) never relaunched or typed" \
    || bad "shared print $what runs=$runs sends=$sends rc=$rc out=$out err=$(cat "$FIX/tc.err") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done < <(hc_print_job_cases)

echo "== watcher treats print-looking TUI rows as TUI rows =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  [ "$mode" = tui ] && [ "$launch" != "-" ] || continue
  want="$(jq -r 'join(" ")' <<<"$launch")"
  row="$(hc_record_row t-dead "$agent" /wt "$argv")"
  live="$(jq -nc --argjson t "$(hc_get_body t9 /wt "$launch")" '{t9:$t}')"
  got="$(plan_actions "$row" "$live")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  first="$(grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed 's/.* -- //' || true)"
  : >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"
  write_ls '{"terminals":[{"address":"t5"}]}'
  write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
  jq -nc --argjson row "$(jq -c '.address="t5"' <<<"$row")" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  sent="$(cat "$FIX/fixtures/send.log")"
  [ "$got" = "t-dead rebind t9" ] && [ "$runs" -eq 1 ] && [ "$first" = "$want" ] \
    && [ "$sent" = $'t5\t'"$want" ] && [ ! -s "$FIX/fixtures/run.log" ] \
    && ok "print-looking TUI row ($what) rebinds, relaunches and types its launch argv" \
    || bad "false alarm watcher $what got=$got runs=$runs first=$first want=$want sent=$sent calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done < <(hc_print_job_cases)

echo "== watcher does not launch two --continue rows of one agent in one folder =="
rows="$(jq -nc \
  --argjson a "$(prompt_row grok '["grok","fix the login bug"]' | jq -c '.address="t-a"')" \
  --argjson b "$(prompt_row grok '["grok","other prompt"]' | jq -c '.address="t-b"')" '[$a,$b]')"
: >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc --argjson rows "$rows" '{rows:$rows}' >"$HC_RESUME_RECORD_FILE"
tick
tick
runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$runs" -eq 0 ] && [ ! -s "$FIX/fixtures/run.log" ] && [ ! -s "$FIX/fixtures/send.log" ] \
  && ok "watcher does not launch two --continue rows of one agent in one folder" \
  || bad "watcher collision runs=$runs calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== watcher launches the id row and not the no-id row beside it =="
rows="$(jq -nc \
  --argjson a "$(jq -nc '{address:"t-a",agent:"grok",session_id:"s1",cwd:"/wt",labels:{},argv:["grok","--resume","s1"]}')" \
  --argjson b "$(prompt_row grok '["grok","fix the login bug"]' | jq -c '.address="t-b"')" '[$a,$b]')"
: >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
declare -gA HC_RESUME_PENDING=()
write_ls '{"terminals":[]}'
jq -nc --argjson rows "$rows" '{rows:$rows}' >"$HC_RESUME_RECORD_FILE"
tick
tick
runs="$(grep '^run ' "$FIX/fixtures/calls.log" || true)"
[ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && grep -q -- '-- grok --resume s1$' <<<"$runs" \
  && ! grep -q 'fix the login bug' "$FIX/fixtures/calls.log" \
  && [ ! -s "$FIX/fixtures/send.log" ] \
  && ok "watcher launches the id row and not the no-id row beside it" \
  || bad "watcher id beside no-id runs=$(tr '\n' '|' <<<"$runs") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== watcher typed command drops the prompt and shell-quotes =="
: >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t5"}]}'
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"grok",argv:["grok","--resume","sess-5","--model","model x","fix the login bug"],cwd:"/config"}}')"
sync_and_rows >/dev/null
write_get t5 "$(jq -nc '
  {address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/config"}}')"
declare -gA HC_RESUME_PENDING=()
tick
want=$'t5\tgrok --resume sess-5 --model \'model x\''
[ "$(cat "$FIX/fixtures/send.log")" = "$want" ] \
  && ok "watcher typed command drops the prompt and shell-quotes" \
  || bad "typed command send=$(cat "$FIX/fixtures/send.log")"

echo "== watcher typed command shell-quotes a wrapper row =="
: >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t5"}]}'
write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
jq -nc --argjson row "$(hc_wrapper_record_row t5 claude sess-w /wt)" '{rows:[$row]}' \
  >"$HC_RESUME_RECORD_FILE"
declare -gA HC_RESUME_PENDING=()
tick
want=$'t5\t'"bash -lc 'claude --resume sess-w; exec bash -l'"
[ "$(cat "$FIX/fixtures/send.log")" = "$want" ] \
  && ok "watcher typed command shell-quotes a wrapper row" \
  || bad "typed wrapper send=$(cat "$FIX/fixtures/send.log")"

echo "== watcher typed command uses the shared --continue form without prompt =="
: >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t5"}]}'
write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
jq -nc '{rows:[{address:"t5",agent:"grok",cwd:"/wt",labels:{},argv:["grok","fix the login bug"]}]}' \
  >"$HC_RESUME_RECORD_FILE"
declare -gA HC_RESUME_PENDING=()
tick
want=$'t5\tgrok --continue'
[ "$(cat "$FIX/fixtures/send.log")" = "$want" ] \
  && ok "watcher typed command uses the shared --continue form without prompt" \
  || bad "typed command send=$(cat "$FIX/fixtures/send.log")"

echo "== watcher typed command for -- prompt rows uses --continue without the prompt =="
while IFS='|' read -r agent argv _lookalike; do
  [ -n "$agent" ] || continue
  : >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"
  write_ls '{"terminals":[{"address":"t5"}]}'
  write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
  jq -nc --argjson row "$(prompt_row "$agent" "$argv" | jq -c '.address="t5"')" \
    '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  want=$'t5\t'"$agent --continue"
  [ "$(cat "$FIX/fixtures/send.log")" = "$want" ] \
    && ok "watcher typed command for $agent -- prompt row drops the prompt" \
    || bad "typed $agent -- command send=$(cat "$FIX/fixtures/send.log") want=$want"
done < <(hc_dash_prompt_cases)

echo "== watcher typed command does not launch a no-id row beside another row =="
: >"$FIX/fixtures/send.log"; : >"$FIX/fixtures/calls.log"
write_ls '{"terminals":[{"address":"t5"}]}'
write_get t5 "$(jq -nc '{address:"t5",foreground:{name:"bash",argv:["/bin/bash"],cwd:"/wt"}}')"
jq -nc '{rows:[
  {address:"t5",agent:"grok",cwd:"/wt",labels:{},argv:["grok","fix the login bug"]},
  {address:"t-other",agent:"grok",cwd:"/wt",labels:{},argv:["grok","other prompt"]}
]}' >"$HC_RESUME_RECORD_FILE"
declare -gA HC_RESUME_PENDING=()
tick
[ ! -s "$FIX/fixtures/send.log" ] && ! grep -q '^run ' "$FIX/fixtures/calls.log" \
  && ok "watcher typed command does not launch a no-id row beside another row" \
  || bad "typed collision send=$(cat "$FIX/fixtures/send.log") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"

echo "== watcher dead -- prompt row relaunches --continue without the prompt =="
while IFS='|' read -r agent argv _lookalike; do
  [ -n "$agent" ] || continue
  row="$(prompt_row "$agent" "$argv")"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  first="$(grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed 's/.* -- //' || true)"
  [ "$runs" -eq 1 ] && [ "$first" = "$agent --continue" ] && [ ! -s "$FIX/fixtures/send.log" ] \
    && ok "watcher dead -- prompt row ($agent) launches once with --continue" \
    || bad "$agent -- dead row runs=$runs first=$first send=$(cat "$FIX/fixtures/send.log") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done < <(hc_dash_prompt_cases)

echo "== watcher prompt row really gone is launched once without the prompt =="
for spec in \
  'with id|grok|s-gone|["grok","--resume","s-gone","fix the login bug"]|grok --resume s-gone' \
  'without id|grok||["grok","fix the login bug"]|grok --continue'; do
  IFS='|' read -r what agent sid argv want <<<"$spec"
  row="$(jq -nc --arg a "$agent" --arg s "$sid" --argjson v "$argv" \
    '{address:"t-dead",agent:$a,cwd:"/wt",labels:{},argv:$v}
     + (if $s != "" then {session_id:$s} else {} end)')"
  : >"$FIX/fixtures/calls.log"; : >"$FIX/fixtures/run.log"; : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  first="$(grep -m1 '^run ' "$FIX/fixtures/calls.log" 2>/dev/null | sed 's/.* -- //' || true)"
  [ "$runs" -eq 1 ] && [ "$first" = "$want" ] && [ ! -s "$FIX/fixtures/send.log" ] \
    && [ "$(wc -l <"$FIX/fixtures/run.log")" -eq 1 ] \
    && ok "watcher gone prompt row ($what) launches once without the prompt" \
    || bad "prompt gone $what runs=$runs first=$first send=$(cat "$FIX/fixtures/send.log") calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log")"
done

echo "== watcher records a wrapper terminal as its agent with the session id =="
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t1"}]}'
write_get t1 "$(hc_wrapper_get_body t1 /wt claude sess-wrap-1 '{"herdr.space":"sp1","herdr.tab":"tb1"}')"
rows="$(sync_and_rows)"
want_wrap_argv="$(hc_wrapper_argv claude sess-wrap-1)"
jq -e --argjson v "$want_wrap_argv" \
  'length == 1 and .[0].agent == "claude" and .[0].session_id == "sess-wrap-1"
   and .[0].argv == $v and .[0].labels["herdr.space"] == "sp1"' <<<"$rows" >/dev/null \
  && ok "wrapper terminal is recorded as its agent with session id and raw argv" \
  || bad "wrapper row: $rows"
rm -f "$HC_RESUME_RECORD_FILE"
write_ls '{"terminals":[{"address":"t2"}]}'
write_get t2 "$(hc_wrapper_get_body t2 /wt grok sess-wrap-2 '{}')"
rows="$(sync_and_rows)"
jq -e --argjson v "$(hc_wrapper_argv grok sess-wrap-2)" \
  'length == 1 and .[0].agent == "grok" and .[0].session_id == "sess-wrap-2" and .[0].argv == $v' \
  <<<"$rows" >/dev/null \
  && ok "unlabeled wrapper terminal is still recorded as its agent" \
  || bad "unlabeled wrapper row: $rows"

echo "== watcher matches direct and wrapper resume rows both ways =="
direct_row="$(hc_record_row t-dead claude /wt '["claude","--resume","sess-r1"]' | jq -c '. + {session_id:"sess-r1"}')"
wrapper_row="$(hc_wrapper_record_row t-dead claude sess-r1 /wt)"
legacy_row="$(hc_legacy_wrapper_shell_row t-dead /wt claude sess-r1)"
direct_term="$(hc_get_body t9 /wt '["claude","--resume","sess-r1"]')"
wrapper_term="$(hc_wrapper_get_body t9 /wt claude sess-r1)"
direct_live="$(jq -nc --argjson t "$direct_term" '{t9:$t}')"
wrapper_live="$(jq -nc --argjson t "$wrapper_term" '{t9:$t}')"
for spec in \
  "direct row/wrapper live|$direct_row|$wrapper_live" \
  "wrapper row/direct live|$wrapper_row|$direct_live" \
  "wrapper row/wrapper live|$wrapper_row|$wrapper_live" \
  "legacy shell row/direct live|$legacy_row|$direct_live" \
  "legacy shell row/wrapper live|$legacy_row|$wrapper_live"; do
  IFS='|' read -r what row live <<<"$spec"
  got="$(plan_actions "$row" "$live")"
  [ "$got" = "t-dead rebind t9" ] && ok "watcher rebinds $what" \
    || bad "watcher $what: $got"
done

echo "== watcher keeps direct and wrapper rows with one id one to one =="
rows="$(jq -nc --argjson a "$(jq -c '.address="t-a"' <<<"$direct_row")" \
  --argjson b "$(jq -c '.address="t-b"' <<<"$wrapper_row")" '[$a,$b]')"
got="$(plan_actions "$rows" "$direct_live" | tr '\n' ' ')"
rebinds="$(grep -c ' rebind t9 ' <<<"$got" || true)"
drops="$(grep -c ' drop - ' <<<"$got" || true)"
launches="$(grep -c ' launch - ' <<<"$got" || true)"
[ "$rebinds" -eq 1 ] && [ "$drops" -eq 1 ] && [ "$launches" -eq 0 ] \
  && ok "direct and wrapper rows with one id bind one live terminal one to one" \
  || bad "one-to-one plan: $got"

echo "== watcher sees a live wrapper: types nothing, launches nothing =="
for kind in direct wrapper legacy prompted; do
  case "$kind" in
    direct) row="$(jq -c '.address="t1"' <<<"$direct_row")" ;;
    wrapper) row="$(jq -c '.address="t1"' <<<"$wrapper_row")" ;;
    legacy) row="$(jq -c '.address="t1"' <<<"$legacy_row")" ;;
    prompted) row="$(jq -c '.address="t1" | .argv=["claude","--resume","sess-r1","fix the login bug"]' <<<"$direct_row")" ;;
  esac
  : >"$FIX/fixtures/calls.log"
  : >"$FIX/fixtures/send.log"
  write_ls '{"terminals":[{"address":"t1"}]}'
  write_get t1 "$(hc_wrapper_get_body t1 /wt claude sess-r1 '{}')"
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  rows="$(hc_resume_read_rows)"
  [ ! -s "$FIX/fixtures/send.log" ] && ! grep -q '^send ' "$FIX/fixtures/calls.log" \
    && ! grep -q '^run ' "$FIX/fixtures/calls.log" \
    && jq -e 'length == 1 and .[0].address == "t1" and .[0].agent == "claude"
              and .[0].session_id == "sess-r1" and .[0].argv[0] == "bash"' <<<"$rows" >/dev/null \
    && ok "watcher live wrapper ($kind row): no typing, no launch, recorded as agent" \
    || bad "live wrapper $kind rows=$rows calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log") send=$(cat "$FIX/fixtures/send.log")"
done

echo "== watcher row really gone is launched once with the wrapper argv =="
for kind in wrapper legacy; do
  if [ "$kind" = wrapper ]; then
    row="$(hc_wrapper_record_row t-dead claude sess-gone /wt)"
  else
    row="$(hc_legacy_wrapper_shell_row t-dead /wt claude sess-gone)"
  fi
  : >"$FIX/fixtures/calls.log"
  : >"$FIX/fixtures/send.log"
  : >"$FIX/fixtures/run.log"
  write_ls '{"terminals":[]}'
  jq -nc --argjson row "$row" '{rows:[$row]}' >"$HC_RESUME_RECORD_FILE"
  declare -gA HC_RESUME_PENDING=()
  tick
  tick
  runs="$(grep -c '^run ' "$FIX/fixtures/calls.log" || true)"
  [ "$runs" -eq 1 ] \
    && grep -q -- '-- bash -lc claude --resume sess-gone; exec bash -l$' "$FIX/fixtures/calls.log" \
    && [ ! -s "$FIX/fixtures/send.log" ] \
    && [ "$(wc -l <"$FIX/fixtures/run.log")" -eq 1 ] \
    && ok "watcher launches a gone $kind row once with its wrapper argv" \
    || bad "$kind gone runs=$runs calls=$(tr '\n' '|' <"$FIX/fixtures/calls.log") send=$(cat "$FIX/fixtures/send.log")"
done

adr="$DIR/docs/adr/0019-image-resume-record-for-hc.md"
[ -f "$adr" ] && grep -q 'volume' "$adr" \
  && ok "ADR-0019 ships with the change" \
  || bad "ADR-0019 missing"

require_path='.dev-server/hc-resume-record.json'
grep -q "$require_path" "$DIR/scripts/check-consistency.sh" \
  && ok "check-consistency pins resume record path" \
  || bad "check-consistency missing resume record path"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]