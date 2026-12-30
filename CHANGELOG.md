# Changelog

## 2.4.6

The session env file now publishes `PONYTAIL_SKILL_PATH`, the image-owned path
to the ponytail `SKILL.md` read from the toolchain record, so SSH sessions, the
hc core and agents started by hc inherit it regardless of the shell that
started them. The Settings API continues to serve chain state at
`GET /v1/chains`. `doctor` checks the variable in a login shell, a non-login
shell with the published session environment, and the environment of a
running hc core.

## 2.4.1

dev-server is a Dockerized, replicable SSH development server for one user. It
ships a pinned, floating-within-major agent and developer toolchain, headless
browsers and UI tooling, a local PostgreSQL cluster, and a root-only settings
API that stores chain settings and provider keys in a persistent volume and
serves chain state at `GET /v1/chains`. Agent permissions start fully granted,
session environment variables reach SSH sessions through PAM, and upgrade
tooling snapshots and revives terminals and sessions around a container
recreate.
