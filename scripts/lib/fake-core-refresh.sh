#!/usr/bin/env bash
# fake-core-refresh.sh - shared fake-core refresh-lock assertions.
# Sourced by the hc resume-record check. That check keeps its own ok/bad
# (ADR-0013); this library only starts the fake core and
# asserts the refresh-lock contract around it. Every fake core is recorded in
# a pid file so cleanup_recorded_pids can stop it by recorded pid, never by
# pattern.

# Start a long-lived fake core process in the caller's context and record its
# pid for cleanup by recorded pid.
fake_core_start() {
  local pids_file="$1"
  sleep 300 &
  printf '%s\n' "$!" >>"$pids_file"
}

# Assert every recorded fake core stays alive, holds no fd on the refresh
# lock, the active-lock probe is free, and resume client calls are allowed.
#
# fake_core_assert_released <pids-file> <lock-file> <lock-lib> <resume-lib> \
#   <hc-bin> <resume-home>
fake_core_assert_released() {
  local pids_file="$1" lock_file="$2" lock_lib="$3" resume_lib="$4"
  local hc_bin="$5" resume_home="$6"
  local pids="" core_pid lock_fds dead_pids="" all_lock_fds="" count=0
  local lock_probe_rc=0 client_allowed_rc=0

  if [ -f "$pids_file" ]; then
    while IFS= read -r core_pid; do
      [ -n "$core_pid" ] || continue
      pids="${pids}${pids:+ }$core_pid"
      count=$((count + 1))
      if ! kill -0 "$core_pid" 2>/dev/null; then
        dead_pids="${dead_pids}${dead_pids:+ }$core_pid"
      fi
      lock_fds="$(ls -l "/proc/$core_pid/fd" 2>/dev/null | grep -F -- "$lock_file" || true)"
      if [ -n "$lock_fds" ]; then
        all_lock_fds="${all_lock_fds}${all_lock_fds:+; }pid=$core_pid: $lock_fds"
      fi
    done <"$pids_file"
  fi

  if [ "$count" -gt 0 ] && [ -z "$dead_pids" ]; then
    ok "fake core lives on after the refresh command exits"
  else
    bad "fake core did not start or exited (pids=${pids:-none} dead=${dead_pids:-none})"
  fi

  if [ "$count" -gt 0 ] && [ -z "$all_lock_fds" ]; then
    ok "living fake core holds no fd on the refresh lock"
  else
    bad "fake core still has refresh lock open: ${all_lock_fds:-pids=${pids:-none}}"
  fi

  (
    HC_REFRESH_LOCK_FILE="$lock_file" bash -c '. "$1"; hc_refresh_lock_active' _ \
      "$lock_lib"
  ) || lock_probe_rc=$?
  if [ "$lock_probe_rc" -ne 0 ]; then
    ok "refresh lock probe is free while the fake core is alive"
  else
    bad "refresh lock probe reports held after refresh"
  fi

  (
    export HC_RESUME_REFRESH_LOCK_LIB="$lock_lib"
    export HC_REFRESH_LOCK_FILE="$lock_file" HC_RESUME_HC="$hc_bin" HC_RESUME_HOME="$resume_home"
    export HC_RESUME_CORE_RUNNING=1
    # shellcheck disable=SC1091
    . "$resume_lib"
    hc_resume_hc_client_allowed
  ) || client_allowed_rc=$?
  if [ "$client_allowed_rc" -eq 0 ]; then
    ok "resume client calls are allowed while the fake core is alive"
  else
    bad "resume client calls stay blocked after refresh"
  fi
}
