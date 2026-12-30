#!/usr/bin/env bash
# test-settings-mcp.sh - Settings API MCP endpoint: protocol generations,
# JSON-RPC frame handling, auth, Origin refusal, get_status and update_settings
# parity, admin access and log redaction.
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
UPDATE_ARG_MARKER='update-arg-marker-fixture-98'
KEY_MARKER='sk-key-marker-fixture-98'
SENSITIVE+=("$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
  "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" \
  "$UPDATE_ARG_MARKER" "$KEY_MARKER")

# ---- HTTP helpers -----------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_server() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  shift 2
  local session_env_file="${TEST_SESSION_ENV_FILE:-$FIX/run/env}"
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
    --session-env-file "$session_env_file" \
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

check_update_tool_shape() { # <label> <tools-response-file>
  jq -e '
    ([.result.tools[] | select(.name == "update_settings")] | length) == 1
    and ([.result.tools[] | select(.name == "update_settings")][0]
      | .description | type == "string" and length > 0 and length <= 200)
    and ([.result.tools[] | select(.name == "update_settings")][0]
      | .inputSchema.type == "object"
        and (.inputSchema.properties | type) == "object"
        and (.inputSchema.properties | has("revision"))
        and (.inputSchema.properties | has("stages"))
        and (((.inputSchema.required // []) | index("revision")) == null))
    and ([.result.tools[] | select(.name == "update_settings")][0]
      | .annotations.destructiveHint == true)
  ' "$2" >/dev/null 2>&1 \
    && ok "$1" \
    || bad "$1: $(head -c 400 "$2" 2>/dev/null)"
}

check_no_provider_key_surface() { # <label> <tools-response-file>
  jq -e '
    ([.result.tools[] | select(.name | test("key"; "i"))] | length) == 0
    and ([.result.tools[] | select((.inputSchema.properties // {})
      | (has("key") or has("keys") or has("providerKeys") or has("provider_keys")))] | length) == 0
  ' "$2" >/dev/null 2>&1 \
    && ok "$1" \
    || bad "$1: $(head -c 400 "$2" 2>/dev/null)"
}

state_digest() { # <db-path>
  "$NODE_BIN" -e '
    const { DatabaseSync } = require("node:sqlite");
    const crypto = require("node:crypto");
    const db = new DatabaseSync(process.argv[1], { readOnly: true });
    const state = {
      slots: db.prepare("SELECT stage,position,agent,provider,model,effort,modes FROM slots ORDER BY stage,position").all(),
      warnings: db.prepare("SELECT stage,position,field,value,message FROM warnings ORDER BY stage,position,field").all(),
      provider_keys: db.prepare("SELECT provider,key_value FROM provider_keys ORDER BY provider").all(),
      meta: db.prepare("SELECT key,value FROM meta ORDER BY key").all()
        .filter((row) => row.key === "revision" || row.key === "published_revision"),
    };
    db.close();
    process.stdout.write(crypto.createHash("sha256").update(JSON.stringify(state)).digest("hex"));
  ' "$1"
}
file_digest() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

make_tool_request() { # <out-file> <id> <name> <arguments-json> [legacy]
  local out="$1" id="$2" name="$3" args="$4" legacy="${5:-}"
  if [ "$legacy" = "legacy" ]; then
    jq -n --argjson id "$id" --arg name "$name" --argjson args "$args" '{
      jsonrpc: "2.0", id: $id, method: "tools/call",
      params: { name: $name, arguments: $args }
    }' > "$out"
  else
    jq -n --argjson id "$id" --arg name "$name" --argjson args "$args" '{
      jsonrpc: "2.0", id: $id, method: "tools/call",
      params: {
        _meta: {
          "io.modelcontextprotocol/protocolVersion": "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities": {}
        },
        name: $name,
        arguments: $args
      }
    }' > "$out"
  fi
}
call_tool_modern() { # <id> <name> <args-json> <auth> <out-file>
  local id="$1" name="$2" args="$3" auth="$4" out="$5"
  local req="$FIX/req/call-$id.json"
  make_tool_request "$req" "$id" "$name" "$args"
  http_request POST /mcp "$auth" "$req" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' "Mcp-Name: $name"
  cp "$HTTP_BODY" "$out"
}
expect_update_error() { # <id> <args-json> <expected-field> <label>
  local id="$1" args="$2" field="$3" label="$4"
  call_tool_modern "$id" update_settings "$args" "$ADMIN_MARKER" "$FIX/update-error.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e --arg f "$field" '
      .result.resultType == "complete"
      and .result.isError == true
      and (.result.content[0].text | contains($f))
      and .result.structuredContent.field == $f
    ' "$FIX/update-error.json" >/dev/null 2>&1 \
    && ok "$label" \
    || bad "$label: code=$HTTP_CODE body=$(redact "$(head -c 400 "$FIX/update-error.json" 2>/dev/null)")"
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
make_tool_request "$FIX/req/update-legacy.json" 31 update_settings \
  '{"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}' legacy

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
    jq -e '([.result.tools[] | select(.name == "update_settings")] | length) == 0' \
      "$FIX/tools-legacy-$version.json" >/dev/null 2>&1 \
      && ok "$version read-token tools/list omits update_settings" \
      || bad "$version read-token tools/list included update_settings"

    http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/tools-list-legacy.json" \
      "MCP-Protocol-Version: $version" 'Mcp-Session-Id: ignored-session-fixture'
    [ "$HTTP_CODE" = 200 ] \
      && cp "$HTTP_BODY" "$FIX/tools-legacy-admin-$version.json" \
      && ok "$version admin tools/list answers 200" \
      || bad "$version admin tools/list: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"
    check_update_tool_shape "$version admin tools/list update_settings shape" \
      "$FIX/tools-legacy-admin-$version.json"

    http_request POST /mcp "$READ_MARKER" "$FIX/req/update-legacy.json" \
      "MCP-Protocol-Version: $version"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '
        .error.code == -32602
        and (.error.message | contains("Tool not available"))
        and (.error.message | contains("update_settings"))
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "$version read-token direct update_settings call is refused" \
      || bad "$version read-token update_settings call: code=$HTTP_CODE body=$(head -c 220 "$HTTP_BODY" 2>/dev/null)"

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
  jq -e '([.result.tools[] | select(.name == "update_settings")] | length) == 0' \
    "$FIX/tools-modern.json" >/dev/null 2>&1 \
    && ok "2026-07-28 read-token tools/list omits update_settings" \
    || bad "2026-07-28 read-token tools/list included update_settings"

  http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/tools-list-modern.json" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
  [ "$HTTP_CODE" = 200 ] && jq -e '.result.tools | length >= 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && cp "$HTTP_BODY" "$FIX/tools-admin-modern.json" \
    && ok "admin token accepts modern tools/list" \
    || bad "admin tools/list: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
  check_update_tool_shape "2026-07-28 admin tools/list update_settings shape" \
    "$FIX/tools-admin-modern.json"
  check_no_provider_key_surface "tools/list exposes no provider key tool or argument" \
    "$FIX/tools-admin-modern.json"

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

  # ---- 6b. update_settings ------------------------------------------------
  echo "== update_settings: four-token matrix, parity, publish and refusals =="
  REQ_UPDATE="$FIX/req/update-modern.json"
  make_tool_request "$REQ_UPDATE" 40 update_settings \
    '{"revision":1,"stages":{"GRILL":{"primary":{"agent":"pi"}}}}'

  http_request POST /mcp - "$REQ_UPDATE" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: update_settings'
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "update_settings without token -> 401 with empty body" \
    || bad "update_settings without token: code=$HTTP_CODE size=$(body_size)"

  http_request POST /mcp "$WRONG_MARKER" "$REQ_UPDATE" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: update_settings'
  [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
    && ok "update_settings with wrong token -> 401 with empty body" \
    || bad "update_settings wrong token: code=$HTTP_CODE size=$(body_size)"

  state_before_read="$(state_digest "$ROOT1/.dev-server/api/settings.db")"
  env_before_read="$(file_digest "$FIX/run/env")"
  http_request POST /mcp "$READ_MARKER" "$REQ_UPDATE" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: update_settings'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .error.code == -32602
      and (.error.message | contains("Tool not available"))
      and (.error.message | contains("update_settings"))
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "read-token direct update_settings call is refused" \
    || bad "read-token update_settings call: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
  [ "$(state_digest "$ROOT1/.dev-server/api/settings.db")" = "$state_before_read" ] \
    && ok "read-token refused update_settings left the database untouched" \
    || bad "read-token update_settings changed database state"
  [ "$(file_digest "$FIX/run/env")" = "$env_before_read" ] \
    && ok "read-token refused update_settings left the session env untouched" \
    || bad "read-token update_settings changed the session env"

  http_request POST /mcp "$ADMIN_MARKER" "$REQ_UPDATE" \
    'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/call' 'Mcp-Name: update_settings'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .id == 40 and .result.resultType == "complete" and .result.isError == false
      and ((.result.content[0].text | fromjson) == .result.structuredContent)
      and .result.structuredContent.revision == 2
      and .result.structuredContent.stages.GRILL.primary.agent == "pi"
      and .result.structuredContent.stages.GRILL.primary.provider == "openrouter"
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && cp "$HTTP_BODY" "$FIX/mcp-update-modern.json" \
    && ok "admin update_settings changes settings and returns a tool result" \
    || bad "admin update_settings: code=$HTTP_CODE body=$(head -c 420 "$HTTP_BODY" 2>/dev/null)"
  json_content_type "2026-07-28 update_settings"
  no_session_header "2026-07-28 update_settings"

  http_request GET /v1/settings "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] \
    && cp "$HTTP_BODY" "$FIX/rest-settings-after-mcp-update.json" \
    && ok "GET /v1/settings answers 200 after update_settings" \
    || bad "GET /v1/settings after update_settings: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
  compare_rest_mcp "update_settings structuredContent matches GET /v1/settings" \
    "$FIX/rest-settings-after-mcp-update.json" "$FIX/mcp-update-modern.json"

  http_request PATCH /v1/settings "$ADMIN_MARKER" '{"revision":2}'
  [ "$HTTP_CODE" = 200 ] \
    && cp "$HTTP_BODY" "$FIX/rest-patch-noop-parity.json" \
    && ok "REST PATCH no-op answers 200 for parity comparison" \
    || bad "REST PATCH parity fixture: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
  compare_rest_mcp "update_settings structuredContent matches REST PATCH response for the same state" \
    "$FIX/rest-patch-noop-parity.json" "$FIX/mcp-update-modern.json"

  grep -qxF -- 'DEV_ENV_AGENT_GRILL=pi' "$FIX/run/env" 2>/dev/null \
    && grep -qxF -- 'DEV_ENV_PROVIDER_GRILL=openrouter' "$FIX/run/env" 2>/dev/null \
    && ok "update_settings published the session env before answering" \
    || bad "update_settings did not publish the session env"
  http_request GET /v1/status "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.ok == true and .savedRevision == 2 and .publishedRevision == 2' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "update_settings committed and published the new revision" \
    || bad "update_settings status: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"

  state_after_success="$(state_digest "$ROOT1/.dev-server/api/settings.db")"
  env_after_success="$(file_digest "$FIX/run/env")"
  expect_update_error 41 '{"stages":{"NO_SUCH_STAGE":{"primary":{"agent":"opencode"}}}}' \
    'stages.NO_SUCH_STAGE' "update_settings unknown stage -> isError naming the field"
  expect_update_error 42 '{"stages":{"GRILL":{"middle":{"agent":"opencode"}}}}' \
    'stages.GRILL.middle' "update_settings unknown slot position -> isError naming the field"
  expect_update_error 43 \
    "{\"stages\":{\"GRILL\":{\"primary\":{\"nope\":\"$UPDATE_ARG_MARKER\"}}}}" \
    'stages.GRILL.primary.nope' "update_settings unknown slot field -> isError naming the field"
  expect_update_error 44 '{"bogus":true}' \
    'bogus' "update_settings unknown top-level field -> isError naming the field"
  expect_update_error 45 '{"stages":{"GRILL":{"primary":{"agent":42}}}}' \
    'stages.GRILL.primary.agent' "update_settings invalid value -> isError naming the field"
  expect_update_error 46 '{"revision":"two"}' \
    'revision' "update_settings non-integer revision -> isError naming revision"

  call_tool_modern 47 update_settings \
    '{"revision":1,"stages":{"GRILL":{"primary":{"agent":"opencode"}}}}' \
    "$ADMIN_MARKER" "$FIX/update-stale.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .result.resultType == "complete"
      and .result.isError == true
      and (.result.content[0].text | contains("revision"))
      and .result.structuredContent.field == "revision"
      and .result.structuredContent.revision == 2
      and (.result.structuredContent | has("stages") | not)
    ' "$FIX/update-stale.json" >/dev/null 2>&1 \
    && ok "update_settings stale revision -> isError naming revision with current revision" \
    || bad "update_settings stale revision: code=$HTTP_CODE body=$(redact "$(head -c 400 "$FIX/update-stale.json" 2>/dev/null)")"

  [ "$(state_digest "$ROOT1/.dev-server/api/settings.db")" = "$state_after_success" ] \
    && ok "refused update_settings calls left the database untouched" \
    || bad "refused update_settings calls changed database state"
  [ "$(file_digest "$FIX/run/env")" = "$env_after_success" ] \
    && ok "refused update_settings calls left the session env untouched" \
    || bad "refused update_settings calls changed the session env"

  # Provider keys stay outside MCP: responses carry booleans only and an
  # attempted key argument is refused as an unknown field.
  http_request PUT /v1/keys/openai "$ADMIN_MARKER" "{\"key\":\"$KEY_MARKER\"}"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == true' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "REST PUT stores a provider key fixture for the MCP surface check" \
    || bad "PUT key fixture: code=$HTTP_CODE"
  call_tool_modern 48 update_settings '{}' "$ADMIN_MARKER" "$FIX/update-after-key.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .result.isError == false
      and .result.structuredContent.keys.openai == true
    ' "$FIX/update-after-key.json" >/dev/null 2>&1 \
    && ! grep -qF -- "$KEY_MARKER" "$FIX/update-after-key.json" \
    && ok "update_settings returns key existence booleans, never the key value" \
    || bad "update_settings key fixture: $(redact "$(head -c 300 "$FIX/update-after-key.json" 2>/dev/null)")"
  expect_update_error 49 "{\"keys\":{\"openai\":\"$KEY_MARKER\"}}" \
    'keys' "update_settings refuses a provider key argument naming the field"
  ! grep -qF -- "$KEY_MARKER" "$FIX/update-error.json" \
    && ok "refused provider key argument value is not echoed back" \
    || bad "refused provider key argument echoed its value"

  http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/update-legacy.json" \
    'MCP-Protocol-Version: 2025-11-25'
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .id == 31 and .result.resultType == null and .result.isError == false
      and .result.structuredContent.stages.GRILL.primary.agent == "opencode"
      and ((.result.content[0].text | fromjson) == .result.structuredContent)
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && cp "$HTTP_BODY" "$FIX/mcp-update-legacy.json" \
    && ok "2025-11-25 update_settings returns a compatible tool result" \
    || bad "2025-11-25 update_settings: code=$HTTP_CODE body=$(redact "$(head -c 400 "$HTTP_BODY" 2>/dev/null)")"
  http_request GET /v1/settings "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] \
    && cp "$HTTP_BODY" "$FIX/rest-settings-after-legacy-update.json" \
    && ok "GET /v1/settings answers 200 after legacy update_settings" \
    || bad "GET /v1/settings after legacy update_settings: code=$HTTP_CODE"
  compare_rest_mcp "2025-11-25 update_settings structuredContent matches GET /v1/settings" \
    "$FIX/rest-settings-after-legacy-update.json" "$FIX/mcp-update-legacy.json"

  # ---- 7. log redaction ---------------------------------------------------
  echo "== logs carry no token, body or tool argument =="
  no_secret_in "main API log carries no token, request body or tool argument" \
    "$LOG1" "$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
    "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" \
    "$UPDATE_ARG_MARKER" "$KEY_MARKER"
  stop_api
fi

# ---- 8. update_settings publish failure ------------------------------------
echo "== update_settings publish failure returns a tool error =="
ROOT_PF="$FIX/vol-publish-fail"
PF_PARENT="$FIX/publish-fail-parent"
printf 'block session env writes\n' > "$PF_PARENT"
LOG_PF="$FIX/api-publish-fail.log"
if TEST_SESSION_ENV_FILE="$PF_PARENT/env" start_server "$ROOT_PF" "$LOG_PF" \
  DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
  DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then
  call_tool_modern 60 update_settings \
    '{"stages":{"GRILL":{"primary":{"agent":"pi"}}}}' \
    "$ADMIN_MARKER" "$FIX/update-publish-fail.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .result.resultType == "complete"
      and .result.isError == true
      and (.result.content[0].text | contains("session env write failed"))
      and ((.result.structuredContent.problem // .result.structuredContent.error // "")
        | contains("session env write failed"))
    ' "$FIX/update-publish-fail.json" >/dev/null 2>&1 \
    && ok "update_settings publish failure is a tool result with isError naming the problem" \
    || bad "update_settings publish failure: code=$HTTP_CODE body=$(redact "$(head -c 420 "$FIX/update-publish-fail.json" 2>/dev/null)")"

  http_request GET /v1/settings "$ADMIN_MARKER" ""
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.revision == 1 and .stages.GRILL.primary.agent == "pi"' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "update_settings publish failure still committed the saved revision like REST PATCH" \
    || bad "update_settings publish failure commit: code=$HTTP_CODE body=$(redact "$(head -c 260 "$HTTP_BODY" 2>/dev/null)")"

  http_request GET /v1/status "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .ok == false
      and .problemKind == "publish"
      and (.problem | contains("session env write failed"))
      and .savedRevision == 1 and .publishedRevision == 0
    ' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "update_settings publish failure recorded the publish problem like REST PATCH" \
    || bad "update_settings publish failure status: code=$HTTP_CODE body=$(redact "$(head -c 260 "$HTTP_BODY" 2>/dev/null)")"

  no_secret_in "publish failure API log carries no token, body or tool argument" \
    "$LOG_PF" "$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
    "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" "$UPDATE_ARG_MARKER" "$KEY_MARKER"
  stop_api
fi

# ---- 9. degraded database parity ------------------------------------------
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

  call_tool_modern 61 update_settings '{}' "$ADMIN_MARKER" "$FIX/update-corrupt.json"
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '
      .result.isError == true
      and (.result.content[0].text | contains("settings database"))
      and ((.result.structuredContent.problem // "") | contains("settings database"))
    ' "$FIX/update-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB update_settings returns isError naming the database problem" \
    || bad "corrupt DB update_settings: code=$HTTP_CODE body=$(redact "$(head -c 300 "$FIX/update-corrupt.json" 2>/dev/null)")"

  no_secret_in "corrupt DB API log carries no token, body or tool argument" \
    "$LOGD" "$ADMIN_MARKER" "$READ_MARKER" "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER"
  stop_api
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
