#!/usr/bin/env bash
# test-hc-fake-once.sh - one fake hc case stub for the remaining hc checks.
# ADR-0013: this check keeps its own ok/bad. The stub must not grow those helpers.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-hc-fake.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

STUB="$DIR/scripts/lib/fake-hc.sh"
# Every script that consumes the shared fake hc, checked by both loops below.
consumers=(
  test-fake-hc-connect.sh
  test-hc-boot-update.sh
  test-hc-doctor.sh
  test-hc-resume-record-golden.sh
  test-hc-resume-record.sh
  test-upgrade-golden-layout-continue.sh
  test-upgrade-golden-matching.sh
  test-upgrade-golden-revive-phases.sh
  test-upgrade-golden-snapshot-views.sh
  test-upgrade-golden-verdicts.sh
  test-upgrade-golden-resume-wrapper.sh
  test-rollback-doc.sh
  test-upgrade-instance.sh
  test-upgrade-docker.sh
  test-upgrade-attach-refresh.sh
  test-upgrade-adopt-live-session.sh
  test-upgrade-hold.sh
  test-upgrade-labels-layout.sh
  test-upgrade-machine-commands.sh
)
# Prefix of the version arm. The stub file holds the real arm; this check
# excludes itself so the search string here is not a second definition.
marker='--version) echo "hc'

echo "== case answers are written once =="
hits="$(grep -lF -r --exclude="$(basename "$0")" --exclude-dir='.git' \
  -- "$marker" "$DIR/scripts" "$DIR/docker" || true)"
hit_count="$(printf '%s\n' "$hits" | grep -c . || true)"
[ "$hit_count" -eq 1 ] && [ "$hits" = "$STUB" ] \
  && ok "the fake hc case answers are written once" \
  || bad "fake hc case answers (count=$hit_count): ${hits:-<none>}"

echo "== every script using the shared fake hc is listed =="
self="$(basename "$0")"
unlisted=""
for f in "$DIR"/scripts/test-*.sh; do
  name="$(basename "$f")"
  [ "$name" = "$self" ] && continue
  grep -qF 'scripts/lib/fake-hc.sh' "$f" || continue
  case " ${consumers[*]} " in
    *" $name "*) ;;
    *) unlisted="$unlisted $name" ;;
  esac
done
[ -z "$unlisted" ] \
  && ok "every script using the shared fake hc is in the consumer list" \
  || bad "consumer list misses:$unlisted"

echo "== remaining hc checks use that definition =="
for check in "${consumers[@]}"; do
  grep -qF 'scripts/lib/fake-hc.sh' "$DIR/scripts/$check" \
    && ok "$check uses the shared fake hc" \
    || bad "$check does not source scripts/lib/fake-hc.sh"
done

echo "== no shared ok or bad library =="
if [ ! -f "$STUB" ]; then
  bad "fake hc definition is missing"
elif grep -qE '^(ok|bad)\(\)' "$STUB"; then
  bad "fake hc definition defines ok or bad"
else
  ok "the fake hc definition has no ok or bad helper"
fi
[ ! -e "$DIR/scripts/lib/test-helpers.sh" ] \
  && ok "there is no scripts/lib/test-helpers.sh" \
  || bad "scripts/lib/test-helpers.sh is a shared helper library"
for check in "${consumers[@]}"; do
  grep -qE '^ok\(\)' "$DIR/scripts/$check" \
    && grep -qE '^bad\(\)' "$DIR/scripts/$check" \
    && ok "$check keeps its own ok and bad" \
    || bad "$check lost its own ok or bad"
done

echo "== the one stub answers version, update, and server =="
if [ -f "$STUB" ]; then
  # shellcheck disable=SC1091
  . "$STUB"
  write_fake_hc "$FIX/hc" "1.2.3-literal" 7 4
  ver="$("$FIX/hc" --version 2>/dev/null || true)"
  [ "$ver" = "hc 1.2.3-literal" ] \
    && ok "fake hc --version prints the given label" \
    || bad "version answer (got ${ver:-<empty>})"
  "$FIX/hc" update >/dev/null 2>&1
  update_rc=$?
  [ "$update_rc" -eq 7 ] \
    && ok "fake hc update exits with the given status" \
    || bad "update answer (rc=$update_rc)"
  "$FIX/hc" server status >/dev/null 2>&1
  server_rc=$?
  [ "$server_rc" -eq 4 ] \
    && ok "fake hc server status exits with the given status" \
    || bad "server status answer (rc=$server_rc)"
  "$FIX/hc" server start >/dev/null 2>&1
  other_rc=$?
  [ "$other_rc" -eq 3 ] \
    && ok "fake hc server without status exits 3" \
    || bad "server start answer (rc=$other_rc)"
else
  bad "cannot run the fake hc answers; scripts/lib/fake-hc.sh is missing"
fi

echo "== hc run success payload has one definition =="
if [ -f "$STUB" ]; then
  payload="$(fake_hc_run_payload 't-run-1' 2>/dev/null || true)"
  [ "$payload" = '{"address":"t-run-1"}' ] \
    && ok "the shared fake hc defines fake_hc_run_payload" \
    || bad "fake_hc_run_payload output (got ${payload:-<empty>})"
  grep -qF 'fake_hc_run_payload "\$addr"' "$STUB" \
    && ok "the shared fake hc run prints the helper payload" \
    || bad "the shared fake hc run restates the success payload"
else
  bad "cannot check fake_hc_run_payload; scripts/lib/fake-hc.sh is missing"
fi
grep -qF 'fake_hc_run_payload' "$DIR/scripts/test-upgrade-docker.sh" \
  && ok "test-upgrade-docker.sh reuses the shared hc run payload helper" \
  || bad "test-upgrade-docker.sh restates the hc run success payload"

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
