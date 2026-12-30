#!/usr/bin/env bash
# test-settings-mcp.sh - Settings API MCP endpoint: protocol generations,
# JSON-RPC frame handling, auth, Origin refusal, get_status parity and log
# redaction.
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
FIX="$(mktemp -d /tmp/test-settings-mcp.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

NODE_BIN="$(command -v node)"
export HOME="$FIX/home"
unset DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_VERSION \
  DEVSERVER_VERSION_FILE SETTINGS_API_HOST SETTINGS_API_PORT \
  GH_TOKEN GITHUB_TOKEN GEMINI_API_KEY CLAUDE_CODE_OAUTH_TOKEN \
  ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY OPENCODE_API_KEY \
  XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY \
  COPILOT_PROVIDER_BASE_URL COPILOT_PROVIDER_TYPE COPILOT_PROVIDER_API_KEY \
  COPILOT_MODEL PI_MODEL PI_PROVIDER PI_REASONING_LEVEL \
  DEV_ENV_PROVIDER DEV_ENV_AGENT_GRILL DEV_ENV_MODEL_DEV_FLOW \
  DEV_ENV_MODEL_FALLBACK_1_GRILL 2>/dev/null || true

mkdir -p "$HOME" "$FIX/run" "$FIX/req" "$FIX/cleanbin" "$FIX/proc"
for tool in opencode pi grok claude copilot hermes codex; do
  printf '#!/bin/sh\nexit 1\n' > "$FIX/cleanbin/$tool"
  chmod 755 "$FIX/cleanbin/$tool"
done
cat > "$FIX/hc-ok" <<'SH'
#!/bin/sh
case "${1:-}" in
  ls) printf '{"terminals":[]}\n'; exit 0 ;;
  *) exit 1 ;;
esac
SH
chmod 755 "$FIX/hc-ok"
printf '2.5.0\n' > "$FIX/version"

ADMIN_MARKER='admin-marker-fixture-96'
READ_MARKER='read-marker-fixture-96'
WRONG_MARKER='wrong-marker-fixture-96'
ARG_MARKER='argument-marker-fixture-96'
BODY_MARKER='body-marker-fixture-96'
UNKNOWN_MARKER='unknown-tool-marker-fixture-96'
SENSITIVE+=("$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
  "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER")

# ---- HTTP helpers -----------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_server() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    PATH="$FIX/cleanbin:/usr/bin:/bin" \
    SETTINGS_API_HC_TIMEOUT_MS=500 SETTINGS_API_HC_RETRY_MS=60000 \
    "$@" \
    -- \
    --volume-root "$root" \
    --version-file "$FIX/version" \
    --entrypoint "$DIR/entrypoint.sh" \
    --status-file "$FIX/run/settings-api-status.json" \
    --session-env-file "$FIX/run/env" \
    --session-env-state "$FIX/run/dev-env-state.json" \
    --hc-refresh-lock-file "$FIX/run/hc-refresh-v2.lock" \
    --read-token-mirror-file "$FIX/run/api-read-token" \
    --models-dev-url "http://127.0.0.1:9/api.json" \
    --cli-timeout-ms 200 \
    --models-dev-timeout-ms 200 \
    --chains-proc-root "$FIX/proc" \
    --chains-hc-timeout-ms 300 \
    --cache-ttl-ms 60000 \
    --test-harness --hc-binary "$FIX/hc-ok"
}

HTTP_CODE=""
HTTP_BODY="$FIX/http.body"
HTTP_HEADERS="$FIX/http.headers"
http_request() { # <method> <path> <auth-or-dash> <body-literal-or-file-or-empty> [header...]
  local method="$1" path="$2" auth="$3" body="${4:-}"
  shift 4
  local -a args=(-sS -D "$HTTP_HEADERS" -o "$HTTP_BODY" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$body" ]; then
    if [ -f "$body" ]; then
      args+=(-H 'Content-Type: application/json' --data-binary "@$body")
    else
      args+=(-H 'Content-Type: application/json' --data-binary "$body")
    fi
  fi
  local h
  for h in "$@"; do args+=(-H "$h"); done
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
}

body_size() { wc -c < "$HTTP_BODY" | tr -d ' '; }
header_value() { # <header-name>
  grep -i "^$1:" "$HTTP_HEADERS" 2>/dev/null | tail -1 | tr -d '\r' | sed 's/^[^:]*:[[:space:]]*//'
}
no_session_header() {
  [ -z "$(header_value Mcp-Session-Id)" ] \
    && ok "$1: no session id issued" \
    || bad "$1: response carried Mcp-Session-Id $(header_value Mcp-Session-Id)"
}
json_content_type() {
  case "$(header_value Content-Type)" in
    application/json*) ok "$1: JSON response content type" ;;
    text/event-stream*) bad "$1: answered with SSE" ;;
    *) bad "$1: unexpected content type '$(header_value Content-Type)'" ;;
  esac
}

no_secret_in() { # <label> <file> <secret...>
  local label="$1" file="$2" secret leaked=0
  shift 2
  for secret in "$@"; do
    [ -n "$secret" ] || continue
    grep -qF -- "$secret" "$file" 2>/dev/null && leaked=1
  done
  [ "$leaked" -eq 0 ] && ok "$label" || bad "$label"
}

compare_rest_mcp() { # <label> <rest-file> <mcp-file>
  if jq -e -n --slurpfile rest "$2" --slurpfile mcp "$3" \
    '$rest[0] == $mcp[0].result.structuredContent' >/dev/null 2>&1; then
    ok "$1"
  else
    bad "$1: rest=$(head -c 200 "$2" 2>/dev/null) mcp=$(head -c 200 "$3" 2>/dev/null)"
  fi
}

check_tool_shape() { # <label> <tools-response-file>
  jq -e '
    ([.result.tools[] | select(.name == "get_status")] | length) == 1
    and ([.result.tools[] | select(.name == "get_status")][0]
      | .description | type == "string" and length > 0 and length <= 200)
    and ([.result.tools[] | select(.name == "get_status")][0]
      | .inputSchema.type == "object" and (.inputSchema.properties | type) == "object")
    and ([.result.tools[] | select(.name == "get_status")][0]
      | .annotations.readOnlyHint == true)
  ' "$2" >/dev/null 2>&1 \
    && ok "$1" \
    || bad "$1: $(head -c 300 "$2" 2>/dev/null)"
}

# ---- request fixtures -------------------------------------------------------
META_MODERN='"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}'

cat > "$FIX/req/discover.json" <<JSON
{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{$META_MODERN}}}
JSON
cat > "$FIX/req/tools-list-modern.json" <<JSON
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{$META_MODERN}}}
JSON
jq -n --arg arg "$ARG_MARKER" --arg body "$BODY_MARKER" '{
  jsonrpc: "2.0", id: 3, method: "tools/call",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    },
    name: "get_status",
    arguments: { probe: $arg, note: $body }
  }
}' > "$FIX/req/get-status-modern.json"
cat > "$FIX/req/get-status-modern-clean.json" <<JSON
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"_meta":{$META_MODERN},"name":"get_status","arguments":{}}}
JSON
cat > "$FIX/req/tools-list-legacy.json" <<'JSON'
{"jsonrpc":"2.0","id":10,"method":"tools/list"}
JSON
cat > "$FIX/req/get-status-legacy.json" <<'JSON'
{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"get_status","arguments":{}}}
JSON
cat > "$FIX/req/initialized.json" <<'JSON'
{"jsonrpc":"2.0","method":"notifications/initialized"}
JSON
cat > "$FIX/req/modern-notification.json" <<'JSON'
{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}
JSON
jq -n --arg tool "no_such_${UNKNOWN_MARKER}" '{
  jsonrpc: "2.0", id: 12, method: "tools/call",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    },
    name: $tool,
    arguments: { probe: "unknown-tool-probe" }
  }
}' > "$FIX/req/unknown-tool-modern.json"
jq -n --arg tool "no_such_${UNKNOWN_MARKER}" '{
  jsonrpc: "2.0", id: 13, method: "tools/call",
  params: { name: $tool, arguments: {} }
}' > "$FIX/req/unknown-tool-legacy.json"
jq -n '{
  jsonrpc: "2.0", id: 14, method: "tools/list",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "1900-01-01",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}' > "$FIX/req/unsupported-modern.json"
jq -n '{
  jsonrpc: "2.0", id: 15, method: "initialize",
  params: {
    protocolVersion: "1900-01-01",
    capabilities: {},
    clientInfo: { name: "fixture", version: "1" }
  }
}' > "$FIX/req/unsupported-initialize.json"
jq -n '{
  jsonrpc: "2.0", id: 16, method: "tools/list",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}' > "$FIX/req/version-mismatch.json"
jq -n '{
  jsonrpc: "2.0", id: 17, method: "initialize",
  params: {
    protocolVersion: "2025-11-25",
    capabilities: {},
    clientInfo: { name: "fixture", version: "1" }
  }
}' > "$FIX/req/initialize-mismatch.json"
jq -n '{
  jsonrpc: "2.0", id: 18, method: "tools/list",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28"
    }
  }
}' > "$FIX/req/missing-capabilities.json"
jq -n --arg arg "$ARG_MARKER" '{
  jsonrpc: "2.0", id: 19, method: "tools/call",
  params: {
    _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    },
    name: "get_status",
    arguments: { probe: $arg }
  }
}' > "$FIX/req/name-mismatch.json"
"$NODE_BIN" -e 'process.stdout.write(JSON.stringify({jsonrpc:"2.0",id:20,method:"tools/list",pad:"x".repeat(65536)}))' \
  > "$FIX/req/oversized.json"

# ---- 0. source shape: built-ins only ---------------------------------------
echo "== MCP module uses Node built-ins only =="
[ -r "$DIR/docker/settings-api/mcp.mjs" ] \
  && "$NODE_BIN" --check "$DIR/docker/settings-api/mcp.mjs" \
  && ok "mcp.mjs exists and parses" \
  || bad "mcp.mjs missing or invalid"
if grep -hE "^import .* from ['\"]" "$DIR"/docker/settings-api/*.mjs 2>/dev/null \
  | grep -vE "from ['\"](node:|\./)" | grep -q .; then
  bad "settings API has a non-built-in import"
else
  ok "settings API imports Node built-ins and relative modules only"
fi
if grep -rqiE '@modelcontextprotocol|mcp-sdk|modelcontextprotocol/sdk' "$DIR/docker/settings-api" 2>/dev/null; then
  bad "settings API cites an MCP SDK dependency"
else
  ok "settings API does not use an MCP SDK"
fi

# ---- 1. endpoint auth, Origin refusal and 405 methods ----------------------
echo "== MCP auth, Origin refusal and method handling =="
ROOT1="$FIX/vol-main"
LOG1="$FIX/api-main.log"
if start_server "$ROOT1" "$LOG1" \
  DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
  DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then

  http_request POST /mcp - "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "POST /mcp without token -> 401 with empty body" \
    || bad "POST /mcp without token: code=$HTTP_CODE size=$(body_size)"

  http_request POST /mcp "$WRONG_MARKER" "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "POST /mcp with wrong token -> 401 with empty body" \
    || bad "POST /mcp wrong token: code=$HTTP_CODE size=$(body_size)"

  http_request GET /mcp - "" 
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "GET /mcp without token -> 401 with empty body" \
    || bad "GET /mcp without token: code=$HTTP_CODE size=$(body_size)"

  http_request GET /mcp "$READ_MARKER" "" 
  [ "$HTTP_CODE" = 405 ] \
    && ok "GET /mcp with token -> 405" \
    || bad "GET /mcp: code=$HTTP_CODE body=$(head -c 120 "$HTTP_BODY" 2>/dev/null)"

  http_request DELETE /mcp "$ADMIN_MARKER" "" 
  [ "$HTTP_CODE" = 405 ] \
    && ok "DELETE /mcp with token -> 405" \
    || bad "DELETE /mcp: code=$HTTP_CODE body=$(head -c 120 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/tools-list-modern.json" \
    'Origin: http://example.test' \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 403 ] \
    && ok "POST /mcp with Origin -> 403" \
    || bad "POST /mcp with Origin: code=$HTTP_CODE"

  http_request GET /mcp "$ADMIN_MARKER" "" 'Origin: http://example.test'
  [ "$HTTP_CODE" = 403 ] \
    && ok "GET /mcp with Origin -> 403" \
    || bad "GET /mcp with Origin: code=$HTTP_CODE"

  http_request POST /mcp - "$FIX/req/tools-list-modern.json" \
    'Origin: http://example.test' \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 403 ] \
    && ok "POST /mcp with Origin and no token -> 403" \
    || bad "POST /mcp with Origin and no token: code=$HTTP_CODE"

  # ---- 2. legacy initialize handshakes ------------------------------------
  echo "== legacy initialize handshakes =="
  for version in 2025-11-25 2025-06-18; do
    jq -n --arg v "$version" '{
      jsonrpc: "2.0", id: 30, method: "initialize",
      params: {
        protocolVersion: $v,
        capabilities: {},
        clientInfo: { name: "fixture-client", version: "1.0.0" }
      }
    }' > "$FIX/req/init-$version.json"

    http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/init-$version.json"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e --arg v "$version" '
        .jsonrpc == "2.0" and .id == 30
        and .result.protocolVersion == $v
        and (.result.resultType == null)
        and (.result.capabilities.tools | type) == "object"
        and (.result.serverInfo.name | type) == "string"
        and (.result.serverInfo.version | type) == "string"
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "initialize $version negotiates the same version" \
      || bad "initialize $version: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
    json_content_type "initialize $version"
    no_session_header "initialize $version"

    http_request POST /mcp "$READ_MARKER" "$FIX/req/initialized.json" \
      "MCP-Protocol-Version: $version" 'Mcp-Session-Id: ignored-session-fixture'
    [ "$HTTP_CODE" = 202 ] && [ "$(body_size)" = 0 ] \
      && ok "$version notifications/initialized -> 202 with no body" \
      || bad "$version initialized notification: code=$HTTP_CODE size=$(body_size)"

    http_request POST /mcp "$READ_MARKER" "$FIX/req/tools-list-legacy.json" \
      "MCP-Protocol-Version: $version" 'Mcp-Session-Id: ignored-session-fixture'
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '.result.resultType == null and (.result.tools | type) == "array"' "$HTTP_BODY" >/dev/null 2>&1 \
      && cp "$HTTP_BODY" "$FIX/tools-legacy-$version.json" \
      && ok "$version tools/list works without a session id" \
      || bad "$version tools/list: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
    json_content_type "$version tools/list"
    no_session_header "$version tools/list"
    check_tool_shape "$version tools/list get_status shape" "$FIX/tools-legacy-$version.json"

    http_request POST /mcp "$READ_MARKER" "$FIX/req/unknown-tool-legacy.json" \
      "MCP-Protocol-Version: $version"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '.error.code == -32602 and (.error.message | contains("Unknown tool"))' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "$version unknown tool -> JSON-RPC -32602" \
      || bad "$version unknown tool: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
  done

  # ---- 3. modern 2026-07-28 protocol --------------------------------------
  echo "== modern 2026-07-28 protocol =="
  http_request POST /mcp "$READ_MARKER" "$FIX/req/discover.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: server/discover' \
    'Accept: application/json, text/event-stream'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .result.resultType == "complete"
      and (.result.supportedVersions | index("2026-07-28") != null)
      and (.result.capabilities.tools | type) == "object"
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "2026-07-28 server/discover answers capabilities and versions" \
    || bad "server/discover: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
  json_content_type "server/discover"
  no_session_header "server/discover"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list' \
    'Accept: application/json, text/event-stream'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.result.resultType == "complete"' "$HTTP_BODY" >/dev/null 2>&1 \
    && cp "$HTTP_BODY" "$FIX/tools-modern.json" \
    && ok "2026-07-28 tools/list answers a complete result" \
    || bad "2026-07-28 tools/list: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
  json_content_type "2026-07-28 tools/list"
  no_session_header "2026-07-28 tools/list"
  check_tool_shape "2026-07-28 tools/list get_status shape" "$FIX/tools-modern.json"

  http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 200 ] && jq -e '.result.tools | length >= 1' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token accepts modern tools/list" \
    || bad "admin tools/list: code=$HTTP_CODE"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/modern-notification.json" \
    'MCP-Protocol-Version: 2026-07-28'
  [ "$HTTP_CODE" = 202 ] && [ "$(body_size)" = 0 ] \
    && ok "2026-07-28 notification -> 202 with no body" \
    || bad "2026-07-28 notification: code=$HTTP_CODE size=$(body_size)"

  # ---- 4. version errors and header validation ----------------------------
  echo "== version negotiation and header validation =="
  http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/unsupported-initialize.json"
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '
      .id == 15 and .error.code == -32022
      and .error.data.requested == "1900-01-01"
      and (.error.data.supported | index("2026-07-28") != null)
      and (.error.data.supported | index("2025-11-25") != null)
      and (.error.data.supported | index("2025-06-18") != null)
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "legacy initialize with unsupported version -> -32022 with supported list" \
    || bad "unsupported initialize: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/unsupported-modern.json" \
    'MCP-Protocol-Version: 1900-01-01' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '
      .id == 14 and .error.code == -32022
      and .error.data.requested == "1900-01-01"
      and (.error.data.supported | index("2026-07-28") != null)
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "modern request with unsupported version -> -32022 with supported list" \
    || bad "unsupported modern: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/version-mismatch.json" \
    'MCP-Protocol-Version: 2025-11-25' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '.id == 16 and .error.code == -32020' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "protocol-version header/body mismatch -> 400 -32020" \
    || bad "protocol-version mismatch: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/initialize-mismatch.json" \
    'MCP-Protocol-Version: 2025-06-18'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '.id == 17 and .error.code == -32020' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "legacy initialize header/body version mismatch -> 400 -32020" \
    || bad "initialize mismatch: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '.error.code == -32020' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "modern request missing Mcp-Method -> 400 -32020" \
    || bad "missing Mcp-Method: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/name-mismatch.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: not_get_status'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '.error.code == -32020' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "modern request with mismatched Mcp-Name -> 400 -32020" \
    || bad "Mcp-Name mismatch: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/missing-capabilities.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 400 ] \
    && jq -e '.error.code == -32602' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "modern request missing clientCapabilities -> 400 -32602" \
    || bad "missing clientCapabilities: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  # ---- 5. malformed JSON, oversized body, unknown tool --------------------
  echo "== malformed body, oversized body and unknown tool =="
  http_request POST /mcp "$READ_MARKER" '{bad json'
  [ "$HTTP_CODE" = 400 ] \
    && ok "malformed JSON body -> 400" \
    || bad "malformed JSON: code=$HTTP_CODE"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/oversized.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 413 ] \
    && ok "body over 64 KiB -> 413" \
    || bad "oversized body: code=$HTTP_CODE size=$(wc -c < "$FIX/req/oversized.json")"

  jq -n --arg tool "no_such_${UNKNOWN_MARKER}" '{
    jsonrpc: "2.0", id: 12, method: "tools/call",
    params: {
      _meta: {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": {}
      },
      name: $tool,
      arguments: {}
    }
  }' > "$FIX/req/unknown-tool-modern.json"
  http_request POST /mcp "$READ_MARKER" "$FIX/req/unknown-tool-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' \
    "Mcp-Name: no_such_${UNKNOWN_MARKER}"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.id == 12 and .error.code == -32602 and (.error.message | contains("Unknown tool"))' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "unknown tool -> JSON-RPC error -32602" \
    || bad "unknown tool modern: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

  # ---- 6. get_status matches REST for the same state ----------------------
  echo "== get_status matches GET /v1/status =="
  http_request PATCH /v1/settings "$ADMIN_MARKER" \
    '{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}'
  [ "$HTTP_CODE" = 200 ] \
    && ok "admin PATCH sets state for status comparison" \
    || bad "fixture PATCH failed: code=$HTTP_CODE body=$(head -c 200 "$HTTP_BODY" 2>/dev/null)"

  # Let the background hc refresh settle so REST and MCP observe one state.
  settle=0
  for _ in $(seq 1 100); do
    http_request GET /v1/status "$READ_MARKER" ""
    state="$(jq -r '.hcRefresh.state // empty' "$HTTP_BODY" 2>/dev/null)"
    if [ -n "$state" ] && [ "$state" != "pending" ]; then settle=1; break; fi
    sleep 0.05
  done
  [ "$settle" -eq 1 ] \
    && ok "hc refresh state settled before status comparison" \
    || bad "hc refresh state did not settle: $(cat "$HTTP_BODY" 2>/dev/null)"

  http_request GET /v1/status "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-status.json" \
    && ok "GET /v1/status answers 200 for comparison" \
    || bad "GET /v1/status: code=$HTTP_CODE"
  jq -e '.ok == true and .savedRevision == 1' "$FIX/rest-status.json" >/dev/null 2>&1 \
    && ok "GET /v1/status reflects saved state" \
    || bad "status fixture: $(cat "$FIX/rest-status.json" 2>/dev/null)"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/get-status-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: get_status'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .id == 3 and .result.resultType == "complete" and .result.isError == false
      and (.result.content[0].type == "text")
      and ((.result.content[0].text | fromjson) == .result.structuredContent)
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && cp "$HTTP_BODY" "$FIX/mcp-status-modern.json" \
    && ok "2026-07-28 get_status returns content and structuredContent" \
    || bad "modern get_status: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
  json_content_type "2026-07-28 get_status"
  no_session_header "2026-07-28 get_status"
  compare_rest_mcp "modern get_status structuredContent matches GET /v1/status" \
    "$FIX/rest-status.json" "$FIX/mcp-status-modern.json"

  for version in 2025-11-25 2025-06-18; do
    http_request POST /mcp "$READ_MARKER" "$FIX/req/get-status-legacy.json" \
      "MCP-Protocol-Version: $version"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '
        .id == 11 and .result.resultType == null and .result.isError == false
        and ((.result.content[0].text | fromjson) == .result.structuredContent)
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && cp "$HTTP_BODY" "$FIX/mcp-status-$version.json" \
      && ok "$version get_status returns a compatible tool result" \
      || bad "$version get_status: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
    compare_rest_mcp "$version get_status structuredContent matches GET /v1/status" \
      "$FIX/rest-status.json" "$FIX/mcp-status-$version.json"
  done

  http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/get-status-modern-clean.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: get_status'
  [ "$HTTP_CODE" = 200 ] && jq -e '.result.isError == false' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin token accepts get_status" \
    || bad "admin get_status: code=$HTTP_CODE"

  # ---- 7. log redaction ---------------------------------------------------
  echo "== logs carry no token, body or tool argument =="
  no_secret_in "main API log carries no token, request body or tool argument" \
    "$LOG1" "$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
    "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER"
  stop_api
fi

# ---- 8. degraded database parity ------------------------------------------
echo "== get_status matches GET /v1/status on a corrupt database =="
ROOTD="$FIX/vol-corrupt"
mkdir -p "$ROOTD/.dev-server/api"
chmod 700 "$ROOTD/.dev-server/api"
printf 'not a sqlite database fixture 96\n' > "$ROOTD/.dev-server/api/settings.db"
chmod 600 "$ROOTD/.dev-server/api/settings.db"
LOGD="$FIX/api-corrupt.log"
if start_server "$ROOTD" "$LOGD" \
  DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
  DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then
  http_request GET /v1/status "$READ_MARKER" ""
  cp "$HTTP_BODY" "$FIX/rest-status-corrupt.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == false and (.problem | type) == "string"' "$FIX/rest-status-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB GET /v1/status returns ok:false with a problem" \
    || bad "corrupt DB GET /v1/status: code=$HTTP_CODE body=$(redact "$(head -c 220 "$HTTP_BODY" 2>/dev/null)")"

  http_request POST /mcp "$READ_MARKER" "$FIX/req/get-status-modern-clean.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: get_status'
  [ "$HTTP_CODE" = 200 ] \
    && cp "$HTTP_BODY" "$FIX/mcp-status-corrupt.json" \
    && jq -e '.result.structuredContent.ok == false' "$FIX/mcp-status-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB get_status returns the same degraded result" \
    || bad "corrupt DB get_status: code=$HTTP_CODE body=$(redact "$(head -c 260 "$HTTP_BODY" 2>/dev/null)")"
  compare_rest_mcp "corrupt DB get_status structuredContent matches GET /v1/status" \
    "$FIX/rest-status-corrupt.json" "$FIX/mcp-status-corrupt.json"
  no_secret_in "corrupt DB API log carries no token, body or tool argument" \
    "$LOGD" "$ADMIN_MARKER" "$READ_MARKER" "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER"
  stop_api
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
