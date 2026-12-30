# Changelog

## 2.5.0

`tmux` from the distribution packages is now part of the image's base
utilities, on `PATH` for every user. The build fails if the binary is missing,
and `doctor` checks it with the other base tools. No tmux configuration,
plugin, wrapper, default session or service is added; the bundled multiplexer
and how chains choose a host are unchanged, as is the `GET /v1/chains`
response.

## 2.4.8

`GET /v1/options` now recomputes the stored Warnings for every saved Slot
from the loaded model lists — fresh, cached or `refresh=true` — with the same
validation policy PATCH uses. Warnings a loaded list verifies, such as "model
could not be verified" and "effort support is not known" from the first-boot
import, disappear; a saved value the list proves wrong gains a Warning naming
the problem, and still-true Warnings stay. `GET /v1/settings` then serves the
recomputed Warnings. Slot values, the saved revision, session env publication,
refresh scheduling and the `GET /v1/chains` response are unchanged.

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

## 2.4.1

dev-server is a Dockerized, replicable SSH development server for one user. It
ships a pinned, floating-within-major agent and developer toolchain, headless
browsers and UI tooling, a local PostgreSQL cluster, and a root-only settings
API that stores chain settings and provider keys in a persistent volume and
serves chain state at `GET /v1/chains`. Agent permissions start fully granted,
session environment variables reach SSH sessions through PAM, and upgrade
tooling snapshots and revives terminals and sessions around a container
recreate.
