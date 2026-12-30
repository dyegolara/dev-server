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
cat > "$FIX/hc-ok" <<SH
#!/bin/sh
case "\${1:-}" in
  ls)
    if [ -f "$FIX/hc-ls-fail" ]; then
      printf 'hc fixture down\n' >&2
      exit 1
    fi
    if [ -f "$FIX/hc-ls.json" ]; then
      cat "$FIX/hc-ls.json"
    else
      printf '{"terminals":[]}\n'
    fi
    exit 0
    ;;
  get)
    addr="\${2:-}"
    if [ -f "$FIX/hc-get/\$addr.json" ]; then
      cat "$FIX/hc-get/\$addr.json"
      exit 0
    fi
    printf 'hc: address not found\n' >&2
    exit 1
    ;;
  read)
    printf '{"text":"","complete":true,"how":"stitched"}\n'
    exit 0
    ;;
  *) exit 1 ;;
esac
SH
chmod 755 "$FIX/hc-ok"
mkdir -p "$FIX/hc-get"
printf '2.5.0\n' > "$FIX/version"

ADMIN_MARKER='admin-marker-fixture-96'
READ_MARKER='read-marker-fixture-96'
WRONG_MARKER='wrong-marker-fixture-96'
ARG_MARKER='argument-marker-fixture-96'
BODY_MARKER='body-marker-fixture-96'
UNKNOWN_MARKER='unknown-tool-marker-fixture-96'
UPDATE_ARG_MARKER='update-arg-marker-fixture-98'
KEY_MARKER='sk-provider-key-marker-fixture-97'
SENSITIVE+=("$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
  "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" \
  "$UPDATE_ARG_MARKER" "$KEY_MARKER")

# ---- HTTP helpers -----------------------------------------------------------
ACTIVE_PID=""
PORT=""
stop_api() { settings_api_stop ACTIVE_PID PORT; }

start_server() { # <root> <log> [env assignment...]
  local root="$1" log="$2"
  local models_url="${TEST_MODELS_URL:-http://127.0.0.1:9/api.json}"
  local path_env="${TEST_PATH_ENV:-$FIX/cleanbin:/usr/bin:/bin}"
  shift 2
  local session_env_file="${TEST_SESSION_ENV_FILE:-$FIX/run/env}"
  settings_api_start ACTIVE_PID PORT "$log" "$NODE_BIN" "$DIR/docker/settings-api/server.mjs" \
    HOME="$FIX/home" \
    PATH="$path_env" \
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
    --models-dev-url "$models_url" \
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
      | .inputSchema.type == "object" and (.inputSchema.properties | type) == "object"
        and .inputSchema.additionalProperties == false)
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

check_read_tool_shape() { # <label> <tools-file> <tool> <arg-or-empty>
  jq -e --arg tool "$3" --arg arg "$4" '
    ([.result.tools[] | select(.name == $tool)] | length) == 1
    and ([.result.tools[] | select(.name == $tool)][0]
      | .description | type == "string" and length > 0 and length <= 200)
    and ([.result.tools[] | select(.name == $tool)][0]
      | .inputSchema.type == "object"
        and (.inputSchema.properties | type) == "object"
        and .inputSchema.additionalProperties == false
        and ((.inputSchema.properties | keys) == (if $arg == "" then [] else [$arg] end))
        and (if $arg == "" then true else .inputSchema.properties[$arg].type == "boolean" end))
    and ([.result.tools[] | select(.name == $tool)][0]
      | .annotations.readOnlyHint == true)
  ' "$2" >/dev/null 2>&1 \
    && ok "$1" \
    || bad "$1: $(head -c 300 "$2" 2>/dev/null)"
}

check_read_tools_list() { # <prefix> <tools-file>
  check_tool_shape "$1 get_status shape" "$2"
  check_read_tool_shape "$1 list_chains shape" "$2" list_chains all
  check_read_tool_shape "$1 get_settings shape" "$2" get_settings ""
  check_read_tool_shape "$1 get_options shape" "$2" get_options refresh
  if jq -e '[.result.tools[].name | select(test("key"; "i"))] | length == 0' "$2" >/dev/null 2>&1; then
    ok "$1 lists no provider-key tool"
  else
    bad "$1 lists a provider-key tool"
  fi
}

mcp_call() { # <tool> <arguments-json> <auth-or-dash> [id]
  local tool="$1" args="$2" auth="$3" id="${4:-100}"
  local req="$FIX/req/call-${tool}.json"
  make_tool_request "$req" "$id" "$tool" "$args"
  http_request POST /mcp "$auth" "$req" \
    'MCP-Protocol-Version: 2026-07-28' \
    'Mcp-Method: tools/call' \
    "Mcp-Name: $tool"
}

# ---- request fixtures -------------------------------------------------------
META_MODERN='"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}'

cat > "$FIX/req/discover.json" <<JSON
{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{$META_MODERN}}}
JSON
cat > "$FIX/req/tools-list-modern.json" <<JSON
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{$META_MODERN}}}
JSON
cat > "$FIX/req/get-status-modern.json" <<JSON
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"_meta":{$META_MODERN},"name":"get_status","arguments":{}}}
JSON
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

  for token_case in missing wrong read admin; do
    case "$token_case" in
      missing) token_value="-" ;;
      wrong) token_value="$WRONG_MARKER" ;;
      read) token_value="$READ_MARKER" ;;
      admin) token_value="$ADMIN_MARKER" ;;
    esac
    http_request POST /mcp "$token_value" "$FIX/req/tools-list-modern.json" \
      'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
    case "$token_case" in
      missing|wrong)
        [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
          && ok "POST /mcp with $token_case token and no Origin -> 401 with empty body" \
          || bad "POST /mcp $token_case token no Origin: code=$HTTP_CODE size=$(body_size)"
        ;;
      read|admin)
        [ "$HTTP_CODE" = 200 ] \
          && jq -e '.result.tools | type == "array"' "$HTTP_BODY" >/dev/null 2>&1 \
          && ok "POST /mcp with $token_case token and no Origin -> 200 tools/list" \
          || bad "POST /mcp $token_case token no Origin: code=$HTTP_CODE body=$(head -c 200 "$HTTP_BODY" 2>/dev/null)"
        ;;
    esac

    http_request POST /mcp "$token_value" "$FIX/req/tools-list-modern.json" \
      'Origin: http://example.test' \
      'MCP-Protocol-Version: 2026-07-28' 'Mcp-Method: tools/list'
    case "$token_case" in
      missing|wrong)
        [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
          && ok "POST /mcp with $token_case token and Origin -> 401 with empty body" \
          || bad "POST /mcp $token_case token with Origin: code=$HTTP_CODE size=$(body_size)"
        ;;
      read|admin)
        [ "$HTTP_CODE" = 403 ] \
          && jq -e '. == {error: "forbidden"}' "$HTTP_BODY" >/dev/null 2>&1 \
          && ok "POST /mcp with $token_case token and Origin -> 403 without processing" \
          || bad "POST /mcp $token_case token with Origin: code=$HTTP_CODE body=$(head -c 200 "$HTTP_BODY" 2>/dev/null)"
        ;;
    esac
  done

  for method in GET DELETE; do
    for token_kind in none wrong read admin; do
      case "$token_kind" in
        none) token_arg="-" ;;
        wrong) token_arg="$WRONG_MARKER" ;;
        read) token_arg="$READ_MARKER" ;;
        admin) token_arg="$ADMIN_MARKER" ;;
      esac
      for origin_kind in without-origin with-Origin; do
        if [ "$origin_kind" = "with-Origin" ]; then
          http_request "$method" /mcp "$token_arg" "" 'Origin: http://example.test'
        else
          http_request "$method" /mcp "$token_arg" ""
        fi
        [ "$HTTP_CODE" = 405 ] \
          && ok "$method /mcp with $token_kind token $origin_kind -> 405" \
          || bad "$method /mcp with $token_kind token $origin_kind: code=$HTTP_CODE body=$(head -c 120 "$HTTP_BODY" 2>/dev/null)"
      done
    done
  done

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
    check_read_tools_list "$version tools/list" "$FIX/tools-legacy-$version.json"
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
  check_read_tools_list "2026-07-28 tools/list" "$FIX/tools-modern.json"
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
  for version in 1900-01-01 2026-07-28; do
    jq -n --arg v "$version" '{
      jsonrpc: "2.0", id: 15, method: "initialize",
      params: {
        protocolVersion: $v,
        capabilities: {},
        clientInfo: { name: "fixture", version: "1" }
      }
    }' > "$FIX/req/unsupported-initialize.json"
    http_request POST /mcp "$ADMIN_MARKER" "$FIX/req/unsupported-initialize.json"
    [ "$HTTP_CODE" = 200 ] \
      && jq -e --arg v "$version" '
        .jsonrpc == "2.0" and .id == 15
        and (.result.protocolVersion == "2025-11-25"
          or .result.protocolVersion == "2025-06-18")
        and .result.protocolVersion != $v
        and (.result.resultType == null)
        and (.result.capabilities.tools | type) == "object"
        and (.result.serverInfo.name | type) == "string"
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "legacy initialize $version negotiates a supported legacy version" \
      || bad "unsupported initialize $version: code=$HTTP_CODE body=$(head -c 260 "$HTTP_BODY" 2>/dev/null)"
    json_content_type "unsupported initialize $version"
    no_session_header "unsupported initialize $version"
  done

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

  # ---- 5b. four-token matrix for the read-only tools ----------------------
  echo "== read-only tools accept read and admin tokens; no/wrong -> 401 =="
  OLD_MS=$(( $(date +%s%3N) - 8*24*60*60*1000 ))
  mkdir -p "$FIX/hc-get" "$FIX/worktrees/old-97"
  jq -n --argjson created "$OLD_MS" --arg cwd "$FIX/worktrees/old-97" '{
    address:"addr-old-97", name:"chain-701-create-pr", cwd:$cwd, state:"finished",
    created_ms:$created, finished_ms:($created + 1000), pid:701, foreground:null
  }' > "$FIX/hc-get/addr-old-97.json"
  jq -n --arg cwd "$FIX/worktrees/old-97" '{
    terminals:[{address:"addr-old-97", name:"chain-701-create-pr", cwd:$cwd, state:"finished"}]
  }' > "$FIX/hc-ls.json"

  for tool in get_status list_chains get_settings get_options; do
    mcp_call "$tool" '{}' - 110
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "$tool without token -> 401 with empty body" \
      || bad "$tool without token: code=$HTTP_CODE size=$(body_size)"
    mcp_call "$tool" '{}' "$WRONG_MARKER" 111
    [ "$HTTP_CODE" = 401 ] && [ "$(body_size)" = 0 ] \
      && ok "$tool wrong token -> 401 with empty body" \
      || bad "$tool wrong token: code=$HTTP_CODE size=$(body_size)"
    mcp_call "$tool" '{}' "$READ_MARKER" 112
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '
        .id == 112 and .result.resultType == "complete"
        and .result.isError == false
        and (.result.structuredContent | type == "object")
        and ((.result.content[0].text | fromjson) == .result.structuredContent)
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "read token calls $tool" \
      || bad "read token $tool: code=$HTTP_CODE body=$(head -c 240 "$HTTP_BODY" 2>/dev/null)"
    mcp_call "$tool" '{}' "$ADMIN_MARKER" 113
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '.id == 113 and .result.isError == false and (.result.structuredContent | type == "object")' "$HTTP_BODY" >/dev/null 2>&1 \
      && ok "admin token calls $tool" \
      || bad "admin token $tool: code=$HTTP_CODE body=$(head -c 240 "$HTTP_BODY" 2>/dev/null)"
  done

  # ---- 5c. argument validation names the offending argument ---------------
  echo "== read-only tool argument validation names the offending argument =="
  bad_args="$(jq -n --arg m "$ARG_MARKER" '{all:$m}')"
  mcp_call list_chains "$bad_args" "$READ_MARKER" 120
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.id == 120 and .error.code == -32602 and (.error.message | contains("all"))' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "list_chains non-boolean all -> -32602 naming all" \
    || bad "list_chains invalid all: code=$HTTP_CODE body=$(head -c 240 "$HTTP_BODY" 2>/dev/null)"
  bad_args="$(jq -n --arg m "$BODY_MARKER" '{refresh:$m}')"
  mcp_call get_options "$bad_args" "$READ_MARKER" 121
  [ "$HTTP_CODE" = 200 ] \
    && jq -e '.id == 121 and .error.code == -32602 and (.error.message | contains("refresh"))' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "get_options non-boolean refresh -> -32602 naming refresh" \
    || bad "get_options invalid refresh: code=$HTTP_CODE body=$(head -c 240 "$HTTP_BODY" 2>/dev/null)"
  for tool in get_status list_chains get_settings get_options; do
    bad_args="$(jq -n --arg a "$ARG_MARKER" --arg b "$BODY_MARKER" '{surprise:$a, extra:$b}')"
    mcp_call "$tool" "$bad_args" "$READ_MARKER" 122
    [ "$HTTP_CODE" = 200 ] \
      && jq -e '
        .id == 122 and .error.code == -32602
        and (.error.message | contains("unknown argument"))
        and (.error.message | contains("surprise"))
      ' "$HTTP_BODY" >/dev/null 2>&1 \
      && ! grep -qF -- "$ARG_MARKER" "$HTTP_BODY" \
      && ! grep -qF -- "$BODY_MARKER" "$HTTP_BODY" \
      && ok "$tool unknown argument -> -32602 naming surprise without echoing the value" \
      || bad "$tool unknown argument: code=$HTTP_CODE body=$(head -c 240 "$HTTP_BODY" 2>/dev/null)"
  done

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

  # ---- 6b. get_settings matches GET /v1/settings --------------------------
  echo "== get_settings matches GET /v1/settings and hides key values =="
  http_request PUT /v1/keys/openai "$ADMIN_MARKER" "{\"key\":\"$KEY_MARKER\"}"
  [ "$HTTP_CODE" = 200 ] && jq -e '.keys.openai == true' "$HTTP_BODY" >/dev/null 2>&1 \
    && ok "admin PUT key sets provider-key presence" \
    || bad "fixture PUT key failed: code=$HTTP_CODE body=$(redact "$(head -c 200 "$HTTP_BODY" 2>/dev/null)")"
  http_request GET /v1/settings "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-settings.json" \
    && ok "GET /v1/settings answers 200 for comparison" \
    || bad "GET /v1/settings: code=$HTTP_CODE"
  mcp_call get_settings '{}' "$READ_MARKER" 130
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-settings.json" \
    && ok "get_settings returns a tool result" \
    || bad "get_settings: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  jq -e '
    .id == 130 and .result.resultType == "complete" and .result.isError == false
    and .result.structuredContent.keys.openai == true
    and .result.structuredContent.keys.anthropic == false
    and ([.result.structuredContent.keys[] | select(type != "boolean")] | length) == 0
  ' "$FIX/mcp-settings.json" >/dev/null 2>&1 \
    && ok "get_settings exposes provider-key presence as booleans only" \
    || bad "get_settings keys shape: $(redact "$(head -c 300 "$FIX/mcp-settings.json" 2>/dev/null)")"
  compare_rest_mcp "get_settings structuredContent matches GET /v1/settings" \
    "$FIX/rest-settings.json" "$FIX/mcp-settings.json"
  no_secret_in "get_settings response carries no provider key value" \
    "$FIX/mcp-settings.json" "$KEY_MARKER"
  no_secret_in "tools/list carries no provider key value" \
    "$FIX/tools-modern.json" "$KEY_MARKER"

  # ---- 6c. get_options matches GET /v1/options ----------------------------
  echo "== get_options matches GET /v1/options =="
  http_request GET /v1/options "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-options-main.json" \
    && ok "GET /v1/options answers 200 for comparison" \
    || bad "GET /v1/options: code=$HTTP_CODE"
  mcp_call get_options '{}' "$READ_MARKER" 140
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-options-main.json" \
    && ok "get_options returns a tool result" \
    || bad "get_options: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  compare_rest_mcp "get_options structuredContent matches GET /v1/options" \
    "$FIX/rest-options-main.json" "$FIX/mcp-options-main.json"
  mcp_call get_options '{"refresh":true}' "$READ_MARKER" 141
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-options-refresh-main.json" \
    && ok "get_options refresh=true returns a tool result" \
    || bad "get_options refresh: code=$HTTP_CODE"
  http_request GET '/v1/options?refresh=true' "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-options-refresh-main.json" \
    && ok "GET /v1/options?refresh=true answers 200 for comparison" \
    || bad "GET /v1/options refresh: code=$HTTP_CODE"
  compare_rest_mcp "get_options refresh=true structuredContent matches REST refresh" \
    "$FIX/rest-options-refresh-main.json" "$FIX/mcp-options-refresh-main.json"

  # ---- 6d. list_chains matches GET /v1/chains -----------------------------
  echo "== list_chains matches GET /v1/chains =="
  http_request GET /v1/chains "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-chains.json" \
    && ok "GET /v1/chains answers 200 for comparison" \
    || bad "GET /v1/chains: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  mcp_call list_chains '{}' "$READ_MARKER" 150
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-chains.json" \
    && ok "list_chains returns a tool result" \
    || bad "list_chains: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  compare_rest_mcp "list_chains structuredContent matches GET /v1/chains" \
    "$FIX/rest-chains.json" "$FIX/mcp-chains.json"
  jq -e '.chains | length == 0' "$FIX/rest-chains.json" >/dev/null 2>&1 \
    && ok "GET /v1/chains default hides the old finished Chain" \
    || bad "default chains fixture: $(head -c 200 "$FIX/rest-chains.json" 2>/dev/null)"
  http_request GET '/v1/chains?all=true' "$READ_MARKER" ""
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-chains-all.json" \
    && ok "GET /v1/chains?all=true answers 200 for comparison" \
    || bad "GET /v1/chains all: code=$HTTP_CODE"
  mcp_call list_chains '{"all":true}' "$READ_MARKER" 151
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-chains-all.json" \
    && ok "list_chains all=true returns a tool result" \
    || bad "list_chains all: code=$HTTP_CODE"
  compare_rest_mcp "list_chains all=true structuredContent matches GET /v1/chains?all=true" \
    "$FIX/rest-chains-all.json" "$FIX/mcp-chains-all.json"
  jq -e '.chains | length == 1 and .[0].spec == 701' "$FIX/rest-chains-all.json" >/dev/null 2>&1 \
    && ok "GET /v1/chains?all=true includes the old finished Chain" \
    || bad "all chains fixture: $(head -c 240 "$FIX/rest-chains-all.json" 2>/dev/null)"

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
      and .result.structuredContent.field == "publish"
      and (.result.content[0].text | contains("session env write failed"))
      and ((.result.structuredContent.problem // .result.structuredContent.error // "")
        | contains("session env write failed"))
    ' "$FIX/update-publish-fail.json" >/dev/null 2>&1 \
    && ok "update_settings publish failure is a tool result with isError naming the publish field and problem" \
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

# ---- 6e. chains-unavailable result matches REST 503 ------------------------
echo "== list_chains chains-unavailable result matches REST =="
ROOT_C="$FIX/vol-chains-down"
LOG_C="$FIX/api-chains-down.log"
touch "$FIX/hc-ls-fail"
if start_server "$ROOT_C" "$LOG_C" \
  DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
  DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then
  http_request GET /v1/chains "$READ_MARKER" ""
  [ "$HTTP_CODE" = 503 ] && cp "$HTTP_BODY" "$FIX/rest-chains-down.json" \
    && ok "GET /v1/chains answers 503 while hc is unavailable" \
    || bad "GET /v1/chains hc down: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  jq -e '(.problem | type == "string" and length > 0) and (.error | type == "string" and length > 0)' \
    "$FIX/rest-chains-down.json" >/dev/null 2>&1 \
    && ok "GET /v1/chains unavailable body carries error and problem" \
    || bad "chains-down body: $(head -c 240 "$FIX/rest-chains-down.json" 2>/dev/null)"
  mcp_call list_chains '{}' "$READ_MARKER" 152
  [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-chains-down.json" \
    && ok "list_chains returns a tool result while hc is unavailable" \
    || bad "list_chains hc down: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
  jq -e '.result.isError == true' "$FIX/mcp-chains-down.json" >/dev/null 2>&1 \
    && ok "list_chains chains-unavailable result carries isError" \
    || bad "list_chains hc down isError: $(head -c 200 "$FIX/mcp-chains-down.json" 2>/dev/null)"
  compare_rest_mcp "list_chains chains-unavailable result matches the REST 503 body" \
    "$FIX/rest-chains-down.json" "$FIX/mcp-chains-down.json"
  no_secret_in "chains-down API log carries no token or tool argument" \
    "$LOG_C" "$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
    "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" "$KEY_MARKER"
  stop_api
fi
rm -f "$FIX/hc-ls-fail"

# ---- 7b. get_options refresh outcomes match REST --------------------------
echo "== get_options refresh outcomes match REST =="
REFRESH_FIX="$FIX/models-refresh"
mkdir -p "$REFRESH_FIX" "$FIX/emptybin"
cat > "$REFRESH_FIX/modelsdev.json" <<'JSON'
{"openai":{"id":"openai","models":{"fixture-model-97":{"id":"fixture-model-97","reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high"]}]}}}}
JSON
printf 'ok\n' > "$REFRESH_FIX/mode"
: > "$REFRESH_FIX/requests.log"
cat > "$REFRESH_FIX/server.mjs" <<'NODE'
import fs from 'node:fs';
import http from 'node:http';
const [fixturePath, modePath, logPath] = process.argv.slice(2);
const server = http.createServer((req, res) => {
  fs.appendFileSync(logPath, `${req.method} ${req.url}\n`);
  let mode = 'ok';
  try { mode = fs.readFileSync(modePath, 'utf8').trim(); } catch {}
  if (mode === 'fail') {
    res.writeHead(500, { 'content-type': 'application/json' });
    res.end('{"error":"fixture"}');
    return;
  }
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(fs.readFileSync(fixturePath, 'utf8'));
});
server.listen(0, '127.0.0.1', () => console.log(`LISTENING ${server.address().port}`));
NODE
"$NODE_BIN" "$REFRESH_FIX/server.mjs" "$REFRESH_FIX/modelsdev.json" \
  "$REFRESH_FIX/mode" "$REFRESH_FIX/requests.log" > "$REFRESH_FIX/server.log" 2>&1 &
REFRESH_PID=$!
settings_test_track_pid "$REFRESH_PID"
REFRESH_PORT=""
for _ in $(seq 1 100); do
  REFRESH_PORT="$(sed -n 's/^LISTENING \([0-9][0-9]*\)$/\1/p' "$REFRESH_FIX/server.log" | tail -1)"
  [ -n "$REFRESH_PORT" ] && break
  sleep 0.05
done
refresh_requests() { wc -l < "$REFRESH_FIX/requests.log" | tr -d ' '; }
if [ -n "$REFRESH_PORT" ]; then
  ROOT_R="$FIX/vol-refresh"
  LOG_R="$FIX/api-refresh.log"
  TEST_MODELS_URL="http://127.0.0.1:$REFRESH_PORT/api.json"
  TEST_PATH_ENV="$FIX/emptybin:/usr/bin:/bin"
  if start_server "$ROOT_R" "$LOG_R" \
    DEVSERVER_API_TOKEN="$ADMIN_MARKER" \
    DEVSERVER_API_READ_TOKEN="$READ_MARKER"; then
    requests_before="$(refresh_requests)"
    http_request GET /v1/options "$READ_MARKER" ""
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-options-refresh0.json" \
      && ok "GET /v1/options primes the refresh fixture cache" \
      || bad "GET /v1/options refresh fixture: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
    [ "$(refresh_requests)" -eq $((requests_before + 1)) ] \
      && ok "GET /v1/options fetches the fixture models.dev list" \
      || bad "GET /v1/options fixture fetch count: $(refresh_requests) after $requests_before"
    mcp_call get_options '{}' "$READ_MARKER" 160
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-options-refresh0.json" \
      && ok "get_options uses the cached option lists" \
      || bad "get_options cached: code=$HTTP_CODE"
    compare_rest_mcp "get_options structuredContent matches cached GET /v1/options" \
      "$FIX/rest-options-refresh0.json" "$FIX/mcp-options-refresh0.json"
    [ "$(refresh_requests)" -eq $((requests_before + 1)) ] \
      && ok "get_options without refresh does not refetch models.dev" \
      || bad "get_options refetched without refresh: $(refresh_requests)"

    mcp_call get_options '{"refresh":true}' "$READ_MARKER" 161
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-options-refreshed.json" \
      && ok "get_options refresh=true returns a tool result" \
      || bad "get_options refresh=true: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
    [ "$(refresh_requests)" -eq $((requests_before + 2)) ] \
      && ok "get_options refresh=true refetches models.dev" \
      || bad "get_options refresh=true fetch count: $(refresh_requests)"
    requests_before="$(refresh_requests)"
    http_request GET /v1/options "$READ_MARKER" ""
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-options-refreshed.json" \
      && ok "GET /v1/options reads the refreshed cache" \
      || bad "GET /v1/options refreshed cache: code=$HTTP_CODE"
    [ "$(refresh_requests)" -eq "$requests_before" ] \
      && ok "GET /v1/options after MCP refresh uses the cache" \
      || bad "GET /v1/options after MCP refresh refetched: $(refresh_requests) vs $requests_before"
    compare_rest_mcp "get_options refresh=true result matches REST for the refreshed state" \
      "$FIX/rest-options-refreshed.json" "$FIX/mcp-options-refreshed.json"

    printf 'fail\n' > "$REFRESH_FIX/mode"
    requests_before="$(refresh_requests)"
    mcp_call get_options '{"refresh":true}' "$READ_MARKER" 162
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-options-failed.json" \
      && ok "get_options failed refresh still returns a tool result" \
      || bad "get_options failed refresh: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
    [ "$(refresh_requests)" -eq $((requests_before + 1)) ] \
      && ok "get_options failed refresh attempts models.dev" \
      || bad "get_options failed refresh fetch count: $(refresh_requests) vs $requests_before"
    jq -e '
      [.result.structuredContent.agents[].providers[]
        | select(.problem != null
          and (.problem | test("models.dev request failed with HTTP 500"))
          and (.models | map(.id) | index("fixture-model-97") != null))]
      | length > 0
    ' "$FIX/mcp-options-failed.json" >/dev/null 2>&1 \
      && ok "get_options failed refresh serves the last cached list with a problem" \
      || bad "get_options failed refresh payload: $(redact "$(head -c 320 "$FIX/mcp-options-failed.json" 2>/dev/null)")"
    requests_before="$(refresh_requests)"
    http_request GET '/v1/options?refresh=true' "$READ_MARKER" ""
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/rest-options-failed.json" \
      && ok "GET /v1/options?refresh=true failed refresh still answers 200" \
      || bad "GET /v1/options failed refresh: code=$HTTP_CODE"
    [ "$(refresh_requests)" -eq $((requests_before + 1)) ] \
      && ok "REST failed refresh attempts models.dev" \
      || bad "REST failed refresh fetch count: $(refresh_requests) vs $requests_before"
    compare_rest_mcp "get_options failed refresh result matches REST failed refresh" \
      "$FIX/rest-options-failed.json" "$FIX/mcp-options-failed.json"
    no_secret_in "refresh API log carries no token or tool argument" \
      "$LOG_R" "$ADMIN_MARKER" "$READ_MARKER" "$WRONG_MARKER" \
      "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER" "$KEY_MARKER"
    stop_api
  fi
  kill "$REFRESH_PID" 2>/dev/null || true
  wait "$REFRESH_PID" 2>/dev/null || true
  unset TEST_MODELS_URL TEST_PATH_ENV
else
  bad "models.dev fixture server did not start"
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
      and .result.structuredContent.field == "database"
      and (.result.content[0].text | contains("settings database"))
      and ((.result.structuredContent.problem // "") | contains("settings database"))
    ' "$FIX/update-corrupt.json" >/dev/null 2>&1 \
    && ok "corrupt DB update_settings returns isError naming the database field and problem" \
    || bad "corrupt DB update_settings: code=$HTTP_CODE body=$(redact "$(head -c 300 "$FIX/update-corrupt.json" 2>/dev/null)")"

  for tool in get_settings get_options list_chains; do
    case "$tool" in
      get_settings) path="/v1/settings" ;;
      get_options) path="/v1/options" ;;
      list_chains) path="/v1/chains" ;;
    esac
    http_request GET "$path" "$READ_MARKER" ""
    [ "$HTTP_CODE" = 503 ] && cp "$HTTP_BODY" "$FIX/rest-$tool-corrupt.json" \
      && ok "corrupt DB GET $path answers 503" \
      || bad "corrupt DB GET $path: code=$HTTP_CODE body=$(redact "$(head -c 220 "$HTTP_BODY" 2>/dev/null)")"
    jq -e 'has("field") | not' "$FIX/rest-$tool-corrupt.json" >/dev/null 2>&1 \
      && ok "corrupt DB GET $path 503 body has no field key" \
      || bad "corrupt DB GET $path 503 body: $(head -c 220 "$FIX/rest-$tool-corrupt.json" 2>/dev/null)"
    mcp_call "$tool" '{}' "$READ_MARKER" 190
    [ "$HTTP_CODE" = 200 ] && cp "$HTTP_BODY" "$FIX/mcp-$tool-corrupt.json" \
      && ok "corrupt DB $tool returns a tool result" \
      || bad "corrupt DB $tool: code=$HTTP_CODE body=$(redact "$(head -c 240 "$HTTP_BODY" 2>/dev/null)")"
    jq -e '.result.isError == true' "$FIX/mcp-$tool-corrupt.json" >/dev/null 2>&1 \
      && ok "corrupt DB $tool result carries isError" \
      || bad "corrupt DB $tool isError: $(head -c 200 "$FIX/mcp-$tool-corrupt.json" 2>/dev/null)"
    compare_rest_mcp "corrupt DB $tool structuredContent matches REST $path" \
      "$FIX/rest-$tool-corrupt.json" "$FIX/mcp-$tool-corrupt.json"
  done

  no_secret_in "corrupt DB API log carries no token, body or tool argument" \
    "$LOGD" "$ADMIN_MARKER" "$READ_MARKER" "$ARG_MARKER" "$BODY_MARKER" "$UNKNOWN_MARKER"
  stop_api
fi

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
