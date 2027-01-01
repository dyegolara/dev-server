# Update a server

An update runs `scripts/deploy.sh` again with the same settings file. The build resolves toolchain versions to latest-in-major and freezes them into a new image. The container is recreated and the volume (`VOLUME_PATH`) is mounted again. Nothing inside `/config` is touched. For exit codes, plans, snapshots, and layout rules, see the [Upgrade reference](upgrade-reference.md). The upgrade contract is recorded in [ADR-0021](adr/0021-upgrade-scripts-and-revive-contract.md).

## Before you update

1. Pick an idle window. `deploy.sh` refuses to recreate while agent sessions are active or work under `/config` is unpushed or uncommitted. This is the quiescence gate (see [ADR-0007](adr/0007-manual-deploy-with-quiescence-gate.md)). The gate names each reason and classifies it:
   - `gate[work]` is uncommitted or unpushed work. It survives a recreate and you can waive it with `--force`.
   - `gate[live]` is an active login session or agent process. A recreate kills it for good. It needs `DEVSERVER_KILL_SESSIONS=<container-name>` on the command line, and only on the owner's explicit order.

2. Ask whether this is a safe window without building:

	```bash
	./scripts/deploy.sh <env-file> [user@host] --gate-only
	```

3. If labeled hc terminals or live agents are running, `deploy.sh` also requires a fresh upgrade snapshot. Pass `DEVSERVER_DEPLOY_SNAPSHOT=<backup-dir>` from `upgrade-instance.sh`, or use `--snapshot` to take one in place. Without a fresh snapshot, `deploy.sh` exits 50. After recreate it verifies N/N and exits 51 on a mismatch. Neither waiver bypasses the snapshot gate.

4. If you run a plain `deploy.sh` update, park live multiplexer sessions first with that multiplexer's own command. Recreating the container kills the processes. `deploy.sh` does not stop a multiplexer for you.

## Preview an update

1. Run a dry run:

	```bash
	./scripts/upgrade-instance.sh --dry-run .env.my-server my-server ana
	```

	Use your settings file, container name, and Linux user. `--dry-run` can be in any position.

2. Read the report. The command prints the snapshot, the unrevivable report, and the Herdr post-check. The last line is a `plan: <compact JSON>` line. The plan lists what stops, what comes back, what cannot come back, what is unknown, and whether the instance is busy. It carries no time, process ids, backup paths, prompts, environment values, or tokens. See [Plan format](upgrade-reference.md#plan-format) and [Exit codes](upgrade-reference.md#exit-codes).

3. `--dry-run` never waits and never recreates. It runs the busy check once, ignores `WAIT_MAX`, and builds the plan from the readable snapshot parts. It writes nothing in the container, the volume, or images, never calls the deploy step, and does not back up `app.db`. Its working files live in a private temporary directory that is removed on every exit.

4. To inspect the snapshot too, use `SNAPSHOT_ONLY=1`:

	```bash
	SNAPSHOT_ONLY=1 ./scripts/upgrade-instance.sh .env.my-server my-server ana
	```

	`SNAPSHOT_ONLY=1` prints the same plan and keeps its backup directory under `/opt/dev-servers/<container>-preupgrade-<stamp>/` (`UPGRADE_BACKUP_BASE` overrides the base), because the snapshot is its purpose. It runs the busy check once, ignores `WAIT_MAX`, and never waits or recreates.

## Run an update

1. Choose the update path:
   - Plain deploy: `./scripts/deploy.sh .env.my-server` locally, or `./scripts/deploy.sh .env.my-server user@host` for a remote host. It rebuilds the image, recreates the container, and remounts the volume. It does not snapshot or revive sessions, so the gate requires a fresh snapshot when labeled hc terminals or live agents run.
   - Owner-ordered upgrade: run `./scripts/upgrade-instance.sh .env.my-server my-server ana` from this repo on the host. It snapshots hc terminals, Kepler sessions, and bare agent processes, and it revives every revivable terminal. The protocol is announce, snapshot, act, restore, verify N/N, report. See [Snapshots and what is restored](upgrade-reference.md#snapshots-and-what-is-restored).

2. Let `upgrade-instance.sh` wait for an idle instance. It waits for hc agents, chain stages, and Kepler sessions to become free before the snapshot. A real upgrade keeps its wait and its exit 10. A wait abort prints no `plan:` line. After the wait it takes the snapshot, prints the `plan:` line, and then runs the unrevivable gate and the deploy. The upgrade takes an upgrade hold in the volume and waits for the hc refresh before reviving sessions. An unexpired hold of another run stops it with exit 10 and changes nothing. See [Upgrade hold and refresh wait](upgrade-reference.md#upgrade-hold-and-refresh-wait).

3. If the unrevivable report lists items, `upgrade-instance.sh` exits 30 without `DEVSERVER_ACK_UNREVIVABLE=<container-name>` or an approved plan. Review the report, then prefix the command with `DEVSERVER_ACK_UNREVIVABLE=<container-name>` to acknowledge the items. The ack is typed by the operator and acknowledges the items without hiding them. For an approved plan, see [Approved plan](upgrade-reference.md#approved-plan).

4. To use an approved plan, save the JSON of a `plan:` line to a file without the `plan: ` prefix. Then pass `--approved-plan <file>`. See [Approved plan](upgrade-reference.md#approved-plan) for validation, comparison, and the order of steps.

5. Backups land under `/opt/dev-servers/<container>-preupgrade-<stamp>/`. `UPGRADE_BACKUP_BASE` overrides the base. A backup holds `agents.json`, `live-sessions.csv` (the Kepler CSV), `app.db` when present, `inspect.json` (docker inspect), and `herdr-layout.json`.

6. After a recreate, run the `hc machine rm` and `hc machine add` commands. Only `upgrade-instance.sh` prints them, on every exit after a recreate. A plain `deploy.sh` does not print them. See [Machine commands after a recreate](upgrade-reference.md#machine-commands-after-a-recreate).

## Verify an update

1. Verify the new container from the operator machine:

	```bash
	./scripts/verify.sh <host> <port> <user>
	```

	This runs the same payload as the in-container `doctor` over SSH. It validates the toolchain, browser stack, tuning, and network, and is green on the new container.

2. For an `upgrade-instance.sh` upgrade, check the N/N verdict. The script exits 0 only when every expected snapshotted item is live and kepler-server prints `revived N/M` with N equal to M. It checks the Herdr layout and snapshot labels, and exits 41 on a layout or label failure or when the hc refresh is not `applied` at the final check. See [Exit codes](upgrade-reference.md#exit-codes).

3. See [Image tags](upgrade-reference.md#image-tags) for the `VERSION` rule.

## Go back to the previous image

`<image>-prev` names the last good image to go back to. [Image tags](upgrade-reference.md#image-tags) describes how `deploy.sh` maintains the tag. To go back, check that `<image>-prev` exists. Take a fresh snapshot. Recreate the container from `<image>-prev` with the same image tag (`DEVSERVER_IMAGE`, or the default `dev-server:$DEVSERVER_USER`). Use the same DNS arguments, API port publication, volume, and env file. Then revive sessions from that snapshot and verify. The revive restores the snapshot's hc terminals from its `agents.json` with the upgrade's labels, layout, and launch rules. It reconnects the Kepler sessions from `live-sessions.csv`. `<host>` is your `user@host` for `verify.sh`:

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
  sleep 5
done
./scripts/revive-sessions.sh "$CONTAINER_NAME" "$DEVSERVER_USER" \
  "$backup/live-sessions.csv" "$backup"
./scripts/verify.sh '<host>' "$DEVSERVER_PORT" "$DEVSERVER_USER"
```

`SNAPSHOT_ONLY=1` runs the busy check once without waiting. It builds the snapshot and its plan under `UPGRADE_BACKUP_BASE`. The command prints the plan as a last `plan:` line and never recreates the container or writes inside the volume. `--dry-run` does the same but keeps no backup directory on the host. When an hc agent, chain stage, or Kepler session is busy, the command stops with exit 12. An unreadable part also stops the command with exit 12. Unreadable parts include a down hc core, failed `hc ls` or `hc get`, and failed `docker top`. They also include a running kepler-server that does not answer with a list. The plan then lists `busy` and `unknown`. `set -e` stops the snippet before `docker rm -f`. An incomplete snapshot leaves neither `agents.json` nor `live-sessions.csv` under its trusted name, so it cannot be reused as a complete backup. Wait for an idle window and rerun, or use the failed upgrade's backup folder below. When the unrevivable report has items, the command exits 30 and the snippet stops before recreating. Review the report, then rerun the `upgrade-instance.sh` command with `DEVSERVER_ACK_UNREVIVABLE="$CONTAINER_NAME"` prefixed. This is the same operator-typed ack as an upgrade, and it acknowledges the items without hiding them. A failed snapshot or a plan that cannot be built exits 11 with no `plan:` line, and a Herdr post-check failure exits 41. All stop before `docker rm -f`.

When the fresh snapshot cannot be taken, use the backup folder the failed upgrade wrote before recreating. That happens when the instance is busy, unrevivable without your ack, or unreadable after the failed upgrade so `SNAPSHOT_ONLY=1` fails. Backups live under `UPGRADE_BACKUP_BASE`, default `/opt/dev-servers`, named `<container>-preupgrade-<stamp>`. Set `ROLLBACK_BACKUP` to that directory. The snippet then skips the fresh snapshot and revives the hc terminals from that folder's `agents.json` and `herdr-layout.json`. It reconnects the Kepler sessions from its `live-sessions.csv`. The snippet stops before `docker rm -f` if that CSV or `agents.json` is missing, because a backup without `agents.json` cannot restore the hc terminals. Do not force a new snapshot past a busy or unreadable instance. Use the last good backup instead. `scripts/deploy-from-inspect.sh` recreates from the container's current image id, not from `<image>-prev`, so the rollback starts from `<image>-prev` directly.

The image rollback does not roll back the volume. Repos, worktrees, agent sessions, the Settings database (`/config/.dev-server/api/settings.db`, including provider keys), and anything the newer image wrote stay as they are. Take a volume backup before going back if the newer version changed state. `revive-sessions.sh` waits for the hc core, then waits the snapshot window (`DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC`, default 45 s) before reading live terminals. The upgrade path does not use this fixed wait: its hold keeps the watcher aside, and it waits for boot and the bounded hc refresh first. The revive restores the snapshot's hc terminals from `agents.json` and reconnects the Kepler sessions from `live-sessions.csv`, printing `revived N/M`. It exits non-zero when an expected hc terminal is missing and exits 41 when a snapshot label is not restored. See [Snapshots and what is restored](upgrade-reference.md#snapshots-and-what-is-restored) for the revive rules, labels, layout rewrite, and missing-session reporting. Do not rely on the boot-time resume watcher for these terminals.

## Do not resume a session across a major line

A conversation written by one major (opencode v1 vs v2, node 24 vs 25) may not read cleanly under another. Finish or discard agent sessions before recreating onto a new major. The quiescence gate blocks recreation while sessions are active. Within a major, recreation is transparent: same session, same or newer minor.
