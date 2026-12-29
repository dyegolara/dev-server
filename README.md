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
- Toolchain baked into the image: `node` + `npm`, `bun`, `opencode`, `claude-code`, `copilot` (GitHub CLI), `pi`, `gh`, `git`, `python3`/`pip`/`venv`, `rg`/`fd`, `java` (JRE 17), `agent-browser`, `maestro`, `vercel`, `wrangler`, `pnpm` (corepack), and `build-essential` (`gcc`, `g++`, `make`). Downloads that publish checksums (node, gh) are sha256-verified at build time by a shared `verify-sha256` helper; every versioned tool resolves latest-in-major at build start and asserts its frozen version, so a build can't silently ship a drifting toolchain — and a routine rebuild never smuggles a new major.
- **Tools and agent setup**: see [Tools](docs/tools.md) for the browser stack, `agent-browser`, Maestro, Local Postgres, agent skills, agent permissions, `doctor` and `preview`.
- **Settings API**: see the [API reference](docs/api.md).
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

## Tools

See [Tools](docs/tools.md) for the browser stack, `agent-browser`, Maestro, Local Postgres, agent skills, agent permissions, `doctor` and `preview`.

## Settings API

See the [API reference](docs/api.md) for the endpoints, authentication, settings and Chains.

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

Exit codes (the table is in ADR-0021): **2** unknown flag, an empty
`--approved-plan` value, or a refused approved plan (missing, unreadable,
empty, malformed, another format version, another container, or together
with `--dry-run` or `SNAPSHOT_ONLY=1`); **10** the busy check timed out on a real upgrade (hc
agents, chain stages or Kepler sessions still busy) or the pre-recreate or
approved-plan second busy check found the container busy (`busy, nothing
changed`); **11** the snapshot step failed, a second snapshot or plan failed,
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
losses: ...`); **41** Herdr layout failure on the upgraded instance. A dry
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
  space of a document tab that held one of the folder's panes; else the space
  a live terminal there already has. If the snapshot already had the folder
  in two spaces, the terminal takes its pane's space when it is one of them.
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
`revive-sessions.sh` waits for the hc core, then waits the same snapshot window
as the deploy guard (`DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC`, default 45 s) before
reading live terminals and restoring the snapshot's hc terminals from
`agents.json` with the upgrade revive rules: a resume-id row (wrapper or direct)
keeps its id, an idle agent row launches without its prompt and a row without an
id gets `--continue`, with the snapshot labels and layout document rewritten to
the new addresses. Unrevivable rows are not launched and are reported in
`MISSING:` lines; the revive exits non-zero when an expected hc terminal is
missing. It also starts kepler-server when needed and reconnects the Kepler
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
