#!/usr/bin/env bash
# deploy-snapshot-guard.sh - recreate snapshot gate for deploy.sh.
# shellcheck shell=bash

readonly DEPLOY_SNAPSHOT_RC_BUSY=10
readonly DEPLOY_SNAPSHOT_RC_REFUSE=50
readonly DEPLOY_SNAPSHOT_RC_MISMATCH=51
readonly DEPLOY_SNAPSHOT_RC_PLAN=52
readonly DEPLOY_SNAPSHOT_RC_SNAPSHOT=53
readonly DEPLOY_SNAPSHOT_RC_COPY=54
DEPLOY_SNAPSHOT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_deploy_snapshot_agent_lib() {
  local build="${1:?}"
  printf '%s\n' "$build/scripts/lib/agent-upgrade.sh"
}

deploy_snapshot_max_age_sec() {
  local v="${DEVSERVER_DEPLOY_SNAPSHOT_MAX_AGE_SEC:-900}"
  case "$v" in
    ''|*[!0-9]*) echo 900 ;;
    *) echo "$v" ;;
  esac
}

deploy_snapshot_container_started_at() {
  local c="$1"
  docker inspect -f '{{.State.StartedAt}}' "$c" 2>/dev/null || true
}

deploy_snapshot_dir_fresh() {
  local dir="$1" c="$2"
  local max_age started snap_ts started_ts now
  [ -n "$dir" ] && [ -f "$dir/agents.json" ] || return 1
  [ -f "$dir/live-sessions.csv" ] || return 1
  python3 -c 'import json,sys
snap=json.load(open(sys.argv[1]))
sys.exit(0 if snap.get("container")==sys.argv[2] and snap.get("agents") else 1)' "$dir/agents.json" "$c" || return 1
  max_age="$(deploy_snapshot_max_age_sec)"
  now="$(date +%s)"
  snap_ts="$(stat -c '%Y' "$dir/agents.json" 2>/dev/null || stat -f '%m' "$dir/agents.json" 2>/dev/null || echo 0)"
  [ $((now - snap_ts)) -le "$max_age" ] || return 1
  started="$(deploy_snapshot_container_started_at "$c")"
  [ -n "$started" ] || return 1
  started_ts="$(date -d "$started" +%s 2>/dev/null || date -j -f '%Y-%m-%dT%H:%M:%S' "${started%%.*}" +%s 2>/dev/null || echo 0)"
  [ "$started_ts" -gt 0 ] || return 1
  [ "$snap_ts" -ge "$started_ts" ] || return 1
  return 0
}

_deploy_snapshot_cannot_evaluate() {
  echo "deploy: guard could not evaluate $1: $2; refusing recreate" >&2
  return "$DEPLOY_SNAPSHOT_RC_REFUSE"
}

# Lists through plain docker like the rest of deploy.sh (the entry points set
# UPGRADE_NO_SUDO=1 for the shared helpers). A listing that fails
# or does not parse refuses: a gate that cannot evaluate blocks.
deploy_snapshot_live_hc_report() {
  local c="$1" build="$2"
  local u="${DEVSERVER_USER:-dev}" work cause top report rc
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  work="$(mktemp -d)"
  if ! cause="$(upgrade_write_live_gets "$c" "$u" "$work/gets.json" strict 2>&1)"; then
    rm -rf "$work"
    _deploy_snapshot_cannot_evaluate "$c" "${cause:-hc ls failed}"
    return
  fi
  local top_file
  top_file="$(mktemp "${TMPDIR:-/tmp}/deploy-docker-top.XXXXXX")"
  docker top "$c" -eo pid,ppid,args >"$top_file" \
    || { rm -rf "$work" "$top_file"; _deploy_snapshot_cannot_evaluate "$c" "docker top failed"; return; }
  upgrade_export_top_pids "$top_file"
  # The sessions body can exceed the per-variable environment limit.
  upgrade_sessions_json "$c" "$u" >"$work/kepler.json"
  local report_file
  report_file="$(mktemp "${TMPDIR:-/tmp}/deploy-live-report.XXXXXX")"
  rc=0
  UPGRADE_HC_GETS_FILE="$work/gets.json" UPGRADE_DOCKER_TOP_FILE="$top_file" UPGRADE_KEPLER_FILE="$work/kepler.json" \
    python3 "$build/scripts/lib/upgrade_snapshot.py" deploy-report "$c" >"$report_file" || rc=$?
  rm -f "$top_file"
  rm -rf "$work"
  [ "$rc" -eq 0 ] || { rm -f "$report_file"; _deploy_snapshot_cannot_evaluate "$c" "the live report failed"; return; }
  printf '%s\n' "$report_file"
}

deploy_snapshot_needs_guard() {
  local report_file="$1"
  python3 -c 'import json,sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        r=json.load(f)
except (OSError, json.JSONDecodeError):
    sys.exit(2)
sys.exit(0 if (r.get("labeled") or r.get("live_agents",0)>0 or r.get("bare_agents",0)>0 or r.get("kepler_live",0)>0 or r.get("chain_stages",0)>0) else 1)' "$report_file"
}

deploy_snapshot_print_block() {
  local report_file="$1"
  python3 -c 'import json,sys
with open(sys.argv[1], encoding="utf-8") as f:
    r=json.load(f)
print("deploy: refusing recreate without a fresh upgrade snapshot for this container")
print("deploy: snapshot must include hc terminals with labels and live agent counts")
for t in r.get("terminals",[]):
    lb=t.get("labels") or {}
    lab=",".join("%s=%s" % (k,v) for k,v in sorted(lb.items()) if v)
    argv=" ".join(t.get("argv") or [])
    addr=t.get("address") or "-"
    name=t.get("name") or "-"
    cwd=t.get("cwd") or ""
    print("  terminal %s name=%s labels=%s cwd=%s argv=%s" % (addr, name, lab or "-", cwd, argv))' "$report_file"
}

# deploy_snapshot_plan_approves <container> <snapshot-file> <issues>:
# Compare the unrevivable items with the approved plan. Prints the
# stop lines and returns 52 on a mismatch, 0 when every item is covered.
deploy_snapshot_plan_approves() {
  local c="$1" snap="$2" issues="$3" approved="${DEVSERVER_APPROVED_PLAN:-}"
  local work rc=0 line err top="" snapdir
  local -x UPGRADE_NO_SUDO=1
  if [ -z "$snap" ] || [ ! -f "$snap" ]; then
    _deploy_snapshot_cannot_evaluate "$c" "the approved-plan comparison needs the snapshot"
    return
  fi
  work="$(mktemp -d)"
  snapdir="$(dirname "$snap")"
  if [ -f "$snapdir/docker-top" ]; then
    top="$snapdir/docker-top"
    # shellcheck disable=SC1091
    . "$DEPLOY_SNAPSHOT_LIB_DIR/agent-upgrade.sh"
    upgrade_export_top_pids "$top" >/dev/null 2>&1 || true
  fi
  printf '%s' "$issues" >"$work/issues.json"
  : >"$work/unknown.tsv"
  : >"$work/busy.txt"
  if ! UPGRADE_HC_GETS_FILE="" UPGRADE_KEPLER_FILE="" UPGRADE_DOCKER_TOP_FILE="$top" UPGRADE_DOCKER_TOP="" \
    python3 "$DEPLOY_SNAPSHOT_LIB_DIR/upgrade_plan.py" build "$c" "$snap" \
      "$work/issues.json" "$work/unknown.tsv" "$work/busy.txt" >"$work/current.json" 2>"$work/build.err"; then
    rm -rf "$work"
    _deploy_snapshot_cannot_evaluate "$c" "the approved-plan comparison failed"
    return
  fi
  python3 "$DEPLOY_SNAPSHOT_LIB_DIR/upgrade_plan.py" compare "$approved" "$work/current.json" \
    >"$work/stops" 2>"$work/compare.err" || rc=$?
  if [ "$rc" -eq 13 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && echo "deploy: $line"
    done <"$work/stops"
    printf 'plan: %s\n' "$(cat "$work/current.json")"
    rm -rf "$work"
    return "$DEPLOY_SNAPSHOT_RC_PLAN"
  fi
  if [ "$rc" -ne 0 ]; then
    err="$(tail -1 "$work/compare.err" 2>/dev/null || true)"
    rm -rf "$work"
    _deploy_snapshot_cannot_evaluate "$c" "${err:-the approved-plan comparison failed}"
    return
  fi
  rm -rf "$work"
  return 0
}

# Prints each unrevivable row and refuses unless it is covered: with an
# approved plan only that plan's listed items are approved and the
# general ack is ignored; otherwise the operator's ack must name $c.
deploy_snapshot_settle_unrevivable() {
  local c="$1" issues="$2" snap="${3:-}" n
  n="$(printf '%s' "$issues" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)" \
    || _deploy_snapshot_cannot_evaluate "$c" "the unrevivable report is not JSON" || return
  [ "$n" -gt 0 ] || return 0
  deploy_snapshot_print_unrevivable "$issues"
  if [ -n "${DEVSERVER_APPROVED_PLAN:-}" ]; then
    deploy_snapshot_plan_approves "$c" "$snap" "$issues" || return $?
    return 0
  fi
  [ "${DEVSERVER_ACK_UNREVIVABLE:-}" = "$c" ] || return "$DEPLOY_SNAPSHOT_RC_REFUSE"
}

deploy_snapshot_take() {
  local c="$1" u="$2" bk="$3" build="$4"
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  local J stamp json issues owner
  mkdir -p "$bk"
  J="$(upgrade_sessions_json "$c" "$u")"
  stamp="$(date +%Y%m%d-%H%M)"
  json="$(upgrade_collect_snapshot "$c" "$u" "$bk" "$stamp" "$J")" \
    || _deploy_snapshot_cannot_evaluate "$c" "the --snapshot take failed" || return
  [ -f "$bk/snapshot-warnings.txt" ] && sed 's/^/deploy: snapshot warning: /' "$bk/snapshot-warnings.txt"
  issues="$(upgrade_report_unrevivable "$c" "$u" "$stamp" "$json")" \
    || _deploy_snapshot_cannot_evaluate "$c" "the unrevivable report failed" || return
  deploy_snapshot_settle_unrevivable "$c" "$issues" "$bk/agents.json" || return
  # The recreate wipes /tmp: copy what the report names before it runs.
  owner="${DEVSERVER_UID:-1000}:${DEVSERVER_GID:-${DEVSERVER_UID:-1000}}"
  upgrade_copy_issue_files "$c" "$u" "$owner" "$issues" \
    || _deploy_snapshot_cannot_evaluate "$c" "copying /tmp files into the volume failed" || return
}

deploy_snapshot_print_unrevivable() {
  local issues="$1"
  printf '%s' "$issues" | python3 -c 'import json,sys
for i in json.load(sys.stdin):
    old=i.get("old") or ""
    new=i.get("new") or ""
    if old and new:
        label="argv references" if i.get("kind")=="tmp_argv" else "/tmp handoff:"
        print("deploy: unrevivable:", label, old, "->", new)
        continue
    line=i.get("detail","")
    if i.get("relaunch"): line+=" | relaunch: "+i["relaunch"]
    print("deploy: unrevivable:", line)'
}

# Repeat the busy check right before the upgrade recreate. Only the
# upgrade path sets DEVSERVER_UPGRADE_SECOND_LOOK=1; a busy check leaves the
# container untouched and exits 10 with "busy, nothing changed".
deploy_snapshot_busy_second_look() {
  local c="$1" u="$2" build="$3"
  local work items rc=0 line
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  local -x UPGRADE_NO_SUDO=1
  work="$(mktemp -d)"
  items="$(upgrade_busy_check "$c" "$u" "$work/kepler.json")" || rc=$?
  rm -rf "$work"
  if [ "$rc" -eq 0 ] && [ -z "$items" ]; then
    return 0
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    echo "deploy: $line"
  done <<<"$items"
  echo "deploy: busy, nothing changed"
  return "$DEPLOY_SNAPSHOT_RC_BUSY"
}

# deploy_snapshot_approved_refresh <container> <user> <build> <snapshot-dir> <approved-plan>:
# Take the second snapshot after the build, recompute the plan, compare it
# with the approved plan, and copy the snapshot's /tmp
# files into the volume. The host path of /config comes from docker inspect,
# not VOLUME_PATH, which may be a volume name. Returns 0, 52 on a
# mismatch (fresh plan line last), 53 when no plan can be built, or 54 when
# a copy fails.
deploy_snapshot_approved_refresh() {
  local c="$1" u="$2" build="$3" snap="$4" approved="$5"
  local work stamp json plan_json handoffs rc=0 line err copy_rc=0
  local db vol
  local -x UPGRADE_NO_SUDO=1
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  if [ -z "$snap" ] || [ -z "$approved" ] || [ ! -d "$snap" ]; then
    echo "deploy: snapshot failed: missing snapshot directory or approved plan" >&2
    return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"
  fi
  if ! vol="$(upgrade_volume_path "$c")" || [ -z "$vol" ]; then
    echo "deploy: snapshot failed: docker inspect failed: no host path for /config" >&2
    return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"
  fi
  case "$vol" in
    /*) ;;
    *)
      echo "deploy: snapshot failed: docker inspect failed: /config host path is not absolute: $vol" >&2
      return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT" ;;
  esac
  work="$(mktemp -d)"
  stamp="$(python3 -c 'import json,sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        print(json.load(f).get("stamp") or "")
except Exception:
    print("")' "$snap/agents.json" 2>/dev/null || true)"
  [ -n "$stamp" ] || stamp="$(date +%Y%m%d-%H%M)"
  rm -f "$snap/snapshot-warnings.txt"
  if ! upgrade_build_snapshot_plan "$c" "$u" "$stamp" "$snap" "$work" \
    2>"$work/build.err"; then
    err="$(tail -1 "$work/build.err" 2>/dev/null || true)"
    echo "deploy: snapshot failed: ${err:-cannot read the container}" >&2
    rm -rf "$work"
    return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"
  fi
  if [ -f "$snap/snapshot-warnings.txt" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && echo "deploy: snapshot warning: $line"
    done <"$snap/snapshot-warnings.txt"
  fi
  db="$vol/.kepler-server/data/app.db"
  if [ -n "$vol" ] && [ -f "$db" ]; then
    if ! sqlite3 -readonly "$db" ".backup $snap/app.db" 2>/dev/null; then
      echo "deploy: snapshot failed: Kepler app.db backup failed" >&2
      rm -rf "$work"
      return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"
    fi
  fi
  plan_json="$(cat "$work/plan.json")"
  json="$(cat "$work/agents.json")"
  upgrade_compare_plan "$approved" "$work/plan.json" "$work" \
    2>"$work/compare-err.txt" || rc=$?
  if [ "$rc" -eq 13 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && echo "deploy: $line"
    done <"$work/stops.txt"
    printf 'plan: %s\n' "$plan_json"
    rm -rf "$work"
    return "$DEPLOY_SNAPSHOT_RC_PLAN"
  fi
  if [ "$rc" -ne 0 ]; then
    err="$(tail -1 "$work/compare-err.txt" 2>/dev/null || true)"
    echo "deploy: snapshot failed: ${err:-approved-plan comparison failed}" >&2
    rm -rf "$work"
    return "$DEPLOY_SNAPSHOT_RC_SNAPSHOT"
  fi
  printf 'plan: %s\n' "$plan_json"
  handoffs="$(python3 -c 'import json,sys
for i in json.load(open(sys.argv[1], encoding="utf-8")):
    if i.get("kind") == "tmp_handoff" and i.get("old"):
        print(i["old"])' "$work/issues.json" 2>/dev/null || true)"
  local -x UPGRADE_DEV_UID="${DEVSERVER_UID:-1000}"
  local -x UPGRADE_DEV_GID="${DEVSERVER_GID:-${DEVSERVER_UID:-1000}}"
  upgrade_copy_tmp_files "$c" "$u" "$vol" "$stamp" "$json" "$handoffs" \
    >"$work/copy.out" 2>"$work/copy.err" || copy_rc=$?
  if [ -s "$work/copy.out" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && echo "deploy: $line"
    done <"$work/copy.out"
  fi
  if [ "$copy_rc" -ne 0 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && echo "deploy: $line" >&2
    done <"$work/copy.err"
    rm -rf "$work"
    return "$DEPLOY_SNAPSHOT_RC_COPY"
  fi
  rm -rf "$work"
  return 0
}

deploy_snapshot_pre_recreate() {
  local c="$1" build="$2" snap_dir="$3" snap_flag="$4"
  local names stamp issues
  local -x UPGRADE_NO_SUDO=1
  names="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
  if ! printf '%s\n' "$names" | grep -qx "$c"; then
    return 0
  fi
  local report_file guard_rc=0
  report_file="$(deploy_snapshot_live_hc_report "$c" "$build")" || return
  deploy_snapshot_needs_guard "$report_file" || guard_rc=$?
  if [ "$guard_rc" -eq 1 ]; then
    rm -f "$report_file"
    return 0
  fi
  if [ "$guard_rc" -ne 0 ]; then
    rm -f "$report_file"
    _deploy_snapshot_cannot_evaluate "$c" "the live report failed"
    return
  fi
  if [ "$snap_flag" = 1 ] && [ -z "$snap_dir" ]; then
    snap_dir="$(mktemp -d "${TMPDIR:-/tmp}/deploy-snapshot.XXXXXX")"
    echo "deploy: --snapshot: writing upgrade snapshot to $snap_dir"
    deploy_snapshot_take "$c" "${DEVSERVER_USER:-dev}" "$snap_dir" "$build"
    local take_rc=$?
    if [ "$take_rc" -ne 0 ]; then
      rm -f "$report_file"
      return "$take_rc"
    fi
  elif [ -f "$snap_dir/agents.json" ]; then
    # A snapshot handed in by upgrade-instance.sh: re-check it under its own
    # stamp, so the paths named are the ones that run wrote.
    # shellcheck disable=SC1090
    . "$(_deploy_snapshot_agent_lib "$build")"
    stamp="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("stamp") or "deploy")' \
      "$snap_dir/agents.json" 2>/dev/null || echo deploy)"
    if ! issues="$(upgrade_report_unrevivable "$c" "${DEVSERVER_USER:-dev}" "$stamp" "$(cat "$snap_dir/agents.json")")"; then
      rm -f "$report_file"
      _deploy_snapshot_cannot_evaluate "$c" "the unrevivable report failed"
      return
    fi
    deploy_snapshot_settle_unrevivable "$c" "$issues" "$snap_dir/agents.json"
    local settle_rc=$?
    if [ "$settle_rc" -ne 0 ]; then
      rm -f "$report_file"
      return "$settle_rc"
    fi
  fi
  if ! deploy_snapshot_dir_fresh "$snap_dir" "$c"; then
    deploy_snapshot_print_block "$report_file"
    echo "deploy: set DEVSERVER_DEPLOY_SNAPSHOT to a fresh upgrade-instance backup dir, or re-run with --snapshot" >&2
    rm -f "$report_file"
    return "$DEPLOY_SNAPSHOT_RC_REFUSE"
  fi
  if ! python3 "$build/scripts/lib/upgrade_revive.py" snapshot-covers-labels "$snap_dir/agents.json" "$report_file"; then
    deploy_snapshot_print_block "$report_file"
    echo "deploy: set DEVSERVER_DEPLOY_SNAPSHOT to a fresh upgrade-instance backup dir, or re-run with --snapshot" >&2
    rm -f "$report_file"
    return "$DEPLOY_SNAPSHOT_RC_REFUSE"
  fi
  rm -f "$report_file"
  export DEVSERVER_DEPLOY_SNAPSHOT="$snap_dir"
  return 0
}

# Write or renew the upgrade hold in the pre-recreate step, after the build and
# last busy check. A plain deploy.sh never takes a hold, so this does not run.
deploy_snapshot_renew_upgrade_hold() {
  local c="$1" build="$2" rc=0
  local -x UPGRADE_NO_SUDO=1
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  upgrade_upgrade_hold_take "$c" || rc=$?
  if [ "$rc" -eq "$DEPLOY_SNAPSHOT_RC_BUSY" ]; then
    echo "deploy: another upgrade holds it"
    echo "deploy: busy, nothing changed"
    return "$DEPLOY_SNAPSHOT_RC_BUSY"
  fi
  if [ "$rc" -ne 0 ]; then
    case "${UPGRADE_HOLD_WRITE_ERROR:-}" in
      cannot\ read\ hold:*)
        echo "deploy: ${UPGRADE_HOLD_WRITE_ERROR}"
        echo "deploy: busy, nothing changed"
        return "$DEPLOY_SNAPSHOT_RC_BUSY" ;;
    esac
    echo "deploy: cannot write upgrade hold: ${UPGRADE_HOLD_WRITE_ERROR:-unknown error}" >&2
    return 1
  fi
  return 0
}

deploy_snapshot_post_verify() {
  local c="$1" u="$2" build="$3" snap_dir="$4"
  local live
  local -x UPGRADE_NO_SUDO=1
  # shellcheck disable=SC1090
  . "$(_deploy_snapshot_agent_lib "$build")"
  # Only the upgrade path owns every relaunch until its own N/N: under its
  # valid hold this guard's post-recreate wait and N/N add nothing. A plain
  # deploy.sh with a residual hold keeps today's behavior.
  if [ "${UPGRADE_SECOND_LOOK:-}" = 1 ] && upgrade_upgrade_hold_active "$c"; then
    return 0
  fi
  [ -f "$snap_dir/agents.json" ] || return 0
  upgrade_wait_boot "$c" "$u" || true
  sleep "${DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC:-45}"
  live="$(mktemp)"
  upgrade_write_live_gets "$c" "$u" "$live"
  local nn_out nn_rc=0
  nn_out="$(UPGRADE_LIVE_GETS_FILE="$live" UPGRADE_ACKED_PRINT=1 UPGRADE_DEPLOY_VERIFY=1 \
    python3 "$build/scripts/lib/upgrade_revive.py" verify-nn <"$snap_dir/agents.json" 2>/dev/null)" || nn_rc=$?
  rm -f "$live"
  if [ "$nn_rc" -eq 0 ]; then
    return 0
  fi
  printf '%s' "$nn_out" | python3 "$build/scripts/lib/upgrade_revive.py" print-missing deploy
  return "$DEPLOY_SNAPSHOT_RC_MISMATCH"
}