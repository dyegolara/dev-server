#!/usr/bin/env bash
# test-command-surface.sh - proves the skill-command bridge at its observable
# seams (ADR-0010):
#   1. the generated OpenCode command list carries grill-with-spec
#   2. a fresh ACP session advertises it
#   3. doctor treats a missing registration as a broken contract (not a WARN)
#   4. Kepler's global-skills repo-commands payload carries it (when Kepler port
#      files exist; otherwise skipped). Curl exit 7 starts an isolated fixture;
#      a second closed-port probe repeats that recovery after the live probe.
# No Docker daemon and no image build required.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-command-surface.XXXXXX)"
KEPLER_FIXTURE_PID=
stop_kepler_fixture() {
  if [ -n "$KEPLER_FIXTURE_PID" ]; then
    kill "$KEPLER_FIXTURE_PID" 2>/dev/null || true
    wait "$KEPLER_FIXTURE_PID" 2>/dev/null || true
    KEPLER_FIXTURE_PID=
  fi
}
trap 'stop_kepler_fixture; rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v node >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  skipd "node or jq not available"
  echo; echo "PASS=$pass FAIL=$fail SKIP=$skip"; exit 0
fi

# The ACP probe's binary seam: a fake adapter over stdio pins the accepted
# session/update path without OpenCode. It sends the commands the same way the
# real adapter does, as an available_commands_update notification.
FAKE_ACP="$FIX/fake-acp.mjs"
cat > "$FAKE_ACP" <<'EOF'
#!/usr/bin/env node
import readline from "node:readline";

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const mode = process.env.FAKE_ACP_MODE ?? "notification";
const session = { sessionId: "fake-session" };

readline.createInterface({ input: process.stdin }).on("line", (line) => {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  if (message.id === 1) {
    send({ jsonrpc: "2.0", id: 1, result: {} });
    return;
  }
  if (message.id !== 2) return;
  if (mode === "session-new") {
    send({ jsonrpc: "2.0", id: 2, result: { ...session, availableCommands: [{ name: "session-new-command" }] } });
    return;
  }
  send({ jsonrpc: "2.0", id: 2, result: session });
  send({
    jsonrpc: "2.0",
    method: "session/update",
    params: { ...session, update: { sessionUpdate: "available_commands_update", availableCommands: [{ name: "fake-command" }] } },
  });
});
EOF
chmod +x "$FAKE_ACP"

out="$(OPENCODE_BIN="$FAKE_ACP" ACP_TIMEOUT_MS=5000 node "$DIR/scripts/acp-command-list.mjs" "$FIX" 2>"$FIX/fake-acp.err")"; rc=$?
[ "$rc" -eq 0 ] && jq -e 'index("fake-command") != null' <<<"$out" >/dev/null 2>&1 \
  && ok "the ACP probe lists the commands a session/update notification advertises" \
  || bad "ACP notification path (rc=$rc): $out $(tail -1 "$FIX/fake-acp.err" 2>/dev/null)"

out="$(OPENCODE_BIN="$FAKE_ACP" FAKE_ACP_MODE=session-new ACP_TIMEOUT_MS=1000 node "$DIR/scripts/acp-command-list.mjs" "$FIX" 2>"$FIX/fake-session-new.err")"; rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] && grep -q "no available_commands_update" "$FIX/fake-session-new.err" \
  && ok "the ACP probe does not accept commands carried on the session/new result" \
  || bad "ACP session/new fallback still accepted (rc=$rc): $out"

# The real dev-server skill packs plus the grill-with-spec the image's external
# packs provide. The generator output is the command list the build ships, so
# the assertion reads the build output, not a file the test wrote itself.
ROOT="$FIX/skills"
mkdir -p "$ROOT"
cp -R "$DIR/docker/skill-packs/." "$ROOT/"
mkdir -p "$ROOT/grill-with-spec"
cat > "$ROOT/grill-with-spec/SKILL.md" <<'EOF'
---
name: grill-with-spec
description: Software-factory chain entry for the command-surface probe.
---
body
EOF
REG="$FIX/registry.json"
node "$DIR/docker/skill-commands.mjs" "$ROOT" "$REG" >/dev/null 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "generator produces the registry from the real packs" || bad "generator exit $rc"

jq -e 'has("grill-with-spec") and has("dev-server-api") and has("dev-server-environment") and has("dev-server-maestro")' "$REG" >/dev/null 2>&1 \
  && ok "the generated OpenCode command registry carries grill-with-spec and the baked skills" \
  || bad "grill-with-spec or a baked skill missing from the generated command registry"
jq -e '.["grill-with-spec"].template | type == "string" and contains("skill tool")' "$REG" >/dev/null 2>&1 \
  && ok "the command template loads the skill with the skill tool" \
  || bad "command template does not load the skill"

# The boot merge contract (ADR-0010): drive the library the
# entrypoint sources against a pre-existing user configuration. The assertions
# cover key preservation, the image-owned marker and stale-command removal on a
# later boot -- the command-surface seam is where this behaviour is observable.
# shellcheck disable=SC1091
. "$DIR/docker/skill-commands.sh"
HOME_FIX="$FIX/home"
CFG="$HOME_FIX/.config/opencode/opencode.json"
MARKER="$HOME_FIX/.dev-server/opencode-skill-commands"
mkdir -p "$(dirname "$CFG")"
jq -n '{
  "$schema": "https://opencode.ai/config.json",
  model: "user/model",
  theme: "user-theme",
  commands: { "user-command": { description: "user-owned command", template: "user template" } }
}' > "$CFG"

skill_commands_merge "$CFG" "$REG" "$MARKER" \
  && ok "the boot merge runs against a pre-existing user configuration" \
  || bad "the boot merge failed on a user configuration"
jq -e '.["$schema"] == "https://opencode.ai/config.json"
       and .model == "user/model" and .theme == "user-theme"' "$CFG" >/dev/null 2>&1 \
  && ok "the boot merge preserves every non-image key" \
  || bad "a non-image key was lost or rewritten: $(jq -c . "$CFG" 2>/dev/null | head -c 300)"
jq -e '.commands["user-command"].template == "user template"' "$CFG" >/dev/null 2>&1 \
  && ok "the boot merge keeps the user's own command under the image-owned commands key" \
  || bad "the user's own command was lost: $(jq -c '.commands' "$CFG" 2>/dev/null | head -c 300)"
jq -e --slurpfile registry "$REG" \
  '.commands as $c | ($registry[0] | to_entries | all(. as $e | $c[$e.key] == $e.value))' \
  "$CFG" >/dev/null 2>&1 \
  && ok "the boot merge adds every registry command with its exact description and template" \
  || bad "a registry command is missing or differs: $(jq -c '.commands | keys' "$CFG" 2>/dev/null)"
marker_names="$(sort "$MARKER" 2>/dev/null | tr '\n' ' ')"
registry_names="$(jq -r 'keys[]' "$REG" | sort | tr '\n' ' ')"
[ -n "$marker_names" ] && [ "$marker_names" = "$registry_names" ] \
  && ok "the volume marker records the image-owned command names" \
  || bad "marker names (got: '$marker_names', want: '$registry_names')"

# A later boot against a registry that no longer carries one image-owned
# command: that command is removed, the user's state survives, and the marker
# is updated to the new image-owned set.
jq 'del(."dev-server-environment")' "$REG" > "$FIX/registry-2.json"
skill_commands_merge "$CFG" "$FIX/registry-2.json" "$MARKER" \
  && ok "a later boot merges the rebuilt registry" \
  || bad "a later boot could not merge the rebuilt registry"
jq -e '.commands["dev-server-environment"] == null' "$CFG" >/dev/null 2>&1 \
  && ok "a command whose skill left the image is removed on the next boot" \
  || bad "the stale command survived: $(jq -c '.commands | keys' "$CFG" 2>/dev/null)"
jq -e '.commands["grill-with-spec"] != null
       and .commands["user-command"].template == "user template"
       and .model == "user/model" and .theme == "user-theme"' "$CFG" >/dev/null 2>&1 \
  && ok "stale-command removal keeps the user's commands and non-image keys" \
  || bad "user state lost on stale-command removal: $(jq -c . "$CFG" 2>/dev/null | head -c 300)"
grep -qx "dev-server-environment" "$MARKER" 2>/dev/null \
  && bad "the marker still lists the removed command" \
  || ok "the marker is rewritten to the new image-owned names"

if command -v opencode >/dev/null 2>&1; then
  names="$FIX/acp-names.json"
  acp_probe() {
    HOME="$HOME_FIX" XDG_CONFIG_HOME="$HOME_FIX/.config" XDG_DATA_HOME="$HOME_FIX/.local/share" \
      XDG_CACHE_HOME="$HOME_FIX/.cache" XDG_STATE_HOME="$HOME_FIX/.local/state" \
      ACP_TIMEOUT_MS=60000 node "$DIR/scripts/acp-command-list.mjs" "$FIX" >"$names" 2>"$FIX/acp.err"
  }
  # OpenCode may still be wiring its background service when the first fresh
  # session starts; one retry keeps a service-start race from reading as a
  # missing command surface.
  acp_ok=0
  for attempt in 1 2; do
    acp_probe; rc=$?
    if [ "$rc" -eq 0 ] && jq -e 'index("grill-with-spec") != null' "$names" >/dev/null 2>&1; then
      acp_ok=1; break
    fi
    sleep 2
  done
  if [ "$acp_ok" -eq 1 ]; then
    ok "a fresh ACP session advertises grill-with-spec"
  else
    bad "fresh ACP session (rc=$rc): $(cat "$names" 2>/dev/null | head -c 200) $(cat "$FIX/acp.err" 2>/dev/null | tail -3)"
  fi
else
  skipd "opencode is not installed; ACP session probe skipped"
fi

# doctor's registration check is a hard check, and its ADR-0012 drop surface
# is a WARN in the same `skill-commands` section. The shared builder drives
# the real Doctor in that mode; this test asserts only the printed lines.
HARNESS="$FIX/doctor-skill-harness.sh"
doctor_harness_build "$HARNESS" --section skill-commands \
  || bad "skill-commands section harness build failed"
mkdir -p "$FIX/doctor-home/.config/opencode"
out="$(HOME_DIR="$FIX/doctor-home" skill_packs="$FIX/no-skill-packs" bash "$HARNESS" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING opencode skill commands registered" \
  && ok "doctor fails when the registration is missing (hard check)" \
  || bad "doctor missing-registration case (rc=$rc): $out"
cp "$CFG" "$FIX/doctor-home/.config/opencode/opencode.json"
out="$(HOME_DIR="$FIX/doctor-home" skill_packs="$FIX/no-skill-packs" bash "$HARNESS" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    opencode skill commands registered" \
  && ok "doctor passes when the registration is present" \
  || bad "doctor present-registration case (rc=$rc): $out"

# A baked skill left without an image-owned command is a WARN line, and a WARN
# alone never fails the contract (the hard registration check still passes).
SKILL_PACKS_FIX="$FIX/skill-packs"
mkdir -p "$SKILL_PACKS_FIX/with-command/vendor/copy" "$SKILL_PACKS_FIX/without-command"
printf '%s\n' '---' 'name: with-command' 'description: has an image-owned command' '---' > "$SKILL_PACKS_FIX/with-command/SKILL.md"
printf '%s\n' '---' 'name: without-command' 'description: left out of the command record' '---' > "$SKILL_PACKS_FIX/without-command/SKILL.md"
# a vendored nested copy (the live auth-skills shape) must not be walked
printf '%s\n' '---' 'name: copy' 'description: vendored nested copy' '---' > "$SKILL_PACKS_FIX/with-command/vendor/copy/SKILL.md"
SKILL_HOME="$FIX/skill-surface-home"
mkdir -p "$SKILL_HOME/.dev-server" "$SKILL_HOME/.config/opencode"
cp "$CFG" "$SKILL_HOME/.config/opencode/opencode.json"
printf 'with-command\n' > "$SKILL_HOME/.dev-server/opencode-skill-commands"
out="$(HOME_DIR="$SKILL_HOME" skill_packs="$SKILL_PACKS_FIX" bash "$HARNESS" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "WARN" \
  && echo "$out" | grep -q "without-command" \
  && echo "$out" | grep -q "no image-owned" \
  && echo "$out" | grep -qF -- "$SKILL_HOME/.dev-server/opencode-skill-commands" \
  && ok "doctor WARNs a baked skill left without a command (skill, reason, record) and does not fail" \
  || bad "doctor missing-command WARN (rc=$rc): $out"
echo "$out" | grep -q "WARN.*with-command" \
  && bad "doctor WARNs a skill that has a command: $out" \
  || ok "doctor does not WARN a skill that has an image-owned command"
echo "$out" | grep -q "vendor" \
  && bad "doctor walked into a skill (vendored copy named): $out" \
  || ok "doctor's baked-skill walk is leaf-shaped"

# Kepler's global-skills payload: the same command surface through the running
# Kepler service. The live config is what the entrypoint merged at boot, so this
# also proves the boot bridge on a container. A host with no Kepler install
# skips (there is no payload to assert). When the port files exist but nothing
# listens, start an isolated Kepler fixture (hermetic listener) and probe that.
KEPLER_SERVER="${KEPLER_SERVER:-/config/.kepler-server/server/index.js}"
KEPLER_DATA="${KEPLER_DATA:-${HOME:-/config}/.kepler-server/data}"
kepler_curl_probe() {
  local data_dir="$1" host port token
  host="$(cat "$data_dir/server.host" 2>/dev/null || echo 127.0.0.1)"
  port="$(cat "$data_dir/server.port")"
  token="$(cat "$data_dir/server.token")"
  body="$(jq -n --arg cwd "${HOME:-/config}" '{adapterId: "opencode", cwd: $cwd}')"
  payload="$FIX/kepler-repo-commands.json"
  : >"$FIX/kepler.err"
  curl -sS -m 60 -X POST \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -d "$body" "http://$host:$port/agent/repo-commands/refresh" > "$payload" 2>"$FIX/kepler.err"
  return $?
}
kepler_pick_ephemeral_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
CURL_EXIT_CONNECT_FAILURE=7
kepler_fixture_start() {
  local data_dir port i
  [ -r "$KEPLER_SERVER" ] || return 1
  data_dir="$FIX/kepler-fixture-data"
  mkdir -p "$data_dir"
  port="$(kepler_pick_ephemeral_port)"
  node "$KEPLER_SERVER" --data-dir "$data_dir" --port "$port" --host 127.0.0.1 \
    --json-ready --isolated >"$FIX/kepler-fixture.log" 2>&1 &
  KEPLER_FIXTURE_PID=$!
  i=0
  while [ "$i" -lt 120 ]; do
    if [ -r "$data_dir/server.port" ] && [ -r "$data_dir/server.token" ]; then
      return 0
    fi
    sleep 0.25
    i=$((i + 1))
  done
  stop_kepler_fixture
  return 1
}
kepler_assert_global_skills_payload() {
  local rc="$1"
  if [ "$rc" -ne 0 ] || ! jq -e . "$FIX/kepler-repo-commands.json" >/dev/null 2>&1; then
    bad "Kepler global-skills payload unreadable (curl exit $rc; $(tail -1 "$FIX/kepler.err" 2>/dev/null))"
  elif jq -e '[.commands[].name] | index("grill-with-spec") != null' "$FIX/kepler-repo-commands.json" >/dev/null 2>&1; then
    ok "Kepler's global-skills repo-commands payload carries grill-with-spec"
  else
    bad "Kepler payload is missing grill-with-spec (commands: $(jq -r '[.commands[].name] | join(",")' "$FIX/kepler-repo-commands.json" 2>/dev/null | head -c 300))"
  fi
}
kepler_recover_exit7_with_fixture() {
  local rc="$1"
  if [ "$rc" -ne 0 ] && [ "$rc" -eq "$CURL_EXIT_CONNECT_FAILURE" ] && kepler_fixture_start; then
    kepler_curl_probe "$FIX/kepler-fixture-data"
    rc=$?
  fi
  return "$rc"
}
kepler_global_skills_probe() {
  local data_dir="$1"
  if ! command -v curl >/dev/null 2>&1; then
    bad "Kepler is installed but curl is unavailable; cannot probe the global-skills payload"
    skipd "curl unavailable; hermetic closed-port probe skipped"
    return
  fi
  if ! command -v jq >/dev/null 2>&1; then
    skipd "jq unavailable; hermetic closed-port probe skipped"
    return
  fi
  kepler_curl_probe "$data_dir"
  live_rc=$?
  if [ "$live_rc" -eq 0 ]; then
    kepler_assert_global_skills_payload "$live_rc"
  else
    kepler_recover_exit7_with_fixture "$live_rc"
    probe_rc=$?
    kepler_assert_global_skills_payload "$probe_rc"
  fi
  if [ ! -r "$KEPLER_SERVER" ]; then
    skipd "kepler-server program unreadable at $KEPLER_SERVER; hermetic closed-port probe skipped"
  else
    hermetic_data="$FIX/kepler-unreachable-data"
    mkdir -p "$hermetic_data"
    closed_port="$(kepler_pick_ephemeral_port)"
    printf '127.0.0.1\n' >"$hermetic_data/server.host"
    printf '%s\n' "$closed_port" >"$hermetic_data/server.port"
    printf 'hermetic-token\n' >"$hermetic_data/server.token"
    stop_kepler_fixture
    kepler_curl_probe "$hermetic_data"
    hermetic_rc=$?
    kepler_recover_exit7_with_fixture "$hermetic_rc"
    recover_rc=$?
    if [ "$recover_rc" -eq "$CURL_EXIT_CONNECT_FAILURE" ]; then
      bad "Kepler hermetic: isolated fixture did not recover after curl exit $CURL_EXIT_CONNECT_FAILURE"
    else
      kepler_assert_global_skills_payload "$recover_rc"
    fi
  fi
  stop_kepler_fixture
}
if [ -r "$KEPLER_DATA/server.port" ] && [ -r "$KEPLER_DATA/server.token" ]; then
  kepler_global_skills_probe "$KEPLER_DATA"
else
  skipd "no Kepler install at $KEPLER_DATA; global-skills payload probe skipped"
fi

echo "== Kepler precondition PATH coverage =="
kepler_tool_shim() {
  local dir="$1" hide="$2" tool src
  shift 2
  mkdir -p "$dir"
  for tool in "$@"; do
    [ "$tool" = "$hide" ] && continue
    src="$(command -v "$tool")" || { echo "kepler_tool_shim: $tool not on PATH" >&2; return 1; }
    ln -sfn "$src" "$dir/$tool"
  done
}
kepler_precond_run() {
  local shim_path="$1" data_dir="$2"
  (
    ok() { echo "PASS: $1"; }
    bad() { echo "FAIL: $1"; }
    skipd() { echo "SKIP: $1"; }
    PATH="$shim_path" kepler_global_skills_probe "$data_dir"
  )
}
kepler_precond_hidden_tool() {
  local hide="$1" shim_dir log
  shim_dir="$FIX/shim-no-$hide"
  log="$FIX/kepler-precond-$hide.log"
  if kepler_tool_shim "$shim_dir" "$hide" "${KEPLER_TOOLS[@]}"; then
    if PATH="$shim_dir" command -v "$hide" >/dev/null 2>&1; then
      bad "${hide}-hide shim still exposes $hide"
    else
      ok "${hide}-hide shim hides $hide"
    fi
  else
    bad "could not build the ${hide}-hide shim"
  fi
  kepler_precond_run "$shim_dir" "$KEPLER_PRECOND_DATA" >"$log" 2>&1 || true
  case "$hide" in
  curl)
    grep -q 'FAIL: Kepler is installed but curl is unavailable' "$log" \
      && ok "missing curl fails the installed Kepler probe under a PATH shim" \
      || bad "installed probe did not fail when curl was hidden: $(cat "$log")"
    grep -q 'SKIP: curl unavailable; hermetic closed-port probe skipped' "$log" \
      && ok "missing curl skips the hermetic closed-port probe with a named line" \
      || bad "hermetic curl SKIP missing when curl was hidden: $(cat "$log")"
    ;;
  jq)
    grep -q 'SKIP: jq unavailable; hermetic closed-port probe skipped' "$log" \
      && ok "missing jq skips the hermetic closed-port probe with a named line" \
      || bad "hermetic jq SKIP missing when jq was hidden: $(cat "$log")"
    ! grep -q 'SKIP: node or jq not available' "$log" \
      && ok "hermetic jq SKIP is not the whole-file node/jq gate" \
      || bad "hermetic jq path incorrectly hit the whole-file skip"
    ;;
  *)
    bad "kepler_precond_hidden_tool: unsupported hide=$hide"
    ;;
  esac
}
KEPLER_PRECOND_DATA="$FIX/kepler-precond-data"
mkdir -p "$KEPLER_PRECOND_DATA"
printf '127.0.0.1\n' >"$KEPLER_PRECOND_DATA/server.host"
printf '49999\n' >"$KEPLER_PRECOND_DATA/server.port"
printf 'precond-token\n' >"$KEPLER_PRECOND_DATA/server.token"
KEPLER_TOOLS=(node jq python3 bash mkdir printf cat kill wait sleep tail curl)
kepler_precond_hidden_tool curl
kepler_precond_hidden_tool jq

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
