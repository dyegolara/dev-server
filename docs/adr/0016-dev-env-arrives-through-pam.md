# `DEV_ENV_*` arrives at runtime through PAM, not through sshd

**Status**: Accepted; the dashboard ownership, pull loop and
dashboard-reachable status are superseded by ADR-0022 (2026-12-24). The
dev-server owns its settings in a root-only SQLite database in the volume.
PAM delivering the session env file, the injected-key whitelist, the clean hc
refresh shell and its lock/environ verification, legacy `~/.dev-env`
retirement, and the recovery section below still stand. Where this record
says the dashboard owns settings or dev-env sync pulls them, ADR-0022
replaces it. Amended by ADR-0023 (2026-12-30): `/run/dev-server` is
root-owned `0711` (traverse-only) so the dev user can read the mirrored read
token.

The dashboard owns the chain's variables and provider keys. This container
publishes them to sessions without baking them into the image and without
writing them to the volume. Before sshd starts, the entrypoint writes the
session env file, `/run/dev-server/env` (root-owned 0600), from the
injected-key whitelist. A root dev-env sync then pulls the dashboard's
dev-env endpoint and fills names the deploy env left empty. `pam_env` reads
that file on every session open.

`SetEnv` is not used. This image is Debian 12, so sshd is OpenSSH 9.2. It
parses `sshd_config` once and hands the parsed copy to each connection's
child, so a rewritten drop-in reaches nothing until a `SIGHUP`, and one
malformed line can leave the container without SSH. One `SetEnv` directive
per variable also delivers only the first directive. `pam_env` is read per
session, tolerates a missing file, and ignores a malformed line.

The session env file carries the whole injected-key whitelist, not only the
names the dashboard serves. Retiring the drop-in must keep delivering
`GEMINI_API_KEY`, the git tokens, the Copilot settings, the Pi settings, and
`CLAUDE_CODE_OAUTH_TOKEN`. Those stay injected keys, written from the deploy
env at boot. The dashboard does not store them. `doctor` on current main
treats a missing `SetEnv` drop-in as a broken contract, so the injected-key
checks move onto the session env file in the same change that removes the
drop-in.

Resolution per name is deploy env, then the dashboard, then skillbook's
defaults. A name the deploy env set is left unchanged by the sync, so an
operator override survives a dashboard outage. A failed pull leaves the
previous file in place. sshd starts even when the dashboard cannot be
reached.

## Considered Options

Fetching at boot and bridging through `SetEnv` (rejected: values freeze
until the next recreate, and the drop-in's first directive is the only one
that arrives). Rewriting the drop-in and signalling `SIGHUP` on every
change (rejected: each change re-execs the listener, and one bad value can
end SSH). Fetching in the login profile (rejected: covers login shells
only, adds latency to every login, and never reaches non-interactive
sessions). Keeping the `SetEnv` drop-in beside the session env file
(rejected: the two writers can disagree on one name, and `doctor` would
still require the drop-in).

## Consequences

A new SSH session sees a dashboard change immediately. A session that is
already open does not. A kepler-server that started earlier does not either,
because its environment is a snapshot. An hc core that is already running
does not either, until the refresh below replaces that core. `doctor`
reports either staleness as `WARN`.

`doctor` keeps the glossary's verdicts. A deploy-set injected key that
does not reach the session is `MISSING`. A secret value found in the home
is the existing `LEAK` sweep. The dashboard being unreachable is `WARN`,
not `MISSING`. A legacy `~/.dev-env` in the home is `WARN`.

This decision amends ADR-0002 for the names the dashboard serves. Those
names no longer travel only through `SetEnv`, and rotating one of them is
a settings edit rather than a recreate. Injected keys the dashboard does
not serve still change when the deploy env changes and the container boots
again. Pitfall 18 and the always-loaded environment contract (ADR-0011)
describe the session env file, so an agent does not keep learning the
drop-in.

`/run` holds the file while the container lives. Nothing recoverable is
written to `/config`. Postgres keeps its socket at `/var/run/postgresql`.
The two paths do not share a directory.

`/run/dev-server` is root-owned `0711` (traverse-only) so the dev user can
reach the read token mirrored at `/run/dev-server/api-read-token` (ADR-0023)
without listing the directory. The session env file `/run/dev-server/env`
stays root-owned `0600`, and the admin token stays at
`/config/.dev-server/api/token` root-only `0600`; the dev user cannot read
either without `sudo`.

## hc core snapshot

skillbook stays as it is. `launch-stage.mjs` keeps reading `process.env`.
dev-server is what makes a new hc terminal see the current session env file.
There is no quiet window and no wait in the launcher. A terminal created
in the same moment as the refresh can keep the previous snapshot. The next
terminal inherits the new one.

The refresh command is `hc server restart --fresh`, run as soon as the
applied revision changes. A missing state file is a change, so the first
successful pull of a boot refreshes too. The same revision with identical
slot and key bytes still refreshes. A failed pull does not. There is no
second env file, no bashrc hook, and no new contract. The holder keeps the
terminals. Programs that are already running keep the environment they
started with. New terminals inherit the environment of the shell that ran
the command. That shell is not an hc terminal. hc would copy
`HC_TERMINAL_ID` and the core snapshot into the replacement core.

`hc server restart --fresh` starts a stopped core with that shell's
environment. dev-env-sync calls it on the revision change anyway. A host
with a reachable dashboard ends up with hc running after the first
successful pull. The entrypoint still does not call `hc server start`
(ADR-0018). `doctor` keeps `hc server stopped (expected)` as `OK`. A
stopped core is still a valid state when the pull has not succeeded. If
`hc` is missing, the call fails and the session env file write still
stands.

The session env file write and the POST to `/api/dev-env/applied` stay
tied together. The state file records the applied revision under
`hcRefreshRevision` only after a verified core: the refresh holds an
exclusive flock on `/config/.dev-server/hc-refresh-v2.lock` around
`hc server restart --fresh` and verification, then releases it. The wrapped
command runs with the lock descriptor closed, so the refreshed core and any
process it starts never inherit the lock's open file description. The flock
file lives under `/config` so the dev-user resume watcher can open it for a
non-blocking probe while `/run/dev-server` is root-owned `0711` (traverse-only); the v2 name
keeps an upgraded instance from reading a lock inherited by the old 1.18.2
core as a refresh in progress. The watcher probes in a subshell so its own
shell and the hc processes it starts carry no descriptor onto the lock. When `open`
fails (for example after root sync leaves a root-owned `0644` file the dev
user cannot open read-write), the watcher consults `/proc/locks` for an
advisory WRITE flock on that inode and treats the lock as held only while
that flock is present. A process death releases the flock; an idle lock file,
including one the watcher cannot open read-write, does not block the watcher. While the flock is held, the hc resume watcher
does not call `hc ls`, `hc get`, `hc send`, or `hc attach`. After a restart that exits 0, the refresh probes whether the dev-user home
already has a listening hc unix socket (the same check as the hc resume
record and doctor miss paths). When no core is listening, verification does
not call `hc server status` and does not store `hcRefreshRevision`. When a
core is listening, the refresh reads the top-level `pid` from
`hc server status --json` as the dev user with that `HOME` and that
process's `/proc/<pid>/environ` as that same user, the refresh identity that
owns the core. Root in a container with the default capabilities has no
`SYS_PTRACE`, so the kernel refuses it that read, although `[ -r ]` says yes;
the result of the read decides, and a failed read is never an empty
environment. The root sync process must not be the caller
of that status probe. `hc server status` auto-starts a core when none is
running; the socket probe avoids that bootstrap during verification. The core must carry the session env
file's `DEV_ENV_*` names and values and no `DEVSERVER_*` name. Until that
holds, `hcRefreshRevision` is not stored. After a failed restart, with no
listening core, or with an environ that reads and does not match, a later
cycle runs the restart again, even when the revision number did not change.
An exit 0 with an unverified core is not a successful refresh. A missing `hc`
fails those retries until the binary exists.

An environ that cannot be read proves neither a match nor a mismatch, and
another restart would not change that while it cuts every hc client. The
state file therefore records, apart from `hcRefreshRevision`, the revision
whose restart succeeded, under `hcRestartRevision`. While it equals the
applied revision, later cycles only verify again. The sync status keeps
`dashboardReachable` true and names the problem in `problem` until the
verification passes, and `doctor` shows it as `WARN`. A new revision gets its
own restart. In the legacy sync path, a verification that finds no core or a
mismatch clears the record, so the next cycle restarts; the settings API
refresh driver (ADR-0022) keeps the record for the revision, so a revision
restarts the core at most once and later cycles only verify again.

An applied refresh belongs to one container start. The state file lives under
`/run`, so `hcRefreshRevision` and `hcRestartRevision` prove only the current
container start; the settings database's stored restart revision is not
trusted across containers. The entrypoint clears both fields once per
container start before the boot writer and the settings API supervisor,
keeping unrelated state fields. A new container, and a plain `docker restart`
that keeps `/run`, therefore verify the running core against the session env
file and run `hc server restart --fresh` once under the lock when there is no
core or its environment does not match; `/v1/status` reports `pending` or
`problem`, never `applied`, until verification passes. An API process restart
inside the same container with a matching core keeps the proof and restarts
nothing. One core restart per revision and container still holds.

The sync still succeeds when the file was written. `doctor` stays `WARN`
while the core's `DEV_ENV_*` values differ from the file. `doctor` reports `MISSING` when the running core's
environment carries any `DEVSERVER_*` name.

Only the settings API background refresh starts or refreshes the hc core,
through this verified `hc server restart --fresh` path (ADR-0022; before
2.0.0 dev-env sync did this). No other root-run or container-env process may
auto-start a core with the container environment.

The dev-env sync test harness sets `DEV_ENV_SYNC_TEST_HARNESS=1`. While
that name is set, the refresh library calls only the `DEV_ENV_SYNC_HC`
stub; it does not resolve the host `hc` with `command -v`. A test case
without a stub fails when a refresh would run.

The shell is a clean environment built for the dev user. It contains every
line of the session env file, including injected keys. `HOME`, `USER`, and
`PATH` come from the sync: home `/config`, the dev user, and `PATH` with
`~/.local/bin` ahead of `/usr/local/bin`. A line in the file with one of
those three names is not copied again. hc rejects a duplicate, and
`~/.local/bin` has to stay ahead so the volume `hc` wins (ADR-0018). hc
requires `PATH`. The shell does not inherit the sync process. That process
is root, it carries the deploy env, and it carries
`DEVSERVER_DASHBOARD_TOKEN`. `postgres_run_as` keeps the caller's
environment, so a drop that only changes uid would publish the token into
the new core. The token stays out of the session env file and out of the
core. The shell does not source bashrc. An injected key the dashboard does
not serve still changes only when the deploy env changes and the container
boots again. The refresh copies whatever is already in the file. It does
not add a trigger for those keys. The stage order stays the dashboard
order. When a provider has no balance, the launcher's first-minute rule
steps to the next filled slot.

On boot, before sshd accepts a connection, and at the start of every apply
attempt, including a failed pull, the image renames `~/.dev-env` to
`~/.dev-env.legacy-<UTC date>` before any refresh. The loop and the
immediate apply are attempts. The dry-run check is not. It does not rename
and it does not refresh. If the legacy path exists, the rename chooses a
free name and does not overwrite it. The image never deletes either file. Nothing in the image
sources `~/.dev-env`. A home bashrc that sources the file only when it
exists then sources nothing. `doctor` keeps the existing `WARN` while the
file is still at `~/.dev-env`.

`doctor` reads the pid from `hc server status --json` and compares that
process's `DEV_ENV_*` values with the session env file. A difference is
`WARN`. When the caller cannot read that process's environ, as root cannot
without `SYS_PTRACE`, the check is `SKIP`; the same holds for the
kepler-server staleness check. The holder (`herdr-core hold`) is not the
core. The status payload uses the top-level `pid` field for the core process.

The dev-env state file stores the applied revision under `revision`, the
revision whose restart succeeded under `hcRestartRevision`, and the revision
whose verified refresh completed under `hcRefreshRevision`.

This change does not refresh kepler-server. The failure was observed on
hc. It was not observed on kepler-server. The existing kepler-server
staleness `WARN` stays, so a later mismatch is still visible.

Rejected: teaching the launcher to read the session env file. Rejected:
deleting `~/.dev-env`. Rejected: a login shell for the refresh. Rejected:
refreshing kepler-server in this change.

This record is ADR-0016. ADR-0009 is local Postgres and stays that.

## Recovering an instance stuck on the 1.18.2 refresh lock

On an instance running 1.18.2, the first refresh runs `hc server restart --fresh` while the refresh holds an exclusive flock on fd 9. The refreshed core and every terminal opened afterwards inherit that open file description, so `/config/.dev-server/hc-refresh.lock` stays locked after the refresh command exits. The dev-env-sync loop then blocks on `flock -x 9` and stops applying revisions. The same inherited lock makes `hc_refresh_lock_active` report the lock held forever, so the hc resume watcher has skipped every tick since the first refresh and its resume record is stale.

- **Normal path: upgrade to the fixed image.** Run `upgrade-instance.sh` to deploy the fixed image. The recreate ends every process of the old container, so the stuck open file description goes with it, and the revive step brings the agents back. The new image uses `/config/.dev-server/hc-refresh-v2.lock` for the refresh lock, so the upgrade does not read the old stuck lock as a refresh in progress.
- **Before the upgrade.** Because the resume watcher has been gated off since the first refresh, the resume record is stale. The upgrade snapshot reads live `hc ls` and `hc get` (not the record). Verify that snapshot N/N before the recreate.
- **Interim without a release.** Only if the owner wants dashboard values applied before the deploy, and without killing any process: in one idle hc bash terminal that was opened after the first refresh (so it inherited fd 9), run `flock -u 9`. That releases the shared open file description for every holder, so the blocked dev-env-sync loop proceeds and applies the latest revision. With the old code, the next refresh re-locks the old path and leaks it again, so this lets exactly one revision through.

## Addendum (2026-12-30): `PONYTAIL_SKILL_PATH` in the session env

The session env file also carries `PONYTAIL_SKILL_PATH`, the image-owned path to the ponytail `SKILL.md`, read from the toolchain record (`/etc/dev-server-toolchain`). Every write of the file publishes it. It is not in Settings and not a deploy variable. A deploy value with that name does not replace the record value. When the record is missing or its value is empty, the writer leaves the name out and still publishes the rest of the file. The login profile keeps its export.

SSH sessions, the hc core and agents started directly by hc inherit it from the session env file regardless of the login shell. Ponytail stays unlinked from agent skill directories and is not a Skill command.
