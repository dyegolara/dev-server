# Install and configure

This guide sets up one dev-server on any Linux Docker host on amd64 or arm64, such as a NAS, a VPS, or a sandbox. One container runs one isolated Linux user with a persistent home directory in a volume. [Update a server](updating.md) covers later updates, and the [Upgrade reference](upgrade-reference.md) lists exit codes and upgrade rules.

## Before you start

You need:

- A Docker host with a running Docker daemon and the `docker` CLI.
- Bash and standard Unix tools: `base64`, `curl`, `sed`, and `awk`.
- Python 3, or Docker for the container fallback that `scripts/resolve-toolchain.sh` uses.
- For a remote deploy, SSH key access to the target host, with `ssh` and `rsync` on the local machine.

## Create the settings file

1. Copy `.env.example` to a settings file:

	```bash
	cp .env.example .env.my-server
	```

2. Set these required variables in `.env.my-server`:

	| Variable | Example | What it is |
	|---|---|---|
	| `CONTAINER_NAME` | `my-server` | Name of the container |
	| `DEVSERVER_USER` | `ana` | Linux user inside the container, with home `/config` |
	| `DEVSERVER_PORT` | `2222` | SSH port on the host |
	| `VOLUME_PATH` | `/srv/dev-server/ana` | Absolute folder on the host that holds `/config` |
	| `DEVSERVER_AUTHORIZED_KEYS_B64` | output of [Keys and secrets](#keys-and-secrets) | Who can connect |

3. Read the comments in `.env.example` for the remaining variables and the sections below. Keep the settings file out of git.

A value line in a settings file cannot have a comment after the value. Docker keeps everything after `=` as part of the value, so the container receives the comment and fails to start. Put comments on their own line above the variable.

## Keys and secrets

1. Create a directory for your keys:

	```bash
	mkdir -p secrets
	```

2. Put your public SSH keys in `secrets/keys.txt`, one key per line.

3. Encode the file:

	```bash
	base64 < secrets/keys.txt | tr -d '\n'
	```

4. Paste the output into `DEVSERVER_AUTHORIZED_KEYS_B64` in the settings file. You can also print the line with `make env AUTHORIZED_KEYS_FILE=secrets/keys.txt`.

5. Keep `.env*` and `secrets/` out of git. `.gitignore` excludes both, so no key is committed.

Keys travel inline to the container as a base64 environment variable and persist in `/config/.ssh/authorized_keys` in the volume. The entrypoint writes `authorized_keys` only when the file does not exist. Later changes to the environment variable do not overwrite keys in the volume (see [PITFALLS](PITFALLS.md) #11).

The Settings API token and provider keys live in root-only files in the volume, and a volume backup contains provider keys. See [Authentication and network](api.md#authentication-and-network) and [Storage and corrupt database](api.md#storage-and-corrupt-database).

## Variables

`.env.example` lists every container variable with comments. The main optional variables are:

| Variable | Default | What it does |
|---|---|---|
| `DEVSERVER_UID`, `DEVSERVER_GID` | `1000` | Linux UID and GID of the user. The volume on the host has the same owner |
| `DEVSERVER_IMAGE` | `dev-server:$DEVSERVER_USER` | Image tag to build and run |
| `DEVSERVER_DNS` | `1.1.1.1,9.9.9.9` | Comma-separated resolvers for `scripts/deploy.sh` |
| `DEVSERVER_DNS_PRIMARY`, `DEVSERVER_DNS_SECONDARY` | `1.1.1.1`, `9.9.9.9` | Resolvers for `docker-compose.yml`, one address per `dns` list item |
| `DEVSERVER_GIT_TUNING` | `1` | Optional global git tuning for large repos on slow disks: untracked cache, fsmonitor, and index v4 |
| `DEVSERVER_PATH_MIRROR`, `DEVSERVER_PATH_MIRROR_TARGET` | `0`, empty | Map an old home onto `/config`. See [Path mirror](#path-mirror) |
| `DEVSERVER_API_TOKEN` | unset | Settings API bearer token. See [Authentication and network](api.md#authentication-and-network) |
| `DEVSERVER_API_PORT`, `DEVSERVER_API_BIND` | unset, `127.0.0.1` | Publish the Settings API port on the host and the address to bind. See [Publish the Settings API port](#publish-the-settings-api-port) |
| `DEPLOY_DIR` | `/srv/dev-server` | Directory on the remote host where the repo lives and the deploy runs |
| `SESSION_ENV_MAX_LINE` | `8191` | Maximum session env line length in bytes. See [Internal and test overrides](api.md#internal-and-test-overrides) |

The commented sections in `.env.example` also list the injected agent keys and the Pi identity settings. Provider keys and chain variables are imported once on first boot into the settings database, and the database wins afterwards. See [Storage and corrupt database](api.md#storage-and-corrupt-database) and [Published variables](api.md#published-variables). `.env.example` sets both DNS forms, so a `.env` copied from it works with both `scripts/deploy.sh` and `docker-compose.yml`.

## Install a server

1. Build the image and start the container. On this machine, run:

	```bash
	./scripts/deploy.sh .env.my-server
	```

	On another host, run:

	```bash
	./scripts/deploy.sh .env.my-server user@host
	```

	The first form uses the local Docker daemon. The second form builds on the target host over SSH and uses `rsync`. [Update a server](updating.md) covers later deploys with the same settings file.

2. Verify the new container:

	```bash
	./scripts/verify.sh <host> <port> <user>
	```

	`verify.sh` runs the same payload as the in-container `doctor` over SSH. It validates the toolchain, browser stack, tuning, and network, and ends green on a healthy container.

3. Connect and check that everything works:

	```bash
	ssh -p 2222 ana@localhost
	```

	Use your port, user, and host. `/config` is your home directory. Log in to the agent you want to use and clone your repos under `/config`. Everything there survives an update.

The volume is the real state and the container is disposable. See [What lives in the volume](upgrade-reference.md#what-lives-in-the-volume).

## Run with Docker Compose

`docker-compose.yml` is the template for local or manual runs. Real deploys use `scripts/deploy.sh` with a settings file.

1. Copy `.env.example` to `.env` in the repo root. `docker-compose.yml` reads `.env` from the repo root as an `env_file` and passes it to the container. Explicit mappings in the compose file win on collision.

2. Set `DEVSERVER_DNS_PRIMARY` and `DEVSERVER_DNS_SECONDARY` in `.env` for DNS. Compose reads these two single-address variables, not the comma-separated `DEVSERVER_DNS`. A `.env` copied from `.env.example` sets both forms.

3. Start the container:

	```bash
	docker compose up -d --build
	```

	The compose file builds the image as `dev-server:${DEVSERVER_USER:-dev}`, names the container `${CONTAINER_NAME:-devserver}`, sets `restart: always`, mounts `${VOLUME_PATH:-./data}:/config`, and publishes `${DEVSERVER_PORT:-2222}:22`. It also publishes `${DEVSERVER_API_BIND:-127.0.0.1}:${DEVSERVER_API_PORT:-7322}:7322`, so the API is on loopback by default.

## Network and DNS

- sshd accepts SSH keys only and password authentication is disabled. TCP forwarding is enabled for agent clients. The host maps `DEVSERVER_PORT` to port 22 in the container. Connect with `ssh -p <port> <user>@<host>`.
- The default DNS resolvers are `1.1.1.1` and `9.9.9.9`, which avoid slow LAN resolvers (see [PITFALLS](PITFALLS.md) #5). For `scripts/deploy.sh`, set `DEVSERVER_DNS` as a comma-separated list. `deploy.sh` passes one `--dns` per address. For `docker-compose.yml`, set `DEVSERVER_DNS_PRIMARY` and `DEVSERVER_DNS_SECONDARY`, one address per `dns` list item. A `.env` copied from `.env.example` sets both forms.
- SSH host keys live in `/config/ssh_host_keys` in the volume. The client's fingerprint does not change when the container is recreated.

## Publish the Settings API port

The Settings API listens on port `7322` inside the container. To publish it on the host with `scripts/deploy.sh`, set `DEVSERVER_API_PORT`. When `DEVSERVER_API_PORT` is unset, `deploy.sh` does not publish the port. `DEVSERVER_API_BIND` selects the host address and defaults to `127.0.0.1`. Set a LAN address explicitly to reach the API from another machine. `docker-compose.yml` publishes `127.0.0.1` by default.

The API uses plain HTTP. Use a proxy with HTTPS outside a trusted network, and do not expose the port to the internet. For the token, the SSH forwarding command, and the security rules, see [Authentication and network](api.md#authentication-and-network).

## Toolchain versions

The image bakes the base tools: `node`, `npm`, `bun`, `opencode`, `claude-code`, `copilot`, `pi`, `gh`, `git`, `python3` with `pip` and `venv`, and `rg`, `fd`, and `tmux`. It also includes `java` (JRE 17), `agent-browser`, `maestro`, `vercel`, `wrangler`, `pnpm` (corepack), and `build-essential` (`gcc`, `g++`, `make`). Downloads that publish checksums (`node`, `gh`) are verified with SHA-256 at build time by the shared `verify-sha256` helper. Each versioned tool resolves latest-in-major at build start and the build asserts its frozen version. A build cannot silently ship a drifting toolchain, and a routine rebuild never smuggles a new major.

Toolchain versions live in `toolchain.env` at the repo root as `^major` ranges. It is the single source of truth. The Dockerfile reads it at build time, and so do `scripts/deploy.sh` and `make build`. Each build resolves the ranges to the latest exact versions with `scripts/resolve-toolchain.sh`. It then freezes them into `/etc/dev-server-toolchain`. To move a major, edit its range in `toolchain.env` and rebuild. To float every tool to the current latest-in-major, change nothing and rebuild. To pin one version for a single build without editing the file, set the exact version in the environment:

```bash
OPENCODE_VERSION=2.0.26 ./scripts/deploy.sh .env.my-server user@host
```

## Move data from another machine

`scripts/seed.sh` seeds a new dev-server volume with home directories and CLI credentials from an existing server. It seeds the directories named in `--dirs` (default `dev`) and these credentials when they exist: `.gitconfig`, `.config/gh`, `.codex`, and `.local/share/opencode`. It leaves out installed binaries and servers. Agent servers self-install into the user's home on first client use (see [PITFALLS](PITFALLS.md) #13). The seeded directories exclude `node_modules`.

1. Run the script from one of the two machines and pass `-` for the machine you are on. rsync cannot have both ends remote, so the script refuses remote-to-remote seeding (see [PITFALLS](PITFALLS.md) #15).

2. Use one of these forms:

	```bash
	# Seeds home directories and CLI credentials from a source into the new volume.
	# Run it from one of the two machines. Pass '-' for the one you are on.
	./scripts/seed.sh <src user@host> - <dest-volume> --dirs dev,workspace --uid 1000 --gid 1000
	./scripts/seed.sh - <dest user@host> <dest-volume> --dirs dev --uid 1000 --gid 1000
	```

3. If the source uses absolute paths of its own, such as `/Users/<user>`, set the path mirror before deploying. See [Path mirror](#path-mirror). A missed mirror can be repaired live.

`--uid` and `--gid` chown the destination volume to that owner after the seed, because `rsync -a` preserves the source UID (see [PITFALLS](PITFALLS.md) #6).

## Path mirror

Recovered state that references its origin host's absolute paths keeps resolving after the machine under it changes. Examples are seeded worktrees and a Kepler database. `dev-server-mirror` maps the old home onto `/config` (see [ADR-0006](adr/0006-update-continuity-detect-and-mirror.md)).

- Before deploying, set `DEVSERVER_PATH_MIRROR=1` and `DEVSERVER_PATH_MIRROR_TARGET=<user>` in the settings file. The deploy env wins over a recorded mirror.
- To repair a missed mirror from any session, run:

	```bash
	sudo dev-server-mirror /Users/<user>
	```

A live repair records itself in the volume at `/config/.dev-server/path-mirror`, and every later boot re-applies it. The entrypoint also applies the mirror from `DEVSERVER_PATH_MIRROR` at boot, so an update never orphans the paths. The path mirror is optional for this deployment (see [ADR-0006](adr/0006-update-continuity-detect-and-mirror.md)).
