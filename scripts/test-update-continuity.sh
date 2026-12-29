#!/usr/bin/env bash
# test-update-continuity.sh - exercises update continuity:
#   1) dev-server-mirror: refusals, apply + volume record, idempotence
#   2) doctor's converged-targets and Kepler-install sections, driven through
#      their named sections (same place + same method per agent, no home-bin
#      shadow, updaters on; Kepler install present/incomplete)
# Root-requiring cases run only under passwordless sudo (a dev-server session
# has it); without it they are skipped, not failed. Fixtures never touch the
# real volume record (DEVSERVER_MIRROR_RECORD points into the fixture).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-uc.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1 (no passwordless sudo here)"; skip=$((skip+1)); }

CAN_SUDO=0
if sudo -n true 2>/dev/null; then CAN_SUDO=1; fi

echo "== 1) dev-server-mirror =="
bash "$DIR/docker/mirror.sh" relative/path >/dev/null 2>&1; [ $? -eq 3 ] && ok "relative path -> exit 3" || bad "relative path exit code"
bash "$DIR/docker/mirror.sh" /config >/dev/null 2>&1;     [ $? -eq 3 ] && ok "/config -> exit 3" || bad "/config exit code"
DEVSERVER_MIRROR_RECORD="$FIX/record" bash "$DIR/docker/mirror.sh" "$FIX/old-home" >/dev/null 2>&1
[ $? -eq 1 ] && ok "non-root -> exit 1 with the sudo hint" || bad "non-root exit code"
if [ "$CAN_SUDO" -eq 1 ]; then
  sudo env DEVSERVER_MIRROR_RECORD="$FIX/record" bash "$DIR/docker/mirror.sh" "$FIX/old-home" >"$FIX/out" 2>&1
  [ -L "$FIX/old-home" ] && ok "applied: $FIX/old-home -> /config" || bad "symlink"
  grep -q "^$FIX/old-home$" "$FIX/record" && ok "volume record written" || bad "record content"
  sudo env DEVSERVER_MIRROR_RECORD="$FIX/record" bash "$DIR/docker/mirror.sh" "$FIX/old-home" >"$FIX/out2" 2>&1
  grep -q "already in place" "$FIX/out2" && ok "idempotent: already in place" || bad "idempotence"
  mkdir -p "$FIX/occupied"
  sudo env DEVSERVER_MIRROR_RECORD="$FIX/record2" bash "$DIR/docker/mirror.sh" "$FIX/occupied" >/dev/null 2>&1
  [ $? -eq 1 ] && [ -d "$FIX/occupied" ] && ok "refuses to replace a real directory" || bad "clobber guard"
  rm -f "$FIX/old-home"
else
  skipd "apply / record / idempotence / clobber cases"
fi

echo "== 2) doctor converged-targets section =="
doctor_harness_build "$FIX/converge-harness.sh" --section converged \
  || bad "converged section harness build failed"

echo "== 2a) doctor Kepler install section =="
doctor_harness_build "$FIX/kepler-harness.sh" --section kepler \
  || bad "Kepler section harness build failed"
mkdir -p "$FIX/kepler/home/.kepler-server/bin" "$FIX/kepler/home/.kepler-server/server" "$FIX/kepler/home/.kepler-server/data"
touch "$FIX/kepler/home/.kepler-server/bin/node" "$FIX/kepler/home/.kepler-server/server/index.js"
chmod +x "$FIX/kepler/home/.kepler-server/bin/node"
out="$(HOME_DIR="$FIX/kepler/home" bash "$FIX/kepler-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    kepler runtime binary executable" \
  && echo "$out" | grep -q "OK    kepler server readable" \
  && ok "complete Kepler runtime -> all install checks OK" || bad "Kepler install case (rc=$rc): $out"
rm "$FIX/kepler/home/.kepler-server/bin/node"
out="$(HOME_DIR="$FIX/kepler/home" bash "$FIX/kepler-harness.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING kepler runtime binary executable" \
  && ok "missing Kepler runtime binary -> MISSING" || bad "Kepler binary case (rc=$rc): $out"
touch "$FIX/kepler/home/.kepler-server/bin/node"
chmod +x "$FIX/kepler/home/.kepler-server/bin/node"
rm "$FIX/kepler/home/.kepler-server/server/index.js"
out="$(HOME_DIR="$FIX/kepler/home" bash "$FIX/kepler-harness.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING kepler server readable" \
  && ok "missing Kepler server entrypoint -> MISSING" || bad "Kepler server case (rc=$rc): $out"

# fixture: a converged install — npm-style symlinks into a lib tree, a home
# with updaters on and no shadow
mkconverged() { # <root>: builds $root/{bin,home} and prints nothing
  local root="$1" t
  mkdir -p "$root/bin" "$root/home/.claude" "$root/home/.copilot" "$root/home/.config/opencode"
  for t in opencode claude copilot pi; do
    mkdir -p "$root/lib/node_modules/pkg-$t"
    printf '#!/usr/bin/env bash\necho %s\n' "$t" > "$root/lib/node_modules/pkg-$t/$t"
    chmod +x "$root/lib/node_modules/pkg-$t/$t"
    ln -sfn "$root/lib/node_modules/pkg-$t/$t" "$root/bin/$t"
  done
  printf '%s' '{"permissions": {"defaultMode": "bypassPermissions"}}' > "$root/home/.claude/settings.json"
  printf '%s' '{}' > "$root/home/.copilot/settings.json"
  printf '%s' '{"permissions": [{"action": "*", "resource": "*", "effect": "allow"}]}' > "$root/home/.config/opencode/opencode.json"
}
run_converge() { # <root> [extra-path]: run the harness, verdict on stdout
  local root="$1" extra="${2:-}"
  HOME_DIR="$root/home" TARGET_BIN_DIR="$root/bin" \
    PATH="${extra:+$extra:}$root/bin:$PATH" bash "$FIX/converge-harness.sh" 2>&1
}

mkconverged "$FIX/healthy"
out="$(run_converge "$FIX/healthy")"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    opencode converged" \
  && echo "$out" | grep -q "OK    pi converged" \
  && echo "$out" | grep -q "OK    opencode updater enabled" \
  && ok "healthy -> all converged + updaters OK, exit 0" || bad "healthy case (rc=$rc): $out"

mkconverged "$FIX/shadow"
mkdir -p "$FIX/shadow/home/.opencode/bin"
touch "$FIX/shadow/home/.opencode/bin/opencode"
out="$(run_converge "$FIX/shadow")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING no opencode shadow outside PATH" \
  && ok "home-bin shadow -> MISSING, exit non-zero" || bad "shadow case (rc=$rc): $out"

mkconverged "$FIX/plainfile"
rm "$FIX/plainfile/bin/pi"
printf '#!/usr/bin/env bash\necho pi\n' > "$FIX/plainfile/bin/pi"
chmod +x "$FIX/plainfile/bin/pi"
out="$(run_converge "$FIX/plainfile")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING pi converged" \
  && ok "non-symlink binary -> method MISSING" || bad "method case (rc=$rc): $out"

mkconverged "$FIX/outside-module"
mkdir -p "$FIX/outside/node_modules/opencode"
printf '#!/usr/bin/env bash\necho opencode\n' > "$FIX/outside/node_modules/opencode/opencode"
chmod +x "$FIX/outside/node_modules/opencode/opencode"
ln -sfn "$FIX/outside/node_modules/opencode/opencode" "$FIX/outside-module/bin/opencode"
out="$(run_converge "$FIX/outside-module")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING opencode converged" \
  && ok "node_modules symlink outside the npm prefix -> MISSING" || bad "outside module case (rc=$rc): $out"

mkconverged "$FIX/stray"
mkdir -p "$FIX/stray/early"
printf '#!/usr/bin/env bash\necho stray\n' > "$FIX/stray/early/opencode"
chmod +x "$FIX/stray/early/opencode"
out="$(run_converge "$FIX/stray" "$FIX/stray/early")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING opencode converged" \
  && ok "PATH resolving elsewhere -> place MISSING" || bad "place case (rc=$rc): $out"

mkconverged "$FIX/off"
printf '%s' '{"permissions": {"defaultMode": "bypassPermissions"}, "env": {"DISABLE_AUTOUPDATER": "1"}}' > "$FIX/off/home/.claude/settings.json"
printf '%s' '{"autoUpdate": false}' > "$FIX/off/home/.copilot/settings.json"
printf '%s' '{"update": "disable"}' > "$FIX/off/home/.config/opencode/opencode.json"
out="$(run_converge "$FIX/off")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING claude updater enabled" \
  && echo "$out" | grep -q "MISSING copilot updater enabled" \
  && echo "$out" | grep -q "MISSING opencode updater enabled" \
  && ok "updater off-switches -> all three MISSING" || bad "updater case (rc=$rc): $out"

mkconverged "$FIX/nofile"
rm "$FIX/nofile/home/.copilot/settings.json"
out="$(run_converge "$FIX/nofile")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING copilot updater enabled" \
  && ok "missing settings file -> MISSING (never a crash)" || bad "missing-file case (rc=$rc): $out"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
