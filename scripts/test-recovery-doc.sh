#!/usr/bin/env bash
# test-recovery-doc.sh - operator recovery section for the 1.18.2 refresh lock.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/old-lock-fixture.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

adr="$DIR/$OLD_LOCK_RECOVERY_ADR"
title="$OLD_LOCK_RECOVERY_TITLE"
old_lock="$OLD_LOCK_FILE"
heading="## $title"

grep -qxF -- "$heading" "$adr" 2>/dev/null \
  && ok "recovery section has exact title" \
  || bad "missing heading '$heading' in ADR-0016"

section="$(awk -v want="$heading" '
  $0 == want { found = 1; next }
  found && /^## / { exit }
  found { print }
' "$adr")"

has() { printf '%s\n' "$section" | grep -qF -- "$1"; }
expect() { # <label> <literal>
  has "$2" && ok "$1" || bad "$1 (missing: $2)"
}

expect "recovery section names the old stuck lock path" "$old_lock"
expect "recovery section names the v2 lock path" '/config/.dev-server/hc-refresh-v2.lock'
expect "normal path uses upgrade-instance.sh" 'upgrade-instance.sh'
expect "normal path says recreate ends old processes" 'recreate'
expect "normal path says agents revive" 'revive'
expect "pre-upgrade path warns the resume record is stale" 'resume'
expect "pre-upgrade snapshot reads live hc ls" 'hc ls'
expect "pre-upgrade snapshot reads live hc get" 'hc get'
expect "pre-upgrade verifies N/N before recreate" 'N/N'
expect "interim path runs flock -u 9" 'flock -u 9'
expect "interim terminal inherited fd 9" 'fd 9'
expect "interim terminal opened after the first refresh" 'opened after the first refresh'
expect "interim unlock releases the shared open file description" 'shared open file description'
expect "old code lets exactly one revision through" 'exactly one revision'

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
