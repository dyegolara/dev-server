#!/usr/bin/env bash
# test-session-env.sh - shared session-env shell helpers and the dev-env state
# file contract between docker/session-env.sh and the settings API reader.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
FIX="$(mktemp -d /tmp/test-session-env.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

export SESSION_ENV_FILE="$FIX/env"
export SESSION_ENV_STATE="$FIX/dev-env-state.json"
# shellcheck disable=SC1091
. "$DIR/docker/session-env.sh"

for fn in session_env_validate_value session_env_append_line session_env_atomic_write \
  session_env_deploy_value session_env_whitelist session_env_write_from_deploy; do
  if declare -F "$fn" >/dev/null 2>&1; then
    bad "obsolete shell helper $fn is still defined"
  else
    ok "obsolete shell helper $fn removed"
  fi
done

printf '%s' $'SPACED=x y\nWITH_EQUALS=a=b\n' > "$SESSION_ENV_FILE"
declare -A read_map=()
session_env_read_map read_map
[ "${read_map[SPACED]}" = 'x y' ] && [ "${read_map[WITH_EQUALS]}" = 'a=b' ] \
  && ok "read_map loads NAME=VALUE lines including values with spaces and equals" \
  || bad "read_map contents: SPACED=${read_map[SPACED]:-} WITH_EQUALS=${read_map[WITH_EQUALS]:-}"

map_lines="$(session_env_read_map_lines)"
[ "$map_lines" = $'SPACED=x y\nWITH_EQUALS=a=b' ] \
  && ok "read_map_lines prints sorted NAME=VALUE lines" \
  || bad "read_map_lines output: $map_lines"

state_has() { jq -e "$1" "$SESSION_ENV_STATE" >/dev/null 2>&1; }

cat > "$FIX/read-state.mjs" <<'NODE'
import { pathToFileURL } from 'node:url';
const [modulePath, statePath] = process.argv.slice(2);
const mod = await import(pathToFileURL(modulePath).href);
const value = mod.readStateRestartRevision(statePath);
process.stdout.write(value === null ? 'null' : String(value));
NODE
read_restart_js() { # <state-file>
  node "$FIX/read-state.mjs" "$DIR/docker/settings-api/dev-env-state.mjs" "$1"
}

session_env_persist_state --hc-restart 3 || bad "persist restart revision failed"
state_has '.hcRestartRevision == 3 and (has("hcRefreshRevision") | not)' \
  && ok "persist_state writes hcRestartRevision only when asked" \
  || bad "state after restart persist: $(cat "$SESSION_ENV_STATE" 2>/dev/null)"
[ "$(session_env_state_hc_restart_revision)" = 3 ] \
  && ok "state_hc_restart_revision reads hcRestartRevision" \
  || bad "state_hc_restart_revision: $(session_env_state_hc_restart_revision)"
[ -z "$(session_env_state_hc_refresh_revision)" ] \
  && ok "hcRefreshRevision stays absent until verification" \
  || bad "hcRefreshRevision unexpectedly present"

session_env_persist_state --hc-refresh 3 || bad "persist refresh revision failed"
state_has '.hcRefreshRevision == 3 and .hcRestartRevision == 3' \
  && ok "persist_state keeps hcRestartRevision while setting hcRefreshRevision" \
  || bad "state after refresh persist: $(cat "$SESSION_ENV_STATE" 2>/dev/null)"
[ "$(session_env_state_hc_refresh_revision)" = 3 ] \
  && ok "state_hc_refresh_revision reads hcRefreshRevision" \
  || bad "state_hc_refresh_revision: $(session_env_state_hc_refresh_revision)"
[ "$(read_restart_js "$SESSION_ENV_STATE")" = 3 ] \
  && ok "JS state contract reads the hcRestartRevision written by shell" \
  || bad "JS state contract read: $(read_restart_js "$SESSION_ENV_STATE")"

session_env_persist_state --hc-restart null || bad "clear restart revision failed"
state_has '.hcRestartRevision == null and .hcRefreshRevision == 3' \
  && ok "persist_state --hc-restart null clears the restart field" \
  || bad "state after restart clear: $(cat "$SESSION_ENV_STATE" 2>/dev/null)"
[ "$(read_restart_js "$SESSION_ENV_STATE")" = null ] \
  && ok "JS state contract treats cleared hcRestartRevision as null" \
  || bad "JS state contract read after clear: $(read_restart_js "$SESSION_ENV_STATE")"

printf '{"revision":5,"hcRestartRevision":2}\n' > "$SESSION_ENV_STATE"
session_env_persist_state --hc-refresh 4 || bad "persist over existing state failed"
state_has '.revision == 5 and .hcRestartRevision == 2 and .hcRefreshRevision == 4' \
  && ok "persist_state keeps unrelated state fields and existing restart revision" \
  || bad "state after merge: $(cat "$SESSION_ENV_STATE" 2>/dev/null)"
[ "$(read_restart_js "$SESSION_ENV_STATE")" = 2 ] \
  && ok "JS state contract reads restart revision beside refresh revision" \
  || bad "JS state contract read beside refresh: $(read_restart_js "$SESSION_ENV_STATE")"

printf '{"hcRefreshRevision":1}\n' > "$FIX/state-refresh-only.json"
[ "$(read_restart_js "$FIX/state-refresh-only.json")" = null ] \
  && ok "JS state contract ignores hcRefreshRevision when reading restart revision" \
  || bad "JS state contract used refresh field as restart"

printf 'not json\n' > "$FIX/state-bad.json"
[ "$(read_restart_js "$FIX/state-bad.json")" = null ] \
  && ok "JS state contract reads malformed state as no restart revision" \
  || bad "JS state contract accepted malformed state"

printf '{"hcRestartRevision":"bad"}\n' > "$FIX/state-string.json"
[ "$(read_restart_js "$FIX/state-string.json")" = null ] \
  && ok "JS state contract ignores non-integer restart revision" \
  || bad "JS state contract accepted non-integer restart value"

[ "$(read_restart_js "$FIX/state-missing.json")" = null ] \
  && ok "JS state contract reads missing state file as no restart revision" \
  || bad "JS state contract on missing file"

printf '{"revision":5,"hcRefreshRevision":4,"hcRestartRevision":2,"other":"keep"}\n' > "$SESSION_ENV_STATE"
session_env_clear_hc_revisions
state_has '.revision == 5 and .other == "keep" and (has("hcRefreshRevision") | not) and (has("hcRestartRevision") | not)' \
  && ok "clear_hc_revisions removes both hc revisions and keeps other state" \
  || bad "clear_hc_revisions state: $(cat "$SESSION_ENV_STATE" 2>/dev/null)"
clear_line="$(grep -n 'session_env_clear_hc_revisions' "$DIR/entrypoint.sh" 2>/dev/null | head -1 | cut -d: -f1)"
api_line="$(grep -n '^start_settings_api ' "$DIR/entrypoint.sh" 2>/dev/null | head -1 | cut -d: -f1)"
[ -n "$clear_line" ] && [ -n "$api_line" ] && [ "$clear_line" -lt "$api_line" ] \
  && ok "entrypoint clears hc revisions before starting the settings API" \
  || bad "entrypoint clear line=${clear_line:-none} api line=${api_line:-none}"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
