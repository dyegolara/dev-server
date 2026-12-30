#!/usr/bin/env bash
# hc-upgrade-hold.sh - upgrade hold file shared by the host upgrade and the
# hc resume watcher. An integer expiry epoch; valid until it passes.
# shellcheck shell=bash

HC_UPGRADE_HOLD_FILE="${HC_UPGRADE_HOLD_FILE:-/config/.dev-server/hc-upgrade-hold}"
HC_UPGRADE_HOLD_TTL="${HC_UPGRADE_HOLD_TTL:-1800}"

# Prints none, active, expired, empty or unreadable for <file>.
hc_upgrade_hold_state() {
  local file="${1:-$HC_UPGRADE_HOLD_FILE}" content expiry now
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'none\n'
    return 0
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf 'unreadable\n'
    return 0
  fi
  if ! content="$(cat "$file" 2>/dev/null)"; then
    printf 'unreadable\n'
    return 0
  fi
  content="${content//[[:space:]]/}"
  if [ -z "$content" ]; then
    printf 'empty\n'
    return 0
  fi
  case "$content" in
    *[!0-9]*) printf 'unreadable\n'; return 0 ;;
  esac
  if [ "${#content}" -gt 15 ]; then
    printf 'unreadable\n'
    return 0
  fi
  expiry=$((10#$content))
  now="$(date +%s)"
  if [ "$expiry" -le "$now" ]; then
    printf 'expired\n'
  else
    printf 'active\n'
  fi
}

# True while the hold file carries an unexpired expiry.
hc_upgrade_hold_active() {
  [ "$(hc_upgrade_hold_state "${1:-$HC_UPGRADE_HOLD_FILE}")" = active ]
}

# hc_upgrade_hold_write <file> [expiry-epoch]: durable hold with an expiry.
hc_upgrade_hold_write() {
  local file="${1:-$HC_UPGRADE_HOLD_FILE}" expiry="${2:-}" dir tmp
  [ -n "$expiry" ] || expiry=$(( $(date +%s) + HC_UPGRADE_HOLD_TTL ))
  dir="$(dirname "$file")"
  mkdir -p "$dir" || return 1
  tmp="$(mktemp "$dir/.hc-upgrade-hold.XXXXXX")" || return 1
  if ! printf '%s\n' "$expiry" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod 644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file"
}

hc_upgrade_hold_clear() {
  local file="${1:-$HC_UPGRADE_HOLD_FILE}"
  rm -f "$file" 2>/dev/null || true
}
