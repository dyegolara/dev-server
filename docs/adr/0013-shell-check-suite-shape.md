# The shell check suite runs from one entry point, with host-conditional skips

The repo's executable checks accumulated one change at a time, and their shape
was decided by action: a runner no issue asked for, a skip that narrowed an
existing test, and near-identical helper blocks in the new scripts. Each is
defensible and none was recorded. This ADR records the three so the suite's
shape is a decision a reader can follow instead of drift a future "fix"
removes.

**One entry point.** `scripts/test-all.sh` runs every `scripts/test-*.sh` —
top level, sorted, itself excluded — then `scripts/check-consistency.sh`, and
exits non-zero if any child fails. `make test` is the alias on a host with
make. The suite needs no Docker daemon and no image build, so it runs on a
developer host and inside the image; each check still runs alone. No user
issue asked for the runner; it was added while closing a review, as the one
command that runs the whole suite and the reason a new check joins the next
run without editing a list. It is accepted for that, not kept by accident.
Rejected: per-script invocation as the documented path (no single pass/fail,
and a check added later silently misses the run) and making `make test` the
only entry point (the image has no make — the next paragraph is why that
matters).

**The make-less skip is accepted.** `scripts/test-deploy-lib.sh` guards its
Makefile build and version-guard cases with `command -v make`. Without make it
prints one `SKIP: Makefile build and version-guard cases (make not installed
here)` line; the rest of the deploy checks still run. The skip is deliberate:
the repo's checks must also run inside the image, which ships no make, so
removing the guard would fail the suite in the container the image ships. On
a host with make the cases run unchanged, so the version
guard keeps its full coverage there; the narrowing touches only the host that
cannot run them. The guard itself is still covered in the image through
`deploy.sh`'s copy, which does not need make. Rejected: reverting the skip
(breaks the in-image run), installing make at runtime (a runtime install
evaporates on recreation; the image-gap path is `doctor --report-gap`, not a
live install), and moving the cases to a make-only script (the same coverage
loss with an extra file). This decision needs a durable record; this
paragraph, the test's header and CONTRIBUTING.md's
local-checks note are that record. The rest of the suite uses the same
host-conditional pattern: the lifecycle test skips without PostgreSQL server
binaries, without a free port, or when a server already listens on 5432, that
last case skipping four groups, each naming "host 5432 is occupied" — the
stopped-state port assertion, the temporary-port exclusivity assertion, and
the stopped-cluster and running-cluster Doctor fixture groups; the
command-surface test skips its `opencode` and Kepler probes when they are not
installed; the node-backed tests skip without node or jq; the documentation
link and script check skips without python3; and the update-continuity test
skips its root cases without passwordless sudo. The hc
doctor check skips its docker-build case without a daemon. Each skip
names what is missing. Kepler and `opencode` are the strict cases:
installed but unusable is a failure, not a skip.

**Per-script helpers are the convention.** Each script that reports cases
defines its own `ok`/`bad` helpers inline — plus `skipd` where several cases
can skip — reports `PASS: <what>`, `FAIL: <what>` and `SKIP: <reason>`, and
closes with a count footer whose exit status comes from `fail`. The convention
predates this branch (`test-resolve-toolchain.sh`,
`test-update-continuity.sh`); the scripts added here follow it. It stays per
script instead of becoming a shared library: the block is five lines of
reporting, not logic, and a script that runs alone reads end to end without a
source path to resolve. Rejected: a shared `scripts/lib/test-helpers.sh` (an
indirection and a new failure mode in exchange for five duplicated lines
whose meaning cannot drift) and a test framework dependency (the suite
promises bash and the repo, nothing to install).

**The Local Postgres check shapes split by what they share.** The one-shot
query — `psql`, the host, the port, `postgres`/`postgres`, `-Atqc` — has one
home, `postgres_query` in `docker/postgres.sh` (installed at
`/usr/local/lib/dev-server/postgres.sh` and pinned by the consistency check).
Doctor and the lifecycle test both call it, so the connection shape and
credentials cannot drift between the operator probe and the test, while the
binary, host and port stay the caller's (Doctor's loopback on the fixed 5432;
the test's free port, over loopback for its TCP cases and through the managed
socket dir for the socket case).
Both resolve their library sibling-first through one helper, but their
postures differ: the skill walk hard-fails when its library is missing, while
the postgres section tolerates an absent library for the PATH fallback and
reports the query library as `MISSING` only when a running cluster needs it,
skipping the login and `uuid-ossp` checks instead of blaming the cluster.
Doctor fills `pg_bin` from the library only when empty; the lifecycle test
already drives the same library.

The negative-contract grep stays in each test that asserts it: the lifecycle
test's operator loop over `entrypoint.sh`, `Dockerfile`, `docker-compose.yml`
and `.env.example` (`5454|socat|DEVSERVER_POSTGRES`), and the environment
test's source check over the environment `AGENTS.md`
(`5454|DEVSERVER_POSTGRES`). That is accepted, not drift: the checks cover
different files with different prohibition sets (the `socat` mechanism belongs
to the operator files, not the environment source), so the shared part would
be a one-line `grep -E` while each keeps its own per-file reporting. A
`scripts/lib/` negative-contract library would add a source path and a
consistency pin without removing a drift risk. The rule itself lives in
ADR-0009 and `docs/PITFALLS.md` 25; a new token or a newly governed file is a
two-site edit. Rejected: a shared negative-contract test library (indirection
and a pin for one line) and widening the environment check with `socat`
(changes what that check asserts).

Consequence: the runner, the make-less skip and the helper convention are
named behavior. A new check joins the suite by matching `test-*.sh`; a new
host-dependent skip names its missing tool and reason in one `SKIP` line; a
Local Postgres connection parameter changes one library helper, while a
negative-contract token or file changes its two test sites; and the deploy
test's header and CONTRIBUTING.md's local-checks note point here for the rules they
state.
