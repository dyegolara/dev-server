#!/usr/bin/env bash
# old-lock-fixture.sh - shared fixture constants for the retired 1.18.2
# refresh lock guard and recovery section.
# Sourced by check-consistency.sh and the old-lock/recovery-doc tests. The
# retired filename is assembled from its base so the detector does not carry
# the literal it searches for.

OLD_LOCK_BASE='hc-refresh'
OLD_LOCK_NAME="${OLD_LOCK_BASE}.lock"
OLD_LOCK_FILE="/config/.dev-server/${OLD_LOCK_NAME}"
OLD_LOCK_RECOVERY_TITLE='Recovering an instance stuck on the 1.18.2 refresh lock'
OLD_LOCK_RECOVERY_ADR='docs/adr/0016-dev-env-arrives-through-pam.md'
