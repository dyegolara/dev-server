# Contribute to dev-server

## Run local checks

Run the checks for your change from the repository root:

```bash
./scripts/check-consistency.sh   # copied lists and runtime paths still agree
./scripts/test-all.sh            # every shell and unit check (no Docker daemon)
make test                        # same as test-all, on a host with make
```

`scripts/test-all.sh` runs every top-level `scripts/test-*.sh` script in sorted order, then `scripts/check-consistency.sh`. It exits non-zero when a check fails. Each script still runs alone. The suite needs no Docker daemon and no image build. [ADR-0013](docs/adr/0013-shell-check-suite-shape.md) records the suite's shape: the runner, the make-less skip and the per-script helpers.

Local checks use `make`, `node`, `jq`, `python3` and PostgreSQL binaries when those tools are installed. A check that needs a missing host tool prints a named `SKIP` line. Without `make` (the image has none), the Makefile build and version-guard cases skip. A host without PostgreSQL skips the cluster-lifecycle cases, and a host with port 5432 already occupied skips the four lifecycle groups that name "host 5432 is occupied". Without `node` or `jq`, the node-backed checks skip. Without `python3`, the documentation link and script check skips. Without passwordless `sudo`, the update-continuity root cases skip. Without a Docker daemon, the hc doctor Docker build case skips. Each skip names what is missing.

CI runs the full suite and the other required jobs. See [Pass CI checks](#pass-ci-checks).

## Pass CI checks

CI runs on GitHub-hosted runners. Every pull request must pass three jobs:

- `test-all` builds the image with `make build IMAGE_TAG="$(cat VERSION)"` and runs `scripts/test-all.sh` with Docker available. A full run takes about 35 to 45 minutes, mostly the image build.
- `version-bumped` fails when `VERSION` did not change against the base commit or `CHANGELOG.md` has no `## <new-version>` section.
- `leak-check` runs the `scripts/leak-check.sh` checker from the base commit against the repository.

The `leak-check` workflow also runs on pushes to `main`.

## Bump the version

Every pull request must bump `VERSION` with semver and add a matching `## <new-version>` section at the top of `CHANGELOG.md`. A bug fix bumps the patch version, a new feature bumps the minor version, and a breaking change bumps the major version. The `version-bumped` job enforces both files. Follow [docs/VERSIONING.md](docs/VERSIONING.md) for the full policy and the release tag step.

## Open an outside pull request

Outside contributions are welcome as pull requests. The repository is configured to wait for the maintainer's approval before a workflow run from an outside contributor starts. After approval, the `test-all`, `version-bumped` and `leak-check` jobs run on the pull request. Every pull request must pass all three and include the `VERSION` and `CHANGELOG.md` update described in [Bump the version](#bump-the-version).

## Keep public text clean

Issues, pull requests, comments, commit messages and CI logs are public. Do not include house data, host names, private IPs, home paths, tokens or session IDs in them, or in repository files. The leak check covers repository files; keep the same rule in every public message. Keep `.env*` files and `secrets/` out of git; `.gitignore` excludes both.

## Use internal test overrides

The settings API, its boot writer and its supervisor have no test-only environment seams. The deploy env file forwards every line to the container, so the entrypoint clears internal test-seam names before boot and the API, boot writer and supervisor ignore them. `docker/settings-api/seams.mjs` (`TEST_SEAM_ENV_KEYS`) owns the names. The entrypoint clearing is generated from that registry into `docker/seam-clearing.sh`, and `scripts/check-consistency.sh` keeps the generated artifact fresh. Setting an internal test-seam name in the deploy env cannot change production paths, timeouts, the process command, the supervisor pid path, hc snapshot or resume behavior, or `doctor` fixtures. Production always listens on `0.0.0.0:7322` and uses `/config` as the volume root; only CLI flags move or configure a test process.

Tests pass overrides as CLI flags on the process invocation. Container tests pass server flags as the container command; `scripts/deploy.sh` and `docker-compose.yml` pass none, and an env file cannot set command-line arguments. Shared shell library tests source their libraries with fixture paths in the environment; production clears the deploy-env copies at boot. `SESSION_ENV_MAX_LINE`, `SETTINGS_API_HC_TIMEOUT_MS` and `SETTINGS_API_HC_RETRY_MS` remain deploy env operator knobs, not test-only seams. The chain flags `--chains-proc-root`, `--chains-cache-ttl-ms` and `--chains-hc-timeout-ms` are test-only CLI flags, not deploy-env knobs; an env file cannot set them. The full list of CLI flags and defaults is in [Internal and test overrides](docs/api.md#internal-and-test-overrides).
