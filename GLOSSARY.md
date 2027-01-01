# dev-server

A Dockerized SSH development server: one container = one isolated user whose recoverable state lives in a persistent volume. The image ships a fixed agent toolchain; the volume is the truth.

## Language

**Zero-touch**:
The property that every agent CLI is fully usable with all permissions granted from the first boot — no approval prompt, no first-run dialog.
_Avoid_: out-of-the-box, turnkey, ready-to-use

**Agent defaults**:
The permission configuration the image owns in the user's home — the allow-all posture of each agent CLI — re-asserted at every boot.
_Avoid_: seed, bootstrap, provision

**Managed key**:
A single configuration key the image owns inside a user-editable file. The image re-asserts it at boot; every other key in that file is user state and is never touched.
_Avoid_: enforced setting, override

**Injected key**:
A per-instance API key supplied from outside the container at deploy time and published into the session env file before sshd starts; PAM reads that file on every session open. Injected keys that are not provider keys (such as git tokens and Gemini) are never written to the volume. A provider key variable in the deploy env is imported once into Settings on first boot and becomes a Provider key.
_Avoid_: stored secret, persisted key

**Provider key**:
The API key that authenticates one Provider for one dev-server, stored write-only in the root-only Settings database in the volume and published in the provider's own variable in the session env file. The API never returns a key or logs it; a key variable in the deploy env is imported once on first boot and the database wins afterwards, including when the key is deleted. Keys are stored unencrypted in root-only files, so a volume backup contains them.
_Avoid_: api secret, key file

**Model id**:
The exact `provider/model` string a stage runs on, published in `DEV_ENV_MODEL_<STAGE>`. A Slot stores the Provider and Model separately. Canonical definition: `skillbook/GLOSSARY.md`.
_Avoid_: model name, model slug

**Stage**:
One of the six chain positions — `GRILL`, `DEV_FLOW`, `IMPLEMENT_SPEC`, `CODE_REVIEW_LOOP`, `CREATE_PR`, `BABYSIT_PR`. Canonical definition: `skillbook/GLOSSARY.md`.
_Avoid_: pipeline stage, phase

**Chain**:
One development going through the Stages, identified by its worktree and spec number. Canonical definition: `skillbook/GLOSSARY.md`. `dev-flow` is one Stage, not a synonym.
_Avoid_: flow, workflow, devflow

**Slot**:
The set of variables a stage position runs with: agent, provider, model, effort and modes. Each stage has a `primary`, `fallback_1` and `fallback_2` slot; an empty slot is absent.
_Avoid_: config entry, stage assignment

**Primary and Fallback**:
The order in which a stage's slots are meant to be tried: `primary` first, then `fallback_1`, then `fallback_2`.
_Avoid_: first choice, backup

**Agent**:
The program that runs the stage, such as `opencode` or `claude-code`.
_Avoid_: model, harness

**Provider**:
The service that serves the model, such as `opencode-go` or `anthropic`.
_Avoid_: platform, backend

**Favored provider**:
The provider preselected when an agent is chosen without an explicit provider.
_Avoid_: default provider

**Model**:
The model's id at its provider, without the provider in front: `glm-5.3-flash`.
_Avoid_: model name, model slug

**Effort**:
How much the model reasons.
_Avoid_: thinking level, reasoning level

**Mode**:
An extra way of running that is not effort, such as `fast`, `ultrafast` or `ultracode`. A slot can combine several.
_Avoid_: variant, speed flag

**Preset values**:
The agent, provider, model, effort and modes of every Stage and Slot position, as the current Stage received them in its `DEV_ENV_*` variables. The `GET /v1/chains` response calls them `preset`; they come from the Stage's process environment, not the current Settings. The dashboard's Preset name is not part of this.
_Avoid_: dashboard preset, preset name

**Settings**:
Everything the API stores in the root-only SQLite database at `/config/.dev-server/api/settings.db` in the volume: Slots, Provider keys, Warnings, the saved and published revisions, the publish problem, the import state, the hc refresh state, reason and revision, the hc restart revision, and the catalog cache.
_Avoid_: config, dev-env

**Admin token**:
The full-access bearer token of the Settings API: `DEVSERVER_API_TOKEN` in the deploy env when set, otherwise generated on first boot and stored root-only at `/config/.dev-server/api/token`, readable over SSH with `sudo`. REST routes and `POST /mcp` need the admin token or the read token; `GET /mcp` and `DELETE /mcp` answer `405` before authentication. It never appears in the session env file, the logs or an API response, and it is never printed or copied into home files.
_Avoid_: api token, master token

**Read token**:
The limited bearer token of the Settings API: `DEVSERVER_API_READ_TOKEN` in the deploy env when set, otherwise generated on first boot at `/config/.dev-server/api/read-token` (root-only) and mirrored on every start to `/run/dev-server/api-read-token`, readable by the dev user. It is accepted on the REST `GET` routes and the read-only MCP tools; with it the changing REST routes answer `403`, `tools/list` leaves out `update_settings`, and a call to it is refused. It prevents accidents only and is not a security boundary because the dev user has `sudo`; the client registration command may store it in the client's config in the volume, and equal resolved read and admin tokens refuse to start. It never appears in the logs.
_Avoid_: read-only key, reader token

**Warning**:
A note that a saved value could not be checked.
_Avoid_: error, problem

**Stage assignment**:
The older skillbook term for the binding of one stage on one dev-server to a provider, model id, effort and agent; in the settings API this is a Slot. Canonical definition: `skillbook/GLOSSARY.md`.
_Avoid_: preset, allocation

**Session env file**:
The file PAM reads on every session open (`/run/dev-server/env`, root-owned 0600). The entrypoint writes it before sshd and the settings API rewrites it atomically after each settings or key change. It carries every unmanaged injected key the deploy env set, the image-owned values read from the toolchain record (such as `PONYTAIL_SKILL_PATH`) on every write, and the variables published from Settings. It lives outside the volume and dies with the container.
_Avoid_: env drop-in, environment file

**PONYTAIL_SKILL_PATH**:
The absolute path to the image-owned ponytail `SKILL.md` under `/opt/ponytail`. The login profile exports it (the same mechanism as `PLAYWRIGHT_BROWSERS_PATH`), and the session env file also carries the image-owned value from the toolchain record, so SSH sessions, the hc core and agents started by hc inherit it. The software-factory chain reads it; ponytail is not linked into agent skill directories and is not a Skill command.
_Avoid_: ponytail env var, chain skill path

**Seed**:
Importing the real state of an existing dev-server (home directories plus CLI credentials) into the volume of a new one.
_Avoid_: migrate, clone, copy

**Initial state**:
What the image bakes in (toolchain, skill packs, browser stack, sshd config), resolved as latest-within-major at build time and recorded in `/etc/dev-server-toolchain`. Disposable and rebuildable; each build may carry newer minor/patch versions than the last.
_Avoid_: baked state, image state, pinned state

**Recoverable state**:
Everything that lives in the volume (`/config` = the user's home): repos, worktrees, agent sessions, CLI auth, user config, Settings and provider keys. Survives container recreation.
_Avoid_: persistent state, data

**Path mirror**:
A symlink mapping a foreign absolute home path onto `/config` so recovered state that references its old host keeps resolving. Applied at boot from `DEVSERVER_PATH_MIRROR` or the volume record, or live by `dev-server-mirror`.
_Avoid_: path symlink, home alias

**Stale host path**:
An absolute path recorded in recoverable state, such as a multiplexer database or git worktree metadata, that references a host this container is not. The update-continuity failure `doctor` warns about; repaired by the path mirror.
_Avoid_: broken path, missing path

**Image gap**:
A missing piece of Initial state discovered at runtime — a system library or tool the image should have baked. Fixed by rebuilding the image; never by installing into the live container as truth (a live install is ephemeral trial only), which evaporates on recreation.
_Avoid_: runtime dependency, missing package

**Install channel**:
The delivery mechanism for one tool (npm global, native curl installer, brew, apt). Deploy and that tool's own updater use the same channel.
_Avoid_: installer, install method

**Install target**:
The directory and binary path an agent resolves to. Deploy and that agent's own updater point at the same target. A second copy on PATH is drift.
_Avoid_: install path, binary location

**Orchestration**:
The ephemeral role a session, an agent, or a model fills while it carries the work. It is not a product and it does not own the terminals.
_Avoid_: orchestrator, tool

**Multiplexer**:
An in-container server of terminals and processes. kepler-server, hc, and Rex are Multiplexers.
_Avoid_: occupant, orchestrator, server

**Kepler**:
GitKraken's agentic development environment. The desktop app that directs coding agents. Their docs introduce it as Kepler by GitKraken and also describe it as Kepler ADE.
_Avoid_: Kepler-for-dev-server, GitKraken Desktop

**kepler-server**:
The Multiplexer Kepler installs on a remote machine. Their docs call it the Kepler server. It lives at `~/.kepler-server`.
_Avoid_: Kepler-for-dev-server, Kepler, orchestrator

**hc**:
The herdr-core Multiplexer. Herdr, the native app, talks to it. Herdr TUI is a separate server and does not share its agents.
_Avoid_: Herdr, Herdr TUI

**Core snapshot**:
The environment the hc core, or kepler-server, captured when that process started. A new terminal inherits it until that process is replaced. The session env file is a different thing.
_Avoid_: live environment, inherited env

**Doctor**:
The image-baked command that reports the runtime state of a live container — agent install targets, kepler-server install, install/update/run/read permissions, npm prefix, managed keys, browser stack, UI tooling, local Postgres, environment `AGENTS.md` delivery, skill commands, injected keys, git tuning, hc on PATH, settings database, inherited-fd refresh lock — printing per-check verdicts: `OK` when the check holds, `MISSING` when the contract is broken, `WARN` for optional or environmental conditions (visible, never a broken contract), `SKIP` for a check that does not apply on this host, `DRIFT` when an image-owned skill link is a copy or points outside the image, and `LEAK` when a deploy-time injected-key value is found in the home. The settings database check reports `OK settings database healthy`, saved and published revisions, and hc refresh `applied` (`OK`), `pending` (`INFO`) or `problem` (`WARN` with the non-secret reason); an unreadable database is `MISSING settings database: <problem>`, and a missing, unreadable or corrupt settings API status file is `MISSING settings database: settings API status unreadable at <path>`. A failed session env publish or status-file write is not a database failure: the check still reports `OK settings database healthy` with the revisions and persisted hc refresh state, then `MISSING session env publish: <problem>` (non-zero). Its home `LEAK` sweep skips the settings database files for the managed provider-key values expected there while scanning those files for every unmanaged injected-key value. It serves the operator, not the other way around: versions are reported, not gated. It runs the same payload the deploy verification pipes over SSH.
_Avoid_: self-check, health check, version gate

**Environment AGENTS.md**:
The short, always-loaded environment contract the image publishes at `/config/AGENTS.md` (the volume root). A boot creates it as a link to the image source, refreshes the image's own link, and leaves a user file untouched; the detailed `dev-server-environment` skill carries the playbook.
_Avoid_: system prompt, environment doc, AGENTS copy

**Local Postgres**:
The PostgreSQL server baked into the image whose cluster and data live in the volume (`/config/.dev-server/postgres`). The cluster is initialized on first boot and stays stopped until a project or agent starts it with `pg_ctl`; it listens on the standard port 5432 only. Its binaries are Initial state, its data Recoverable state.
_Avoid_: dev database, container database, local db

**Skill command**:
The OpenCode command generated from an eligible baked skill (`/<skill-name>`) so the agent's ACP command list — and therefore Kepler's skill suggestions — can see it. A skill is eligible when its description is non-empty and its id is command-shaped (`^[a-z0-9][a-z0-9._-]*$`, case-insensitive); an ineligible skill gets no command, and the build warning names it and the reason. The name is image-owned; the template loads the skill by name with the `skill` tool.
_Avoid_: slash skill, fake command, skill alias

**Backing store**:
The host-side Docker storage area the daemon writes images, layers and build cache to — read from `DockerRootDir`, never hardcoded. On a NAS it can be a fixed-size loop image, on a VPS the root filesystem.
_Avoid_: docker.img, docker storage, disk

**Prune**:
Reclaiming unreferenced build cache and the older previous-image generation. When a deploy proceeds past its last pre-recreate check and sets `<image>-prev`, the older generation is removed only when no tag points to its id, so another instance's tag on the same image id survives; a failed build or refused recreate removes nothing. Daemon-wide builder cache pruning is reserved for the explicit `--prune-all` option and is never a destructive clean of a shared host.
_Avoid_: cleanup, garbage-collect

**Previous image**:
The last good image to go back to, kept under `<image>-prev`, where `<image>` is `DEVSERVER_IMAGE` (or `dev-server:<user>`). Before a build the running image is held under `<image>-prev-hold`; an existing hold from an earlier failed attempt is kept, so the failed attempt's image never becomes `<image>-prev`. After the last pre-recreate check and right before `docker rm`, `deploy.sh` sets `<image>-prev` to the held image and verifies it, even when the rebuild has the same image id; if it cannot set or verify it, it stops before touching the container. Setting `<image>-prev` removes the older generation only when no tag points to its id, so another instance's tag survives. A failed build or refused recreate leaves `<image>-prev` and the container unchanged, while a failed upgrade after the recreate leaves `<image>-prev` naming the image that was running before the attempt. A successful deploy (`deploy.sh` exit 0 run on its own, or `upgrade-instance.sh` exit 0) drops the hold tag, so at most two generations of this image stay tagged; a hold tag that cannot be dropped fails with its reason (exit 20 from `upgrade-instance.sh`). State lives only in Docker tags.
_Avoid_: rollback copy, image backup

**Quiescence gate**:
The pre-deploy check that no agent session is active and no work under `/config` is unpushed or uncommitted. It classifies each reason: `gate[work]` (unpushed/uncommitted work, which survives a recreate) is waivable with `--force`; `gate[live]` (an active login session or agent process, which a recreate kills irrecoverably) is not, and requires `DEVSERVER_KILL_SESSIONS=<container-name>` on the owner's explicit order. A gate that cannot evaluate blocks.
_Avoid_: idle check, readiness probe

**Upgrade plan**:
The snapshot's machine-readable summary printed as the last output line `plan: <compact JSON>` (after the `plan: ` prefix): a format version, the container, `stops`, `comes_back`, `cannot_come_back` (reasons and `approvable`), `unknown`, `busy` and `busy_reasons`. Every stopped item is in exactly one of comes back, cannot come back or unknown; items carry kind, stable id, agent, name and folder, never prompts, environment values, tokens, run time, process ids or backup paths. `--dry-run`, `SNAPSHOT_ONLY=1` and a real upgrade after its wait print it; with `--approved-plan`, the last line in the output is the plan in effect.
_Avoid_: dry-run report, plan file

**Approved plan**:
The plan JSON passed to `upgrade-instance.sh --approved-plan`, compared one to one with each fresh plan by kind and stable id (never name or folder): a new or moved `cannot_come_back` item, an item without a stable id (`approvable: false`), anything under `unknown`, or a new handoff path stops with exit 13 and leaves the container untouched; an approved handoff matches by kind and exact path even if its content changed. It is the ack for the unrevivable items it lists, so `DEVSERVER_ACK_UNREVIVABLE` is ignored everywhere with the flag; items under `cannot_come_back` in both the approved and final plans are approved losses excluded from N/N and Kepler `revived N/M` and printed on `approved losses: ...`. A refused plan file exits 2 before the wait, snapshot or build.
_Avoid_: plan file, ack file

**Upgrade snapshot**:
The record `upgrade-instance.sh` (or `deploy.sh --snapshot`) writes outside the volume before a recreate: every hc terminal, bare agent process, and Kepler session with a process, with its cwd, argv, name, and labels (`agents.json`, the Kepler CSV, `app.db`, the `hc get` bodies, and the layout document as `herdr-layout.json` when it can be read). `deploy.sh` refuses to recreate a container with labeled terminals or live agents without a fresh one. A dry run builds it in a private temporary directory and leaves nothing behind; `SNAPSHOT_ONLY=1` keeps the backup directory.
_Avoid_: inventory

**Unrevivable item**:
A snapshot entry or file the revive cannot bring back on its own: a print job, a live chain stage (`bash <...>/skillbook-chain-*/launch.sh`), a missing cwd, a `/tmp` handoff or argv path, a bare agent process, an agent row whose prompt cannot be told apart from its options, or a row without an id that would use `--continue` beside another row of the same agent in the same cwd. Each one blocks the recreate until the operator types `DEVSERVER_ACK_UNREVIVABLE=<container-name>` or an approved plan lists it with a stable id; an item with no stable id is `approvable: false` and can never be approved. A live chain stage is never revived even after the ack, and N/N does not require it back.
_Avoid_: orphan

**Same-session identity rule**:
The rule for matching a snapshot row to a live terminal: same folder and same program — the resume id when the row has one, else the snapshot argv or the argv the revive launches (exact snapshot argv before the launched form). A row with its own name also requires that live name, and then `herdr.tab` and `herdr.space` are not part of the identity because hc names are unique among live terminals; an unnamed row without a resume id keeps the Herdr label match (`herdr.space`, `herdr.tab`, only the keys the row carries). A name alone never proves a session, and one live terminal backs at most one row. The revive, final N/N, approved-plan count, layout address map, watcher and manual revive share this rule (ADR-0021 addendum 2026-12-30 §2).
_Avoid_: name match, same-session match

**Revive**:
Bringing the upgrade snapshot's entries back after a recreate: revivable hc terminals relaunch with `hc run` and their labels at launch, a live chain stage is never relaunched (it is unrevivable), a live terminal that already runs the entry is not relaunched and gets each of the entry's labels it does not already carry, and Kepler sessions reconnect. An entry's `herdr.tab` can come from the layout document, and its `herdr.space` from the layout document or another terminal in the same folder; they then replace the ones the boot-time watcher gave the terminal.
_Avoid_: respawn

**N/N**:
The count check after a revive: every snapshot entry that should come back (N before) is matched by its own live terminal (N after). A live chain stage is not required back. Each live terminal backs one entry. A mismatch exits 40 from `upgrade-instance.sh` and 51 from `deploy.sh`. The kepler-server revive must print `revived N/M` with N equal to M; a missing verdict or any shortfall exits 40 from `upgrade-instance.sh`. With an approved plan, items under `cannot_come_back` in both the approved plan and the final snapshot are excluded one to one by kind and stable id and printed on `approved losses: ...`; anything under `comes back` in the final snapshot that is missing still exits 40.
_Avoid_: parity check

**Repo space**:
The Herdr space of a repo's main checkout: a terminal there labeled with `herdr.space`. An `hc attach` terminal does not count, even with that label. Herdr nests a worktree's space under it only when it exists on the same machine, so the revive creates one before it launches the worktree's terminals.
_Avoid_: parent space

**Layout document**:
The Herdr app's layout as the hc core stores it: the core document `herdr-app`, which lists spaces, their tabs, and each tab's panes. A pane names its terminal by address. The upgrade snapshot saves it as `herdr-layout.json`, and the revive and the boot-time watcher rewrite it so each pane follows its terminal to its new address.
_Avoid_: app state, mirror
