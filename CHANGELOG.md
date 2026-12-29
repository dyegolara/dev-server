# Changelog

## 2.4.5

Among a Chain's ended Stages, the chains snapshot served at `GET /v1/chains`
now reports the current Stage as the latest started, not the latest finished.
A `failed` Stage is therefore reported with its failure marker and place in
the newest-first list instead of being hidden behind an older Stage whose
terminal closed later.

First-boot deploy-env import advances an existing saved revision by one when it
imports values instead of resetting it. On a corrupt database the settings API
writes only the status file, while the boot writer still writes unmanaged
deploy values so SSH can start.

## 2.4.3

The README is now a short overview of what dev-server is and how to start it.
The install, update, upgrade reference, tools and troubleshooting guides moved
to `docs/`, and the Settings API reference, including `GET /v1/chains`, moved
to `docs/api.md`. Contribution rules and internal test overrides moved to
`CONTRIBUTING.md`. A new check verifies that relative links, heading anchors
and named scripts in the documentation exist.

## 2.4.1

dev-server is a Dockerized, replicable SSH development server for one user. It
ships a pinned, floating-within-major agent and developer toolchain, headless
browsers and UI tooling, a local PostgreSQL cluster, and a root-only settings
API that stores chain settings and provider keys in a persistent volume and
serves chain state at `GET /v1/chains`. Agent permissions start fully granted,
session environment variables reach SSH sessions through PAM, and upgrade
tooling snapshots and revives terminals and sessions around a container
recreate.
