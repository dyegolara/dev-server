#!/usr/bin/env bash
# test-dev-server-api-skill.sh - the baked dev-server-api skill, its build and
# doctor wiring, consistency pins, and the ADR for MCP and the read token.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$DIR/docker/skill-packs/dev-server-api/SKILL.md"
ADR="$DIR/docs/adr/0023-mcp-and-read-token-for-the-settings-api.md"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

has() { # <file> <literal> <label>
  if grep -qF -- "$2" "$1" 2>/dev/null; then
    ok "$3"
  else
    bad "$3 (missing: $2)"
  fi
}

has_i() { # <file> <literal> <label>
  if grep -qiF -- "$2" "$1" 2>/dev/null; then
    ok "$3"
  else
    bad "$3 (missing: $2)"
  fi
}

echo "== skill file and frontmatter =="
if [ -f "$SKILL" ]; then
  ok "docker/skill-packs/dev-server-api/SKILL.md exists"
else
  bad "missing $SKILL"
fi
if [ -f "$SKILL" ]; then
  grep -q '^name: dev-server-api$' "$SKILL" \
    && ok "skill frontmatter names dev-server-api" \
    || bad "skill frontmatter does not name dev-server-api"
  description="$(awk '
    /^---$/ { fence++; next }
    fence == 1 && /^description:/ { sub(/^description:[ \t]*/, ""); print; exit }
  ' "$SKILL")"
  if [ -n "$description" ]; then
    ok "skill frontmatter has a non-empty description for its command"
  else
    bad "skill frontmatter description is empty"
  fi

  echo "== what an agent can read =="
  for token in get_status list_chains get_settings get_options update_settings \
    '/v1/status' '/v1/settings' '/v1/options' '/v1/chains'; do
    has "$SKILL" "$token" "skill names $token"
  done
  has "$SKILL" 'only whether a provider key exists' \
    "skill says provider keys are presence-only"
  has_i "$SKILL" 'never readable through MCP' \
    "skill says provider keys are not readable through MCP"
  has "$SKILL" 'tools/list' "skill mentions tools/list access filtering"

  echo "== read token and its limits =="
  has "$SKILL" '/run/dev-server/api-read-token' \
    "skill names the read token path"
  has "$SKILL" '/config/.dev-server/api/token' \
    "skill names the root-only admin token path"
  has "$SKILL" 'DEVSERVER_API_TOKEN' \
    "skill says the deploy env admin token wins"
  has "$SKILL" '403' "skill says changing REST routes answer 403 with the read token"
  has "$SKILL" '401' "skill says missing or wrong tokens answer 401"
  has_i "$SKILL" 'prevents accidents' \
    "skill says the read token prevents accidents"
  has_i "$SKILL" 'not a security boundary' \
    "skill says the read token is not a security boundary"
  has_i "$SKILL" 'dev user has' \
    "skill says the dev user has sudo"
  has "$SKILL" 'sudo' "skill names sudo as the boundary gap"
  if tr '\n' ' ' < "$SKILL" | tr -s ' ' | grep -qF 'The read token may live in the client config created by the registration command; the admin token and provider keys are never printed or copied into home files.'; then
    ok "skill allows the read token in the client config and keeps the admin token and provider keys out of home files"
  else
    bad "skill does not align read-token storage with client registration"
  fi
  if tr '\n' ' ' < "$SKILL" | grep -qiF 'never copy one into a file in the home'; then
    bad "skill still has a blanket home-file ban that contradicts client registration"
  else
    ok "skill has no blanket home-file ban that contradicts client registration"
  fi

  echo "== REST and MCP examples =="
  has "$SKILL" 'curl -sS http://127.0.0.1:7322/v1/settings' \
    "skill gives a REST GET example"
  has "$SKILL" 'Authorization: Bearer $(cat /run/dev-server/api-read-token)' \
    "skill authenticates examples with the read token file"
  has "$SKILL" 'http://127.0.0.1:7322/mcp' \
    "skill names the MCP endpoint URL"
  if tr '\n' ' ' < "$SKILL" | tr -s ' ' | grep -qF '`GET /mcp` and `DELETE /mcp` answer `405` before authentication'; then
    ok "skill says GET/DELETE /mcp answer 405 before authentication"
  else
    bad "skill does not state GET/DELETE /mcp answer 405 before authentication"
  fi
  has "$SKILL" '"jsonrpc":"2.0"' \
    "skill gives a JSON-RPC MCP example"
  has "$SKILL" '"tools/call"' \
    "MCP example calls a tool"

  echo "== changing settings and client registration =="
  has "$SKILL" 'only when the user asks' \
    "skill says settings change only when the user asks"
  has "$SKILL" 'does not edit agent configs' \
    "skill says agent configs are not edited"
  has "$SKILL" "Registration stores the read token in the client's config in the volume" \
    "skill says registration stores the read token in the client config in the volume"
  has "$SKILL" 'is expected: the read token prevents accidents only' \
    "skill says storing the read token in the client config is expected"
  has "$SKILL" 'claude mcp add --scope user --transport http dev-server http://127.0.0.1:7322/mcp' \
    "skill gives the Claude Code registration command"
  has "$SKILL" 'opencode mcp add --global --url http://127.0.0.1:7322/mcp' \
    "skill gives the OpenCode registration command"
  has "$SKILL" '--header "Authorization=Bearer $(cat /run/dev-server/api-read-token)" dev-server' \
    "OpenCode registration carries the read token header"
  has "$SKILL" '--header "Authorization: Bearer $(cat /run/dev-server/api-read-token)"' \
    "Claude Code registration carries the read token header"
  has "$SKILL" 'copilot mcp add --transport http' \
    "skill gives the GitHub Copilot CLI registration command"
  has "$SKILL" 'pi mcp add dev-server --url http://127.0.0.1:7322/mcp' \
    "skill gives the pi registration command"
  has "$SKILL" 'grok mcp add --transport http dev-server http://127.0.0.1:7322/mcp' \
    "skill gives the Grok Build registration command"
  has "$SKILL" 'negotiates' \
    "skill documents legacy initialize version negotiation"
fi

echo "== build, doctor, consistency and command checks cover the skill =="
has "$DIR/Dockerfile" 'test -f /opt/skill-packs/dev-server-api/SKILL.md' \
  "Dockerfile fails the build when the skill is missing"
has "$DIR/docker/doctor.sh" 'check_skill_link dev-server-api' \
  "doctor checks the api skill link"
has "$DIR/scripts/check-consistency.sh" 'dev-server-api' \
  "check-consistency pins the api skill name"
has "$DIR/scripts/check-consistency.sh" '/run/dev-server/api-read-token' \
  "check-consistency pins the read-token mirror path"
has "$DIR/scripts/check-consistency.sh" '/mcp' \
  "check-consistency pins the MCP endpoint path"
if out="$(bash "$DIR/scripts/check-consistency.sh" 2>&1)"; then
  ok "check-consistency passes with the api skill in place"
else
  bad "check-consistency failed: $out"
fi

echo "== no agent config registers the MCP server =="
for f in entrypoint.sh docker/agent-defaults.sh docker/skill-commands.sh; do
  if grep -qE 'claude mcp add|opencode mcp add|/mcp|mcpServers' "$DIR/$f" 2>/dev/null; then
    bad "$f registers the MCP server in an agent config"
  else
    ok "$f does not register the MCP server"
  fi
done

echo "== ADR records decisions 1 to 7 and amends ADR-0022 =="
if [ -f "$ADR" ]; then
  ok "docs/adr has the next free ADR number (0023)"
else
  bad "missing $ADR"
fi
if [ -f "$ADR" ]; then
  for n in 1 2 3 4 5 6 7; do
    grep -qE "^${n}\\. " "$ADR" \
      && ok "ADR has decision $n" \
      || bad "ADR is missing decision $n"
  done
  for needle in 'POST /mcp' '2026-07-28' '2025-11-25' '2025-06-18' \
    'get_status' 'list_chains' 'get_settings' 'get_options' 'update_settings' \
    'DEVSERVER_API_READ_TOKEN' '/run/dev-server/api-read-token' 'Origin' '403' \
    'sudo' 'security boundary'; do
    has "$ADR" "$needle" "ADR records $needle"
  done
  if grep -qi 'one-token' "$ADR" && grep -qF 'ADR-0022' "$ADR"; then
    ok "ADR amends the one-token part of ADR-0022"
  else
    bad "ADR does not record the one-token amendment of ADR-0022"
  fi
  flat_adr="$(tr '\n' ' ' < "$ADR" | tr -s ' ')"
  if printf '%s' "$flat_adr" | grep -qF '`GET /mcp` and `DELETE /mcp` answer `405` before authentication and before the `Origin` check'; then
    ok "ADR records GET/DELETE /mcp 405 before authentication and Origin"
  else
    bad "ADR does not record GET/DELETE /mcp 405 before authentication and Origin"
  fi
  if printf '%s' "$flat_adr" | grep -qF 'every request still'; then
    bad "ADR still claims every request needs the token"
  else
    ok "ADR no longer claims every request needs the token"
  fi
  flat_adr22="$(tr '\n' ' ' < "$DIR/docs/adr/0022-dev-server-owns-its-settings.md" | tr -s ' ')"
  if printf '%s' "$flat_adr22" | grep -qF '`GET /mcp` and `DELETE /mcp`, which answer `405` before authentication'; then
    ok "ADR-0022 status records the 405-before-authentication amendment for GET/DELETE /mcp"
  else
    bad "ADR-0022 status does not point at the 405-before-authentication amendment"
  fi
fi
echo "== ADR-0016 records the /run/dev-server traversal mode =="
pam="$DIR/docs/adr/0016-dev-env-arrives-through-pam.md"
has "$pam" 'root-owned `0711` (traverse-only)' \
  "ADR-0016 records /run/dev-server as root-owned 0711 traverse-only"
has "$pam" '/run/dev-server/api-read-token' \
  "ADR-0016 ties the mode to the dev-user-readable read token"
has "$pam" 'without `sudo`' \
  "ADR-0016 keeps the remaining files unreadable without sudo"
if grep -q 'stays root `0700`' "$pam" 2>/dev/null; then
  bad "ADR-0016 still says /run/dev-server stays root 0700"
else
  ok "ADR-0016 no longer says /run/dev-server stays root 0700"
fi
if grep -q 'stays root 0700' "$DIR/docker/hc-refresh-lock.sh" 2>/dev/null; then
  bad "hc-refresh-lock.sh still says the session env directory stays root 0700"
else
  ok "hc-refresh-lock.sh no longer says the session env directory stays root 0700"
fi
has "$ADR" 'also amends the `/run/dev-server` mode rule in ADR-0016' \
  "ADR-0023 status amends the /run/dev-server mode rule in ADR-0016"
has "$DIR/docs/adr/0022-dev-server-owns-its-settings.md" 'ADR-0023' \
  "ADR-0022 points at the amending ADR-0023"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
