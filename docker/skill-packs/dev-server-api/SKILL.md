---
name: dev-server-api
description: Use when reading or changing this dev-server's Settings or Chains through the Settings API or its MCP endpoint - what can be read, where the read token lives (/run/dev-server/api-read-token), a REST example, an MCP example, and how to register the MCP server in Claude Code, OpenCode, GitHub Copilot CLI, pi or Grok Build. Settings change only when the user asks.
---

# Settings API and MCP in this dev-server

The dev-server owns its chain settings and provider keys in the root-only
SQLite database `/config/.dev-server/api/settings.db`. One local Node process
serves the REST API and the MCP endpoint on port `7322`
(`http://127.0.0.1:7322`); MCP is `POST /mcp` on the same process. Traffic is
plain HTTP: do not expose the port to the internet.

## What you can read

With the read token, both REST and MCP expose the same reads:

| Read | REST | MCP tool |
| --- | --- | --- |
| Status, version, revisions and hc refresh state | `GET /v1/status` | `get_status` |
| Slots, warnings and revision | `GET /v1/settings` | `get_settings` |
| Stages, agents, providers, models and modes | `GET /v1/options` (`?refresh=true`) | `get_options` (`refresh`) |
| Chains in the 7-day window, or all | `GET /v1/chains` (`?all=true`) | `list_chains` (`all`) |

`get_settings` shows only whether a provider key exists, as REST does.
Provider keys are never readable through MCP, and keys are not MCP arguments. The changing tool `update_settings` mirrors
`PATCH /v1/settings` (with optional `revision`); it needs the admin token and
is left out of `tools/list` for the read token. Keys change only over REST
`PUT /v1/keys/{provider}` and `DELETE /v1/keys/{provider}` with the admin
token.

MCP speaks protocol `2026-07-28` (stateless, single JSON responses, no SSE or
server sessions) and the `initialize` handshake of `2025-11-25` and
`2025-06-18` for older clients; an `initialize` for another version negotiates
down to `2025-11-25`, and another request with an unsupported version gets
JSON-RPC error `-32022`. `POST /mcp` refuses a request with an `Origin`
header with `403` after authentication; `GET /mcp` and `DELETE /mcp` answer
`405` before authentication and before the `Origin` check.

## The read token

The dev user can read the read token at `/run/dev-server/api-read-token` (each
start mirrors the active value there). Use it for the REST GET routes and for
MCP. With the read token, `PATCH /v1/settings` and the provider-key routes
answer `403` and change nothing; `tools/list` omits `update_settings` and a
call to it is refused. A missing or wrong token gets `401` with no detail. The
admin token is `DEVSERVER_API_TOKEN` in the deploy env when set (it wins over
the generated file); otherwise it lives in `/config/.dev-server/api/token`
(root-only; read it with `sudo`, only when the user asks to change settings),
and it has full access.

The read token prevents accidents only: it is not a security boundary inside
the container, because the dev user has `sudo`, so an agent that sets out to
read the admin token can. Never print any token or provider key. The read
token may live in the client config created by the registration command; the
admin token and provider keys are never printed or copied into home files.

## REST example

```bash
curl -sS http://127.0.0.1:7322/v1/settings \
  -H "Authorization: Bearer $(cat /run/dev-server/api-read-token)"
```

## MCP example

```bash
curl -sS -X POST http://127.0.0.1:7322/mcp \
  -H "Authorization: Bearer $(cat /run/dev-server/api-read-token)" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_status","arguments":{}}}'
```

The MCP server is stateless: no session id is needed between calls. Use
`tools/list` to see the tools your token can access.

## Register the MCP server

The image does not edit agent configs to register the server. Run the command
for the client you use; it writes the server and its read-token header into
that client's own config.

Claude Code:

```bash
claude mcp add --scope user --transport http dev-server http://127.0.0.1:7322/mcp \
  --header "Authorization: Bearer $(cat /run/dev-server/api-read-token)"
```

OpenCode:

```bash
opencode mcp add --global --url http://127.0.0.1:7322/mcp \
  --header "Authorization=Bearer $(cat /run/dev-server/api-read-token)" dev-server
```

GitHub Copilot CLI:

```bash
copilot mcp add --transport http \
  --header "Authorization: Bearer $(cat /run/dev-server/api-read-token)" \
  dev-server http://127.0.0.1:7322/mcp
```

pi:

```bash
pi mcp add dev-server --url http://127.0.0.1:7322/mcp \
  --header "Authorization=Bearer $(cat /run/dev-server/api-read-token)"
```

Grok Build (when installed):

```bash
grok mcp add --transport http dev-server http://127.0.0.1:7322/mcp \
  --header "Authorization: Bearer $(cat /run/dev-server/api-read-token)"
```

Registration stores the read token in the client's config in the volume. That
is expected: the read token prevents accidents only and is not a security
boundary inside the container, because the dev user has `sudo`. Re-run the
command if the read token changes.

## Changing settings

Change settings only when the user asks. Use `update_settings` (MCP, admin
token) or `PATCH /v1/settings` (REST, admin token). A refused change is a tool
result with `isError` naming the field, so you can correct it. The read token
is enough for every read above. Do not edit `/run/dev-server/env` or the
session environment directly, and never pass a provider key as a tool
argument.
