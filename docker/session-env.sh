#!/usr/bin/env bash
# session-env.sh - shared session env file helpers (ADR-0016).
# The entrypoint, doctor and the hc refresh libraries source this library.
set -euo pipefail

SESSION_ENV_FILE="${SESSION_ENV_FILE:-/run/dev-server/env}"
SESSION_ENV_STATE="${SESSION_ENV_STATE:-/run/dev-server/dev-env-state.json}"

session_env_own_root_if_root() {
  [ "$(id -u)" -eq 0 ] || return 0
  chown root:root "$1" 2>/dev/null || true
}

session_env_ensure_dir() {
  mkdir -p "$(dirname "$SESSION_ENV_FILE")"
  chmod 700 "$(dirname "$SESSION_ENV_FILE")" 2>/dev/null || true
}

session_env_read_map() {
  local -n _out="$1"
  local line name val opener
  _out=()
  if [ -r "$SESSION_ENV_FILE" ]; then
    opener=(cat)
  elif command -v sudo >/dev/null 2>&1 && sudo -n test -r "$SESSION_ENV_FILE" 2>/dev/null; then
    opener=(sudo -n cat)
  else
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    name="${line%%=*}"
    val="${line#*=}"
    [ -n "$name" ] || continue
    _out["$name"]="$val"
  done < <("${opener[@]}" "$SESSION_ENV_FILE")
}

session_env_read_map_lines() {
  declare -A _m=()
  session_env_read_map _m
  local name
  for name in $(printf '%s\n' "${!_m[@]}" | sort); do
    printf '%s=%s\n' "$name" "${_m[$name]}"
  done
}

# Dev-env state file contract: field names and semantics are documented in
# docker/settings-api/dev-env-state.mjs (and ADR-0016). This library is the
# only writer (session_env_persist_state); keep the field names in sync.
session_env_state_field() {
  [ -r "$SESSION_ENV_STATE" ] || return 0
  jq -r --arg name "$1" '.[$name] // empty' "$SESSION_ENV_STATE" 2>/dev/null || true
}

# The revision whose refresh was verified.
session_env_state_hc_refresh_revision() {
  session_env_state_field hcRefreshRevision
}

# The revision whose restart succeeded, verified or not.
session_env_state_hc_restart_revision() {
  session_env_state_field hcRestartRevision
}

# Drops the per-container refresh proof at container start while keeping any
# unrelated state fields. A malformed file is removed instead.
session_env_clear_hc_revisions() {
  local tmp
  [ -e "$SESSION_ENV_STATE" ] || return 0
  tmp="${SESSION_ENV_STATE}.tmp.$$"
  if jq 'del(.hcRefreshRevision, .hcRestartRevision)' "$SESSION_ENV_STATE" >"$tmp" 2>/dev/null; then
    chmod 0600 "$tmp" 2>/dev/null || true
    session_env_own_root_if_root "$tmp"
    mv -f "$tmp" "$SESSION_ENV_STATE"
  else
    rm -f "$tmp"
    rm -f "$SESSION_ENV_STATE"
  fi
}

session_env_persist_state() {
  # session_env_persist_state [--hc-refresh N] [--hc-restart N|null]
  # Empty flag means leave that field unchanged. At least one flag is required.
  local hc_refresh_opt='' hc_restart_opt='' tmp
  while [ $# -gt 0 ]; do
    case "$1" in
      --hc-refresh) hc_refresh_opt="$2"; shift 2 ;;
      --hc-restart) hc_restart_opt="$2"; shift 2 ;;
      *) echo "session_env_persist_state: unknown argument $1" >&2; return 1 ;;
    esac
  done
  [ -n "$hc_refresh_opt" ] || [ -n "$hc_restart_opt" ] || return 1
  session_env_ensure_dir
  mkdir -p "$(dirname "$SESSION_ENV_STATE")"
  tmp="${SESSION_ENV_STATE}.tmp.$$"
  if [ ! -r "$SESSION_ENV_STATE" ]; then
    jq -nc \
      ${hc_refresh_opt:+--argjson hcRefreshRevision "$hc_refresh_opt"} \
      ${hc_restart_opt:+--argjson hcRestartRevision "$hc_restart_opt"} \
      '({}
        + (if $ARGS.named | has("hcRefreshRevision")
          then {hcRefreshRevision: ($ARGS.named["hcRefreshRevision"] | tonumber)} else {} end)
        + (if $ARGS.named | has("hcRestartRevision")
          then {hcRestartRevision: $ARGS.named["hcRestartRevision"]} else {} end))' \
      > "$tmp"
  else
    jq \
      ${hc_refresh_opt:+--argjson hcRefreshRevision "$hc_refresh_opt"} \
      ${hc_restart_opt:+--argjson hcRestartRevision "$hc_restart_opt"} \
      '
      (if $ARGS.named | has("hcRefreshRevision")
         then .hcRefreshRevision = ($ARGS.named["hcRefreshRevision"] | tonumber) else . end)
      | (if $ARGS.named | has("hcRestartRevision")
         then .hcRestartRevision = $ARGS.named["hcRestartRevision"] else . end)
      ' "$SESSION_ENV_STATE" > "$tmp"
  fi
  mv -f "$tmp" "$SESSION_ENV_STATE"
  chmod 0600 "$SESSION_ENV_STATE"
  session_env_own_root_if_root "$SESSION_ENV_STATE"
}
