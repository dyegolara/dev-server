# Changelog

## 2.4.2

Upgrade data contracts now live in one Python module: the snapshot row schema,
the resume-record row schema, the source enum, revive phase names, the
`revived N/M` line, the no-fallback exit code and the live-read mode
vocabulary. The snapshot row status stores the state string hc reports, the
derived `live-sessions.csv` and `agents.txt` views are emitted from one
snapshot, and `.scratch/` is ignored by git. The deploy guard now refuses a
recreate when its live report or snapshot has an invalid shape.

## 2.4.1

dev-server is a Dockerized, replicable SSH development server for one user. It
ships a pinned, floating-within-major agent and developer toolchain, headless
browsers and UI tooling, a local PostgreSQL cluster, and a root-only settings
API that stores chain settings and provider keys in a persistent volume and
serves chain state at `GET /v1/chains`. Agent permissions start fully granted,
session environment variables reach SSH sessions through PAM, and upgrade
tooling snapshots and revives terminals and sessions around a container
recreate.
