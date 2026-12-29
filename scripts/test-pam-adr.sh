#!/usr/bin/env bash
# test-pam-adr.sh - ADR numbers stay unique after main merge.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

toolchain="$DIR/docs/adr/0015-project-clis-in-the-image.md"
pam="$DIR/docs/adr/0016-dev-env-arrives-through-pam.md"
old_pam="$DIR/docs/adr/0015-dev-env-arrives-through-pam.md"

[ -f "$toolchain" ] \
  && ok "toolchain ADR keeps 0015 filename" \
  || bad "missing $toolchain"

[ -f "$pam" ] \
  && ok "PAM ADR is 0016-dev-env-arrives-through-pam.md" \
  || bad "missing $pam"

[ ! -f "$old_pam" ] \
  && ok "no second 0015 PAM filename" \
  || bad "stale $old_pam still present"

grep -q 'This record is ADR-0016' "$pam" 2>/dev/null \
  && ok "PAM record names ADR-0016" \
  || bad "PAM record must say ADR-0016"

grep -q '^# Project CLIs and a C toolchain ship in the image' "$toolchain" \
  && ok "toolchain record is the project CLIs ADR" \
  || bad "toolchain ADR has an unexpected title"

grep -q '^# `DEV_ENV_\*` arrives at runtime through PAM' "$pam" \
  && ok "PAM record is the PAM ADR" \
  || bad "PAM ADR has an unexpected title"

adr_numbers="$(find "$DIR/docs/adr" -maxdepth 1 -type f -name '[0-9][0-9][0-9][0-9]-*.md' -exec basename {} \; | cut -c1-4 | sort)"
adr_dups="$(printf '%s\n' "$adr_numbers" | uniq -d)"
[ -n "$adr_numbers" ] && [ -z "$adr_dups" ] \
  && ok "ADR numbers are unique across docs/adr" \
  || bad "duplicate or missing ADR numbers: $adr_dups"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"