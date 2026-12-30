#!/usr/bin/env bash
# test-upgrade-labels-layout.sh - every snapshot label is restored on launched
# and adopted terminals, the layout document follows adopted rows, and a label
# that cannot be restored prints with its terminal and exits 41 (not 40).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-labels-layout.XXXXXX)"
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
BK="$FIX/bk/dev-box-preupgrade-teststamp"
mkdir -p "$BIN" "$SLEEP_BIN" "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol"

write_fake_sleep "$SLEEP_BIN/sleep" "$FIX/sleep.log"
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" \
  log="$FIX/docker.log" top="$FIX/top.txt" version=1.18.10 uid=2100 gid=2101 \
  started_at=2020-01-01T00:00:00Z inspect_id=fakeid readlink=/wt

reset_fixtures() {
  rm -rf "$HC_FIX" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/sleep.log" \
    "$FIX/docker.log" "$FIX/top.txt" "$FIX/manual-bk"
  mkdir -p "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol"
  rm -f "$BIN/python3"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  : >"$FIX/sleep.log"
  : >"$FIX/docker.log"
}

# write_break_label_check: a python3 wrapper that fails only label-check with a
# distinct cause; every other python3 call runs the real interpreter.
write_break_label_check() {
  local real_python
  real_python="$(command -v python3)"
  cat >"$BIN/python3" <<EOS
#!/usr/bin/env bash
if [ "\${2:-}" = label-check ]; then
  echo "broken label check input" >&2
  exit 2
fi
exec "$real_python" "\$@"
EOS
  chmod +x "$BIN/python3"
}

# term_json <address> <name|-> <cwd> <argv-json> <labels-json>
term_json() {
  local addr="$1" name="$2" cwd="$3" argv="$4" labels="$5"
  jq -nc --arg a "$addr" --arg n "$name" --arg c "$cwd" \
    --argjson v "$argv" --argjson l "$labels" \
    '($v[0] | split("/") | last) as $prog |
     {address:$a, cwd:$c, name:(if $n == "-" or $n == "" then null else $n end),
      labels:$l, status:{state:"idle"},
      foreground:{name:$prog, cwd:$c, argv:$v}}'
}

# add_live_term <address> <name|-> <cwd> <argv-json> <labels-json>:
# writes the get body and appends the address to ls.json.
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

# seed_layout <terminal-address>: one space/tab/pane pointing at that address.
seed_layout() {
  local term="$1"
  fake_hc_doc_seed "$HC_FIX" herdr-app "$(jq -nc --arg t "$term" '{
    spaces: [{
      id: "spA", name: "work", folder: "/config/wt", color: "teal",
      tabs: [{
        id: "tbA", name: "main",
        root: {id: "tbA", type: "row", children: [
          {id: "pA", type: "block", content: {terminal: $t}}
        ]}
      }]
    }]
  }')" 152
}

write_clear_deploy() {
  cat >"$FIX/deploy-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
  chmod +x "$FIX/deploy-clear.sh"
}

# write_adopt_deploy <path> <labels-json>: clears hc and leaves a same-session
# terminal t9 holding just those labels.
write_adopt_deploy() {
  local path="$1" labels="$2"
  cat >"$path" <<EOS
#!/usr/bin/env bash
HC_FIX='$HC_FIX'
$(declare -f term_json)
$(declare -f add_live_term)
jq -n '{terminals:[]}' >"\$HC_FIX/ls.json"
add_live_term t9 work /config/wt '["claude","--resume","s1"]' '$labels'
exit 0
EOS
  chmod +x "$path"
}

run_upgrade() {
  local deploy="$1"; shift
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u UPGRADE_HOST_PROC -u DEVSERVER_ACK_UNREVIVABLE \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_SKIP_RUNTIME_LIMITS=1 \
    UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_STAMP=teststamp REPO="$DIR" \
    UPGRADE_DEPLOY_CMD="$deploy" \
    PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

run_manual_revive() {
  local bk="$1"
  env -u UPGRADE_HC_GETS_FILE -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP \
    -u UPGRADE_DOCKER_TOP_FILE -u DEVSERVER_ACK_UNREVIVABLE \
    UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_HC_SETTLE_SEC=0.01 \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 UPGRADE_HOST_PROC="$FIX/proc" \
    DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
    PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/revive-sessions.sh" dev-box dev "$bk/live-sessions.csv" "$bk"
}

all_labels='{"herdr.space":"spA","herdr.tab":"tbA","where":"worktree","title":"Review PR"}'
all_labels_sorted='{"herdr.space":"spA","herdr.tab":"tbA","title":"Review PR","where":"worktree"}'

echo "== launched row keeps every snapshot label and layout points at the live terminal =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_clear_deploy
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
addr="$(jq -r '.terminals[0].address' "$HC_FIX/ls.json" 2>/dev/null)"
labels="$(jq -cS '.labels' "$HC_FIX/get/$addr.json" 2>/dev/null)"
doc_term="$(jq -r '.value.spaces[0].tabs[0].root.children[0].content.terminal' "$HC_FIX/docs/herdr-app.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ -n "$addr" ] && [ "$labels" = "$all_labels_sorted" ] \
  && [ "$doc_term" = "$addr" ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "launched row carries where, title, herdr.space and herdr.tab; layout follows it" \
  || bad "launched labels rc=$rc addr=$addr labels=$labels doc=$doc_term out=$out"

echo "== herdr.seen is restored on launch but changed or missing at the check exits 0 =="
reset_fixtures
add_live_term t1 work-one /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tbA","where":"worktree","herdr.seen":"v1"}'
add_live_term t2 work-two /config/wt '["claude","--resume","s2"]' \
  '{"herdr.space":"spA","herdr.tab":"tbB","where":"worktree","herdr.seen":"v1"}'
seed_layout t1
write_clear_deploy
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ]; then
  out="\$("$BIN/hc.impl" "\$@")"; rc=\$?
  if [ "\$rc" -eq 0 ]; then
    addr="\$(printf '%s\n' "\$out" | sed -n 's/.*"address":"\([^"]*\)".*/\1/p' | tail -n 1)"
    f="$HC_FIX/get/\$addr.json"
    if [ "\$addr" = t-run-1 ]; then
      jq '.labels["herdr.seen"]="app-seen-2"' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
    else
      jq 'del(.labels["herdr.seen"])' "\$f" >"\$f.tmp" && mv "\$f.tmp" "\$f"
    fi
  fi
  printf '%s\n' "\$out"
  exit "\$rc"
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
a1="$(jq -r '.terminals[0].address' "$HC_FIX/ls.json" 2>/dev/null)"
a2="$(jq -r '.terminals[1].address' "$HC_FIX/ls.json" 2>/dev/null)"
seen_runs="$(grep -c -- '^run .*--label herdr.seen=v1 ' "$HC_FIX/calls.log" || true)"
seen_changed="$(jq -r '.labels["herdr.seen"] // empty' "$HC_FIX/get/$a1.json" 2>/dev/null)"
seen_missing="$(jq -r '.labels["herdr.seen"] // empty' "$HC_FIX/get/$a2.json" 2>/dev/null)"
other="$(jq -r '.labels.where // empty' "$HC_FIX/get/$a1.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$a1" = t-run-1 ] && [ "$a2" = t-run-2 ] && [ "$seen_runs" -eq 2 ] \
  && [ "$seen_changed" = "app-seen-2" ] && [ -z "$seen_missing" ] && [ "$other" = "worktree" ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "herdr.seen is passed on hc run; changed or missing at the check still exits 0" \
  || bad "herdr.seen rc=$rc a1=$a1 a2=$a2 runs=$seen_runs changed=$seen_changed missing=$seen_missing where=$other out=$out"

echo "== adopted row keeps every snapshot label and layout points at its live terminal =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_adopt_deploy "$FIX/deploy-adopt.sh" '{"herdr.space":"spB","herdr.tab":"tbB"}'
rc=0
out="$(run_upgrade "$FIX/deploy-adopt.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
labels="$(jq -cS '.labels' "$HC_FIX/get/t9.json" 2>/dev/null)"
doc_ids="$(jq -r '[.value.spaces[0].id, .value.spaces[0].tabs[0].id, .value.spaces[0].tabs[0].root.children[0].content.terminal] | join(" ")' \
  "$HC_FIX/docs/herdr-app.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$labels" = "$all_labels_sorted" ] \
  && [ "$doc_ids" = "spA tbA t9" ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "adopted row carries every label and the layout pane moves to t9" \
  || bad "adopted labels rc=$rc runs=$runs labels=$labels doc=$doc_ids out=$out"

echo "== adopted row replaces a different herdr.tab and another label value, exit 0 =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tbA","title":"Review PR"}'
seed_layout t1
write_adopt_deploy "$FIX/deploy-adopt.sh" \
  '{"herdr.space":"spA","herdr.tab":"tbB","title":"Old title"}'
rc=0
out="$(run_upgrade "$FIX/deploy-adopt.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
tab="$(jq -r '.labels["herdr.tab"] // empty' "$HC_FIX/get/t9.json" 2>/dev/null)"
title="$(jq -r '.labels.title // empty' "$HC_FIX/get/t9.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$tab" = "tbA" ] && [ "$title" = "Review PR" ] \
  && grep -qx 'label t9 herdr.tab=tbA' "$HC_FIX/calls.log" \
  && grep -qx 'label t9 title=Review PR' "$HC_FIX/calls.log" \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "adopted row replaces existing tab and title with the snapshot values, exit 0" \
  || bad "replace adopted labels rc=$rc runs=$runs tab=$tab title=$title out=$out"

echo "== layout map follows the shared identity rule, not labels alone =="
map_snap='{"agents":[{"address":"t1","name":"work","cwd":"/wt","argv":["claude","--resume","s1"],"resume_id":"s1","mode":"tui","source":"hc","labels":{"herdr.space":"spA","herdr.tab":"tbA","where":"worktree"}}]}'
live_named='{"t9":{"name":"work","cwd":"/wt","labels":{"herdr.space":"spB","herdr.tab":"tbB"},"foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"}}}'
live_shell='{"t9":{"name":"work","cwd":"/wt","labels":{"herdr.space":"spA","herdr.tab":"tbA"},"foreground":{"argv":["bash"],"cwd":"/wt","name":"bash"}}}'
printf '%s' "$live_named" >"$FIX/map-live.json"
map_named="$(printf '%s' "$map_snap" | UPGRADE_LIVE_GETS_FILE="$FIX/map-live.json" UPGRADE_ACKED_PRINT=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" layout-map | jq -cS .)"
printf '%s' "$live_shell" >"$FIX/map-live.json"
map_shell="$(printf '%s' "$map_snap" | UPGRADE_LIVE_GETS_FILE="$FIX/map-live.json" UPGRADE_ACKED_PRINT=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" layout-map | jq -cS .)"
[ "$map_named" = '{"t1":"t9"}' ] && [ "$map_shell" = '{}' ] \
  && ok "layout-map maps a named same-session terminal on another tab and not a bare shell" \
  || bad "layout-map named=$map_named shell=$map_shell"

echo "== snapshot label post-check matches a row by the shared identity rule =="
jq -n '{container:"dev-box",agents:[{address:"t1",source:"hc",name:"work",
  cwd:"/wt",argv:["claude","--resume","s1"],mode:"tui",
  labels:{"herdr.space":"spA","herdr.tab":"tbA"}}]}' >"$FIX/covers-snap.json"
jq -n '{terminals:[{address:"t9",name:"work",cwd:"/wt",
  argv:["claude","--resume","s1"],labels:{"herdr.space":"spA","herdr.tab":"tbA"}}]}' \
  >"$FIX/covers-report.json"
rc=0
python3 "$DIR/scripts/lib/upgrade_revive.py" snapshot-covers-labels \
  "$FIX/covers-snap.json" "$FIX/covers-report.json" || rc=$?
[ "$rc" -eq 0 ] \
  && ok "snapshot-covers-labels matches a named row at another address by the shared rule" \
  || bad "snapshot-covers-labels rc=$rc"

echo "== a label that cannot be restored prints with its terminal and exits 41 =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_adopt_deploy "$FIX/deploy-adopt.sh" '{"herdr.space":"spB","herdr.tab":"tbB"}'
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = label ] && [ "\${3:-}" = where=worktree ]; then
  echo "hc: cannot set label" >&2
  exit 1
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
rc=0
out="$(run_upgrade "$FIX/deploy-adopt.sh" .env.fake dev-box dev 2>&1)" || rc=$?
errline="$(printf '%s\n' "$out" | grep -E '^revive error: .*terminal t9 .*where=worktree' || true)"
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
[ "$rc" -eq 41 ] && [ -n "$errline" ] && [ -z "$missing" ] \
  && [ "$(jq -r '.labels.where // empty' "$HC_FIX/get/t9.json" 2>/dev/null)" = "" ] \
  && [ "$(jq -r '.labels.title // empty' "$HC_FIX/get/t9.json" 2>/dev/null)" = "Review PR" ] \
  && ok "unrestored adopted label prints terminal and label and exits 41, not 40" \
  || bad "adopted label failure rc=$rc errline=$errline missing=$missing labels=$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null) out=$out"

echo "== a launched row missing a snapshot label exits 41 with its terminal =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_clear_deploy
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ]; then
  args=("\$1"); shift
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "--label" ] && [ "\${2:-}" = "title=Review PR" ]; then shift 2; continue; fi
    args+=("\$1"); shift
  done
  exec "$BIN/hc.impl" "\${args[@]}"
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
addr="$(jq -r '.terminals[0].address' "$HC_FIX/ls.json" 2>/dev/null)"
errline="$(printf '%s\n' "$out" | grep -E "^revive error: .*terminal $addr .*title=Review PR" || true)"
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
doc_term="$(jq -r '.value.spaces[0].tabs[0].root.children[0].content.terminal' "$HC_FIX/docs/herdr-app.json" 2>/dev/null)"
[ "$rc" -eq 41 ] && [ -n "$addr" ] && [ -n "$errline" ] && [ -z "$missing" ] \
  && [ "$(jq -r '.labels.where // empty' "$HC_FIX/get/$addr.json" 2>/dev/null)" = "worktree" ] \
  && [ "$(jq -r '.labels.title // empty' "$HC_FIX/get/$addr.json" 2>/dev/null)" = "" ] \
  && [ "$doc_term" = "$addr" ] \
  && ok "launched row missing title prints terminal and label and exits 41" \
  || bad "launched label failure rc=$rc addr=$addr errline=$errline missing=$missing doc=$doc_term out=$out"

echo "== label check fails closed on broken input =="
mkdir -p "$FIX/broken-bk"
printf '{not json' >"$FIX/broken-snap.json"
printf '{}' >"$FIX/broken-live.json"
env UPGRADE_NO_SUDO=1 PATH="$BIN:/bin:/usr/bin" bash -c '
  . "$1"
  upgrade_write_label_errors "$2" "$3" "$4" 0
' _ "$DIR/scripts/lib/agent-upgrade.sh" "$FIX/broken-bk" "$FIX/broken-snap.json" "$FIX/broken-live.json"
broken_lines="$(wc -l <"$FIX/broken-bk/label-errors.txt" 2>/dev/null | tr -d ' ')"
broken_err="$(cat "$FIX/broken-bk/label-errors.txt" 2>/dev/null)"
[ "$broken_lines" = "1" ] \
  && printf '%s\n' "$broken_err" | grep -qE '^revive error: label check failed: .*JSONDecodeError' \
  && ok "broken snapshot input writes one label check failure line" \
  || bad "broken input lines=$broken_lines err=$broken_err"

echo "== a label check that cannot run ends in 41 and says so =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_clear_deploy
write_break_label_check
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
errline="$(printf '%s\n' "$out" | grep -E '^revive error: label check failed: broken label check input' || true)"
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
[ "$rc" -eq 41 ] && [ -n "$errline" ] && [ -z "$missing" ] \
  && ok "failed label check names the cause and exits 41, not 0" \
  || bad "broken label check rc=$rc errline=$errline missing=$missing out=$out"

echo "== a missing session still exits 40 when the label check fails =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
seed_layout t1
write_clear_deploy
touch "$HC_FIX/block_run"
write_break_label_check
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
errline="$(printf '%s\n' "$out" | grep -E '^revive error: label check failed: broken label check input' || true)"
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
[ "$rc" -eq 40 ] && [ -n "$errline" ] && [ -n "$missing" ] \
  && ok "missing session still exits 40 over a failed label check" \
  || bad "40 precedence rc=$rc errline=$errline missing=$missing out=$out"
rm -f "$BIN/python3" "$HC_FIX/block_run"

echo "== manual revive prints an unrestored label and exits 41 =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' "$all_labels"
mkdir -p "$FIX/manual-bk"
jq -n --argjson l "$all_labels" '{container:"dev-box",agents:[{
  address:"t1",source:"hc",mode:"tui",name:"work",cwd:"/config/wt",
  argv:["claude","--resume","s1"],resume_id:"s1",labels:$l}]}' >"$FIX/manual-bk/agents.json"
printf 'id,adapter,state,label\n' >"$FIX/manual-bk/live-sessions.csv"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
rm -f "$HC_FIX/get/"*.json
add_live_term t9 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spB","herdr.tab":"tbB"}'
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = label ] && [ "\${3:-}" = where=worktree ]; then
  echo "hc: cannot set label" >&2
  exit 1
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
rc=0
out="$(run_manual_revive "$FIX/manual-bk" 2>&1)" || rc=$?
errline="$(printf '%s\n' "$out" | grep -E '^revive error: .*terminal t9 .*where=worktree' || true)"
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
[ "$rc" -eq 41 ] && [ -n "$errline" ] && [ -z "$missing" ] \
  && ok "manual revive prints the terminal and unrestored label and exits 41" \
  || bad "manual label failure rc=$rc errline=$errline missing=$missing out=$out"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
