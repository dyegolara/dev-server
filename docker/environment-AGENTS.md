# This environment

You run inside a disposable Docker container. `/config` is the volume and the
only state that survives a recreation. The image is the install channel.

## There is no Docker daemon

The container has no Docker daemon or socket, so a Docker install inside it
has nothing to talk to. Do not patch the live container. A missing tool or
library is an image gap.

## Linear is a GitKraken MCP integration

Read and update Linear through the GitKraken MCP server's tools. The image
ships no Linear CLI and no Linear credentials; the MCP server is the
integration.

## PostgreSQL is installed and stopped by default

The image ships PostgreSQL (server, client, contrib). The entrypoint
initializes a cluster in the volume at `/config/.dev-server/postgres` on the
first boot and leaves it stopped. Start it when a project needs it:

```bash
PGDATA=/config/.dev-server/postgres
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" -l /config/.dev-server/logs/postgres.log start
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" status
/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" stop
```

Connect on `localhost:5432` as `postgres`/`postgres`, database `postgres`.
The data persists across recreations. The standard port is 5432; a project
whose committed config names another port overrides it locally. No other role
or database exists until a project's migrations create one.

## Skills are commands

Every eligible baked skill is registered as an OpenCode command (`/<name>`).
A skill is eligible when its description is non-empty and its id is
command-shaped (`^[a-z0-9][a-z0-9._-]*$`, case-insensitive); an ineligible
one is skipped with a build warning. `/grill-with-spec` starts the
software-factory chain; `/skills` lists the rest. The `dev-server-environment`
skill carries the detailed playbook for paths, permissions, previews and
image gaps.

## Project CLIs and a C toolchain are baked

`vercel`, `wrangler` and `pnpm` are on `PATH`. `pnpm` is corepack: a repo's
`packageManager` field selects the version, and the image prepares the pin in
`COREPACK_HOME` (recorded in `/etc/dev-server-toolchain`). `build-essential`
(`gcc`, `g++`, `make`) and `python3-venv` are installed, so a native Node
addon compiles and `python3 -m venv` works.

## UI testing tools are baked

`agent-browser` drives the baked Chromium, and `maestro` runs mobile and web
flows on the included Java 17. No Android emulator or iOS simulator is baked,
so mobile flows need a reachable device or Maestro Cloud. The
`dev-server-browsers` and `dev-server-maestro` skills carry the usage and the
limits.

## Settings API and MCP

The dev-server owns its chain settings and provider keys in the root-only
database `/config/.dev-server/api/settings.db`. Read status, settings, options
and chains through the Settings API on `127.0.0.1:7322` or its stateless MCP
endpoint at `POST /mcp`, using the read token at
`/run/dev-server/api-read-token`. Change settings only when the user asks; the
`dev-server-api` skill covers the REST and MCP examples, the client
registration commands and the read token's limits.

## Verify before patching

`doctor --quick` reports the runtime contract; `doctor --whoami` says who and
where you are; `preview <port>` prints the SSH forward for a web app. A missing
tool or library is an image gap: record it with
`doctor --report-gap "<error>"` and fix the image, not the live container.
Runtime installs evaporate on the next recreation.
