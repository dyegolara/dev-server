# Upgrade reference

Reference for `scripts/upgrade-instance.sh`, `scripts/revive-sessions.sh`, and the snapshot gate in `scripts/deploy.sh`. For the operator steps, see [Update a server](updating.md). The upgrade contract is recorded in [ADR-0021](adr/0021-upgrade-scripts-and-revive-contract.md).

## What lives in the volume

| Layer | Lives in | Nature |
|---|---|---|
| Toolchain (versions as build-args) | Image | Initial state, rebuildable. Handed to the dev user at boot (runtime-writable, see [PITFALLS #17](PITFALLS.md)) |
| Host keys, authorized_keys, and tuning | Volume (`/config/ssh_host_keys`, `/config/.ssh`) | Recoverable |
| Local Postgres cluster (data and config) | Volume (`/config/.dev-server/postgres`) | Recoverable |
| Settings database and API token (`/config/.dev-server/api/`) | Volume (`settings.db`, `token`) | Recoverable, root-only (`0700` directory, `0600` files). A volume backup contains provider keys |
| Environment `AGENTS.md` (`/config/AGENTS.md`) | Volume (link to the image source, or user file) | Link refreshed. User file is state |
| Repos, worktrees, agent sessions, and CLI auth | Volume `/config` (user HOME) | Recoverable. The real state |

Rule: **the container is disposable, the volume is the truth.** `docker rm -f` plus recreate loses nothing.

## Exit codes

Usage: `upgrade-instance.sh [--dry-run] [--approved-plan <file>] <env-file> <container> <linux-user>`. `--dry-run` and `--approved-plan <file>` (also `--approved-plan=<file>`) are accepted in any position. Any other flag exits 2.

`--approved-plan` needs a non-empty file and cannot be used with `--dry-run` or `SNAPSHOT_ONLY=1`. An approved plan that is missing, unreadable, empty, or malformed, has another format version, or names another container is refused with exit 2. The script exits before the wait, snapshot, or build.

| Code | Meaning |
|---|---|
| 2 | Unknown flag or argument error. Missing or empty `--approved-plan` value. `--approved-plan` with `--dry-run` or `SNAPSHOT_ONLY=1`. Refused approved plan (missing, unreadable, empty, malformed, wrong format version, or other container), before the wait, snapshot, or build |
| 10 | Real upgrade wait abort: hc agents, chain stages, or Kepler sessions still busy after the bounded wait. Or the pre-recreate or approved-plan second busy check found them busy (`busy, nothing changed`). Or an unexpired upgrade hold belongs to another run (`another upgrade holds it`, `busy, nothing changed`). A dry run or `SNAPSHOT_ONLY=1` never waits and never exits 10 |
| 11 | Snapshot step failed (unreadable sessions body, snapshot build crash, empty or invalid `agents.json`, unrevivable report error), or a second snapshot or plan failed. Or copying the `/tmp` files failed after the approved plan's build (including a handoff gone by then). In a dry run, the container cannot be inspected or the plan cannot be built (no `plan:` line). Stops before the container is touched |
| 12 | Plan ready, instance busy now: hc agents, chain stages, or Kepler sessions busy, or unreadable state. Unreadable state includes an hc core that is down, failed `hc ls` or `hc get`, and failed `docker top`. A running kepler-server that does not answer with a list also counts as unreadable. The plan line is printed and lists `busy` and `unknown` |
| 13 | Approved-plan mismatch: a new or moved `cannot come back` item, an item without a stable id, an `unknown` part, or a new `/tmp/handoff-*` path. The upgrade stops with the container untouched (no runtime limits). Each stop and its reason are printed, and the fresh `plan:` line is last |
| 20 | `deploy.sh` failed with any exit other than 10, 51, 52, 53, or 54. Or the final previous-image promotion or hold drop failed after a successful upgrade (logged as `previous image: ...`). Runtime limits are still re-applied when the container exists |
| 30 | Unrevivable items and no ack: print jobs, chain stages, missing cwd, `/tmp` handoffs, bare agents, and uncertain prompts. The list also includes `--continue` rows beside another row of the same agent in the same cwd. Requires `DEVSERVER_ACK_UNREVIVABLE=<container-name>`. Cannot happen with `--approved-plan`, where the approved plan is the ack for its listed items and an unapproved item is a 13 mismatch |
| 40 | N/N mismatch or missing kepler-server `revived N/M` verdict after revive. With an approved plan only approved losses are excluded, printed on `approved losses: ...`. A final `comes back` item that is missing still exits 40. An unreadable approved or final plan exits 40 with no approved losses |
| 41 | Herdr layout or snapshot label check failed on the upgraded instance. Or the hc refresh was still not `applied` at the final check, with the state and reason named |

A dry run prints the plan before any of 12, 41, 30, or 0. The result order is 11, 12, 41, 30, 0.

`deploy.sh` snapshot gate uses 50 (refuse recreate, including when the hc listing, `hc get`, or `docker top` fails or does not parse). It also uses 51 (post-recreate N/N mismatch), 52 (approved-plan comparison mismatch), 53 (second snapshot or plan failed), and 54 (failed `/tmp` copy). `upgrade-instance.sh` maps 52 to 13 and 53 or 54 to 11, without runtime limits or a recreate.

A `deploy.sh` exit of 51 is not a failed deploy. The container was recreated, and `upgrade-instance.sh` runs its own revive and exits with its own verdict: 0 on N/N, otherwise 40 or 41.

## Plan format

The plan is a compact JSON line printed last with the prefix `plan: `. It has a format version, the container, `stops`, `comes_back`, `cannot_come_back` (each item with its reasons and whether it is `approvable`), `unknown`, `busy`, and `busy_reasons`. The line carries no time, process ids, backup paths, prompts, environment values, or tokens.

Each item has a kind and a stable id. Stable ids are the resume or session id, or the Kepler session id. Otherwise, they are the hc address plus the terminal's `created_ms`, or a handoff file's exact path. An item has no stable id (`approvable: false`) for an agent process outside hc and Kepler without a session id. A stage outside hc or a terminal without `created_ms` also has no stable id. A `/tmp` path in a terminal's argv is a reason on that terminal's item. An in-hc chain stage and its descendants are one item with the terminal's id.

Kepler items carry `name: null` in the plan line because a Kepler label can be a copy of a message. `live-sessions.csv` keeps the label.

While hc or kepler-server is unreadable, an agent process or chain stage from `docker top` may not match a session that was read. The plan lists that process under `unknown` with the cause. It does not list it under `comes_back` or `cannot_come_back`.

A snapshot with anything under `unknown` leaves neither `agents.json` nor `live-sessions.csv` under its trusted name, so the deploy guard refuses it.

A preview is `--dry-run` or `SNAPSHOT_ONLY=1`. Both run the busy check once, ignore `WAIT_MAX`, never wait, and never recreate. They build the plan from the readable snapshot parts and print the snapshot, the unrevivable report, the Herdr post-check, and the `plan:` line last. `--dry-run` writes nothing in the container, the volume, or images. It never calls the deploy step, does not back up `app.db`, and leaves nothing on the host. Its working files live in a private temporary directory removed on every exit. `SNAPSHOT_ONLY=1` prints the same plan and keeps its backup directory, because the snapshot is its purpose.

A real upgrade keeps its wait and its exit 10. After the wait it takes the snapshot and prints the `plan:` line before the unrevivable gate and the deploy. A wait abort prints no `plan:` line.

## Approved plan

`--approved-plan <file>` takes the JSON of a `plan:` line without the prefix. The file is read once before the wait. The script refuses the approved plan with exit 2 before the wait, snapshot, or build in these cases. The approved plan is missing, unreadable, empty, or malformed, has another format version, or names another container. The script also refuses it when it is given with `--dry-run` or `SNAPSHOT_ONLY=1`. Nothing falls back to "no plan given".

Each fresh plan is compared one to one by kind and stable id, never by name or folder. The upgrade stops with exit 13 when a `cannot come back` item is not under `cannot come back` in the approved plan. This includes one moved from `comes back` or `unknown`. It also stops when the fresh plan has anything under `unknown`, or when an item has no stable id (`approvable: false`). It stops when a `/tmp/handoff-*` path is new. The container is untouched, with no runtime limits. Each stopping item and its reason are printed, and the fresh `plan:` line is last.

A session that ended and a new session that comes back continue. An approved handoff path matches on kind plus exact path, and its content may change because the upgrade copies the current file. The approved plan's `busy` flag and the dev-server version are not part of the check.

The approved plan is the ack for the items it lists, and only for them. With the flag, `DEVSERVER_ACK_UNREVIVABLE` is ignored everywhere, including the guard in `deploy.sh`. Exit 30 cannot happen because an unapproved item is a 13 mismatch.

Order with an approved plan:

1. Validate the plan (2).
2. Wait (10), take the snapshot, print the plan line, and compare (13).
3. Build the image in `deploy.sh`.
4. Run one busy check with no wait (10, `busy, nothing changed`).
5. Take a new snapshot, recompute the plan, print the plan line, and compare (13).
6. Copy the new snapshot's `/tmp` files into the volume. A failed copy, including a handoff gone by then, prints the path and error and exits 11 with the container untouched. Copies already made may stay in the volume. No copy runs before this point, so a mismatch in step 2 or 5 leaves no copies in the volume.
7. Run the snapshot guard on the new snapshot, the last busy look (10), and removal.

The new snapshot replaces the first one for the guard, recreate, revive, N/N, layout, and Kepler reconnect. The last `plan:` line in the output is the one in effect.

With the flag, final N/N and Kepler `revived N/M` exclude only items under `cannot come back` in the approved plan and the final snapshot. The match uses kind and stable id. The remaining expected items match live terminals first, so an approved item never takes another one's terminal. Anything under `comes back` in the final snapshot that is missing exits 40, even if the approved plan had it as a loss.

The excluded items print on their own `approved losses: ...` line with kind, id, agent, name, and folder, and no prompts. The line prints with 0 and with 40, and is left out when there are none. A copied handoff file is not a loss. Without the flag, the ack and the count stay as before. If the approved plan or the final plan cannot be read, the result is 40 with no approved losses.

## Snapshots and what is restored

An owner-ordered upgrade snapshots hc terminals, Kepler sessions, and bare agent processes before recreating the container. Backups land under `/opt/dev-servers/<container>-preupgrade-<stamp>/`, and `UPGRADE_BACKUP_BASE` overrides the base. A backup holds `agents.json`, `live-sessions.csv` (the Kepler CSV), `app.db` when it exists, `inspect.json` (docker inspect), and `herdr-layout.json`.

The snapshot records hc terminals, bare agent processes, chain-stage shell processes, and Kepler sessions with a process. `agents.json` is the machine-readable snapshot. `live-sessions.csv` lists the Kepler sessions to reconnect and keeps their labels. `app.db` is a copy of `/config/.kepler-server/data/app.db` when that file exists. `inspect.json` is the `docker inspect` of the container.

The snapshot does not roll back the volume. `revive-sessions.sh` restores the snapshot's hc terminals from `agents.json` with the upgrade revive rules and reconnects the Kepler sessions from `live-sessions.csv`. It also starts kepler-server when needed. It reports the model diff between the backup `app.db` and the live database when both files exist and `sqlite3` is available.

`upgrade-instance.sh` revives every revivable terminal with `hc run`, labels included. A live chain stage is never revived. The revive does not select it or launch it. Its layout pane is removed, and both N/N checks leave it out. An unrevivable item needs `DEVSERVER_ACK_UNREVIVABLE=<container-name>` or an approved plan.

For a plain `deploy.sh` update, the snapshot gate requires a fresh full upgrade snapshot outside the volume. The gate needs one when labeled hc terminals or live agent processes are running. The snapshot has `agents.json` and `live-sessions.csv`, the container field in `agents.json` matches the container, and the snapshot is newer than the container's `StartedAt`. It must also be within `DEVSERVER_DEPLOY_SNAPSHOT_MAX_AGE_SEC` (default 900 seconds). `upgrade-instance.sh` passes its backup path as `DEVSERVER_DEPLOY_SNAPSHOT`. A manual deploy can pass the same variable or use `--snapshot` to take one in place. After recreate, `deploy.sh` verifies N/N and exits 51 on a mismatch.

`revive-sessions.sh <container> <linux-user> <live-sessions.csv> [backup-dir]` restores hc terminals and reconnects Kepler sessions. It waits for the hc core, then waits the same snapshot window as the deploy guard (`DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC`, default 45 s) before reading live terminals. The upgrade path does not use this fixed wait: its hold keeps the watcher aside, and it waits for boot and the bounded hc refresh first. A resume-id row (wrapper or direct) keeps its id. An idle agent row launches without its prompt, and a row without an id gets `--continue`. The snapshot labels and layout document are rewritten to the new addresses. Unrevivable rows are not launched and are reported in `MISSING:` lines. The revive exits non-zero when an expected hc terminal is missing. It exits 41 when a snapshot label is not restored. With a backup directory that has no `agents.json`, the revive still reconnects the Kepler sessions and reports on stderr that hc terminals are not restored. It exits non-zero. Do not rely on the boot-time resume watcher for these terminals. `revive-sessions.sh` does not need it.

Before each launch the upgrade reads a current live list: one `hc ls --json`, plus `hc get` only for addresses new since the last read or the wanted name. It adopts a live terminal that is already the same session instead of launching it again. The adopted row is counted once, its missing labels are restored, and there is no revive error. After a `hc run` failure with `name_taken`, it reads the holder the same way. A holder that is not the same session stays missing, with a reason naming what it runs. The Same-session identity rule means the same folder and the same program: the resume id when the row has one, else the snapshot argv or the argv the revive launches. A named row also requires the live name, and then `herdr.tab` and `herdr.space` are not part of the identity, because hc names are unique among live terminals. An unnamed row without a resume id keeps the Herdr label match. A name alone never proves a session: a live bare shell with the row's name stays missing (exit 40). The revive, final N/N, approved-plan count, layout address map, and `revive-sessions.sh` share the Same-session identity rule, one live terminal per row.

Every snapshot label of a restored terminal (`herdr.space`, `herdr.tab`, `where`, `title`, and any other) is restored at launch and checked at the end, adopted rows included. The layout document points at the live terminal. A label that is missing or holds another value prints `revive error: terminal <addr> ... label <key>=<value> ...` and exits 41. A missing session still exits 40 first. `herdr.seen` is the app's read state: it is restored when present but never fails the check.

The volume resume record (`/config/.dev-server/hc-resume-record.json`) follows the revive. A new core reuses old address numbers, so after the recreate and before the first launch, under the hold, every record row gets a unique `preupgrade-` address (only the address changes). After the revive and final N/N, from a clean live list, the record is rewritten from the live terminals. Rows for terminals not in the snapshot or closed before the upgrade are gone, and a row whose session the final N/N reports missing keeps its old row. An earlier end leaves the record as it was (rekeyed after a recreate). A rekey failure logs `resume record not rekeyed: <reason>` and a rewrite failure logs `resume record not rewritten: <reason>`, and neither changes the exit code. A run that lost its hold leaves the record to the watcher. `revive-sessions.sh` does not rewrite the record.

## Upgrade hold and refresh wait

During an upgrade, `upgrade-instance.sh` is the only program that relaunches terminals. Before `deploy.sh` removes the old container, the script writes an upgrade hold into the volume at `/config/.dev-server/hc-upgrade-hold`. The hold is one line `<expiry> <owner>`, with a default TTL of 30 minutes. `deploy.sh` writes or renews the hold again right before removal.

While a valid hold exists, the boot-time hc resume watcher stands aside: no `hc run`, typed command, `hc label`, record write, or layout write. The upgrade does not rely on the fixed 45 s wait after the recreate, and the deploy guard skips its post-recreate wait and N/N. The upgrade's own N/N is the verdict. Only the upgrade path takes a hold, so a plain `deploy.sh` or a restart still lets the watcher relaunch. An expired, empty, or unreadable hold counts as no hold, and the watcher logs `hc-resume-watcher: ignoring upgrade hold: <state>` once per state change. The hold is separate from the refresh lock and does not block the hc refresh.

After the recreate the upgrade waits for boot. Then it waits with a bound (`UPGRADE_REFRESH_WAIT_SEC`, default 90 s) until the settings API reports the hc refresh `applied` for this container. A new container verifies its core against the session env file and refreshes once under the refresh lock before `/v1/status` says `applied`. If the bound passes, the run logs the state and reason and goes on. It still exits 41 if the refresh is not `applied` at the final check.

The hold carries the id of the upgrade run. An unexpired hold of another run stops the upgrade with exit 10 (`another upgrade holds it`, `busy, nothing changed`) and changes nothing. Only that conflict and a failed read of an existing regular hold refuse the upgrade before the container is removed. `deploy.sh` also stops before removal if it cannot write or renew the hold at that point. A failed first hold write is not a refusal: `deploy.sh` writes the hold again before removal. After the recreate, the first renewal reads that hold and renews it as the run's own instead of taking it again.

After the recreate a run renews only its own unexpired hold. Renewal is by progress, before each hc launch and each Kepler reconnect, never by a heartbeat. A hung or killed script loses the hold after at most 30 minutes, and the watcher takes over. A failed renewal while the hold is still valid and its own is logged once per run of failures with its reason and changes neither the run nor its exit code. A lost hold is final: the run launches nothing more and writes nothing more to hc or Kepler, waits with a bound (`UPGRADE_HOLD_LOST_WAIT_SEC`, default 600 s) for the watcher, and exits with the real result of its final check (0, 40, or 41). The script removes only its own hold, on every exit path.

## Machine commands after a recreate

After a recreate the instance has a new hc core id, so a host that had it in `hc machine` refuses to talk to it. On every exit after a recreate (success, failure, or a signal), `upgrade-instance.sh` prints two commands and does not run them. On the host that holds the old hc machine entry, run them:

```bash
hc machine rm <machine-name>
hc machine add <user>@<host>:<port> --name <machine-name>
```

The script fills in the Linux user and, when the env file gives `DEVSERVER_PORT`, the SSH port. Replace `<machine-name>` with the name shown by `hc machine ls`. Replace `<host>` with the host that ssh uses to reach the server. An ssh config `Host` alias can replace `user@host:port` as the add target. A run that did not recreate the container prints neither command.

## Layout rules

Herdr worktrees must receive `herdr.space` and `herdr.tab` at
`hc run` time so they nest under repo spaces in the app. `upgrade-instance.sh`
passes its backup directory to `deploy.sh` as `DEVSERVER_DEPLOY_SNAPSHOT`.

The Herdr app keeps its layout (spaces, tabs, panes, and their names) in the hc core, not on the Mac. The layout is the core document `herdr-app`, and each pane in it names its terminal by address. A revive relaunches every revivable terminal and never a live chain stage. Each relaunched terminal gets a new address, and hc gives freed addresses to other terminals. The revive rewrites the document so each pane follows its terminal. A pane whose terminal was not revived, including a chain stage, is removed.

### Saving the layout document

The snapshot saves the document as `herdr-layout.json` in the backup directory. If the app never connected, the document is null: the snapshot saves it with no warning, and the revive leaves the layout alone. If the read fails (for example, the hc core is stopped), the run logs `snapshot warning: herdr layout not saved: <cause>` and goes on.

### Rewriting the layout document

After the revive, `upgrade-instance.sh` rewrites the document from that saved copy. Each pane moves to its terminal's live address. A pane whose terminal did not come back is removed, then a tab left empty, then a space left with no tab. Ids, names, folders, and sizes stay as they were. If the core already holds that result right before the write, nothing is written. The comparison is with the core, not the saved copy, because the boot-time watcher may have rewritten the document since the snapshot. After a write, the run logs `herdr layout rewritten to live addresses (version <n>)`.

A write that hits a version conflict re-reads the document, compares again, and retries once. The retry can fail, the write can fail for another reason, or the read before the write can fail. In each case, the run prints `revive error: herdr layout not rewritten: <cause>`.

Unless the read or write failed, every pane of the resulting document must sit on a live terminal whose `herdr.space` is the pane's space. This applies whether the document was written or already in the core. Each pane that does not prints `revive error: herdr layout pane <pane> at <address>: space <id>, terminal herdr.space <id>`. These lines do not change the N/N verdict or the exit code.

### Labels

A terminal that had no `herdr.tab` label in the snapshot gets the id of the document tab that held its pane. This also applies to a terminal that the boot-time watcher relaunched before the revive. The upgrade sets the labels with `hc label`, over the ids the watcher gave it. The document never overwrites a label the snapshot had.

A terminal that had no `herdr.space` label in the snapshot takes its folder's space, so the upgrade does not split a folder across two spaces. That is the space the snapshot had for a terminal in the folder. Else it is the space of a document tab that held a pane of the folder, when the snapshot recorded that pane's terminal without `herdr.tab`. Else it is the space a live terminal there already has. If the snapshot already had the folder in two spaces, the terminal takes its pane's space when it is one of them and the snapshot recorded it without `herdr.tab`. The document-tab fallback only considers panes of terminals the snapshot recorded without `herdr.tab`.

A terminal takes no tab from the document in three cases. The snapshot had its `herdr.tab`, its `herdr.space` differs from the space of that document tab, or the document has no pane for the terminal. When the upgrade launches a terminal that still has no `herdr.tab`, it creates an id in the app's form: `tb` followed by 32 hex digits. New space ids are `sp` followed by 32 hex digits.

### Boot-time watcher

The boot-time watcher ([ADR-0019](adr/0019-image-resume-record-for-hc.md)) remaps and removes panes the same way when it relaunches terminals after a container restart. It does not give a terminal a tab id from the document. Only an upgrade does that. It reads the document before it relaunches anything and rewrites it afterwards, unless no pane changes. A row the watcher could not relaunch on that tick (still starting, or hc gave no address) keeps its pane on its old address. The exception is when that address now shows another terminal. In that case the pane goes. It logs the rewrite, or why it failed, with the `hc-resume-watcher:` prefix.

## Image tags

`<image>` is `DEVSERVER_IMAGE`, or the default `dev-server:$DEVSERVER_USER`. `<image>-prev` names the last good image to go back to.

- Before a build, `deploy.sh` holds the running image under `<image>-prev-hold`. An existing hold tag from an earlier failed attempt is kept, so the failed attempt's image never becomes `<image>-prev`.
- If the running image cannot be held, `deploy.sh` stops before building or touching the container.
- After the last pre-recreate check and right before `docker rm`, `deploy.sh` sets `<image>-prev` to the held image and verifies it. If it cannot set or verify that tag, it stops with the reason before touching the container.
- Setting `<image>-prev` removes an older generation only when no tag points to its id, never another instance's tag.
- A failed build or a refused recreate (including a busy second look) leaves `<image>-prev` and the container unchanged.
- An upgrade that fails after the recreate leaves `<image>-prev` naming the image that was running before the attempt. After an earlier failed attempt, `<image>-prev` names the last good image.
- A successful deploy (`deploy.sh` exit 0 run on its own, or `upgrade-instance.sh` exit 0) drops the hold tag. At most two generations of this image then stay tagged.
- If a successful upgrade cannot drop the hold tag, it fails with a reason (exit 20 from `upgrade-instance.sh`).
- A first install has no `<image>-prev`.

Every rebuild ships as its own `VERSION`. The same `VERSION` with a different toolchain cannot exist: CI refuses any PR without a semver bump and its `CHANGELOG.md` section. See [VERSIONING](VERSIONING.md).

### Toolchain and agent updates

An in-container update of an agent binary is ephemeral by design. It uses that agent's own updater, lands through the same channel into the same target, and works until the next recreation. The next deploy resolves an equal or newer version, so the update never needs to survive, and a deploy after an update never downgrades silently. Kepler-server's `Update` is one way to invoke those updaters. Never disable the agent self-updaters to hold a version. Hold it by moving the major range in `toolchain.env` instead. See [Toolchain versions](install.md#toolchain-versions).
