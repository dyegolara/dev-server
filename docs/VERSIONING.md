# Versioning policy

- `VERSION` at the repo root is the single source of truth for the repo version.
- **Every PR must bump `VERSION`** using semver:
  - bug fix → patch (`1.2.1` → `1.2.2`)
  - new feature → minor (`1.2.1` → `1.3.0`)
  - breaking change → major (`1.2.1` → `2.0.0`; removing the dashboard sync
    and replacing it with the settings API is `2.0.0`)
- The PR must also add a matching `## <new-version>` section at the top of
  `CHANGELOG.md` describing the change.
- CI (`.github/workflows/version-bump.yml`) fails any PR that does not bump
  `VERSION` or is missing the matching CHANGELOG section.
- Direct commits to main are allowed only for the agent's housekeeping work
  and must carry the bump in the same commit.
- `scripts/deploy.sh` stamps `VERSION` into the image
  (`/etc/dev-server-version` + the `org.opencontainers.image.version` OCI
  label), so a running container reports exactly which repo version it was
  built from. The settings API reads the same file and reports it in
  `GET /v1/status` (falling back to `DEVSERVER_VERSION`, then `unknown`).
- After merging, tag the release (`git tag vX.Y.Z && git push --tags`).