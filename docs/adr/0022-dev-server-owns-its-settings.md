# ADR-0022: The dev-server owns its settings

## Status

Accepted (2026-12-24). Supersedes the dashboard parts of ADR-0016 and amends
ADR-0002, which forbids keys in the volume. Amended by ADR-0023 (2026-12-30):
the one-token rule in decision 2 is replaced by an admin token and a read
token, and decision 2's every-request authentication rule is amended for
`GET /mcp` and `DELETE /mcp`, which answer `405` before authentication and
before the `Origin` check; REST routes and `POST /mcp` still need the token.

## Context

A dev-server used to poll a dashboard every 45 seconds for its chain
configuration (providers, models, efforts and provider keys). Without that
dashboard it could only be configured through its deploy env, and changing a
value meant recreating the container. The values lived only in `/run`, so a
recreate lost them until the next pull. Version 2.0.0 removes the dashboard
pull; a dev-server is a complete product on its own.

## Decision

1. **Settings live in the volume.** SQLite at
   `/config/.dev-server/api/settings.db`, in a `root:root 0700` directory with
   `0600` files. Schema changes run as versioned migrations at start.
   The database wins: when it does not exist, the first boot imports
   `DEV_ENV_*` chain values and provider key variables from the deploy env
   once (a provider alone selects the agent that favors it). After that the
   deploy env is ignored for those names, including for values deleted through
   the API. Settings and keys survive a container recreate with the same
   volume.

2. **One local API on stages and slots.** The API is JSON over HTTP, served by
   one Node process inside the container using built-ins only (`node:http`,
   `node:sqlite`). It speaks in stages and slots, never in `DEV_ENV_*` names;
   translating to variables is internal and follows skillbook's naming.
   Routes: `GET /v1/options`, `GET /v1/settings`, `PATCH /v1/settings`,
   `PUT /v1/keys/{provider}`, `DELETE /v1/keys/{provider}`,
   `GET /v1/status`. Every request, on every path and method, needs
   `Authorization: Bearer <token>`; a missing or wrong token gets `401` with no
   detail. The token comes from `DEVSERVER_API_TOKEN` in the deploy env;
   otherwise the first boot generates one at
   `/config/.dev-server/api/token` (root-only, readable over SSH with
   `sudo`). The deploy env wins, so the token rotates there. The token never
   reaches the session env file, the logs or an API response. The API listens
   on port `7322` inside the container; `deploy.sh` publishes it only when
   `DEVSERVER_API_PORT` is set, `DEVSERVER_API_BIND` defaults to `127.0.0.1`,
   and `docker-compose.yml` publishes it on `127.0.0.1` by default. Traffic is
   plain HTTP: use a proxy with HTTPS outside a trusted network and do not
   expose the port to the internet. A request body over 64 KiB is `413`;
   malformed JSON is `400`. The API never logs tokens, request bodies, keys or
   deploy env values. Production starts the boot writer, API process and
   supervisor with no test flags, and the entrypoint clears every internal
   test-seam name inherited from the deploy env-file (the seam registry,
   `docker/settings-api/seams.mjs`, is the single owner of
   `TEST_SEAM_ENV_KEYS`; the entrypoint clearing is generated from it and
   `scripts/check-consistency.sh` keeps the generated artifact fresh). Those
   overrides are CLI flags only: a
   deploy env-file cannot change the session env, state or lock paths,
   entrypoint whitelist, catalog URL/cache TTL/timeouts, API process command,
   supervisor pid path, or the hc snapshot/resume/doctor fixture paths and
   overrides; container tests pass them as container command arguments.
   `SESSION_ENV_MAX_LINE`, `SETTINGS_API_HC_TIMEOUT_MS` and
   `SETTINGS_API_HC_RETRY_MS` remain deploy env operator knobs (decisions 8
   and 9).

3. **A slot is complete on its own.** Each stage has `primary`, `fallback_1`
   and `fallback_2` slots, each carrying agent, provider, model, effort and
   modes. Any mix is allowed as long as the agent supports the provider and
   the provider has the model. Sending an agent without a provider selects
   that agent's favored provider; the model is never preselected. Changing the
   agent or provider clears model, effort and modes; changing the model clears
   effort and modes, unless those fields are sent in the same request. `null`
   clears a slot, model or effort; `[]` clears modes. `PATCH` validates and
   commits the whole request or nothing. `revision` is optional and optimistic:
   a stale revision gets `409` with the current revision and changes nothing;
   a request that changes nothing keeps the revision; a changing request
   increments it once.

4. **Refuse what is known wrong; warn what cannot be checked.** Unknown
   stages, slot positions and fields are refused (`422`, naming the field);
   unknown agents and providers are saved with a warning. A model absent from
   an authoritative agent CLI list is refused; a model that cannot be verified
   is saved with a warning. An effort or mode known not to be supported is
   refused; unknown support is a warning. `fast` with `ultrafast` in one slot
   is refused. A mode value is a single mode name; comma-composed values are
   refused. Warnings are persisted in the database and returned beside the
   settings. Any value the session env file cannot carry (line break, `#`,
   trailing backslash, or an overlong line) is refused with `422`. The refusal
   rule applies to writes; when `GET /v1/options` loads the model lists,
   stored slots are validated again and only their warnings are rewritten. A
   stored slot that a loaded list proves wrong gains a warning and is never
   refused, changed or deleted; the recompute does not change the revision
   and publishes nothing.

5. **This repository owns its catalog.** Stages (`GRILL`, `DEV_FLOW`,
   `IMPLEMENT_SPEC`, `CODE_REVIEW_LOOP`, `CREATE_PR`, `BABYSIT_PR`), slot
   positions, agents, their providers, favored providers, efforts, modes and
   provider key variables are catalog data in this repo; the API does not read
   skillbook's contract. Model lists come from the agent CLI when it can print
   one for that provider (`opencode models --standalone`, `pi --list-models`,
   `grok models`) and from models.dev otherwise. The API exposes each list's
   `source`, `date` and `problem` and each supported mode's `source`, `date` and
   `problem` (documented rules carry their rule date), caches lists in the
   database for 24 hours, and refreshes on `?refresh=true`. A failed refresh
   serves the last cached list with a problem; saving still works and options
   still answer `200`.

6. **Modes are catalog data, delivered two ways.** A client picks a mode by
   name and the API handles delivery. `fast` delivered as a model id applies
   when the provider lists both `<model>` and `<model>-fast`: the API offers
   `fast` on `<model>`, publishes `<provider>/<model>-fast` in
   `DEV_ENV_MODEL_*`, and leaves the mode out of `DEV_ENV_MODES_*` so it is not
   applied twice; the `-fast` ids remain directly selectable models. An agent
   CLI `#fast` variant (for example opencode printing
   `<provider>/<model>#fast`) is evidence of the `<model>-fast` sibling, so
   `fast` is offered on `<model>` and published as the `<model>-fast` id.
   Separate setting modes (`fast` on Claude Code and Codex, `ultrafast` on Codex,
   `ultracode` on Claude Code requiring `xhigh`) publish their mode names in
   the slot's modes variable; the consumer maps those names to Claude
   `fastMode`/`ultracode` or Codex `service_tier`. xAI documents `fast` for
   Composer 2.5 and Grok 4.7, but the installed `grok` has no flag for it, so
   `fast` stays out of the xAI catalog until a real run confirms its
   mechanism.

7. **Provider keys are write-only in root-only storage.** Keys are saved
   through `PUT /v1/keys/{provider}` and removed with `DELETE`; the API returns
   only which providers have a key, never a key value. They are stored
   unencrypted in the root-only settings database because the agents need them
   in their environment and a decryption key would sit in the same container.
   A volume backup now contains provider keys. Each key publishes in the
   provider's documented variable (`OPENROUTER_API_KEY`, `OPENCODE_API_KEY`,
   `OPENAI_API_KEY`, `XAI_API_KEY`, `ANTHROPIC_API_KEY`,
   `COPILOT_GITHUB_TOKEN`); `nousresearch/portal` has no key variable.
   `OPENCODE_GO_API_KEY` is accepted as an import alias only. `doctor`'s home
   `LEAK` sweep ignores those managed key values in the settings database
   files because they are expected there, and still scans those files for
   every other injected-key value, so an unmanaged secret written there is
   reported as `LEAK`.

8. **The session env file is published from settings.** The boot writer
   combines the entrypoint whitelist's unmanaged deploy values (such as
   `GH_TOKEN`, `GITHUB_TOKEN`, `GEMINI_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`,
   `COPILOT_PROVIDER_*`, `COPILOT_MODEL` and `PI_*`) and the image-owned
   `PONYTAIL_SKILL_PATH` read from the toolchain record with the slots and keys
   published from the database, writes `/run/dev-server/env` atomically
   (`root:root 0600`) before
   sshd starts, and does not depend on the API process. `PONYTAIL_SKILL_PATH`
   is published on every write, omitted when the record is missing or the value
   is empty, and a deploy value with that name never replaces it. `DEVSERVER_*`
   names and the API token are never written there. The API rewrites the file
   atomically after each committed change and before sending the response, so
   a new SSH session sees the change at once. Empty slot values publish no
   variable; `SESSION_ENV_MAX_LINE` (default 8191 bytes) remains a deploy env
   operator knob limiting every value accepted for the file. The model
   variable carries `provider/model`;
   `DEV_ENV_PROVIDER`, `DEV_ENV_PROVIDER_FALLBACK_1` and
   `DEV_ENV_PROVIDER_FALLBACK_2` carry `DEV_FLOW`'s provider for that
   position, else the first filled stage's in stage order. Open sessions,
   surviving kepler-server processes and existing hc terminals keep their old
   values.

9. **hc refresh runs in the background.** After the response, the API replaces
   the hc core environment through the existing verified
   `hc server restart --fresh` path (ADR-0016 lock, clean shell and environ
   verification). It reuses the `hc-refresh-v2.lock` protocol the hc resume
   watcher honors. One refresh runs at a time; changes made meanwhile collapse
   to the latest revision, and a revision restarts the core at most once. A
   blocked or failed refresh never blocks the API or a later save: it has a
   timeout (`SETTINGS_API_HC_TIMEOUT_MS`, default 15000 ms), retries with
   backoff (`SETTINGS_API_HC_RETRY_MS`, base 2000 ms, capped 30000 ms), and
   its state (`applied`, `pending`, `problem` with a non-secret reason) is
   persisted in the database and mirrored to
   `/run/dev-server/settings-api-status.json` and `GET /v1/status`. A failed
   session env rewrite or status-file write records `publish_problem` and the
   persisted hc refresh state `problem` with that reason; requests answer
   `500`, `/v1/status` and the status file report `ok: false`, `problem` and
   `problemKind: "publish"` with the persisted hc refresh state, and `doctor`
   reports `OK settings database healthy` plus
   `MISSING session env publish: <problem>`. A later successful publish clears
   the problem and restores the normal status. The supervisor restarts the API
   process if it dies without affecting SSH. The applied proof belongs to one
   container start: the database lives in the volume, so its stored applied
   and restart revisions prove nothing in a new container, and the refresh
   driver decides from the container state file
   `/run/dev-server/dev-env-state.json` (`hcRefreshRevision`,
   `hcRestartRevision`) instead of the database restart revision. On a new
   container with a stored applied revision (revision 0 included) it verifies
   the running core against the session env file and runs
   `hc server restart --fresh` once under the refresh lock when there is no
   core or its environment does not match. Until that verification passes, `/v1/status` reports `pending` or
   `problem`, never `applied`. The entrypoint clears both stored revisions
   once per container start before the boot writer and the API supervisor,
   keeping unrelated state fields, so a plain `docker restart` (which keeps
   `/run`) also verifies and refreshes again; an API process restart in the
   same container with a matching core keeps the proof and restarts nothing.
   One core restart per revision and container stays the rule.

10. **A corrupt database is never replaced.** An unreadable or invalid
    settings database is left untouched: it is never deleted, replaced,
    truncated or re-imported. `GET /v1/status` still answers authenticated
    `200` with `ok: false` and `problem`; data routes answer `503` with the
    same problem. SSH still starts: the session env writer omits every managed
    name and still writes unmanaged deploy values, exiting 0. The container log
    names the path and reason, and `doctor` reports
    `MISSING settings database: <problem>`. A missing, unreadable or corrupt
    settings API status file is also reported as `MISSING settings database:
    settings API status unreadable at <path>`. A failed session env publish is
    not a database failure: `doctor` keeps the healthy database verdict and
    reports `MISSING session env publish: <problem>` instead.

11. **The dashboard sync is removed.** `dev-env-sync`, its 45-second loop and
    `DEV_ENV_SYNC_INTERVAL`; `DEVSERVER_DASHBOARD_URL`,
    `DEVSERVER_DASHBOARD_TOKEN`, `DEVSERVER_DASHBOARD_HOST_IP` and
    `--add-host dashboard.local`; and the dashboard checks in `doctor`, their
    consistency pin and their tests are deleted, not kept as a fallback.
    `deploy.sh` warns by variable name only when an old env file still sets a
    removed variable and continues.

## Consequences

- ADR-0016's dashboard ownership, pull loop and dashboard-reachable status are
  superseded by decisions 1–11. PAM delivering the session env file, the
  injected-key whitelist, the clean hc refresh shell, the refresh lock and
  environ verification, legacy `~/.dev-env` retirement, and its recovery
  section still stand.
- ADR-0002's external-secrets rule is amended: provider keys imported or saved
  through the settings API and the generated API token live root-only in the
  volume. Injected keys that are not provider keys stay deploy-only. The
  volume backup is now sensitive material.
- The 2.0.0 release is a breaking change. An upgraded instance with no
  database imports the deploy env once; an instance whose values lived only on
  the removed dashboard must export them and load them through the API after
  the upgrade.
- Rejected: keeping the dashboard pull as a fallback; storing settings only in
  the deploy env; encrypting provider keys at rest (the decryption key would
  live in the same container); reading skillbook's contract at runtime; adding
  a web UI, CLI, TLS, multiple users or roles (TLS belongs to a proxy).
