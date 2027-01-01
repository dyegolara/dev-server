#!/usr/bin/env bash
# test-deploy-snapshot-guard.sh - deploy.sh snapshot gate fixtures.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-deploy-snapshot.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP: $tool not available"
    echo "PASS=$pass FAIL=$fail"
    exit 0
  fi
done

BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/fixtures/hc/get" "$FIX/bk"
export FIX BIN DIR
export TMPDIR="$FIX"  # --snapshot takes land in the fixture
export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
export HC_RESUME_CORE_RUNNING=1
# The post-recreate verify sleeps this long after the boot wait.
export DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0

cat >"$BIN/sudo" <<'EOS'
#!/usr/bin/env bash
exec "$@"
EOS
chmod +x "$BIN/sudo"

cat >"$BIN/sleep" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIX/sleep.log"
exit 0
EOS
chmod +x "$BIN/sleep"

write_hc() {
  cat >"$BIN/hc" <<'EOF'
#!/usr/bin/env bash
FIX="$FIX"
echo "$*" >>"$FIX/hc-calls.log"
case "${1:-}" in
  ls) shift; [ "${1:-}" = --json ] || exit 3
    if [ -f "$FIX/hc_ls_fails" ]; then echo "hc: server not reachable" >&2; exit 1; fi
    cat "$FIX/fixtures/hc/ls.json"; exit 0 ;;
  get) addr="$2"
    if [ -f "$FIX/hc_get_ends" ]; then echo '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"; exit 1; fi
    cat "$FIX/fixtures/hc/get/${addr}.json"; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$BIN/hc"
}

write_docker() {
  cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$FIX/docker.log"
case "\$1" in
  ps)
    if [ "\${2:-}" = --format ]; then
      if grep -q running "$FIX/state" 2>/dev/null; then echo test-c; fi
      exit 0
    fi
    ;;
  top)
    [ -f "$FIX/top" ] && cat "$FIX/top"
    exit 0
    ;;
  inspect)
    if [ "\${2:-}" = -f ] && [ "\${3:-}" = '{{.State.StartedAt}}' ]; then
      if [ -f "\$FIX/started_at_empty" ]; then echo ""; exit 0; fi
      if [ -f "\$FIX/started_at_bad" ]; then echo not-a-timestamp; exit 0; fi
      if [ -f "\$FIX/started_at" ]; then cat "\$FIX/started_at"; exit 0; fi
      date -u +%Y-%m-%dT%H:%M:%SZ
      exit 0
    fi
    if [ "\${2:-}" = -f ]; then
      echo "\$FIX"
      exit 0
    fi
    echo '{"Mounts":[{"Destination":"/config","Source":"'"$FIX"'"}]}'
    exit 0
    ;;
  exec)
    shift
    while [ \$# -gt 0 ]; do
      case "\$1" in
        -e) export "\$2"; shift 2 ;;
        -u|-w) shift 2 ;;
        -i) shift ;;
        --) shift; break ;;
        *) shift; break ;;
      esac
    done
    if [ -f "\$FIX/hc_core_down" ]; then
      export HC_RESUME_CORE_RUNNING=0
    fi
    if [ "\${1:-}" = test ] && [ "\${2:-}" = -f ]; then exit 1; fi
    if [ "\${1:-}" = pgrep ]; then exit 1; fi
    # The container's PID 1, never the host's: the boot wait polls it.
    if [ "\${1:-}" = bash ]; then PATH="$BIN:\$PATH" exec "\$@"; fi
    if [ "\${1:-}" = ps ]; then echo '/usr/sbin/sshd -D'; exit 0; fi
    if [ "\${1:-}" = test ] && [ "\${2:-}" = -d ]; then
      case "\${3:-}" in
        /wt|/config/*) exit 0 ;;
        *) exit 1 ;;
      esac
    fi
    if [ "\${1:-}" = sh ] && [ "\${2:-}" = -c ]; then
      case "\${3:-}" in
        *agent/sessions*) if [ -f "$FIX/kepler-body" ]; then cat "$FIX/kepler-body"; else printf '[]'; fi; exit 0 ;;
        *handoff*) exit 0 ;;
      esac
    fi
    PATH="$BIN:\$PATH" exec "\$@"
    ;;
esac
exit 0
EOF
  chmod +x "$BIN/docker"
}

write_hc
write_docker
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
echo running >"$FIX/state"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},foreground:{name:"grok",argv:["grok","--resume","s1"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"

# shellcheck disable=SC1091
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"

echo "== refuses labeled terminals without snapshot =="
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && echo "$out" | grep -q 't1' \
  && ok "refuse without snapshot" || bad "refuse rc=$rc out=$out"

echo "== fresh snapshot dir allows proceed =="
snap="$FIX/bk/fresh"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["grok","--resume","s1"],mode:"tui",source:"hc"}]}' \
  >"$snap/agents.json"
cp "$snap/agents.json" "$snap/live-sessions.csv"
touch "$snap/agents.json"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "fresh snapshot passes" || bad "fresh rc=$rc out=$out"

echo "== stale snapshot refused =="
# The fresh snapshot's content, 2000 s old: past the 900 s default bound and
# still newer than the container's StartedAt, so only the age bound refuses.
old="$FIX/bk/stale"
mkdir -p "$old"
cp "$snap/agents.json" "$snap/live-sessions.csv" "$old/"
touch -d "@$(( $(date +%s) - 2000 ))" "$old/agents.json"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$old" 0 2>&1)"; rc=$?
rc_wide=0
PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_MAX_AGE_SEC=3600 \
  deploy_snapshot_pre_recreate test-c "$DIR" "$old" 0 >/dev/null 2>&1 || rc_wide=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && [ "$rc_wide" -eq 0 ] \
  && echo "$out" | grep -qx 'deploy: refusing recreate without a fresh upgrade snapshot for this container' \
  && ok "stale refused" || bad "stale rc=$rc rc_wide=$rc_wide out=$out"

echo "== DEVSERVER_KILL_SESSIONS does not bypass guard =="
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_KILL_SESSIONS=test-c \
  deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && ok "kill ack does not bypass" || bad "kill bypass rc=$rc"

echo "== matching ack proceeds and still lists unrevivable rows =="
snap="$FIX/bk/ack"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["grok","--resume","s1"],mode:"tui",source:"hc"},{labels:{},cwd:"/x",argv:["grok"],mode:"tui",source:"other"}]}' >"$snap/agents.json"
cp "$snap/agents.json" "$snap/live-sessions.csv"
export DEVSERVER_ACK_UNREVIVABLE=test-c
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)"; rc=$?
echo "$out" | grep -q 'deploy: unrevivable:' && [ "$rc" -eq 0 ] \
  && ok "matching ack proceeds and still lists unrevivable rows" || bad "ack rc=$rc out=$out"

echo "== wrong-name ack still refuses =="
export DEVSERVER_ACK_UNREVIVABLE=other-c
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && ok "wrong-name ack still refuses" || bad "wrong ack rc=$rc"

unset DEVSERVER_ACK_UNREVIVABLE
echo "== uncertain prompt snapshot is unrevivable without the ack =="
uncertain="$FIX/bk/uncertain"
mkdir -p "$uncertain"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["claude","--newopt","x"],mode:"tui",source:"hc"}]}' \
  >"$uncertain/agents.json"
cp "$uncertain/agents.json" "$uncertain/live-sessions.csv"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$uncertain" 0 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q '^deploy: unrevivable: prompt cannot be told apart' \
  && echo "$out" | grep -q -- '--newopt' \
  && ok "uncertain prompt snapshot is unrevivable without the ack" \
  || bad "uncertain rc=$rc out=$out"

echo "== two --continue rows of one agent in one folder are unrevivable =="
collide="$FIX/bk/collide"
mkdir -p "$collide"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",argv:["claude","p one"],mode:"tui",source:"hc"},
  {address:"t2",name:"a2",labels:{"herdr.space":"sp1","herdr.tab":"tb2"},cwd:"/wt",argv:["claude","p two"],mode:"tui",source:"hc"}
]}' >"$collide/agents.json"
cp "$collide/agents.json" "$collide/live-sessions.csv"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$collide" 0 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && [ "$(echo "$out" | grep -c '^deploy: unrevivable: --continue cannot be told apart')" -eq 2 ] \
  && ok "two --continue rows of one agent in one folder are unrevivable" \
  || bad "collide rc=$rc out=$out"

echo "== fresh bare-agent snapshot passes the gate =="
bare="$FIX/bk/bare"
mkdir -p "$bare"
jq -nc --arg c test-c '{container:$c,agents:[{labels:{},argv:["grok"],"mode":"tui","source":"other"}]}' >"$bare/agents.json"
cp "$bare/agents.json" "$bare/live-sessions.csv"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_dir_fresh "$bare" test-c 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "fresh bare-agent snapshot passes the gate" || bad "bare fresh rc=$rc"

echo "== fresh snapshot older than StartedAt is refused =="
started="$FIX/bk/started"
mkdir -p "$started"
jq -nc --arg c test-c '{container:$c,agents:[{labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["grok","--resume","s"],mode:"tui","source":"hc"}]}' \
  >"$started/agents.json"
cp "$started/agents.json" "$started/live-sessions.csv"
touch "$started/agents.json"
printf '%s' '2099-01-01T00:00:00.000000000Z' >"$FIX/started_at"
rm -f "$FIX/started_at_empty"
: >"$FIX/docker.log"
rc=0
PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_dir_fresh "$started" test-c 2>/dev/null || rc=1
grep -q "{{.State.StartedAt}}" "$FIX/docker.log" && [ "$rc" -ne 0 ] \
  && ok "fresh snapshot older than StartedAt is refused" || bad "rc=$rc log=$(tail -2 "$FIX/docker.log" 2>/dev/null)"

echo "== fresh snapshot newer than StartedAt passes =="
mkdir -p "$FIX/bk/started-pass"
cp "$started/agents.json" "$FIX/bk/started-pass/"
cp "$started/live-sessions.csv" "$FIX/bk/started-pass/"
touch "$FIX/bk/started-pass/agents.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
rc=0
PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_dir_fresh "$FIX/bk/started-pass" test-c 2>/dev/null || rc=1
grep -q "{{.State.StartedAt}}" "$FIX/docker.log" && [ "$rc" -eq 0 ] \
  && ok "fresh snapshot newer than StartedAt passes" || bad "rc=$rc"

echo "== missing StartedAt does not accept the snapshot =="
touch "$FIX/started_at_empty"
rm -f "$FIX/started_at"
rc=0
PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_dir_fresh "$FIX/bk/started-pass" test-c 2>/dev/null || rc=1
[ "$rc" -ne 0 ] && ok "missing StartedAt does not accept the snapshot" || bad "rc=$rc"
rm -f "$FIX/started_at_empty"

echo "== unparsable StartedAt refuses the snapshot =="
snap="$FIX/bk/unparsed-started"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["grok","--resume","s"],mode:"tui",source:"hc"}]}' \
  >"$snap/agents.json"
printf 'id,adapter,state,label\n' >"$snap/live-sessions.csv"
touch "$snap/agents.json"
touch "$FIX/started_at_bad"
rm -f "$FIX/started_at" "$FIX/started_at_empty"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && ok "unparsable StartedAt refuses the snapshot" \
  || bad "unparsed started rc=$rc out=$out"
rm -f "$FIX/started_at_bad"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"

echo "== snapshot flag with a matching ack proceeds =="
jq -nc '{address:"p1",foreground:{argv:["claude","-p","hi"],cwd:"/w",name:"claude"},labels:{"herdr.space":"sp1","herdr.tab":"tb1"}}' \
  >"$FIX/fixtures/hc/get/p1.json"
printf '%s\n' '{"terminals":[{"address":"p1"}]}' >"$FIX/fixtures/hc/ls.json"
export DEVSERVER_ACK_UNREVIVABLE=test-c
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 1 2>&1)"; rc=$?
echo "$out" | grep -q 'deploy: unrevivable:' && [ "$rc" -eq 0 ] \
  && ok "snapshot flag with a matching ack proceeds" || bad "ack snap rc=$rc out=$out"

echo "== snapshot flag without the ack refuses =="
unset DEVSERVER_ACK_UNREVIVABLE
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 1 2>&1)"; rc=$?
echo "$out" | grep -q 'deploy: unrevivable:' && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && ok "snapshot flag without the ack refuses" || bad "no ack rc=$rc out=$out"

echo "== same cwd and argv with different labels is not back =="
snap="$FIX/bk/label-mismatch"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{name:null,labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["bash"],mode:"shell",source:"hc_shell"}]}' \
  >"$snap/agents.json"
jq -nc '{address:"t1",name:null,labels:{"herdr.space":"spOther"},foreground:{name:"bash",argv:["bash"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
echo "$out" | grep -q 'deploy: missing:' && echo "$out" | grep -q 'sp1' && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && ok "same cwd and argv with different labels is not back" || bad "rc=$rc out=$out"

echo "== mismatch exits 51 when the shell has pipefail =="
snap="$FIX/bk/pipefail"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{name:"a1",labels:{"herdr.space":"sp1"},cwd:"/wt",argv:["grok"],"mode":"tui",source:"hc"},{name:"a2",labels:{"herdr.space":"sp2"},cwd:"/wt",argv:["grok","--resume","s2"],"mode":"tui",source:"hc"}]}' \
  >"$snap/agents.json"
printf '%s\n' '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
(
  set -euo pipefail
  PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
    deploy_snapshot_post_verify test-c dev "$DIR" "$snap"
) >/dev/null 2>&1 || rc=$?
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || true
echo "$out" | grep -c 'deploy: missing:' | grep -qx 2 \
  && echo "$out" | grep -q 'name=a1' && echo "$out" | grep -q 'name=a2' \
  && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && ok "mismatch exits 51 when the shell has pipefail" || bad "rc=$rc out=$out"

echo "== deploy unrevivable line names both handoff paths =="
issues="$(python3 -c 'import json; print(json.dumps([{"old":"/tmp/handoff-1.md","new":"/config/.dev-server/preupgrade-stamp/tmp/handoff-1.md"}]))')"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_print_unrevivable "$issues")"
echo "$out" | grep -q '/tmp/handoff-1.md' && echo "$out" | grep -q 'preupgrade-stamp/tmp/handoff-1.md' \
  && ok "deploy unrevivable line names both handoff paths" || bad "out=$out"

echo "== outside-hc chain stage report requires the ack =="
chain_snap='{"agents":[{"pid":200,"source":"other","mode":"shell","argv":["bash","/opt/skillbook-chain-501/launch.sh"],"cwd":"","labels":{}}]}'
chain_issues="$(printf '%s' "$chain_snap" | UPGRADE_CWD_OK_JSON='{}' UPGRADE_TMP_HANDOFFS='' UPGRADE_TMP_ARGV='' \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" issues test-c s dev)"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_settle_unrevivable test-c "$chain_issues" 2>&1)"; rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "chain stage issue refuses without the ack" \
  || bad "chain ack rc=$rc out=$out"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_ACK_UNREVIVABLE=test-c \
  deploy_snapshot_settle_unrevivable test-c "$chain_issues" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived)' \
  && ok "chain stage issue proceeds with the ack" \
  || bad "chain matched ack rc=$rc out=$out"
printf '%s' '{"chain_stages":1}' >"$FIX/chain-report.json"
deploy_snapshot_needs_guard "$FIX/chain-report.json" \
  && ok "a live chain stage needs the snapshot guard" \
  || bad "chain stage did not need the guard"
printf '%s' '{"chain_stages":0}' >"$FIX/no-chain-report.json"
! deploy_snapshot_needs_guard "$FIX/no-chain-report.json" \
  && ok "a report without live work does not need the guard" \
  || bad "empty report needed the guard"
rc=0
PATH="$BIN:$PATH" deploy_snapshot_needs_guard "$FIX/missing-report.json" || rc=$?
[ "$rc" -eq 2 ] && ok "a missing live report needs the guard as unevaluable (2)" \
  || bad "missing report rc=$rc"
printf '%s' '{not-json' >"$FIX/bad-report.json"
rc=0
PATH="$BIN:$PATH" deploy_snapshot_needs_guard "$FIX/bad-report.json" || rc=$?
[ "$rc" -eq 2 ] && ok "an invalid live report needs the guard as unevaluable (2)" \
  || bad "invalid report rc=$rc"
bad_snap="$FIX/bk/bad-json"
mkdir -p "$bad_snap"
printf '%s' '{not-json' >"$bad_snap/agents.json"
printf 'id,adapter,state,label\n' >"$bad_snap/live-sessions.csv"
rc=0
PATH="$BIN:$PATH" deploy_snapshot_dir_fresh "$bad_snap" test-c 2>/dev/null || rc=$?
[ "$rc" -ne 0 ] && ok "an invalid agents.json fails the freshness gate" \
  || bad "invalid agents.json rc=$rc"

echo "== chain stage in an upgrade snapshot refuses pre-recreate without the ack =="
chain_pre="$FIX/bk/chain-pre"
mkdir -p "$chain_pre"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t1",name:"chain-501-babysit-pr",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",
   argv:["bash","/opt/skillbook-chain-501/launch.sh"],mode:"shell",source:"hc_shell"}
]}' >"$chain_pre/agents.json"
printf 'id,adapter,state,label\n' >"$chain_pre/live-sessions.csv"
touch "$chain_pre/agents.json"
jq -nc '{address:"t1",name:"chain-501-babysit-pr",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{name:"bash",argv:["bash","/opt/skillbook-chain-501/launch.sh"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
unset DEVSERVER_ACK_UNREVIVABLE
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$chain_pre" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "pre-recreate refuses a chain-stage snapshot without the ack (50)" \
  || bad "chain pre no-ack rc=$rc out=$out"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_ACK_UNREVIVABLE=test-c \
  deploy_snapshot_pre_recreate test-c "$DIR" "$chain_pre" 0 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived)' \
  && ok "pre-recreate proceeds with an acked chain-stage snapshot" \
  || bad "chain pre ack rc=$rc out=$out"
unset DEVSERVER_ACK_UNREVIVABLE

echo "== finished babysit-pr shell needs no ack and its N/N still requires it back =="
finished_snap='{"agents":[{"pid":100,"source":"hc_shell","mode":"shell","name":"chain-501-babysit-pr","labels":{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"},"cwd":"/wt","argv":["bash"]}]}'
finished_issues="$(printf '%s' "$finished_snap" | UPGRADE_CWD_OK_JSON='{}' UPGRADE_TMP_HANDOFFS='' UPGRADE_TMP_ARGV='' \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" issues test-c s dev)"
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_settle_unrevivable test-c "$finished_issues" 2>&1)"; settle_rc=$?
finished_nn="$FIX/bk/finished-babysit-nn"
mkdir -p "$finished_nn"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",name:"chain-501-babysit-pr",
  labels:{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",
  argv:["bash"],mode:"shell",source:"hc_shell"}]}' >"$finished_nn/agents.json"
printf '%s\n' '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
nn_out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$finished_nn" 2>&1)" || rc=$?
[ "$finished_issues" = "[]" ] && [ "$settle_rc" -eq 0 ] && [ -z "$out" ] \
  && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && echo "$nn_out" | grep -q 'deploy: missing: address=t1 name=chain-501-babysit-pr' \
  && ok "finished babysit-pr shell has no issue, needs no ack and is still required by deploy N/N" \
  || bad "finished babysit settle=$settle_rc issues=$finished_issues out=$out nn_rc=$rc nn_out=$nn_out"

echo "== deploy guard post-recreate N/N does not require an acked chain stage back =="
chain_nn="$FIX/bk/chain-nn"
mkdir -p "$chain_nn"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t1",name:"chain-501-babysit-pr",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",
   argv:["bash","/opt/skillbook-chain-501/launch.sh"],mode:"shell",source:"hc_shell"},
  {address:"t2",name:"claude",labels:{"herdr.space":"sp1","herdr.tab":"tb2"},cwd:"/wt",
   argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"}
]}' >"$chain_nn/agents.json"
jq -nc '{address:"t2",name:"claude",labels:{"herdr.space":"sp1","herdr.tab":"tb2"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t2.json"
printf '%s\n' '{"terminals":[{"address":"t2"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$chain_nn" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'deploy: missing:' \
  && ok "deploy guard N/N does not require an acked chain stage back" \
  || bad "chain nn rc=$rc out=$out"

echo "== post-recreate mismatch names each missing entry =="
snap="$FIX/bk/post"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",argv:["grok","--resume","s1"],mode:"tui",source:"hc"}]}' \
  >"$snap/agents.json"
printf '%s\n' '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
echo "$out" | grep -q 'deploy: missing:' && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && ! echo "$out" | grep -q SyntaxError \
  && ok "post-recreate mismatch names each missing entry" || bad "rc=$rc out=$out"

echo "== valid upgrade hold makes post-recreate wait and N/N no-ops =="
mkdir -p "$FIX/.dev-server"
printf '%s %s\n' "$(( $(date +%s) + 600 ))" other-owner >"$FIX/.dev-server/hc-upgrade-hold"
: >"$FIX/sleep.log"
: >"$FIX/hc-calls.log"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=45 \
  UPGRADE_SECOND_LOOK=1 deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] && [ ! -s "$FIX/sleep.log" ] && [ ! -s "$FIX/hc-calls.log" ] \
  && ok "valid hold on the upgrade path: post-recreate wait and N/N add nothing" \
  || bad "hold post verify rc=$rc out=$out sleeps=$(cat "$FIX/sleep.log" 2>/dev/null | tr '\n' '|') hc=$(cat "$FIX/hc-calls.log" 2>/dev/null | tr '\n' '|')"

echo "== residual valid hold on a plain deploy does not skip post-recreate wait and N/N =="
: >"$FIX/sleep.log"
: >"$FIX/hc-calls.log"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=45 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && echo "$out" | grep -q 'deploy: missing:' \
  && grep -qx 45 "$FIX/sleep.log" \
  && [ -s "$FIX/hc-calls.log" ] \
  && ok "plain deploy with residual valid hold still waits and runs N/N" \
  || bad "plain hold post verify rc=$rc out=$out sleeps=$(tr '\n' '|' <"$FIX/sleep.log" 2>/dev/null) hc=$(tr '\n' '|' <"$FIX/hc-calls.log" 2>/dev/null)"

echo "== an expired upgrade hold does not skip post-recreate N/N =="
printf '%s %s\n' "$(( $(date +%s) - 10 ))" owner-old >"$FIX/.dev-server/hc-upgrade-hold"
: >"$FIX/sleep.log"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=45 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && echo "$out" | grep -q 'deploy: missing:' \
  && grep -qx 45 "$FIX/sleep.log" \
  && ok "expired hold: post-recreate wait and N/N still run" \
  || bad "expired hold rc=$rc out=$out sleeps=$(tr '\n' '|' <"$FIX/sleep.log" 2>/dev/null)"
rm -f "$FIX/.dev-server/hc-upgrade-hold"
rmdir "$FIX/.dev-server" 2>/dev/null || true

echo "== where label does not fail N/N =="
snap="$FIX/bk/where"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t-old",name:"claude",
  labels:{"herdr.space":"sp1","herdr.tab":"tb1","where":"repo / 1"},cwd:"/wt",
  argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"}]}' >"$snap/agents.json"
jq -nc '{address:"t1",name:"claude",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'deploy: missing:' \
  && ok "where label does not fail N/N" || bad "rc=$rc out=$out"

echo "== deploy guard post-recreate N/N accepts a rewritten attach =="
snap="$FIX/bk/attach-rewritten"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t26",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},cwd:"/wt",
   argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"},
  {address:"t27",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbA"},cwd:"/wt",
   argv:["hc","attach","t26"],mode:"other",source:"hc"}
]}' >"$snap/agents.json"
jq -nc '{address:"t8",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t8.json"
jq -nc '{address:"t9",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbA"},
  foreground:{name:"hc",argv:["hc","attach","t8"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t9.json"
printf '%s\n' '{"terminals":[{"address":"t8"},{"address":"t9"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'deploy: missing:' \
  && ok "deploy guard post-recreate N/N accepts a rewritten attach" \
  || bad "rc=$rc out=$out"

echo "== deploy guard post-recreate N/N rejects a moved target's old address =="
jq -nc '{address:"t26",name:"grok",labels:{"herdr.space":"spO","herdr.tab":"tbO"},
  foreground:{name:"grok",argv:["grok","--resume","s2"],cwd:"/other"}}' >"$FIX/fixtures/hc/get/t26.json"
jq -nc '{address:"t9",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbA"},
  foreground:{name:"hc",argv:["hc","attach","t26"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t9.json"
printf '%s\n' '{"terminals":[{"address":"t8"},{"address":"t26"},{"address":"t9"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_MISMATCH" ] \
  && echo "$out" | grep -q 'deploy: missing: address=t27 ' \
  && ok "deploy guard post-recreate N/N rejects a moved target's old address" \
  || bad "rc=$rc out=$out"

echo "== pre-recreate busy second look stays or passes =="
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
jq -nc '{address:"t1",cwd:"/wt",name:null,labels:{},status:{state:"idle"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t1.json"
out="$(PATH="$BIN:$PATH" deploy_snapshot_busy_second_look test-c dev "$DIR" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ] \
  && ok "second look passes an idle agent" || bad "second look free rc=$rc out=$out"
jq '.status = {state:"working"}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t1.tmp" \
  && mv "$FIX/t1.tmp" "$FIX/fixtures/hc/get/t1.json"
out="$(PATH="$BIN:$PATH" deploy_snapshot_busy_second_look test-c dev "$DIR" 2>&1)"; rc=$?
[ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && echo "$out" | grep -q 'busy, nothing changed' \
  && ok "second look refuses a working agent before the recreate" \
  || bad "second look busy rc=$rc out=$out"

echo "== listing through a failing sudo refuses =="
cat >"$BIN/sudo" <<'EOS'
#!/usr/bin/env bash
echo "sudo: a password is required" >&2
exit 1
EOS
chmod +x "$BIN/sudo"
unset UPGRADE_NO_SUDO DEVSERVER_ACK_UNREVIVABLE UPGRADE_CWD_OK_JSON
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
: >"$FIX/docker.log"
rc=0
out="$(
  exec 2>&1
  set -euo pipefail
  PATH="$BIN:$PATH"
  export DEVSERVER_USER=dev
  deploy_snapshot_pre_recreate test-c "$DIR" "" 0 || exit $?
  echo ">>> guard passed: recreate would proceed"
)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && ! echo "$out" | grep -q 'guard passed' \
  && echo "$out" | grep -q 'terminal t1 ' \
  && grep -q 'test-c hc ls --json' "$FIX/docker.log" \
  && ok "listing through a failing sudo refuses" || bad "rc=$rc out=$out log=$(cat "$FIX/docker.log")"

echo "== hc ls failure refuses =="
touch "$FIX/hc_ls_fails"
printf '%s\n' '    PID COMMAND' '    42 claude --resume s1' >"$FIX/top"
rc=0
out="$(
  exec 2>&1
  set -euo pipefail
  PATH="$BIN:$PATH"
  export DEVSERVER_USER=dev
  deploy_snapshot_pre_recreate test-c "$DIR" "" 0 || exit $?
  echo ">>> guard passed: recreate would proceed"
)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && ! echo "$out" | grep -q 'guard passed' \
  && echo "$out" | grep -q 'could not evaluate' \
  && ok "hc ls failure refuses" || bad "rc=$rc out=$out"
rm -f "$FIX/hc_ls_fails" "$FIX/top"

echo "== terminal that ends between hc ls and hc get refuses =="
cp "$FIX/fixtures/hc/ls.json" "$FIX/ls.json.keep"
touch "$FIX/hc_get_ends"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && echo "$out" | grep -q 'could not evaluate test-c: hc get t1 failed' \
  && ok "terminal that ends between hc ls and hc get refuses" || bad "rc=$rc out=$out"
rm -f "$FIX/hc_get_ends"
mv "$FIX/ls.json.keep" "$FIX/fixtures/hc/ls.json"

echo "== deploy guard does not start a down hc core =="
: >"$FIX/hc-calls.log"
touch "$FIX/hc_core_down"
printf '%s\n' '    PID COMMAND' '    42 claude --resume s1' >"$FIX/top"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)" || rc=$?
ls_calls=$(grep -c '^ls --json$' "$FIX/hc-calls.log" 2>/dev/null) || ls_calls=0
rm -f "$FIX/hc_core_down"
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && [ "$ls_calls" -eq 0 ] \
  && ok "deploy guard does not start a down hc core" \
  || bad "guard core-down rc=$rc ls_calls=$ls_calls out=$out"

echo "== unlabeled snapshot refuses labeled live terminals =="
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
snap="$FIX/bk/unlabeled-live"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",name:"a1",labels:{},cwd:"/wt",argv:["claude","--resume","s1"],mode:"tui",source:"hc"}]}' \
  >"$snap/agents.json"
printf 'id,adapter,state,label\n' >"$snap/live-sessions.csv"
touch "$snap/agents.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && ok "unlabeled snapshot refuses labeled live terminals" \
  || bad "rc=$rc out=$out"

echo "== fresh snapshot passes without herdr.space =="
jq -nc '{address:"t1",name:"a1",labels:{},foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
snap="$FIX/bk/unlabeled"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[{address:"t1",name:"a1",labels:{},cwd:"/wt",argv:["claude","--resume","s1"],mode:"tui",source:"hc"}]}' \
  >"$snap/agents.json"
printf 'id,adapter,state,label\n' >"$snap/live-sessions.csv"
touch "$snap/agents.json"
: >"$FIX/docker.log"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && grep -q 'hc get t1 --json' "$FIX/docker.log" && ! echo "$out" | grep -q Traceback \
  && ok "fresh snapshot passes without herdr.space" || bad "rc=$rc out=$out"

echo "== no snapshot refuses without herdr.space =="
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && echo "$out" | grep -q 'terminal t1 ' \
  && ok "no snapshot refuses without herdr.space" || bad "rc=$rc out=$out"

echo "== large live report still refuses without a snapshot =="
pad="$(head -c 2800 /dev/zero | tr '\0' x)"
addrs=()
agents_json='[]'
gets_map='{}'
for i in $(seq 1 70); do
  body="$(jq -nc --arg a "m$i" --arg pad "$pad" \
    '{address:$a,name:"a",labels:{"herdr.space":"spM","herdr.tab":"tbM"},
      foreground:{name:"claude",argv:["claude","--resume",$pad],cwd:"/wt"}}')"
  printf '%s\n' "$body" >"$FIX/fixtures/hc/get/m$i.json"
  addrs+=("m$i")
  agents_json="$(jq -c --arg a "m$i" \
    '. + [{address:$a,labels:{"herdr.space":"spM","herdr.tab":"tbM"},cwd:"/wt",argv:["claude","--resume","s"],mode:"tui",source:"hc",name:$a}]' <<<"$agents_json")"
  gets_map="$(jq -c --arg a "m$i" --argjson t "$body" '. + {($a): $t}' <<<"$gets_map")"
done
printf '%s\n' "${addrs[@]}" | jq -R '{address:.}' | jq -s '{terminals:.}' >"$FIX/fixtures/hc/ls.json"
printf '%s' "$gets_map" >"$FIX/fixtures/hc-gets-map.json"
printf '[]' >"$FIX/kepler-empty.json"
report_bytes="$(UPGRADE_HC_GETS_FILE="$FIX/fixtures/hc-gets-map.json" UPGRADE_DOCKER_TOP=$'PID ARGS\n1 init' \
  UPGRADE_KEPLER_FILE="$FIX/kepler-empty.json" \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" deploy-report test-c | wc -c)"
rc=0
out="$(
  exec 2>&1
  set -euo pipefail
  PATH="$BIN:$PATH"
  export DEVSERVER_USER=dev
  deploy_snapshot_pre_recreate test-c "$DIR" "" 0 || exit $?
  echo ">>> guard passed: recreate would proceed"
)" || rc=$?
[ "$report_bytes" -ge 128000 ] && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && ! echo "$out" | grep -q 'guard passed' \
  && ! echo "$out" | grep -q 'Argument list too long' \
  && echo "$out" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && ok "large live report still refuses without a snapshot" \
  || bad "large report bytes=$report_bytes rc=$rc out=$(echo "$out" | tail -3)"

echo "== large live report with a fresh snapshot passes =="
snap="$FIX/bk/large-fresh"
mkdir -p "$snap"
jq -nc --arg c test-c --argjson agents "$agents_json" '{container:$c,agents:$agents}' >"$snap/agents.json"
printf 'id,adapter,state,label\n' >"$snap/live-sessions.csv"
touch "$snap/agents.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "$snap" 0 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'Argument list too long' \
  && ok "large live report with a fresh snapshot passes" \
  || bad "large fresh rc=$rc out=$out"

echo "== manual deploy N/N ignores an unlabeled shell the watcher does not restore =="
snap="$FIX/bk/nn-unlabeled-shell"
mkdir -p "$snap"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/wt",argv:["grok","--resume","s1"],mode:"tui",source:"hc"},
  {address:"t2",name:"sh",labels:{},cwd:"/wt",argv:["bash"],mode:"shell",source:"hc_shell"}]}' \
  >"$snap/agents.json"
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{name:"grok",argv:["grok","--resume","s1"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 \
  deploy_snapshot_post_verify test-c dev "$DIR" "$snap" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'deploy: missing:.*bash' \
  && ok "manual deploy N/N ignores an unlabeled shell the watcher does not restore" \
  || bad "rc=$rc out=$out"

echo "== large docker top still evaluates the guard =="
pad="$(head -c 3000 /dev/zero | tr '\0' y)"
top_body="$(printf 'PID ARGS\n1 init\n')"
for i in $(seq 1 80); do
  top_body+=$(printf '%d grok chat %s\n' "$((4100000 + i))" "$pad")
done
printf '%s' "$top_body" >"$FIX/top"
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},
  foreground:{name:"claude",argv:["claude","--resume","s1"],cwd:"/wt"}}' >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '[]' >"$FIX/kepler-empty.json"
[ "$(wc -c <"$FIX/top")" -ge 128000 ] || bad "docker top fixture too small"
rc=0
out="$(
  exec 2>&1
  set -euo pipefail
  PATH="$BIN:$PATH"
  export DEVSERVER_USER=dev
  deploy_snapshot_pre_recreate test-c "$DIR" "" 0 || exit $?
  echo '>>> guard passed'
)" || rc=$?
rm -f "$FIX/top"
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && ! echo "$out" | grep -q '>>> guard passed' \
  && ! echo "$out" | grep -q 'Argument list too long' \
  && echo "$out" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && ok "large docker top still evaluates the guard" \
  || bad "rc=$rc out=$(echo "$out" | tail -4)"

echo "== large kepler sessions body is counted =="
printf '%s\n' '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"
python3 -c 'import json
rows=[{"id":"k1","adapterId":"claude","state":"running","process":{"pid":7},"label":"live"}]
rows+=[{"id":"idle-%d" % i,"adapterId":"claude","state":"idle","label":"x"*500} for i in range(1200)]
print(json.dumps(rows))' >"$FIX/kepler-body"
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev deploy_snapshot_pre_recreate test-c "$DIR" "" 0 2>&1)" || rc=$?
[ "$(wc -c <"$FIX/kepler-body")" -gt 600000 ] && [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'refusing recreate without a fresh upgrade snapshot' \
  && ! echo "$out" | grep -q 'could not evaluate\|Argument list too long' \
  && ok "large kepler sessions body is counted" || bad "rc=$rc out=$out"
rm -f "$FIX/kepler-body"

echo "== deploy report excludes agents descending from an hc terminal =="
mkdir -p "$FIX/proc/4100400" "$FIX/proc/4100401" "$FIX/proc/4100402" "$FIX/proc/4100403"
printf 'Name:\tbash\nPid:\t4100400\nNSpid:\t4100400\t100\n' >"$FIX/proc/4100400/status"
printf 'Name:\tnode\nPid:\t4100401\nNSpid:\t4100401\t101\n' >"$FIX/proc/4100401/status"
printf 'Name:\tclaude\nPid:\t4100402\nNSpid:\t4100402\t102\n' >"$FIX/proc/4100402/status"
printf 'Name:\tclaude\nPid:\t4100403\nNSpid:\t4100403\t103\n' >"$FIX/proc/4100403/status"
{
  printf 'PID PPID ARGS\n'
  printf '4100400 4100001 bash -lc claude --resume s-wrap; exec bash -l\n'
  printf '4100401 4100400 node orbiter.js\n'
  printf '4100402 4100401 claude --resume s-wrap\n'
} >"$FIX/top"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
jq -nc '{address:"t1",name:"wrap",labels:{"herdr.space":"sp1"},
  foreground:{name:"bash",argv:["bash","-lc","claude --resume s-wrap; exec bash -l"],cwd:"/wt",pid:100}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '[]' >"$FIX/kepler-body"
report="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev UPGRADE_NO_SUDO=1 UPGRADE_HOST_PROC="$FIX/proc" \
  deploy_snapshot_live_hc_report test-c "$DIR")"
got="$(jq -r '[.live_agents,.bare_agents] | @tsv' "$report")"
[ "$got" = $'1\t0' ] \
  && ok "deploy report excludes a descendant agent and counts the wrapper live" \
  || bad "deploy report got=$got report=$(cat "$report")"
rm -f "$report"
printf '4100403 4100999 claude --resume s-bare\n' >>"$FIX/top"
report="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev UPGRADE_NO_SUDO=1 UPGRADE_HOST_PROC="$FIX/proc" \
  deploy_snapshot_live_hc_report test-c "$DIR")"
got="$(jq -r '[.live_agents,.bare_agents] | @tsv' "$report")"
[ "$got" = $'1\t1' ] \
  && ok "deploy report keeps a bare agent with unknown ancestry" \
  || bad "deploy report bare got=$got report=$(cat "$report")"
rm -f "$report" "$FIX/top"

# deploy_snapshot_take copies the report's /tmp paths inside the container.
# The fake container root $TK/ct backs mkdir/cp/test, so cp fails on a
# missing source as it does under docker exec.
TK="$FIX/take"
mkdir -p "$TK/bin" "$TK/ct/tmp" "$TK/ct/config"
export TK
cat >"$TK/bin/docker" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  inspect) [ "${2:-}" = -f ] && { echo "$TK/vol"; exit 0; }; echo '{}'; exit 0 ;;
  top) printf '%s\n' 'PID COMMAND'; exit 0 ;;
  exec)
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        -e) export "$2"; shift 2 ;;
        -u|-w) shift 2 ;;
        -i) shift ;;
        *) break ;;
      esac
    done
    shift  # container
    cmd="$1"; shift
    case "$cmd" in
      bash) exit 0 ;;
      hc)
        case "$*" in
          'ls --json') printf '%s\n' '{"terminals":[{"address":"t1"}]}' ;;
          'get t1 --json')
            jq -nc --arg n "$TK_ARGV_NOTE" '{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},foreground:{name:"claude",argv:["claude",("read " + $n)],cwd:"/wt"}}' ;;
        esac
        exit 0 ;;
      sh)
        case "$2" in
          *agent/sessions*) printf '[]' ;;
          *'ls /tmp/handoff-'*) ls "$TK/ct/tmp" | grep '^handoff-.*\.md$' | sed 's|^|/tmp/|' ;;
        esac
        exit 0 ;;
      test)
        case "$1" in -d) exit 0 ;; -e|-f) [ -e "$TK/ct$2" ]; exit $? ;; esac
        exit 1 ;;
      mkdir) mkdir -p "$TK/ct$2"; exit $? ;;
      cp)
        [ -f "$TK/cp_fails" ] && { echo "cp: cannot write $4" >&2; exit 1; }
        cp -a -- "$TK/ct$3" "$TK/ct$4"; exit $? ;;
      chown) exit 0 ;;
    esac
    exit 0 ;;
esac
exit 0
EOS
chmod +x "$TK/bin/docker"
take_run() {
  (
    export PATH="$TK/bin:$PATH" UPGRADE_NO_SUDO=1 DEVSERVER_USER=dev DEVSERVER_UID=1000 DEVSERVER_GID=1000 \
      DEVSERVER_ACK_UNREVIVABLE=test-c TK_ARGV_NOTE="$1"
    deploy_snapshot_take test-c dev "$TK/bk-$2" "$DIR"
  )
}

echo "== take skips a missing argv /tmp path =="
rc=0
out="$(take_run /tmp/gone-note.md a 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -qxF 'skipped missing /tmp path /tmp/gone-note.md' \
  && echo "$out" | grep -q '^deploy: unrevivable: argv references /tmp/gone-note.md -> ' \
  && ! echo "$out" | grep -q 'could not evaluate\|/tmp handoff:' \
  && ok "take skips a missing argv /tmp path" || bad "rc=$rc out=$out"

echo "== take copies a present argv /tmp path =="
printf 'kept\n' >"$TK/ct/tmp/keep-note.md"
rc=0
out="$(take_run /tmp/keep-note.md b 2>&1)" || rc=$?
copied="$(find "$TK/ct/config/.dev-server" -path '*/tmp/keep-note.md' -type f -exec cat {} \; 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$copied" = kept ] && ! echo "$out" | grep -q 'skipped missing' \
  && ok "take copies a present argv /tmp path" || bad "rc=$rc copied=$copied out=$out"

echo "== take warns when the herdr layout read fails =="
rc=0
out="$(take_run /tmp/keep-note.md w 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$TK/bk-w/herdr-layout.json" ] && [ -s "$TK/bk-w/agents.json" ] \
  && echo "$out" | grep -qxF 'deploy: snapshot warning: herdr layout not saved: doc.get failed: reply: hc connect answered no JSON-RPC reply' \
  && ok "take warns when the herdr layout read fails" || bad "rc=$rc out=$out"

echo "== take refuses when a present handoff's copy fails =="
printf 'h\n' >"$TK/ct/tmp/handoff-9.md"
touch "$TK/cp_fails"
rc=0
out="$(take_run /tmp/gone-note.md c 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] \
  && echo "$out" | grep -q 'copying /tmp files into the volume failed' \
  && echo "$out" | grep -q '^deploy: unrevivable: /tmp handoff: /tmp/handoff-9.md -> ' \
  && ok "take refuses when a present handoff's copy fails" || bad "rc=$rc out=$out"
rm -f "$TK/cp_fails" "$TK/ct/tmp/handoff-9.md"

echo "== approved plan covers unrevivable items in the pre-recreate guard without the general ack =="
ap_snap="$FIX/bk/approved-plan"
mkdir -p "$ap_snap"
jq -nc --arg c test-c '{container:$c,agents:[
  {address:"t1",name:"a1",labels:{"herdr.space":"sp1"},cwd:"/wt",
   argv:["claude","--newopt","x"],mode:"tui",source:"hc",created_ms:5}
]}' >"$ap_snap/agents.json"
printf 'id,adapter,state,label\n' >"$ap_snap/live-sessions.csv"
touch "$ap_snap/agents.json"
jq -nc '{address:"t1",name:"a1",labels:{"herdr.space":"sp1"},
  foreground:{name:"claude",argv:["claude","--newopt","x"],cwd:"/wt"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s\n' '{"terminals":[{"address":"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/started_at"
ap_plan="$FIX/approved-plan.json"
python3 - "$ap_plan" <<'PY'
import json, sys
item = {"kind": "hc terminal", "id": "t1@5", "agent": "claude", "name": "a1", "folder": "/wt"}
cannot = dict(item, reasons=["prompt cannot be told apart with certainty"], approvable=True)
plan = {"format": 1, "container": "test-c", "stops": [item], "comes_back": [],
        "cannot_come_back": [cannot], "unknown": [], "busy": False, "busy_reasons": []}
json.dump(plan, open(sys.argv[1], "w"))
PY
unset DEVSERVER_ACK_UNREVIVABLE DEVSERVER_APPROVED_PLAN
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_APPROVED_PLAN="$ap_plan" \
  deploy_snapshot_pre_recreate test-c "$DIR" "$ap_snap" 0 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q '^deploy: unrevivable: prompt cannot be told apart' \
  && ok "approved plan covers unrevivable items in the pre-recreate guard without the general ack" \
  || bad "approved plan guard rc=$rc out=$out"

ap_wrong="$FIX/approved-plan-wrong.json"
python3 - "$ap_plan" "$ap_wrong" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
plan["cannot_come_back"][0]["id"] = "t1@6"
plan["stops"][0]["id"] = "t1@6"
json.dump(plan, open(sys.argv[2], "w"))
PY
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_ACK_UNREVIVABLE=test-c \
  DEVSERVER_APPROVED_PLAN="$ap_wrong" \
  deploy_snapshot_pre_recreate test-c "$DIR" "$ap_snap" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_PLAN" ] \
  && echo "$out" | grep -q '^deploy: stop: hc terminal id=t1@5 ' \
  && echo "$out" | grep -q 'not in the approved plan' \
  && ok "approved-plan mismatch refuses with 52 and ignores the general ack" \
  || bad "approved plan mismatch rc=$rc out=$out"

ap_noid="$FIX/bk/approved-noid"
mkdir -p "$ap_noid"
cp "$ap_snap/agents.json" "$ap_noid/agents.json"
cp "$ap_snap/live-sessions.csv" "$ap_noid/live-sessions.csv"
jq 'del(.agents[0].created_ms)' "$ap_noid/agents.json" >"$ap_noid/t" && mv "$ap_noid/t" "$ap_noid/agents.json"
touch "$ap_noid/agents.json"
ap_noid_plan="$FIX/approved-noid.json"
python3 - "$ap_noid_plan" <<'PY'
import json, sys
item = {"kind": "hc terminal", "id": None, "agent": "claude", "name": "a1", "folder": "/wt"}
cannot = dict(item, reasons=["prompt cannot be told apart with certainty"], approvable=False)
plan = {"format": 1, "container": "test-c", "stops": [item], "comes_back": [],
        "cannot_come_back": [cannot], "unknown": [], "busy": False, "busy_reasons": []}
json.dump(plan, open(sys.argv[1], "w"))
PY
rc=0
out="$(PATH="$BIN:$PATH" DEVSERVER_USER=dev DEVSERVER_APPROVED_PLAN="$ap_noid_plan" \
  deploy_snapshot_pre_recreate test-c "$DIR" "$ap_noid" 0 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_PLAN" ] \
  && echo "$out" | grep -q '^deploy: stop: hc terminal id=(none) ' \
  && echo "$out" | grep -q 'no stable id, cannot be approved' \
  && ok "an item without a stable id always stops even when listed in the approved plan" \
  || bad "approved no-id rc=$rc out=$out"
unset DEVSERVER_ACK_UNREVIVABLE DEVSERVER_APPROVED_PLAN

# deploy.sh end to end: fake docker/df/ssh/rsync on PATH, a running test-c
# whose only hc terminal is a print job. The fake never runs a container
# command on this host; it records each call in $E2E/docker.log.
E2E="$FIX/e2e"
EBIN="$E2E/bin"
mkdir -p "$EBIN" "$E2E/tmp" "$E2E/proc"
export E2E
cat >"$EBIN/docker" <<'EOS'
#!/usr/bin/env bash
echo "$*" >>"$E2E/docker.log"
case "$1" in
  info) echo /fake/docker ;;
  ps)
    case "$*" in *'{{.Names}}'*) echo test-c ;; *) printf 'test-c\t0.0.0.0:2222->22/tcp\tUp\n' ;; esac ;;
  top) printf '%s\n' '    PID COMMAND' ;;
  image)
    case "$*" in
      *'-prev-hold') if [ -f "$E2E/tag-hold" ]; then cat "$E2E/tag-hold"; else echo "Error: No such image: dev-server:prev-hold" >&2; exit 1; fi ;;
      *'-prev') if [ -f "$E2E/tag-prev" ]; then cat "$E2E/tag-prev"; else echo "Error: No such image: dev-server:prev" >&2; exit 1; fi ;;
      *) echo sha256:new ;;
    esac ;;
  images)
    case " $* " in
      *' --format '*)
        for slot in hold prev; do
          [ -f "$E2E/tag-$slot" ] || continue
          id="$(cat "$E2E/tag-$slot")"
          case " $* " in
            *' --no-trunc '*) ;;
            *) id="${id#sha256:}"; id="${id:0:12}" ;;
          esac
          printf '%s:tag %s\n' "$slot" "$id"
        done ;;
    esac ;;
  tag)
    case "$3" in
      *-prev-hold) printf '%s' "$2" >"$E2E/tag-hold" ;;
      *-prev) printf '%s' "$2" >"$E2E/tag-prev" ;;
    esac ;;
  rmi)
    case "$2" in
      *-prev-hold) rm -f "$E2E/tag-hold" ;;
      *-prev) rm -f "$E2E/tag-prev" ;;
    esac ;;
  inspect)
    case "$*" in
      *StartedAt*) echo '2020-01-01T00:00:00.000000000Z' ;;
      *'{{.Image}}'*) echo 'sha256:old' ;;
      *) echo '[]' ;;
    esac ;;
  exec)
    case "$*" in
      *' hc ls --json') printf '%s\n' '{"terminals":[{"address":"p1"}]}' ;;
      *' hc get p1 --json')
        printf '%s\n' '{"address":"p1","name":"job","labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"foreground":{"name":"claude","argv":["claude","-p","hi"],"cwd":"/w"}}' ;;
      *agent/sessions*) printf '[]' ;;
      *'ls /tmp/handoff-'*) [ -f "$E2E/handoff" ] && printf '/tmp/handoff-205.md\n' ;;
      *' ps -o args= -p 1') echo '/usr/sbin/sshd -D' ;;
      *' -i '*) cat >/dev/null ;;
    esac ;;
esac
exit 0
EOS
cat >"$EBIN/df" <<'EOS'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/loop2 20971520 15000000 6291456 90% /fake/docker"
EOS
cat >"$EBIN/ssh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$E2E/ssh.log"
case "${2:-}" in "bash -s -- "*) cat >/dev/null ;; esac
exit 0
EOS
printf '#!/bin/sh\nexit 0\n' >"$EBIN/rsync"
chmod +x "$EBIN/docker" "$EBIN/df" "$EBIN/ssh" "$EBIN/rsync"
E2E_EXACTS="NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 OPENCODE_VERSION=2.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=0.1.0 MAESTRO_VERSION=2.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=68.0.0 WRANGLER_VERSION=4.0.0 PNPM_VERSION=11.0.0"
printf '%s\n' CONTAINER_NAME=test-c DEVSERVER_USER=dev DEVSERVER_UID=2100 DEVSERVER_GID=2101 \
  DEVSERVER_PORT=2222 VOLUME_PATH=/nonexistent-volume >"$E2E/plain.env"
{ cat "$E2E/plain.env"; echo DEVSERVER_ACK_UNREVIVABLE=test-c; } >"$E2E/acked.env"
run_deploy() {
  env -u DEVSERVER_ACK_UNREVIVABLE -u DEVSERVER_KILL_SESSIONS -u DEVSERVER_DEPLOY_SNAPSHOT \
    -u DEVSERVER_APPROVED_PLAN -u DEVSERVER_UPGRADE_HOLD_OWNER \
    -u DEVSERVER_USER -u DEVSERVER_UID -u DEVSERVER_GID -u UPGRADE_NO_SUDO -u UPGRADE_CWD_OK_JSON \
    PATH="$EBIN:$PATH" TMPDIR="$E2E/tmp" UPGRADE_HOST_PROC="$E2E/proc" DEPLOY_DIR="$E2E/remote" \
    DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 $E2E_EXACTS "$@"
}

echo "== ack in the env file is ignored =="
: >"$E2E/docker.log"
rc=0
out="$(run_deploy "$DIR/scripts/deploy.sh" "$E2E/acked.env" --force --snapshot 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_REFUSE" ] && echo "$out" | grep -q 'deploy: unrevivable:' \
  && ! grep -q '^run -d ' "$E2E/docker.log" \
  && ok "ack in the env file is ignored" || bad "rc=$rc out=$(echo "$out" | tail -5)"

echo "== ack reaches the remote host =="
: >"$E2E/ssh.log"
rc=0
out="$(run_deploy DEVSERVER_ACK_UNREVIVABLE=test-c "$DIR/scripts/deploy.sh" "$E2E/plain.env" user@host 2>&1)" || rc=$?
remote_cmd="$(grep -- 'bash -s -- ' "$E2E/ssh.log" | sed 's/^user@host bash -s -- //')"
remote_ack="$(eval "set -- $remote_cmd"; printf '%s' "${9:-}")"
[ "$rc" -eq 0 ] && [ "$remote_ack" = test-c ] \
  && ok "ack reaches the remote host" || bad "rc=$rc ack=$remote_ack ssh=$(cat "$E2E/ssh.log") out=$(echo "$out" | tail -3)"

echo "== upgrade hold owner reaches the remote host as positional 12 =="
: >"$E2E/ssh.log"
rc=0
out="$(run_deploy DEVSERVER_UPGRADE_HOLD_OWNER=run-owner "$DIR/scripts/deploy.sh" "$E2E/plain.env" user@host 2>&1)" || rc=$?
remote_cmd="$(grep -- 'bash -s -- ' "$E2E/ssh.log" | sed 's/^user@host bash -s -- //')"
remote_owner="$(eval "set -- $remote_cmd"; printf '%s' "${12:-}")"
[ "$rc" -eq 0 ] && [ "$remote_owner" = run-owner ] \
  && ok "upgrade hold owner reaches the remote host as positional 12" \
  || bad "remote hold owner rc=$rc owner=$remote_owner ssh=$(cat "$E2E/ssh.log") out=$(echo "$out" | tail -3)"

echo "== deploy.sh --snapshot copies the handoff =="
touch "$E2E/handoff"
: >"$E2E/docker.log"
rc=0
out="$(run_deploy DEVSERVER_ACK_UNREVIVABLE=test-c "$DIR/scripts/deploy.sh" "$E2E/plain.env" --force --snapshot 2>&1)" || rc=$?
copies="$(grep -E '^exec .*test-c cp .*/tmp/handoff-205\.md /config/\.dev-server/preupgrade-[0-9]{8}-[0-9]{4}/tmp/handoff-205\.md$' "$E2E/docker.log")"
dest="${copies##* }"
chowns="$(grep -cxF "exec -u 0 test-c chown -R 2100:2101 $dest" "$E2E/docker.log")"
lines="$(echo "$out" | grep -c '^deploy: unrevivable: /tmp handoff:')"
named="$(echo "$out" | grep -cxF "deploy: unrevivable: /tmp handoff: /tmp/handoff-205.md -> $dest")"
[ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$copies" | grep -c .)" -eq 1 ] && [ "$chowns" -eq 1 ] \
  && [ "$lines" -eq 1 ] && [ "$named" -eq 1 ] \
  && ok "deploy.sh --snapshot copies the handoff" \
  || bad "rc=$rc copies=$copies chowns=$chowns lines=$lines named=$named out=$(echo "$out" | grep -i 'deploy:') log=$(grep -E ' (cp|chown|mkdir) ' "$E2E/docker.log")"
rm -f "$E2E/handoff"

AP_SNAP="$E2E/snap-approved"
mkdir -p "$AP_SNAP"
jq -nc --arg c test-c '{container:$c,agents:[{
  address:"p1",name:"job",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},cwd:"/w",
  argv:["claude","-p","hi"],mode:"print",source:"hc",created_ms:42,pid:99
}]}' >"$AP_SNAP/agents.json"
printf 'id,adapter,state,label\n' >"$AP_SNAP/live-sessions.csv"
touch "$AP_SNAP/agents.json"
AP_PLAN="$E2E/approved-plan.json"
python3 - "$AP_PLAN" <<'PY'
import json, sys
item = {"kind": "hc terminal", "id": "p1@42", "agent": "claude", "name": "job", "folder": "/w"}
cannot = dict(item, reasons=["print job (not auto-restarted)"], approvable=True)
plan = {"format": 1, "container": "test-c", "stops": [item], "comes_back": [],
        "cannot_come_back": [cannot], "unknown": [], "busy": False, "busy_reasons": []}
json.dump(plan, open(sys.argv[1], "w"))
PY
AP_WRONG="$E2E/approved-plan-wrong.json"
python3 - "$AP_PLAN" "$AP_WRONG" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
plan["cannot_come_back"][0]["id"] = "p1@99"
plan["stops"][0]["id"] = "p1@99"
json.dump(plan, open(sys.argv[2], "w"))
PY

echo "== deploy.sh guard accepts the approved plan as the ack and recreates =="
rm -f "$E2E/tag-hold" "$E2E/tag-prev"
: >"$E2E/docker.log"
rc=0
out="$(run_deploy DEVSERVER_DEPLOY_SNAPSHOT="$AP_SNAP" DEVSERVER_APPROVED_PLAN="$AP_PLAN" \
  "$DIR/scripts/deploy.sh" "$E2E/plain.env" --force 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -q '^deploy: unrevivable: print job' \
  && ! echo "$out" | grep -q 'deploy: stop:' \
  && grep -q '^build ' "$E2E/docker.log" \
  && grep -q '^rm -f test-c$' "$E2E/docker.log" \
  && grep -q '^run -d --name test-c ' "$E2E/docker.log" \
  && [ "$(cat "$E2E/tag-prev" 2>/dev/null)" = sha256:old ] \
  && [ ! -e "$E2E/tag-hold" ] \
  && ok "deploy.sh guard accepts the approved plan as the ack and recreates, keeping -prev under the approved plan" \
  || bad "approved deploy rc=$rc tags=$(ls "$E2E"/tag-* 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -8)"

echo "== deploy.sh refused approved plan exits 52, ignores the general ack and keeps -prev =="
printf '%s' 'sha256:prev-old' >"$E2E/tag-prev"
printf '%s' 'sha256:hold-old' >"$E2E/tag-hold"
: >"$E2E/docker.log"
rc=0
out="$(run_deploy DEVSERVER_ACK_UNREVIVABLE=test-c DEVSERVER_DEPLOY_SNAPSHOT="$AP_SNAP" \
  DEVSERVER_APPROVED_PLAN="$AP_WRONG" "$DIR/scripts/deploy.sh" "$E2E/plain.env" --force 2>&1)" || rc=$?
[ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_PLAN" ] \
  && echo "$out" | grep -q '^deploy: stop: hc terminal id=p1@42 ' \
  && echo "$out" | grep -q 'not in the approved plan' \
  && ! grep -q '^rm -f test-c' "$E2E/docker.log" \
  && ! grep -q '^run -d ' "$E2E/docker.log" \
  && [ "$(cat "$E2E/tag-prev" 2>/dev/null)" = sha256:prev-old ] \
  && [ "$(cat "$E2E/tag-hold" 2>/dev/null)" = sha256:hold-old ] \
  && ok "deploy.sh refused approved plan exits 52, ignores the general ack and keeps -prev" \
  || bad "refused approved deploy rc=$rc tags=$(ls "$E2E"/tag-* 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -8)"

echo "== deploy.sh remote passes the approved plan path as a positional =="
: >"$E2E/ssh.log"
rc=0
out="$(run_deploy DEVSERVER_APPROVED_PLAN="$AP_PLAN" "$DIR/scripts/deploy.sh" "$E2E/plain.env" user@host 2>&1)" || rc=$?
remote_cmd="$(grep -- 'bash -s -- ' "$E2E/ssh.log" | sed 's/^user@host bash -s -- //')"
remote_plan="$(eval "set -- $remote_cmd"; printf '%s' "${11:-}")"
[ "$rc" -eq 0 ] && [ "$remote_plan" = "$E2E/remote/envs/plain.env.approved-plan" ] \
  && ok "remote deploy receives the approved plan path as positional 11" \
  || bad "remote approved plan rc=$rc path=$remote_plan ssh=$(cat "$E2E/ssh.log") out=$(echo "$out" | tail -3)"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]