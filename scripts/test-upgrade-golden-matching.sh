#!/usr/bin/env bash
# test-upgrade-golden-matching.sh - revive matching verdict goldens.
# Pins the revive/N-N matching decision table through public CLI seams:
# rebind, relaunch, no-fallback, N/N accept/reject, one-to-one matching,
# claim order (labels over exact argv), exact-argv tie-break and resume-id forms.
# Goldens live under scripts/goldens/matching/. Tests only; no production edits.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
GOLDENS="$DIR/scripts/goldens/matching"
FIX="$(mktemp -d /tmp/test-matching-golden.XXXXXX)"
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

# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/hc-fixtures.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"

BIN="$FIX/bin"
REVIVE_BIN="$FIX/revive-bin"
HC_FIX="$FIX/hc"
mkdir -p "$BIN" "$REVIVE_BIN" "$HC_FIX/get" "$FIX/bk" "$FIX/vol"
export FIX BIN DIR

write_fake_sleep "$REVIVE_BIN/sleep" "$FIX/sleep.log"
# Fixture sudo always fails: the driver runs with UPGRADE_NO_SUDO=1 and must
# never fall back to host sudo.
write_fake_sudo "$BIN/sudo"
write_fake_docker "$BIN/docker" "$FIX" \
  log="$FIX/docker.log" version=1.18.10 uid=2100 gid=2101 top="$FIX/top.txt" \
  started_at=2020-01-01T00:00:00Z inspect_id=fakeid readlink=/wt

reset_fixtures() {
  rm -rf "$HC_FIX" "$FIX/bk" "$FIX/vol" "$FIX/sleep.log" "$FIX/docker.log" "$FIX/top.txt"
  mkdir -p "$HC_FIX/get" "$FIX/bk" "$FIX/vol"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  printf 'PID ARGS\n1 /sbin/init\n' >"$FIX/top.txt"
}

cat >"$FIX/deploy-rebind.sh" <<EOS
#!/usr/bin/env bash
jq -n '{address:"t9",cwd:"/wt",name:null,labels:{},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"]}}' >"$HC_FIX/get/t9.json"
jq -n '{terminals:[{address:"t9"}]}' >"$HC_FIX/ls.json"
echo "recreated: unlabeled terminal t9"
EOS
cat >"$FIX/deploy-clear.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$HC_FIX/ls.json"
echo "recreated: hc cleared"
EOS
chmod +x "$FIX/deploy-rebind.sh" "$FIX/deploy-clear.sh"

run_upgrade() { # <deploy-script> <upgrade-instance args...>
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
    PATH="$REVIVE_BIN:$BIN:/bin:/usr/bin" \
    bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

snap_build() { # <address> <hc-get-body> ...: snapshot JSON on stdout
  local gets='{}'
  while [ "$#" -ge 2 ]; do
    gets="$(jq -c --arg a "$1" --argjson t "$2" '. + {($a): $t}' <<<"$gets")"
    shift 2
  done
  printf '%s' "$gets" >"$FIX/snap-gets.json"
  env -u UPGRADE_KEPLER_FILE -u UPGRADE_DOCKER_TOP_FILE \
    UPGRADE_HC_GETS_FILE="$FIX/snap-gets.json" UPGRADE_DOCKER_TOP=$'PID ARGS\n1 /sbin/init' \
    python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box s
}

verify_nn_run() { # <snapshot-file> <live-file> <out-json> <rc-file> [acked-print]
  local rc=0
  UPGRADE_LIVE_GETS_FILE="$2" UPGRADE_ACKED_PRINT="${5:-0}" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" verify-nn <"$1" >"$3.raw" || rc=$?
  jq -S . "$3.raw" >"$3"
  printf '%s' "$rc" >"$4"
}

revive_live_addresses() { # <rows-json> <live-json> <out-file>
  local rows="$1" live="$2" out="$3" args=() row addr labels
  while IFS= read -r row; do
    addr="$(jq -r '.address' <<<"$row")"
    labels="$(jq -c '.labels // {}' <<<"$row")"
    args+=("$addr" "$(hc_get_body "$addr" "$(jq -r '.cwd' <<<"$row")" \
      "$(jq -c '.argv' <<<"$row")" "$labels")")
  done < <(jq -c '.[]' <<<"$rows")
  printf '%s' "$live" >"$FIX/pair-live.json"
  snap_build "${args[@]}" >"$FIX/pair-snap.json" || return 1
  UPGRADE_LIVE_GETS_FILE="$FIX/pair-live.json" python3 "$DIR/scripts/lib/upgrade_revive.py" \
    assign-labels <"$FIX/pair-snap.json" >"$out.raw" || return 1
  jq -S '[.agents[] | {address: .address, live_address: (.live_address // null)}]' \
    "$out.raw" >"$out"
}

watcher_plan_projection() { # <rows-json> <live-json> <out-file>
  printf '%s' "$2" >"$FIX/plan-live.json"
  printf '%s' "$1" | HC_RESUME_LIVE_GETS_FILE="$FIX/plan-live.json" \
    python3 "$DIR/scripts/lib/hc_resume_watcher.py" plan >"$3.raw" || return 1
  jq -s -S '[.[] | {address: .row.address, action: .action, to: (.to // null)}]' \
    "$3.raw" >"$3"
}

record_entry() { # <entries-file> <kind> <scenario> <order> <value-file>
  jq -nc --arg kind "$2" --arg scenario "$3" --arg order "$4" --slurpfile v "$5" \
    '{kind: $kind, scenario: $scenario, order: $order, value: $v[0]}' >>"$1"
}

echo "== row matched by resume id is rebound, labels added, not relaunched =="
reset_fixtures
jq -n '{address:"t8",cwd:"/wt",name:null,labels:{"herdr.space":"spx","herdr.tab":"tbx"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"],pid:99}}' \
  >"$HC_FIX/get/t8.json"
jq -n '{terminals:[{address:"t8"}]}' >"$HC_FIX/ls.json"
rc=0
run_upgrade "$FIX/deploy-rebind.sh" .env.fake dev-box dev >"$FIX/rebind.out.raw" 2>&1 || rc=$?
{
  golden_normalize "$FIX/rebind.out.raw" "$FIX" "<FIX>"
  echo "exit=$rc"
} >"$FIX/rebind.out"
grep -E '^(run|label) ' "$HC_FIX/calls.log" >"$FIX/rebind.calls" || true
golden_check "rebind driver output (exit 0)" "$GOLDENS/rebind.out" "$FIX/rebind.out"
golden_check "rebind hc calls: saved labels added, no hc run" \
  "$GOLDENS/rebind.calls" "$FIX/rebind.calls"

echo "== unmatched row is relaunched =="
reset_fixtures
jq -n '{address:"t1",cwd:"/wt",name:"claude",labels:{"herdr.space":"spRel","herdr.tab":"tbRel"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"],pid:99}}' \
  >"$HC_FIX/get/t1.json"
jq -n '{terminals:[{address:"t1"}]}' >"$HC_FIX/ls.json"
printf 't9\n' >"$HC_FIX/run_addrs"
rc=0
run_upgrade "$FIX/deploy-clear.sh" .env.fake dev-box dev >"$FIX/relaunch.out.raw" 2>&1 || rc=$?
{
  golden_normalize "$FIX/relaunch.out.raw" "$FIX" "<FIX>"
  echo "exit=$rc"
} >"$FIX/relaunch.out"
grep -E '^(run|label) ' "$HC_FIX/calls.log" >"$FIX/relaunch.calls" || true
golden_check "relaunch driver output (exit 0)" "$GOLDENS/relaunch.out" "$FIX/relaunch.out"
golden_check "relaunch hc calls: one hc run, no labels" \
  "$GOLDENS/relaunch.calls" "$FIX/relaunch.calls"

echo "== launched-form row has no snapshot-form fallback =="
fallback_case() { # <name> <argv-json>
  local name="$1" argv_json="$2" row snap rc=0 argv_projection
  row="$(jq -nc --argjson v "$argv_json" \
    '{address:"t1",cwd:"/wt",name:"claude",
      labels:{"herdr.space":"spA","herdr.tab":"tbA"},
      argv:$v,mode:"tui",source:"hc",resume_id:null}')"
  snap="$FIX/no-fallback-snap.json"
  jq -nc --argjson r "$row" '{agents:[$r]}' >"$snap"
  printf '%s' "$row" | UPGRADE_SNAPSHOT_FILE="$snap" UPGRADE_HC_OUTLIVE=0 \
    python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd \
    >"$FIX/fallback-out.bin" || rc=$?
  argv_projection="$(python3 -c 'import json, sys
data = sys.stdin.buffer.read()
argv = [p.decode() for p in data.split(b"\0")[:-1]] if data else []
print(json.dumps(argv, separators=(",", ":")))' <"$FIX/fallback-out.bin")"
  printf '%s exit=%s argv=%s\n' "$name" "$rc" "$argv_projection"
}
{
  fallback_case already-launched '["claude","--continue"]'
  fallback_case relaunchable '["claude"]'
} >"$FIX/no-fallback.txt"
golden_check "no-fallback verdict: launched form has no fallback; snapshot form does" \
  "$GOLDENS/no-fallback.txt" "$FIX/no-fallback.txt"

echo "== N/N accepts matched live terminals one to one =="
jq -n '{
  agents: [
    {address:"t1",cwd:"/wt",name:"claude",
     labels:{"herdr.space":"spA","herdr.tab":"tbA"},
     argv:["claude","--resume","r1"],resume_id:"r1",mode:"tui",source:"hc"},
    {address:"t2",cwd:"/wt/grok",name:"grok",
     labels:{"herdr.space":"spB","herdr.tab":"tbB"},
     argv:["grok","fix it"],resume_id:null,mode:"tui",source:"hc"},
    {address:"t3",cwd:"/repo",name:null,
     labels:{"herdr.space":"spR"},
     argv:["bash"],resume_id:null,mode:"shell",source:"hc_shell"}
  ]
}' >"$FIX/accept-snap.json"
jq -nc \
  --argjson t1 "$(hc_get_body n1 /wt '["claude","--resume","r1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' | jq '.name="claude"')" \
  --argjson t2 "$(hc_get_body n2 /wt/grok '["grok","--continue"]' '{"herdr.space":"spB","herdr.tab":"tbB"}' | jq '.name="grok"')" \
  --argjson t3 "$(hc_get_body n3 /repo '["bash"]' '{"herdr.space":"spR"}')" \
  '{n1:$t1,n2:$t2,n3:$t3}' >"$FIX/accept-live.json"
verify_nn_run "$FIX/accept-snap.json" "$FIX/accept-live.json" "$FIX/verify-nn-accept.json" "$FIX/accept.rc"
golden_check_rc "N/N accepts resume-id, launched --continue and shell rows (exit 0)" \
  "$GOLDENS/verify-nn-accept.json" "$FIX/verify-nn-accept.json" 0 "$(cat "$FIX/accept.rc")"

echo "== N/N rejects a mismatch with the missing-row output =="
jq -n '{
  agents: [
    {address:"t1",cwd:"/wt",name:"claude",
     labels:{"herdr.space":"spA","herdr.tab":"tbA"},
     argv:["claude","--resume","r1"],resume_id:"r1",mode:"tui",source:"hc"},
    {address:"t2",cwd:"/wt/grok",name:"grok",
     labels:{"herdr.space":"spB","herdr.tab":"tbB"},
     argv:["grok","fix it"],resume_id:null,mode:"tui",source:"hc"}
  ]
}' >"$FIX/reject-snap.json"
jq -nc \
  --argjson t1 "$(hc_get_body n1 /wt '["claude","--resume","r1"]' '{"herdr.space":"spA","herdr.tab":"tbA"}' | jq '.name="claude"')" \
  '{n1:$t1}' >"$FIX/reject-live.json"
verify_nn_run "$FIX/reject-snap.json" "$FIX/reject-live.json" "$FIX/verify-nn-reject.json" "$FIX/reject.rc"
golden_check_rc "N/N rejects the unmatched row (exit 1)" \
  "$GOLDENS/verify-nn-reject.json" "$FIX/verify-nn-reject.json" 1 "$(cat "$FIX/reject.rc")"
pm_rc=0
env -u UPGRADE_REVIVE_ERRORS -u UPGRADE_LAYOUT_ERRORS \
  python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade \
  <"$FIX/verify-nn-reject.json.raw" >"$FIX/print-missing.txt" || pm_rc=$?
golden_check_rc "N/N reject prints the missing row (exit 0)" \
  "$GOLDENS/print-missing.txt" "$FIX/print-missing.txt" 0 "$pm_rc"

echo "== one live terminal backs at most one snapshot row =="
jq -n '{
  agents: [
    {address:"t1",cwd:"/wt",name:"grok",
     labels:{"herdr.space":"spOne","herdr.tab":"tbOne"},
     argv:["grok","fix it"],resume_id:null,mode:"tui",source:"hc"},
    {address:"t2",cwd:"/wt",name:"grok",
     labels:{"herdr.space":"spOne","herdr.tab":"tbOne"},
     argv:["grok","fix it"],resume_id:null,mode:"tui",source:"hc"}
  ]
}' >"$FIX/one-to-one-snap.json"
jq -nc \
  --argjson t1 "$(hc_get_body n1 /wt '["grok","--continue"]' '{"herdr.space":"spOne","herdr.tab":"tbOne"}' | jq '.name="grok"')" \
  '{n1:$t1}' >"$FIX/one-to-one-live.json"
verify_nn_run "$FIX/one-to-one-snap.json" "$FIX/one-to-one-live.json" \
  "$FIX/one-to-one.json" "$FIX/one-to-one.rc"
golden_check_rc "one-to-one: N/N leaves the second identical row missing (exit 1)" \
  "$GOLDENS/one-to-one.json" "$FIX/one-to-one.json" 1 "$(cat "$FIX/one-to-one.rc")"
oto_rc=0
UPGRADE_LIVE_GETS_FILE="$FIX/one-to-one-live.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
  <"$FIX/one-to-one-snap.json" >"$FIX/one-to-one-revive.raw" || oto_rc=$?
jq -S '[.agents[] | {address: .address, live_address: (.live_address // null)}]' \
  "$FIX/one-to-one-revive.raw" >"$FIX/one-to-one-revive.json"
golden_check_rc "one-to-one: revive assign-labels marks only the first row matched (exit 0)" \
  "$GOLDENS/one-to-one-revive.json" "$FIX/one-to-one-revive.json" 0 "$oto_rc"

echo "== claim order: more Herdr labels win over exact argv, in both row orders =="
: >"$FIX/claim-entries.jsonl"
pair_specs=(
  'both-vs-none|{"herdr.space":"spPlain","herdr.tab":"tbPlain"}|{}'
  'one-vs-none|{"herdr.space":"spPlain"}|{}'
  'two-vs-one|{"herdr.space":"spPlain","herdr.tab":"tbPlain"}|{"herdr.space":"spPlain"}'
)
for spec in "${pair_specs[@]}"; do
  IFS='|' read -r scenario plain_labels cont_labels <<<"$spec"
  live="$(hc_pair_live_gets only-c "$plain_labels")"
  for order in plain-first continue-first; do
    rows="$(hc_pair_rows "$order" "$plain_labels" "$cont_labels")"
    if revive_live_addresses "$rows" "$live" "$FIX/claim-revive.json"; then
      record_entry "$FIX/claim-entries.jsonl" revive "$scenario" "$order" "$FIX/claim-revive.json"
    else
      bad "claim order revive helper failed: $scenario $order"
    fi
    if watcher_plan_projection "$rows" "$live" "$FIX/claim-watcher.json"; then
      record_entry "$FIX/claim-entries.jsonl" watcher "$scenario" "$order" "$FIX/claim-watcher.json"
    else
      bad "claim order watcher helper failed: $scenario $order"
    fi
  done
done
jq -s -S 'reduce .[] as $e ({}; .[$e.kind][$e.scenario][$e.order] = $e.value)' \
  "$FIX/claim-entries.jsonl" >"$FIX/claim-order.json"
golden_check "claim order: revive and watcher pick the labelled plain row, both orders" \
  "$GOLDENS/claim-order.json" "$FIX/claim-order.json"

echo "== claim order: resume id vs Herdr label count =="
# A live terminal carrying a resume id is matched by a resume-id row by that id;
# a non-resume row can only match its snapshot/launched argv, and an argv
# carrying the id would give it a resume id too. So the resume-vs-labelled pair
# is not contested (observed outcome: the resume row claims c and the labelled
# row stays unmatched), while two rows sharing the same resume id do compete
# and the row with more Herdr labels claims c first, in both row orders.
: >"$FIX/resume-claim-entries.jsonl"
claim_labels='{"herdr.space":"spLabel","herdr.tab":"tbLabel"}'
resume_live="$(jq -nc --argjson c "$(hc_get_body c /wt '["claude","--resume","rid"]' "$claim_labels")" '{c:$c}')"
claim_row() { # <address> <labels-json> <argv-json> [session-id]
  if [ "$#" -ge 4 ]; then
    jq -nc --arg a "$1" --argjson l "$2" --argjson v "$3" --arg s "$4" \
      '{address:$a,agent:"claude",cwd:"/wt",argv:$v,labels:$l,session_id:$s}'
  else
    jq -nc --arg a "$1" --argjson l "$2" --argjson v "$3" \
      '{address:$a,agent:"claude",cwd:"/wt",argv:$v,labels:$l}'
  fi
}
record_resume_scenario() { # <scenario> <low-row> <more-row>
  local scenario="$1" low="$2" more="$3" rows order
  for order in low-first more-first; do
    if [ "$order" = low-first ]; then
      rows="$(jq -nc --argjson a "$low" --argjson b "$more" '[$a,$b]')"
    else
      rows="$(jq -nc --argjson a "$low" --argjson b "$more" '[$b,$a]')"
    fi
    if revive_live_addresses "$rows" "$resume_live" "$FIX/resume-claim-revive.json"; then
      record_entry "$FIX/resume-claim-entries.jsonl" revive "$scenario" "$order" "$FIX/resume-claim-revive.json"
    else
      bad "resume claim order revive helper failed: $scenario $order"
    fi
    if watcher_plan_projection "$rows" "$resume_live" "$FIX/resume-claim-watcher.json"; then
      record_entry "$FIX/resume-claim-entries.jsonl" watcher "$scenario" "$order" "$FIX/resume-claim-watcher.json"
    else
      bad "resume claim order watcher helper failed: $scenario $order"
    fi
  done
}
resume_zero="$(claim_row a1 '{}' '["claude","--resume","rid"]' rid)"
resume_one="$(claim_row a1 '{"herdr.space":"spLabel"}' '["claude","--resume","rid"]' rid)"
resume_two="$(claim_row a2 "$claim_labels" '["claude","--resume","rid"]' rid)"
labelled="$(claim_row a2 "$claim_labels" '["claude","fix it"]')"
record_resume_scenario resume-vs-labelled "$resume_zero" "$labelled"
record_resume_scenario resume-zero-vs-two "$resume_zero" "$resume_two"
record_resume_scenario resume-one-vs-two "$resume_one" "$resume_two"
jq -s -S 'reduce .[] as $e ({}; .[$e.kind][$e.scenario][$e.order] = $e.value)' \
  "$FIX/resume-claim-entries.jsonl" >"$FIX/resume-claim-order.json"
golden_check "claim order: resume id vs Herdr label count, both row orders" \
  "$GOLDENS/resume-claim-order.json" "$FIX/resume-claim-order.json"

echo "== exact snapshot argv wins the tie over the launched form in both live orders =="
: >"$FIX/tie-entries.jsonl"
for live_order in pc cp; do
  rows="$(hc_pair_rows plain-first)"
  row="$(jq -c '.[0]' <<<"$rows")"
  rows_one="$(jq -nc --argjson r "$row" '[$r]')"
  live="$(hc_pair_live_gets "$live_order")"
  if revive_live_addresses "$rows_one" "$live" "$FIX/tie-revive.json"; then
    jq -nc --arg kind revive --arg key "$live_order" --slurpfile v "$FIX/tie-revive.json" \
      '{kind: $kind, key: $key, value: $v[0]}' >>"$FIX/tie-entries.jsonl"
  else
    bad "exact-argv revive helper failed: $live_order"
  fi
  if watcher_plan_projection "$rows_one" "$live" "$FIX/tie-watcher.json"; then
    jq -nc --arg kind watcher --arg key "$live_order" --slurpfile v "$FIX/tie-watcher.json" \
      '{kind: $kind, key: $key, value: $v[0]}' >>"$FIX/tie-entries.jsonl"
  else
    bad "exact-argv watcher helper failed: $live_order"
  fi
done
jq -s -S 'reduce .[] as $e ({}; .[$e.kind][$e.key] = $e.value)' \
  "$FIX/tie-entries.jsonl" >"$FIX/exact-argv-tiebreak.json"
golden_check "exact snapshot argv beats the launched form in both live orders" \
  "$GOLDENS/exact-argv-tiebreak.json" "$FIX/exact-argv-tiebreak.json"

echo "== resume id forms match across snapshot and live forms =="
forms_labels='{"herdr.space":"sp1","herdr.tab":"tb1"}'
snap_build \
  s1 "$(hc_get_body s1 /wt '["claude","--resume","id1"]' "$forms_labels")" \
  s2 "$(hc_get_body s2 /wt '["claude","--resume=id2"]' "$forms_labels")" \
  s3 "$(hc_get_body s3 /wt '["claude","--session-id","id3"]' "$forms_labels")" \
  >"$FIX/resume-forms-snap.json"
jq -nc \
  --argjson t1 "$(hc_get_body t1 /wt '["claude","--resume=id1"]' "$forms_labels")" \
  --argjson t2 "$(hc_get_body t2 /wt '["claude","--session-id","id2"]' "$forms_labels")" \
  --argjson t3 "$(hc_get_body t3 /wt '["claude","--resume","id3"]' "$forms_labels")" \
  '{t1:$t1,t2:$t2,t3:$t3}' >"$FIX/resume-forms-live.json"
verify_nn_run "$FIX/resume-forms-snap.json" "$FIX/resume-forms-live.json" \
  "$FIX/resume-forms-verify.json" "$FIX/resume-forms-verify.rc"
map_rc=0
UPGRADE_LIVE_GETS_FILE="$FIX/resume-forms-live.json" UPGRADE_ACKED_PRINT=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" layout-map \
  <"$FIX/resume-forms-snap.json" >"$FIX/resume-forms-map.raw" || map_rc=$?
revive_forms_rc=0
env -u UPGRADE_LAYOUT_FILE -u UPGRADE_REVIVE_ERRORS \
  UPGRADE_LIVE_GETS_FILE="$FIX/resume-forms-live.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
  <"$FIX/resume-forms-snap.json" >"$FIX/resume-forms-revive.raw" || revive_forms_rc=$?
jq -S '[.agents[] | {address: .address, live_address: (.live_address // null)}]' \
  "$FIX/resume-forms-revive.raw" >"$FIX/resume-forms-revive.json"
jq -S -n --slurpfile verify "$FIX/resume-forms-verify.json" \
  --slurpfile map "$FIX/resume-forms-map.raw" \
  --slurpfile revive "$FIX/resume-forms-revive.json" \
  '{verify_nn: $verify[0], map: $map[0], revive: $revive[0]}' >"$FIX/resume-id-forms.json"
forms_rc=0
[ "$(cat "$FIX/resume-forms-verify.rc")" -eq 0 ] && [ "$map_rc" -eq 0 ] \
  && [ "$revive_forms_rc" -eq 0 ] || forms_rc=1
golden_check_rc "resume id forms: --resume id, --resume=id and --session-id id match" \
  "$GOLDENS/resume-id-forms.json" "$FIX/resume-id-forms.json" 0 "$forms_rc"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
