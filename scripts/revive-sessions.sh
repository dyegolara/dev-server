#!/usr/bin/env bash
# revive-sessions.sh <container> <linux-user> <live-sessions.csv> [backup-dir]
# Restores hc terminals from <backup-dir>/agents.json with the upgrade revive
# rules and reconnects Kepler sessions from the CSV.
# upgrade-instance.sh sets REVIVE_SESSIONS_SKIP_HC=1 because it revived hc rows itself.
set -uo pipefail
C="$1"; U="$2"; CSV="$3"; BK="${4:-}"
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$DIR/lib/agent-upgrade.sh"

revive_hc_from_snapshot() {
  local c="$1" u="$2" bk="$3"
  local work snap live errors git_map nn_ok=1 nn_out acked_print=0 outlive main space run_rc run_out label_failed=0 repo_claimed
  work="$(mktemp -d)"
  snap="$work/agents.json"
  live="$work/live-gets.json"
  errors="$work/revive-errors.jsonl"
  cp "$bk/agents.json" "$snap"
  [ ! -f "$bk/herdr-layout.json" ] || cp "$bk/herdr-layout.json" "$work/herdr-layout.json"
  if ! upgrade_wait_boot "$c" "$u"; then
    echo "hc revive skipped: hc core still down after boot wait (only the settings API background refresh may start the core; ADR-0022)" >&2
    rm -rf "$work"
    return 1
  fi
  # Let the boot-time resume watcher tick before the first live list.
  sleep "${DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC:-45}"
  git_map="$(upgrade_git_worktree_map "$c" "$u" "$(cat "$snap")")"
  export UPGRADE_GIT_MAP="$git_map"
  upgrade_write_live_gets "$c" "$u" "$live"
  if ! UPGRADE_LIVE_GETS_FILE="$live" UPGRADE_LAYOUT_FILE="$work/herdr-layout.json" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" assign-labels <"$snap" >"$snap.new"; then
    echo "revive error: assign-labels failed" >&2
    rm -rf "$work"
    return 1
  fi
  mv "$snap.new" "$snap"
  : >"$errors"
  upgrade_revive_hc_agents "$c" "$u" "$snap" "$errors" repo-space
  outlive=""
  [ "$(upgrade_hc_outlive_flag "$c" "$u")" = 1 ] && outlive="--outlive-parent"
  upgrade_write_live_gets "$c" "$u" "$live"
  repo_claimed="$work/repo-space-claimed"
  : >"$repo_claimed"
  while IFS=$'\t' read -r main space; do
    [ -n "$main" ] || continue
    upgrade_hc_core_running "$c" "$u" || continue
    if ! upgrade_upgrade_hold_check; then break; fi
    if _upgrade_repo_space_prelaunch "$c" "$u" "$live" "$repo_claimed" "$main" "$space"; then
      continue
    fi
    if ! upgrade_upgrade_hold_check; then break; fi
    run_rc=0
    # shellcheck disable=SC2086
    run_out="$(_upgrade_docker exec -u "$u" -e HOME=/config -w "$main" "$c" \
      hc run --bg $outlive --label "herdr.space=$space" --cwd "$main" -- bash 2>&1)" || run_rc=$?
    if [ "$run_rc" -ne 0 ]; then
      echo "repo space $main: hc run failed: $(UPGRADE_HC_OUTPUT="$run_out" UPGRADE_HC_RC="$run_rc" \
        python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" run-error-text)" >&2
    fi
  done < <(UPGRADE_LIVE_GETS_FILE="$live" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" repo-spaces <"$snap")
  upgrade_revive_hc_agents "$c" "$u" "$snap" "$errors" rest
  upgrade_revive_attach_agents "$c" "$u" "$snap" "$errors"
  [ "${DEVSERVER_ACK_UNREVIVABLE:-}" = "$c" ] && acked_print=1
  upgrade_write_live_gets "$c" "$u" "$live"
  nn_out="$(UPGRADE_LIVE_GETS_FILE="$live" UPGRADE_ACKED_PRINT="$acked_print" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-nn <"$snap")" || nn_ok=0
  upgrade_write_herdr_layout "$c" "$u" "$work" "$snap" "$live" "$acked_print" || true
  upgrade_write_label_errors "$work" "$snap" "$live" "$acked_print"
  if [ "$nn_ok" -eq 0 ] || [ -s "$work/layout-errors.txt" ] || [ -s "$work/label-errors.txt" ]; then
    printf '%s' "$nn_out" | UPGRADE_REVIVE_ERRORS="$errors" UPGRADE_LAYOUT_ERRORS="$work/layout-errors.txt" \
      UPGRADE_LABEL_ERRORS="$work/label-errors.txt" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" print-missing upgrade || true
  fi
  [ ! -s "$work/label-errors.txt" ] || label_failed=1
  rm -rf "$work"
  if [ "$nn_ok" -ne 1 ]; then
    return 1
  fi
  [ "$label_failed" -eq 0 ] || return "$UPGRADE_RC_HERDR_LAYOUT"
  return 0
}

hc_rc=0
if [ "${REVIVE_SESSIONS_SKIP_HC:-0}" != 1 ] && [ -n "$BK" ]; then
  if [ ! -f "$BK/agents.json" ]; then
    echo "hc revive skipped: no agents.json in $BK; hc terminals are not restored" >&2
    hc_rc=1
  elif ! hc_rows="$(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" has-revivable \
    <"$BK/agents.json" 2>/dev/null)"; then
    echo "hc revive skipped: invalid agents.json in $BK; hc terminals are not restored" >&2
    hc_rc=1
  elif [ "$hc_rows" = yes ]; then
    revive_hc_from_snapshot "$C" "$U" "$BK" || hc_rc=$?
  fi
fi
IDS="$(_upgrade_sudo tail -n +2 "$CSV" 2>/dev/null | cut -d, -f1 | tr '\n' ' ')"
[ -n "$IDS" ] || {
  echo "revived 0/0"
  [ "$hc_rc" -eq 0 ] || exit "$hc_rc"
  exit 0
}

if ! _upgrade_docker exec "$C" pgrep -f 'kepler-server/server/index.js' >/dev/null 2>&1; then
  if upgrade_upgrade_hold_check; then
    # Read the root-only session env inside the container, build the clean
    # session environment, and exec the server as the dev user (ADR-0021).
    _upgrade_docker exec -d -w /config "$C" bash -c '
set -euo pipefail
. /usr/local/lib/dev-server/session-env.sh
. /usr/local/lib/dev-server/postgres.sh
. /usr/local/lib/dev-server/dev-env-hc-refresh.sh
dev_env_hc_refresh_identity
launch="exec /config/.kepler-server/bin/node /config/.kepler-server/server/index.js --host 127.0.0.1 --port 0 --data-dir /config/.kepler-server/data --adopt-login-path > /config/.kepler-server/data/manual-start.log 2>&1"
env_prefix=()
if [ -r "$SESSION_ENV_FILE" ]; then
  env_prefix=(env -i)
  dev_env_hc_refresh_env_pairs env_prefix
else
  while IFS= read -r name; do
    case "$name" in DEVSERVER_*) unset "$name" ;; esac
  done < <(compgen -e)
fi
postgres_exec_as DEV_ENV_HC_REFRESH_IDENTITY "${env_prefix[@]}" sh -c "$launch"
' 2>/dev/null || true
    sleep 15
  fi
fi

_out="${TMPDIR:-/tmp}/revive-$C.json"
for id in $IDS; do
  if ! upgrade_upgrade_hold_check; then break; fi
  _upgrade_docker exec -u "$U" -e HOME=/config "$C" sh -c '
P=$(cat /config/.kepler-server/data/server.port); T=$(cat /config/.kepler-server/data/server.token)
code=$(curl -s -m 150 -o /dev/null -w "%{http_code}" -X POST -H "Authorization: Bearer $T" \
  -H content-type:application/json -d "{\"sessionId\":\"$1\"}" http://127.0.0.1:$P/agent/reconnect)
echo "reconnect $1 -> $code" >&2
' _ "$id" >/dev/null 2>&1 || true
done
_upgrade_docker exec -u "$U" -e HOME=/config "$C" sh -c '
sleep 30
P=$(cat /config/.kepler-server/data/server.port); T=$(cat /config/.kepler-server/data/server.token)
curl -s -H "Authorization: Bearer $T" http://127.0.0.1:$P/agent/sessions' > "$_out" 2>/dev/null || true

# Both databases are read on the host: the image ships no sqlite3.
revive_report_kepler_model_diff() {
  local bk="$1" c="$2"
  local id id_sql="" Q vol live_db backup_lines live_lines
  for id in $IDS; do
    id_sql+="'$id',"
  done
  id_sql="${id_sql%,}"
  Q="select id, coalesce(json_extract(overrides,'\$.modelId'),'-') from session_metadata where id in ($id_sql) order by id;"
  if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "model diff not run: sqlite3 not found on the host"
    return 0
  fi
  if [ -z "$bk" ] || ! _upgrade_sudo test -f "$bk/app.db"; then
    echo "model diff not run: no backup app.db in ${bk:-the backup dir}"
    return 0
  fi
  vol="$(upgrade_volume_path "$c")"
  if [ -z "$vol" ]; then
    echo "model diff not run: no /config volume for $c"
    return 0
  fi
  live_db="$vol/.kepler-server/data/app.db"
  backup_lines="$(_upgrade_sudo sqlite3 -readonly "$bk/app.db" "$Q" 2>&1)"
  live_lines="$(_upgrade_sudo sqlite3 -readonly "$live_db" "$Q" 2>&1)"
  if [ -n "$backup_lines" ] && [ "$backup_lines" = "$live_lines" ]; then
    echo "models identical"
  else
    echo "MODEL DIFF:"
    diff <(printf '%s\n' "$backup_lines") <(printf '%s\n' "$live_lines")
  fi
}

revive_report_kepler_model_diff "$BK" "$C"

python3 - "$CSV" "$_out" <<'EOF'
import json, os, sys, subprocess

def read_ids(csv_path):
    out = subprocess.run(["tail", "-n", "+2", csv_path], capture_output=True, text=True).stdout
    return {l.split(",")[0] for l in out.splitlines() if l.strip()}

ids = read_ids(sys.argv[1])
try:
    sessions = json.load(open(sys.argv[2]))
    rows = {s["id"]: s for s in sessions}
except Exception:
    rows = {}
excluded = set()
approved_path = os.environ.get("UPGRADE_KEPLER_APPROVED_LOSSES_FILE", "")
if approved_path:
    try:
        with open(approved_path, encoding="utf-8") as f:
            excluded = {line.strip() for line in f if line.strip()}
    except OSError:
        excluded = set()
expected = ids - excluded
all_back = {i for i in ids if (rows.get(i, {}).get("process") or {}).get("pid")}
ok = len(expected & all_back)
result_path = os.environ.get("UPGRADE_KEPLER_RESULT_FILE", "")
if result_path:
    payload = {
        "all_back": sorted(all_back),
        "expected": sorted(expected),
        "missing": sorted(expected - all_back),
        "excluded": sorted(excluded),
        "excluded_back": sorted(excluded & all_back),
        "excluded_not_back": sorted(excluded - all_back),
    }
    try:
        with open(result_path, "w", encoding="utf-8") as f:
            json.dump(payload, f, sort_keys=True)
    except OSError:
        pass
print(f"revived {ok}/{len(expected)}")
EOF
kepler_rc=$?
[ "$hc_rc" -eq 0 ] || exit "$hc_rc"
exit "$kepler_rc"