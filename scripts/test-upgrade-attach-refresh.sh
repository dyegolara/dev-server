#!/usr/bin/env bash
# test-upgrade-attach-refresh.sh - the attach phase refreshes its live list
# incrementally (one hc ls, hc gets only for new or wanted addresses), syncs
# its plan from that list, adopts without a second refresh, and keeps strict
# failure behavior (spec #45, ticket #115).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/golden-test-helpers.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-docker.sh"
FIX="$(mktemp -d /tmp/test-attach-refresh.XXXXXX)"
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
mkdir -p "$BIN" "$SLEEP_BIN" "$HC_FIX/get" "$FIX/vol"
write_fake_sudo "$BIN/sudo"
write_fake_sleep "$SLEEP_BIN/sleep" "$FIX/sleep.log"
write_fake_docker "$BIN/docker" "$FIX" \
  log="$FIX/docker.log" top="$FIX/top.txt" started_at=2020-01-01T00:00:00Z

reset_fixtures() {
  rm -rf "$HC_FIX" "$FIX/vol" "$FIX/sleep.log" "$FIX/docker.log" "$FIX/top.txt" \
    "$FIX/injected" "$FIX/snap.json" "$FIX/errors.jsonl" "$BIN/hc.impl"
  mkdir -p "$HC_FIX/get" "$FIX/vol"
  write_fake_hc_resume_fixtures "$BIN/hc" "$HC_FIX"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/top.txt"
  : >"$FIX/sleep.log"
  : >"$FIX/docker.log"
}

# add_live_term <address> <name|-> <cwd> <argv-json> [labels-json]: writes the
# hc get body and appends the address to ls.json.
add_live_term() {
  local addr="$1" name="$2" cwd="$3" argv="$4" labels="${5:-}"
  [ -n "$labels" ] || labels='{"herdr.space":"spA","herdr.tab":"tb1"}'
  jq -nc --arg a "$addr" --arg n "$name" --arg c "$cwd" \
    --argjson v "$argv" --argjson l "$labels" '
    ($v[0] | split("/") | last) as $prog |
    {address:$a, cwd:$c, name:(if $n == "-" or $n == "" then null else $n end),
     labels:$l, status:{state:"idle"},
     foreground:{name:$prog, cwd:$c, argv:$v}}' >"$HC_FIX/get/$addr.json"
  if [ -f "$HC_FIX/ls.json" ]; then
    jq --arg a "$addr" '.terminals += [{address:$a}]' "$HC_FIX/ls.json" \
      >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
  else
    jq -n --arg a "$addr" '{terminals:[{address:$a}]}' >"$HC_FIX/ls.json"
  fi
}

# run_attach <snapshot-file> <errors-file>: the attach phase alone, as
# upgrade-instance.sh calls it.
run_attach() {
  local snap="$1" errors="$2"
  (
    export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib" UPGRADE_HC_OUTLIVE_FLAG=0
    export UPGRADE_HC_SETTLE_SEC=0
    export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
    export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
    export HC_RESUME_CORE_RUNNING=1
    export PATH="$SLEEP_BIN:$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/agent-upgrade.sh"
    upgrade_revive_attach_agents dev-box dev "$snap" "$errors"
  )
}

echo "== attach refresh stays constant per attach row with 200 live terminals =="
reset_fixtures
LIVE=200
ATTACH=4
python3 - "$HC_FIX" "$FIX/snap.json" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
snap = pathlib.Path(sys.argv[2])
terms = []
agents = []
for i in range(1, 201):
    addr = f"s{i}"
    terms.append({"address": addr})
    (root / "get" / f"{addr}.json").write_text(json.dumps({
        "address": addr, "cwd": "/config/bulk", "name": None,
        "labels": {"herdr.space": "spBulk"}, "status": {"state": "idle"},
        "foreground": {"name": "bash", "cwd": "/config/bulk", "argv": ["bash"]},
    }))
    agents.append({
        "address": addr, "cwd": "/config/bulk", "name": None,
        "labels": {"herdr.space": "spBulk"}, "argv": ["bash"],
        "mode": "shell", "source": "hc_shell", "agent": "shell",
        "resume_id": None,
    })
(root / "ls.json").write_text(json.dumps({"terminals": terms}))
agents.append({
    "address": "t26", "cwd": "/config/wt", "name": "claude",
    "labels": {"herdr.space": "spA", "herdr.tab": "tb26"},
    "argv": ["claude", "--resume", "s1"], "mode": "tui", "source": "hc",
    "agent": "claude", "resume_id": "s1",
})
prev = "t26"
for i in range(1, 5):
    addr = f"t{26 + i}"
    agents.append({
        "address": addr, "cwd": "/config/wt", "name": f"att{i}",
        "labels": {"herdr.space": "spA", "herdr.tab": f"tb{26 + i}",
                   "title": f"attach-{i}"},
        "argv": ["hc", "attach", prev], "mode": "other", "source": "hc",
        "resume_id": None,
    })
    prev = addr
snap.write_text(json.dumps({"agents": agents}))
PY
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tb26"}'
rc=0
out="$(run_attach "$FIX/snap.json" "$FIX/errors.jsonl" 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
gets="$(grep -c '^get ' "$HC_FIX/calls.log" || true)"
lss="$(grep -c '^ls ' "$HC_FIX/calls.log" || true)"
docker_calls="$(grep -c . "$FIX/docker.log" || true)"
max_gets=$((2 * LIVE + 3 * ATTACH + 10))
max_ls=$((ATTACH + 3))
max_docker=$((6 * LIVE + 30 * ATTACH + 50))
[ "$rc" -eq 0 ] && [ "$runs" -eq "$ATTACH" ] && [ ! -s "$FIX/errors.jsonl" ] \
  && [ "$gets" -le "$max_gets" ] && [ "$lss" -le "$max_ls" ] \
  && [ "$docker_calls" -le "$max_docker" ] \
  && ok "attach refresh cost: runs=$runs gets=$gets/$max_gets ls=$lss/$max_ls docker=$docker_calls/$max_docker" \
  || bad "attach refresh cost rc=$rc runs=$runs gets=$gets/$max_gets ls=$lss/$max_ls docker=$docker_calls/$max_docker errs=$(cat "$FIX/errors.jsonl" 2>/dev/null) out=$out"

echo "== attach refresh adopts a newly live terminal, restores labels and does not refresh twice =="
reset_fixtures
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tb26"}'
python3 - "$FIX/snap.json" <<'PY'
import json, sys
rows = [
    {"address": "t26", "cwd": "/config/wt", "name": "claude",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb26"},
     "argv": ["claude", "--resume", "s1"], "mode": "tui", "source": "hc",
     "agent": "claude", "resume_id": "s1"},
    {"address": "t27", "cwd": "/config/wt", "name": "att1",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb27", "title": "attach-1"},
     "argv": ["hc", "attach", "t26"], "mode": "other", "source": "hc",
     "resume_id": None},
    {"address": "t28", "cwd": "/config/wt", "name": "att2",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb28", "title": "keep title"},
     "argv": ["hc", "attach", "t26"], "mode": "other", "source": "hc",
     "resume_id": None},
]
with open(sys.argv[1], "w") as f:
    json.dump({"agents": rows}, f)
PY
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/injected" ]; then
  case " \$* " in
    *" -- hc attach t26 "*|*" -- hc attach t26")
      out="\$("$BIN/hc.impl" "\$@")"; rc=\$?
      if [ \$rc -eq 0 ]; then
        : >"$FIX/injected"
        jq -nc '{address:"t90",cwd:"/config/wt",name:"att2",
          labels:{"herdr.space":"spA","herdr.tab":"tb28"},
          foreground:{name:"hc",cwd:"/config/wt",argv:["hc","attach","t26"]}}' \
          >"$HC_FIX/get/t90.json"
        jq --arg a t90 '.terminals += [{address:\$a}]' "$HC_FIX/ls.json" \
          >"$HC_FIX/ls.json.tmp" && mv "$HC_FIX/ls.json.tmp" "$HC_FIX/ls.json"
      fi
      printf '%s\n' "\$out"
      exit \$rc ;;
  esac
fi
exec "$BIN/hc.impl" "\$@"
EOF
chmod +x "$BIN/hc"
rc=0
out="$(run_attach "$FIX/snap.json" "$FIX/errors.jsonl" 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
lss="$(grep -c '^ls ' "$HC_FIX/calls.log" || true)"
labels="$(jq -c '.labels' "$HC_FIX/get/t90.json" 2>/dev/null)"
live_n="$(jq '.terminals | length' "$HC_FIX/ls.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$lss" -le 4 ] && [ "$live_n" -eq 3 ] \
  && [ ! -s "$FIX/errors.jsonl" ] \
  && jq -e '.labels["title"]=="keep title" and .labels["herdr.space"]=="spA" and .labels["herdr.tab"]=="tb28"' \
    "$HC_FIX/get/t90.json" >/dev/null 2>&1 \
  && ok "attach refresh adopts newly live terminal, restores labels, one launch, ls=$lss" \
  || bad "attach refresh adopt rc=$rc runs=$runs ls=$lss live=$live_n labels=$labels errs=$(cat "$FIX/errors.jsonl" 2>/dev/null) out=$out"

echo "== failed incremental attach refresh keeps the plan unsynced and records live_refresh =="
reset_fixtures
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tb26"}'
python3 - "$FIX/snap.json" <<'PY'
import json, sys
rows = [
    {"address": "t26", "cwd": "/config/wt", "name": "claude",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb26"},
     "argv": ["claude", "--resume", "s1"], "mode": "tui", "source": "hc",
     "agent": "claude", "resume_id": "s1"},
    {"address": "t27", "cwd": "/config/wt", "name": "att1",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb27"},
     "argv": ["hc", "attach", "t26"], "mode": "other", "source": "hc",
     "resume_id": None},
    {"address": "t28", "cwd": "/config/wt", "name": "att2",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb28"},
     "argv": ["hc", "attach", "t27"], "mode": "other", "source": "hc",
     "resume_id": None},
]
with open(sys.argv[1], "w") as f:
    json.dump({"agents": rows}, f)
PY
printf '0 1 hc attach t26' >"$HC_FIX/ls_fails_after_run"
rc=0
out="$(run_attach "$FIX/snap.json" "$FIX/errors.jsonl" 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
err_line="$(cat "$FIX/errors.jsonl" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] \
  && [ "$(jq -c '[.address,.kind,.error]' "$FIX/errors.jsonl" 2>/dev/null)" = '["t28","live_refresh","live-list refresh failed: hc ls failed"]' ] \
  && [ "$(grep -c 'dev-box: attach live-list refresh failed: hc ls failed' <<<"$out")" -eq 1 ] \
  && ok "failed incremental refresh keeps plan unsynced and records the strict reason" \
  || bad "incremental refresh failure rc=$rc runs=$runs errs=$err_line out=$out"

echo "== core down during incremental attach refresh stays silent and syncs nothing =="
reset_fixtures
add_live_term t26 claude /config/wt '["claude","--resume","s1"]' \
  '{"herdr.space":"spA","herdr.tab":"tb26"}'
python3 - "$FIX/snap.json" <<'PY'
import json, sys
rows = [
    {"address": "t26", "cwd": "/config/wt", "name": "claude",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb26"},
     "argv": ["claude", "--resume", "s1"], "mode": "tui", "source": "hc",
     "agent": "claude", "resume_id": "s1"},
    {"address": "t27", "cwd": "/config/wt", "name": "att1",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb27"},
     "argv": ["hc", "attach", "t26"], "mode": "other", "source": "hc",
     "resume_id": None},
    {"address": "t28", "cwd": "/config/wt", "name": "att2",
     "labels": {"herdr.space": "spA", "herdr.tab": "tb28"},
     "argv": ["hc", "attach", "t27"], "mode": "other", "source": "hc",
     "resume_id": None},
]
with open(sys.argv[1], "w") as f:
    json.dump({"agents": rows}, f)
PY
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ ! -f "$FIX/downed" ]; then
  out="\$("$BIN/hc.impl" "\$@")"; rc=\$?
  if [ \$rc -eq 0 ]; then
    : >"$FIX/downed"
    : >"$FIX/core_down"
  fi
  printf '%s\n' "\$out"
  exit \$rc
fi
exec "$BIN/hc.impl" "\$@"
EOF
chmod +x "$BIN/hc"
mv "$BIN/docker" "$BIN/docker.impl"
cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
if [ -f "$FIX/core_down" ] && [ "\${1:-}" = exec ]; then
  case " \$* " in
    *" hc_resume_core_running "*) exit 1 ;;
  esac
fi
exec "$BIN/docker.impl" "\$@"
EOF
chmod +x "$BIN/docker"
rc=0
out="$(run_attach "$FIX/snap.json" "$FIX/errors.jsonl" 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$HC_FIX/calls.log" || true)"
gets="$(grep -c '^get ' "$HC_FIX/calls.log" || true)"
lss="$(grep -c '^ls ' "$HC_FIX/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$lss" -eq 2 ] && [ "$gets" -eq 1 ] \
  && [ ! -s "$FIX/errors.jsonl" ] \
  && ! grep -q 'live-list refresh failed' <<<"$out" \
  && ok "core down during incremental refresh is silent and syncs nothing" \
  || bad "core down incremental rc=$rc runs=$runs ls=$lss gets=$gets errs=$(cat "$FIX/errors.jsonl" 2>/dev/null) out=$out"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
