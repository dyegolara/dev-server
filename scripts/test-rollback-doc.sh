#!/usr/bin/env bash
# test-rollback-doc.sh - exercises the docs/updating.md manual way back.
# Runs the documented snippet with fake docker/hc in a temp repo dir.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/hc-fixtures.sh"
FIX="$(mktemp -d /tmp/test-rollback-doc.XXXXXX)"
export FIX
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

section="$(awk '
  /^## Go back to the previous image$/ { p=1 }
  p && /^## / && !/^## Go back to the previous image$/ { exit }
  p { print }
' "$DIR/docs/updating.md")"
[ -n "$section" ] && ok "docs/updating.md has a Rollback section" || bad "docs/updating.md has no Rollback section"
printf '%s\n' "$section" | grep -q 'DEVSERVER_IMAGE' && ok "way back names DEVSERVER_IMAGE" \
  || bad "way back does not name DEVSERVER_IMAGE"
printf '%s\n' "$section" | grep -q 'Settings database' \
  && printf '%s\n' "$section" | grep -q 'settings.db' \
  && printf '%s\n' "$section" | grep -qi 'volume' \
  && ok "way back says what does not go back (volume and Settings database)" \
  || bad "way back does not say what does not go back"
printf '%s\n' "$section" | grep -q 'revive-sessions.sh' \
  && ok "way back names the session revive" || bad "way back does not name session revive"
printf '%s\n' "$section" | grep -q 'agents.json' \
  && ! printf '%s\n' "$section" | grep -qi 'return through the image.s boot-time resume watcher' \
  && ok "way back restores hc terminals from the snapshot agents.json, not the watcher alone" \
  || bad "way back still relies on the boot-time watcher alone for hc terminals"
printf '%s\n' "$section" | grep -q 'ROLLBACK_BACKUP' \
  && printf '%s\n' "$section" | grep -q 'live-sessions.csv' \
  && ok "way back documents reusing the failed upgrade backup folder" \
  || bad "way back does not document the failed upgrade backup folder"
flat_section="$(printf '%s' "$section" | tr '\n' ' ')"
printf '%s' "$flat_section" | grep -Eq 'agents\.json[^.]*missing|missing[^.]*agents\.json' \
  && ok "way back text says a backup without agents.json stops before recreating" \
  || bad "way back text does not say a missing agents.json stops the way back"
printf '%s' "$flat_section" | grep -q 'DEVSERVER_ACK_UNREVIVABLE' \
  && printf '%s' "$flat_section" | grep -q 'exit 12' \
  && printf '%s' "$flat_section" | grep -q 'unreadable' \
  && printf '%s' "$flat_section" | grep -q 'SNAPSHOT_ONLY=1' \
  && printf '%s' "$flat_section" | grep -q 'exits 30' \
  && printf '%s' "$flat_section" | grep -q 'never recreates' \
  && ok "way back documents busy/unreadable exit 12, unrevivable ack and SNAPSHOT_ONLY=1" \
  || bad "way back does not document busy/unreadable snapshot behavior"
! printf '%s' "$section" | grep -q 'WAIT_MAX=0' \
  && ! printf '%s' "$section" | grep -q 'exit 10' \
  && ok "way back text no longer names WAIT_MAX=0 or exit 10" \
  || bad "way back still names WAIT_MAX=0 or exit 10"
! printf '%s\n' "$section" | grep -qi 'after every good build\|after every successful deploy' \
  && ok "docs/updating.md no longer describes the old per-build prune" \
  || bad "docs/updating.md still describes the old behavior"

block="$(printf '%s\n' "$section" | awk '
  /^```bash$/ { p=1; next }
  p && /^```$/ { exit }
  p { print }
')"
[ -n "$block" ] && ok "Rollback section has a bash block" || bad "no bash block in Rollback"
printf '%s\n' "$block" | grep -q 'SNAPSHOT_ONLY=1' \
  && ! printf '%s\n' "$block" | grep -q -- '--dry-run' \
  && ! printf '%s\n' "$block" | grep -q 'WAIT_MAX=0' \
  && ok "Rollback snippet uses SNAPSHOT_ONLY=1 without --dry-run or WAIT_MAX=0" \
  || bad "Rollback snippet still uses dry-run or WAIT_MAX=0"

RUN="$FIX/run"
mkdir -p "$RUN/scripts" "$RUN/bin" "$FIX/tmp"
cat >"$RUN/scripts/upgrade-instance.sh" <<EOS
#!/usr/bin/env bash
printf 'upgrade|WAIT_MAX=%s|SNAPSHOT_ONLY=%s|UPGRADE_STAMP=%s|args=%s\n' "\${WAIT_MAX:-}" "\${SNAPSHOT_ONLY:-}" "\${UPGRADE_STAMP:-}" "\$*" >>"$FIX/calls.log"
if [ -n "\${FAKE_UPGRADE_RC:-}" ]; then
  echo "upgrade-instance: simulated exit \$FAKE_UPGRADE_RC" >&2
  exit "\$FAKE_UPGRADE_RC"
fi
bk="\${UPGRADE_BACKUP_BASE:-/opt/dev-servers}/\$2-preupgrade-\${UPGRADE_STAMP:-rollback}"
mkdir -p "\$bk"
if [ -n "\${FAKE_SNAPSHOT_SRC:-}" ]; then
  cp "\$FAKE_SNAPSHOT_SRC/agents.json" "\$FAKE_SNAPSHOT_SRC/live-sessions.csv" "\$bk/"
  [ ! -f "\$FAKE_SNAPSHOT_SRC/herdr-layout.json" ] || cp "\$FAKE_SNAPSHOT_SRC/herdr-layout.json" "\$bk/"
else
  printf '{"agents":[]}\n' >"\$bk/agents.json"
  printf 'id,adapter,state,label\n' >"\$bk/live-sessions.csv"
fi
EOS
cat >"$RUN/scripts/revive-sessions.sh" <<EOS
#!/usr/bin/env bash
printf 'revive|args=%s\n' "\$*" >>"$FIX/calls.log"
exec bash "$DIR/scripts/revive-sessions.sh" "\$@"
EOS
cat >"$RUN/scripts/verify.sh" <<EOS
#!/usr/bin/env bash
printf 'verify|args=%s\n' "\$*" >>"$FIX/calls.log"
EOS
cat >"$RUN/bin/docker" <<'EOS'
#!/usr/bin/env bash
printf 'docker|%s\n' "$*" >>"$FIX/calls.log"
case "${1:-}" in
  image)
    [ "$2" = inspect ] && [ "$3" = -f ] && [ "$5" = "dev-server:named-prev" ] && [ "${NO_PREV:-}" != 1 ] || exit 1
    echo sha256:prev
    exit 0
    ;;
  exec)
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        -u|-w) shift 2 ;;
        -e) export "$2"; shift 2 ;;
        -i|-d) shift ;;
        *) break ;;
      esac
    done
    container="$1"; shift
    [ "$container" = test-container ] || exit 0
    case "${1:-}" in
      ps) echo '/usr/sbin/sshd -D'; exit 0 ;;
      pgrep) exit 0 ;;
      test) exit 0 ;;
      sh)
        script="${3:-}"
        case "$script" in
          *'/agent/reconnect'*)
            if [ "${4:-}" = "_" ] && [ -n "${5:-}" ]; then
              printf '%s\n' "$5" >>"$FIX/reconnect-ids"
              exit 0
            fi
            ids="$(python3 -c 'import re,sys
m = re.search(r"for id in (.*?); do", sys.argv[1], re.S)
print(" ".join(m.group(1).split()) if m else "")' "$script")"
            printf 'kepler-reconnect|%s\n' "$ids" >>"$FIX/calls.log"
            python3 -c 'import json,sys
print(json.dumps([{"id": i, "process": {"pid": 1}} for i in sys.argv[1].split()]))' "$ids"
            exit 0
            ;;
          *'/agent/sessions'*)
            ids="$(tr '\n' ' ' <"$FIX/reconnect-ids" 2>/dev/null | sed 's/[[:space:]]*$//')"
            rm -f "$FIX/reconnect-ids"
            printf 'kepler-reconnect|%s\n' "$ids" >>"$FIX/calls.log"
            python3 -c 'import json,sys
print(json.dumps([{"id": i, "process": {"pid": 1}} for i in sys.argv[1].split()]))' "$ids"
            exit 0
            ;;
          *) exit 0 ;;
        esac
        ;;
      bash|hc|git|python3)
        PATH="$FIX/run/bin:$PATH" "$@"
        exit $?
        ;;
      *) exit 0 ;;
    esac
    ;;
  run) exit 0 ;;
  rm)
    if [ -n "${SNAPSHOT_CHECK_DIR:-}" ]; then
      [ -f "$SNAPSHOT_CHECK_DIR/agents.json" ] || { echo "snapshot missing agents.json before docker rm" >&2; exit 1; }
      [ -f "$SNAPSHOT_CHECK_DIR/live-sessions.csv" ] || { echo "snapshot missing live-sessions.csv before docker rm" >&2; exit 1; }
    fi
    exit 0 ;;
  *) exit 1 ;;
esac
EOS
cat >"$RUN/bin/git" <<'EOS'
#!/usr/bin/env bash
exit 128
EOS
cat >"$RUN/bin/sleep" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIX/sleep.log"
if [ -f "$FIX/on-sleep.sh" ]; then
  hook="$FIX/on-sleep.sh"
  bash "$hook"
  rm -f "$hook"
fi
exit 0
EOS
chmod +x "$RUN/scripts/"*.sh "$RUN/bin/"*
cat >"$RUN/.env.my-server" <<'EOS'
CONTAINER_NAME=test-container
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:named
DEVSERVER_PORT=2222
VOLUME_PATH=/fake/vol
DEVSERVER_DNS=8.8.8.8,9.9.9.9
DEVSERVER_API_PORT=17322
DEVSERVER_API_BIND=127.0.0.1
EOS
export UPGRADE_NO_SUDO=1 UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_HC_SETTLE_SEC=0.01
export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
export HC_RESUME_CORE_RUNNING=1
export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"
export UPGRADE_HOST_PROC="$FIX/proc"
export TMPDIR="$FIX/tmp"
rm -rf "$FIX/hc"
mkdir -p "$FIX/hc/get" "$FIX/hc/docs"
write_fake_hc_resume_fixtures "$RUN/bin/hc" "$FIX/hc"
jq -n '{terminals:[]}' >"$FIX/hc/ls.json"
printf '%s\n' "$block" >"$RUN/rollback.sh"
rm -rf "$FIX/backups"
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" UPGRADE_BACKUP_BASE="$FIX/backups" \
  SNAPSHOT_CHECK_DIR="$FIX/backups/test-container-preupgrade-rollback" bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ok "documented way back runs as written" \
  || bad "documented way back rc=$rc out=$out"
upgrade_call="$(grep '^upgrade|' "$FIX/calls.log" | head -1)"
printf '%s' "$upgrade_call" | grep -q 'SNAPSHOT_ONLY=1' \
  && printf '%s' "$upgrade_call" | grep -q 'UPGRADE_STAMP=rollback' \
  && ! printf '%s' "$upgrade_call" | grep -q -- '--dry-run' \
  && printf '%s' "$upgrade_call" | grep -q '\.env\.my-server' \
  && printf '%s' "$upgrade_call" | grep -q 'test-container' \
  && ok "way back takes the snapshot with SNAPSHOT_ONLY=1 before recreating" \
  || bad "snapshot call: $upgrade_call"
backup_path="$FIX/backups/test-container-preupgrade-rollback"
[ -f "$backup_path/agents.json" ] && [ -f "$backup_path/live-sessions.csv" ] \
  && ok "snapshot command leaves agents.json and live-sessions.csv before docker rm" \
  || bad "snapshot directory missing agents.json or live-sessions.csv: $(ls -la "$backup_path" 2>/dev/null)"
run_line="$(grep '^docker|run ' "$FIX/calls.log" | head -1)"
printf '%s' "$run_line" | grep -q -- '--name test-container' \
  && printf '%s' "$run_line" | grep -q -- '--restart always' \
  && printf '%s' "$run_line" | grep -q -- '--dns 8.8.8.8 --dns 9.9.9.9' \
  && printf '%s' "$run_line" | grep -q -- '-p 127.0.0.1:17322:7322' \
  && printf '%s' "$run_line" | grep -q -- '-p 2222:22' \
  && printf '%s' "$run_line" | grep -q -- '-v /fake/vol:/config' \
  && printf '%s' "$run_line" | grep -q -- '--env-file .env.my-server' \
  && printf '%s' "$run_line" | grep -q -- ' dev-server:named-prev$' \
  && ok "way back recreates from the DEVSERVER_IMAGE -prev tag with DNS, API port, volume and env file" \
  || bad "docker run line: $run_line"
rm_line="$(grep -n '^docker|rm -f test-container$' "$FIX/calls.log" | cut -d: -f1 | head -1)"
run_ln="$(grep -n '^docker|run ' "$FIX/calls.log" | cut -d: -f1 | head -1)"
snap_ln="$(grep -n '^upgrade|' "$FIX/calls.log" | cut -d: -f1 | head -1)"
revive_line="$(grep '^revive|' "$FIX/calls.log" | head -1)"
verify_line="$(grep '^verify|' "$FIX/calls.log" | head -1)"
[ -n "$snap_ln" ] && [ -n "$rm_line" ] && [ -n "$run_ln" ] \
  && [ "$snap_ln" -lt "$rm_line" ] && [ "$rm_line" -lt "$run_ln" ] \
  && ok "snapshot runs before the container is removed and recreated" \
  || bad "order snap=$snap_ln rm=$rm_line run=$run_ln"
backup_path="$FIX/backups/test-container-preupgrade-rollback"
printf '%s' "$revive_line" | grep -qF "test-container dev $backup_path/live-sessions.csv $backup_path" \
  && ok "way back revives sessions from the snapshot after the recreate" \
  || bad "revive call: $revive_line"
[ -n "$revive_line" ] && [ -n "$verify_line" ] \
  && printf '%s' "$verify_line" | grep -q "2222 dev" \
  && ok "way back verifies the recreated instance" \
  || bad "verify call: $verify_line"

echo "== documented revive restores hc rows from agents.json and reconnects Kepler =="
rm -rf "$FIX/hc" "$FIX/snapshot" "$FIX/backups"
mkdir -p "$FIX/hc/get" "$FIX/hc/docs" "$FIX/snapshot"
write_fake_hc_resume_fixtures "$RUN/bin/hc" "$FIX/hc"
jq -n '{terminals:[]}' >"$FIX/hc/ls.json"
cat >"$FIX/snapshot/agents.json" <<'EOS'
{"agents":[
  {"address":"o1","source":"hc","mode":"tui","resume_id":"sess-o","name":"oc","cwd":"/config/app",
   "labels":{"herdr.space":"spO","herdr.tab":"tbO"},
   "argv":["opencode","--session","sess-o","--prompt","fix login bug"]},
  {"address":"c1","source":"hc","mode":"tui","resume_id":"sess-c","name":"cl","cwd":"/config/app",
   "labels":{"herdr.space":"spC","herdr.tab":"tbC"},
   "argv":["claude","--resume","sess-c","fix login bug"]},
  {"address":"g1","source":"hc","mode":"tui","resume_id":"sess-g","name":"gr","cwd":"/config/app",
   "labels":{"herdr.space":"spG","herdr.tab":"tbG"},
   "argv":["grok","--resume","sess-g","fix login bug"]},
  {"address":"w1","source":"hc","mode":"tui","resume_id":"sess-w","name":"wr","cwd":"/config/work",
   "labels":{"herdr.space":"spW","herdr.tab":"tbW"},
   "argv":["bash","-lc","claude --resume sess-w; exec bash -l"]},
  {"address":"g2","source":"hc","mode":"tui","resume_id":null,"name":"gp","cwd":"/config/prompt",
   "labels":{"herdr.space":"spQ","herdr.tab":"tbQ"},
   "argv":["grok","--model","grok-1","fix login bug"]},
  {"address":"p1","source":"hc","mode":"print","resume_id":null,"name":"pr","cwd":"/config/app",
   "labels":{"herdr.space":"spP","herdr.tab":"tbP"},
   "argv":["claude","-p","batch prompt"]}
]}
EOS
layout_doc='{"spaces":[{"id":"spO","name":"","folder":"/config/app","color":"teal","tabs":[{"id":"tbO","name":"","root":{"id":"tbO","type":"row","children":[{"id":"pO","type":"block","content":{"terminal":"o1"}}]}}]},{"id":"spW","name":"","folder":"/config/work","tabs":[{"id":"tbW","name":"","root":{"id":"tbW","type":"row","children":[{"id":"pW","type":"block","content":{"terminal":"w1"}}]}}]}]}'
printf '%s' "$layout_doc" | jq -c --argjson v 152 '{value: ., version: $v}' >"$FIX/snapshot/herdr-layout.json"
fake_hc_doc_seed "$FIX/hc" herdr-app "$layout_doc" 152
printf 'id,adapter,state,label\nk1,grok,idle,first\nk2,claude-code,idle,second\n' >"$FIX/snapshot/live-sessions.csv"
: >"$FIX/calls.log"; : >"$FIX/hc/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" UPGRADE_BACKUP_BASE="$FIX/backups" \
  SNAPSHOT_CHECK_DIR="$FIX/backups/test-container-preupgrade-rollback" \
  FAKE_SNAPSHOT_SRC="$FIX/snapshot" bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ok "documented way back succeeds with snapshot hc rows and Kepler rows" \
  || bad "hc rollback rc=$rc calls=$(tr '\n' '|' <"$FIX/calls.log") hc=$(tr '\n' '|' <"$FIX/hc/calls.log") out=$out"
run_lines="$(grep '^run ' "$FIX/hc/calls.log" || true)"
[ "$(printf '%s\n' "$run_lines" | grep -c .)" -eq 5 ] \
  && printf '%s\n' "$run_lines" | grep -Fqx -- 'run --bg --label herdr.space=spO --label herdr.tab=tbO --name oc --cwd /config/app -- opencode --session sess-o' \
  && printf '%s\n' "$run_lines" | grep -Fqx -- 'run --bg --label herdr.space=spC --label herdr.tab=tbC --name cl --cwd /config/app -- claude --resume sess-c' \
  && printf '%s\n' "$run_lines" | grep -Fqx -- 'run --bg --label herdr.space=spG --label herdr.tab=tbG --name gr --cwd /config/app -- grok --resume sess-g' \
  && ok "rollback revive launches opencode and direct claude/grok rows with resume ids, prompts dropped, labels kept" \
  || bad "hc launches: $run_lines"
printf '%s\n' "$run_lines" | grep -Fqx -- 'run --bg --label herdr.space=spW --label herdr.tab=tbW --name wr --cwd /config/work -- bash -lc claude --resume sess-w; exec bash -l' \
  && ok "rollback revive relaunches a wrapper row with its raw argv and labels" \
  || bad "wrapper launch: $run_lines"
printf '%s\n' "$run_lines" | grep -Fqx -- 'run --bg --label herdr.space=spQ --label herdr.tab=tbQ --name gp --cwd /config/prompt -- grok --continue --model grok-1' \
  && ok "rollback revive launches a prompt no-id row with --continue and no prompt" \
  || bad "prompt no-id launch: $run_lines"
! grep -q 'fix login bug\|batch prompt' "$FIX/hc/calls.log" \
  && ! grep -q -- '--prompt' "$FIX/hc/calls.log" \
  && ! grep -q -- '-- claude -p' "$FIX/hc/calls.log" \
  && ok "rollback revive never resends a prompt and leaves a print job unlaunched" \
  || bad "prompt or print job replayed: $(grep -E 'fix login bug|batch prompt|--prompt|claude -p' "$FIX/hc/calls.log" | head -5 | tr '\n' '|')"
o_addr="$(jq -rs 'map(select(.foreground.argv == ["opencode","--session","sess-o"]))[0].address' "$FIX"/hc/get/*.json)"
w_addr="$(jq -rs 'map(select(.foreground.argv[0] == "bash"))[0].address' "$FIX"/hc/get/*.json)"
[ -n "$o_addr" ] && [ -n "$w_addr" ] \
  && [ "$(jq -r '.version' "$FIX/hc/docs/herdr-app.json")" = 153 ] \
  && [ "$(jq -r '.value.spaces[0].tabs[0].root.children[0].content.terminal' "$FIX/hc/docs/herdr-app.json")" = "$o_addr" ] \
  && [ "$(jq -r '.value.spaces[1].tabs[0].root.children[0].content.terminal' "$FIX/hc/docs/herdr-app.json")" = "$w_addr" ] \
  && ok "rollback revive rewrites the layout document onto the relaunched addresses" \
  || bad "layout doc=$(cat "$FIX/hc/docs/herdr-app.json" 2>/dev/null) o=$o_addr w=$w_addr"
grep -Fqx 'kepler-reconnect|k1 k2' "$FIX/calls.log" \
  && [ "$(printf '%s\n' "$out" | tail -n 1)" = "revived 2/2" ] \
  && ok "rollback revive reconnects Kepler rows from live-sessions.csv and reports the verdict" \
  || bad "kepler calls=$(grep '^kepler-reconnect|' "$FIX/calls.log" | tr '\n' '|') last=$(printf '%s\n' "$out" | tail -n 1)"
! printf '%s\n' "$out" | grep -q '^MISSING:' \
  && ok "rollback revive reports no missing hc terminal" \
  || bad "rollback output has missing lines: $out"

echo "== watcher terminal brought up during the wait is not launched again =="
rm -rf "$FIX/hc" "$FIX/snapshot" "$FIX/backups"
mkdir -p "$FIX/hc/get" "$FIX/hc/docs" "$FIX/snapshot"
write_fake_hc_resume_fixtures "$RUN/bin/hc" "$FIX/hc"
jq -n '{terminals:[]}' >"$FIX/hc/ls.json"
cat >"$FIX/snapshot/agents.json" <<'EOS'
{"agents":[
  {"address":"c1","source":"hc","mode":"tui","resume_id":"sess-c","name":"cl","cwd":"/config/app",
   "labels":{"herdr.space":"spC","herdr.tab":"tbC"},
   "argv":["claude","--resume","sess-c","fix login bug"]}
]}
EOS
printf 'id,adapter,state,label\nk1,grok,idle,first\n' >"$FIX/snapshot/live-sessions.csv"
cat >"$FIX/watch-tick.sh" <<'EOS'
#!/usr/bin/env bash
jq -n --arg a t-watch-1 --arg sp spC --arg tb tbC \
  '{address:$a,cwd:"/config/app",name:"cl",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    status:{state:"idle"},
    foreground:{name:"claude",cwd:"/config/app",argv:["claude","--resume","sess-c"]}}' \
  >"$FIX/hc/get/t-watch-1.json"
jq --arg a t-watch-1 '.terminals += [{address:$a}]' "$FIX/hc/ls.json" >"$FIX/hc/ls.json.tmp" \
  && mv "$FIX/hc/ls.json.tmp" "$FIX/hc/ls.json"
EOS
chmod +x "$FIX/watch-tick.sh"
: >"$FIX/sleep.log"; : >"$FIX/calls.log"; : >"$FIX/hc/calls.log"
cp "$FIX/watch-tick.sh" "$FIX/on-sleep.sh"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" UPGRADE_BACKUP_BASE="$FIX/backups" \
  FAKE_SNAPSHOT_SRC="$FIX/snapshot" bash rollback.sh 2>&1)" || rc=$?
live_sess_c="$(jq -rs '[.[] | select((.foreground.argv // []) | index("sess-c"))] | length' \
  "$FIX"/hc/get/*.json 2>/dev/null || echo 0)"
run_count="$(grep -c '^run ' "$FIX/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$live_sess_c" -eq 1 ] && [ "$run_count" -eq 0 ] \
  && [ "$(grep -cx '45' "$FIX/sleep.log" || true)" -eq 1 ] \
  && grep -Fqx 'kepler-reconnect|k1' "$FIX/calls.log" \
  && ok "a watcher terminal brought up during the wait is not launched again" \
  || bad "watcher race rc=$rc live_sess_c=$live_sess_c runs=$run_count sleep=$(tr '\n' '|' <"$FIX/sleep.log") out=$out"
rm -f "$FIX/on-sleep.sh"

echo "== way back stops before docker rm when -prev is missing =="
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" NO_PREV=1 bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -ne 0 ] \
  && echo "$out" | grep -q 'no dev-server:named-prev image' \
  && ! grep -q '^docker|rm ' "$FIX/calls.log" \
  && ! grep -q '^docker|run ' "$FIX/calls.log" \
  && ok "way back stops before recreating when -prev is missing" \
  || bad "missing prev rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== a busy or unreadable snapshot stops before docker rm =="
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" FAKE_UPGRADE_RC=12 bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -eq 12 ] && echo "$out" | grep -q 'simulated exit 12' \
  && ! grep -q '^docker|rm ' "$FIX/calls.log" \
  && ! grep -q '^docker|run ' "$FIX/calls.log" \
  && ! grep -q '^revive|' "$FIX/calls.log" \
  && ok "busy or unreadable snapshot exits 12 before recreating" \
  || bad "busy snapshot rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== an unrevivable dry-run without ack stops before docker rm =="
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" FAKE_UPGRADE_RC=30 bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && echo "$out" | grep -q 'simulated exit 30' \
  && ! grep -q '^docker|rm ' "$FIX/calls.log" \
  && ! grep -q '^docker|run ' "$FIX/calls.log" \
  && ok "unrevivable dry-run stops before recreating" \
  || bad "unrevivable dry-run rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== way back can reuse the failed upgrade backup folder =="
mkdir -p "$FIX/failed-backup"
printf 'id,adapter,state,label\n' >"$FIX/failed-backup/live-sessions.csv"
printf '{"agents":[]}\n' >"$FIX/failed-backup/agents.json"
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" ROLLBACK_BACKUP="$FIX/failed-backup" \
  SNAPSHOT_CHECK_DIR="$FIX/failed-backup" bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q '^upgrade|' "$FIX/calls.log" \
  && grep '^revive|' "$FIX/calls.log" | grep -q "test-container dev $FIX/failed-backup/live-sessions.csv $FIX/failed-backup" \
  && ok "way back reuses the failed upgrade backup without a fresh snapshot" \
  || bad "backup fallback rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== a backup folder without live-sessions.csv stops before docker rm =="
mkdir -p "$FIX/empty-backup"
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" ROLLBACK_BACKUP="$FIX/empty-backup" bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'no live-sessions.csv' \
  && ! grep -q '^docker|rm ' "$FIX/calls.log" \
  && ! grep -q '^docker|run ' "$FIX/calls.log" \
  && ok "missing backup snapshot stops before recreating" \
  || bad "missing backup rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== a backup folder without agents.json stops before docker rm =="
mkdir -p "$FIX/no-agents-backup"
printf 'id,adapter,state,label\nk1,grok,idle,first\nk2,claude-code,idle,second\n' \
  >"$FIX/no-agents-backup/live-sessions.csv"
: >"$FIX/calls.log"
rc=0
out="$(cd "$RUN" && PATH="$RUN/bin:$PATH" ROLLBACK_BACKUP="$FIX/no-agents-backup" bash rollback.sh 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'no agents.json' \
  && ! grep -q '^docker|rm ' "$FIX/calls.log" \
  && ! grep -q '^docker|run ' "$FIX/calls.log" \
  && ok "backup without agents.json stops before recreating" \
  || bad "no agents backup rc=$rc calls=$(cat "$FIX/calls.log") out=$out"

echo "== revive-sessions with a backup dir lacking agents.json reports and reconnects Kepler =="
: >"$FIX/calls.log"; : >"$FIX/sleep.log"
out_file="$FIX/no-agents-revive.out"; err_file="$FIX/no-agents-revive.err"
rc=0
(cd "$RUN" && PATH="$RUN/bin:$PATH" bash scripts/revive-sessions.sh test-container dev \
  "$FIX/no-agents-backup/live-sessions.csv" "$FIX/no-agents-backup" >"$out_file" 2>"$err_file") || rc=$?
[ "$rc" -ne 0 ] \
  && grep -q 'hc terminals are not restored' "$err_file" \
  && ! grep -q 'hc terminals are not restored' "$out_file" \
  && grep -Fqx 'kepler-reconnect|k1 k2' "$FIX/calls.log" \
  && grep -qx 'revived 2/2' "$out_file" \
  && [ ! -s "$FIX/sleep.log" ] \
  && ok "revive without agents.json reconnects Kepler, says hc terminals are not restored and exits non-zero" \
  || bad "revive no agents rc=$rc out=$(tr '\n' '|' <"$out_file") err=$(tr '\n' '|' <"$err_file") calls=$(tr '\n' '|' <"$FIX/calls.log") sleeps=$(tr '\n' '|' <"$FIX/sleep.log")"

echo "== revive-sessions with empty agents.json does not wait for the watcher =="
mkdir -p "$FIX/empty-agents-backup"
printf 'id,adapter,state,label\nk1,grok,idle,first\n' >"$FIX/empty-agents-backup/live-sessions.csv"
printf '{"agents":[]}\n' >"$FIX/empty-agents-backup/agents.json"
: >"$FIX/calls.log"; : >"$FIX/sleep.log"
out_file="$FIX/empty-agents-revive.out"; err_file="$FIX/empty-agents-revive.err"
rc=0
(cd "$RUN" && PATH="$RUN/bin:$PATH" bash scripts/revive-sessions.sh test-container dev \
  "$FIX/empty-agents-backup/live-sessions.csv" "$FIX/empty-agents-backup" >"$out_file" 2>"$err_file") || rc=$?
[ "$rc" -eq 0 ] \
  && [ ! -s "$FIX/sleep.log" ] \
  && grep -Fqx 'kepler-reconnect|k1' "$FIX/calls.log" \
  && grep -qx 'revived 1/1' "$out_file" \
  && ok "empty agents.json skips the snapshot wait and reconnects Kepler" \
  || bad "empty agents rc=$rc out=$(tr '\n' '|' <"$out_file") err=$(tr '\n' '|' <"$err_file") calls=$(tr '\n' '|' <"$FIX/calls.log") sleeps=$(tr '\n' '|' <"$FIX/sleep.log")"

echo "== revive-sessions without a backup directory stays Kepler-only =="
: >"$FIX/calls.log"; : >"$FIX/sleep.log"
out_file="$FIX/three-arg-revive.out"; err_file="$FIX/three-arg-revive.err"
rc=0
(cd "$RUN" && PATH="$RUN/bin:$PATH" bash scripts/revive-sessions.sh test-container dev \
  "$FIX/no-agents-backup/live-sessions.csv" >"$out_file" 2>"$err_file") || rc=$?
[ "$rc" -eq 0 ] \
  && ! grep -q 'hc terminals are not restored' "$err_file" \
  && grep -Fqx 'kepler-reconnect|k1 k2' "$FIX/calls.log" \
  && grep -qx 'revived 2/2' "$out_file" \
  && [ ! -s "$FIX/sleep.log" ] \
  && ok "three-argument revive-sessions skips hc and reconnects Kepler" \
  || bad "three-arg revive rc=$rc out=$(tr '\n' '|' <"$out_file") err=$(tr '\n' '|' <"$err_file") calls=$(tr '\n' '|' <"$FIX/calls.log") sleeps=$(tr '\n' '|' <"$FIX/sleep.log")"

echo "== ADR-0021 documents exit 12 and the dry-run contract =="
grep -q '^| 12 |' "$DIR/docs/adr/0021-upgrade-scripts-and-revive-contract.md" \
  && grep -q 'Dry run and plan' "$DIR/docs/adr/0021-upgrade-scripts-and-revive-contract.md" \
  && grep -q 'private temporary directory removed on every exit' "$DIR/docs/adr/0021-upgrade-scripts-and-revive-contract.md" \
  && ok "ADR-0021 documents exit 12 and the dry-run contract" \
  || bad "ADR-0021 is missing exit 12 or the dry-run contract"

echo "== ADR-0021 documents the approved-plan contract =="
adr="$DIR/docs/adr/0021-upgrade-scripts-and-revive-contract.md"
grep -q '^| 2 |' "$adr" \
  && grep -q '^| 13 |' "$adr" \
  && grep -q 'Approved plan on a real upgrade' "$adr" \
  && grep -q 'ignored everywhere, including the snapshot guard' "$adr" \
  && grep -q 'Order with an approved plan' "$adr" \
  && grep -q 'approved losses: ...' "$adr" \
  && ok "ADR-0021 documents exit 2 and 13, the ack rule, order and exit 40 rule" \
  || bad "ADR-0021 lacks part of the approved-plan contract"

echo "== docs/upgrade-reference.md and CHANGELOG document the current release and the approved-plan flow =="
version="$(tr -d '[:space:]' < "$DIR/VERSION")"
if printf '2.4.0\n%s\n' "$version" | sort -V -C; then
  ok "VERSION is 2.4.0 or later"
else
  bad "VERSION $version is below 2.4.0"
fi
top_heading="$(awk '/^## / { print; exit }' "$DIR/CHANGELOG.md")"
release_notes="$(awk -v heading="## $version" '
  $0 == heading { found = 1; next }
  found && /^## / { exit }
  found { print }
' "$DIR/CHANGELOG.md")"
[ "$top_heading" = "## $version" ] \
  && [ -n "$(printf '%s\n' "$release_notes" | tr -d '[:space:]')" ] \
  && grep -q -- '--approved-plan' "$DIR/docs/upgrade-reference.md" \
  && grep -q 'approved losses' "$DIR/docs/upgrade-reference.md" \
  && grep -q 'exit 13' "$DIR/docs/upgrade-reference.md" \
  && ok "VERSION matches the top CHANGELOG section and docs/upgrade-reference.md documents the approved plan" \
  || bad "current release docs missing (version=$version, top='$top_heading')"

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
