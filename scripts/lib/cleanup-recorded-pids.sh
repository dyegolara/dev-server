#!/usr/bin/env bash
# cleanup-recorded-pids.sh - terminate test background processes by recorded pid.
# Sourced by the tests that start fake cores; never signals by pattern.
#
# cleanup_recorded_pids <pids-file>

cleanup_recorded_pids() {
  local pids_file="$1" pid i alive
  [ -f "$pids_file" ] || return 0
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
  done <"$pids_file"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    alive=0
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      if kill -0 "$pid" 2>/dev/null; then alive=1; break; fi
    done <"$pids_file"
    [ "$alive" -eq 0 ] && return 0
    sleep 0.05
  done
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    kill -9 "$pid" 2>/dev/null || true
  done <"$pids_file"
}
