# Tools

Reference for the browser stack, `agent-browser`, Maestro, Local Postgres, agent skills, agent permissions, `doctor`, and `preview`.

## Browsers and Playwright

The image ships a working browser stack (ADR-0003): a fresh instance drives a browser over SSH with nothing installed.

- **What is baked.** The pinned Playwright version (`PLAYWRIGHT_VERSION` in `toolchain.env`), its Chromium browsers under `/opt/ms-playwright`, and Debian's `chromium` on the PATH. The image also has the full system dependency set Playwright defines for Chromium (fonts included). The dependency list is derived at build from the pin (`npx playwright install-deps chromium`), never frozen in this repo.
- **Session env.** Login shells export `PLAYWRIGHT_BROWSERS_PATH` (pinned in `toolchain.env`, default `/opt/ms-playwright`) and `PLAYWRIGHT_SKIP_BROWSER_GC=1`. The browsers directory is handed to the dev user at boot, so a project's own Playwright can add revisions there.
- **Other Playwright versions.** The baked browsers only serve the pin. Playwright couples each npm release to an exact browser revision. Point another version at Debian's Chromium in one line:

  ```js
  chromium.launch({ executablePath: '/usr/bin/chromium' })
  ```

- **Puppeteer.** `PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium` (or `executablePath` in `launch()`).
- **MCP browser servers.** Pass the same path through the server's executable-path option (`executablePath: '/usr/bin/chromium'`).
- **Raw CLI.** The image appends the container flag through `/etc/chromium.d/dev-server`, so Chromium starts without it. The documented `chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank` is equally valid and keeps the command portable outside the image.
- **Fonts.** The dependency set carries the fonts, so screenshots render text. One-off manual check (real glyphs, not placeholder boxes):

  ```bash
  printf '<h1 style="font-size:64px">dev-server</h1>' > /tmp/fonts.html
  playwright screenshot file:///tmp/fonts.html /tmp/fonts.png
  ```

- **A missing system library is an image gap.** Report it and fix the Dockerfile. A runtime `apt` install evaporates on recreation (see [PITFALLS #21](PITFALLS.md)). The baked contract is also documented as a skill in the agent's home (`dev-server-browsers`).

## Agent browser and Maestro

- **agent-browser** (pinned in `toolchain.env`) is the agent-native browser CLI.
  It runs one short command per step, and `snapshot` returns
  accessibility-tree refs. A background daemon holds the page between calls.
  It drives the baked Debian Chromium through `AGENT_BROWSER_EXECUTABLE_PATH`.
  No Chrome for Testing download is needed. Its guide ships inside the CLI:
  `agent-browser skills get core`.
- **Maestro** (pinned in `toolchain.env`) is the mobile and web UI testing CLI,
  installed under `/opt/maestro` with a headless Java 17 runtime. Flows are
  YAML. `maestro check-syntax` validates them offline, and
  `maestro test --headless` runs web flows against the baked Chromium.
- **No emulator is baked.** A Linux container has no iOS simulator, and an
  Android emulator needs the Android SDK, KVM, and gigabytes of images. Mobile
  flows need an Android device or emulator reachable from the container, or
  Maestro Cloud. Maestro Cloud uses `MAESTRO_CLOUD_API_KEY`, which is not
  injected by default. A missing device is not an image gap.
- **Container flags.** `/etc/chromium.d/dev-server` adds the
  container-required `--no-sandbox --disable-dev-shm-usage` to Debian
  Chromium, so Maestro's web driver and any other driver get the same posture
  Playwright already uses.
- **Agent docs.** The `dev-server-browsers` skill covers agent-browser. The
  `dev-server-maestro` skill covers flows, devices, and MCP. Both are linked
  into the home at boot and registered as OpenCode commands.
- **Cost.** Roughly 615 MB: 51 MB for agent-browser, 379 MB for Maestro, and
  184 MB for the JRE. Regenerate the counts inside the image with `du -sm /usr/local/lib/node_modules/agent-browser /opt/maestro /usr/lib/jvm/java-17-openjdk-*`.
  [ADR-0014](adr/0014-agent-browser-and-maestro-in-the-image.md) states an
  earlier measurement of roughly 680 MB: 116 MB for agent-browser, 379 MB for
  Maestro, and 185 MB for the JRE. The README split leaves that ADR unchanged
  under decision 7.

## Local Postgres

The image ships PostgreSQL (server, client, and contrib). The cluster is
**Recoverable state** and lives in the volume at
`/config/.dev-server/postgres`. The entrypoint initializes it on first boot
and leaves it **stopped** until a project starts it. Projects and their tests
run with no Docker, no compose file, and no setup. Start it when a project
needs it:

```bash
PGDATA=/config/.dev-server/postgres
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" -l /config/.dev-server/logs/postgres.log start
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" status
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" stop
```

- **Standard port 5432.** The server uses role `postgres`, password
  `postgres`, and database `postgres`:

  ```bash
  psql -h 127.0.0.1 -p 5432 -U postgres -d postgres
  # postgresql://postgres:postgres@localhost:5432/postgres
  ```

- **One cluster, one port.** The image defines no project-specific alias and
  no deploy-time opt-out. A project whose committed config names another port
  overrides it locally.
- **`postgresql-contrib` is installed.** Migrations that create `uuid-ossp`,
  `pgcrypto`, and the other contributed extensions succeed.
- **`doctor` distinguishes the states.** The client binaries and the
  initialized cluster are hard checks. Stopped reachability is a `WARN` (the
  expected state). The standard login and `uuid-ossp` become hard checks only
  while the server runs.
- **Major upgrades.** The cluster belongs to the PostgreSQL major that
  initialized it. A Debian base bump that changes the major cannot read the
  old data directory: dump before the update, or remove the cluster directory
  and restore. The entrypoint refuses to prepare a mismatched cluster and
  says so.

The server listens on `localhost` only. The container is the security
boundary, and local `trust` authentication is the zero-touch posture.
Projects create their own roles and databases when their migrations run.

## Agent skills

Skill packs in [Agent Skills](https://agentskills.io) format are installed into the image with the official [skills.sh](https://skills.sh) CLI. The install command is `npx skills add <repo>`, as both the skills.sh documentation and the pack repositories document. The packs are `mattpocock/skills`, this project's skillbook, its referenced auth skills, and `caldoai/skills` (`untangle-codebase` only). The CLI version is pinned in `toolchain.env`. Skill content is the repos' published state at build time.

The entrypoint links the packs into the user's home at startup (`~/.claude/skills`, `~/.agents/skills`), so agents find them offline. An image-owned link is refreshed on every boot, and an identical legacy copy is adopted as a link. A copy that differs, or one that the boot cannot compare, stays user state ([ADR-0010](adr/0010-skills-as-opencode-commands.md)). Each eligible baked skill is also registered as an OpenCode command (`/<name>`). Eligible means a non-empty description and a command-shaped id (`^[a-z0-9][a-z0-9._-]*$`, matched case-insensitively). An ineligible skill is skipped with a warning in the build log instead of vanishing silently. That registration is what makes skills such as `/grill-with-spec` discoverable, because Kepler's skill suggestions read the agent's command list.

## Agent permissions

Claude Code, opencode, GitHub Copilot CLI, pi, and Grok Build start with every permission granted. A legacy Cursor CLI config that already exists is set to `approvalMode: unrestricted`. Managed keys are re-asserted at boot ([ADR-0001](adr/0001-agent-permissions-allowed-by-default.md), [ADR-0002](adr/0002-managed-defaults-and-external-secrets.md)). No approval prompts or onboarding dialogs appear, and user config edits in the volume are never clobbered.

## Agent environment contract

Agent servers self-install into the user's home on first client use. The image only ships the base toolchain.

The image publishes a short, always-loaded `AGENTS.md` at the volume root (`/config/AGENTS.md`). It covers the disposable container and the volume as the truth, and it says there is no Docker daemon. It describes Linear through the GitKraken MCP server, Local Postgres stopped-by-default with the `pg_ctl` commands, and eligible baked skills as `/` commands. It also lists `doctor`, `preview`, and image gaps as the verification path. A boot creates or refreshes the image link. A user file at that path is never touched. The detailed playbook remains the baked `dev-server-environment` skill. It is linked into `~/.claude/skills` and `~/.agents/skills` like the shared packs. The link refreshes at boot, and a differing copy stays user state.

## Doctor

`doctor` reports the runtime state from inside the container, the same payload `verify.sh` pipes over SSH. It checks:

- agent install targets and kepler-server install
- install/update/run/read permissions, npm prefix, managed keys, browser stack, UI tooling, local Postgres, environment `AGENTS.md` delivery, skill commands, injected keys, git tuning, hc on PATH, settings database, inherited-fd refresh lock

Installed versions print as `INFO` lines: reported, never gated. Use `--quick` for a fast verdict. Use `--whoami` for one identity line, and `--report-gap` to record an image gap. Use `--section <name>` to run one named section against a fixture home (the test seam). Optional and environmental conditions warn without failing the contract.

## Preview

Inside the container, `preview <port>` prints the exact `ssh -L` command for an app you just started (and validates the port and forwarding). On the operator's machine, `scripts/preview.sh user@host <ssh-port> <local-port>` opens the forward and the browser.
