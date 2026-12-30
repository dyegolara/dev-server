# ADR-0023: MCP and a read token for the Settings API

## Status

Accepted (2026-12-30). Amends the one-token part of ADR-0022 decision 2: the
Settings API now has an admin token and a read token. It also amends decision
2's every-request authentication rule for `/mcp`: REST routes and `POST /mcp`
need `Authorization: Bearer <token>`, while `GET /mcp` and `DELETE /mcp`
answer `405` before authentication and before the `Origin` check.
It also amends the `/run/dev-server` mode rule in ADR-0016: the directory is
root-owned `0711` (traverse-only) so the dev user reaches the mirrored read
token. Decisions 1 to 7 record the MCP endpoint and the read token; the agent
guide is the baked `dev-server-api` skill, and README and `docs/api.md` updates
stay with the documentation ticket that applies after #36.

## Context

The Settings API spoke only REST, with one token that could change everything.
An agent that wanted to know the state of its dev-server had to build HTTP
calls by hand and hold a token that could also change models and provider
keys. Nothing inside the container told an agent that the API existed. REST
keeps working as it does today; MCP and a read token give agents a safe way to
read state and give authorized clients a standard way to change settings.

## Decision

1. **One process, one port.** `POST /mcp` is a new route of the existing
   server, with built-ins only: no SDK and no new dependency. The MCP tools
   call the same functions as REST. No rule of validation, storage or
   publishing is written twice.

2. **Protocol.** Implement 2026-07-28, which has no sessions, with single JSON
   responses and no SSE. Also answer the `initialize` handshake of 2025-11-25
   and 2025-06-18, without a session id, for older clients. Other versions get
   the error that the specification defines. `GET /mcp` and `DELETE /mcp`
   answer `405` before authentication and before the `Origin` check; `POST /mcp`
   authenticates first and then refuses an `Origin` header with `403`.

3. **Tools.**

   | Tool | Same as | Token |
   | --- | --- | --- |
   | `get_status` | `GET /v1/status` | read or admin |
   | `list_chains` (`all`) | `GET /v1/chains` | read or admin |
   | `get_settings` | `GET /v1/settings` | read or admin |
   | `get_options` (`refresh`) | `GET /v1/options` | read or admin |
   | `update_settings` | `PATCH /v1/settings`, with the optional `revision` | admin |

   Each tool has an input schema, a short description and the read-only or
   destructive hint that applies. A refused change is a tool result with
   `isError` that names the field, so the model can correct it.

4. **Provider keys are not available through MCP.** A key sent as a tool
   argument stays in the agent's conversation. Keys stay in `PUT` and `DELETE
   /v1/keys/{provider}`. `get_settings` shows only whether a key exists, as
   REST does.

5. **A read token**, valid for MCP and for the REST `GET` routes. With it, a
   changing REST route gets `403`, `tools/list` leaves out `update_settings`,
   and a call to it is refused. `DEVSERVER_API_READ_TOKEN` in the deploy env
   wins; otherwise the first boot generates one and keeps it in the volume.
   The dev user can read it at the fixed path `/run/dev-server/api-read-token`.
   The current admin token keeps its value, location (`DEVSERVER_API_TOKEN`
   in the deploy env or `/config/.dev-server/api/token`, root-only) and full
   access. Equal read and admin tokens are refused at start with a clear
   message.

6. **The read token prevents accidents; it is not a security boundary inside
   the container.** The dev user has `sudo`, so an agent that sets out to read
   the admin token can. The documentation says so.

7. **`Origin`.** `/mcp` refuses with `403` any request that has an `Origin`
   header: there is no browser client, and comparing it with `Host` does not
   stop DNS rebinding.

## Consequences

- ADR-0022 decision 2 is amended: REST routes and `POST /mcp` need
  `Authorization: Bearer <token>`, but the token is either the admin token
  (`DEVSERVER_API_TOKEN` or `/config/.dev-server/api/token`, full access) or
  the read token (`DEVSERVER_API_READ_TOKEN` or
  `/config/.dev-server/api/read-token`, mirrored to
  `/run/dev-server/api-read-token`). `GET /mcp` and `DELETE /mcp` answer `405`
  before authentication and before the `Origin` check, so they are exempt from
  the every-request token rule. The admin token keeps its value, location and
  full access. REST stays as it is for the admin token; the read token is
  accepted on REST GET routes and MCP read tools.
- The image ships the `dev-server-api` skill beside the other `dev-server-*`
  skills: what an agent can read, where the read token lives, one REST and one
  MCP example, that settings change only when the user asks, and the
  registration commands for the image's Claude Code and OpenCode clients.
  Agent configs are not edited to register the server.
- Rejected: an MCP SDK or new dependency; sessions, SSE, subscriptions,
  prompts or resources; provider keys through MCP; a browser Origin check that
  compares with `Host`; a second process or port for MCP; more than two token
  levels.
