#!/usr/bin/env bash
# hc-upgrade-hold.sh - upgrade hold file shared by the host upgrade and the
# hc resume watcher. One line: <expiry-epoch> <owner>, valid until it passes.
# shellcheck shell=bash

# The hold path is fixed inside the container; callers pass an explicit path
# for host volumes and tests.

# hc_upgrade_hold_format <expiry-epoch> <owner>: one hold line.
hc_upgrade_hold_format() {
  local expiry="${1:-}" owner="${2:-}"
  case "$expiry" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${#expiry}" -le 15 ] || return 1
  [ -n "$owner" ] || return 1
  case "$owner" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  printf '%s %s\n' "$expiry" "$owner"
}

# hc_upgrade_hold_parse [file]: sets HC_UPGRADE_HOLD_STATE (none, active,
# expired, empty or unreadable), HC_UPGRADE_HOLD_EXPIRY,
# HC_UPGRADE_HOLD_OWNER and HC_UPGRADE_HOLD_READ_ERROR, and prints the state.
# A line without a valid owner is unreadable.
hc_upgrade_hold_parse() {
  local file="${1:-/config/.dev-server/hc-upgrade-hold}" content expiry owner now
  HC_UPGRADE_HOLD_STATE=none
  HC_UPGRADE_HOLD_EXPIRY=""
  HC_UPGRADE_HOLD_OWNER=""
  HC_UPGRADE_HOLD_READ_ERROR=0
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'none\n'
    return 0
  fi
  if [ ! -f "$file" ]; then
    HC_UPGRADE_HOLD_STATE=unreadable
    printf 'unreadable\n'
    return 0
  fi
  if [ ! -r "$file" ]; then
    HC_UPGRADE_HOLD_STATE=unreadable
    HC_UPGRADE_HOLD_READ_ERROR=1
    printf 'unreadable\n'
    return 0
  fi
  if ! content="$(cat -- "$file" 2>/dev/null)"; then
    HC_UPGRADE_HOLD_STATE=unreadable
    HC_UPGRADE_HOLD_READ_ERROR=1
    printf 'unreadable\n'
    return 0
  fi
  if [ -z "$content" ]; then
    HC_UPGRADE_HOLD_STATE=empty
    printf 'empty\n'
    return 0
  fi
  case "$content" in
    *$'\n'*)
      HC_UPGRADE_HOLD_STATE=unreadable
      printf 'unreadable\n'
      return 0 ;;
  esac
  if [[ ! "$content" =~ ^([0-9]{1,15})\ ([A-Za-z0-9._-]+)$ ]]; then
    HC_UPGRADE_HOLD_STATE=unreadable
    printf 'unreadable\n'
    return 0
  fi
  expiry="${BASH_REMATCH[1]}"
  owner="${BASH_REMATCH[2]}"
  HC_UPGRADE_HOLD_EXPIRY=$((10#$expiry))
  HC_UPGRADE_HOLD_OWNER="$owner"
  now="$(date +%s)"
  if [ "$HC_UPGRADE_HOLD_EXPIRY" -le "$now" ]; then
    HC_UPGRADE_HOLD_STATE=expired
    printf 'expired\n'
  else
    HC_UPGRADE_HOLD_STATE=active
    printf 'active\n'
  fi
}

# True while the hold file carries an unexpired expiry.
hc_upgrade_hold_active() {
  hc_upgrade_hold_parse "${1:-/config/.dev-server/hc-upgrade-hold}" >/dev/null
  [ "$HC_UPGRADE_HOLD_STATE" = active ]
}

# hc_upgrade_hold_write <file> <line>: durable write of a formatter line.
hc_upgrade_hold_write() {
  local file="${1:-/config/.dev-server/hc-upgrade-hold}" line="${2:-}" dir tmp
  [ -n "$line" ] || return 1
  dir="$(dirname "$file")"
  mkdir -p "$dir" || return 1
  tmp="$(mktemp "$dir/.hc-upgrade-hold.XXXXXX")" || return 1
  if ! printf '%s\n' "$line" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod 644 "$tmp" 2>/dev/null || true
  if [ -d "$file" ]; then
    rm -f "$tmp"
    printf 'target is a directory\n' >&2
    return 1
  fi
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}
