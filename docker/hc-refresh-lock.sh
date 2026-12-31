#!/usr/bin/env bash
# hc-refresh-lock.sh - dev-env hc refresh vs resume watcher coordination (ADR-0016).
set -euo pipefail

# Under /config so the dev-user resume watcher can open the lock for a non-blocking
# flock probe. The session env directory is root-owned 0711 (traverse-only).
HC_REFRESH_LOCK_FILE="${HC_REFRESH_LOCK_FILE:-/config/.dev-server/hc-refresh-v2.lock}"

# Prints the holder pids from <proc_root>/locks for FLOCK WRITE locks on the
# lock file's inode. Returns 1 when the lock's inode cannot be resolved.
_hc_refresh_lock_flock_write_pids() {
  local lock="$1" proc_root="${2:-/proc}" ino
  ino="$(stat -c '%i' "$lock" 2>/dev/null || true)"
  if [ -z "$ino" ]; then
    ino="$(ls -i "$lock" 2>/dev/null | awk '{print $1}' || true)"
  fi
  [ -n "$ino" ] || return 1
  awk -v ino="$ino" '
    $2 == "FLOCK" && $4 == "WRITE" && $6 ~ (":" ino "$") { print $5 }
  ' "$proc_root/locks" 2>/dev/null
}

_hc_refresh_lock_held_via_proc() {
  local lock="$1" pids
  pids="$(_hc_refresh_lock_flock_write_pids "$lock")" || return 1
  [ -n "$pids" ]
}

_hc_refresh_lock_held_by_open_fd() {
  local lock="$1" proc_root="${2:-/proc}" target link fd
  target="$(readlink -f "$lock" 2>/dev/null || printf '%s' "$lock")"
  for fd in "$proc_root"/[0-9]*/fd/*; do
    [ -L "$fd" ] || continue
    link="$(readlink "$fd" 2>/dev/null || continue)"
    link="${link% (deleted)}"
    [ "$link" = "$target" ] || continue
    return 0
  done
  return 1
}

# Prints the holder pid when /proc/locks shows a FLOCK WRITE on the lock whose
# holder pid is gone while a live process still has the lock file open (the
# inherited-fd signature). Returns 1 when no inherited-fd lock exists.
_hc_refresh_lock_inherited_fd_pid() {
  local lock="$1" proc_root="${2:-/proc}" pid
  while IFS= read -r pid; do
    case "$pid" in ''|-1|*[!0-9]*) continue ;; esac
    [ -d "$proc_root/$pid" ] && continue
    if _hc_refresh_lock_held_by_open_fd "$lock" "$proc_root"; then
      printf '%s\n' "$pid"
      return 0
    fi
    return 1
  done < <(_hc_refresh_lock_flock_write_pids "$lock" "$proc_root" || true)
  return 1
}

# Prints the refresh-lock probe outcome: free (opened and took the flock),
# held (flock busy), or unopenable (could not open read-write).
_hc_refresh_lock_probe() {
  local lock="$1"
  # Probe in one subshell so the caller and any hc process it starts never
  # inherit the lock's open file description.
  (
    exec 9<>"$lock" || { printf '%s\n' unopenable; exit 0; }
    flock -n 9 || { printf '%s\n' held; exit 0; }
    printf '%s\n' free
  ) 2>/dev/null
}

# True when another process holds the refresh flock (watcher must skip hc client I/O).
hc_refresh_lock_active() {
  local lock="$HC_REFRESH_LOCK_FILE" outcome
  outcome="$(_hc_refresh_lock_probe "$lock" || true)"
  case "$outcome" in
    free) return 1 ;;
    unopenable)
      # Cannot open RW (e.g. root:root 0644 after root sync). Treat as held only when
      # /proc/locks shows a WRITE flock on this inode; an idle file does not block.
      if ! [ -e "$lock" ]; then
        return 1
      fi
      if _hc_refresh_lock_held_via_proc "$lock"; then
        return 0
      fi
      # Readable but not openable RW with no flock: idle root-owned file after sync.
      if [ -r "$lock" ]; then
        return 1
      fi
      if _hc_refresh_lock_held_by_open_fd "$lock"; then
        return 0
      fi
      # Unreadable idle lock with no active holder does not block the watcher.
      return 1
      ;;
    *) return 0 ;;
  esac
}

# Run a command while holding the refresh lock; exit status is the command's.
hc_refresh_lock_with() {
  local lock="$HC_REFRESH_LOCK_FILE"
  mkdir -p "$(dirname "$lock")"
  chmod 700 "$(dirname "$lock")" 2>/dev/null || true
  (
    set +e
    flock -x 9 || exit 0
    # Close the lock descriptor for the wrapped command: any core or daemon it
    # spawns must not inherit the flock's open file description.
    "$@" 9>&-
  ) 9>>"$lock" || true
  return 0
}