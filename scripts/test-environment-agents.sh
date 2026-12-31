#!/usr/bin/env bash
# test-environment-agents.sh - proves the always-loaded environment contract
# (ADR-0011):
#   1. the source carries every required section
#   2. delivery creates/refreshes the image link and never clobbers user state
#   3. doctor hard-checks delivery (missing/wrong link fails, user state passes)
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
SRC="$DIR/docker/environment-AGENTS.md"
FIX="$(mktemp -d /tmp/test-env-agents.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

has() { grep -qiF -- "$1" "$SRC"; }
echo "== source: required sections and shape =="
[ -s "$SRC" ] && ok "source exists and is not empty" || bad "source missing"
for required in \
  "disposable" \
  "volume" \
  "Docker daemon" \
  "Linear" \
  "GitKraken MCP" \
  "PostgreSQL" \
  "stopped" \
  "pg_ctl" \
  "5432" \
  "localhost:5432" \
  "database" \
  "/config/.dev-server/postgres" \
  "baked skill" \
  "/grill-with-spec" \
  "/skills" \
  "dev-server-environment" \
  "dev-server-api" \
  "Settings API" \
  "MCP" \
  "/run/dev-server/api-read-token" \
  "only when the user asks" \
  "agent-browser" \
  "maestro" \
  "emulator" \
  "doctor" \
  "preview" \
  "--report-gap"; do
  has "$required" && ok "source mentions '$required'" || bad "source is missing '$required'"
done
if grep -qF 'Orchestration goes through Kepler' "$SRC"; then
  bad "source still routes orchestration through Kepler"
else
  ok "source does not route orchestration through Kepler"
fi
lines="$(wc -l < "$SRC")"
[ "$lines" -le 80 ] && ok "source stays short and always-loaded ($lines lines)" \
  || bad "source is too long for an always-loaded document ($lines lines)"
grep -qE '5454|DEVSERVER_POSTGRES' "$SRC" && bad "source still carries the old postgres alias/opt-out" \
  || ok "source carries no project-specific postgres alias or opt-out"

echo "== boot delivery =="
# shellcheck disable=SC1091
. "$DIR/docker/environment-contract.sh"
IMAGE="$FIX/image"
mkdir -p "$IMAGE" "$FIX/home"
printf 'image source\n' > "$IMAGE/environment-AGENTS.md"
printf 'old image source\n' > "$IMAGE/old-AGENTS.md"
printf 'sibling image source\n' > "$IMAGE/sibling-AGENTS.md"
IMG_SRC="$IMAGE/environment-AGENTS.md"
DEST="$FIX/home/AGENTS.md"

out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ -L "$DEST" ] && [ "$(readlink "$DEST")" = "$IMG_SRC" ]; then
  ok "first boot creates the volume-root AGENTS.md as the image link"
else
  bad "first-boot link (rc=$rc): $out"
fi

ln -sfn "$IMAGE/old-AGENTS.md" "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(readlink "$DEST")" = "$IMG_SRC" ] && echo "$out" | grep -q "refreshed"; then
  ok "a rebuild refreshes the image's own link"
else
  bad "image-link refresh (rc=$rc): $out"
fi

rm -f "$DEST"; ln -s "$IMAGE/sibling-AGENTS.md" "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(readlink "$DEST")" = "$IMG_SRC" ] && echo "$out" | grep -q "refreshed"; then
  ok "a link to a sibling image file is refreshed as image-owned"
else
  bad "sibling-image-link refresh (rc=$rc): $out"
fi

rm -f "$DEST"; printf 'my own contract\n' > "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -L "$DEST" ] && [ "$(cat "$DEST")" = "my own contract" ] && echo "$out" | grep -q "kept user file"; then
  ok "a user file at the volume root is never touched"
else
  bad "user-file preservation (rc=$rc): $out"
fi

rm -f "$DEST"; mkdir "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ -d "$DEST" ] && [ ! -L "$DEST" ] \
   && echo "$out" | grep -q "non-regular" && ! echo "$out" | grep -q "user file"; then
  ok "a non-regular entry at the volume root is kept and named as such"
else
  bad "non-regular-entry preservation (rc=$rc): $out"
fi
rmdir "$DEST"

printf 'my linked contract\n' > "$FIX/user-AGENTS.md"
rm -f "$DEST"; ln -s "$FIX/user-AGENTS.md" "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(readlink "$DEST")" = "$FIX/user-AGENTS.md" ] && echo "$out" | grep -q "kept user symlink"; then
  ok "a user symlink at the volume root is user state"
else
  bad "user-symlink preservation (rc=$rc): $out"
fi

mkdir "$FIX/user-dir"
rm -f "$DEST"; ln -s "$FIX/user-dir" "$DEST"
out="$(environment_contract_ensure "$IMG_SRC" "$DEST")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(readlink "$DEST")" = "$FIX/user-dir" ] && echo "$out" | grep -q "kept user symlink"; then
  ok "a user symlink to a non-file is kept, never clobbered"
else
  bad "user-symlink-to-non-file preservation (rc=$rc): $out"
fi

out="$(environment_contract_ensure "$FIX/missing-AGENTS.md" "$FIX/home2/AGENTS.md")"; rc=$?
[ "$rc" -eq 6 ] && ok "a missing image source is reported, not linked" || bad "missing source (rc=$rc): $out"

echo "== doctor delivery check =="
doctor_harness_build "$FIX/doctor-env.sh" --section environment \
  || bad "environment section harness build failed"

DHOME="$FIX/doctor-home"
mkdir -p "$DHOME"
run_doctor_env() { HOME_DIR="$DHOME" env_source="$IMG_SRC" bash "$FIX/doctor-env.sh" 2>&1; }
out="$(run_doctor_env)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING environment AGENTS.md delivery" \
  && ok "missing delivery is a hard failure" || bad "doctor missing case (rc=$rc): $out"

mkdir "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING environment AGENTS.md delivery" \
  && ok "a non-regular entry is a hard failure" || bad "doctor non-regular-entry case (rc=$rc): $out"
rmdir "$DHOME/AGENTS.md"

printf 'user contract\n' > "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "user state" \
  && ok "a user file is reported as user state (contract holds)" || bad "doctor user-file case (rc=$rc): $out"

chmod 000 "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING environment AGENTS.md delivery" \
  && ok "an unreadable user file is a broken delivery" || bad "doctor unreadable-user-file case (rc=$rc): $out"
out="$(environment_contract_ensure "$IMG_SRC" "$DHOME/AGENTS.md")"; rc=$?
chmod 600 "$DHOME/AGENTS.md"
if [ "$rc" -eq 0 ] && [ ! -L "$DHOME/AGENTS.md" ] \
   && [ "$(cat "$DHOME/AGENTS.md")" = "user contract" ] && echo "$out" | grep -q "kept user file"; then
  ok "boot preserves an unreadable user file"
else
  bad "boot unreadable-user-file preservation (rc=$rc): $out"
fi

rm -f "$DHOME/AGENTS.md"; ln -s "$IMG_SRC" "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "is the image link" \
  && ok "the image link is the delivered contract" || bad "doctor image-link case (rc=$rc): $out"

rm -f "$DHOME/AGENTS.md"; ln -s "$IMAGE/sibling-AGENTS.md" "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
if [ "$rc" -eq 0 ] && echo "$out" | grep -q "is the image link" && ! echo "$out" | grep -q "user state"; then
  ok "a sibling image link is reported as the image link, not user state"
else
  bad "doctor sibling-image-link case (rc=$rc): $out"
fi

rm -f "$DHOME/AGENTS.md"; ln -s "$FIX/user-AGENTS.md" "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "user state" \
  && ok "a user symlink is reported as user state" || bad "doctor user-symlink case (rc=$rc): $out"

rm -f "$DHOME/AGENTS.md"; ln -s "$FIX/user-dir" "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING environment AGENTS.md delivery" \
  && ok "a user symlink to a non-file is a broken delivery" || bad "doctor user-symlink-to-non-file case (rc=$rc): $out"

rm -f "$DHOME/AGENTS.md"; ln -s "$IMAGE/gone.md" "$DHOME/AGENTS.md"
out="$(run_doctor_env)"; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING environment AGENTS.md delivery"; then
  ok "a dangling image link is a hard failure"
else
  bad "doctor dangling-link case (rc=$rc): $out"
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
