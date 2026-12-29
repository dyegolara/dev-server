#!/usr/bin/env bash
# hc-core-snapshot.sh - compare hc core environ to the session env file (ADR-0016).
set -euo pipefail

_session_env_hc_core_snapshot_lib="${SESSION_ENV_LIB:-/usr/local/lib/dev-server/session-env.sh}"
if [ -r "$_session_env_hc_core_snapshot_lib" ]; then
  # shellcheck disable=SC1091
  . "$_session_env_hc_core_snapshot_lib"
fi

# session_env_hc_core_read_environ <pid> [command prefix...]
# The prefix runs the /proc read as the user that owns the core: the kernel
# refuses it to a root without SYS_PTRACE. Returns non-zero when the read fails.
session_env_hc_core_read_environ() {
  local pid="$1"
  shift
  if [ -n "${SESSION_ENV_HC_CORE_ENV_FILE:-}" ] && [ -r "${SESSION_ENV_HC_CORE_ENV_FILE}" ]; then
    cat "${SESSION_ENV_HC_CORE_ENV_FILE}"
    return 0
  fi
  local proc_root="${SESSION_ENV_HC_PROC_ROOT:-/proc}"
  # The read's own result decides: [ -r ] says yes to root either way.
  (
    set -o pipefail
    "$@" cat "$proc_root/$pid/environ" 2>/dev/null | tr '\0' '\n'
  )
}

# session_env_hc_core_snapshot_classify <hc_environ_lines> <devserver_leak_var> <dev_env_stale_var>
session_env_hc_core_snapshot_classify() {
  local hc_env="$1"
  local -n _leak="$2"
  local -n _stale="$3"
  local proc_line name file_val
  _leak=0
  _stale=0
  while IFS= read -r proc_line; do
    [ -n "$proc_line" ] || continue
    name="${proc_line%%=*}"
    case "$name" in DEVSERVER_*) _leak=1; break ;; esac
  done <<<"$hc_env"
  declare -A hc_core_map=()
  while IFS= read -r proc_line; do
    [ -n "$proc_line" ] || continue
    name="${proc_line%%=*}"
    case "$name" in DEV_ENV_*) hc_core_map["$name"]="${proc_line#*=}" ;; esac
  done <<<"$hc_env"
  declare -A session_env_file_map=()
  if declare -F session_env_read_map >/dev/null 2>&1; then
    session_env_read_map session_env_file_map
  fi
  for name in "${!session_env_file_map[@]}"; do
    case "$name" in DEV_ENV_*)
      file_val="${session_env_file_map[$name]}"
      if [ -z "${hc_core_map[$name]+x}" ] || [ "${hc_core_map[$name]}" != "$file_val" ]; then
        _stale=1
        return 0
      fi
      ;;
    esac
  done
  for name in "${!hc_core_map[@]}"; do
    if [ -z "${session_env_file_map[$name]+x}" ]; then
      _stale=1
      return 0
    fi
  done
  return 0
}

# True when the core environ matches the session file and carries no DEVSERVER_* name.
session_env_hc_core_snapshot_verified() {
  local hc_env="$1"
  local leak=0 stale=0
  session_env_hc_core_snapshot_classify "$hc_env" leak stale
  [ "$leak" -eq 0 ] && [ "$stale" -eq 0 ]
}