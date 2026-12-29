#!/usr/bin/env bash
# test-old-lock-guard.sh - old lock path is only allowed in historical
# CHANGELOG entries (1.18.2 and earlier) and the ADR-0016 recovery section.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/old-lock-fixture.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/copy-repo.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

old_lock_name="$OLD_LOCK_NAME"
old_lock="$OLD_LOCK_FILE"
old_lock_err="old hc refresh lock path '${old_lock_name}' found outside historical CHANGELOG entries in CHANGELOG.md"
recovery_err="old hc refresh lock path '${old_lock_name}' found outside the recovery section in ${OLD_LOCK_RECOVERY_ADR}"

FIX="$(mktemp -d /tmp/test-old-lock-guard.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT

make_fixture() { # <name>
  local dest="$FIX/$1"
  copy_repo_without_git_and_scratch "$DIR" "$dest"
  printf '%s\n' "$dest"
}

prepend_release() { # <src> <heading> <text> <dest>
  awk -v heading="$2" -v text="$3" '
    !done && /^## / { print heading; print ""; print text; print ""; done = 1 }
    { print }
  ' "$1" > "$4"
}

echo "== current repository stays clean =="
base="$(make_fixture base)"
if out="$(bash "$base/scripts/check-consistency.sh" 2>&1)"; then
  ok "current CHANGELOG historical entries and recovery section pass"
else
  bad "current repository fails check-consistency: $out"
fi

echo "== old literal under 1.18.6 fails =="
f="$(make_fixture release-1186)"
prepend_release "$DIR/CHANGELOG.md" '## 1.18.6' \
  "- **Regression fixture.** Reintroduces ${old_lock} after the v2 lock." \
  "$f/CHANGELOG.md"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "old lock literal under 1.18.6 was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$old_lock_err"; then
  ok "old lock literal under 1.18.6 fails the guard"
else
  bad "guard failed for the wrong reason under 1.18.6: $out"
fi

echo "== old literal under a later release heading fails =="
f="$(make_fixture release-1190)"
prepend_release "$DIR/CHANGELOG.md" '## 1.19.0' \
  "- **Later release fixture.** Mentions ${old_lock} after the v2 lock." \
  "$f/CHANGELOG.md"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "old lock literal under 1.19.0 was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$old_lock_err"; then
  ok "old lock literal under 1.19.0 fails the guard"
else
  bad "guard failed for the wrong reason under 1.19.0: $out"
fi

echo "== old literal under 1.18.2 stays historical =="
f="$(make_fixture release-1182)"
prepend_release "$DIR/CHANGELOG.md" '## 1.18.2' \
  "- **Historical fixture.** Records the old ${old_lock} path." \
  "$f/CHANGELOG.md"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  ok "old lock literal under 1.18.2 is accepted as historical"
else
  bad "old lock literal under 1.18.2 was rejected: $out"
fi

echo "== recovery section exemption still works outside CHANGELOG =="
f="$(make_fixture adr-outside-recovery)"
adr="$f/$OLD_LOCK_RECOVERY_ADR"
awk -v text="- **Regression fixture.** Mentions ${old_lock} outside the recovery section." '
  $0 == "## Considered Options" { print; print ""; print text; next }
  { print }
' "$DIR/$OLD_LOCK_RECOVERY_ADR" > "$adr"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "old lock literal outside the ADR recovery section was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$recovery_err"; then
  ok "old lock literal outside the ADR recovery section still fails"
else
  bad "ADR guard failed for the wrong reason: $out"
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
