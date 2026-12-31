---
name: dev-server-environment
description: Use when working inside this dev-server container - asking where files survive a recreation, how settings and provider keys are stored and published by the settings API, whether a filesystem operation needs permission, why an install or edit disappeared, why worktrees or sessions stopped resolving after a container update (path mirror), how to start the local PostgreSQL, how to check the environment is healthy with doctor, how to preview a web app over SSH port-forward, or how to report a missing tool or library (image gap).
---

# Environment in this dev-server

You run inside a disposable container. The volume is the only state that
survives: anything outside it disappears when the container is recreated.

The volume-root `AGENTS.md` (`/config/AGENTS.md`) is the always-loaded
environment contract. It is a link to the image source
(`/usr/local/share/dev-server/environment-AGENTS.md`), refreshed at boot, so a
rebuild lands its fixes; a file you write at that path is yours and is never
overwritten. This skill is the contract's detailed playbook: reach here for
paths, permissions, the path mirror, previews, image gaps and the full Local
Postgres procedure.

## What lives where

- **Image** (initial state, rebuildable): the toolchain (`node`, `bun`,
  `opencode`, `claude`, `copilot`, `pi`, `playwright`, `chromium`,
  `agent-browser`, `maestro`, `java`, `psql`, `postgres`, `rg`, `fd`, `tmux`,
  `vercel`, `wrangler`, `pnpm`, `gcc`/`g++`/`make`, `python3-venv`), skill
  packs, the browser stack, sshd config, and the baked commands (`doctor`,
  `preview`, `dev-server-mirror`). Versions
  float within the major, frozen at build; freshness comes from rebuilding. An
  update of an agent binary from inside the container uses that agent's own
  updater, lands in the same place, and is gone on the next recreation.
- **Volume** (`/config`, your home): repos, worktrees, agent sessions, CLI
  auth, your config, the root-only settings database
  `/config/.dev-server/api/settings.db`, the generated API tokens
  `/config/.dev-server/api/token` and `/config/.dev-server/api/read-token`,
  and the volume-root `AGENTS.md` - the always-loaded contract (an image link,
  or your own file). This is the truth - `docker rm -f` plus recreate loses
  nothing that lives here.

## Updates must lose nothing

Recreating the container (an update is `deploy.sh` again with the same env
file) keeps everything in the volume. Two things an update can still break,
and both have a check or a repair:

- **Runtime installs evaporate** (see Limits): report image gaps, never
  patch the live container.
- **Recovered state can reference its old host.** State carried in from
  another machine records absolute paths: a multiplexer database names its
  repos and worktrees that way, and git worktree metadata does too. When
  those paths stop resolving, every file is still in the volume, but the
  tool that recorded the paths stops seeing it.

The repair for the second is the path mirror:

```bash
sudo dev-server-mirror /Users/<old-home>   # idempotent, records itself in the volume
```

It maps the old absolute home onto `/config` and writes
`/config/.dev-server/path-mirror`, which the entrypoint re-applies at every
boot - a live repair persists across updates with no deploy-env change. The
deploy-time form is `DEVSERVER_PATH_MIRROR=1` +
`DEVSERVER_PATH_MIRROR_TARGET=<name>`; the env wins when both exist. Remove
a mirror by deleting the record file and the symlink.

After applying the mirror live, the tool that recorded the paths re-reads
them on its next scan. If worktrees or sessions "vanished" after an update,
the references broke, not the bytes: nothing under `/config` is ever lost
to a recreation - only the references can break, and the mirror fixes
references.

## Local Postgres

PostgreSQL runs inside the container; you do not need Docker or a compose
file. The binaries are image-owned, the cluster and its data live in the
volume (`/config/.dev-server/postgres`), and the entrypoint initializes the
cluster on first boot but **leaves it stopped**. Start it when a project needs
it:

```bash
PGDATA=/config/.dev-server/postgres
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" -l /config/.dev-server/logs/postgres.log start
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" status
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" stop
```

- Standard connection: `postgresql://postgres:postgres@localhost:5432/postgres`
  (`psql -h 127.0.0.1 -p 5432 -U postgres -d postgres`).
- The `postgres` role and database come from `initdb`; local `trust`
  authentication makes the documented password work. No other role or
  database exists until your project's migrations create one.
- One cluster on the standard port 5432. The image defines no
  project-specific alias and no deploy-time opt-out: a project whose committed
  config names another port overrides it locally.
- `postgresql-contrib` is installed: `uuid-ossp`, `pgcrypto` and the rest of
  the contributed extension set are available to migrations.
- `doctor` hard-checks the binaries and the initialized cluster; reachability
  while stopped is a `WARN` (the expected state); the standard login and
  `uuid-ossp` are hard checks only while the server runs.
- A PostgreSQL major upgrade (a new Debian base) cannot read the old data
  directory: dump before the update, or remove the cluster directory to start
  fresh and restore.

## Settings API

The dev-server owns the chain settings and provider keys. They live in the
root-only SQLite database `/config/.dev-server/api/settings.db` in the volume
(directory `root:root 0700`, files `0600`). The API listens on port `7322`
inside the container; `DEVSERVER_API_PORT` publishes it from `deploy.sh` only
when set, and `DEVSERVER_API_BIND` (and `docker-compose.yml`) defaults to
`127.0.0.1`.

REST routes and `POST /mcp` need `Authorization: Bearer <token>`; `GET /mcp`
and `DELETE /mcp` answer `405` before authentication and before the `Origin`
check. There are two token levels. The admin token is `DEVSERVER_API_TOKEN`
when set in the deploy env, otherwise the first boot generates it at
`/config/.dev-server/api/token` (root-only; read it over SSH with `sudo cat /config/.dev-server/api/token`),
and has full access. The read token is `DEVSERVER_API_READ_TOKEN` when set in
the deploy env, otherwise the first boot generates it at
`/config/.dev-server/api/read-token` (root-only); every start mirrors the
active value to `/run/dev-server/api-read-token`, readable by the dev user
(`cat /run/dev-server/api-read-token`). The read token is accepted on the
REST GET routes (`GET /v1/status`, `GET /v1/settings`, `GET /v1/options`,
`GET /v1/chains`) and the read-only MCP tools; with it the changing routes
(`PATCH /v1/settings`, `PUT /v1/keys/{provider}`,
`DELETE /v1/keys/{provider}`) answer `403` and
change nothing. A missing or wrong token gets `401` with no detail. Equal
resolved read and admin tokens refuse to start. The read token prevents
accidents only: it is not a security boundary, because the dev user has
`sudo` and an agent that sets out to read the admin token can. Never print any
token or a provider key. The read token may live in the client config created
by the registration commands in the `dev-server-api` skill; the admin token
and provider keys are never printed or copied into home files. The
`dev-server-api` skill has REST and MCP examples, the client registration
commands and the read token's limits. Traffic is
plain HTTP: use a proxy with HTTPS outside a trusted network and do not expose
the port to the internet. Endpoints:
`GET /v1/options`, `GET /v1/settings`, `PATCH /v1/settings`,
`PUT /v1/keys/{provider}`, `DELETE /v1/keys/{provider}`, `GET /v1/status`,
`GET /v1/chains`. The API speaks in stages and slots, refuses known-bad
values with `422` and a field, saves unverifiable values with a warning, and
rejects a stale `revision` with `409`.

Provider keys are write-only and stored unencrypted in the root-only database;
a volume backup now contains them. Settings and keys survive a recreate with
the same volume; the deploy env only seeds them on first boot and the database
wins afterwards. A corrupt database is never replaced or re-imported: SSH
still starts, managed names are left out of the session env, `GET /v1/status`
reports `ok:false` with the problem, and `doctor` prints
`MISSING settings database: <problem>`.

## What is safe

The filesystem is yours: read, create, copy, modify, and delete freely,
without asking permission first. Every agent CLI starts fully usable with all
permissions granted (zero-touch): no approval prompts, no first-run dialogs.
You have passwordless `sudo`, and the
container is the security boundary - one container, one user - so per-call
approvals inside it buy no real protection.

The permission posture of a harness-spawned session comes from that harness,
not from the Managed keys above. Pi's project-trust prompt is the managed key
`defaultProjectTrust: always` in `~/.pi/agent/settings.json`. Grok Build's
always-approve mode is the managed pair `[ui] permission_mode` and `[ui] yolo`
in `~/.grok/config.toml`. A legacy Cursor CLI config, when the file already
exists, is `approvalMode: unrestricted`. A session's model, provider and
reasoning level come from the deploy-time configuration bridged into the
environment (PAM loads the session env file on every session open).
`PI_MODEL`, `PI_PROVIDER`, and `PI_REASONING_LEVEL` come from the deploy-time
configuration for every session. Chain settings and provider keys are owned by
the dev-server in the root-only settings database and delivered through the
session env file; change them through the settings API, not by editing
`/run/dev-server/env`.

## Limits

- **Runtime installs evaporate.** Anything you `apt-get install` or `npm
  install -g` in the live container is gone on the next recreation. When a
  tool or system library is missing, report it as an image gap (below)
  instead of patching the live container.
- **Maestro needs a device for mobile flows.** The CLI and Java 17 are baked,
  but no Android emulator or iOS simulator is. Web flows run against the
  baked Chromium; mobile flows need a reachable Android device or Maestro
  Cloud. The `dev-server-maestro` skill carries the details; a missing device
  is not an image gap.
- **Baked skills are image-owned.** Skills in your home (`~/.claude/skills`,
  `~/.agents/skills`) are links into the image. Edits to a linked skill do
  not survive a recreation - treat them as read-only. An identical copy left
  by an older image is adopted as a link at boot; a copy that differs is kept
  as your state.
- **Baked skills are also OpenCode commands.** OpenCode finds every
  `SKILL.md` by itself. The `/name` list is a separate list, and it only
  contains commands. The image build adds one command per eligible baked
  skill. The name is the skill's directory. The description is the skill's
  own description. Running the command tells the model to load that skill
  and follow it. A skill is eligible when that description is non-empty and
  the directory name matches `^[a-z0-9][a-z0-9._-]*$`, case-insensitive. A
  skill that fails either check is skipped with a warning that names it, and
  the build still succeeds. Two skills with the same directory name keep the
  later one in sorted path order, and the warning names both files. At boot
  the image merges those commands into `~/.config/opencode/opencode.json`.
  It replaces only the names it owns, recorded in
  `/config/.dev-server/opencode-skill-commands`. A command you added under
  another name stays. A skill removed from the image loses its command on
  the next boot. A skill hidden from automatic invocation is still run by
  its command.
- **Injected keys reach your session through the session env file.** The
  entrypoint writes `/run/dev-server/env` before sshd from the unmanaged
  deploy-env keys and the values published from the settings database; PAM
  loads it on every session open and the settings API rewrites it after each
  change. Chain settings and provider keys are owned by the dev-server and
  stored in the root-only settings database in the volume (a volume backup
  contains provider keys); provider key variables in the deploy env are
  imported once on first boot and the database wins afterwards. Other injected
  keys (`GH_TOKEN`, `GITHUB_TOKEN`, `GEMINI_API_KEY`,
  `CLAUDE_CODE_OAUTH_TOKEN`, `COPILOT_PROVIDER_*`, `COPILOT_MODEL`, Pi
  identity) stay deploy-time values and are never written to the volume. Never
  copy injected keys, the admin token or provider keys into files in the home;
  the read token may live only in the client config created by the
  registration commands in the `dev-server-api` skill.

## Check the environment with doctor

`doctor` reports the runtime state from inside the container -
agent install targets, kepler-server install, install/update/run/read permissions, npm prefix, managed keys, browser stack, UI tooling, local Postgres, environment `AGENTS.md` delivery, skill commands, injected keys, git tuning, hc on PATH, settings database, inherited-fd refresh lock.
The settings database check reports `OK settings database healthy`,
`INFO settings revisions: saved N, published M`, and hc refresh `applied`
(`OK`), `pending` (`INFO`) or `problem` (`WARN` with the non-secret reason);
an unreadable database is `MISSING settings database: <problem>`.
It prints per-check verdicts: `OK` when the
check holds, `MISSING` when the contract is broken, `WARN` for optional or
environmental conditions (visible, never a broken contract), `SKIP` for a
check that does not apply on this host, `DRIFT` when an image-owned skill link
is a copy or points outside the image, and `LEAK` when an injected-key value
is found in the home. `INFO` lines carry the installed
versions (reported, never gated: a minor drift is not a broken contract).
Exit codes: `0` the contract holds, `1` the contract is broken, `2` this image
predates the contract.

```bash
doctor           # full contract (deploy verification runs this)
doctor --quick   # fast checks only: no browser smokes, no home sweep
doctor --whoami  # one line: image version, user, home, session origin
```

Use `--quick` in your own loop when you only need to know whether the
contract holds (it returns well under a second); the full run is what deploy
verification pipes over SSH.

If `doctor` prints a `SCOPE` line and exits `2`, the image has no record of
the contract (it predates it): you are running on an older image - say so
and carry on; it is not a broken environment.

`WARN` lines name optional or environmental conditions (git tuning, network
speed, host pressure): they are visible but never break the contract. A
host-health WARN means the machine under the container is struggling (disk
pressure, high load): keep working, and mention it when reporting slowness
instead of filing a contract bug.

`doctor --whoami` tells you where you are in one line: image version, user,
home directory, and how this session was spawned (`ssh`, `harness` or
`exec`).

Quote the `MISSING` lines when reporting a broken environment instead of
blaming your tools first. `doctor` runs the same payload the deploy
verification runs over SSH, so both checks always agree.

## Preview a web app

SSH port-forwarding is enabled. Start your app bound to `127.0.0.1` inside
the container, then run `preview <port>`: it validates that something is
listening and that forwarding is enabled, and prints the exact `ssh -L`
command for this server (host, port and user derived from your session).

```bash
# inside the container
python3 -m http.server 3000 --bind 127.0.0.1
preview 3000
```

On the operator's machine the repo's client helper opens the forward and the
browser in one step:

```bash
scripts/preview.sh user@host 2222 3000
```

When the server is reached through a published port, the address derived
from the session is the container-side one: override it with
`PREVIEW_HOST=<host> PREVIEW_SSH_PORT=<port>` (the command says so).

Then open `http://localhost:3000`.

## A missing piece is an image gap

A missing system library, tool, or browser dependency means the image should
have baked it. Record it with `doctor --report-gap "<the exact error>"`: the
command appends a structured entry (identity line, the exact error, the
quick contract output) to `~/image-gaps.md` in the volume - the log the
operator collects across sessions. Never fix it with a live-container
install: the fix disappears on the next recreation, and the next session
hits the same failure.

## Herdr

Reference for a session where `HC_TERMINAL_ID` is set. Nothing else in this skill requires it.

This section applies when `HC_TERMINAL_ID` is set. Its value is the address of this hc terminal. The multiplexer is hc. Use `hc --skill` for how to start, wait, and talk.

`hc` on PATH is not the door to this section. The kepler-server directory at `~/.kepler-server` is not the door. The Kepler annex still applies when this session has Kepler's tools, through that door.

The home copy of hc wins on PATH and survives a recreate. The image copy is the fallback when the home has no hc. A recreate kills the processes. hc state in the home remains. There is no systemd in this container, so linger does not keep the core. hc templates do not install agents. hc does not draw windows; the Herdr app does.

The path mirror in this skill is still what repairs absolute-path references after an update. hc does not store repo paths.

The image reopens the agents. Before a recreate, the person parks live sessions with hc's stop command. A stopped core is healthy. Do not run `hc server start` or `hc server stop` from this session. Only the settings API's background refresh may start or refresh the hc core, with `hc server restart --fresh` after a settings change is published to the session env file; one refresh runs at a time and changes coalesce to the latest revision. That refresh holds a lock the hc resume watcher honors so a restart does not race the watcher. After the restart, the refresh probes whether a core is already listening on the volume socket before it calls `hc server status`; a missing core does not get auto-started during verification. When a core is up, it verifies the core carries the session env file's `DEV_ENV_*` map and no `DEVSERVER_*` name before it records success. `doctor` reports `MISSING` when any `DEVSERVER_*` name is present in the core environment.

A new hc terminal inherits the **core snapshot**: the `DEV_ENV_*` names and
values the hc core captured when it started. That snapshot is not a second env
file. The session env file (`/run/dev-server/env`) is what PAM loads on every
SSH session open; the settings API keeps it current and its background refresh
replaces the hc core environment after a change. A terminal you already have
keeps its snapshot until you open a new one after the refresh.

## Kepler

Reference for a session that has Kepler. Nothing else in this skill requires it.

Kepler is GitKraken's app. kepler-server is the multiplexer it installs at `~/.kepler-server`. The image does not ship it. When that directory is absent, `doctor` skips the kepler-server checks. When it is present, the install must be readable and complete.

`kepler-workspace`, when this session has those tools, covers tasks, sessions, terminals, worktrees and repository state.

kepler-server's `Update` runs each agent's own updater against the binary on PATH. That is one way to do the in-container update described above. It cannot rebuild the image.

Kepler's skill suggestions read the OpenCode command list, not the skill files. A baked skill shows up there because the boot registered a command for it.

A `pi` session started under kepler-server takes its permission posture from that harness.

If a kepler database recorded absolute paths from another host, the path mirror is what makes kepler-server see those worktrees again on its next scan. Without the mirror it marks them gone. The files stay in the volume.
