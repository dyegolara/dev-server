# Local PostgreSQL ships in the image, stopped until started

Projects need a real database to run migrations and tests, and this container
has no Docker socket: a project's `docker compose up` cannot work here. The
image therefore installs PostgreSQL (server, client and contrib) and the
entrypoint gives every instance a working cluster with no setup.

The split follows the architecture rule. The **binaries** are Initial state:
they come from the image and are rebuilt with it. The **cluster and its data**
are Recoverable state: they live in the volume at
`/config/.dev-server/postgres`, are initialized on first boot, and **stay
stopped**. A recreation keeps the database; `docker rm -f` plus recreate loses
no rows. A project or an agent starts the server on demand with the documented
`pg_ctl` commands in the environment `AGENTS.md`.

The server listens on the standard port **5432 only**, on `localhost`, with
local and loopback-host `trust` authentication because the container is the
security boundary. There is no 5454 alias: a project whose committed config
names another port overrides it locally. `initdb` creates the `postgres` role
and the `postgres` database; local trust makes the documented
`postgres`/`postgres` login work with tools that send a password. No other
role or database is created at boot — that would require starting the server.
Projects create their own roles and databases when their migrations run.
`postgresql-contrib` carries the extensions project migrations create
(`uuid-ossp`, `pgcrypto`, ...).

The entrypoint writes a managed include file with the port, the loopback
listener, the standard socket directory and `scram-sha-256` password
encryption. It re-asserts it at every boot; `postgresql.conf` is not
rewritten or managed beyond the single guarded, idempotent append of
`include_if_exists = 'dev-server.conf'` that loads the managed include. A
recreation leaves `postmaster.pid` behind and the new
namespace may reuse its PID, so the entrypoint clears the file **only when
`pg_ctl status` reports the cluster stopped**. A Debian base bump can change
the PostgreSQL major, which cannot read the old data directory: the entrypoint
refuses to prepare a mismatched cluster with a named warning instead of
corrupting it. Dump before the update, or remove the cluster directory and
restore.

`doctor` distinguishes the states the contract promises: the client binaries
and an initialized cluster (`PG_VERSION`) are hard checks; reachability while
stopped is a `WARN` (the expected state); the standard login and `uuid-ossp`
are hard checks only while the server runs.

There is no `DEVSERVER_POSTGRES*` opt-out: installation is unconditional, the
port is 5432, and the server is stopped until started. One predictable
contract beats a matrix of switches.

Rejected: a Docker-in-Docker daemon or a shared host socket (a much larger
security and lifecycle surface, and the image deliberately has neither),
baking an initialized cluster into the image (it would ship an empty database
that the volume copy shadows, and image writes are lost on recreation),
keeping the cluster in `/var` (Initial state, so every recreation would lose
the data), starting the server at boot (it consumes resources whether or not a
project needs a database), a 5454 alias or any project-specific port (the
image shapes itself around one project's committed config), one cluster per
project (projects would need a port registry and a supervisor), a second
cluster on 5454 (two databases and two postmasters for one need), creating a
role and database named after the Linux user at boot (it requires starting the
server), and a database-less image that documents `apt-get install` (a runtime
install evaporates on recreation; that is the image-gap pitfall).

Consequence: the image grows by roughly 50 MB. The agent-facing quick contract
is the volume-root `AGENTS.md`; the detailed playbook is the
`dev-server-environment` skill.
