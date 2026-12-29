# dev-server

Replicable Dockerized SSH dev server with a floating-within-major agent toolchain.

**Versioning:** every PR bumps `VERSION` (semver) and adds a CHANGELOG entry —
CI enforces it. See [docs/VERSIONING.md](docs/VERSIONING.md).

A Dockerized SSH development server with a preinstalled CLI agent toolchain. Deployable on any Docker host (NAS, VPS, sandbox): one container = one isolated user with a persistent home directory in a volume.

## Requirements

See [Before you start](docs/install.md#before-you-start) for the requirements and [Install and configure](docs/install.md) for the setup steps.

## Quick start

See [Install and configure](docs/install.md).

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

See [Install and configure](docs/install.md) for the container user, toolchain, network, DNS, git tuning and path mirror, [Tools](docs/tools.md) for the browser stack and agent setup, and the [API reference](docs/api.md) for the Settings API.

## Architecture: initial state vs recoverable state

See [What lives in the volume](docs/upgrade-reference.md#what-lives-in-the-volume).

## Tools

See [Tools](docs/tools.md) for the browser stack, `agent-browser`, Maestro, Local Postgres, agent skills, agent permissions, `doctor` and `preview`.

## Settings API

See the [API reference](docs/api.md) for the endpoints, authentication, settings and Chains.

## Local checks

```bash
./scripts/check-consistency.sh   # copied lists and runtime paths still agree
./scripts/test-all.sh            # every shell/unit check (no Docker daemon)
make test                        # same, on a host with make
```

Local checks use `make`, `node`, `jq`, `python3` and PostgreSQL binaries when they are installed. Checks that need a missing host tool report a named skip: without `make` (the image has none) the Makefile build and version-guard cases skip, and a host without PostgreSQL skips the cluster-lifecycle cases. ADR-0013 records the suite's shape — the runner, the make-less skip and the per-script helpers.

## Migrating state from an existing server

See [Move data from another machine](docs/install.md#move-data-from-another-machine) and [Path mirror](docs/install.md#path-mirror).

## Updating a live server

See [Update a server](docs/updating.md) to preview an update, run it, verify it and go back to the previous image. See the [Upgrade reference](docs/upgrade-reference.md) for exit codes, the plan format, approved plans, snapshots, layout rules and image tags.

## Secrets

See [Keys and secrets](docs/install.md#keys-and-secrets).

## Variables

See [Variables](docs/install.md#variables), [Toolchain versions](docs/install.md#toolchain-versions) and [Network and DNS](docs/install.md#network-and-dns).
