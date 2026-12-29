#!/usr/bin/env bash
# dev-env-hc-refresh.sh - hc core snapshot refresh (ADR-0016);
# the settings API refresh driver and revive-sessions.sh source it.
set -euo pipefail

_dev_env_hc_refresh_postgres_lib="${DEV_ENV_HC_REFRESH_POSTGRES_LIB:-/usr/local/lib/dev-server/postgres.sh}"
_dev_env_hc_refresh_lock_lib="${DEV_ENV_SYNC_HC_REFRESH_LOCK_LIB:-/usr/local/lib/dev-server/hc-refresh-lock.sh}"
_dev_env_hc_refresh_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_dev_env_hc_core_snapshot_lib="${DEV_ENV_SYNC_HC_CORE_SNAPSHOT_LIB:-/usr/local/lib/dev-server/hc-core-snapshot.sh}"
if [ ! -r "$_dev_env_hc_core_snapshot_lib" ] \
  && [ -r "$_dev_env_hc_refresh_lib_dir/hc-core-snapshot.sh" ]; then
  _dev_env_hc_core_snapshot_lib="$_dev_env_hc_refresh_lib_dir/hc-core-snapshot.sh"
fi
_dev_env_hc_resume_record_lib="${DEV_ENV_SYNC_HC_RESUME_RECORD_LIB:-/usr/local/lib/dev-server/hc-resume-record.sh}"
if [ ! -r "$_dev_env_hc_resume_record_lib" ] \
  && [ -r "$_dev_env_hc_refresh_lib_dir/hc-resume-record.sh" ]; then
  _dev_env_hc_resume_record_lib="$_dev_env_hc_refresh_lib_dir/hc-resume-record.sh"
fi
# session-env.sh is sourced by the refresh driver and revive-sessions.sh
# before this library.
# shellcheck disable=SC1091
. "$_dev_env_hc_refresh_postgres_lib"
# shellcheck disable=SC1091
. "$_dev_env_hc_refresh_lock_lib"
# shellcheck disable=SC1091
. "$_dev_env_hc_resume_record_lib"
# shellcheck disable=SC1091
. "$_dev_env_hc_core_snapshot_lib"

dev_env_hc_refresh_identity() {
  postgres_identity DEV_ENV_HC_REFRESH_IDENTITY \
    uid="${DEVSERVER_UID:-1000}" \
    gid="${DEVSERVER_GID:-${DEVSERVER_UID:-1000}}" \
    home="${DEVSERVER_HOME:-/config}"
}

dev_env_hc_bin() {
  if [ -n "${DEV_ENV_SYNC_TEST_HARNESS:-}" ]; then
    if [ -z "${DEV_ENV_SYNC_HC:-}" ]; then
      return 1
    fi
    printf '%s\n' "$DEV_ENV_SYNC_HC"
    return 0
  fi
  if [ -n "${DEV_ENV_SYNC_HC:-}" ]; then
    printf '%s\n' "$DEV_ENV_SYNC_HC"
    return 0
  fi
  PATH="$(dev_env_hc_refresh_path)" command -v hc 2>/dev/null || true
}

dev_env_hc_refresh_path() {
  local home="${DEVSERVER_HOME:-/config}"
  printf '%s' "${home}/.local/bin:/usr/local/bin:/usr/bin:/bin"
}

dev_env_hc_refresh_env_cmd() {
  # Prints env(1) assignments for a clean refresh shell.
  local line name val
  declare -A skip=([HOME]=1 [USER]=1 [PATH]=1)
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    name="${line%%=*}"
    val="${line#*=}"
    [ -n "$name" ] || continue
    case "$name" in DEVSERVER_*) continue ;; esac
    [ -n "${skip[$name]+x}" ] && continue
    printf '%s=%s\0' "$name" "$val"
  done < <(session_env_read_map_lines)
  printf '%s\0' "HOME=${DEVSERVER_HOME:-/config}"
  printf '%s\0' "USER=${DEVSERVER_USER:-dev}"
  printf '%s\0' "PATH=$(dev_env_hc_refresh_path)"
}

# dev_env_hc_refresh_env_pairs <array-name>
# Appends the env(1) assignments from dev_env_hc_refresh_env_cmd to the named array.
dev_env_hc_refresh_env_pairs() {
  local -n _pairs="$1"
  local pair
  while IFS= read -r -d '' pair; do
    _pairs+=("$pair")
  done < <(dev_env_hc_refresh_env_cmd)
}

dev_env_hc_verify_core() {
  # Exit 0 verified, 1 no running core or a mismatching environ, 2 could not
  # verify (nothing was compared).
  local hc_bin status_json pid hc_env refresh_home
  hc_bin="$(dev_env_hc_bin)" || return 2
  [ -n "$hc_bin" ] || return 2
  refresh_home="${DEVSERVER_HOME:-/config}"
  if [ -n "${DEV_ENV_SYNC_HC_VERIFY_STATUS_JSON:-}" ]; then
    status_json="$DEV_ENV_SYNC_HC_VERIFY_STATUS_JSON"
  else
    HC_RESUME_HOME="$refresh_home"
    if ! hc_resume_core_running; then
      return 1
    fi
    dev_env_hc_refresh_identity
    status_json="$(
      postgres_run_as DEV_ENV_HC_REFRESH_IDENTITY \
        env -i "HOME=$refresh_home" "USER=${DEVSERVER_USER:-dev}" "PATH=$(dev_env_hc_refresh_path)" \
        "$hc_bin" server status --json 2>/dev/null || true
    )"
  fi
  pid="$(jq -r '.pid // empty' <<<"${status_json:-{}}" 2>/dev/null || true)"
  [ -n "$pid" ] || return 2
  dev_env_hc_refresh_identity
  hc_env="$(session_env_hc_core_read_environ "$pid" \
    postgres_run_as DEV_ENV_HC_REFRESH_IDENTITY)" || return 2
  session_env_hc_core_snapshot_verified "$hc_env"
}

dev_env_invoke_hc_refresh() {
  local hc_bin refresh_rc=1
  local -a env_args=()
  if [ -n "${DEV_ENV_SYNC_TEST_HARNESS:-}" ] && [ -z "${DEV_ENV_SYNC_HC:-}" ]; then
    return 1
  fi
  hc_bin="$(dev_env_hc_bin)" || return 1
  [ -n "$hc_bin" ] || return 1
  dev_env_hc_refresh_identity
  dev_env_hc_refresh_env_pairs env_args
  refresh_rc=0
  postgres_run_as DEV_ENV_HC_REFRESH_IDENTITY \
    env -i "${env_args[@]}" "$hc_bin" server restart --fresh >/dev/null 2>&1 || refresh_rc=$?
  return "$refresh_rc"
}