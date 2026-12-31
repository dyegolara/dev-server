#!/usr/bin/env bash
# hc-resume-watcher.sh - sync hc resume record and launch saved argv (ADR-0019).
set -euo pipefail

HC_RESUME_WATCHER_LIB="${HC_RESUME_WATCHER_LIB:-/usr/local/lib/dev-server/hc-resume-record.sh}"
# shellcheck disable=SC1091
. "$HC_RESUME_WATCHER_LIB"

INTERVAL="${HC_RESUME_WATCHER_INTERVAL:-30}"
HOLD_FILE=/config/.dev-server/hc-upgrade-hold
ONCE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --once) ONCE=1 ;;
    --hold-file)
      [ "$#" -ge 2 ] || { echo "usage: hc-resume-watcher [--once] [--hold-file <path>]" >&2; exit 2; }
      HOLD_FILE="$2"
      shift ;;
    *) echo "usage: hc-resume-watcher [--once] [--hold-file <path>]" >&2; exit 2 ;;
  esac
  shift
done

declare -gA HC_RESUME_PENDING=()

loop() {
  while true; do
    hc_resume_watcher_tick HC_RESUME_PENDING "$HOLD_FILE"
    sleep "$INTERVAL"
  done
}

if [ "$ONCE" = 1 ]; then
  hc_resume_watcher_tick HC_RESUME_PENDING "$HOLD_FILE"
else
  loop
fi
