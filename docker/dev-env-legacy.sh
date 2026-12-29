#!/usr/bin/env bash
# dev-env-legacy.sh - retire ~/.dev-env by rename (ADR-0016).
set -euo pipefail

dev_env_legacy_home() {
  printf '%s\n' "${DEVSERVER_LEGACY_HOME:-/config}"
}

dev_env_retire_legacy_file() {
  # dev_env_retire_legacy_file [home_dir]
  local home="${1:-$(dev_env_legacy_home)}"
  local src="$home/.dev-env"
  [ -e "$src" ] || return 0
  local date suffix dest n
  date="$(date -u +%Y%m%d)"
  suffix=".dev-env.legacy-${date}"
  dest="$home/$suffix"
  if [ -e "$dest" ]; then
    n=2
    while [ -e "$home/.dev-env.legacy-${date}-${n}" ]; do
      n=$((n + 1))
    done
    dest="$home/.dev-env.legacy-${date}-${n}"
  fi
  [ -e "$src" ] || return 0
  mv "$src" "$dest" || { [ ! -e "$src" ] && return 0; return 1; }
}