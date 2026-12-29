#!/usr/bin/env bash
# hc-resume-watcher.sh - sync hc resume record and launch saved argv (ADR-0019).
set -euo pipefail

HC_RESUME_WATCHER_LIB="${HC_RESUME_WATCHER_LIB:-/usr/local/lib/dev-server/hc-resume-record.sh}"
# shellcheck disable=SC1091
. "$HC_RESUME_WATCHER_LIB"

INTERVAL="${HC_RESUME_WATCHER_INTERVAL:-30}"

declare -gA HC_RESUME_PENDING=()

loop() {
  while true; do
    hc_resume_watcher_tick HC_RESUME_PENDING
    sleep "$INTERVAL"
  done
}

case "${1:-}" in
  --once) hc_resume_watcher_tick HC_RESUME_PENDING ;;
  "") loop ;;
  *) echo "usage: hc-resume-watcher [--once]" >&2; exit 2 ;;
esac