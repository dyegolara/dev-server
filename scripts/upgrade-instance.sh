#!/usr/bin/env bash
# upgrade-instance.sh [--dry-run] [--approved-plan <file>] <env-file> <container> <linux-user>
set -uo pipefail

usage() { echo "usage: upgrade-instance.sh [--dry-run] [--approved-plan <file>] <env-file> <container> <linux-user>" >&2; exit 2; }
DRY=0
APPROVED_PLAN_SET=0
APPROVED_PLAN_FILE=""
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --approved-plan)
      APPROVED_PLAN_SET=1
      if [ "$#" -lt 2 ]; then
        echo "upgrade-instance.sh: --approved-plan needs a file" >&2
        exit 2
      fi
      APPROVED_PLAN_FILE="$2"; shift 2 ;;
    --approved-plan=*)
      APPROVED_PLAN_SET=1
      APPROVED_PLAN_FILE="${1#--approved-plan=}"; shift ;;
    -*) echo "upgrade-instance.sh: unknown flag: $1" >&2; usage ;;
    *) args+=("$1"); shift ;;
  esac
done
[ "${#args[@]}" -eq 3 ] || usage
[ "${SNAPSHOT_ONLY:-0}" = 1 ] && DRY=1
if [ "$APPROVED_PLAN_SET" = 1 ]; then
  if [ -z "$APPROVED_PLAN_FILE" ]; then
    echo "upgrade-instance.sh: --approved-plan needs a file" >&2
    exit 2
  fi
  if [ "$DRY" = 1 ]; then
    echo "upgrade-instance.sh: --approved-plan cannot be used with --dry-run or SNAPSHOT_ONLY=1" >&2
    exit 2
  fi
fi
unset DEVSERVER_APPROVED_PLAN

ENV="${args[0]}"; C="${args[1]}"; U="${args[2]}"
# Traps can run while the deploy command's log redirection is active.
exec 3>&1
REPO="${REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$DIR/lib/agent-upgrade.sh"
# shellcheck disable=SC1091
. "$DIR/lib/deploy-snapshot-guard.sh"
# shellcheck disable=SC1091
. "$DIR/deploy-lib.sh"
deploy_docker() { _upgrade_docker "$@"; }
STAMP="${UPGRADE_STAMP:-$(date +%Y%m%d-%H%M)}"
BK="$(upgrade_backup_base "$C" "$STAMP")"
UPGRADE_HOLD_OWNER="$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
[ -n "$UPGRADE_HOLD_OWNER" ] || UPGRADE_HOLD_OWNER="run-$$-$(date +%s)"
export UPGRADE_HOLD_OWNER

log() { upgrade_log "$C" "$@"; }

ssh_port_from_env_file() {
  local f="$1" line value
  [ -r "$f" ] || return 0
  line="$(grep -E '^[[:space:]]*(export[[:space:]]+)?DEVSERVER_PORT=' "$f" 2>/dev/null | tail -n 1 || true)"
  [ -n "$line" ] || return 0
  value="${line#*=}"
  value="${value%%#*}"
  value="$(printf '%s' "$value" | tr -d "[:space:]\"'")"
  case "$value" in
    ''|*[!0-9]*) return 0 ;;
  esac
  printf '%s' "$value"
}
SSH_PORT="$(ssh_port_from_env_file "$ENV")"

replay_deploy_log() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in plan:\ *) continue ;; esac
    log "$line"
  done <"$BK/deploy.log"
}

emit_deploy_plan() {
  local line
  line="$(grep '^plan: ' "$BK/deploy.log" 2>/dev/null | tail -n 1 || true)"
  [ -n "$line" ] && printf '%s\n' "$line"
  return 0
}

snapshot_failed() {
  log "snapshot failed: $1; no recreate"
  exit "$UPGRADE_RC_SNAPSHOT"
}

refuse_unless_acked() {
  if [ "${DEVSERVER_ACK_UNREVIVABLE:-}" != "$C" ]; then
    log "refusing recreate (set DEVSERVER_ACK_UNREVIVABLE=$C to acknowledge)"
    exit "$UPGRADE_RC_UNREVIVABLE"
  fi
}

DRY_WORK=""
PLAN_WORK=""
FINAL_PLAN_FILE=""
APPROVED_PLAN_WORK=""
APPROVED_PLAN_COPY=""
UPGRADE_HOLD_FILE=""
UPGRADE_HOLD_TRIED=0
DEPLOY_STARTED=0
CONTAINER_ID_BEFORE=""
HC_MACHINE_COMMANDS_PRINTED=0
release_upgrade_hold() {
  [ "${UPGRADE_HOLD_TRIED:-0}" = 1 ] || return 0
  local file="${UPGRADE_HOLD_FILE:-}"
  if [ -z "$file" ] && [ -n "${C:-}" ]; then
    file="$(upgrade_upgrade_hold_file "$C" 2>/dev/null || true)"
  fi
  upgrade_upgrade_hold_release_file "$file"
  UPGRADE_HOLD_FILE=""
  UPGRADE_HOLD_TRIED=0
}
cleanup_work() {
  release_upgrade_hold
  [ -n "${DRY_WORK:-}" ] && rm -rf "$DRY_WORK"
  [ -n "${PLAN_WORK:-}" ] && rm -rf "$PLAN_WORK"
  [ -n "${APPROVED_PLAN_WORK:-}" ] && rm -rf "$APPROVED_PLAN_WORK"
}
print_hc_machine_commands() {
  [ "$DEPLOY_STARTED" = 1 ] || return 0
  [ "$HC_MACHINE_COMMANDS_PRINTED" = 0 ] || return 0
  HC_MACHINE_COMMANDS_PRINTED=1
  [ -n "$CONTAINER_ID_BEFORE" ] || return 0
  local after port
  after="$(_upgrade_docker inspect -f '{{.Id}}' "$C" 2>/dev/null || true)"
  [ -n "$after" ] && [ "$after" != "$CONTAINER_ID_BEFORE" ] || return 0
  port="${SSH_PORT:-<port>}"
  log "hc core recreated; run these on the host with this entry in hc machine (not run by this script):" >&3
  printf 'hc machine rm <machine-name>\n' >&3
  printf 'hc machine add %s@<host>:%s --name <machine-name>\n' "$U" "$port" >&3
}
wait_for_watcher_after_hold_loss() {
  local c="$1" u="$2" snap="$3" live="$4" acked="$5"
  local max="${UPGRADE_HOLD_LOST_WAIT_SEC:-600}" waited=0 clean=0 step rc out
  local start now elapsed use_final=0 final_json="$PLAN_WORK/hold-wait-final.json"
  case "$max" in ''|*[!0-9]*) max=600 ;; esac
  if [ "${APPROVED_PLAN_SET:-0}" = 1 ] && [ -z "${final_count_error:-}" ] \
    && [ -r "${APPROVED_PLAN_COPY:-}" ] && [ -r "${FINAL_PLAN_FILE:-}" ]; then
    use_final=1
  fi
  start="$(date +%s)"
  while :; do
    upgrade_write_live_gets "$c" "$u" "$live"
    if [ "$use_final" = 1 ]; then
      rc=0
      UPGRADE_LIVE_GETS_FILE="$live" \
      UPGRADE_APPROVED_PLAN_FILE="$APPROVED_PLAN_COPY" \
      UPGRADE_FINAL_PLAN_FILE="$FINAL_PLAN_FILE" \
      UPGRADE_DOCKER_TOP_FILE="$BK/docker-top" \
      UPGRADE_KEPLER_CSV="$BK/live-sessions.csv" \
      UPGRADE_KEPLER_RESULT_FILE="$PLAN_WORK/kepler-revive-result.json" \
      UPGRADE_KEPLER_REVIVED_LINE="${kepler_revived_line:-}" \
        python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-final <"$snap" \
        >"$final_json" 2>/dev/null || rc=$?
      if [ "$rc" -le 1 ] \
        && python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1], encoding="utf-8")).get("nn_ok") else 1)' \
          "$final_json" 2>/dev/null; then
        clean=$((clean + 1))
      else
        clean=0
      fi
    else
      rc=0
      out="$(UPGRADE_LIVE_GETS_FILE="$live" UPGRADE_ACKED_PRINT="$acked" \
        python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-nn <"$snap" 2>/dev/null)" || rc=$?
      if [ "$rc" -eq 0 ]; then
        clean=$((clean + 1))
      else
        clean=0
      fi
    fi
    [ "$clean" -ge 2 ] && return 0
    now="$(date +%s)"
    elapsed=$((now - start))
    if [ "$waited" -ge "$max" ] || [ "$elapsed" -ge "$max" ]; then return 0; fi
    step=5
    [ $((waited + step)) -le "$max" ] || step=$((max - waited))
    [ $((elapsed + step)) -le "$max" ] || step=$((max - elapsed))
    [ "$step" -gt 0 ] || return 0
    sleep "$step"
    waited=$((waited + step))
  done
}

on_exit() {
  cleanup_work
  print_hc_machine_commands
}
on_signal() {
  cleanup_work
  exit "$1"
}
trap on_exit EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

# The approved plan is validated from its original file once, before the wait;
# later steps use the private copy.
if [ "$APPROVED_PLAN_SET" = 1 ]; then
  APPROVED_PLAN_WORK="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-approved-plan.XXXXXX")"
  APPROVED_PLAN_COPY="$APPROVED_PLAN_WORK/plan.json"
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_plan.py" validate "$APPROVED_PLAN_FILE" "$C" \
    >"$APPROVED_PLAN_COPY" 2>"$APPROVED_PLAN_WORK/validate.err"; then
    echo "upgrade-instance.sh: refused --approved-plan: $(tail -1 "$APPROVED_PLAN_WORK/validate.err")" >&2
    exit 2
  fi
  # With the flag, the approved plan is the only ack; the general ack is
  # ignored everywhere (ADR-0021 decision 11).
  unset DEVSERVER_ACK_UNREVIVABLE
fi

# run_dry_run: --dry-run and SNAPSHOT_ONLY=1. Runs the busy
# check once without waiting, builds the plan from the readable snapshot
# parts, prints it as the last line, and never writes in the container, the
# volume or images. Only SNAPSHOT_ONLY=1 keeps its backup directory.
run_dry_run() {
  local work bk keep=0 build_err json issues issue_count busy_count post_rc=0 exit_code=0 line
  local issues_file busy_file plan_file vol db
  work="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-dry-run.XXXXXX")"
  DRY_WORK="$work"
  export TMPDIR="$work/tmp"
  mkdir -p "$TMPDIR"
  if [ "${SNAPSHOT_ONLY:-0}" = 1 ]; then
    keep=1
    bk="$BK"
    if ! _upgrade_sudo mkdir -p "$bk" 2>/dev/null && ! mkdir -p "$bk"; then
      snapshot_failed "cannot create backup directory"
    fi
    _upgrade_sudo chown "$(id -u):$(id -g)" "$bk" 2>/dev/null || true
    rm -f "$bk/agents.json" "$bk/live-sessions.csv" "$bk/snapshot-warnings.txt" \
      "$bk/herdr-layout.json" 2>/dev/null || true
  else
    bk="$work/bk"
    mkdir -p "$bk"
  fi
  issues_file="$work/issues.json"
  busy_file="$work/busy.txt"
  plan_file="$work/plan.json"
  build_err="$work/build.err"
  if ! upgrade_build_snapshot_plan "$C" "$U" "$STAMP" "$bk" "$work" 2>"$build_err"; then
    snapshot_failed "$(tail -1 "$build_err")"
  fi
  json="$(cat "$work/agents.json")"
  if [ "$keep" = 1 ]; then
    vol="$(upgrade_volume_path "$C")" || snapshot_failed "docker inspect failed"
    db="$vol/.kepler-server/data/app.db"
    if [ -n "$vol" ] && _upgrade_sudo test -f "$db" 2>/dev/null; then
      if ! _upgrade_sudo sqlite3 -readonly "$db" ".backup $bk/app.db" 2>/dev/null; then
        snapshot_failed "Kepler app.db backup failed"
      fi
    fi
  fi
  if [ -f "$bk/snapshot-warnings.txt" ]; then
    while IFS= read -r w; do log "snapshot warning: $w"; done <"$bk/snapshot-warnings.txt"
  fi
  upgrade_print_snapshot_line "$bk" "$json" || snapshot_failed "cannot print the snapshot line"

  issues="$(cat "$issues_file")"
  issue_count="$(printf '%s' "$issues" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" \
    || snapshot_failed "unrevivable report is not JSON"
  if [ "$issue_count" -gt 0 ]; then
    log "unrevivable: $issue_count item(s)"
    printf '%s' "$issues" | python3 -c 'import json,sys
for i in json.load(sys.stdin):
    line=i.get("detail","")
    if i.get("relaunch"): line+=" | relaunch: "+i["relaunch"]
    if i.get("old"):
        line += " | %s -> %s" % (i.get("old"), i.get("new"))
    print("  -", line)'
  fi
  rm -f "$bk/docker-top" 2>/dev/null || true
  busy_count=0
  if [ -s "$busy_file" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log "$line"
      busy_count=$((busy_count + 1))
    done <"$busy_file"
  fi
  upgrade_run_herdr_postcheck "$C" "$U" || post_rc=$?
  if [ "$busy_count" -gt 0 ]; then
    exit_code="$UPGRADE_RC_BUSY"
  elif [ "$post_rc" -ne 0 ]; then
    exit_code="$UPGRADE_RC_HERDR_LAYOUT"
  elif [ "$issue_count" -gt 0 ] && [ "${DEVSERVER_ACK_UNREVIVABLE:-}" != "$C" ]; then
    exit_code="$UPGRADE_RC_UNREVIVABLE"
  fi
  if [ "$exit_code" -eq "$UPGRADE_RC_UNREVIVABLE" ]; then
    log "refusing recreate (set DEVSERVER_ACK_UNREVIVABLE=$C to acknowledge)"
  else
    log "dry-run: snapshot complete, no recreate"
  fi
  printf 'plan: %s\n' "$(cat "$plan_file")"
  exit "$exit_code"
}

if [ "$DRY" = 1 ]; then
  run_dry_run
fi

export UPGRADE_DEV_UID="$(_upgrade_docker exec "$C" id -u "$U" 2>/dev/null || echo 1000)"
export UPGRADE_DEV_GID="$(_upgrade_docker exec "$C" id -g "$U" 2>/dev/null || echo 1000)"

KEPLER_JSON="$(mktemp)"
if ! upgrade_wait_busy "$C" "$U" "$KEPLER_JSON"; then
  rm -f "$KEPLER_JSON"
  exit "$UPGRADE_RC_WAIT"
fi
J="$(cat "$KEPLER_JSON")"
rm -f "$KEPLER_JSON"

_upgrade_sudo mkdir -p "$BK" 2>/dev/null || mkdir -p "$BK"
_upgrade_sudo chown "$(id -u):$(id -g)" "$BK" 2>/dev/null || true

if [ "$APPROVED_PLAN_SET" = 1 ]; then
  # Approved-plan pre-build step (ADR-0021 decision 11): a lenient read keeps
  # the readable parts and lists a part that fails after the busy check under
  # unknown, so the comparison stops with 13 before any build or volume write.
  PLAN_WORK="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-plan.XXXXXX")"
  issues_file="$PLAN_WORK/issues.json"
  if ! upgrade_build_snapshot_plan "$C" "$U" "$STAMP" "$BK" "$PLAN_WORK" \
    2>"$PLAN_WORK/build.err"; then
    snapshot_failed "$(tail -1 "$PLAN_WORK/build.err")"
  fi
  vol="$(upgrade_volume_path "$C")" || snapshot_failed "docker inspect failed"
  db="$vol/.kepler-server/data/app.db"
  if [ -n "$vol" ] && _upgrade_sudo test -f "$db" 2>/dev/null; then
    if ! _upgrade_sudo sqlite3 -readonly "$db" ".backup $BK/app.db" 2>/dev/null; then
      snapshot_failed "Kepler app.db backup failed"
    fi
  fi
  if [ -f "$BK/snapshot-warnings.txt" ]; then
    while IFS= read -r w; do log "snapshot warning: $w"; done <"$BK/snapshot-warnings.txt"
  fi
  upgrade_print_snapshot_line "$BK" "$(cat "$PLAN_WORK/agents.json")" \
    || snapshot_failed "cannot print the snapshot line"
  issues="$(cat "$issues_file")"
  issue_count="$(printf '%s' "$issues" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" \
    || snapshot_failed "unrevivable report is not JSON"
  if [ "$issue_count" -gt 0 ]; then
    log "unrevivable: $issue_count item(s)"
    printf '%s' "$issues" | python3 -c 'import json,sys
for i in json.load(sys.stdin):
    line=i.get("detail","")
    if i.get("relaunch"): line+=" | relaunch: "+i["relaunch"]
    if i.get("old"):
        line += " | %s -> %s" % (i.get("old"), i.get("new"))
    print("  -", line)'
  fi
  compare_rc=0
  upgrade_compare_plan "$APPROVED_PLAN_COPY" "$PLAN_WORK/plan.json" "$PLAN_WORK" \
    2>"$PLAN_WORK/compare-err.txt" || compare_rc=$?
  if [ "$compare_rc" -eq "$UPGRADE_RC_PLAN_MISMATCH" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log "$line"
    done <"$PLAN_WORK/stops.txt"
    printf 'plan: %s\n' "$(cat "$PLAN_WORK/plan.json")"
    exit "$UPGRADE_RC_PLAN_MISMATCH"
  fi
  if [ "$compare_rc" -ne 0 ]; then
    snapshot_failed "$(tail -1 "$PLAN_WORK/compare-err.txt")"
  fi
  printf 'plan: %s\n' "$(cat "$PLAN_WORK/plan.json")"
  if [ "$issue_count" -gt 0 ]; then
    log "approved plan covers the unrevivable items; continuing"
  fi
else

snap_err="$BK/snapshot.err"
json="$(upgrade_collect_snapshot "$C" "$U" "$BK" "$STAMP" "$J" "$BK/docker-top" 2>"$snap_err")" \
  || snapshot_failed "$(tail -1 "$snap_err")"
if [ -f "$BK/snapshot-warnings.txt" ]; then
  while IFS= read -r w; do log "snapshot warning: $w"; done <"$BK/snapshot-warnings.txt"
fi
upgrade_print_snapshot_line "$BK" "$json" || snapshot_failed "cannot print the snapshot line"

issues_err="$BK/issues.err"
issues="$(upgrade_report_unrevivable "$C" "$U" "$STAMP" "$json" 2>"$issues_err")" \
  || snapshot_failed "unrevivable report: $(tail -1 "$issues_err")"
issue_count="$(printf '%s' "$issues" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')" \
  || snapshot_failed "unrevivable report is not JSON"

if [ "$issue_count" -gt 0 ]; then
  log "unrevivable: $issue_count item(s)"
  printf '%s' "$issues" | python3 -c 'import json,sys
for i in json.load(sys.stdin):
    line=i.get("detail","")
    if i.get("relaunch"): line+=" | relaunch: "+i["relaunch"]
    if i.get("old"):
        line += " | %s -> %s" % (i.get("old"), i.get("new"))
    print("  -", line)'
fi

# The plan is computed from the snapshot this run just took, after the wait,
# and printed before the unrevivable gate and the deploy.
PLAN_WORK="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-plan.XXXXXX")"
printf '%s' "$issues" >"$PLAN_WORK/issues.json"
: >"$PLAN_WORK/unknown.tsv"
if ! (
  export UPGRADE_HC_GETS_FILE="$BK/hc-gets.json"
  export UPGRADE_KEPLER_FILE="$BK/kepler-sessions.json"
  export UPGRADE_DOCKER_TOP_FILE="$BK/docker-top"
  upgrade_export_top_pids "$BK/docker-top"
  python3 "$UPGRADE_LIB_DIR/upgrade_plan.py" build "$C" "$BK/agents.json" \
    "$PLAN_WORK/issues.json" "$PLAN_WORK/unknown.tsv" "$PLAN_WORK/busy.txt" \
    >"$PLAN_WORK/plan.json"
) 2>"$PLAN_WORK/plan.err"; then
  plan_err="$(tail -1 "$PLAN_WORK/plan.err" 2>/dev/null)"
  rm -f "$BK/docker-top" 2>/dev/null || true
  snapshot_failed "plan failed: ${plan_err:-cannot build plan}"
fi
rm -f "$BK/docker-top" 2>/dev/null || true
if ! python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$PLAN_WORK/plan.json" 2>/dev/null; then
  snapshot_failed "plan failed: empty plan"
fi
printf 'plan: %s\n' "$(cat "$PLAN_WORK/plan.json")"

if [ "$issue_count" -gt 0 ]; then
  refuse_unless_acked
  log "DEVSERVER_ACK_UNREVIVABLE set; unrevivable items acknowledged"
  vol="$(upgrade_volume_path "$C")"
  copy_err="$BK/copy.err"
  upgrade_copy_tmp_files "$C" "$U" "$vol" "$STAMP" "$json" 2>"$copy_err" \
    || snapshot_failed "$(tail -1 "$copy_err")"
fi

fi

export UPGRADE_HOLD_WARN_FILE="$PLAN_WORK/hold-renew-warn"
export UPGRADE_HOLD_LOST_FILE="$PLAN_WORK/hold-lost"
cd "$REPO"
PINS=""
if [ "${PIN_TOOLCHAIN:-0}" = 1 ]; then
  PINS="$(_upgrade_docker exec "$C" cat /etc/dev-server-toolchain 2>/dev/null | grep -E '^[A-Z_0-9]+_VERSION=' | tr -d '"' | tr '\n' ' ' || true)"
  log "pinned toolchain: $PINS"
fi

deploy_cmd=(./scripts/deploy.sh "$ENV" --force)
if [ -n "${UPGRADE_DEPLOY_CMD:-}" ]; then
  read -r -a deploy_cmd <<<"$UPGRADE_DEPLOY_CMD"
fi

deploy_approved=()
[ "$APPROVED_PLAN_SET" = 1 ] && deploy_approved=(DEVSERVER_APPROVED_PLAN="$APPROVED_PLAN_COPY")
# The hold exists before deploy can remove the old container, and is released
# on every exit path from the traps above. Deploy writes it again right before
# removal. Another run's unexpired hold stops the upgrade with the same busy
# result and is left untouched; a hold that cannot be read proves nothing
# about its owner and is refused the same way before anything changes. A
# failed first write is not a refusal: deploy writes the hold right before it
# removes the old container.
UPGRADE_HOLD_TRIED=1
hold_rc=0
upgrade_upgrade_hold_take "$C" || hold_rc=$?
if [ "$hold_rc" -eq "$UPGRADE_RC_WAIT" ]; then
  log "another upgrade holds it"
  log "busy, nothing changed"
  exit "$UPGRADE_RC_WAIT"
elif [ "$hold_rc" -ne 0 ]; then
  case "${UPGRADE_HOLD_WRITE_ERROR:-}" in
    cannot\ read\ hold:*)
      log "upgrade hold: ${UPGRADE_HOLD_WRITE_ERROR}"
      log "busy, nothing changed"
      exit "$UPGRADE_RC_WAIT" ;;
  esac
  log "upgrade hold not written: ${UPGRADE_HOLD_WRITE_ERROR:-cannot write the hold}; deploy will write it before recreate"
fi
# A recreate replaces the container, so its id changes; unchanged prints nothing.
CONTAINER_ID_BEFORE="$(_upgrade_docker inspect -f '{{.Id}}' "$C" 2>/dev/null || true)"
DEPLOY_STARTED=1
# shellcheck disable=SC2086
_upgrade_sudo env DEVSERVER_KILL_SESSIONS="$C" DEVSERVER_DEPLOY_SNAPSHOT="$BK" \
  DEVSERVER_ACK_UNREVIVABLE="${DEVSERVER_ACK_UNREVIVABLE:-}" \
  "${deploy_approved[@]}" \
  DEVSERVER_UPGRADE_SECOND_LOOK=1 \
  DEVSERVER_UPGRADE_HOLD_OWNER="$UPGRADE_HOLD_OWNER" \
  DEPLOY_DIR="${DEPLOY_DIR:-/opt/dev-servers/deploy}" $PINS \
  "${deploy_cmd[@]}" >"$BK/deploy.log" 2>&1
rc=$?
log "deploy rc=$rc: $(tail -1 "$BK/deploy.log" 2>/dev/null || true)"
case "$rc" in
  0)
    emit_deploy_plan ;;
  "$UPGRADE_RC_WAIT")
    replay_deploy_log
    log "busy, nothing changed"
    emit_deploy_plan
    exit "$UPGRADE_RC_WAIT" ;;
  "$DEPLOY_SNAPSHOT_RC_PLAN")
    # deploy.sh refused the recreate against the approved plan; the container
    # was not touched and runtime limits are not re-applied (ADR-0021
    # decision 11).
    replay_deploy_log
    emit_deploy_plan
    exit "$UPGRADE_RC_PLAN_MISMATCH" ;;
  "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"|"$DEPLOY_SNAPSHOT_RC_COPY")
    # Second snapshot unbuildable or /tmp copy failed: same result code as a
    # failed snapshot, container untouched and runtime limits not re-applied.
    replay_deploy_log
    emit_deploy_plan
    exit "$UPGRADE_RC_SNAPSHOT" ;;
  "$DEPLOY_SNAPSHOT_RC_MISMATCH")
    # Recreated, but the watcher alone did not restore every entry. The
    # revive below owns what the watcher never restores.
    emit_deploy_plan
    log "deploy recreated $C; watcher incomplete, reviving" ;;
  *)
    emit_deploy_plan
    _upgrade_docker inspect "$C" >/dev/null 2>&1 && upgrade_apply_runtime_limits "$C"
    exit "$UPGRADE_RC_DEPLOY" ;;
esac
UPGRADE_HOLD_CONTAINER="$C"
export UPGRADE_HOLD_CONTAINER
if [ -z "${UPGRADE_HOLD_FILE:-}" ]; then
  UPGRADE_HOLD_FILE="$(upgrade_upgrade_hold_file "$C" 2>/dev/null || true)"
  [ -z "$UPGRADE_HOLD_FILE" ] || export UPGRADE_HOLD_FILE
fi
upgrade_upgrade_hold_renew || true

# The new core reuses old address numbers: under the hold, before the first
# launch, give every record row a unique address it cannot hand out.
if ! upgrade_upgrade_hold_lost; then
  record_rekey_err="$PLAN_WORK/hc-resume-record-rekey.err"
  if ! upgrade_rekey_hc_resume_record "$C" "$PLAN_WORK" 2>"$record_rekey_err"; then
    record_rekey_reason="$(tr '\n' ' ' <"$record_rekey_err" 2>/dev/null | sed 's/[[:space:]]*$//')"
    log "resume record not rekeyed: ${record_rekey_reason:-unknown error}"
  fi
fi

final_count_error=""
if [ "$APPROVED_PLAN_SET" = 1 ]; then
  # The final snapshot plan is the last plan line deploy printed (ADR-0021
  # decision 11, step 5), or the pre-build plan when no second snapshot was
  # taken.
  # A problem here must never skip the revive: the final count then exits 40
  # with the cause and no approved losses.
  FINAL_PLAN_FILE="$PLAN_WORK/final-plan.json"
  deploy_plan_line="$(grep '^plan: ' "$BK/deploy.log" 2>/dev/null | tail -n 1 || true)"
  if [ -n "$deploy_plan_line" ]; then
    if ! printf '%s\n' "${deploy_plan_line#plan: }" >"$FINAL_PLAN_FILE" 2>/dev/null; then
      final_count_error="final count failed: cannot write the final plan"
    fi
  elif ! cp "$PLAN_WORK/plan.json" "$FINAL_PLAN_FILE" 2>/dev/null; then
    final_count_error="final count failed: cannot write the final plan"
  fi
  if [ -z "$final_count_error" ]; then
    if ! python3 "$UPGRADE_LIB_DIR/upgrade_plan.py" approved-losses \
      "$APPROVED_PLAN_COPY" "$FINAL_PLAN_FILE" >"$PLAN_WORK/approved-losses.json" \
      2>"$PLAN_WORK/approved-losses.err"; then
      final_count_error="final count failed: $(tail -1 "$PLAN_WORK/approved-losses.err" 2>/dev/null)"
    elif ! python3 -c 'import json,sys
items=json.load(open(sys.argv[1], encoding="utf-8"))
ids=sorted({str(i.get("id")) for i in items if i.get("kind")=="Kepler session" and i.get("id")})
open(sys.argv[2],"w",encoding="utf-8").write("".join(x+"\n" for x in ids))' \
      "$PLAN_WORK/approved-losses.json" "$PLAN_WORK/kepler-approved-losses.txt" 2>/dev/null; then
      final_count_error="final count failed: cannot read the approved losses"
    fi
  fi
  if [ -n "$final_count_error" ]; then
    rm -f "$PLAN_WORK/kepler-approved-losses.txt" 2>/dev/null || true
  fi
fi

upgrade_wait_boot "$C" "$U" || true
upgrade_wait_hc_refresh "$C" || true
boot_ok=1
if ! upgrade_hc_core_running "$C" "$U"; then
  boot_ok=0
  log "hc revive skipped: hc core still down after boot wait (only the settings API background refresh may start the core; ADR-0022)"
fi
log "version $(_upgrade_docker exec "$C" cat /etc/dev-server-version 2>/dev/null || echo unknown)"
upgrade_upgrade_hold_renew || true

acked_print=0
# DEVSERVER_ACK_UNREVIVABLE is unset above when an approved plan is in use.
[ "${DEVSERVER_ACK_UNREVIVABLE:-}" = "$C" ] && acked_print=1

# Repo-space shells from the snapshot, then the repo spaces still missing, then the worktree terminals.
# The snapshot and the live terminals travel as files: both grow with the terminal count.
SNAP="$BK/agents.json"
LIVE="$BK/live-gets.json"
git_map="$(upgrade_git_worktree_map "$C" "$U" "$(cat "$SNAP")")"
export UPGRADE_GIT_MAP="$git_map"
upgrade_write_live_gets "$C" "$U" "$LIVE"
UPGRADE_LIVE_GETS_FILE="$LIVE" UPGRADE_LAYOUT_FILE="$BK/herdr-layout.json" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" assign-labels <"$SNAP" >"$SNAP.new" \
  && mv "$SNAP.new" "$SNAP"
: >"$BK/revive-errors.jsonl"
upgrade_revive_hc_agents "$C" "$U" "$SNAP" "$BK/revive-errors.jsonl" repo-space

repo_created=0
outlive=""
[ "$(upgrade_hc_outlive_flag "$C" "$U")" = 1 ] && outlive="--outlive-parent"
upgrade_write_live_gets "$C" "$U" "$LIVE"
repo_claimed="$BK/repo-space-claimed"
: >"$repo_claimed"
while IFS=$'\t' read -r main space; do
  [ -n "$main" ] || continue
  if ! upgrade_hc_core_running "$C" "$U"; then
    continue
  fi
  if ! upgrade_upgrade_hold_check; then
    break
  fi
  if _upgrade_repo_space_prelaunch "$C" "$U" "$LIVE" "$repo_claimed" "$main" "$space"; then
    repo_created=$((repo_created + 1))
    continue
  fi
  if ! upgrade_upgrade_hold_check; then
    break
  fi
  run_rc=0
  # shellcheck disable=SC2086
  run_out="$(_upgrade_docker exec -u "$U" -e HOME=/config -w "$main" "$C" \
    hc run --bg $outlive --label "herdr.space=$space" --cwd "$main" -- bash 2>&1)" || run_rc=$?
  if [ "$run_rc" -eq 0 ]; then
    repo_created=$((repo_created + 1))
  else
    log "repo space $main: hc run failed: $(UPGRADE_HC_OUTPUT="$run_out" UPGRADE_HC_RC="$run_rc" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" run-error-text)"
  fi
done < <(UPGRADE_LIVE_GETS_FILE="$LIVE" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" repo-spaces <"$SNAP")
log "repo spaces created $repo_created"

upgrade_revive_hc_agents "$C" "$U" "$SNAP" "$BK/revive-errors.jsonl" rest

# Attach rows point at other terminals' addresses; they launch last, at their targets' live addresses.
upgrade_revive_attach_agents "$C" "$U" "$SNAP" "$BK/revive-errors.jsonl"
upgrade_upgrade_hold_check || true

kepler_ok=1
kepler_revived_line=""
kepler_n=$(( $(wc -l <"$BK/live-sessions.csv") - 1 ))
if [ "$kepler_n" -gt 0 ]; then
  revive_script="${UPGRADE_REVIVE_SESSIONS_SCRIPT:-$DIR/revive-sessions.sh}"
  if [ "$APPROVED_PLAN_SET" = 1 ]; then
    REVIVE_SESSIONS_SKIP_HC=1 \
      UPGRADE_KEPLER_APPROVED_LOSSES_FILE="$PLAN_WORK/kepler-approved-losses.txt" \
      UPGRADE_KEPLER_RESULT_FILE="$PLAN_WORK/kepler-revive-result.json" \
      "$revive_script" "$C" "$U" "$BK/live-sessions.csv" "$BK" >"$BK/revive.log" 2>&1
  else
    REVIVE_SESSIONS_SKIP_HC=1 "$revive_script" "$C" "$U" "$BK/live-sessions.csv" "$BK" >"$BK/revive.log" 2>&1
  fi
  while IFS= read -r line; do log "$line"; done <"$BK/revive.log"
  kepler_revived_line="$(tail -n 1 "$BK/revive.log")"
  if [ "$APPROVED_PLAN_SET" != 1 ]; then
    kepler_ok=0
    if [[ "$kepler_revived_line" =~ revived\ ([0-9]+)/([0-9]+) ]]; then
      [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ] && kepler_ok=1
    fi
  fi
fi

upgrade_apply_runtime_limits "$C"

upgrade_upgrade_hold_renew || true
if upgrade_upgrade_hold_lost; then
  upgrade_upgrade_hold_release_file "${UPGRADE_HOLD_FILE:-}"
  wait_for_watcher_after_hold_loss "$C" "$U" "$SNAP" "$LIVE" "$acked_print"
fi
upgrade_write_live_gets "$C" "$U" "$LIVE"
approved_verified=0
if [ "$APPROVED_PLAN_SET" = 1 ]; then
  nn_ok=0
  kepler_ok=1
  nn_out=""
  if [ -z "$final_count_error" ] && [ ! -r "$PLAN_WORK/kepler-approved-losses.txt" ]; then
    final_count_error="final count failed: cannot read the approved losses file"
  fi
  if [ -z "$final_count_error" ]; then
    final_rc=0
    UPGRADE_LIVE_GETS_FILE="$LIVE" \
    UPGRADE_APPROVED_PLAN_FILE="$APPROVED_PLAN_COPY" \
    UPGRADE_FINAL_PLAN_FILE="$FINAL_PLAN_FILE" \
    UPGRADE_DOCKER_TOP_FILE="$BK/docker-top" \
    UPGRADE_KEPLER_CSV="$BK/live-sessions.csv" \
    UPGRADE_KEPLER_RESULT_FILE="$PLAN_WORK/kepler-revive-result.json" \
    UPGRADE_KEPLER_REVIVED_LINE="$kepler_revived_line" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-final <"$SNAP" \
      >"$PLAN_WORK/final-verify.json" 2>"$PLAN_WORK/final-verify.err" || final_rc=$?
    if [ "$final_rc" -gt 1 ] \
      || ! python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); assert isinstance(d,dict)' \
        "$PLAN_WORK/final-verify.json" 2>/dev/null; then
      final_count_error="final count failed: $(tail -1 "$PLAN_WORK/final-verify.err" 2>/dev/null)"
    else
      approved_verified=1
      nn_ok="$(python3 -c 'import json,sys; print(1 if json.load(open(sys.argv[1], encoding="utf-8")).get("nn_ok") else 0)' \
        "$PLAN_WORK/final-verify.json")"
      kepler_ok="$(python3 -c 'import json,sys; print(1 if json.load(open(sys.argv[1], encoding="utf-8")).get("kepler_ok") else 0)' \
        "$PLAN_WORK/final-verify.json")"
      nn_out="$(cat "$PLAN_WORK/final-verify.json")"
    fi
  fi
  if [ "$approved_verified" != 1 ]; then
    # Nothing is counted as an approved loss when the plan files are unusable.
    nn_ok=1
    nn_out="$(UPGRADE_LIVE_GETS_FILE="$LIVE" UPGRADE_ACKED_PRINT="$acked_print" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-nn <"$SNAP")" || nn_ok=0
  fi
else
  nn_ok=1
  nn_out="$(UPGRADE_LIVE_GETS_FILE="$LIVE" UPGRADE_ACKED_PRINT="$acked_print" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" verify-nn <"$SNAP")" || nn_ok=0
fi
# The resume record follows the revive: rewrite it from a strict live list
# after N/N, keeping rows for sessions the final N/N reports missing. Any
# earlier end or unreadable live list leaves the record as it was. A run that
# lost its hold leaves the record to the watcher.
if ! upgrade_upgrade_hold_lost; then
  record_live="$PLAN_WORK/hc-resume-record-live.json"
  record_nn="$PLAN_WORK/hc-resume-record-nn.json"
  record_err="$PLAN_WORK/hc-resume-record-rewrite.err"
  printf '%s' "$nn_out" >"$record_nn"
  record_reason=""
  if [ ! -s "$record_nn" ]; then
    record_reason="no N/N result"
  elif ! upgrade_write_live_gets "$C" "$U" "$record_live" strict-skip-ended 2>"$record_err"; then
    record_reason="$(tr '\n' ' ' <"$record_err" 2>/dev/null | sed 's/[[:space:]]*$//')"
    [ -n "$record_reason" ] || record_reason="live list unreadable"
  elif ! upgrade_rewrite_hc_resume_record "$C" "$U" "$SNAP" "$record_live" "$record_nn" "$PLAN_WORK" 2>"$record_err"; then
    record_reason="$(tr '\n' ' ' <"$record_err" 2>/dev/null | sed 's/[[:space:]]*$//')"
    [ -n "$record_reason" ] || record_reason="rewrite failed"
  fi
  if [ -n "$record_reason" ]; then
    log "resume record not rewritten: $record_reason"
  fi
fi
# Every restored row carries its snapshot labels; a label that is not back is
# a layout failure (41), not a missing session.
if [ "$APPROVED_PLAN_SET" = 1 ]; then
  upgrade_write_label_errors "$BK" "$SNAP" "$LIVE" "$acked_print" "$APPROVED_PLAN_COPY" "$FINAL_PLAN_FILE"
else
  upgrade_write_label_errors "$BK" "$SNAP" "$LIVE" "$acked_print"
fi
# Every hc row is back: the app's layout document follows them to their live addresses.
# A run that lost its hold writes no layout document: the watcher owns it.
if [ "$approved_verified" = 1 ]; then
  if ! upgrade_upgrade_hold_lost; then
    while IFS= read -r line; do log "$line"; done \
      < <(UPGRADE_APPROVED_PLAN_FILE="$APPROVED_PLAN_COPY" UPGRADE_FINAL_PLAN_FILE="$FINAL_PLAN_FILE" \
          UPGRADE_DOCKER_TOP_FILE="$BK/docker-top" \
          upgrade_write_herdr_layout "$C" "$U" "$BK" "$SNAP" "$LIVE" "$acked_print")
  fi
  approved_line="$(python3 -c 'import json,sys
print(json.load(open(sys.argv[1], encoding="utf-8")).get("approved_losses_line") or "", end="")' \
    "$PLAN_WORK/final-verify.json")"
  [ -n "$approved_line" ] && printf '%s\n' "$approved_line"
elif ! upgrade_upgrade_hold_lost; then
  while IFS= read -r line; do log "$line"; done \
    < <(upgrade_write_herdr_layout "$C" "$U" "$BK" "$SNAP" "$LIVE" "$acked_print")
fi
# Missing rows, then the layout and label errors; missing sessions are 40 and
# an unrestored label is 41.
if [ "$nn_ok" -eq 0 ] || [ -s "$BK/layout-errors.txt" ] || [ -s "$BK/label-errors.txt" ] \
  || { [ "$APPROVED_PLAN_SET" = 1 ] && [ "$kepler_ok" -eq 0 ]; }; then
  printf '%s' "$nn_out" | UPGRADE_REVIVE_ERRORS="$BK/revive-errors.jsonl" UPGRADE_LAYOUT_ERRORS="$BK/layout-errors.txt" \
    UPGRADE_LABEL_ERRORS="$BK/label-errors.txt" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" print-missing upgrade || true
fi

upgrade_apply_runtime_limits "$C"
if [ -n "$final_count_error" ]; then
  log "$final_count_error"
  exit "$UPGRADE_RC_REVIVE_MISMATCH"
fi
[ "$kepler_ok" -eq 1 ] && [ "$nn_ok" -eq 1 ] || exit "$UPGRADE_RC_REVIVE_MISMATCH"

refresh_ok=1
if ! upgrade_hc_refresh_status "$C" || ! upgrade_hc_refresh_is_applied; then
  refresh_ok=0
  log "hc refresh not applied: state=${UPGRADE_HC_REFRESH_STATE:-unavailable} reason=${UPGRADE_HC_REFRESH_REASON:-none}"
fi
upgrade_run_herdr_postcheck "$C" "$U" || exit "$?"
[ "$refresh_ok" -eq 1 ] || exit "$UPGRADE_RC_HERDR_LAYOUT"
[ ! -s "$BK/label-errors.txt" ] || exit "$UPGRADE_RC_HERDR_LAYOUT"
# The upgrade succeeded end to end: ensure -prev names the held last-good image
# and drop the hold tag. A hold that cannot be dropped fails with exit 20.
image="$(deploy_image_from_env "$ENV" 2>/dev/null || true)"
if [ -n "$image" ]; then
  promote_out="$(deploy_promote_previous "$image" 1 2>&1)" || {
    while IFS= read -r line; do
      [ -n "$line" ] && log "previous image: $line"
    done <<<"$promote_out"
    exit "$UPGRADE_RC_DEPLOY"
  }
fi
exit 0
