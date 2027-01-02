# Changelog

## 2.6.5

The Settings API reference now documents both the admin and read tokens, the
stateless MCP endpoint at `POST /mcp`, its tools and how to register the
server in each agent's MCP client. The Chains reference states that ended
Stages are ordered by start, the finish time never chooses the current Stage
and the stalled marker is read for the reported Stage. Warnings are documented
as recomputed by an options load that can verify them. The `dev-server-api`
skill carries the same client registration commands.

## 2.6.4

The upgrade busy check now reports only a turn that is being generated now.
A babysit-pr stage is never busy across its launch script, shell parents and
agent child, whether its terminal carries the stage title or name or its agent
argv names the stage from the launcher prompt or a skill path; a prompt that
only mentions another stage does not identify it, and a Kepler-started stage
with no hc terminal is recognized the same way. A grill-with-spec stage is busy
only while its hc status is `working`. A running Kepler session is busy only
when `lastSentAt` is later than `lastReceivedAt`, or, with a turn timestamp
missing, when `lastActiveAt` is recent. An hc terminal with an empty status is
free only with a shell foreground; an agent or other non-shell foreground is
busy. Any other `launch.sh` stays
busy while its agent is under 30 minutes old, uses CPU now (two readings over a
short interval; state `T` counts as 0%), or has a matching hc terminal that is
`working`; an older agent at 0% CPU without that is free, and an unreadable
process stays busy. `claude remote-control` is relaunched with its argv
unchanged by the revive and the boot-time watcher, and is busy only when that
relaunch is not possible or one of its child sessions is using CPU; its child
print sessions are listed in the plan as sessions that stop.

## 2.6.3

The README is now a short overview of what dev-server is and how to start it.
The install, update, upgrade reference, tools and troubleshooting guides moved
to `docs/`, and the Settings API reference, including `GET /v1/chains`, moved
to `docs/api.md`. Contribution rules and internal test overrides moved to
`CONTRIBUTING.md`. A new check verifies that relative links, heading anchors
and named scripts in the documentation exist.

## 2.6.2

Upgrade data contracts now live in one Python module: the snapshot row schema,
the resume-record row schema, the source enum, revive phase names, the
`revived N/M` line, the no-fallback exit code and the live-read mode
vocabulary. The snapshot row status stores the state string hc reports, the
derived `live-sessions.csv` and `agents.txt` views are emitted from one
snapshot, and `.scratch/` is ignored by git. The deploy guard now refuses a
recreate when its live report or snapshot has an invalid shape.

## 2.6.1

The session env file now publishes `PONYTAIL_SKILL_PATH`, the image-owned path
to the ponytail `SKILL.md` read from the toolchain record, so SSH sessions, the
hc core and agents started by hc inherit it regardless of the shell that
started them. The Settings API continues to serve chain state at
`GET /v1/chains`. `doctor` checks the variable in a login shell, a non-login
shell with the published session environment, and the environment of a
running hc core.

## 2.6.0

The Settings API gains a stateless MCP endpoint at `POST /mcp` on the same
server and port, built-ins only, with single JSON responses and no SSE or
server sessions. It implements protocol 2026-07-28 and answers the
`initialize` handshake of 2025-11-25 and 2025-06-18 for older clients;
`GET /mcp` and `DELETE /mcp` get `405`, and requests with an `Origin` header
get `403`. The tools `get_status`, `list_chains`, `get_settings` and
`get_options` call the same functions as the REST reads (`GET /v1/status`,
`GET /v1/chains`, `GET /v1/settings`, `GET /v1/options`), and `update_settings`
mirrors `PATCH /v1/settings` with the optional `revision` for the admin token.
Provider keys stay on the REST key routes, and a refused change returns an
`isError` tool result naming the field.

A read token is accepted on the REST GET routes and on MCP read tools.
`DEVSERVER_API_READ_TOKEN` in the deploy env wins; otherwise the first boot
generates one and keeps it in the volume, mirrored for the dev user at
`/run/dev-server/api-read-token`. With the read token, changing REST routes
get `403`, `tools/list` omits `update_settings` and a call to it is refused,
and equal read and admin tokens are refused at start. The admin token keeps
its value, location and full access; the read token prevents accidents, not a
security boundary inside the container. The image ships the `dev-server-api`
skill with what an agent can read, the read-token path, REST and MCP examples,
the registration commands for the image's Claude Code and OpenCode clients,
and that settings change only when the user asks. ADR-0023 records the
decisions and amends the one-token part of ADR-0022.

## 2.5.1

During an upgrade, only the upgrade script relaunches terminals. It takes a
hold in the persistent volume with its own run owner and a 30-minute lifetime
before the old container is removed, and the resume watcher stands aside while
a valid hold exists. The hold is renewed by progress, before each `hc` launch
and each Kepler reconnect, never by heartbeat; a failed renewal is logged once
per streak and does not change the run result. A run that loses its hold stops
launching and writing, waits a bounded time for the watcher and exits with the
final check's result. A valid hold owned by another run stops the upgrade with
exit 10 before anything changes.

Upgrade revive adopts a live terminal that is already the same session by
folder, program, and resume id or argv (plus the live name for named rows),
using a fresh live list before each launch so a terminal created between
launches is never launched twice. Adopted and relaunched terminals get every
snapshot label and the layout document points at their live address; a label
that cannot be restored fails with exit 41. After the revive final check the
resume record is rewritten from the strict live list, keeping rows for missing
sessions, and before the first launch after a recreate every row is rekeyed to
an address the new core cannot hand out. When a recreate changes the core, the
upgrade prints the `hc machine rm` and `hc machine add` commands for the
operator to run.

The `hc` refresh is tied to a container start instead of a stored revision:
the entrypoint clears the stored `hc` refresh and restart revisions on every
container start, and the settings API verifies or refreshes the core before
reporting `applied`. The upgrade waits for boot and for the refresh before
reviving terminals, so relaunched terminals receive the published session
environment, and exits 41 if the core still does not match. The saved settings
and the `GET /v1/chains` response are unchanged.

## 2.5.0

`tmux` from the distribution packages is now part of the image's base
utilities, on `PATH` for every user. The build fails if the binary is missing,
and `doctor` checks it with the other base tools. No tmux configuration,
plugin, wrapper, default session or service is added; `hc` and how chains
choose a host are unchanged, as is the `GET /v1/chains` response.

## 2.4.8

`GET /v1/options` now recomputes the stored Warnings for every saved Slot
from the loaded model lists — fresh, cached or `refresh=true` — with the same
validation policy PATCH uses. Warnings a loaded list verifies, such as "model
could not be verified" and "effort support is not known" from the first-boot
import, disappear; a saved value the list proves wrong gains a Warning naming
the problem, and still-true Warnings stay. `GET /v1/settings` then serves the
recomputed Warnings. Slot values, the saved revision, session env publication,
refresh scheduling and the `GET /v1/chains` response are unchanged.

## 2.4.5

Among a Chain's ended Stages, the chains snapshot served at `GET /v1/chains`
now reports the current Stage as the latest started, not the latest finished.
A `failed` Stage is therefore reported with its failure marker and place in
the newest-first list instead of being hidden behind an older Stage whose
terminal closed later.

First-boot deploy-env import advances an existing saved revision by one when it
imports values instead of resetting it. On a corrupt database the settings API
writes only the status file, while the boot writer still writes unmanaged
deploy values so SSH can start.

## 2.4.3

The README is now a short overview of what dev-server is and how to start it.
The install, update, upgrade reference, tools and troubleshooting guides moved
to `docs/`, and the Settings API reference, including `GET /v1/chains`, moved
to `docs/api.md`. Contribution rules and internal test overrides moved to
`CONTRIBUTING.md`. A new check verifies that relative links, heading anchors
and named scripts in the documentation exist.

## 2.4.1

dev-server is a Dockerized, replicable SSH development server for one user. It
ships a pinned, floating-within-major agent and developer toolchain, headless
browsers and UI tooling, a local PostgreSQL cluster, and a root-only settings
API that stores chain settings and provider keys in a persistent volume and
serves chain state at `GET /v1/chains`. Agent permissions start fully granted,
session environment variables reach SSH sessions through PAM, and upgrade
tooling snapshots and revives terminals and sessions around a container
recreate.
