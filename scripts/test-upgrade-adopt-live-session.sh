#!/usr/bin/env bash
# test-upgrade-adopt-live-session.sh - one same-session identity rule for the
# revive, N/N, approved-plan count, layout map and resume-record watcher, and
# adoption of live terminals before/at launch (spec #45, ticket #57).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/hc-fixtures.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-adopt-live.XXXXXX)"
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
REAL_PYTHON3="$(command -v python3)"
mkdir -p "$BIN" "$SLEEP_BIN" "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol"

write_fake_sleep "$SLEEP_BIN/sleep" "$FIX/sleep.log"
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" \
  log="$FIX/docker.log" top="$FIX/top.txt" version=1.18.10 uid=2100 gid=2101 \
  started_at=2020-01-01T00:00:00Z inspect_id=fakeid readlink=/wt
cat >"$BIN/python3" <<EOS
#!/usr/bin/env bash
is_repo_spaces=0
want_repo_spaces=0
for a in "\$@"; do
  if [ "\$want_repo_spaces" = 1 ]; then
    [ "\$a" = repo-spaces ] && is_repo_spaces=1
    want_repo_spaces=0
  fi
  case "\$a" in *upgrade_revive.py) want_repo_spaces=1 ;; esac
done
if [ "\$is_repo_spaces" = 1 ] && [ -f "$FIX/inject_on_repo_spaces" ]; then
  rm -f "$FIX/inject_on_repo_spaces"
  bash "$FIX/inject_hook" || exit \$?
fi
exec "$REAL_PYTHON3" "\$@"
EOS
chmod +x "$BIN/python3"

reset_fixtures() {
  rm -rf "$HC_FIX" "$FIX/bk" "$FIX/inst" "$FIX/vol" "$FIX/sleep.log" \
    "$FIX/docker.log" "$FIX/top.txt" "$FIX/late-ls-count" \
    "$FIX/late-holder.done" "$FIX/run-hook.done" "$FIX/deploy.marker" \
    "$FIX/inject_hook" "$FIX/inject_on_repo_spaces" "$FIX/drop_hold_on_ls" \
    "$FIX/bulk-ls.json" "$FIX/vol/.dev-server"
  mkdir -p "$HC_FIX/get" "$FIX/bk" "$FIX/inst" "$FIX/vol"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  : >"$FIX/sleep.log"
  : >"$FIX/docker.log"
}

# term_json <address> <name|-> <cwd> <argv-json> [labels-json] [created_ms]
term_json() {
  local addr="$1" name="$2" cwd="$3" argv="$4" labels="${5:-}" created="${6:-}"
  [ -n "$labels" ] || labels='{"herdr.space":"sp1","herdr.tab":"tb1"}'
  jq -nc --arg a "$addr" --arg n "$name" --arg c "$cwd" \
    --argjson v "$argv" --argjson l "$labels" --arg created "$created" \
    '($v[0] | split("/") | last) as $prog |
     {address:$a, cwd:$c, name:(if $n == "-" or $n == "" then null else $n end),
      labels:$l, status:{state:"idle"},
      foreground:{name:(if $prog == "harness" then "bash" else $prog end),
                  cwd:$c, argv:$v}}
     + (if $created == "" then {} else {created_ms:($created|tonumber)} end)'
}

# add_live_term <address> <name|-> <cwd> <argv-json> [labels-json] [created_ms]:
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

reset_ls() {
  jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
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

# verify_nn_run <snapshot-file> <live-file> <out-json> <rc-file> [acked-print]
verify_nn_run() {
  local rc=0
  UPGRADE_LIVE_GETS_FILE="$2" UPGRADE_ACKED_PRINT="${5:-0}" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" verify-nn <"$1" >"$3.raw" || rc=$?
  jq -S . "$3.raw" >"$3"
  printf '%s' "$rc" >"$4"
}

# identity_snapshot <address> <name|-> <cwd> <argv-json> [labels-json]
identity_snapshot() {
  local addr="$1" name="$2" cwd="$3" argv="$4" labels="${5:-}"
  [ -n "$labels" ] || labels='{"herdr.space":"spA","herdr.tab":"tbA"}'
  term_json "$addr" "$name" "$cwd" "$argv" "$labels" >"$FIX/body.json"
  local gets
  gets="$(jq -c --arg a "$addr" --argjson t "$(cat "$FIX/body.json")" '{($a):$t}' <<< '{}')"
  printf '%s' "$gets" >"$FIX/snap-gets.json"
  env -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP_FILE \
    UPGRADE_HC_GETS_FILE="$FIX/snap-gets.json" UPGRADE_DOCKER_TOP=$'PID ARGS\n1 /sbin/init' \
    python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box s
}

# snapshot_from_live <address...>: build one snapshot from the get bodies of the fixture.
snapshot_from_live() {
  local gets='{}' a body
  for a in "$@"; do
    body="$(cat "$HC_FIX/get/$a.json")"
    gets="$(jq -c --argjson g "$gets" --arg a "$a" --argjson t "$body" '$g + {($a): $t}' <<<"{}")"
  done
  printf '%s' "$gets" >"$FIX/snap-gets.json"
  env -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP_FILE \
    UPGRADE_HC_GETS_FILE="$FIX/snap-gets.json" UPGRADE_DOCKER_TOP=$'PID ARGS\n1 /sbin/init' \
    python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box s
}

# backup_from_live <backup-dir> <address...>: agents.json and an empty Kepler CSV.
backup_from_live() {
  local bk="$1"; shift
  rm -rf "$bk"
  mkdir -p "$bk"
  snapshot_from_live "$@" >"$bk/agents.json"
  printf 'id,adapter,state,label\n' >"$bk/live-sessions.csv"
}

# write_repo_shell_hook [space]: arm the python3 wrapper to create a live
# repo-space shell at /config/repo when the repo-spaces list is computed.
write_repo_shell_hook() {
  local space="${1:-spOther}" labels
  labels="$(jq -nc --arg sp "$space" '{"herdr.space":$sp,"title":"repo keep"}')"
  cat >"$FIX/inject_hook" <<EOS
#!/usr/bin/env bash
set -e
jq --arg a t-repo '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
$(declare -f term_json)
term_json t-repo - /config/repo '["bash"]' '$labels' >"$HC_FIX/get/t-repo.json"
EOS
  chmod +x "$FIX/inject_hook"
  touch "$FIX/inject_on_repo_spaces"
}

# identity_case <name> <live-name|-> <live-labels-json> <live-argv-json> <want: ok|missing>
identity_case() {
  local what="$1" live_name="$2" live_labels="$3" live_argv="$4" want="$5"
  local snap live rc=0
  snap="$(identity_snapshot t1 work /wt '["grok","p one"]' '{"herdr.space":"spA","herdr.tab":"tbA"}')"
  printf '%s' "$snap" >"$FIX/id-snap.json"
  jq -nc --argjson t "$(term_json t9 "$live_name" /wt "$live_argv" "$live_labels")" \
    '{t9:$t}' >"$FIX/id-live.json"
  verify_nn_run "$FIX/id-snap.json" "$FIX/id-live.json" "$FIX/id-nn.json" "$FIX/id-rc"
  local got=ok
  [ "$(cat "$FIX/id-rc")" -eq 0 ] || got=missing
  [ "$got" = "$want" ] \
    && ok "identity N/N $what: $got" \
    || bad "identity N/N $what: want=$want got=$got out=$(cat "$FIX/id-nn.json")"
  # The revive and layout map use the same rule.
  local mapped
  mapped="$(UPGRADE_LIVE_GETS_FILE="$FIX/id-live.json" UPGRADE_ACKED_PRINT=0 \
    python3 "$DIR/scripts/lib/upgrade_revive.py" layout-map <"$FIX/id-snap.json" \
    | jq -r '.["t1"] // empty')"
  local revive_addr
  revive_addr="$(printf '%s' "$snap" | UPGRADE_LIVE_GETS_FILE="$FIX/id-live.json" \
    UPGRADE_LAYOUT_FILE=/nonexistent python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
    | jq -r '.agents[0].live_address // empty')"
  if [ "$want" = ok ]; then
    [ "$mapped" = t9 ] && [ "$revive_addr" = t9 ] \
      && ok "identity revive/layout-map $what: t1 -> t9" \
      || bad "identity revive/layout-map $what: map=$mapped revive=$revive_addr"
  else
    [ -z "$mapped" ] && [ -z "$revive_addr" ] \
      && ok "identity revive/layout-map $what: no match" \
      || bad "identity revive/layout-map $what: map=$mapped revive=$revive_addr"
  fi
}

# watcher_case <what> <row-json> <live-json> <want-action> <want-to>
watcher_case() {
  local what="$1" row="$2" live="$3" want_action="$4" want_to="$5"
  printf '%s' "$live" >"$FIX/watcher-live.json"
  printf '[%s]' "$row" | HC_RESUME_LIVE_GETS_FILE="$FIX/watcher-live.json" \
    python3 "$DIR/scripts/lib/hc_resume_watcher.py" plan >"$FIX/watcher-plan.jsonl"
  local got_action got_to
  got_action="$(jq -r '.action' "$FIX/watcher-plan.jsonl")"
  got_to="$(jq -r '.to // ""' "$FIX/watcher-plan.jsonl")"
  [ "$got_action" = "$want_action" ] && [ "$got_to" = "$want_to" ] \
    && ok "identity watcher $what: $got_action ${got_to:-}" \
    || bad "identity watcher $what: want=$want_action ${want_to:-} got=$got_action ${got_to:-}"
}

# One live terminal backs only one snapshot row, and the watcher follows the
# same name/session/folder identity rule.
echo "== identity rule: named rows ignore Herdr labels, a name alone never proves a session =="
identity_case "named row with another tab adopts" work '{"herdr.space":"spB","herdr.tab":"tbB"}' '["grok","--continue"]' ok
identity_case "same name, other program stays missing" work '{"herdr.space":"spA","herdr.tab":"tbA"}' '["bash"]' missing
identity_case "same name, other prompt argv stays missing" work '{"herdr.space":"spA","herdr.tab":"tbA"}' '["grok","--continue","something else"]' missing
identity_case "other name, same program stays missing" other '{"herdr.space":"spA","herdr.tab":"tbA"}' '["grok","--continue"]' missing

# Named resume row: another tab adopts; with that tab another session id stays missing.
identity_case_resume() {
  local what="$1" live_name="$2" live_labels="$3" live_argv="$4" want="$5"
  local snap live rc=0
  snap="$(identity_snapshot t1 work /wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}')"
  printf '%s' "$snap" >"$FIX/id-snap.json"
  jq -nc --argjson t "$(term_json t9 "$live_name" /wt "$live_argv" "$live_labels")" \
    '{t9:$t}' >"$FIX/id-live.json"
  verify_nn_run "$FIX/id-snap.json" "$FIX/id-live.json" "$FIX/id-nn.json" "$FIX/id-rc"
  local got=ok
  [ "$(cat "$FIX/id-rc")" -eq 0 ] || got=missing
  [ "$got" = "$want" ] \
    && ok "identity N/N $what: $got" \
    || bad "identity N/N $what: want=$want got=$got out=$(cat "$FIX/id-nn.json")"
  local revive_addr
  revive_addr="$(printf '%s' "$snap" | UPGRADE_LIVE_GETS_FILE="$FIX/id-live.json" \
    UPGRADE_LAYOUT_FILE=/nonexistent python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
    | jq -r '.agents[0].live_address // empty')"
  if [ "$want" = ok ]; then
    [ "$revive_addr" = t9 ] && ok "identity revive $what: t1 -> t9" \
      || bad "identity revive $what: revive=$revive_addr"
  else
    [ -z "$revive_addr" ] && ok "identity revive $what: no match" \
      || bad "identity revive $what: revive=$revive_addr"
  fi
}
echo "== identity rule: named resume rows =="
identity_case_resume "named resume row with another tab adopts" work '{"herdr.space":"spB","herdr.tab":"tbB"}' '["claude","--resume","s1"]' ok
identity_case_resume "named resume row with that tab, another session id stays missing" work '{"herdr.space":"spA","herdr.tab":"tbA"}' '["claude","--resume","s2"]' missing
identity_case_resume "named resume row with the same name and a bare shell stays missing" work '{"herdr.space":"spA","herdr.tab":"tbA"}' '["bash"]' missing

echo "== identity rule: unnamed resume rows ignore labels; unnamed no-id rows keep label match =="
identity_case_unnamed() {
  local what="$1" row_argv="$2" live_labels="$3" live_argv="$4" want="$5"
  local snap rc=0
  snap="$(identity_snapshot t1 - /wt "$row_argv" '{"herdr.space":"spA","herdr.tab":"tbA"}')"
  printf '%s' "$snap" >"$FIX/id-snap.json"
  jq -nc --argjson t "$(term_json t9 - /wt "$live_argv" "$live_labels")" \
    '{t9:$t}' >"$FIX/id-live.json"
  verify_nn_run "$FIX/id-snap.json" "$FIX/id-live.json" "$FIX/id-nn.json" "$FIX/id-rc"
  local got=ok
  [ "$(cat "$FIX/id-rc")" -eq 0 ] || got=missing
  [ "$got" = "$want" ] \
    && ok "identity N/N $what: $got" \
    || bad "identity N/N $what: want=$want got=$got out=$(cat "$FIX/id-nn.json")"
}
identity_case_unnamed "unnamed resume row with another tab adopts" '["claude","--resume","s1"]' \
  '{"herdr.space":"spB","herdr.tab":"tbB"}' '["claude","--resume","s1"]' ok
identity_case_unnamed "unnamed prompt row with another tab stays missing" '["grok","p one"]' \
  '{"herdr.space":"spB","herdr.tab":"tbB"}' '["grok","--continue"]' missing
identity_case_unnamed "unnamed prompt row with the label keeps matching" '["grok","p one"]' \
  '{"herdr.space":"spA","herdr.tab":"tbA"}' '["grok","--continue"]' ok

echo "== identity rule: watcher uses the same rule =="
row="$(jq -nc '{address:"t-dead",agent:"grok",session_id:"s1",cwd:"/wt",name:"work",
  argv:["grok","--resume","s1"],labels:{}}')"
watcher_case "named row, same name and session rebinds" "$row" \
  "$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--resume","s1"]' '{}' | jq --arg n work '.name=$n')" '{t9:$t}')" \
  rebind t9
watcher_case "named row, live without the name launches" "$row" \
  "$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--resume","s1"]' '{}')" '{t9:$t}')" \
  launch ""
watcher_case "named row, other name launches" "$row" \
  "$(jq -nc --argjson t "$(hc_get_body t9 /wt '["grok","--resume","s1"]' '{}' | jq '.name="other"')" '{t9:$t}')" \
  launch ""
shell_row="$(jq -nc '{address:"t-dead",agent:"shell",cwd:"/repo",name:"sh1",
  argv:["bash"],labels:{"herdr.space":"spA","herdr.tab":"tbA"}}')"
watcher_case "named shell ignores labels" "$shell_row" \
  "$(jq -nc --argjson t "$(hc_get_body t9 /repo '["bash"]' '{"herdr.space":"spB","herdr.tab":"tbB"}' | jq '.name="sh1"')" '{t9:$t}')" \
  rebind t9

echo "== end-to-end: named terminal already live adopts, bare shell stays missing =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-live-adopt.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spB","herdr.tab":"tbB"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-live-adopt.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-live-adopt.sh" .env.fake dev-box dev 2>&1)" || rc=$?
errs="$BK/revive-errors.jsonl"
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
labels="$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$live_n" -eq 1 ] \
  && [ ! -s "$errs" ] && [ "$labels" = '{"herdr.space":"spA","herdr.tab":"tbA"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "named live terminal adopts once, labels restored, exit 0" \
  || bad "named adopt rc=$rc runs=$runs live=$live_n labels=$labels errs=$(cat "$errs" 2>/dev/null) out=$out"

cat >"$FIX/deploy-live-shell.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 work /config/wt '["bash"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-live-shell.sh"
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
rc=0
out="$(run_upgrade "$FIX/deploy-live-shell.sh" .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING: address=t1 ' || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ -n "$missing" ] && [ "$live_n" -eq 1 ] \
  && printf '%s\n' "$missing" | grep -q 'name=work' \
  && printf '%s\n' "$missing" | grep -q 'reason=.*t9' \
  && printf '%s\n' "$missing" | grep -q 'bash' \
  && jq -e 'select(.address=="t1") | .kind=="hc_run"' "$errs" >/dev/null \
  && ok "same name live as a bare shell stays missing and exits 40, reason names t9 bash" \
  || bad "bare shell loss rc=$rc live=$live_n missing=$missing errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: another tab still adopts a named row; that tab with another session id exits 40 =="
reset_fixtures
add_live_term t1 work /config/wt '["grok","fix it"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-other-tab.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 work /config/wt '["grok","--continue"]' '{"herdr.space":"spB","herdr.tab":"tbB"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-other-tab.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-other-tab.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '.labels' "$HC_FIX/get/t9.json")" = '{"herdr.space":"spA","herdr.tab":"tbA"}' ] \
  && ok "named prompt row adopts a live terminal on another tab, exit 0" \
  || bad "other tab adopt rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-other-session.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 work /config/wt '["claude","--resume","s2"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-other-session.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-other-session.sh" .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING: address=t1 ' || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ -n "$missing" ] && [ "$live_n" -eq 1 ] \
  && printf '%s\n' "$missing" | grep -q 'reason=.*t9' \
  && printf '%s\n' "$missing" | grep -q -- '--resume s2' \
  && ok "that tab live with another session id stays missing and exits 40" \
  || bad "other session loss rc=$rc live=$live_n missing=$missing errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: name_taken adopts the same session, keeps missing for another program =="
reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
# The wrapper moves the fake hc aside and injects a same-session holder at the
# run: the pre-launch list did not hold it yet, hc run answers name_taken.
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/name-taken-injected" ]; then
  case " \$* " in
    *" --name work "*)
      : >"$FIX/name-taken-injected"
      printf '%s\n' '{"terminals":[{"address":"t9"}]}' >"$HC_FIX/ls.json"
      $(declare -f term_json)
      term_json t9 work /config/wt '["claude","--resume","s1"]' '{}' >"$HC_FIX/get/t9.json"
      printf '%s\n' '{"error":{"kind":"name_taken","message":"a live terminal is already named \"work\""}}'
      exit 1 ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$live_n" -eq 1 ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null)" = '{"herdr.space":"spA","herdr.tab":"tbA"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "name_taken with the same session holder adopts once with labels, exit 0" \
  || bad "name_taken adopt rc=$rc live=$live_n labels=$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null) errs=$(cat "$errs" 2>/dev/null) out=$out"

reset_fixtures
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/deploy-holder-program.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 work /config/wt '["grok","--resume","s2"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-holder-program.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-holder-program.sh" .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING: address=t1 ' || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ -n "$missing" ] && [ "$live_n" -eq 1 ] \
  && printf '%s\n' "$missing" | grep -q 't9' \
  && printf '%s\n' "$missing" | grep -q 'grok' \
  && jq -e 'select(.address=="t1") | .kind=="hc_run"' "$errs" >/dev/null \
  && ok "name_taken with another program holder stays missing, reason names t9 grok, exit 40" \
  || bad "holder program loss rc=$rc live=$live_n missing=$missing errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: unnamed shell adopts; two shells with one live and one blocked exits 40 =="
reset_fixtures
add_live_term t1 - /config/repo '["bash"]' '{"herdr.space":"spR","title":"repo"}'
cat >"$FIX/deploy-shell-adopt.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 - /config/repo '["bash"]' '{"herdr.space":"spR"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-shell-adopt.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-shell-adopt.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$live_n" -eq 1 ] && [ ! -s "$errs" ] \
  && [ "$(jq -r '.labels.title // empty' "$HC_FIX/get/t9.json" 2>/dev/null)" = repo ] \
  && ok "unnamed shell already live adopts once and restores its missing label" \
  || bad "shell adopt rc=$rc runs=$runs live=$live_n labels=$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null) errs=$(cat "$errs" 2>/dev/null) out=$out"

reset_fixtures
add_live_term s1 - /config/repo '["bash"]' '{"herdr.space":"spR"}'
add_live_term s2 - /config/repo '["bash"]' '{"herdr.space":"spR"}'
cat >"$FIX/deploy-shell-one.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
$(declare -f term_json)
term_json t9 - /config/repo '["bash"]' '{"herdr.space":"spR"}' >"$HC_FIX/get/t9.json"
exit 0
EOS
chmod +x "$FIX/deploy-shell-one.sh"
touch "$HC_FIX/block_run"
rc=0
out="$(run_upgrade "$FIX/deploy-shell-one.sh" .env.fake dev-box dev 2>&1)" || rc=$?
missing_lines="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ "$(printf '%s\n' "$missing_lines" | grep -c .)" -eq 1 ] && [ "$live_n" -eq 1 ] \
  && printf '%s\n' "$missing_lines" | grep -qE 'address=s[12] ' \
  && ok "two unnamed shells, one live and one cannot launch: one missing, exit 40" \
  || bad "shell one loss rc=$rc live=$live_n missing=$missing_lines out=$out"
rm -f "$HC_FIX/block_run"

# approved_plan_from_dry <out-file>: the plan line of --dry-run.
approved_plan_from_dry() {
  local out rc=0
  out="$(run_upgrade "$FIX/deploy-clear.sh" --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  printf '%s\n' "$out" | tail -n 1 | sed -n 's/^plan: //p' >"$1"
  jq -e '.format == 1' "$1" >/dev/null
}

echo "== end-to-end: approved loss passes; one more loss exits 40 =="
approved_setup() {
  local with_loss="$1"
  reset_fixtures
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  add_live_term p1 chain-1-babysit-pr /config/wt \
    '["bash","/opt/skillbook-chain-1/launch.sh"]' \
    '{"title":"chain #1: babysit-pr","herdr.space":"spA","herdr.tab":"tbA"}' 42
  add_live_term t1 - /config/wt '["bash"]' '{"herdr.space":"sp1","herdr.tab":"tb1"}' 101
  [ "$with_loss" = yes ] && add_live_term t2 - /config/bad '["bash"]' '{"herdr.space":"sp2","herdr.tab":"tb2"}' 102
  mkdir -p "$FIX/plans"
  approved_plan_from_dry "$FIX/plans/approved.json"
}
approved_setup no
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" --approved-plan "$FIX/plans/approved.json" \
  .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && printf '%s\n' "$out" | grep -q '^approved losses:.*chain stage id=p1@42' \
  && ! printf '%s\n' "$out" | grep -qE '^MISSING:|revive error' \
  && ok "approved item not back passes with approved losses, exit 0" \
  || bad "approved loss rc=$rc out=$out"

approved_setup yes
printf '/config/bad' >"$HC_FIX/run_fails_in"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" --approved-plan "$FIX/plans/approved.json" \
  .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING:' || true)"
[ "$rc" -eq 40 ] \
  && printf '%s\n' "$out" | grep -q '^approved losses:.*chain stage id=p1@42' \
  && [ "$(printf '%s\n' "$missing" | grep -c .)" -eq 1 ] \
  && printf '%s\n' "$missing" | grep -q 'address=t2 ' \
  && ok "approved loss plus one more item not back exits 40 with both reported" \
  || bad "approved plus loss rc=$rc missing=$missing out=$out"
rm -f "$HC_FIX/run_fails_in"

echo "== end-to-end: before each launch the live list is current =="
# A terminal created between two launches is seen before the second launch.
reset_fixtures
add_live_term t1 work-one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tb1"}'
add_live_term t2 work-two /config/wt '["claude","--resume","s2"]' '{"herdr.space":"spA","herdr.tab":"tb2"}'
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/run-hook.done" ]; then
  case " \$* " in
    *" --name work-one "*)
      out="\$("$BIN/hc.impl" "\$@")"; rc=\$?
      if [ \$rc -eq 0 ]; then
        : >"$FIX/run-hook.done"
        jq --arg a t-hand-2 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" \\
          >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
        $(declare -f term_json)
        term_json t-hand-2 work-two /config/wt '["claude","--resume","s2"]' '{}' >"$HC_FIX/get/t-hand-2.json"
      fi
      printf '%s\n' "\$out"
      exit \$rc ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$live_n" -eq 2 ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '.labels' "$HC_FIX/get/t-hand-2.json" 2>/dev/null)" = '{"herdr.space":"spA","herdr.tab":"tb2"}' ] \
  && ok "live list before each launch sees a terminal created between launches" \
  || bad "current list rc=$rc runs=$runs live=$live_n labels=$(jq -c '.labels' "$HC_FIX/get/t-hand-2.json" 2>/dev/null) errs=$(cat "$errs" 2>/dev/null) out=$out"

# A terminal created after the phase's first list and before the first launch is
# never launched twice.
reset_fixtures
add_live_term t1 work-one /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tb1"}'
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = ls ] && [ -f "$FIX/deploy.marker" ]; then
  n=0
  [ -f "$FIX/late-ls-count" ] && n=\$(cat "$FIX/late-ls-count")
  n=\$((n + 1))
  printf '%s' "\$n" >"$FIX/late-ls-count"
  if [ "\$n" -eq 5 ]; then
    jq --arg a t-hand-1 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" \\
      >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
    $(declare -f term_json)
    term_json t-hand-1 work-one /config/wt '["claude","--resume","s1"]' '{}' >"$HC_FIX/get/t-hand-1.json"
  fi
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-clear-marker.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
: >"$FIX/deploy.marker"
exit 0
EOS
chmod +x "$FIX/deploy-clear-marker.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-clear-marker.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$live_n" -eq 1 ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '.labels' "$HC_FIX/get/t-hand-1.json" 2>/dev/null)" = '{"herdr.space":"spA","herdr.tab":"tb1"}' ] \
  && ok "terminal created before the first launch is never launched twice" \
  || bad "first launch rc=$rc runs=$runs live=$live_n ls=$(cat "$FIX/late-ls-count" 2>/dev/null) errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: a live same-session terminal replaces a dead fallback relaunch =="
reset_fixtures
add_live_term t1 - /config/wt '["claude"]' '{"herdr.space":"spA","herdr.tab":"tbA","title":"fallback keep"}'
printf -- '--continue' >"$HC_FIX/run_exits_in"
rm -f "$FIX/fallback-injected"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/fallback-injected" ]; then
  case " \$* " in
    *" -- claude --continue "*|*" -- claude --continue")
      out="\$( "$BIN/hc.impl" "\$@" )"; rc=\$?
      if [ \$rc -eq 0 ]; then
        : >"$FIX/fallback-injected"
        jq -nc '{address:"t9",cwd:"/config/wt",name:null,
          labels:{"herdr.space":"spA","herdr.tab":"tbA"},
          foreground:{name:"claude",cwd:"/config/wt",argv:["claude"]}}' >"$HC_FIX/get/t9.json"
        jq --arg a t9 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" >"$HC_FIX/ls.json.tmp" \\
          && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
      fi
      printf '%s\n' "\$out"
      exit \$rc ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-fallback-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-fallback-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-fallback-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
labels="$(jq -c '.labels' "$HC_FIX/get/t9.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$live_n" -eq 1 ] && [ ! -s "$errs" ] \
  && [ "$labels" = '{"herdr.space":"spA","herdr.tab":"tbA","title":"fallback keep"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "fallback relaunch adopts a live same-session terminal, restores labels, no duplicate" \
  || bad "fallback adopt rc=$rc runs=$runs live=$live_n labels=$labels errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: attach relaunch adopts a live same-session terminal, restores labels =="
reset_fixtures
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tb26"}'
add_live_term t27 - /config/wt '["hc","attach","t26"]' '{"herdr.space":"spA","herdr.tab":"tb27","title":"attach keep"}'
rm -f "$FIX/attach-injected"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/attach-injected" ]; then
  case " \$* " in
    *" -- claude --resume s1 "*|*" -- claude --resume s1")
      out="\$( "$BIN/hc.impl" "\$@" )"; rc=\$?
      if [ \$rc -eq 0 ]; then
        : >"$FIX/attach-injected"
        addr="\$(printf '%s' "\$out" | jq -r '.address // empty' 2>/dev/null)"
        jq -nc --arg a "\$addr" '{address:"t10",cwd:"/config/wt",name:null,
          labels:{"herdr.space":"spA","herdr.tab":"tb27"},
          foreground:{name:"hc",cwd:"/config/wt",argv:["hc","attach",\$a]}}' >"$HC_FIX/get/t10.json"
        jq --arg a t10 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" >"$HC_FIX/ls.json.tmp" \\
          && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
      fi
      printf '%s\n' "\$out"
      exit \$rc ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-attach-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-attach-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-attach-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
labels="$(jq -c '.labels' "$HC_FIX/get/t10.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$live_n" -eq 2 ] && [ ! -s "$errs" ] \
  && [ "$labels" = '{"herdr.space":"spA","herdr.tab":"tb27","title":"attach keep"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "attach relaunch adopts a live same-session terminal, restores labels, no duplicate" \
  || bad "attach adopt rc=$rc runs=$runs live=$live_n labels=$labels errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: attach name_taken with another program holder stays missing and exits 40 =="
reset_fixtures
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tb26"}'
add_live_term t27 attacher /config/wt '["hc","attach","t26"]' '{"herdr.space":"spA","herdr.tab":"tb27"}'
rm -f "$FIX/attach-holder-injected"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/attach-holder-injected" ]; then
  case " \$* " in
    *" -- claude --resume s1 "*|*" -- claude --resume s1")
      out="\$( "$BIN/hc.impl" "\$@" )"; rc=\$?
      if [ \$rc -eq 0 ]; then
        : >"$FIX/attach-holder-injected"
        jq -nc '{address:"t10",cwd:"/config/wt",name:"attacher",
          labels:{"herdr.space":"spA","herdr.tab":"tb27"},
          foreground:{name:"bash",cwd:"/config/wt",argv:["bash"]}}' >"$HC_FIX/get/t10.json"
        jq --arg a t10 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" >"$HC_FIX/ls.json.tmp" \\
          && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
      fi
      printf '%s\n' "\$out"
      exit \$rc ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-attach-holder.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-attach-holder.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-attach-holder.sh" .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING: address=t27 ' || true)"
errs="$BK/revive-errors.jsonl"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ -n "$missing" ] && [ "$live_n" -eq 2 ] \
  && printf '%s\n' "$missing" | grep -q 't10' \
  && printf '%s\n' "$missing" | grep -q 'bash' \
  && jq -e 'select(.address=="t27") | .kind=="hc_run"' "$errs" >/dev/null \
  && ok "attach name_taken with another program holder stays missing, reason names t10 bash, exit 40" \
  || bad "attach holder rc=$rc live=$live_n missing=$missing errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: a repo-space shell created before launch is adopted, not duplicated =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spPin","herdr.tab":"tbW"}'
add_live_term t27 attacher /config/repo '["hc","attach","t26"]' '{"herdr.space":"spPin","herdr.tab":"tbA"}'
write_repo_shell_hook spOther
cat >"$FIX/deploy-repo-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-repo-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-repo-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
repo_runs="$(grep -c '^run .*--cwd /config/repo -- bash$' "$HC_FIX/calls.log" || true)"
repo_shells="$(jq -s '[.[] | select(.cwd=="/config/repo" and ((.foreground.argv // [])|join(" "))=="bash")] | length' "$HC_FIX"/get/*.json 2>/dev/null || echo 0)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
errs="$BK/revive-errors.jsonl"
labels="$(jq -c '.labels' "$HC_FIX/get/t-repo.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$repo_runs" -eq 0 ] && [ "$repo_shells" -eq 1 ] && [ "$live_n" -eq 3 ] \
  && [ ! -s "$errs" ] && [ "$labels" = '{"herdr.space":"spPin","title":"repo keep"}' ] \
  && printf '%s\n' "$out" | grep -q 'repo spaces created 1$' \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "repo-space shell created before launch is adopted once, labels restored, no duplicate" \
  || bad "repo-space adopt rc=$rc repo_runs=$repo_runs shells=$repo_shells live=$live_n labels=$labels errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== end-to-end: a failed repo-space shell launch is still reported =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
printf '/config/repo' >"$HC_FIX/run_fails_in"
cat >"$FIX/deploy-repo-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-repo-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-repo-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
repo_runs="$(grep -c '^run .*--cwd /config/repo -- bash$' "$HC_FIX/calls.log" || true)"
[ "$rc" -eq 41 ] && [ "$repo_runs" -eq 1 ] \
  && printf '%s\n' "$out" | grep -q 'repo spaces created 0$' \
  && printf '%s\n' "$out" | grep -q 'repo space /config/repo: hc run failed: spawn_failed: cannot start a terminal in /config/repo' \
  && printf '%s\n' "$out" | grep -q '^post-check fail: dev-box: missing repo space for main checkout /config/repo' \
  && ok "failed repo-space shell launch is still reported and not counted" \
  || bad "repo-space failure rc=$rc repo_runs=$repo_runs out=$out"
rm -f "$HC_FIX/run_fails_in"

echo "== lost hold launches no repo-space shell =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
add_live_term t1 work /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
cat >"$FIX/inject_hook" <<EOS
#!/usr/bin/env bash
: >"$FIX/drop_hold_on_ls"
EOS
chmod +x "$FIX/inject_hook"
touch "$FIX/inject_on_repo_spaces"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = ls ] && [ -f "$FIX/drop_hold_on_ls" ]; then
  rm -f "$FIX/drop_hold_on_ls"
  rm -f "$FIX/vol/.dev-server/hc-upgrade-hold"
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
cat >"$FIX/deploy-repo-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-repo-clear.sh"
rc=0
out="$(UPGRADE_HOLD_LOST_WAIT_SEC=0 run_upgrade "$FIX/deploy-repo-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
mv -f "$BIN/hc.impl" "$BIN/hc"
repo_runs="$(grep -c '^run .*--cwd /config/repo -- bash$' "$HC_FIX/calls.log" || true)"
loss_n="$(printf '%s\n' "$out" | grep -c 'upgrade hold lost' || true)"
[ "$rc" -eq 40 ] && [ "$repo_runs" -eq 0 ] && [ "$loss_n" -eq 1 ] \
  && ok "hold lost during the repo-space live read launches no repo-space shell" \
  || bad "repo-space hold loss rc=$rc repo_runs=$repo_runs loss=$loss_n out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== manual revive uses the same identity rule =="
run_revive_sessions() {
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
manual_backup() {
  local bk="$1"
  rm -rf "$bk"
  mkdir -p "$bk"
  identity_snapshot t1 work /wt '["claude","--resume","s1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' >"$bk/agents.json"
  printf 'id,adapter,state,label\n' >"$bk/live-sessions.csv"
}
reset_fixtures
add_live_term t9 work /wt '["claude","--resume","s1"]' '{"herdr.space":"spB","herdr.tab":"tbB"}'
manual_backup "$FIX/manual-adopt"
rc=0
out="$(run_revive_sessions "$FIX/manual-adopt" 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] \
  && [ "$(jq -c '.labels' "$HC_FIX/get/t9.json")" = '{"herdr.space":"spA","herdr.tab":"tbA"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "manual revive adopts a named live terminal on another tab, exit 0" \
  || bad "manual adopt rc=$rc runs=$runs labels=$(jq -c '.labels' "$HC_FIX/get/t9.json") out=$out"

reset_fixtures
add_live_term t9 work /wt '["bash"]' '{"herdr.space":"spA","herdr.tab":"tbA"}'
manual_backup "$FIX/manual-loss"
rc=0
out="$(run_revive_sessions "$FIX/manual-loss" 2>&1)" || rc=$?
missing="$(printf '%s\n' "$out" | grep '^MISSING: address=t1 ' || true)"
[ "$rc" -ne 0 ] && [ -n "$missing" ] \
  && printf '%s\n' "$missing" | grep -q 't9' \
  && printf '%s\n' "$missing" | grep -q 'bash' \
  && ok "manual revive keeps a same-name bare shell missing and exits non-zero" \
  || bad "manual loss rc=$rc missing=$missing out=$out"

echo "== manual revive adopts a repo-space shell created before launch =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spPin","herdr.tab":"tbW"}'
add_live_term t27 attacher /config/repo '["hc","attach","t26"]' '{"herdr.space":"spPin","herdr.tab":"tbA"}'
backup_from_live "$FIX/manual-repo-adopt" t26 t27
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
write_repo_shell_hook spManual
rc=0
out="$(run_revive_sessions "$FIX/manual-repo-adopt" 2>&1)" || rc=$?
repo_runs="$(grep -c '^run .*--cwd /config/repo -- bash$' "$HC_FIX/calls.log" || true)"
repo_shells="$(jq -s '[.[] | select(.cwd=="/config/repo" and ((.foreground.argv // [])|join(" "))=="bash")] | length' "$HC_FIX"/get/*.json 2>/dev/null || echo 0)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
labels="$(jq -c '.labels' "$HC_FIX/get/t-repo.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$repo_runs" -eq 0 ] && [ "$repo_shells" -eq 1 ] && [ "$live_n" -eq 3 ] \
  && [ "$labels" = '{"herdr.space":"spPin","title":"repo keep"}' ] \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|revive error' \
  && ok "manual revive adopts a repo-space shell created before launch, labels restored, no duplicate" \
  || bad "manual repo-space adopt rc=$rc repo_runs=$repo_runs shells=$repo_shells live=$live_n labels=$labels out=$out"

echo "== 200 rows: docker calls do not grow with rows times terminals =="
reset_fixtures
ROWS=200
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
for i in $(seq 1 "$ROWS"); do
  a="m$i"
  jq -n --arg a "$a" '{address:$a,cwd:"/config/bulk",name:null,
    labels:{"herdr.space":"spBulk"},status:{state:"idle"},
    foreground:{name:"bash",cwd:"/config/bulk",argv:["bash"]}}' >"$HC_FIX/get/$a.json"
  jq --arg a "$a" '.terminals += [{address:$a}]' "$HC_FIX/ls.json" \
    >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
done
cat >"$FIX/deploy-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-clear.sh"
rc=0
out="$(run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev 2>&1)" || rc=$?
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
docker_calls="$(grep -c . "$FIX/docker.log" || true)"
max_calls=$((ROWS * 25))
[ "$rc" -eq 0 ] && [ "$live_n" -eq "$ROWS" ] && [ "$runs" -eq "$ROWS" ] \
  && [ ! -s "$errs" ] && [ "$docker_calls" -le "$max_calls" ] \
  && ok "200 rows: $docker_calls docker calls <= $max_calls, $ROWS live sessions" \
  || bad "200 rows rc=$rc live=$live_n runs=$runs docker=$docker_calls max=$max_calls errs=$(cat "$errs" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -5)"

echo "== 200 live rows: repo-space prelaunch refresh stays constant per launch =="
reset_fixtures
touch "$FIX/fixtures/git_worktree"
mv "$BIN/docker" "$BIN/docker.impl"
cat >"$BIN/docker" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = exec ]; then
  case " \$* " in
    *" git -C /config/wt2 rev-parse "*|*" git -C /config/repo2 rev-parse "*)
      printf '%s\n' /config/repo2/.git
      exit 0 ;;
  esac
fi
exec "$BIN/docker.impl" "\$@"
EOS
chmod +x "$BIN/docker"
ROWS2=200
add_live_term t1 w1 /config/wt '["claude","--resume","s1"]' '{"herdr.space":"spW1","herdr.tab":"tbW1"}'
add_live_term t2 w2 /config/wt2 '["claude","--resume","s2"]' '{"herdr.space":"spW2","herdr.tab":"tbW2"}'
python3 - "$HC_FIX" "$FIX/bulk-ls.json" "$ROWS2" <<'PY'
import json, os, sys
hc, out, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
terms = []
for i in range(1, n + 1):
    a = f"m{i}"
    body = {
        "address": a,
        "cwd": "/config/bulk",
        "name": None,
        "labels": {"herdr.space": "spBulk"},
        "status": {"state": "idle"},
        "foreground": {"name": "bash", "cwd": "/config/bulk", "argv": ["bash"]},
    }
    with open(os.path.join(hc, "get", a + ".json"), "w", encoding="utf-8") as f:
        json.dump(body, f)
    terms.append({"address": a})
with open(out, "w", encoding="utf-8") as f:
    json.dump({"terminals": terms}, f)
PY
cat >"$FIX/deploy-repo-bulk.sh" <<EOS
#!/usr/bin/env bash
cp "$FIX/bulk-ls.json" "$HC_FIX/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-repo-bulk.sh"
: >"$HC_FIX/calls.log"
: >"$FIX/docker.log"
rc=0
out="$(run_upgrade "$FIX/deploy-repo-bulk.sh" .env.fake dev-box dev 2>&1)" || rc=$?
mv -f "$BIN/docker.impl" "$BIN/docker"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
errs="$BK/revive-errors.jsonl"
run1_line="$(grep -n -m1 '^run .*--cwd /config/repo -- bash$' "$HC_FIX/calls.log" | cut -d: -f1)"
run2_line="$(grep -n -m1 '^run .*--cwd /config/repo2 -- bash$' "$HC_FIX/calls.log" | cut -d: -f1)"
ls_before_run1="$(grep -n '^ls --json$' "$HC_FIX/calls.log" | awk -F: -v r="${run1_line:-0}" '$1<r{last=$1} END{print last+0}')"
gets_before_run1="$(awk -v a="$ls_before_run1" -v b="${run1_line:-0}" 'NR>a && NR<b && /^get /{n++} END{print n+0}' "$HC_FIX/calls.log")"
ls_between="$(awk -v a="${run1_line:-0}" -v b="${run2_line:-0}" 'NR>a && NR<b && $0=="ls --json"{n++} END{print n+0}' "$HC_FIX/calls.log")"
ls_before_run2="$(grep -n '^ls --json$' "$HC_FIX/calls.log" | awk -F: -v r="${run2_line:-0}" '$1<r{last=$1} END{print last+0}')"
gets_before_run2="$(awk -v a="$ls_before_run2" -v b="${run2_line:-0}" 'NR>a && NR<b && /^get /{n++} END{print n+0}' "$HC_FIX/calls.log")"
d1="$(grep -n -m1 -- '--cwd /config/repo -- bash$' "$FIX/docker.log" | cut -d: -f1)"
d2="$(grep -n -m1 -- '--cwd /config/repo2 -- bash$' "$FIX/docker.log" | cut -d: -f1)"
docker_between="$(awk -v a="${d1:-0}" -v b="${d2:-0}" 'NR>a && NR<b{n++} END{print n+0}' "$FIX/docker.log")"
[ "$rc" -eq 0 ] && [ "$live_n" -eq $((ROWS2 + 4)) ] && [ "$runs" -eq 4 ] \
  && [ ! -s "$errs" ] && [ -n "$run1_line" ] && [ -n "$run2_line" ] \
  && [ "$ls_between" -eq 1 ] && [ "$gets_before_run1" -eq 0 ] && [ "$gets_before_run2" -eq 1 ] \
  && [ "$docker_between" -le 12 ] \
  && ok "200 live rows: repo-space prelaunch refresh is one ls plus only new gets (docker between launches=$docker_between)" \
  || bad "repo-space cost rc=$rc live=$live_n runs=$runs errs=$(cat "$errs" 2>/dev/null) ls_between=$ls_between gets1=$gets_before_run1 gets2=$gets_before_run2 docker_between=$docker_between run1=$run1_line run2=$run2_line out=$(printf '%s\n' "$out" | tail -5)"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
