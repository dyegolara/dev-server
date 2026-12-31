# dev-server

Replicable Dockerized SSH dev server with a floating-within-major agent toolchain.

**Versioning:** every PR bumps `VERSION` (semver) and adds a CHANGELOG entry —
CI enforces it. See [docs/VERSIONING.md](docs/VERSIONING.md).

A Dockerized SSH development server with a preinstalled CLI agent toolchain. Deployable on any Docker host (NAS, VPS, sandbox): one container = one isolated user with a persistent home directory in a volume.

## Requirements

- A Docker host with a running Docker daemon and the `docker` CLI.
- Bash and standard Unix tools (`base64`, `curl`, `sed`, `awk`).
- Python 3, or Docker for the container fallback used by `scripts/resolve-toolchain.sh`.
- For a remote deploy: SSH key access to the target host, with `ssh` and `rsync` on the local machine.
- Optional for local checks: `make`, `node`, `jq`, `python3` and PostgreSQL binaries; checks that need a missing tool report a named skip.

## Quick start

```bash
cp .env.example .env.my-server
# edit .env.my-server: CONTAINER_NAME, DEVSERVER_USER, DEVSERVER_PORT, VOLUME_PATH
mkdir -p secrets
# put your SSH public key(s) in secrets/keys.txt, one per line
base64 < secrets/keys.txt | tr -d '\n'          # paste into DEVSERVER_AUTHORIZED_KEYS_B64
./scripts/deploy.sh .env.my-server               # local Docker host
./scripts/deploy.sh .env.my-server user@host     # remote host over SSH
./scripts/verify.sh <host> <port> <user>         # verify the new container
```

Then connect with `ssh -p <port> <user>@<host>`.

## License

MIT. See [LICENSE](LICENSE).

## Contributing and outside pull requests

Outside contributions are welcome as pull requests. CI runs on GitHub-hosted
runners, and the repository is configured to wait for the maintainer's
approval before a workflow run from an outside contributor starts. Every PR
must bump `VERSION`, add the matching
`CHANGELOG.md` section (see [docs/VERSIONING.md](docs/VERSIONING.md)), and pass
the `test-all`, `version-bumped` and `leak-check` jobs.

Issues, pull requests, comments and CI logs are public. Do not include house
data, host names, private IPs, tokens or session IDs in them. The leak check
covers repository files; keep the same rule in every public message.

## What it does

- **Key-only sshd** (password auth disabled), TCP forwarding enabled.
- Parameterized user (`DEVSERVER_USER`, `DEVSERVER_UID`/`GID`, home = `/config` inside the volume).
- Toolchain baked into the image: `node` + `npm`, `bun`, `opencode`, `claude-code`, `copilot` (GitHub CLI), `pi`, `gh`, `git`, `python3`/`pip`/`venv`, `rg`/`fd`, `tmux`, `java` (JRE 17), `agent-browser`, `maestro`, `vercel`, `wrangler`, `pnpm` (corepack), and `build-essential` (`gcc`, `g++`, `make`). Downloads that publish checksums (node, gh) are sha256-verified at build time by a shared `verify-sha256` helper; every versioned tool resolves latest-in-major at build start and asserts its frozen version, so a build can't silently ship a drifting toolchain — and a routine rebuild never smuggles a new major.
- **Browser stack baked in** (see [Browsers & Playwright](#browsers--playwright)): pinned Playwright with its Chromium browsers under `/opt/ms-playwright`, Debian's `chromium`, and Playwright's full system dependency set — UI work verifies headless with zero setup.
- **Agent browser and Maestro** (see [Agent browser and Maestro](#agent-browser-and-maestro)): `agent-browser` drives the baked Chromium one command at a time; Maestro runs mobile and web UI flows on the bundled Java 17. No Android emulator or iOS simulator is baked: mobile flows need a reachable device or Maestro Cloud. Both are documented as baked skills for agents.
- **Local Postgres** (see [Local Postgres](#local-postgres)): server, client and contrib in the image; the cluster is initialized in the volume on first boot and stays **stopped** until a project starts it, so projects and their tests run with no Docker, no compose file and no setup.
- **Settings API** (see [Settings API](#settings-api)): the dev-server owns its chain settings and provider keys in a root-only SQLite database in the volume, exposes a local authenticated HTTP API, and publishes the session env file from it. The old dashboard pull is removed in 2.0.0.
- **Zero-touch agent permissions.** Claude Code, opencode, GitHub Copilot CLI, pi and Grok Build start with every permission granted. A legacy Cursor CLI config that already exists is set to `approvalMode: unrestricted`. Managed keys are re-asserted at boot (ADR-0001/0002). No approval prompts or onboarding dialogs, and user config edits in the volume are never clobbered.
- **Skill packs** in [Agent Skills](https://agentskills.io) format are installed into the image with the official [skills.sh](https://skills.sh) installer (`npx skills add <repo>`, the process both repos document) — `mattpocock/skills`, this project's skillbook, its referenced auth skills, and `caldoai/skills` (`untangle-codebase` only). The CLI version is pinned in `toolchain.env`; skill content is the repos' published state at build time. The entrypoint links them into the user's home at startup (`~/.claude/skills`, `~/.agents/skills`), so agents find them offline; an image-owned link is refreshed on every boot and an identical legacy copy is adopted as a link, while a copy that differs — or one the boot cannot compare — stays user state (ADR-0010). Each eligible baked skill is also registered as an OpenCode command (`/<name>`): eligible means a non-empty description and a command-shaped id (`^[a-z0-9][a-z0-9._-]*$`, matched case-insensitively), and an ineligible skill is skipped with a warning in the build log instead of vanishing silently. That registration is what makes skills such as `/grill-with-spec` discoverable, because Kepler's skill suggestions read the agent's command list.
- Agent servers self-install into the user's home on first client use — the image only ships the base toolchain.
- **Agent-facing environment contract.** The image publishes a short, always-loaded `AGENTS.md` at the volume root (`/config/AGENTS.md`): disposable container and volume as the truth, no Docker daemon, Linear through the GitKraken MCP server, Local Postgres stopped-by-default with the `pg_ctl` commands, eligible baked skills as `/` commands, and `doctor`/`preview`/image-gap as the verification path. A boot creates or refreshes the image link; a user file at that path is never touched. The detailed playbook remains the baked `dev-server-environment` skill (linked into `~/.claude/skills` and `~/.agents/skills` like the shared packs, refreshed at boot; a differing copy stays user state).
- **In-container doctor.** `doctor` reports the runtime state from inside the container (agent install targets, kepler-server install, install/update/run/read permissions, npm prefix, managed keys, browser stack, UI tooling, local Postgres, environment `AGENTS.md` delivery, skill commands, injected keys, git tuning, hc on PATH, settings database, inherited-fd refresh lock) — the same payload `verify.sh` pipes over SSH. Installed versions print as `INFO` lines: reported, never gated. `--quick` for a fast verdict, `--whoami` for one identity line, `--report-gap` to record an image gap, `--section <name>` to run one named section against a fixture home (the test seam); optional and environmental conditions warn without failing the contract.
- **Preview over SSH.** Inside the container, `preview <port>` prints the exact `ssh -L` command for an app you just started (and validates the port and forwarding); on the operator's machine, `scripts/preview.sh user@host <ssh-port> <local-port>` opens the forward and the browser.
- SSH host keys persist in the volume → the client's fingerprint never changes on container recreation.
- Optional global git tuning for large repos on slow disks (untracked cache, fsmonitor, index v4).
- Configurable DNS (default 1.1.1.1/9.9.9.9 — avoids slow LAN resolvers): `scripts/deploy.sh` reads comma-separated `DEVSERVER_DNS`, while `docker-compose.yml` reads `DEVSERVER_DNS_PRIMARY` and `DEVSERVER_DNS_SECONDARY` (one address per dns list item).
- **Path mirror for update continuity.** Recovered state that references its origin host's absolute paths (migrated worktrees, a kepler database) keeps resolving after the machine under it changes: `dev-server-mirror` maps the old home onto `/config`, applied at boot from `DEVSERVER_PATH_MIRROR` or from the volume record a live repair writes — so an update never orphans it (ADR-0006).

## Architecture: initial state vs recoverable state

| Layer | Lives in | Nature |
|---|---|---|
| Toolchain (versions as build-args) | **Image** | Initial state — rebuildable; handed to the dev user at boot (runtime-writable, see [PITFALLS #17](docs/PITFALLS.md)) |
| Host keys + authorized_keys + tuning | Volume (`/config/ssh_host_keys`, `/config/.ssh`) | Recoverable |
| Local Postgres cluster (data + config) | Volume (`/config/.dev-server/postgres`) | Recoverable |
| Settings database and API token (`/config/.dev-server/api/`) | Volume (`settings.db`, `token`) | Recoverable, root-only (`0700` dir, `0600` files); a volume backup contains provider keys |
| Environment `AGENTS.md` (`/config/AGENTS.md`) | Volume (link to the image source, or user file) | Link refreshed; user file is state |
| Repos, worktrees, agent sessions, CLI auth | **Volume `/config`** (= user HOME) | Recoverable — the real state |

Rule: **the container is disposable, the volume is the truth.** `docker rm -f` + recreate loses nothing.

## Browsers & Playwright

The image ships a working browser stack (ADR-0003): a fresh instance drives a browser over SSH with nothing installed.

- **What is baked**: the pinned Playwright version (`PLAYWRIGHT_VERSION` in `toolchain.env`), its Chromium browsers under `/opt/ms-playwright`, Debian's `chromium` on the PATH, and the full system dependency set Playwright defines for Chromium (fonts included). The dependency list is derived at build from the pin (`npx playwright install-deps chromium`), never frozen in this repo.
- **Session env**: login shells export `PLAYWRIGHT_BROWSERS_PATH` (pinned in `toolchain.env`, default `/opt/ms-playwright`) and `PLAYWRIGHT_SKIP_BROWSER_GC=1`. The browsers directory is handed to the dev user at boot, so a project's own Playwright can add revisions there.
- **Other Playwright versions**: the baked browsers only serve the pin — Playwright couples each npm release to an exact browser revision. Point another version at Debian's Chromium in one line:

  ```js
  chromium.launch({ executablePath: '/usr/bin/chromium' })
  ```

- **Puppeteer**: `PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium` (or `executablePath` in `launch()`).
- **MCP browser servers**: pass the same path through the server's executable-path option (`executablePath: '/usr/bin/chromium'`).
- **Raw CLI**: the image appends the container flag through `/etc/chromium.d/dev-server`, so Chromium starts without it; the documented `chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank` is equally valid and keeps the command portable outside the image.
- **Fonts**: the dependency set carries the fonts, so screenshots render text. One-off manual check (real glyphs, not placeholder boxes):

  ```bash
  printf '<h1 style="font-size:64px">dev-server</h1>' > /tmp/fonts.html
  playwright screenshot file:///tmp/fonts.html /tmp/fonts.png
  ```

- **A missing system library is an image gap**: report it and fix the Dockerfile — a runtime `apt` install evaporates on recreation (see [PITFALLS #21](docs/PITFALLS.md)). The baked contract is also documented as a skill in the agent's home (`dev-server-browsers`).

## Agent browser and Maestro

- **agent-browser** (pinned in `toolchain.env`) is the agent-native browser CLI:
  one short command per step, `snapshot` returning accessibility-tree refs, and
  a background daemon holding the page between calls. It drives the baked
  Debian Chromium through `AGENT_BROWSER_EXECUTABLE_PATH`; no Chrome for
  Testing download is needed. Its guide ships inside the CLI:
  `agent-browser skills get core`.
- **Maestro** (pinned in `toolchain.env`) is the mobile and web UI testing CLI,
  installed under `/opt/maestro` with a headless Java 17 runtime. Flows are
  YAML; `maestro check-syntax` validates them offline and
  `maestro test --headless` runs web flows against the baked Chromium.
- **No emulator is baked.** A Linux container has no iOS simulator, and an
  Android emulator needs the Android SDK, KVM and gigabytes of images. Mobile
  flows need an Android device or emulator reachable from the container, or
  Maestro Cloud (`MAESTRO_CLOUD_API_KEY`; not injected by default). A missing
  device is not an image gap.
- **Container flags.** `/etc/chromium.d/dev-server` adds the
  container-required `--no-sandbox --disable-dev-shm-usage` to Debian
  Chromium, so Maestro's web driver and any other driver get the same posture
  Playwright already uses.
- **Agent docs.** The `dev-server-browsers` skill covers agent-browser; the
  `dev-server-maestro` skill covers flows, devices and MCP. Both are linked
  into the home at boot and registered as OpenCode commands.
- **Cost.** Roughly 680 MB: 116 MB for agent-browser, 379 MB for Maestro and
  185 MB for the JRE.

## Local Postgres

The image ships PostgreSQL (server, client and contrib); the cluster is
**Recoverable state** and lives in the volume at
`/config/.dev-server/postgres`. The entrypoint initializes it on first boot
and leaves it **stopped**. Start it when a project needs it:

```bash
PGDATA=/config/.dev-server/postgres
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" -l /config/.dev-server/logs/postgres.log start
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" status
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" stop
```

- **Standard port 5432**, role `postgres`, password `postgres`, database
  `postgres`:

  ```bash
  psql -h 127.0.0.1 -p 5432 -U postgres -d postgres
  # postgresql://postgres:postgres@localhost:5432/postgres
  ```

- **One cluster, one port.** The image defines no project-specific alias and
  no deploy-time opt-out. A project whose committed config names another port
  overrides it locally.
- **`postgresql-contrib` is installed**, so migrations that create
  `uuid-ossp`, `pgcrypto` and the other contributed extensions succeed.
- **`doctor` distinguishes the states**: the client binaries and the
  initialized cluster are hard checks; stopped reachability is a `WARN` (the
  expected state); the standard login and `uuid-ossp` become hard checks only
  while the server runs.
- **Major upgrades.** The cluster belongs to the PostgreSQL major that
  initialized it. A Debian base bump that changes the major cannot read the
  old data directory: dump before the update, or remove the cluster directory
  and restore. The entrypoint refuses to prepare a mismatched cluster and
  says so.

The server listens on `localhost` only; the container is the security
boundary, and local `trust` authentication is the zero-touch posture.
Projects create their own roles and databases when their migrations run.

## Settings API

A dev-server owns its chain settings and provider keys. They live in a
root-only SQLite database in the volume and are read and changed through a
local HTTP API; no client is built into the server. The dashboard pull that
used to supply them is removed in 2.0.0 (see [Removed dashboard sync](#removed-dashboard-sync)
below). The design is recorded in [ADR-0022](docs/adr/0022-dev-server-owns-its-settings.md).

### Endpoints

| Method and path | Purpose |
|---|---|
| `GET /v1/status` | Version, health, saved and published revisions, and the last hc refresh state |
| `GET /v1/settings` | Current settings, warnings, and which providers have a key |
| `PATCH /v1/settings` | Change slots, optionally with an optimistic `revision` |
| `GET /v1/options` | Catalog: stages, slot positions, agents, providers, models, efforts and modes |
| `GET /v1/chains` | State of the Chains on this dev-server: Stage, worktree, Slot and preset values |
| `PUT /v1/keys/{provider}` | Save a provider key: `{"key": "..."}` |
| `DELETE /v1/keys/{provider}` | Delete a provider key |

The API speaks in stages and slots, never in `DEV_ENV_*` names. Every stage
(`GRILL`, `DEV_FLOW`, `IMPLEMENT_SPEC`, `CODE_REVIEW_LOOP`, `CREATE_PR`,
`BABYSIT_PR`) always returns all three slot positions (`primary`,
`fallback_1`, `fallback_2`); an empty slot is `null`.

### Authentication and network

Every request, on every path and method, needs
`Authorization: Bearer <token>`. A missing or wrong token gets `401` with no
detail.

- The token is `DEVSERVER_API_TOKEN` when set in the deploy env. Without it,
  the first boot generates one and stores it root-only at
  `/config/.dev-server/api/token` (directory `root:root 0700`, file `0600`),
  readable over SSH with `sudo cat /config/.dev-server/api/token`. When both
  exist, the deploy env wins, so rotate the token there.
- The token never reaches the session env file, the logs or an API response.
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
export TOKEN=replace-with-your-api-token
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
and returned by `GET /v1/settings` until the field changes or is cleared. Any
value the session env file cannot carry (line break, `#`, trailing backslash,
or a line that is too long) is refused `422`.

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
  when hc reports one. A finished terminal's `finished_ms` only orders ended Stages
  when choosing the current Stage; it never replaces the Stage start. hc does
  not record the exact launch time of an ended launch in a reused terminal;
  when no later `status_ms` exists, `created_ms` is kept, so it can predate
  that launch. The 7-day window, the newest-first order and the stalled-marker
  freshness check all use this same corrected Stage start; a fresh marker on
  a finished terminal still marks it `failed`, while a marker at or before
  the Stage start is ignored.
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
  token) are `0600`. Schema changes run as versioned migrations at start.
- Settings and keys survive a container recreate with the same volume.
- **The database wins.** When no database exists, the first boot imports
  `DEV_ENV_*` chain variables and provider key variables from the deploy env
  once; an env that names only a provider gets the agent that favors it.
  After that, the deploy env is ignored for those names, including for values
  deleted through the API. Unmanaged deploy values (`GH_TOKEN`,
  `GITHUB_TOKEN`, `GEMINI_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`,
  `COPILOT_PROVIDER_*`, `COPILOT_MODEL`, `PI_*`) keep following the deploy
  env. `DEVSERVER_*` names and the API token never enter the session env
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
`/run/dev-server/dev-env-state.json` at every start, so a new container or a
plain `docker restart` verifies the running core against the session env file
and refreshes it once under the refresh lock when the core is absent or its
environment does not match; `/v1/status` stays `pending` or `problem` until
then, while an API
process restart in the same container with a matching core restarts nothing.
A restarted API process is supervised without closing SSH sessions. `doctor`
reports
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

### Removed dashboard sync

The old dashboard sync is removed in 2.0.0: the `dev-env-sync` loop and
`DEV_ENV_SYNC_INTERVAL`, `DEVSERVER_DASHBOARD_URL`,
`DEVSERVER_DASHBOARD_TOKEN`, `DEVSERVER_DASHBOARD_HOST_IP` and the
`--add-host dashboard.local` argument, plus the dashboard checks in `doctor`
and their tests. `deploy.sh` warns by variable name only when an old env file
still sets one of those variables and continues.

## Usage

```bash
cp .env.example .env.my-server       # fill in variables (see example)
# SSH keys as base64 (1+ keys, one per line in the file):
base64 < secrets/keys.txt | tr -d '\n'          # paste into DEVSERVER_AUTHORIZED_KEYS_B64

./scripts/deploy.sh .env.my-server               # local
./scripts/deploy.sh .env.my-server user@host     # remote (builds on the target host)
./scripts/verify.sh <host> <port> <user>         # validates toolchain + browser stack + tuning + network
```

## Local checks

```bash
./scripts/check-consistency.sh   # copied lists and runtime paths still agree
./scripts/test-all.sh            # every shell/unit check (no Docker daemon)
make test                        # same, on a host with make
```

Checks that need a missing host tool report a named skip: without `make` (the
image has none) the Makefile build and version-guard cases skip, and a host
without PostgreSQL skips the cluster-lifecycle cases. ADR-0013 records the
suite's shape — the runner, the make-less skip and the per-script helpers.

## Migrating state from an existing server

```bash
# clones home dirs + CLI credentials from a source into the new volume.
# Run it from one of the two machines; pass '-' for the machine you're on.
./scripts/seed.sh <src user@host> - <dest-volume> --dirs dev,workspace --uid 1000 --gid 1000
./scripts/seed.sh - <dest user@host> <dest-volume> --dirs dev --uid 1000 --gid 1000
```

If the source uses absolute paths of its own (e.g. `/Users/<user>`), set `DEVSERVER_PATH_MIRROR=1` with `DEVSERVER_PATH_MIRROR_TARGET=<user>` before deploying (a missed mirror can be repaired live — see [Updating a live server](#updating-a-live-server)).

## Updating a live server

An update is `deploy.sh` again with the same env file: the image is rebuilt
(latest-in-major, frozen into the new image), the container is recreated,
the volume (`VOLUME_PATH`) is re-mounted — nothing inside `/config` is
touched.

For an owner-ordered upgrade that snapshots hc terminals, Kepler sessions,
and bare agent processes and revives every revivable terminal, use
`scripts/upgrade-instance.sh` from this repo on the host (see ADR-0021).
Protocol: **announce → snapshot →
act → restore → verify N/N → report**. Backups land under
`/opt/dev-servers/<container>-preupgrade-<stamp>/` (`UPGRADE_BACKUP_BASE`
overridable) with `agents.json`, Kepler CSV, `app.db`, and `docker inspect`.
`--dry-run` (in any position) and `SNAPSHOT_ONLY=1` never wait and never
recreate. They run the busy check once, ignore `WAIT_MAX`, build the plan
from the readable snapshot parts, and print the snapshot, the unrevivable
report, the Herdr post-check, and as the last line `plan: <compact JSON>`
with stops, comes back, cannot come back (each with its reasons and whether
it is `approvable`), unknown, busy and the busy reasons. The line carries no
time, process ids, backup paths, prompts, environment values or tokens.
`--dry-run` writes nothing in the container, the volume or images, never
calls the deploy step, does not back up `app.db`, and leaves nothing on the
host: its working files live in a private temporary directory removed on
every exit. `SNAPSHOT_ONLY=1` prints the same plan and keeps its backup
directory, because the snapshot is its purpose. A snapshot with anything
under `unknown` leaves neither `agents.json` nor `live-sessions.csv` under
its trusted name, so the deploy guard refuses it; while hc or kepler-server
is unreadable, a top-only agent process or chain stage is listed under
`unknown`, not as a loss. Kepler items carry `name: null` in the plan line
because a Kepler label can be a copy of a message, while
`live-sessions.csv` keeps the label. A real upgrade keeps its wait and its
exit 10; after the wait it takes the snapshot and prints the `plan:` line
before the unrevivable gate and the deploy, while a wait abort prints no
`plan:` line.

During an upgrade, the script is the only program that relaunches terminals.
It writes an upgrade hold into the volume (`/config/.dev-server/hc-upgrade-hold`,
one line `<expiry> <owner>`, default 30 minutes) before `deploy.sh` removes the
old container, and `deploy.sh` writes or renews it again right before removal.
While a valid hold exists, the boot-time hc resume watcher stands aside: no
`hc run`, typed command, `hc label`, record write or layout write. The upgrade
does not rely on a fixed 45 s wait after the recreate, and the deploy guard
skips its post-recreate wait and N/N; the upgrade's own N/N is the verdict.
Only the upgrade path takes a hold, so a plain `deploy.sh` or restart still
lets the watcher relaunch. An expired, empty or unreadable hold counts as no
hold and the watcher logs `hc-resume-watcher: ignoring upgrade hold: <state>`
once per state change. The hold is separate from the refresh lock and does
not block the hc refresh.

After the recreate the upgrade waits for boot, then with a bound
(`UPGRADE_REFRESH_WAIT_SEC`, default 90 s) until the settings API reports the
hc refresh `applied` for this container: a new container verifies its core
against the session env file and refreshes once under the refresh lock before
`/v1/status` says `applied`. If the bound passes, it logs the state and reason
and goes on; the run still exits 41 if the refresh is not `applied` at the
final check.

The hold carries the id of the upgrade run. An unexpired hold of another run
stops the upgrade with exit 10 (`busy, nothing changed`) and changes nothing.
Only that conflict and a failed read of an existing regular hold refuse the
upgrade before the container is removed; a failed first hold write is not a
refusal: `deploy.sh` writes the hold again before removal, and after the
recreate the first renewal reads that hold and renews it as the run's own
instead of taking it again. After the recreate a run renews only its own
unexpired hold, by progress (before each hc launch and each Kepler reconnect),
never by a heartbeat; a
hung or killed script loses the hold after at most 30 minutes and the watcher
takes over. A failed renewal while the hold is still valid and its own is
logged once with its reason and does not change the run or its exit code. A
lost hold is final: the run launches and writes nothing more to hc or Kepler,
waits with a bound (`UPGRADE_HOLD_LOST_WAIT_SEC`, default 600 s) for the
watcher, and exits with the real result of its final check (0, 40 or 41). The
script removes only its own hold, on every exit path.

Exit codes (the table is in ADR-0021): **2** unknown flag, an empty
`--approved-plan` value, or a refused approved plan (missing, unreadable,
empty, malformed, another format version, another container, or together
with `--dry-run` or `SNAPSHOT_ONLY=1`); **10** the busy check timed out on a real upgrade (hc
agents, chain stages or Kepler sessions still busy), the pre-recreate or
approved-plan second busy check found the container busy, or an unexpired
upgrade hold belongs to another run (`another upgrade holds it`, `busy,
nothing changed`); **11** the snapshot step failed, a second snapshot or plan failed,
or a `/tmp` copy failed after the approved plan's build, or in a dry run the
container cannot be inspected or the plan cannot be built (no `plan:` line);
**12** plan ready, the instance is busy now: an hc agent, chain stage or
Kepler session is busy, or a part is unreadable (hc core down, failed
`hc ls`/`hc get`, failed `docker top`, a running kepler-server that does not
answer with a list); the plan line lists busy and unknown, and a dry run
never exits 10; **13** approved-plan mismatch: a new or moved `cannot come
back` item, an item without a stable id, an `unknown` part or a new handoff
path stops the upgrade with the container untouched (no runtime limits),
each stop printed, and the fresh `plan:` line last; **20** `deploy.sh`
failed, or the final previous-image promotion/hold drop failed after a
successful upgrade (logged as `previous image: ...`); runtime limits are
still re-applied when the container exists; **30** unrevivable items (print
jobs, chain stages, missing cwd, `/tmp` handoffs, bare agents, uncertain
prompts, or `--continue` rows beside another row of the same agent in the
same cwd) without `DEVSERVER_ACK_UNREVIVABLE=<container-name>`; **40** N/N
mismatch or missing kepler-server `revived N/M` verdict after revive (with
an approved plan only approved losses are excluded, printed on `approved
losses: ...`); **41** Herdr layout or snapshot label check failed on the
upgraded instance, or the hc refresh was still not `applied` at the final
check (state and reason named). A dry
run prints the plan before any of 12, 41, 30 or 0; the result order is 11,
12, 41, 30, 0. A `deploy.sh` exit of **51** is not a failed deploy: the
container was recreated, and `upgrade-instance.sh` runs its own revive and
exits with its own verdict. A `deploy.sh` snapshot guard exit of 52 maps to
13, and 53 or 54 maps to 11.

`--approved-plan <file>` takes the JSON of a `plan:` line without the
prefix. The file is read once before the wait; it is refused with exit 2
before the wait, snapshot or build when missing, unreadable, empty,
malformed, of another format version, naming another container, or given
with `--dry-run` or `SNAPSHOT_ONLY=1`; nothing falls back to "no plan
given". Each fresh plan is compared one to one by kind and stable id, never
by name or folder. The upgrade stops with exit 13 when a `cannot come back`
item is not under `cannot come back` in the approved plan (including one
moved from `comes back` or `unknown`), when the fresh plan has anything
under `unknown`, when an item has no stable id (`approvable: false`), or
when a `/tmp/handoff-*` path is new. A session that ended and a new session
that comes back continue; an approved handoff path matches on kind plus
exact path, and its content may change because the upgrade copies the
current file. The approved plan's `busy` flag and the dev-server version are
not part of the check. The approved plan is the ack for the items it lists,
and only for them: with the flag `DEVSERVER_ACK_UNREVIVABLE` is ignored
everywhere, including the guard in `deploy.sh`, and exit 30 cannot happen
because an unapproved item is a 13 mismatch. Order with an approved plan:
validate the plan (2), wait (10), snapshot, print the plan line and compare
(13), build the image in `deploy.sh`, busy check once with no wait (10,
`busy, nothing changed`), new snapshot, recomputed plan, print the plan
line and compare (13), copy the new snapshot's `/tmp` files into the volume
(a failed copy, including a handoff gone by then, prints the path and error
and exits 11 with the container untouched), then the snapshot guard on the
new snapshot, the last busy look (10) and removal. The new snapshot
replaces the first one for the guard, recreate, revive, N/N, layout and
Kepler reconnect; the last `plan:` line in the output is the one in effect.
With the flag, final N/N and Kepler `revived N/M` exclude only items under
`cannot come back` in both the approved plan and the final snapshot,
matched by kind and stable id; the remaining expected items match live
terminals first, and anything under `comes back` in the final snapshot that
is missing exits 40 even if the approved plan had it as a loss. The
excluded items print on their own `approved losses: ...` line with kind,
id, agent, name and folder, with 0 and with 40, and the line is left out
when there are none; a copied handoff file is not a loss. Without the flag,
the ack and the count stay as before.

After a recreate the instance has a new hc core id, so a host that had it in
`hc machine` refuses to talk to it. On every exit after a recreate (success,
failure or a signal), `upgrade-instance.sh` prints two commands and does not
run them. Run them on the host that holds the old hc machine entry:

```bash
hc machine rm <machine-name>
hc machine add <user>@<host>:<port> --name <machine-name>
```

The script fills in the linux user and, when the env file gives
`DEVSERVER_PORT`, the SSH port; replace `<machine-name>` with the name shown by
`hc machine ls` and `<host>` with the host ssh uses to reach the server (an ssh
config `Host` alias can replace `user@host:port` as the add target). A run that
did not recreate the container prints neither command.

Herdr worktrees must receive `herdr.space` and `herdr.tab` at
`hc run` time so they nest under repo spaces in the app. `upgrade-instance.sh`
passes its backup directory to `deploy.sh` as `DEVSERVER_DEPLOY_SNAPSHOT`.

The Herdr app keeps its layout (spaces, tabs, panes, and their names) in the
hc core, not on the Mac. The layout is the core document `herdr-app`, and each
pane in it names its terminal by address. A revive relaunches every revivable
terminal and never a live chain stage, so each relaunched terminal gets a new
address and hc gives freed addresses to other terminals. The revive rewrites
the document so each pane follows its terminal; a pane whose terminal was not
revived, including a chain stage, is removed:

- The snapshot saves the document as `herdr-layout.json` in the backup
  directory. If the app never connected, the document is null: the snapshot
  saves it with no warning, and the revive leaves the layout alone. If the
  read fails (for example, the hc core is stopped), the run logs
  `snapshot warning: herdr layout not saved: <cause>` and goes on.
- After the revive, `upgrade-instance.sh` rewrites the document from that
  saved copy. Each pane moves to its terminal's live address. A pane whose
  terminal did not come back is removed, then a tab left empty, then a space
  left with no tab. Ids, names, folders, and sizes stay as they were. If the
  core already holds that result right before the write, nothing is written.
  The comparison is with the core, not the saved copy, because the boot-time
  watcher may have rewritten the document since the snapshot.
  After a write, the run logs
  `herdr layout rewritten to live addresses (version <n>)`.
- A write that hits a version conflict re-reads the document, compares again,
  and retries once. If the retry fails, the write fails for another reason, or
  the read before the write fails, the run prints
  `revive error: herdr layout not rewritten: <cause>`.
- Unless the read or write failed, every pane of the resulting document,
  written or already in the core, must sit on a live terminal whose `herdr.space` is the pane's
  space. Each pane that does not prints
  `revive error: herdr layout pane <pane> at <address>: space <id>, terminal herdr.space <id>`.
  These lines do not change the N/N verdict or the exit code.
- A terminal that had no `herdr.tab` label in the snapshot gets the id of the
  document tab that held its pane. This also applies to a terminal that the
  boot-time watcher relaunched before the revive: the upgrade sets the labels
  with `hc label`, over the ids the watcher gave it. The document never
  overwrites a label the snapshot had.
- A terminal that had no `herdr.space` label in the snapshot takes its
  folder's space, so the upgrade does not split a folder across two spaces.
  That is the space the snapshot had for a terminal in the folder; else the
  space of a document tab that held a pane of the folder, when the snapshot
  recorded that pane's terminal without `herdr.tab`; else the space a live
  terminal there already has. If the snapshot already had the folder in two
  spaces, the terminal takes its pane's space when it is one of them and the
  snapshot recorded it without `herdr.tab`. The document-tab fallback only
  considers panes of terminals the snapshot recorded without `herdr.tab`.
- A terminal takes no tab from the document if the snapshot had its
  `herdr.tab`, if its `herdr.space` differs from the space of that document
  tab, or if the document has no pane for it. When the upgrade launches a
  terminal that still has no `herdr.tab`, it creates an id in the app's form:
  `tb` followed by 32 hex digits. New space ids are `sp` followed by 32 hex
  digits.

The boot-time watcher (ADR-0019) remaps and removes panes the same way when it
relaunches terminals after a container restart. It does not give a terminal a
tab id from the document; only an upgrade does that. It reads the document
before it relaunches anything and rewrites it afterwards, unless no pane changes. A row it could not relaunch
on that tick (still starting, or hc gave no address) keeps its pane on its
old address, unless that address now shows another terminal; then the pane
goes. It logs the rewrite, or why it failed, with the `hc-resume-watcher:`
prefix.

Before each launch the upgrade reads a current live list (one `hc ls --json`
plus `hc get` only for addresses new since the last read or the wanted name)
and adopts a live terminal that is already the same session instead of
launching it again: counted once, its missing labels restored, no revive
error. After a `name_taken` failure it reads the holder the same way; a holder
that is not the same session stays missing with a reason naming what it runs.
Same session means the same folder and the same program: the resume id when
the row has one, else the snapshot argv or the argv the revive launches. A
named row also requires the live name, and then `herdr.tab` and `herdr.space`
are not part of the identity (hc names are unique among live terminals); an
unnamed row without a resume id keeps the Herdr label match. A name alone
never proves a session: a live bare shell with the row's name stays missing
(exit 40). The revive, final N/N, approved-plan count, layout address map and
manual revive use this one rule, one live terminal per row.

Every snapshot label of a restored terminal (`herdr.space`, `herdr.tab`,
`where`, `title` and any other) is restored at launch and checked at the end,
adopted rows included, and the layout document points at the live terminal. A
label missing or holding another value prints `revive error: terminal <addr>
... label <key>=<value> ...` and exits 41; a missing session still exits 40
first. `herdr.seen` is the app's read state: it is restored when present but
never fails the check.

The volume resume record (`/config/.dev-server/hc-resume-record.json`) follows
the revive. A new core reuses old address numbers, so after the recreate and
before the first launch, under the hold, every record row gets a unique
`preupgrade-` address (only the address changes). After the revive and final
N/N, from a clean live list, the record is rewritten from the live terminals:
rows for terminals not in the snapshot or closed before the upgrade are gone,
and a row whose session the final N/N reports missing keeps its old row. An
earlier end leaves the record as it was (rekeyed after a recreate); a rewrite
failure logs `resume record not rewritten: <reason>` without changing the exit
code. A run that lost its hold leaves the record to the watcher.

Whoever runs a plain `deploy.sh` update parks live multiplexer sessions first,
with that multiplexer's own command. Recreating the container kills the
processes. `deploy.sh` does not stop a multiplexer for you.

1. **Pick an idle window.** `deploy.sh` refuses to recreate while agent
   sessions are active or work under `/config` is unpushed/uncommitted (the
   quiescence gate). The gate names each reason and classifies it:
   `gate[work]` (uncommitted/unpushed work, which survives a recreate) is
   waivable with `--force`; `gate[live]` (an active login session or agent
   process, which a recreate kills for good) is not — it needs
   `DEVSERVER_KILL_SESSIONS=<container-name>` on the command line, and only on
   the owner's explicit order. `./scripts/deploy.sh <env> [user@host]
   --gate-only` answers "is this a safe window?" without building. If labeled
   hc terminals or live agents are running, `deploy.sh` also requires a fresh
   upgrade snapshot (`DEVSERVER_DEPLOY_SNAPSHOT=<backup-dir>` from
   `upgrade-instance.sh`, or `--snapshot` to take one in place) and exits
   **50** without it; after recreate it verifies N/N (**51** on mismatch).
   See ADR-0007.
2. **Deploy, then verify.** `./scripts/deploy.sh <env> [user@host]`, then
   `./scripts/verify.sh <host> <port> <user>` — the same payload as the
   in-container `doctor`, green on the new container.
3. **Every rebuild ships as its own `VERSION`.** Same `VERSION` with a
   different toolchain cannot exist: CI refuses any PR without a semver bump
   plus its `CHANGELOG.md` section.

An in-container update of an agent binary is ephemeral by design: it uses
that agent's own updater, lands through the same channel into the same
target, and works until the next recreation. The next deploy resolves
equal-or-newer, so the update never needs to survive, and a deploy after
an update never downgrades silently. kepler-server's `Update` is one way to
invoke those updaters. Never disable the
agent self-updaters to "hold" a version: hold it by moving the major range
in `toolchain.env` instead.

**Rollback:** `<image>-prev` names the last good image to go back to. Before
a build, `deploy.sh` holds the running image under `<image>-prev-hold`; an
existing hold tag from an earlier failed attempt is kept, so the failed
attempt's image never becomes `<image>-prev`. After the last pre-recreate
check and right before `docker rm`, `deploy.sh` sets `<image>-prev` to the
held image and verifies it; if it cannot set or verify that tag, it stops
with the reason before touching the container. Setting `<image>-prev` removes
an older generation only when no tag points to its id, never another
instance's tag; a failed build or refused recreate (including a busy second
look) leaves `<image>-prev` and the container unchanged. An upgrade that
fails after the recreate has `<image>-prev` naming the image that was running
before the attempt (or the last good one after an earlier failed attempt). A
successful deploy (`deploy.sh` exit 0 run on its own, or `upgrade-instance.sh`
exit 0) drops the hold tag, so at most two generations of this image stay
tagged. If the running image cannot be held, `deploy.sh` stops before
building or touching the container. If a successful upgrade cannot drop the
hold tag, it fails with a reason (exit 20 from `upgrade-instance.sh`). A first
install has no `<image>-prev`.

To go back, check that `<image>-prev` exists, take a fresh snapshot, recreate
the container from `<image>-prev` with the same image tag (`DEVSERVER_IMAGE`,
or the default `dev-server:$DEVSERVER_USER`), DNS arguments, API port
publication, volume and env file, then revive sessions from that snapshot and
verify. The revive restores the snapshot's hc terminals from its `agents.json`
with the upgrade's labels, layout and launch rules, and reconnects the Kepler
sessions from `live-sessions.csv`. `<host>` is your `user@host` for
`verify.sh`:

```bash
set -e
set -a; . .env.my-server; set +a
image="${DEVSERVER_IMAGE:-dev-server:$DEVSERVER_USER}"
if ! docker image inspect -f '{{.Id}}' "${image}-prev" >/dev/null 2>&1; then
  echo "no ${image}-prev image to go back to; nothing was changed" >&2
  exit 1
fi
backup="${ROLLBACK_BACKUP:-${UPGRADE_BACKUP_BASE:-/opt/dev-servers}/$CONTAINER_NAME-preupgrade-rollback}"
if [ -z "${ROLLBACK_BACKUP:-}" ]; then
  SNAPSHOT_ONLY=1 UPGRADE_STAMP=rollback ./scripts/upgrade-instance.sh .env.my-server \
    "$CONTAINER_NAME" "$DEVSERVER_USER"
else
  if [ ! -f "$backup/live-sessions.csv" ]; then
    echo "no live-sessions.csv in $backup; nothing was changed" >&2
    exit 1
  fi
  if [ ! -f "$backup/agents.json" ]; then
    echo "no agents.json in $backup; hc terminals would not be restored; nothing was changed" >&2
    exit 1
  fi
fi
dns_args=()
IFS=, read -ra dns_list <<<"${DEVSERVER_DNS:-1.1.1.1,9.9.9.9}"
for d in "${dns_list[@]}"; do dns_args+=(--dns "$d"); done
api_args=()
if [ -n "${DEVSERVER_API_PORT:-}" ]; then
  api_args=(-p "${DEVSERVER_API_BIND:-127.0.0.1}:$DEVSERVER_API_PORT:7322")
fi
docker rm -f "$CONTAINER_NAME"
docker run -d --name "$CONTAINER_NAME" --restart always \
  "${dns_args[@]}" "${api_args[@]}" \
  -p "$DEVSERVER_PORT:22" -v "$VOLUME_PATH:/config" \
  --env-file .env.my-server "${image}-prev"
for _ in $(seq 1 90); do
  case "$(docker exec "$CONTAINER_NAME" ps -o args= -p 1 2>/dev/null || true)" in
    *sshd*) break ;;
  esac
  sleep 2
done
./scripts/revive-sessions.sh "$CONTAINER_NAME" "$DEVSERVER_USER" \
  "$backup/live-sessions.csv" "$backup"
./scripts/verify.sh '<host>' "$DEVSERVER_PORT" "$DEVSERVER_USER"
```

`SNAPSHOT_ONLY=1` runs the busy check once without waiting, builds the
snapshot and its plan under `UPGRADE_BACKUP_BASE`, prints the plan as a last
`plan:` line, and never recreates the container or writes inside the volume.
(`--dry-run` does the same but keeps no backup directory on the host.)
When an hc agent, chain stage or Kepler session is busy or a part is
unreadable (hc core down, failed `hc ls`/`hc get`, failed `docker top`, a
running kepler-server that does not answer with a list), the command stops
with exit 12 and `busy` and `unknown` in the plan; `set -e` stops before
`docker rm -f`. An incomplete snapshot leaves neither `agents.json` nor
`live-sessions.csv` under its trusted name, so it cannot be reused as a
complete backup. Wait for an idle window and rerun, or use the failed
upgrade's backup folder below. When the unrevivable report has items the
command exits 30 and
the snippet stops before recreating; review the report, then rerun the
`upgrade-instance.sh` command with `DEVSERVER_ACK_UNREVIVABLE="$CONTAINER_NAME"`
prefixed (the same operator-typed ack as an upgrade; it acknowledges the
items, never hides them). A failed snapshot or a plan that cannot be built
exits 11 with no `plan:` line, and a Herdr post-check failure exits 41; all
stop before `docker rm -f`.

When the fresh snapshot cannot be taken (the instance is busy, unrevivable
without your ack, or unreadable after the failed upgrade so `SNAPSHOT_ONLY=1`
fails), use the backup folder the failed upgrade wrote before recreating
(under `UPGRADE_BACKUP_BASE`, default `/opt/dev-servers`, named
`<container>-preupgrade-<stamp>`): set `ROLLBACK_BACKUP` to that directory.
The snippet then skips the fresh snapshot and revives the hc terminals from
that folder's `agents.json` and `herdr-layout.json`, and reconnects the Kepler
sessions from its `live-sessions.csv` (it stops before `docker rm -f` if that
CSV or `agents.json` is missing, because a backup without `agents.json` cannot
restore the hc terminals).
Do not force a new snapshot past a busy or unreadable instance; use the last
good backup instead. `scripts/deploy-from-inspect.sh` recreates from the
container's current image id, not from `<image>-prev`, so the way back starts
`<image>-prev` directly.

The image rollback does not roll back the volume: repos, worktrees, agent
sessions, the Settings database (`/config/.dev-server/api/settings.db`,
including provider keys) and any data written by the newer image stay as they
are. Take a volume backup before going back if the newer version changed state.
For the manual way back, `revive-sessions.sh` waits for the hc core, then
waits the snapshot window (`DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC`, default 45 s)
before reading live terminals and restoring the snapshot's hc terminals from
`agents.json` with the upgrade revive rules (the upgrade path does not use
this fixed wait: its hold keeps the watcher aside, and it waits for boot and
the bounded hc refresh first): a resume-id row (wrapper or direct)
keeps its id, an idle agent row launches without its prompt and a row without an
id gets `--continue`, with the snapshot labels and layout document rewritten to
the new addresses. Unrevivable rows are not launched and are reported in
`MISSING:` lines; the revive exits non-zero when an expected hc terminal is
missing, and exits 41 when a snapshot label is not restored. It also starts kepler-server when needed and reconnects the Kepler
sessions from `live-sessions.csv`, printing `revived N/M`. With a backup
directory that has no `agents.json`, it still reconnects the Kepler sessions,
reports on stderr that hc terminals are not restored, and exits non-zero. Do
not rely on the boot-time resume watcher for these terminals; the documented
revive does not need it.

**Never resume a session across a major line.** A conversation written by one
major (opencode v1 vs v2, node 24 vs 25) may not read cleanly under another:
finish or discard agent sessions before recreating onto a new major, and let
the gate (which blocks on active sessions) do its job. Within a major,
recreation is transparent: same session, same or newer minor.

State carried in from another machine can record absolute paths of that
machine (a multiplexer database, git worktree metadata). Keep them resolving with
the path mirror: set `DEVSERVER_PATH_MIRROR=1` +
`DEVSERVER_PATH_MIRROR_TARGET=<user>` before deploying, or repair a missed
mirror from any session with `sudo dev-server-mirror /Users/<user>`. The
live repair records itself in the volume (`/config/.dev-server/path-mirror`)
and every later boot re-applies it.

## Secrets

Nothing sensitive is committed: `.gitignore` excludes `.env*` and `secrets/`. Keys travel inline to the container as base64 env vars and persist in `/config/.ssh/authorized_keys` (volume).

## Variables

See `.env.example` (commented) for the container variables. DNS resolvers are
read per entry point: `scripts/deploy.sh` takes comma-separated `DEVSERVER_DNS`
and passes one `--dns` per address; `docker-compose.yml` takes
`DEVSERVER_DNS_PRIMARY` and `DEVSERVER_DNS_SECONDARY` (one address per `dns`
list item). A `.env` copied from `.env.example` sets both forms.

Toolchain versions live in **`toolchain.env`** at the repo root as `^major`
ranges — the single source of truth, read by the Dockerfile at build time and
by `deploy.sh`/`make build`. Each build resolves the ranges to the latest
exact versions first (`scripts/resolve-toolchain.sh`, frozen into
`/etc/dev-server-toolchain`); to move a major, edit its range and rebuild.
To float everything to current latest-in-major, change nothing and rebuild.
To pin just once without editing, set the exact version in the environment:

```bash
OPENCODE_VERSION=2.0.26 ./scripts/deploy.sh .env.my-server user@host
```
