# API reference

## Settings API

A dev-server owns its chain settings and provider keys. They live in a
root-only SQLite database in the volume and are read and changed through a
local HTTP API; no client is built into the server. The design is recorded in
[ADR-0022](adr/0022-dev-server-owns-its-settings.md).

### Endpoints

| Method and path | Purpose | Token |
|---|---|---|
| `GET /v1/status` | Version, health, saved and published revisions, and the last hc refresh state | read or admin |
| `GET /v1/settings` | Current settings, warnings, and which providers have a key | read or admin |
| `PATCH /v1/settings` | Change slots, optionally with an optimistic `revision` | admin |
| `GET /v1/options` | Catalog: stages, slot positions, agents, providers, models, efforts and modes (`?refresh=true`) | read or admin |
| `GET /v1/chains` | State of the Chains on this dev-server: Stage, worktree, Slot and preset values (`?all=true`) | read or admin |
| `PUT /v1/keys/{provider}` | Save a provider key: `{"key": "..."}` | admin |
| `DELETE /v1/keys/{provider}` | Delete a provider key | admin |

The API speaks in stages and slots, never in `DEV_ENV_*` names. Every stage
(`GRILL`, `DEV_FLOW`, `IMPLEMENT_SPEC`, `CODE_REVIEW_LOOP`, `CREATE_PR`,
`BABYSIT_PR`) always returns all three slot positions (`primary`,
`fallback_1`, `fallback_2`); an empty slot is `null`.

### Authentication and network

REST routes and `POST /mcp` need `Authorization: Bearer <token>`. A missing or
wrong token gets `401` with no detail. `GET /mcp` and `DELETE /mcp` answer
`405` before authentication and before the `Origin` check.

There are two token levels:

- The admin token reads and changes everything. It is `DEVSERVER_API_TOKEN`
  when set in the deploy env. Without it, the first boot generates one and
  stores it root-only at `/config/.dev-server/api/token` (directory
  `root:root 0700`, file `0600`), readable over SSH with
  `sudo cat /config/.dev-server/api/token`. When both exist, the deploy env
  wins, so rotate the token there. Its value, location and full access are
  unchanged from earlier releases.
- The read token reads every REST `GET` route and every read-only MCP tool. It
  is `DEVSERVER_API_READ_TOKEN` when set in the deploy env; otherwise the first
  boot generates one at `/config/.dev-server/api/read-token` (root-only, in the
  same directory). Every start mirrors the active value to
  `/run/dev-server/api-read-token`, which the dev user can read. With the read
  token, changing REST routes answer `403`.
- Neither token appears in the session env file, the logs or an API response.
  Equal read and admin tokens are refused at start with a clear message. The
  read token prevents accidents; it is not a security boundary inside the
  container. The dev user has `sudo`, so an agent that sets out to read the
  admin token can.
- The API always listens on port `7322` inside the container.
  `deploy.sh` publishes it on the host only when `DEVSERVER_API_PORT` is set.
  `DEVSERVER_API_BIND` picks the host address and defaults to `127.0.0.1`;
  `docker-compose.yml` also publishes `127.0.0.1` by default. Set a LAN
  address explicitly to reach the API from another machine.
- **The API is plain HTTP.** Use a proxy with HTTPS outside a trusted network
  and do not expose the port to the internet. For local use, forward it over
  SSH: `ssh -L 7322:127.0.0.1:7322 dev@devserver.example`, then use the
  placeholder address `http://127.0.0.1:7322`.

The examples below use placeholder addresses and placeholder credentials; no
real token or key belongs in a command history or a doc.

```bash
export DEVSERVER_API=http://127.0.0.1:7322   # placeholder address, e.g. through an SSH tunnel
export TOKEN=replace-with-your-api-token     # the read token, or the admin token for changes
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/status"
```

### Status

```bash
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/status"
```

```json
{
  "version": "2.0.0",
  "ok": true,
  "savedRevision": 12,
  "publishedRevision": 12,
  "hcRefresh": {"state": "applied", "reason": null}
}
```

`hcRefresh.state` is `applied`, `pending` or `problem`; `reason` is `null` or
a non-secret string. The response never contains a token or a provider key.
When the last session env publish or status-file write failed, `/v1/status`
reports `"ok": false`, a top-level `"problem"` and `"problemKind": "publish"`
together with the saved and published revisions and the persisted
`hcRefresh` state (set to `problem` with that reason until a later successful
publish clears it). On a corrupt database `/v1/status` still answers
authenticated `200` with `"ok": false` and a top-level `"problem"` (without
`problemKind`); see [Storage and corrupt database](#storage-and-corrupt-database).

### Settings

```bash
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/settings"
```

`GET /v1/settings` returns the saved settings, the persisted warnings, and one
boolean per known provider in `keys`:

```json
{
  "revision": 12,
  "stages": {
    "GRILL": {"primary": null, "fallback_1": null, "fallback_2": null},
    "DEV_FLOW": {"primary": null, "fallback_1": null, "fallback_2": null},
    "IMPLEMENT_SPEC": {"primary": null, "fallback_1": null, "fallback_2": null},
    "CODE_REVIEW_LOOP": {"primary": null, "fallback_1": null, "fallback_2": null},
    "CREATE_PR": {"primary": null, "fallback_1": null, "fallback_2": null},
    "BABYSIT_PR": {
      "primary": {
        "agent": "opencode",
        "provider": "opencode-go",
        "model": "glm-5.3-flash",
        "effort": "high",
        "modes": []
      },
      "fallback_1": null,
      "fallback_2": null
    }
  },
  "keys": {
    "openrouter": false,
    "opencode-go": true,
    "openai": false,
    "xai": false,
    "anthropic": false,
    "copilot": false,
    "nousresearch/portal": false
  },
  "warnings": []
}
```

`PATCH /v1/settings` takes the same `stages` shape with only what changes:

```bash
curl -sS -X PATCH \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"revision": 12, "stages": {"BABYSIT_PR": {"primary": {"agent": "opencode", "provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "high", "modes": ["fast"]}}}}' \
  "$DEVSERVER_API/v1/settings"
```

- `null` clears a slot, a model or an effort; `[]` clears modes. Anything not
  sent stays as it is, except as described below. A request that changes
  nothing keeps `revision`.
- A filled slot always has an agent and a provider. Model, effort and modes
  are optional; without a model the agent uses its own default.
- Sending an agent without a provider selects that agent's favored provider.
  An unknown agent has none, so its provider must be sent. The model is never
  preselected.
- Changing the agent or the provider clears model, effort and modes. Changing
  the model clears effort and modes. Values sent in the same request are kept.
- `revision` is optional. If sent and stale, the answer is `409` with
  `{"error": "...", "revision": <current>}` and nothing changes.
- The whole request applies or none of it does. The response is the new
  settings, including `warnings`.
- A `422` response names the offending field: `{"error": "...", "field": "..."}`.
  Malformed JSON is `400`; a body over 64 KiB is `413`. Provider ids in a key
  path are URL-encoded.

Validation is a tri-state: refuse what is known to be wrong, save with a
warning what cannot be checked:

| Value | Refused (`422`, naming the field) | Saved with a warning |
|---|---|---|
| Stage, slot position, field | Not known | - |
| Agent | - | Not known |
| Provider | Known, but the agent does not support it | Not known |
| Model | Absent from the agent's own model list for that provider | No agent list for that provider, and models.dev does not have it |
| Effort | The agent, provider or model is known not to support it | Support is not known |
| Mode | Same as effort, a comma-composed value (a mode is a single name), or it conflicts with another mode in the slot (`fast` with `ultrafast`) | Same as effort |
| Provider key | The provider has no known key variable | - |

Before refusing a model, the API refreshes the agent's list once so a new
model is not refused from an old list. Warnings are persisted in the database
and returned by `GET /v1/settings` until the field changes, is cleared, or is
recomputed by an options load that can verify them (`GET /v1/options`); a
value the list proves wrong becomes a warning naming the problem, and the
saved values stay. Any value the session env file cannot carry (line break,
`#`, trailing backslash, or a line that is too long) is refused `422`.

### Options

```bash
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/options"
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/options?refresh=true"
```

`GET /v1/options` returns enough for a client to build its screen and validate
before saving:

```json
{
  "stages": ["GRILL", "DEV_FLOW", "IMPLEMENT_SPEC", "CODE_REVIEW_LOOP", "CREATE_PR", "BABYSIT_PR"],
  "slotPositions": ["primary", "fallback_1", "fallback_2"],
  "agents": [
    {
      "id": "opencode",
      "installed": true,
      "favoredProvider": "opencode-go",
      "providers": [
        {
          "id": "opencode-go",
          "models": [
            {"id": "glm-5.3-flash", "efforts": ["low", "medium", "high", "xhigh", "max"], "modes": []},
            {"id": "glm-5.3", "efforts": ["high", "max"], "modes": [
              {"id": "fast", "source": "agent-cli", "date": "2026-12-24T12:00:00.000Z", "problem": null}
            ]},
            {"id": "glm-5.3-fast", "efforts": ["high", "max"], "modes": []}
          ],
          "source": "agent-cli",
          "date": "2026-12-24T12:00:00.000Z",
          "problem": null
        }
      ]
    }
  ]
}
```

- `installed` says whether the agent binary is on `PATH` in this image.
- Each model carries `id`, `efforts` and `modes`. Each mode carries `id`,
  `source`, `date` and `problem`: static documented rules report
  `source: "docs"` with their rule date, and a mode derived from a model list
  reports that list's `source`, `date` and `problem`.
- `source` is `agent-cli`, `models.dev` or `none`; `date` is the fetch time
  (or `null`); `problem` is `null` or a non-secret string when the list could
  not be refreshed.

Starting catalog (confirmed against the installed CLIs or agent docs on
2026-12-24):

| Agent | Favored provider | Also supports |
|---|---|---|
| `opencode` | `opencode-go` | `openrouter` |
| `pi` | `openrouter` | `opencode-go` |
| `codex` | `openai` | |
| `grok-build` | `xai` | |
| `claude-code` | `anthropic` | |
| `copilot` | `copilot` | |
| `hermes` | `nousresearch/portal` | |

Model lists come from two sources: the agent's own list for that provider
when its CLI can print one (`opencode models --standalone`,
`pi --list-models`, `grok models`), and models.dev otherwise. A failed command
or one that lists nothing for the provider counts as no list. Lists are cached
in the database and refreshed when older than 24 hours; `?refresh=true` forces
a refresh. If a source fails, the last cached list is served with `problem`
set, options still answers `200`, and settings still save.

### Modes

Modes are catalog data, chosen by name; the API handles delivery:

- **As another model.** When the provider lists both `<model>` and
  `<model>-fast`, the API offers `fast` on `<model>` and publishes
  `<provider>/<model>-fast` as the model id, leaving `fast` out of the modes
  variable so it is not applied twice. `deepseek-v4.1-flash`, `glm-5.3` and
  `kimi-k3.1-pro` on `opencode-go` work this way today; the `-fast` ids stay
  directly selectable models.
- **As a separate setting.** `fast` on Claude Code and Codex, `ultrafast` on
  Codex, and `ultracode` on Claude Code (which requires a model supporting
  `xhigh`) publish their mode names in the slot's modes variable. The consumer
  maps those names to Claude `fastMode`/`ultracode` or Codex `service_tier`.
  `fast` with `ultrafast` in one slot is refused, and a mode value is a single
  mode name: comma-composed values such as `fast,ultrafast` are refused.

Claude Code `fast` is documented on `claude-fable-5-2`, `claude-opus-5-5` and
`claude-opus-5`, and refused on `claude-opus-5-6` and `claude-opus-4-8`; Codex
`fast` is documented on `gpt-6.3-astra` and `gpt-6.2-sol`, and `ultrafast` on
`gpt-6.2-astra`, `gpt-6.2-sol`, `gpt-6-astra` and `gpt-6.1-sol`. Other models
have unknown support and save with a warning; the static documented rules are
dated 2026-12-24. xAI documents `fast` for Composer 2.5 and Grok 4.7, but the
installed `grok` has no flag for it and its selection mechanism is not
confirmed, so `fast` is left out of the xAI catalog (PATCH refuses it as
unsupported).

### Provider keys

```bash
curl -sS -X PUT \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"key": "replace-with-provider-key"}' \
  "$DEVSERVER_API/v1/keys/opencode-go"

curl -sS -X DELETE \
  -H "Authorization: Bearer $TOKEN" \
  "$DEVSERVER_API/v1/keys/opencode-go"
```

- `PUT` saves `{"key": "..."}`; `DELETE` removes it. Both return the settings
  JSON, whose `keys` object reports only which providers have a key. A key is
  write-only: no endpoint, log or `doctor` output returns its value.
- Known key variables: `openrouter` → `OPENROUTER_API_KEY`, `opencode-go` →
  `OPENCODE_API_KEY`, `openai` → `OPENAI_API_KEY`, `xai` → `XAI_API_KEY`,
  `anthropic` → `ANTHROPIC_API_KEY`, `copilot` → `COPILOT_GITHUB_TOKEN`.
  `nousresearch/portal` has no key variable. `OPENCODE_GO_API_KEY` is accepted
  as a first-boot import alias only.
- A provider with no known key variable is `422` naming `provider`; an empty,
  non-string or unencodable key (line break, `#`, trailing backslash, overlong
  line) is `422` naming `key`. Saving the same key or deleting a missing key
  keeps the revision.

### MCP

`POST /mcp` is served by the same process on port `7322`, built with Node
built-ins only: no SDK and no new dependency. The tools call the same functions
as the REST routes. It implements MCP 2026-07-28 with no sessions, single JSON
responses and no SSE. It also answers the `initialize` handshake of 2025-11-25
and 2025-06-18 without a session id; an `initialize` for another version
negotiates down to `2025-11-25`, while another request with an unsupported
protocol version gets JSON-RPC error `-32022` listing the supported versions.

`GET /mcp` and `DELETE /mcp` answer `405` before authentication and before the
`Origin` check. `POST /mcp` authenticates first, then refuses a request
carrying an `Origin` header with `403`: there is no browser client, and
comparing `Origin` with `Host` does not stop DNS rebinding.

| Tool | Same as | Token |
| --- | --- | --- |
| `get_status` | `GET /v1/status` | read or admin |
| `list_chains` (`all`) | `GET /v1/chains` | read or admin |
| `get_settings` | `GET /v1/settings` | read or admin |
| `get_options` (`refresh`) | `GET /v1/options` | read or admin |
| `update_settings` | `PATCH /v1/settings`, with optional `revision` | admin |

Each tool has an input schema, a short description and the read-only or
destructive hint that applies: the four read tools carry
`annotations.readOnlyHint: true`, and `update_settings` carries
`annotations.destructiveHint: true`. `list_chains` takes an optional boolean
`all`; `get_options` takes an optional boolean `refresh`; `update_settings`
takes an optional non-negative integer `revision` and `stages` with the same
shape as `PATCH /v1/settings`. For the read token, `tools/list` leaves out
`update_settings` and a call to it is refused. A refused change is a tool
result with `isError: true` that names the field in `structuredContent.field`
and in its text. Provider keys are not available through MCP: `get_settings`
reports only whether each provider has a key, and keys stay on `PUT` and
`DELETE /v1/keys/{provider}`. Logs never contain a token, a request body or a
tool argument.

```bash
curl -sS -X POST http://127.0.0.1:7322/mcp \
  -H "Authorization: Bearer $(cat /run/dev-server/api-read-token)" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_status","arguments":{}}}'
```

The image does not edit agent configs to register the server. Run the command
for the client you use; it writes the server and its read-token header into
that client's own config. Re-run the command if the read token changes.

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

The image ships the `dev-server-api` skill with the read token path, the REST
and MCP examples, the registration commands and when changing settings is
allowed (only when the user asks). Registration stores the read token in the
client's config in the volume; that is expected because the read token
prevents accidents only.

### Chains

```bash
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/chains"
curl -sS -H "Authorization: Bearer $TOKEN" "$DEVSERVER_API/v1/chains?all=true"
```

`GET /v1/chains` reports the Chains known to hc on this dev-server. Like every
route it needs `Authorization: Bearer <token>`; a missing or wrong token gets
`401` with no detail. It is read-only: it never writes to hc, a worktree or the
database, and it never calls GitHub. The caller gets PR and CI state from
`repo` and `branch`.

```json
{
  "checkedAt": "2026-12-27T19:20:00Z",
  "chains": [
    {
      "spec": 123,
      "repo": "example-owner/example-repo",
      "branch": "feat/example",
      "worktree": "/config/worktrees/example",
      "state": "working",
      "stage": "IMPLEMENT_SPEC",
      "stageStartedAt": "2026-12-27T19:15:37Z",
      "startedAt": "2026-12-27T19:12:54Z",
      "slot": {
        "position": "primary",
        "agent": "opencode",
        "provider": "opencode-go",
        "model": "deepseek-v4.1-flash",
        "effort": "max",
        "modes": []
      },
      "preset": {
        "GRILL": {},
        "DEV_FLOW": {},
        "IMPLEMENT_SPEC": {
          "primary": {"agent": "opencode", "provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "max", "modes": []},
          "fallback_1": {"agent": "grok-build", "provider": "xai", "model": "composer-2.5", "effort": null, "modes": []},
          "fallback_2": {"agent": "claude-code", "provider": "anthropic", "model": "claude-sonnet-5-6", "effort": "high", "modes": []}
        },
        "CODE_REVIEW_LOOP": {},
        "CREATE_PR": {},
        "BABYSIT_PR": {}
      },
      "waitingUntil": null,
      "problem": null
    }
  ]
}
```

A Chain is identified by its worktree and spec number. Its Stages are the hc
terminals named `chain-<spec>-<stage>`; the current Stage is the one launched
last, and `startedAt` is the first Stage's start. A Stage whose launch script
is running wins over any ended Stage; if two launch scripts run, the one
started last wins. Only the five Stages from `dev-flow` on (`DEV_FLOW`,
`IMPLEMENT_SPEC`, `CODE_REVIEW_LOOP`, `CREATE_PR`, `BABYSIT_PR`) are reported:
the interactive `GRILL` Stage has no Chain terminal, and agents opened by hand
are not reported.

- `checkedAt` is the snapshot time (ISO UTC). `chains` lists Chains newest Stage first by corrected Stage start. Without `?all=true`, the list has every `working` or `waiting_limit` Chain and any other whose last Stage started in the last 7 days; `?all=true` returns all that hc still knows.
- `spec` is the spec number. `repo` (owner/name from the worktree's origin
  remote) and `branch` (current branch) come from local git in the worktree
  and are `null` when the worktree is gone or git cannot read it, and a
  detached HEAD, such as during a rebase, also reports `branch: null`, never
  `"HEAD"`. `worktree` is the Stage terminal's working directory.
- `stage` is the current Stage, `stageStartedAt` its start and `startedAt` the
  Chain's first Stage start. For a running Stage, `stageStartedAt` is the
  start time of its launch script process. For an ended Stage, it is the best
  hc timestamp known for that terminal: `created_ms`, or a later `status_ms`
  when hc reports one. Ended Stages are ordered by start when choosing the
  current Stage; the finish time never chooses the current Stage, and a
  terminal's `finished_ms` never replaces the Stage start. The stalled marker is read for the reported Stage, so a `failed` Stage does not hide behind an older one.
  hc does not record the exact launch time of an ended launch in a reused terminal; when no later `status_ms` exists, `created_ms` is kept, so it can predate that launch.
  The 7-day window, the newest-first order and the stalled-marker freshness
  check all use this same corrected Stage start; a fresh marker on a finished
  terminal still marks it `failed`, while a marker at or before the Stage
  start is ignored.
- `state` is one of:
  - `working`: the Stage's launch script is running.
  - `waiting_limit`: it is running but waiting for a usage limit to reset;
    `waitingUntil` carries the reset time.
  - `failed`: the Stage gave up on every Slot; `problem` carries a short
    sanitized reason such as `retries exhausted` or `stage gave up`.
  - `idle`: the Stage ended and no later one started; this covers a finished
    Chain and one that stopped halfway, and the endpoint does not guess which.
  A fresh stalled marker for the same Stage, newer than the Stage start, marks
  it `failed`; an old failure never marks a relaunched Stage as failed.
  A `WAITING` line is current only when it is the last meaningful line (blank
  and ANSI-only lines ignored) after the current Stage's start; later output
  ends the wait, so the Stage is `working` while its launch script runs.
  `waitingUntil` is set only for `waiting_limit`, and `problem` only for
  `failed`; otherwise both are `null`.
- `preset` holds the preset values the current Stage received: the agent,
  provider, model, effort and modes of every Stage and Slot position, read
  from the allowlisted slot variables in the current Stage's process environment, not the current Settings. A Settings change during a Stage
  changes neither its `slot` nor its `preset`; the next Stage reports what it
  receives. `preset` has the six Stages and only its filled positions (an
  empty position is absent, unlike the `null` placeholders in
  `GET /v1/settings`); each filled position has the same slot shape and model-id/mode representation as `GET /v1/settings`.
  Because the published environment writes a model-id mode as part of the
  model id, a stored model ending in `-fast` with no `fast` mode cannot be
  distinguished from the base model with `fast` mode; `preset` reports the
  base model with `fast` in `modes`.
  One helper process per snapshot reads the Stage processes' environments as
  the dev user when the API runs as root, and the helper itself filters to the
  90 allowlisted slot variables: no other process variable crosses to the API,
  and no other process variable reaches the response, the log or the helper
  output. When a process exists but its environment read is refused, one
  sanitized line is logged per snapshot without variable names, values or raw
  errors.
- `slot` is the entry of `preset` that is running, with its `position`. While
  the Stage runs it is found from the Agent process; after a step-down, from
  the step-down lines in the Stage output, so a fallback shows that fallback
  Slot. While the Agent process runs, mismatched or malformed Agent pins leave
  `slot` `null`. When two Slot positions have identical pins, the step-down
  lines settle which one is running and it must be one of those matches; with
  the Stage's `CHAIN-STAGE-START` line and no step-down line, the first filled position ran;
  if the running Slot cannot be settled, `slot` is `null` (never defaulted to
  `primary`). An ended Stage whose terminal is still live reports
  the values from the terminal's own shell process only when its output has
  this Stage's `CHAIN-STAGE-START` line; a live shell recreated without that
  line, such as after an instance upgrade, reports both as `null`. When the
  Stage's terminal has finished, `slot` and `preset` are both `null` and are
  never filled in from the current Settings.
- Results are cached in memory for 10 seconds; concurrent requests share one read, failures are not cached, and each hc call has a 5-second timeout so a slow or stuck hc does not block the other routes. The cache is in memory only; nothing is stored.
- While the hc refresh lock (`HC_REFRESH_LOCK_FILE`, default
  `/config/.dev-server/hc-refresh-v2.lock`) is held, the endpoint makes no hc
  calls: it answers `503` with a short sanitized reason, or serves the last
  cached snapshot if it is still within its 10-second cache time. The
  non-blocking probe never waits on the lock and never holds it, and follows
  the ADR-0016 flock and `/proc/locks` semantics including an inherited-fd
  holder.
- The endpoint calls `hc get` only for Stage terminals, using the
  `chain-<spec>-<stage>` names already present in `hc ls` output; it does not
  call `hc get` for status places, grill, manual or unnamed terminals.
- If hc cannot be read, the answer is `503` with a short sanitized reason,
  never an empty list. That includes an unreadable `hc ls` and a listing whose
  Chain terminals all fail `hc get` or `hc read`, so no Chain could be read.
  When there are no Chains (or only ignored terminals) it is `200` with
  `chains: []`. A problem in one Chain never hides the others: one unreadable Chain is skipped and the good Chains are returned.
- The response and logs never carry prompts, command lines, terminal output, resume commands or keys.

### Storage and corrupt database

- Database: `/config/.dev-server/api/settings.db`. The directory is
  `root:root 0700` and its files (database, journal/side files, generated
  tokens) are `0600`. Schema changes run as versioned migrations at start.
- Settings and keys survive a container recreate with the same volume.
- **The database wins.** When no database exists, the first boot imports
  `DEV_ENV_*` chain variables and provider key variables from the deploy env
  once; an env that names only a provider gets the agent that favors it.
  After that, the deploy env is ignored for those names, including for values
  deleted through the API. Unmanaged deploy values (`GH_TOKEN`,
  `GITHUB_TOKEN`, `GEMINI_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`,
  `COPILOT_PROVIDER_*`, `COPILOT_MODEL`, `PI_*`) keep following the deploy
  env. `DEVSERVER_*` names and the API tokens never enter the session env
  file.
- **A volume backup now contains provider keys.** They are stored unencrypted
  in the root-only SQLite database because the agents need them in their
  environment and a decryption key would sit in the same container. Treat the
  volume and its backups as secret material.
- **An unreadable database is never replaced, truncated or re-imported.** The
  file is left untouched. SSH still starts: the session env writer leaves out
  every managed name and still writes unmanaged deploy values. `/v1/status`
  answers authenticated `200` with `{"version": "...", "ok": false, "problem": "..."}`,
  data routes answer `503` with the same problem, the container log names the
  path and reason, and `doctor` prints `MISSING settings database: <problem>`.
  A failed session env publish keeps the database healthy: the save response is
  an error (`500`), `/v1/status` returns `ok: false`, `problem` and
  `problemKind: "publish"` with the persisted `hcRefresh` state, and `doctor`
  reports `OK settings database healthy` plus
  `MISSING session env publish: <problem>`.
- The boot writer writes `/run/dev-server/env` (`root:root 0600`, atomic)
  before sshd starts and does not depend on the API process. Changes after
  boot rewrite the file atomically before the response, so new SSH sessions
  see them at once. Open sessions, already-running kepler-server processes and
  existing hc terminals keep their old values.

### Published variables

`<STAGE>` is one of the six stages. A fallback inserts `FALLBACK_1_` or
`FALLBACK_2_` before the stage: `DEV_ENV_MODEL_FALLBACK_1_BABYSIT_PR`.
Fallback position fields use `DEV_ENV_<FIELD>_FALLBACK_<N>_<STAGE>`; primary
fields use `DEV_ENV_<FIELD>_<STAGE>`. Empty values publish no variable.

| Slot value | Variable | Example |
|---|---|---|
| Agent | `DEV_ENV_AGENT_<STAGE>` | `opencode` |
| Provider | `DEV_ENV_PROVIDER_<STAGE>` | `opencode-go` |
| Model | `DEV_ENV_MODEL_<STAGE>` | `opencode-go/deepseek-v4.1-flash` |
| Effort | `DEV_ENV_EFFORT_<STAGE>` | `high` |
| Modes | `DEV_ENV_MODES_<STAGE>` | `fast,ultracode` |

- The model variable carries `provider/model`; a mode delivered through the
  model id is left out of the modes variable.
- `DEV_ENV_PROVIDER`, `DEV_ENV_PROVIDER_FALLBACK_1` and
  `DEV_ENV_PROVIDER_FALLBACK_2` are also published for skillbook's existing
  names. Each carries `DEV_FLOW`'s provider for that position, or the first
  filled stage's in stage order when `DEV_FLOW` is empty.
- Provider keys publish as their documented variable, such as
  `OPENCODE_API_KEY`.

### Applying a change and background hc refresh

1. The write commits to the database.
2. The session env file is rewritten atomically from the database plus the
   unmanaged deploy values.
3. The response is sent.
4. In the background, the existing verified `hc server restart --fresh` path
   replaces the core environment so new hc terminals see the change; existing
   terminals stay alive.

One refresh runs at a time, and changes made meanwhile collapse into the
latest revision; a revision restarts the core at most once. A blocked or
failed refresh never blocks the API or a later save. It has a timeout
(`SETTINGS_API_HC_TIMEOUT_MS`, default 15000 ms) and retries with backoff
(`SETTINGS_API_HC_RETRY_MS`, base 2000 ms, capped 30000 ms). Its state
(`applied`, `pending`, `problem` with a non-secret reason) is in
`/v1/status` and `/run/dev-server/settings-api-status.json`. The applied
proof belongs to one container start: the entrypoint clears the stored
`hcRefreshRevision` and `hcRestartRevision` in
`/run/dev-server/dev-env-state.json` at every start. A new container or a
plain `docker restart` therefore verifies the running core against the
session env file and refreshes it once under the refresh lock when the core
is absent or its environment does not match. `/v1/status` stays `pending` or
`problem` until then. An API process restart in the same container with a
matching core restarts nothing. A restarted API process is supervised
without closing SSH sessions. `doctor` reports
`OK settings database healthy`, `INFO settings revisions: saved N, published M`,
and `hc refresh applied` (`OK`), `INFO hc refresh pending`, or
`WARN hc refresh problem: <reason>`; a failed publish or status-file write is
reported as `MISSING session env publish: <problem>` while the database verdict
stays healthy.

### Internal and test overrides

The settings API, its boot writer and its supervisor have no test-only
environment seams. The deploy env-file forwards every line to the container,
so the entrypoint clears internal test-seam names before boot and the API,
boot writer and supervisor ignore them. `docker/settings-api/seams.mjs`
(`TEST_SEAM_ENV_KEYS`) is the single owner of the names; the entrypoint's
clearing is generated from the registry into `docker/seam-clearing.sh`, and
`scripts/check-consistency.sh` keeps that generated artifact fresh. Setting
any internal test-seam name in the deploy env cannot change production paths,
timeouts, the process command, the supervisor pid path, hc snapshot/resume
behavior or `doctor` fixtures. The production API always listens on
`0.0.0.0:7322` and uses `/config` as the volume root; only CLI flags can move
or configure a test process.

Tests pass these overrides as CLI flags on the process invocation:

- `server.mjs` and `publish-env.mjs` accept `--volume-root` (default
  `/config`), `--version-file` (default `/etc/dev-server-version`),
  `--entrypoint` (default `/usr/local/bin/entrypoint.sh`),
  `--session-env-file` (default `/run/dev-server/env`),
  `--session-env-state` (default `/run/dev-server/dev-env-state.json`),
  `--hc-refresh-lock-file` (default `/config/.dev-server/hc-refresh-v2.lock`),
  `--status-file` (default `/run/dev-server/settings-api-status.json`),
  `--read-token-mirror-file` (default `/run/dev-server/api-read-token`),
  `--toolchain-file` (default `/etc/dev-server-toolchain`),
  `--models-dev-url` (default `https://models.dev/api.json`),
  `--cache-ttl-ms` (default 24h), `--cli-timeout-ms` (default 10000 ms),
  `--models-dev-timeout-ms` (default 15000 ms), `--max-line` (default 8191),
  `--host`/`--port` (server listen, default `0.0.0.0:7322`), `--chains-proc-root`
  (default `/proc`), `--chains-cache-ttl-ms` (default 10000 ms),
  `--chains-hc-timeout-ms` (default 5000 ms), and the hc test harness flags
  `--test-harness`, `--hc-binary`, `--verify-env-file` and `--verify-status-json`.
  Defaults match production; unknown flags are refused. The chain flags
  `--chains-proc-root`, `--chains-cache-ttl-ms` and `--chains-hc-timeout-ms` are test-only CLI flags, not deploy-env knobs; an env-file cannot set them.
- The supervisor accepts `--node` (default `node`), `--server` (default
  `/usr/local/lib/dev-server/settings-api/server.mjs`), `--pid-file` (default
  `/run/dev-server/settings-api.pid`), `--restart-delay` (default 1 s) and
  `-- <server flags>`. The entrypoint forwards its own command-line arguments
  to the boot writer and supervisor, so a container test passes server flags
  as the container command; `deploy.sh` and `docker-compose.yml` pass none,
  and an env-file cannot set command-line arguments.
- Script tests invoke these processes with the flags directly on scratch
  paths. Shared shell library tests (session-env, doctor, hc resume) still
  source their libraries with fixture paths in the environment; production
  clears the deploy-env copies at boot and the API hands default paths to the
  hc refresh driver.
- `SESSION_ENV_MAX_LINE` (default 8191 bytes) remains a deploy env operator
  knob, applied consistently to first-boot import, `PATCH`, key saves and
  session env publication so no oversized line reaches `/run/dev-server/env`.
  A test process can override it with `--max-line` (the flag wins over the
  deploy env).
- `SETTINGS_API_HC_TIMEOUT_MS` (default 15000 ms) and
  `SETTINGS_API_HC_RETRY_MS` (base 2000 ms, capped 30000 ms) remain deploy env
  operator knobs (stated above), not test-only seams.
- `OPENCODE_GO_API_KEY` is accepted as a first-boot import alias only
  (ADR-0022 decision 7); it is never stored as a provider or published.
  `OPENCODE_API_KEY` is `opencode-go`'s own key variable and the only one
  written to the session env.
