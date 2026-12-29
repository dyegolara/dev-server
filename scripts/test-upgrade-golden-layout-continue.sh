#!/usr/bin/env bash
# test-upgrade-golden-layout-continue.sh - a revived --continue terminal's Herdr
# layout pane follows it to its new live address.
# Drives upgrade-instance.sh end-to-end over fake hc/docker with the fake hc
# connect document fixture; the committed goldens pin the rewritten document and
# the snapshot-to-live layout map.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
FIX="$(mktemp -d /tmp/test-layout-continue.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3 diff; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

BIN="$FIX/bin"
GOLD="$DIR/scripts/goldens/layout-continue"
mkdir -p "$BIN" "$FIX/fixtures/hc/get" "$FIX/vol" "$FIX/bk" "$FIX/revive-bin"

# Settle knob: fake sleep logs and returns, no real waiting.
write_fake_sleep "$FIX/revive-bin/sleep" "$FIX/fixtures/sleep.log"

# Never reach a real sudo; the driver runs with UPGRADE_NO_SUDO=1.
write_fake_sudo "$BIN/sudo"

write_fake_docker "$BIN/docker" "$FIX"

write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"

cat >"$FIX/clear-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/clear-hc.sh"

# t7: prompt-started claude with no resume id (the --continue row).
# t8: a shell in a second tab, so the document proves place and order survive.
jq -n '{address:"t7",cwd:"/config/wt",name:null,
  labels:{"herdr.space":"spA","herdr.tab":"tbA"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","fix it"]}}' \
  >"$FIX/fixtures/hc/get/t7.json"
jq -n '{address:"t8",cwd:"/config/wt",name:null,
  labels:{"herdr.space":"spA","herdr.tab":"tbB"},
  status:{state:"idle"},
  foreground:{name:"bash",cwd:"/config/wt",argv:["bash"]}}' \
  >"$FIX/fixtures/hc/get/t8.json"
jq -n '{terminals:[{address:"t7"},{address:"t8"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
: >"$FIX/fixtures/hc/calls.log"
: >"$FIX/fixtures/docker.log"
: >"$FIX/fixtures/sleep.log"
# A cleared hc hands out freed addresses again: t1, then t2.
touch "$FIX/fixtures/hc/run_addr_from_ls"
seed_doc="$(jq -nc '{
  spaces: [{
    id: "spA", name: "work", folder: "/config/wt", color: "teal",
    tabs: [
      {id: "tbA", name: "main", root: {id: "tbA", type: "row", children: [
        {id: "pA", type: "block", content: {terminal: "t7"}, size: {weight: 0.6}}
      ]}},
      {id: "tbB", name: "second", root: {id: "tbB", type: "row", children: [
        {id: "pB", type: "block", content: {terminal: "t8"}, size: {weight: 0.4}}
      ]}}
    ]
  }]
}')"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$seed_doc" 152

run_upgrade() {
  env UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 REPO="$DIR" \
    PATH="$FIX/revive-bin:$BIN:/bin:/usr/bin" \
    UPGRADE_STAMP=teststamp UPGRADE_HC_SETTLE_SEC=0.01 \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

rc=0
out="$(run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s\n' "$out" | grep -q 'dev-box: herdr layout rewritten to live addresses (version 153)$' \
  && ! printf '%s\n' "$out" | grep -qE 'revive error|MISSING:|post-check fail'; then
  ok "upgrade exits 0, rewrites the layout document, post-check passes"
else
  bad "upgrade rc=$rc out=$out"
fi

grep -qxF 'run --bg --label herdr.space=spA --label herdr.tab=tbA --cwd /config/wt -- claude --continue' \
  "$FIX/fixtures/hc/calls.log" \
  && ok "prompt-started claude relaunches as claude --continue without the prompt" \
  || bad "runs=$(grep '^run ' "$FIX/fixtures/hc/calls.log" | tr '\n' '|')"

jq -S . "$FIX/fixtures/hc/docs/herdr-app.json" >"$FIX/herdr-app.actual"
golden_check "herdr-app golden: panes follow to live addresses, tab order, ids and sizes kept" \
  "$GOLD/herdr-app.json" "$FIX/herdr-app.actual"

BK="$FIX/bk/dev-box-preupgrade-teststamp"
UPGRADE_LIVE_GETS_FILE="$BK/live-gets.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" layout-map <"$BK/agents.json" \
  | jq -S . >"$FIX/layout-map.actual"
golden_check "layout-map golden: snapshot addresses map to the live addresses" \
  "$GOLD/layout-map.json" "$FIX/layout-map.actual"

methods="$(jq -sc 'map(.method)' "$FIX/fixtures/hc/connect.log" 2>/dev/null)"
[ "$methods" = '["doc.get","doc.get","doc.set"]' ] \
  && ok "connect: snapshot doc.get, pre-write doc.get, doc.set" \
  || bad "connect methods=$methods"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
