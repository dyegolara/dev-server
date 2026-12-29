#!/usr/bin/env bash
# Proves the image-owned allow-all keys for pi, Grok Build and the legacy
# Cursor CLI: a missing file is created, an existing file keeps its other
# keys, and a second run does not drift.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/docker/agent-defaults.sh"
FIX="$(mktemp -d /tmp/test-agent-defaults.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

echo "== pi =="
agent_defaults_pi_trust "$FIX/pi/settings.json" \
  && jq -e '.defaultProjectTrust == "always"' "$FIX/pi/settings.json" >/dev/null \
  && ok "pi trust is created" || bad "pi trust create"
printf '%s\n' '{"defaultModel":"x","defaultProjectTrust":"ask"}' > "$FIX/pi/settings.json"
agent_defaults_pi_trust "$FIX/pi/settings.json" \
  && jq -e '.defaultProjectTrust == "always" and .defaultModel == "x"' "$FIX/pi/settings.json" >/dev/null \
  && ok "pi trust replaces ask and keeps the model" || bad "pi trust merge"

echo "== grok =="
agent_defaults_grok_mode "$FIX/grok/config.toml" \
  && agent_defaults_grok_mode_ok "$FIX/grok/config.toml" \
  && ok "grok mode is created" || bad "grok mode create"
cat > "$FIX/grok/config.toml" <<'EOF'
[cli]
installer = "internal"
auto_update = true

[ui]
max_thoughts_width = 120
yolo = false
compact_mode = false

[privacy]
privacy_banner_acked = "2026-11-12T22:31:02Z"
EOF
agent_defaults_grok_mode "$FIX/grok/config.toml" \
  && agent_defaults_grok_mode_ok "$FIX/grok/config.toml" \
  && grep -q 'installer = "internal"' "$FIX/grok/config.toml" \
  && grep -q 'compact_mode = false' "$FIX/grok/config.toml" \
  && grep -q 'privacy_banner_acked' "$FIX/grok/config.toml" \
  && ! grep -q 'yolo = false' "$FIX/grok/config.toml" \
  && ok "grok mode keeps the other tables" || bad "grok mode merge: $(cat "$FIX/grok/config.toml")"
before="$(cat "$FIX/grok/config.toml")"
agent_defaults_grok_mode "$FIX/grok/config.toml" \
  && [ "$(cat "$FIX/grok/config.toml")" = "$before" ] \
  && ok "grok mode is idempotent" || bad "grok mode second run drifted"

echo "== cursor =="
agent_defaults_cursor_approval "$FIX/cursor/missing.json" \
  && [ ! -e "$FIX/cursor/missing.json" ] \
  && ok "cursor config is not created" || bad "cursor created a file"
mkdir -p "$FIX/cursor"
printf '%s\n' '{"approvalMode":"ask","model":{"modelId":"composer-2.5"}}' > "$FIX/cursor/cli-config.json"
agent_defaults_cursor_approval "$FIX/cursor/cli-config.json" \
  && jq -e '.approvalMode == "unrestricted" and .model.modelId == "composer-2.5"' "$FIX/cursor/cli-config.json" >/dev/null \
  && ok "cursor approvalMode is unrestricted and the model stays" || bad "cursor merge"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
