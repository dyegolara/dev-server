#!/usr/bin/env bash
# hc-refresh-driver.sh - one locked hc core refresh attempt for the settings
# API. Reuses the ADR-0016 refresh library so the lock protocol, dev-user
# identity, clean session env and core verification match the shared refresh path.
# Arguments: <applied-revision> <restart-revision-or-empty> <verify-first-0|1>
# Prints one machine result line: SETTINGS_HC_REFRESH restarted=<0|1>
# verify=<0|1|2> restart_rc=<n> unavailable=<0|1>
set -uo pipefail

_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${DEV_ENV_SYNC_SESSION_ENV_LIB:=$_lib_dir/session-env.sh}"
: "${DEV_ENV_HC_REFRESH_POSTGRES_LIB:=$_lib_dir/postgres.sh}"
: "${DEV_ENV_SYNC_HC_REFRESH_LOCK_LIB:=$_lib_dir/hc-refresh-lock.sh}"
: "${DEV_ENV_SYNC_HC_RESUME_RECORD_LIB:=$_lib_dir/hc-resume-record.sh}"
: "${DEV_ENV_SYNC_HC_CORE_SNAPSHOT_LIB:=$_lib_dir/hc-core-snapshot.sh}"
: "${DEV_ENV_SYNC_HC_REFRESH_LIB:=$_lib_dir/dev-env-hc-refresh.sh}"
: "${HC_RESUME_REFRESH_LOCK_LIB:=$_lib_dir/hc-refresh-lock.sh}"
: "${SESSION_ENV_LIB:=$_lib_dir/session-env.sh}"
export DEV_ENV_SYNC_SESSION_ENV_LIB DEV_ENV_HC_REFRESH_POSTGRES_LIB \
  DEV_ENV_SYNC_HC_REFRESH_LOCK_LIB DEV_ENV_SYNC_HC_RESUME_RECORD_LIB \
  DEV_ENV_SYNC_HC_CORE_SNAPSHOT_LIB DEV_ENV_SYNC_HC_REFRESH_LIB \
  HC_RESUME_REFRESH_LOCK_LIB SESSION_ENV_LIB

# dev-env-hc-refresh.sh sets -e; failures are captured explicitly below.
# shellcheck disable=SC1091
. "$DEV_ENV_SYNC_SESSION_ENV_LIB"
# shellcheck disable=SC1091
. "$DEV_ENV_SYNC_HC_REFRESH_LIB"

settings_hc_env_hash() {
  sha256sum "$SESSION_ENV_FILE" 2>/dev/null | awk '{print $1}' || true
}

settings_hc_refresh_locked() {
  local applied="$1" restart_rev="${2:-}" verify_first="${3:-0}"
  local restarted=0 verify_rc=0 restart_rc=0
  local state_restart hash_before="" hash_after="" env_hash="none"
  state_restart="$(session_env_state_hc_restart_revision)"
  if [ -n "$state_restart" ] && [ "$state_restart" = "$applied" ]; then
    restart_rev="$applied"
  fi
  if ! dev_env_hc_bin >/dev/null 2>&1; then
    printf 'SETTINGS_HC_REFRESH restarted=0 verify=2 restart_rc=0 unavailable=1\n'
    return 0
  fi
  if [ "$applied" != "$restart_rev" ]; then
    if [ "$verify_first" = 1 ]; then
      # A stored applied revision proves nothing in a new container: verify
      # the running core before cutting it, and restart only when it does not
      # match the session env file.
      hash_before="$(settings_hc_env_hash)"
      verify_rc=0
      dev_env_hc_verify_core || verify_rc=$?
      if [ "$verify_rc" -eq 0 ]; then
        hash_after="$(settings_hc_env_hash)"
        if [ -n "$hash_before" ] && [ "$hash_before" = "$hash_after" ]; then
          env_hash="$hash_before"
        fi
        session_env_persist_state --hc-refresh "$applied" || true
        printf 'SETTINGS_HC_REFRESH restarted=0 verify=0 restart_rc=0 unavailable=0 env_hash=%s\n' \
          "$env_hash"
        return 0
      fi
    fi
    if dev_env_invoke_hc_refresh; then
      restarted=1
      session_env_persist_state --hc-restart "$applied" || true
      restart_rev="$applied"
    else
      restart_rc=$?
      printf 'SETTINGS_HC_REFRESH restarted=0 verify=2 restart_rc=%s unavailable=0\n' "$restart_rc"
      return 0
    fi
  fi
  hash_before="$(settings_hc_env_hash)"
  verify_rc=0
  dev_env_hc_verify_core || verify_rc=$?
  # A successful restart stays recorded for this revision; verify failures
  # retry verification only so one revision restarts the core at most once.
  if [ "$verify_rc" -eq 0 ]; then
    hash_after="$(settings_hc_env_hash)"
    if [ -n "$hash_before" ] && [ "$hash_before" = "$hash_after" ]; then
      env_hash="$hash_before"
    fi
    session_env_persist_state --hc-refresh "$applied" || true
  fi
  printf 'SETTINGS_HC_REFRESH restarted=%s verify=%s restart_rc=0 unavailable=0 env_hash=%s\n' \
    "$restarted" "$verify_rc" "$env_hash"
  return 0
}

hc_refresh_lock_with settings_hc_refresh_locked "${1:?applied revision required}" "${2:-}" "${3:-0}"
