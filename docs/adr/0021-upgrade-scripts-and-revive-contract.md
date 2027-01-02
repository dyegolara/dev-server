# ADR-0021: Upgrade scripts in-repo and the revive contract

## Status

Accepted (2026-12-17).

## Context

The operator `upgrade-instance.sh` and `revive-sessions.sh` lived outside this repository and only snapshot kepler-server rows. The 1.15.0 fleet rollout left every hc terminal agent dead while the script printed zero live sessions. The quiescence gate in `deploy.sh` already sees agent processes, but nothing downstream counted hc agents or revived them. Herdr expects `herdr.space` and `herdr.tab` at `hc run` time so worktrees nest under repo spaces.

## Decision

1. **Scripts live in `scripts/`.** `scripts/upgrade-instance.sh` and `scripts/revive-sessions.sh` keep the same CLI as the former operator copies. Shared logic is in `scripts/lib/agent-upgrade.sh` with Python helpers for snapshot JSON.

2. **Snapshot counts every agent.** Before recreate, the script stores hc terminals, bare agent processes, chain-stage shell processes, and Kepler rows with a process. `docker top` also reads the parent pid, and only the process that is the session is absorbed instead of kept as an `other` row: under a resume wrapper terminal, the topmost agent process below it when its agent and resume id are the wrapper's; under a Kepler session's process, that process if it is an agent, else the topmost agent process below it. Under a direct agent terminal the foreground process is the session itself, as today. An agent below a plain shell terminal, under a chain `launch.sh`, nested below another agent, with no such ancestor, or with unknown ancestry stays an `other` row. A live chain-stage shell outside hc is kept as an `other` shell row so the unrevivable report names it; an hc terminal already represents its own stage. hc wins over a Kepler session only when the hc row is an agent row and the Kepler process is that row's own process or its absorbed agent: it is the hc row, keeps `kepler_id`, and is left out of the revive session file; a kepler-server started from an hc shell keeps its sessions as Kepler rows that reconnect. A resume wrapper `bash -lc '<agent> --resume <id>; exec bash -l'` for any agent in `AGENTS` is recognised by one shared helper as its inner agent, counts as `hc` (never a shell), keeps its raw argv and relaunches with it. Kepler rows count as `kepler`, never as shells. The printed line names kepler, hc, other, and shell counts. The deploy report applies the same rule.

3. **Unrevivable gate.** Missing cwd, print jobs, live chain stages (`bash <...>/skillbook-chain-*/launch.sh`, found through hc or `docker top`, including `babysit-pr` stages), `/tmp` handoffs, argv `/tmp` paths, bare agents, an agent row whose prompt cannot be told apart from its options, and a row without an id that would use `--continue` beside another row of the same agent in the same cwd block deploy unless `DEVSERVER_ACK_UNREVIVABLE` matches the container name (same typed-name pattern as `DEVSERVER_KILL_SESSIONS`) or an approved plan lists the item with a stable id. With `--approved-plan`, `DEVSERVER_ACK_UNREVIVABLE` is ignored everywhere, including the snapshot guard inside `deploy.sh`.

4. **Revive and N/N.** After `deploy.sh --force` with the kill ack, hc entries relaunch with every label at `hc run` time; print jobs are listed but not restarted, and a live chain stage (`bash <...>/skillbook-chain-*/launch.sh`, an hc terminal or only found through `docker top`, including a `babysit-pr` stage) is listed and acked but never revived: the revive does not select it or launch it and gives it no snapshot-form fallback, both N/N checks and the layout address map leave it out, and its layout pane is removed. Every other hc terminal is an hc entry, whatever program it runs. It relaunches with the argv `launch_argv` builds (below), and with `--name` only when the terminal had its own name (hc names are unique among live terminals). A failed `hc run` is reported on that entry's missing line with `hc run failed: <hc's error>`. An `hc run` that exits 0 without a parseable address in its output is not recorded as launched; a revive error with reason `hc run exited 0 without a parseable address` is written to `revive-errors.jsonl`, and the `MISSING:` line prints that reason. The revive passes each argument to `hc run` as recorded, newlines included. When the launch argv cannot be built, the row is not launched and its reason is `argv builder <subcommand> failed (exit <code>): <stderr>`, or `launch argv builder produced no argv`. After launching a batch of rows, the revive waits one settle window (`UPGRADE_HC_SETTLE_SEC`, default 3 s) and checks each launched terminal by the address `hc run` returned against the live list (`hc ls` omits finished terminals); a batch that launched nothing does not wait, and repo-space rows settle before worktree terminals launch. One shared helper in `scripts/lib/upgrade_hc_shared.py` gives the launched argv to the revive, the watcher's `hc run` and the watcher's typed command: `launch_argv` for the argv and `launch_argv_plan` for the argv plus whether a prompt was dropped and whether `--continue` is used (the watcher's typed command calls `launch_argv_plan`). The launch form of an agent row never contains its prompt: known option tables from each CLI's `--help` for `claude`, `grok` and `opencode` tell an option's value from the prompt (value options, `--opt=value`, optional and variadic values, `--`); positional prompt words and prompt options (`opencode --prompt`/`-p`) are dropped; every other option and its order and the resume/session id stay. Print jobs (`claude -p`/`--print`, `grok -p`/`--single`/`--prompt-file`/`--prompt-json`, `pi -p`/`--print`, `opencode run`, including global options before `run`) keep their argv unchanged for matching and record and never get `--continue`; print-job detection for `claude`, `grok` and `pi` uses the same known option tables and `--` token walk as `launch_argv`, so a print flag after `--` or as an option value is not a print job, while `opencode run` keeps its global-option handling, and the `pi --help` option table is used only for print-job classification, not for launch parsing; neither the upgrade revive nor the watcher relaunches them, and the watcher's typed command refuses a print-job row with a stated reason and exits non-zero without typing. A live print-job terminal still matches or rebinds its row. Without a resume/session id, a `claude`, `grok` or `opencode` TUI row gets `--continue` after the program name. A row whose prompt cannot be told apart with certainty (an unknown option, or an agent with no table that has arguments) and a row without an id that would use `--continue` beside another row of the same agent in the same cwd are not launched: they are unrevivable before the recreate and missing afterwards. The watcher's typed command is shell-quoted and never typed into a live wrapper terminal. When that launch is not live after the settle window, its argv differs from the snapshot argv, and the row did not carry a prompt, the revive relaunches the row once with the snapshot argv unchanged and the same name, cwd, and labels, then settles that second launch too. A row whose launched argv already matches the snapshot argv has no fallback, and a row that carried a prompt has no snapshot-form fallback. Every hc call except the `hc run --help` probe (see `UPGRADE_HC_OUTLIVE_FLAG` below) stays behind the core-running gate: when the core is down the revive cannot tell and does not report a row as exited. When the core is up but the live list cannot be read after the settle window, the revive cannot tell either: it launches no fallback for that batch, and each launched row gets the reason `live-list refresh failed: <cause>`. A terminal can end between `hc ls` and its `hc get`. When `hc get` fails in the settle read or in a read of the attach phase, the revive reads `hc ls` again: an address that is no longer listed has ended and is left out of the live list, and the read continues. If the address is still listed, or the second `hc ls` fails, the live list cannot be read. The revive launches without `--rm`, so `hc get` can also answer for a terminal that finished after `hc ls` listed it. In the settle read or in a read of the attach phase, an address whose `hc get` body has `state` `finished` is left out of the live list without a second `hc ls`, and a body without `state` is live. The snapshot, the deploy gate, and the Herdr post-check do not read again: there a failed `hc get` always fails the read, and a finished body still counts as live. A launched row that is not live with no fallback left, including a fallback launch that exits, is written to `revive-errors.jsonl` with reason `exited right after relaunch`, and the `MISSING:` line prints that reason rather than `hc run failed:`. An `hc attach` row launches only after every other row has launched and settled, including the snapshot-form fallbacks; its target address is rewritten to the live address of the snapshot entry it named by the same one-to-one old-to-new matching that N/N uses, keeping the row's name, cwd, labels, and other attach flags. A target counts as revived when its live terminal shows either argv the match accepts, so an attach whose target came back in the `--continue` form is launched at that target's new address. A terminal-name target stays as written and a `machine/` target stays as written, but a local name target must have been revived; an attach row that points at another attach row launches after it. If the target was not revived, the attach is not launched and a revive error `target <target> was not revived` is written so the `MISSING:` line says why. An `hc attach` row with an option the revive does not know is not launched either, and its reason names the option. If the live list cannot be read before the first attach launch while the core is up, no attach launches, and each attach row that could have launched gets the `live-list refresh failed` reason. If it cannot be read after an attach launch, the revive tries again before the next row: a row whose target already has a live address still launches, and a row whose target launched since the last readable list is not launched and gets the same reason. N/N accepts a live `hc attach <new address>` for the row and rejects `hc attach <old address>` when that address now belongs to another terminal; the deploy guard's post-recreate N/N runs the same check. The deploy guard never reports an unlabeled shell missing, though it still matches it. Matching is one to one: each live terminal backs at most one snapshot row, in the revive and in both N/N checks. Attach rows are matched after every other row, in target order, at the rewritten target address. The other rows claim live terminals in this order: a row with a resume id first, then the Herdr label count the row carries (`MATCH_LABELS`: `herdr.space` and `herdr.tab`, so none < one < both), then a row whose launch argv equals its snapshot argv over a row the revive relaunches in another form; exact snapshot argv only breaks a tie between rows with the same resume-id status and Herdr label count. A row with a resume id matches a live terminal carrying that id in the same cwd and, in both N/N checks, with the same Herdr labels; the revive matches a resume-id row in its cwd without the label check, then adds its saved labels. The hc resume watcher matches a row with a `session_id` like the revive, by cwd, agent and session id with no label check. A resume wrapper row and a direct `--resume` row with the same id match each other in the revive, both N/N checks and the watcher; the watcher records a wrapper terminal as its agent with the session id, never types into a live wrapper terminal, and still reads a legacy `agent: shell` row carrying the wrapper argv. A row without one matches a live terminal in the same cwd, with the same Herdr labels, whose argv equals the snapshot argv or the argv the revive launches for that row, and nothing looser. The label match compares only the `MATCH_LABELS` keys the row carries, so a legacy row with no labels to compare (missing `labels` or `{}`) still matches a live terminal in its cwd, in the watcher and in the revive. The two differ for a `claude`, `grok` or `opencode` TUI row launched with `--continue` (the launch form drops its prompt). A row takes a terminal with its exact snapshot argv before one in the launched form. The regression pair for this claim order gives the plain row both Herdr labels (`herdr.space`, `herdr.tab`) and the `--continue` row none, with the only live terminal running the `--continue` form and carrying the plain row's labels: the plain row rebinds to it and the `--continue` row drops, in both row orders, in both the watcher (`plan_rows`) and the revive (`match_snapshot_rows`). The run exits non-zero unless every snapshotted agent and shell that should come back (never a live chain stage) is live again and the kepler-server revive prints `revived N/M` with N equal to M; a missing `revived N/M` verdict or any shortfall exits 40. With `--approved-plan`, the items excluded from that expected set are the approved losses matched by kind and stable id under `cannot_come_back` in both the approved and final plans (decision 11); anything under `comes_back` in the final snapshot that is missing still exits 40.

5. **Herdr layout.** Worktree cwds get one `herdr.space` per group and distinct `herdr.tab` ids; repo spaces are created before worktree terminals when needed, and a repo-space shell hc refuses is logged and not counted. An `hc attach` row in a main checkout that carries `herdr.space` is not a repo-space row and does not stand in for the repo space: the repo space created before the worktree terminals uses that row's `herdr.space`, and the attach row still launches last. Post-check scans every dev-server instance on the host, the upgraded one always, each as its own dev user. A fix command for a live terminal kills it before the `hc run`: Herdr places a terminal at launch, and hc refuses a second live terminal with the same name.

6. **`deploy.sh` quiescence semantics are unchanged.** The snapshot rule is a
   refusal to recreate, not a multiplexer stop (ADR-0017).

7. **Large JSON travels through files.** The snapshot, the `hc ls` and `hc get` bodies, and the live terminal map are files or stdin, never environment variables or argv: at about 2 KB a terminal, an instance with about 60 terminals passes the 128 KB limit on one environment string.

8. **kepler-server starts with the Session env file.** When `revive-sessions.sh`
   finds no kepler-server running, it starts it as root inside the container:
   root reads `/run/dev-server/env`, builds the clean session environment from
   `dev_env_hc_refresh_env_cmd` (which drops every `DEVSERVER_*` name), and
   `postgres_exec_as` drops to the dev user and execs the server with home
   `/config`. No wrapper naming the server path or holding the container
   environment stays beside it, and the dev user owns what the start writes
   under the Kepler data directory. The values never travel on the host
   command line or in the revive log. With the session env file absent, the
   server keeps the container variables minus every `DEVSERVER_*` name. An
   already running kepler-server is left alone.

9. **One busy check before the recreate.** `upgrade-instance.sh`
   waits with one busy check over hc agents, chain stages and Kepler sessions,
   with the same `WAIT_MAX` (1800 s), 60 s poll interval and abort exit 10.
   Each busy item names its terminal, session or process and the reason. Hc
   agents are free only when hc reports status `idle` or `done`; `working`,
   `blocked`, `error`, a missing or unknown state, and a live print job are
   busy. A live `bash <...>/skillbook-chain-*/launch.sh`, found through hc or
   through `docker top`, is busy; a `babysit-pr` stage (identified by its
   `title` label or its `chain-<spec>-babysit-pr` name) and its descendants
   are free, while ambiguity stays busy. Kepler sessions with a process are
   free only on `idle`, `unread`, `errored` or `initialized`; `running`,
   `spawning`, a missing state and any other value are busy. A live chain
   stage stays unrevivable and needs the ack after the busy check, including a
   `babysit-pr` stage. No port file or a
   port file with no kepler-server process means no Kepler and is free; a
   running kepler-server that does not answer with a session list is busy. A
   down hc core, a failed `hc ls`/`hc get` (except a terminal that ended in
   between, under `strict-skip-ended`) and a failed `docker top` are busy,
   never zero. On a successful wait the Kepler sessions JSON is preserved for
   the snapshot CSV. On the upgrade path `deploy.sh` repeats the check after
   the snapshot guard as the last step before `docker rm`; a busy result
   leaves the container untouched and exits 10 with `busy, nothing changed`.
   `deploy.sh` run on its own keeps its contract.
   **Dry run and plan.** `--dry-run` and `SNAPSHOT_ONLY=1` run
   the busy check once without waiting, ignore `WAIT_MAX` and never exit 10.
   They build the plan from the readable snapshot parts and the same
   unrevivable report as a real upgrade; one unreadable source (hc core down,
   failed `hc ls`/`hc get`, failed `docker top`, a running kepler-server that
   does not answer with a list) is listed under `unknown` and the readable
   parts stay listed. A dry run writes nothing in the container, its volume
   or images, does not back up `app.db`, and leaves nothing on the host: its
   working files live in a private temporary directory removed on every exit.
   `SNAPSHOT_ONLY=1` keeps its backup directory because the snapshot is its
   purpose. The plan keeps today's text output and adds one last compact line
   `plan: <JSON>` with a format version, the container, `stops`, `comes_back`,
   `cannot_come_back` (reasons, `approvable`), `unknown`, `busy` and
   `busy_reasons`; it carries no prompts, environment values, tokens, process
   ids, run time or backup paths. Stable ids are the resume/session id (or
   Kepler session id), else the hc address plus the terminal's `created_ms`,
   else a handoff file's exact path, and none for an agent process outside hc
   and Kepler without a session id, a stage outside hc, or a terminal without
   `created_ms`; a `/tmp` path in a terminal's argv is a reason on that
   terminal's item, and an in-hc chain stage and its descendants are one item
   with the terminal's id. A Kepler item carries `name: null` in the plan,
   because a Kepler label can be a copy of the first message; the label stays
   in `live-sessions.csv`. While hc or a Kepler server is unreadable, an agent
   process or chain stage from `docker top` that cannot be tied to a session
   that was read is listed under `unknown` with the cause, not under
   `comes_back` or `cannot_come_back`. When anything is under `unknown`,
   `agents.json` and `live-sessions.csv` are not left under their trusted
   names in a backup directory (an earlier copy with the same stamp is
   removed too), so the deploy guard refuses that directory. A busy or
   unreadable instance exits 12 with the plan; in a dry run 11 means only no
   plan (container cannot be inspected or plan cannot be built) and prints no
   `plan:` line. Result order is 11, 12, 41, 30, 0, and the plan line is
   printed before 12, 41, 30 and 0. A real upgrade keeps the busy wait and
   prints no `plan:` line when it exits 10 from the wait; after the wait it
   takes the snapshot and prints the `plan:` line before the unrevivable gate
   and the deploy.

10. **Manual way back restores hc terminals from the snapshot.**
    With a backup directory, `revive-sessions.sh` restores the snapshot's hc
    terminals from `agents.json` with the upgrade revive rules (matching,
    labels, layout) and reconnects Kepler sessions from `live-sessions.csv`;
    with no `agents.json` it still reconnects Kepler, says on stderr that hc
    terminals are not restored, and exits non-zero. After the core is up it
    waits `DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC` (default 45 s) before the first
    live list so the boot-time watcher is not raced; the wait and hc revive are
    skipped when the snapshot has no hc rows to revive. `upgrade-instance.sh`
    sets `REVIVE_SESSIONS_SKIP_HC=1` because the upgrade already waited for
    boot and the hc refresh and revived hc rows itself, so the revive script
    skips the hc path.

11. **Approved plan on a real upgrade.** `upgrade-instance.sh` accepts an optional `--approved-plan <file>` (or `--approved-plan=<file>`): the JSON of a `plan:` line, without the prefix. The flag is refused with exit 2 together with `--dry-run` or `SNAPSHOT_ONLY=1`; it is read once before the wait into a private copy, and a missing, unreadable, empty, malformed, other-format or other-container plan is refused with exit 2 before the wait, snapshot or build, with no fallback to "no plan given". Without the flag, the upgrade works as before, `DEVSERVER_ACK_UNREVIVABLE` included.

    The comparison is against the plan recomputed by this run: stop if a `cannot_come_back` item is not under `cannot_come_back` in the approved plan (including one the approved plan had under `comes_back` or `unknown`), if anything is under `unknown`, if an item has no stable id (`approvable: false`), or if a `/tmp/handoff-*` path is new. Continue for a session that ended since approval and for a new session that comes back. Items match one to one on the same kind and the same stable id, never on name or folder; an approved handoff file matches on kind plus exact path, and its content may change since the approval because the upgrade copies the current file. The approved plan's `busy` flag is ignored, and the dev-server version is not part of the plan or the check. The approved plan is the ack for the items it lists, and only for them: with the flag `DEVSERVER_ACK_UNREVIVABLE` is ignored everywhere, including the snapshot guard inside `deploy.sh`; exit 30 cannot happen with the flag because an unapproved item is a mismatch.

    A mismatch exits 13. The container is untouched, including no runtime limits, each stopping item and its reason are printed, and the fresh `plan:` line is the last line of the output so it can be approved next. `deploy.sh` has its own internal result for a refused approved plan (52), because `upgrade-instance.sh` maps every deploy failure other than 10 and 51 to 20; `<image>-prev` is left unchanged for a refused recreate.

    Order with an approved plan: (1) validate the plan (2); (2) busy wait (10), snapshot, print the plan line, compare (13); (3) `deploy.sh` gate and image build; (4) one busy check with no second wait (10, `busy, nothing changed`); (5) new snapshot, recomputed plan, print the plan line, compare (13); (6) copy the new snapshot's `/tmp` files into the volume (never before this point, so a mismatch in step 2 or 5 leaves no copies there); (7) the snapshot guard on the new snapshot, the last busy look (10), and removal. The new snapshot replaces the first one everywhere: guard, recreate, revive, N/N, layout and Kepler reconnect. The last `plan:` line in the output is the one in effect, and the step 5 plan line reaches the output of `upgrade-instance.sh`, not only `deploy.log`. A failed `/tmp` copy, including a handoff file gone by then, stops before removal with the path and error printed and exits 11 with the container untouched and no runtime limits; copies already made may stay in the volume, and a `/tmp` path from a terminal's argv still skips a missing file and fails on a failed copy. A part that fails to read after the busy check passed is under `unknown` and gives 13; when no plan can be built at all the result is 11 with no `plan:` line. The guard's other refusals stay 20.

    With an approved plan, final N/N and the Kepler `revived N/M` result count an item as missing unless it is under `cannot_come_back` in both the approved plan and the final snapshot (step 5), matched one to one by kind and stable id. Those exact items are taken out of the expected set; no number is subtracted from a total, and the Kepler count uses the session ids and not only its two numbers. The remaining expected items match live terminals first, so an approved item never takes another one's terminal. Anything the final snapshot lists under `comes_back` that is not back exits 40, even if the approved plan had it under `cannot_come_back`; the expected set starts from every session in the final snapshot, print jobs included, and the general ack does not change it. The excluded losses print on their own `approved losses: ...` line with kind, id, agent, name and folder and no prompts, with 0 and with 40, and the line is left out when there are none; a copied handoff file is not a loss, and a loss not approved still exits non-zero. Without the flag, the count stays as before; if the plan files cannot be read, the result is 40 with no approved losses.

## Exit codes (`upgrade-instance.sh`)

`--dry-run` and `--approved-plan <file>` (also `--approved-plan=<file>`) are accepted in any position; any other flag exits 2. `--approved-plan` needs a non-empty file, cannot be used with `--dry-run` or `SNAPSHOT_ONLY=1`, and a plan file that is missing, unreadable, empty, malformed, has another format version or names another container is refused with 2 before the wait, snapshot or build.

| Code | Meaning |
| --- | --- |
| 2 | Unknown flag or argument error; missing or empty `--approved-plan` value; `--approved-plan` with `--dry-run` or `SNAPSHOT_ONLY=1`; refused approved plan (missing, unreadable, empty, malformed, wrong format version or other container), before the wait, snapshot or build |
| 10 | Real upgrade wait abort: hc agents, chain stages or Kepler sessions still busy after the bounded wait, the pre-recreate or approved-plan second busy check found them busy, or an unexpired upgrade hold belongs to another run (`another upgrade holds it`, `busy, nothing changed`); a dry run or `SNAPSHOT_ONLY=1` never waits and never exits 10 |
| 11 | Snapshot step failed (unreadable sessions body, snapshot build crash, empty or invalid `agents.json`, unrevivable report error), a second snapshot or plan failed, or copying `/tmp` files after the approved plan's build failed (including a handoff gone by then); in a dry run, the container cannot be inspected or the plan cannot be built (no `plan:` line); stops before the container is touched |
| 12 | Plan ready, instance busy now: hc agents, chain stages or Kepler sessions busy, or unreadable state (hc core down, failed `hc ls`/`hc get`, failed `docker top`, a running kepler-server that does not answer with a list); the plan line is printed and lists `busy` and `unknown` |
| 13 | Approved-plan mismatch: a fresh plan has a `cannot_come_back` item not in the approved plan, an item without a stable id, an `unknown` part, or a new `/tmp/handoff-*` path; each stop and its reason are printed, the fresh `plan:` line is last, and the container is untouched (no runtime limits) |
| 20 | `deploy.sh` failed with any exit other than 10, 51, 52, 53 or 54, or the final previous-image promotion/hold drop failed after a successful upgrade; runtime limits are still re-applied when the container exists |
| 30 | Unrevivable items and no ack; cannot happen with `--approved-plan`, where the approved plan is the ack for its listed items and an unapproved item is a 13 mismatch |
| 40 | Revive or kepler-server N/N mismatch, including a kepler-server revive that prints no `revived N/M` verdict or a shortfall; with an approved plan only items under `cannot_come_back` in both the approved and final plans are excluded and listed on `approved losses: ...`, a final `comes_back` item that is missing still exits 40, and unreadable plan files exit 40 with no approved losses |
| 41 | Herdr layout or snapshot label check failed on the upgraded instance, or the hc refresh was still not `applied` at the final check (the state and reason are named) |

`deploy.sh` snapshot gate uses 50 (refuse recreate, including when the hc listing, `hc get`, or `docker top` fails or does not parse), 51 (post-recreate N/N mismatch), 52 (approved-plan comparison mismatch), 53 (second snapshot or plan failed) and 54 (failed `/tmp` copy). `upgrade-instance.sh` maps 52 to 13 and 53 or 54 to 11, without runtime limits or a recreate.

`upgrade-instance.sh` reads a `deploy.sh` exit of 51 as "recreated, watcher incomplete", not as a failed deploy. The watcher never restores unlabeled shells, Kepler rows, acked print jobs, or acked bare agents, so after a 51 the script runs its own revive and Kepler reconnect, its own N/N, and the runtime limits, and exits with its own verdict: 0 on N/N, 40 or 41 otherwise.

## Consequences

- Operators run the upgrade from the repo root on the host; backups default under `/opt/dev-servers/<container>-preupgrade-<stamp>/` (`UPGRADE_BACKUP_BASE` overridable).
- Tests use fake `docker`, `hc`, and shadowed `sudo`; Docker integration tests use only `devserver-upgrade-test-*` containers: a `docker` shim first on the test's PATH lists only the throwaways in `docker ps` and refuses any `exec`, `inspect`, `cp`, `top`, `update`, or `rm` aimed at another container, so the post-check never reads a production instance. The Docker integration test never builds or tags production instances: its deploy step is `scripts/deploy-from-inspect.sh`, which recreates the container from its own `docker inspect` between the snapshot guard and post-recreate N/N check `deploy.sh` runs; its kept-image check commits throwaway `devserver-upgrade-test-*` images from its throwaway container and tags only those. It sets `UPGRADE_SKIP_RUNTIME_LIMITS=1` so the throwaway gets no `sudo docker update` or `systemctl set-property`.
- No variable skips a check: the busy check, the snapshot, the unrevivable gate, the N/N, and the Herdr post-check (in `--dry-run` too) always run. `--approved-plan` adds the plan comparison and never skips a check. A dry run or `SNAPSHOT_ONLY=1` runs the busy check once without waiting and builds the plan; a dry run leaves no host working files and only `SNAPSHOT_ONLY=1` keeps its backup directory. The variables tests set change where the scripts look or what they call: `UPGRADE_BACKUP_BASE` (backup root), `UPGRADE_INSTANCES_BASE` (the compose and env files the instance list reads besides `docker ps`), `UPGRADE_HOST_PROC` (the host `/proc` root for container pid and cwd reads), `UPGRADE_NO_SUDO=1` (call `docker` without `sudo`; `deploy.sh`'s guard sets it too), `UPGRADE_DEPLOY_CMD` (the deploy step), `UPGRADE_REVIVE_SESSIONS_SCRIPT` (the Kepler reconnect), `UPGRADE_HC_OUTLIVE_FLAG` (whether `hc run` takes `--outlive-parent`, instead of asking `hc run --help`), `UPGRADE_HC_SETTLE_SEC` (seconds the revive waits before checking a launch batch's terminals are still live, default 3), `UPGRADE_STAMP` (the backup stamp), `UPGRADE_HOLD_TTL` (seconds a new hold stays valid, default 1800), and `DEVSERVER_UPGRADE_SECOND_LOOK=1` (set only by `upgrade-instance.sh` so `deploy.sh` repeats the busy check right before `docker rm` and runs the upgrade path; `deploy.sh` run on its own keeps its contract). `UPGRADE_SKIP_RUNTIME_LIMITS=1` skips the two runtime-limit calls and the run prints that it did. `WAIT_MAX` bounds the busy wait on a real upgrade before the snapshot (default 1800 s); dry runs ignore it.

## Addendum (2026-12-21): the revive keeps the Herdr layout document

The Herdr app keeps its layout in the hc core as the document `herdr-app` (`doc.get` and `doc.set` over `hc connect`). The document lists spaces, tabs, and panes, and each pane names its terminal by address. The core stores it in the volume, so it survives the recreate. The revive gives every revived terminal a new address (a live chain stage is never revived), and hc reuses freed addresses for other terminals. Before this addendum nothing rewrote the document. When the app reconnected, a pane showed whatever terminal now held its old address, and the space took that terminal's name.

1. **The snapshot saves the document.** `upgrade_collect_snapshot` reads the document as the dev user and writes the raw result (`value` and `version`) to `$BK/herdr-layout.json`. A null value (the app never connected) is a valid result, saved with no warning, and the revive then leaves the layout alone. A failed read (for example, a stopped core) is a snapshot warning, not a failure: the run logs `snapshot warning: herdr layout not saved: <cause>` (`deploy: snapshot warning:` from `deploy.sh --snapshot`) and goes on.

2. **The revive rewrites the document from the snapshot copy.** After every revivable hc row is relaunched and the N/N check has run, `upgrade-instance.sh` builds the map from snapshot address to live address with the matching the N/N verifier uses; chain-stage rows are not in the map. It applies the map to the saved copy, never to the live document, whose panes may already point at reused addresses. A pane whose terminal was not revived is removed. A split left with one child collapses, a tab left empty is removed, and a space left with no tab is removed. Every other id, name, folder, and size is kept. The result is compared with the document the core holds right before the write, and `doc.set` is skipped only when the two are equal. The saved copy is not enough: the boot-time watcher can tick between the recreate and the revive, and rewrite the core's document without the panes it has not brought back yet.

3. **One retry on conflict.** The write is a `doc.set` at the version a `doc.get` returns just before it, the same read the comparison uses. On a `conflict` the revive re-reads, compares again, and retries once. A failed read, a second conflict, or any other write error prints `revive error: herdr layout not rewritten: <cause>` and skips the post-check, because the core still holds the old document.

4. **Post-check.** Every pane of the resulting document, written or already in the core, must point at a live terminal whose `herdr.space` equals the pane's space id. Each mismatch prints `revive error: herdr layout pane <pane> at <address>: space <id>, terminal herdr.space <id>` after the missing lines. These lines do not change the N/N verdict or the exit code.

5. **Tab labels follow the document, one space per folder.** A row the snapshot recorded without `herdr.tab` takes the id of the document tab that held its pane. A row recorded without `herdr.space` takes its folder's space, because two relaunched terminals of one worktree in two spaces fail the post-check: the space the snapshot had for a row in that folder, else the space of a document tab that held a pane of the folder, when the snapshot recorded that pane's row without `herdr.tab`, else the space a matched live terminal there already has. When the snapshot already had the folder in two spaces, the row takes its pane's space if it is one of them and the snapshot recorded it without `herdr.tab`. The document-tab fallback only considers panes of rows the snapshot recorded without `herdr.tab`. This holds for a row the upgrade launches and for a row it matches to a terminal the boot-time watcher relaunched first. For the matched row, the existing relabel step writes the labels with `hc label`, over the ids the watcher minted. A label the snapshot did have is never replaced. A row takes no tab from the document when the snapshot had its `herdr.tab`, when its space differs from that tab's space, or when the document has no pane for it; in the second case the pane stays in its document space and point 4 reports it. A launched row still without `herdr.tab` gets a minted tab id; a matched one keeps the tab it has. Minted ids now have the app's form: `tb` or `sp` followed by 32 hex digits.

6. **The boot-time watcher remaps panes the same way.** Point 5 does not apply to it: it takes no tab id from the document. This is a known limit after a plain container restart, where no upgrade runs to apply point 5. The hc resume watcher (ADR-0019) reads the document before a tick's first relaunch, but only when a row moves. After its rebinds and launches it rewrites the document with the same remap and retry. Unlike the revive, it writes nothing when the remap changes nothing in the copy it read on this tick, so it does not undo an edit the app made during the tick. Terminals live before the tick keep their address. A row left unresolved on the tick (in flight, or launched with no address printed) keeps its pane on its old address, unless the tick handed that address to another terminal or it is live as another terminal; then that pane goes. It logs `hc-resume-watcher: herdr layout rewritten to live addresses (version <n>)` or `hc-resume-watcher: herdr layout not rewritten: <cause>`. A failed read or write does not stop the watcher.

## Addendum (2026-12-28): container/host seam rule

The rule: what runs inside the container stops reading ambient test-seam
environment variables. Later changes convert those modules to standalone-CLI
flags and sourced-library named-builder arguments; host-side script
environment seams stay the documented contract, including host upgrade
scripts' seam forwarding (`HC_RESUME_CORE_RUNNING`,
`HC_RESUME_REFRESH_LOCK_LIB`) and the `UPGRADE_*` host-side seams.

## Addendum (2026-12-30): one relaunch, the upgrade hold and the record

After the recreate two programs relaunched the same terminals: the boot-time
hc resume watcher (ADR-0019) and the upgrade revive. The fixed post-recreate
wait was not coordination. This addendum replaces the matching and label
rules in decision 4 where they differ and adds the hold, adoption, label
check, record and refresh rules; the exit-code table gains the meanings noted
above for 10 and 41.

1. **The upgrade hold.** The upgrade writes a hold file into the persistent
   volume at `/config/.dev-server/hc-upgrade-hold`, one line
   `<expiry-epoch> <owner>`, default TTL 1800 s (30 minutes). While a valid,
   unexpired hold exists (any owner), the hc resume watcher stands aside
   (ADR-0019). Only the upgrade path takes a hold: `deploy.sh` on its own, a
   plain container restart and a core restart leave the watcher relaunching.
   The hold is separate from the refresh lock (ADR-0016, ADR-0022): it does
   not block the settings API refresh, and the refresh lock is not a hold.
   On the upgrade path (when `deploy.sh` receives
   `DEVSERVER_UPGRADE_SECOND_LOOK=1`) a valid hold makes the deploy guard's
   post-recreate wait and N/N skip; the upgrade's own N/N stays the verdict.
   A plain `deploy.sh` with a residual valid hold keeps its normal wait and
   N/N.

   The owner is a random id per upgrade run. Before the old container is
   removed, the run may write a fresh hold over an expired, empty,
   invalid-content or missing one, and over a non-regular path only when it
   can be replaced safely, so a build longer than the TTL is covered; a failed
   read of an existing regular file is retried and refused before any change
   (exit 10, `busy, nothing changed`, with the reason logged), because it may
   be another run's valid hold. A failed write of the first hold take is not a
   refusal: `deploy.sh` writes the hold again before removal, so the run keeps
   going. `deploy.sh` writes or renews the hold again after the build and last
   busy check, immediately before `docker rm`, and fails before removal if it
   cannot. After the recreate the first renewal reads the hold the deploy
   wrote and renews it as the run's own instead of taking it again. An
   unexpired hold of another run is never overwritten: the upgrade stops with
   exit 10 (`another upgrade holds it`, `busy, nothing changed`), nothing
   changes, and the hold stays as it was. The owner reaches deploy through
   `DEVSERVER_UPGRADE_HOLD_OWNER` and the remote deploy's positional argument.

   After the recreate a run renews only an unexpired hold of its own.
   Renewal is by progress: before each hc launch and each Kepler reconnect,
   and between revive phases. It is never a heartbeat: a timer that only
   proves the process is alive would let a hung script keep the watcher off
   forever. Each renewal sets expiry to now plus the TTL, so a hung or killed
   script or host loses the hold and the watcher takes over after at most 30
   minutes. A failed renewal write while the hold is still valid and its own
   is logged once per failure streak (`upgrade hold renewal failed:
   <reason>`), clears on the next good renewal, and changes neither the run
   nor its exit code. A failed hold read is attempted three times (0.2 s
   apart) before the hold counts as lost.

   A lost hold is final: missing, expired, empty, unreadable, another owner's
   hold, or reads still failing after the retries. The run never takes it
   back. It launches and writes nothing more to hc or Kepler (no `hc run`,
   `hc label`, record rewrite/rekey, layout write, Kepler start or
   reconnect); every rekey/rewrite/layout and every `hc label` revalidates
   the hold immediately before writing, and the run attempts to release its
   own hold if a later read shows it is still its own, waits with a bound
   (`UPGRADE_HOLD_LOST_WAIT_SEC`, default
   600 s) for the watcher to bring the sessions back (early exit after two
   consecutive clean checks), and then reports the real result of its final
   check: 40, 41 or 0. It logs `upgrade hold lost: <reason>` once. On every
   exit path, failures and signals included, the run removes only a hold
   whose owner is its own. A recreate refused or failed before the old
   container is removed also leaves no hold of its own behind.

2. **Adoption and the same-session identity rule.** The upgrade uses a
   current live list before each launch: one `hc ls --json` plus `hc get`
   only for addresses new since the last read or for the wanted name, so a
   200-row instance costs a constant number of docker calls per launch, not
   one exec per row. A live terminal that is already the same session is
   adopted before launching on every launch path, including fallback
   relaunches and attach launches: counted once, its missing labels
   restored, no revive error and no second terminal. After `hc run` fails
   with `name_taken`, the holder is read: if it is the same session it is
   adopted the same way; otherwise the row stays missing with a reason naming
   the holder and what it runs. The manual `revive-sessions.sh` uses the
   same revive and rule.

   Same session means same folder and same program: the resume id when the
   row has one, else the snapshot argv or the argv the revive launches
   (exact snapshot argv before the launched form, as in decision 4). A row
   with its own name also requires the live terminal name, and then
   `herdr.tab` and `herdr.space` are not part of the identity, because hc
   names are unique among live terminals. An unnamed row without a resume id
   keeps the Herdr label match (`herdr.space`, `herdr.tab`, only the keys the
   row carries). A name alone never proves a session: a live terminal with
   the row's name but a bare shell or another program is a real loss (exit
   40). Matching stays one to one. The revive, final N/N, approved-plan
   count, layout address map, the watcher and the manual revive share this
   rule; decision 4's "same Herdr labels in both N/N checks" for resume-id
   rows no longer applies.

3. **Labels are restored and checked.** Every snapshot label of a restored
   row (`herdr.space`, `herdr.tab`, `where`, `title` and any other) must be
   on its live terminal at the end, adopted rows included, and the layout
   document must point at that terminal. A missing or differing label prints
   `revive error: terminal <addr> ... label <key>=<value> ...` and ends the
   run with exit 41 (layout failure), not 40; a missing session still ends
   40 first. `herdr.seen` is the app's read state: it is restored at launch
   when present in the snapshot but never fails the end check. The label
   check fails closed: a crash or bad input prints one
   `revive error: label check failed: <cause>` line and exits 41. The manual
   revive applies the same check.

4. **The resume record follows the revive.** The record is
   `/config/.dev-server/hc-resume-record.json` (ADR-0019). After the recreate
   and before the first launch, under the valid hold, every record row gets a
   unique address prefixed `preupgrade-` (only `address` changes; a missing
   record stays absent; atomic same-directory replace keeps owner and mode).
   A new core hands out old address numbers again; without the rekey the
   watcher could drop the row or type a resume command into a terminal that
   is not its own, and a run killed halfway would lose sessions. A rekey
   failure logs `resume record not rekeyed: <reason>` and the run continues.

   The record is rewritten only after the revive and the final N/N check,
   from a strict live-list read without errors, using the shared identity
   rule: one row is
   built from each live snapshot hc terminal in the watcher's row shape, so
   rows for terminals not in the snapshot or closed before the upgrade
   disappear and cannot come back on a later watcher tick. A row whose
   session the final N/N reports missing keeps its old row at its rekeyed
   address. On any earlier end (failed deploy, killed run, unreadable live
   list) the record stays as it was (rekeyed after a recreate), because it is
   what the watcher uses to bring sessions back. A rewrite failure logs
   `resume record not rewritten: <reason>` and does not change the exit code.
   A run that lost its hold leaves the record to the watcher. The manual
   revive does not rewrite the record.

5. **The revive waits for the per-container hc refresh.** Before its first
   launch the upgrade waits, with a bound (`UPGRADE_REFRESH_WAIT_SEC`,
   default 90 s), until the settings API reports the hc refresh `applied`
   and ok after the recreated container's refresh has been verified against
   the session env file (ADR-0022 decision 9, ADR-0016). When the bound
   passes it logs `hc refresh not applied after <n>s: state=<state>
   reason=<reason>` and goes on: a session without the variables is better
   than no session. The run still does not end 0 with an unapplied refresh:
   if the final status is not `applied`, it exits 41 naming the problem. A
   core that the refresh wait brings up still gets its revive; the skip line
   is logged only if the core is still down after both waits.

6. **Machine commands after a recreate.** A recreate gives the instance a new
   hc core id, so a host with the old entry in `hc machine` refuses it. On
   every exit after a recreate (success, failure or signal), the run prints
   `hc machine rm <machine-name>` and
   `hc machine add <user>@<host>:<port> --name <machine-name>`, with the
   linux user and `DEVSERVER_PORT` filled when known and placeholders only
   for what it cannot know; it never runs them. A run that did not recreate
   the container prints neither command.

## Addendum (2027-01-02): busy check and claude remote-control relaunch

This addendum replaces the busy-state rules in decision 9 and adds the `claude remote-control` relaunch exception to decision 4.

1. **One busy check over current turns.** `upgrade-instance.sh` waits with one busy check over hc agents, chain stages and Kepler sessions, with the same `WAIT_MAX` (1800 s), 60 s poll interval and abort exit 10. Each busy item names its terminal, session or process and the reason. Busy means a turn is being generated now.

   Hc agents are free when hc reports status `idle` or `done`; `working`, `blocked`, `error`, a missing or unknown state, and a live print job are busy, except that an hc terminal with an empty status is free only when its foreground is a shell; an empty-status terminal with an agent foreground or any other non-shell foreground is busy. A `claude remote-control` terminal is free only when its argv can be relaunched unchanged and none of its child agent processes (such as `claude --print --sdk-url ...` sessions the recreate ends) is using CPU; otherwise it stays busy, including an argv with an unknown option before the subcommand. Its child print sessions are listed in the plan as sessions that stop. A `babysit-pr` stage is never busy, across the `launch.sh` process, its shell parents and its agent child, found through hc or `docker top`, including a Kepler-started stage with no hc babysit terminal; it is recognized by the hc terminal title or name or by an agent argv naming the stage (the launcher's `Run the <stage> skill` prompt at the start of the prompt, or an explicit skill path token), and process ancestry is walked in both directions. A stage prompt that merely mentions another stage does not identify it. A `grill-with-spec` stage is busy only while its hc status state is `working`; waiting on a person is free, and it is recognized the same way as babysit-pr, though a live print job stays busy ahead of that rule. Any other live `bash <...>/skillbook-chain-*/launch.sh` is busy while its agent is under 30 minutes old, uses CPU now (two readings of its CPU counter over a short interval; process state `T` counts as 0%), or has a matching hc terminal that is `working`; an older agent at 0% CPU without a matching working terminal is free, and an unreadable process stays busy. A stage that is actually `working` stays busy at 0% CPU.

   Kepler sessions with a process are free only on `idle`, `unread`, `errored` or `initialized`; `spawning`, a missing state and any other value are busy. A `running` Kepler session is busy only when `lastSentAt` is later than `lastReceivedAt`; when either turn timestamp is missing, a `lastActiveAt` older than 30 minutes is free and a recent one stays busy. A live chain stage stays unrevivable and needs the ack after the busy check, including a `babysit-pr` stage. No port file or a port file with no kepler-server process means no Kepler and is free; a running kepler-server that does not answer with a session list is busy. A down hc core, a failed `hc ls`/`hc get` (except a terminal that ended in between, under `strict-skip-ended`) and a failed `docker top` are busy, never zero. On a successful wait the Kepler sessions JSON is preserved for the snapshot CSV. On the upgrade path `deploy.sh` repeats the check after the snapshot guard as the last step before `docker rm`; a busy result leaves the container untouched and exits 10 with `busy, nothing changed`. `deploy.sh` run on its own keeps its contract.

2. **`claude remote-control` relaunches unchanged.** The `claude remote-control` subcommand is handled before the option table and relaunched with its argv unchanged, with no `--continue`, by the revive and the boot-time watcher; this is the one exception to the no-revive-change rule for programs outside the option tables. Print jobs (`claude -p`/`--print` including `remote-control` as their prompt word) remain print jobs and are not relaunched. A `remote-control` argv that launch planning refuses, including one with an unknown option before the subcommand, stays busy in the busy check.
