# Troubleshooting

Use this guide to match a symptom to its cause and its fix. Each entry names the documented source, such as an ADR or [Pitfalls](PITFALLS.md).

## A tool fails with a missing library or disappears after an update

**Symptom.** A command fails with a missing shared library, or a package or tool you installed inside the container is gone after an update.

**Cause.** The tool is an image gap or a runtime install outside `/config`. The container is disposable, so an install in the live container evaporates on recreation (PITFALLS #21, [ADR-0003](adr/0003-browser-stack-in-the-image.md)).

**Fix.** Inside the container, record the gap with `doctor --report-gap "<error>"`. This writes the error and the current `doctor --quick` output to `~/image-gaps.md` in the volume. Fix the Dockerfile in the repository and rebuild the image. Install packages in the image, not in the live container.

## An authorized key change does not allow a new key

**Symptom.** You change `DEVSERVER_AUTHORIZED_KEYS_B64` or add a key, and the new key cannot log in.

**Cause.** The entrypoint writes `/config/.ssh/authorized_keys` only when the file does not exist. Later changes to the environment variable do not overwrite keys in the volume (PITFALLS #11).

**Fix.** Edit `/config/.ssh/authorized_keys` in the volume, or remove the file and recreate the container so the entrypoint imports `DEVSERVER_AUTHORIZED_KEYS_B64` again.

## SSH refuses the connection after a deploy

**Symptom.** `scripts/deploy.sh` finishes, but `ssh` gets `Connection refused` and the container restarts in a loop.

**Cause.** A comment after a value in the settings file reaches the container and prevents startup. `scripts/deploy.sh` sources the settings file, so the deploy sees the value without the comment, while Docker keeps everything after `=` as part of the value. For example, `DEVSERVER_UID=1000 # uid` gives the container an invalid user ID.

**Fix.** Run `docker logs <container>` to see the startup error. Move each comment to its own line above the variable in the settings file, then redeploy. See [Create the settings file](install.md#create-the-settings-file).

## DNS lookups are slow at the start of a session

**Symptom.** The first HTTPS request in a session takes 3 seconds or more.

**Cause.** A LAN resolver as the first nameserver adds latency to each query (PITFALLS #5). A change to `/etc/resolv.conf` inside the container is lost on restart.

**Fix.** Set `DEVSERVER_DNS=1.1.1.1,9.9.9.9` for `scripts/deploy.sh`, or set `DEVSERVER_DNS_PRIMARY` and `DEVSERVER_DNS_SECONDARY` for `docker-compose.yml`. A `.env` copied from `.env.example` sets both forms. See [Network and DNS](install.md#network-and-dns).

## Seeding refuses two remote hosts

**Symptom.** `scripts/seed.sh` refuses to run and says both source and destination are remote.

**Cause.** `rsync` cannot have both ends remote (PITFALLS #15).

**Fix.** Run `scripts/seed.sh` from one of the two machines and pass `-` for that machine. See [Move data from another machine](install.md#move-data-from-another-machine).

## Seeded repositories fail with permission errors

**Symptom.** After `scripts/seed.sh`, git in a seeded repository fails with permission errors.

**Cause.** `rsync -a` preserves the source UID and GID (PITFALLS #6).

**Fix.** Re-run `scripts/seed.sh` with `--uid` and `--gid` for the destination owner, or run `chown -R <UID>:<GID>` on the destination volume. See [Move data from another machine](install.md#move-data-from-another-machine).

## Deploy stops at the quiescence gate

**Symptom.** `scripts/deploy.sh` stops with a `gate[work]` or `gate[live]` reason and does not recreate the container.

**Cause.** The quiescence gate refuses while work under `/config` is uncommitted or unpushed (`gate[work]`). It also refuses while a login session or agent process is active (`gate[live]`) ([ADR-0007](adr/0007-manual-deploy-with-quiescence-gate.md), PITFALLS #24).

**Fix.** Commit and push the work for `gate[work]`, or re-run with `--force` to waive it. That work survives a recreate. For `gate[live]`, wait until the sessions end. Only on the owner's explicit order, re-run with `DEVSERVER_KILL_SESSIONS=<container-name>` in the environment. The env file cannot set that acknowledgement. Run `./scripts/deploy.sh <env-file> [user@host] --gate-only` to check the window without building. See [Before you update](updating.md#before-you-update).

## The backing store is full or below the 5 GB floor

**Symptom.** `scripts/deploy.sh` prints `refusing to build with less than 5 GB free`. Containers can also hang, stall, and drop connections while sshd and the network inside the container look healthy.

**Cause.** The host's Docker backing store has too little free space. A full backing store makes containers hang, and `scripts/deploy.sh` refuses below a fixed 5 GB floor (PITFALLS #23, [ADR-0007](adr/0007-manual-deploy-with-quiescence-gate.md)).

**Fix.** Check the path and free space with `df -h "$(docker info --format '{{.DockerRootDir}}')"`. Also run `docker system df`. Free space on the backing store, or move the floor with `DEVSERVER_MIN_FREE_GB=<n>`. For daemon-wide cache reclaim, run `docker builder prune -f && docker image prune -f`. You can also pass `--prune-all` to `scripts/deploy.sh`. Trust `df`, because removal reports can read `0B` while layers stay shared.

## Deploy exits 50 on the snapshot gate

**Symptom.** `scripts/deploy.sh` exits 50 before recreating the container.

**Cause.** The container has labeled hc terminals or live agent processes, and `scripts/deploy.sh` needs a fresh upgrade snapshot before it can recreate. It refuses without one, and also when the hc listing, `hc get`, or `docker top` fails or does not parse ([ADR-0007](adr/0007-manual-deploy-with-quiescence-gate.md), [ADR-0021](adr/0021-upgrade-scripts-and-revive-contract.md)).

**Fix.** Use `scripts/upgrade-instance.sh` for the update. It takes the snapshot and passes its backup path as `DEVSERVER_DEPLOY_SNAPSHOT`. For a plain deploy, pass `DEVSERVER_DEPLOY_SNAPSHOT=<backup-dir>` or use `--snapshot` to take one in place. See [Before you update](updating.md#before-you-update) and [Snapshots and what is restored](upgrade-reference.md#snapshots-and-what-is-restored).

## An upgrade stops before recreating

**Symptom.** `scripts/upgrade-instance.sh` exits 10, 11, or 12 before recreating the container.

**Cause.** Exit 10 is the busy wait: hc agents, chain stages, or Kepler sessions stayed busy. Exit 11 is a failed snapshot or plan. Exit 12 is a ready plan with the instance busy or unreadable now. That includes a stopped hc core, failed `hc ls` or `hc get`, failed `docker top`, or a kepler-server that does not answer with a list. See [Exit codes](upgrade-reference.md#exit-codes).

**Fix.** Wait for an idle window and rerun. For exit 12, check that hc and kepler-server answer. Do not force a snapshot past a busy or unreadable instance. Use the last good backup. See [Preview an update](updating.md#preview-an-update) and [Exit codes](upgrade-reference.md#exit-codes).

## An upgrade stops for unrevivable items

**Symptom.** `scripts/upgrade-instance.sh` exits 30 before recreating and reports unrevivable items.

**Cause.** The snapshot has items the revive cannot bring back: print jobs, live chain stages, missing working directories, `/tmp` handoffs, bare agent processes, and uncertain prompts. It also has `--continue` rows beside another row of the same agent in the same directory ([ADR-0021](adr/0021-upgrade-scripts-and-revive-contract.md), [Exit codes](upgrade-reference.md#exit-codes)).

**Fix.** Review the report. Prefix the command with `DEVSERVER_ACK_UNREVIVABLE=<container-name>` to acknowledge the items without hiding them. Alternatively, pass an approved plan with `--approved-plan <file>`. A live chain stage is never revived. See [Run an update](updating.md#run-an-update) and [Approved plan](upgrade-reference.md#approved-plan).

## Worktrees or agent sessions disappear after an update or a move to a new machine

**Symptom.** Worktrees or sessions that worked before are gone while their files remain under `/config`. This happens after an update, or after moving a volume from another machine.

**Cause.** Recovered state carries stale host paths, absolute paths from the old host that no longer resolve (PITFALLS #22, [ADR-0006](adr/0006-update-continuity-detect-and-mirror.md)). The bytes are not lost.

**Fix.** From any session, run `sudo dev-server-mirror /Users/<old-home>` to map the old home onto `/config`. The command also records the mirror in the volume. For a planned move, set `DEVSERVER_PATH_MIRROR=1` and `DEVSERVER_PATH_MIRROR_TARGET=<user>` in the settings file before deploy. See [Path mirror](install.md#path-mirror).

## A provider key or chain change in the deploy env is ignored

**Symptom.** You change `DEV_ENV_*` chain variables or provider key variables in the settings file and redeploy, but the server keeps the old values. A provider key deleted through the API does not come back from the deploy env.

**Cause.** The root-only Settings database wins. First boot imports `DEV_ENV_*` chain variables and provider key variables from the deploy env once. After that the deploy env is ignored for those names, including values deleted through the API ([ADR-0022](adr/0022-dev-server-owns-its-settings.md), PITFALLS #18).

**Fix.** Change chain settings with `PATCH /v1/settings` and provider keys with `PUT /v1/keys/{provider}` or `DELETE /v1/keys/{provider}`. Unmanaged injected keys such as `GH_TOKEN`, `GEMINI_API_KEY`, and `CLAUDE_CODE_OAUTH_TOKEN` still follow the deploy env. See the [API reference](api.md) and [Storage and corrupt database](api.md#storage-and-corrupt-database).

## A settings change does not reach an open session

**Symptom.** `PATCH /v1/settings` or a key change returns success, but a shell or hc terminal that was already open keeps the old values. New SSH sessions see the change.

**Cause.** The API rewrites `/run/dev-server/env` before it sends the response, so new SSH sessions see the change at once. Open sessions, already-running kepler-server processes, and existing hc terminals keep their old values. The hc background refresh restarts the hc core for new terminals and leaves existing terminals alive (see [Applying a change and background hc refresh](api.md#applying-a-change-and-background-hc-refresh)).

**Fix.** Open a new SSH session or a new hc terminal. Check `GET /v1/status` for the saved and published revisions and the `hcRefresh` state (`applied`, `pending`, or `problem`). `doctor` prints the same state and reports `OK settings database healthy` or a publish problem. See [Applying a change and background hc refresh](api.md#applying-a-change-and-background-hc-refresh).

## The Settings API is unreachable from another machine

**Symptom.** Requests to port `7322` on the host fail or time out from another machine.

**Cause.** `scripts/deploy.sh` publishes the API only when `DEVSERVER_API_PORT` is set, and `DEVSERVER_API_BIND` defaults to `127.0.0.1`. `docker-compose.yml` also publishes `127.0.0.1` by default (PITFALLS #28, [ADR-0022](adr/0022-dev-server-owns-its-settings.md)).

**Fix.** For local use, forward the port over SSH with `ssh -L 7322:127.0.0.1:7322 <user>@<host>` and call `http://127.0.0.1:7322`. To reach the API from another machine, set `DEVSERVER_API_PORT` and an explicit LAN address in `DEVSERVER_API_BIND`. Then recreate the container. The API uses plain HTTP. Use a proxy with HTTPS outside a trusted network, and do not expose the port to the internet. See [Publish the Settings API port](install.md#publish-the-settings-api-port) and [Authentication and network](api.md#authentication-and-network).

## The Settings API returns 401

**Symptom.** Every request returns `401` with no detail.

**Cause.** Every request on every path and method needs `Authorization: Bearer <token>`. A missing or wrong token gets `401` with no detail (see [Authentication and network](api.md#authentication-and-network)).

**Fix.** Send the header with the current token. `DEVSERVER_API_TOKEN` from the deploy env wins when set. Without it, read the generated token inside the container with `sudo cat /config/.dev-server/api/token`. To rotate the token, change `DEVSERVER_API_TOKEN` in the deploy env and redeploy. See [Authentication and network](api.md#authentication-and-network).

## A Settings API request is refused

**Symptom.** `PATCH /v1/settings`, `PUT /v1/keys/{provider}`, or another request returns `400`, `409`, `413`, or `422`.

**Cause.** Malformed JSON is `400`. A stale `revision` is `409` with the current revision and changes nothing. A body over 64 KiB is `413`. A known-bad value is `422` with the offending field. Examples are an unknown provider key variable or a value the session env file cannot carry (see [Settings](api.md#settings) and [Provider keys](api.md#provider-keys)).

**Fix.** For `409`, read `GET /v1/settings`, merge your change, and send the current `revision`. For `422`, fix the named field. Values that cannot be checked are saved with a warning instead. See [Settings](api.md#settings) and [Provider keys](api.md#provider-keys).

## PostgreSQL is not running

**Symptom.** `doctor` prints a `WARN` that PostgreSQL is stopped, or a connection to port 5432 fails.

**Cause.** The cluster is initialized in the volume on first boot and stays stopped until a project starts it. The warning is the expected state, not a broken contract (see [Local Postgres](tools.md#local-postgres)).

**Fix.** Start the cluster with the commands in [Local Postgres](tools.md#local-postgres).

## PostgreSQL fails to start after a recreate or base update

**Symptom.** `pg_ctl start` fails after a container recreate, or the entrypoint refuses to prepare the cluster after a Debian base update.

**Cause.** A recreate can leave `postmaster.pid` behind, and the new namespace can reuse its PID. A Debian base bump can change the PostgreSQL major, which cannot read the old data directory (PITFALLS #25, [ADR-0009](adr/0009-local-postgres-in-the-image.md)).

**Fix.** Run `pg_ctl status`. Clear `postmaster.pid` only when `pg_ctl status` says the cluster is stopped. For a PostgreSQL major change, dump the database before the update. Another option is to remove the cluster directory and restore from the dump. The entrypoint refuses a mismatched cluster instead of corrupting it. See [Local Postgres](tools.md#local-postgres).

## An agent update disappears after an update

**Symptom.** An agent version you updated inside the container changes after the next update.

**Cause.** An in-container agent update is ephemeral by design. It lands in the same install target through the agent's own updater and works until the next recreation. The next deploy resolves an equal or newer version in the same major. The update never needs to survive ([ADR-0008](adr/0008-agents-float-latest-within-major.md), PITFALLS #20, [Toolchain and agent updates](upgrade-reference.md#toolchain-and-agent-updates)).

**Fix.** To hold a version, move the major range in `toolchain.env` and rebuild. For one build, set the exact version in the environment, for example `OPENCODE_VERSION=2.0.26 ./scripts/deploy.sh .env.my-server user@host`. Do not disable the agent self-updaters. See [Toolchain versions](install.md#toolchain-versions).

## A session does not resume cleanly after a major update

**Symptom.** An agent conversation from before an update does not read cleanly under the new version.

**Cause.** You recreated the container across a major line, such as opencode v1 to v2 or node 24 to 25. A conversation written by one major may not read cleanly under another (see [Do not resume a session across a major line](updating.md#do-not-resume-a-session-across-a-major-line)).

**Fix.** Finish or discard agent sessions before recreating onto a new major. Within a major, recreation is transparent and sessions survive. The quiescence gate blocks recreation while sessions are active. See [Do not resume a session across a major line](updating.md#do-not-resume-a-session-across-a-major-line).
