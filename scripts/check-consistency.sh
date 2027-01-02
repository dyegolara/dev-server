#!/usr/bin/env bash
# check-consistency.sh - fails when a copied list drifts from its source.
# Sources and copies: the injected-key whitelist lives in the entrypoint
# (source, parsed by extract-agent-keys.sh); the compose template and the
# example env file must carry the same key set. Run by `make build` and by
# deploy.sh before every image build.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/extract-agent-keys.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/old-lock-fixture.sh"

src="$(extract_agent_keys "$DIR/entrypoint.sh")"
[ -n "$src" ] || { echo "check-consistency: no whitelist found in the entrypoint" >&2; exit 1; }

keys_from_compose() {
  grep -E '^ +[A-Z_]+:' "$DIR/docker-compose.yml" | grep -v 'DEVSERVER_' \
    | cut -d: -f1 | tr -d ' ' | sort -u
}
keys_from_env_example() {
  sed -n '/per-instance/,/toolchain versions/p' "$DIR/.env.example" \
    | grep -oE '^# *[A-Z_]+=' | sed 's/^# *//; s/=$//' | sort -u
}

status=0
compare() { # <copy name> <keys as parsed from that copy>
  if [ "$src" != "$2" ]; then
    echo "check-consistency: $1 key set drifted from the entrypoint whitelist:" >&2
    diff <(printf '%s\n' "$src") <(printf '%s\n' "$2") >&2 || true
    status=1
  fi
}
compare compose "$(keys_from_compose)"
compare env-file "$(keys_from_env_example)"

# doctor's managed provider-key list is a copy of the settings API's provider
# key variables plus aliases (settings.mjs is the source): adding a provider or
# alias on one side only must fail here instead of drifting silently. A host
# without node skips this pin (ADR-0013 host-conditional skips).
provider_key_pin_skipped=0
if command -v node >/dev/null 2>&1; then
  settings_provider_keys="$(
    node --input-type=module -e '
      import { pathToFileURL } from "node:url";
      const m = await import(pathToFileURL(process.argv[1]).href);
      const names = new Set();
      for (const provider of Object.keys(m.PROVIDER_KEY_VARS)) {
        for (const name of m.providerKeyNames(provider)) names.add(name);
      }
      console.log([...names].sort().join("\n"));
    ' "$DIR/docker/settings-api/settings.mjs"
  )" || { echo "check-consistency: cannot list provider key names from docker/settings-api/settings.mjs" >&2; status=1; }
  doctor_provider_keys="$(
    sed -n 's/^[[:space:]]*MANAGED_PROVIDER_KEYS="\([^"]*\)".*/\1/p' "$DIR/docker/doctor.sh" \
      | tr -s '[:space:]' '\n' | sed '/^$/d' | sort -u
  )"
  if [ -n "$settings_provider_keys" ] && [ "$settings_provider_keys" != "$doctor_provider_keys" ]; then
    echo "check-consistency: doctor MANAGED_PROVIDER_KEYS drifted from settings.mjs provider keys/aliases:" >&2
    diff <(printf '%s\n' "$settings_provider_keys") <(printf '%s\n' "$doctor_provider_keys") >&2 || true
    status=1
  fi
else
  echo "SKIP: doctor MANAGED_PROVIDER_KEYS pin (node not installed here)"
  provider_key_pin_skipped=1
fi

# internal test-seam names: the seam registry's TEST_SEAM_ENV_KEYS is the single
# source and docker/seam-clearing.sh is the generated boot-clearing artifact.
# Regenerate and compare (lockfile-style freshness); nothing parses entrypoint
# bash or docs/api.md (ADR-0022 decision 2).
seam_pin_skipped=0
if command -v node >/dev/null 2>&1; then
  generated_seams="$(mktemp)"
  if node "$DIR/scripts/generate-seam-clearing.mjs" > "$generated_seams"; then
    if ! cmp -s "$DIR/docker/seam-clearing.sh" "$generated_seams"; then
      echo "check-consistency: docker/seam-clearing.sh is stale (regenerate with: node scripts/generate-seam-clearing.mjs > docker/seam-clearing.sh)" >&2
      diff -u "$DIR/docker/seam-clearing.sh" "$generated_seams" >&2 || true
      status=1
    fi
  else
    echo "check-consistency: cannot generate docker/seam-clearing.sh from seams.mjs" >&2
    status=1
  fi
  rm -f "$generated_seams"
else
  echo "SKIP: internal test-seam clearing artifact freshness (node not installed)"
  seam_pin_skipped=1
fi

require_named() { # <label> <literal pattern> <file...>
  local label="$1" pattern="$2" f
  shift 2
  for f in "$@"; do
    grep -qF -- "$pattern" "$DIR/$f" \
      || { echo "check-consistency: $label drifted from $f" >&2; status=1; }
  done
}

require_code_named() { # <label> <function name> <file...>: non-comment calls
  local label="$1" pattern="$2" f
  shift 2
  for f in "$@"; do
    grep -v '^[[:space:]]*#' "$DIR/$f" \
      | grep -E "(^|[^A-Za-z0-9_])${pattern}([^A-Za-z0-9_]|$)" >/dev/null \
      || { echo "check-consistency: $label drifted from $f" >&2; status=1; }
  done
}

# the headless-chromium command is mirrored by docs/tools.md, the browser skill
# and the payload's smoke; a comment cannot hold three copies in sync
chromium_cmd='chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank'
require_named "chromium smoke command" "$chromium_cmd" \
  docs/tools.md docker/skill-packs/dev-server-browsers/SKILL.md docker/doctor.sh

# agent-browser's executable path is named by the login profile (producer) and
# the browser skill (what agents are told); a rename would leave the skill
# claiming a path the session never exports
require_named "agent-browser executable path" 'AGENT_BROWSER_EXECUTABLE_PATH' \
  docker/profile-dev-server.sh docker/skill-packs/dev-server-browsers/SKILL.md

# ponytail's SKILL.md path is named by the login profile and session env writer
# (producers) and doctor (reader); a rename would leave the chain pointing at a
# path sessions never export.
require_named "ponytail skill path export" 'PONYTAIL_SKILL_PATH' \
  docker/profile-dev-server.sh docker/settings-api/publish-env.mjs docker/doctor.sh GLOSSARY.md

# the Maestro skill is named by the build (assertion), doctor (link check) and
# the environment skill (the device-limit pointer); a rename on one side would
# silently drop the skill or its doctor check
require_named "maestro skill" 'dev-server-maestro' \
  Dockerfile docker/doctor.sh docker/skill-packs/dev-server-environment/SKILL.md

# the Settings API skill is named by the build (assertion), doctor (link
# check), the environment skill (pointer) and its own frontmatter; the mirror
# path, MCP route and port it documents are pinned to the runtime that serves
# them
require_named "api skill" 'dev-server-api' \
  Dockerfile docker/doctor.sh docker/skill-packs/dev-server-environment/SKILL.md \
  docker/skill-packs/dev-server-api/SKILL.md
require_named "api read-token mirror path" '/run/dev-server/api-read-token' \
  docker/settings-api/runtime.mjs docker/skill-packs/dev-server-api/SKILL.md
require_named "api MCP endpoint path" '/mcp' \
  docker/settings-api/server.mjs docker/skill-packs/dev-server-api/SKILL.md
require_named "settings API port" '7322' \
  docker/settings-api/runtime.mjs docker/skill-packs/dev-server-api/SKILL.md

# the Chromium container flags are sourced by Debian's launcher; the path is
# named by the build (producer) and the pitfall record (why it exists)
require_named "chromium container flags path" '/etc/chromium.d/dev-server' \
  Dockerfile docs/PITFALLS.md

# the path mirror's volume record is named by the payload (mirror.sh), the
# boot consumer (entrypoint) and the skill (removal instructions): three
# copies of one string
require_named "path-mirror volume record" '/config/.dev-server/path-mirror' \
  docker/mirror.sh entrypoint.sh docker/skill-packs/dev-server-environment/SKILL.md

# the local Postgres data directory is named by the writer (entrypoint), the
# reader (doctor) and the agent-facing instructions (environment skill)
require_named "postgres data path" '.dev-server/postgres' \
  entrypoint.sh docker/doctor.sh docker/skill-packs/dev-server-environment/SKILL.md

# the documented pg_ctl start/status/stop block is copied into the three
# documents on purpose (each must be usable on its own); keep the copies in
# sync so a port or log-path change cannot land in only one of them
postgres_cmds=(
  'PGDATA=/config/.dev-server/postgres'
  '/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" -l /config/.dev-server/logs/postgres.log start'
  '/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" status'
  '/usr/lib/postgresql/*/bin/pg_ctl -D "$PGDATA" stop'
)
for cmd in "${postgres_cmds[@]}"; do
  require_named "postgres pg_ctl command '$cmd'" "$cmd" \
    docs/tools.md docker/environment-AGENTS.md docker/skill-packs/dev-server-environment/SKILL.md
done

# the versioned-bin resolution is copied into the image build's pg_bin
# assignment and the lifecycle library's postgres_bin_dir(): pin each site's
# whole expression, so a new directory layout, a different sort or a dropped
# guard cannot land in one copy only. The literals differ because the sites'
# error suppression deliberately differs (the build fails loud, the library
# resolves error-suppressed for its callers).
require_named "postgres versioned-bin resolution (build)" \
  'ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)' Dockerfile
require_named "postgres versioned-bin resolution (postgres library)" \
  'ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1 || true' docker/postgres.sh

# doctor's check list is stated in three facing documents (docs/tools.md,
# GLOSSARY, environment skill). The glossary heads its run with the defined term
# "Kepler-for-dev-server install", so pin the shared run from the permissions
# check onward: from there the checks are one list, and a check added, removed
# or renamed in one copy alone must fail here instead of drifting silently
doctor_checks='install/update/run/read permissions, npm prefix, managed keys, browser stack, UI tooling, local Postgres, environment `AGENTS.md` delivery, skill commands, injected keys, git tuning, hc on PATH, settings database, inherited-fd refresh lock'
require_named "doctor check list" "$doctor_checks" \
  docs/tools.md GLOSSARY.md docker/skill-packs/dev-server-environment/SKILL.md

# the skill-command registry path is named by the build (producer) and the
# entrypoint (consumer); a rename on one side silently drops the ACP bridge
require_named "skill-command registry path" '/opt/dev-server-skill-commands.json' \
  Dockerfile entrypoint.sh

# the command-shaped id rule is hand-copied into four facing documents;
# pin the case-insensitive half so no copy can drop it
require_named "skill-command eligibility case-insensitive qualifier" 'case-insensitive' \
  docs/tools.md GLOSSARY.md docker/environment-AGENTS.md \
  docker/skill-packs/dev-server-environment/SKILL.md

# the environment AGENTS.md is named by the writer (entrypoint), the reader
# (doctor) and the agent-facing skill; a rename on one side would silently drop
# the always-loaded contract (ADR-0011)
require_named "environment AGENTS.md runtime path" '/config/AGENTS.md' \
  entrypoint.sh docker/skill-packs/dev-server-environment/SKILL.md
# doctor derives the same volume-root path from HOME_DIR; a basename rename
# here must fail just like a literal rename in the writer and the skill
require_named "environment AGENTS.md runtime path (volume root)" 'HOME_DIR/AGENTS.md' docker/doctor.sh
# the image-owned source path is named by the build (producer) and by every
# runtime consumer, so the link can never point at a path the image stopped
# shipping
require_named "environment AGENTS.md source path" '/usr/local/share/dev-server/environment-AGENTS.md' \
  Dockerfile entrypoint.sh docker/doctor.sh docker/skill-packs/dev-server-environment/SKILL.md

# "a directory containing SKILL.md is a skill" is one shell walk shared by the
# boot linker (entrypoint) and doctor; a recursive walk would let a vendored
# nested SKILL.md win the home link or describe the command (ADR-0012). The
# library path is named by the build (producer) and both runtime consumers, so
# a rename cannot split the walk into two copies.
require_named "skill-pack walk library path" '/usr/local/lib/dev-server/skill-packs.sh' \
  Dockerfile entrypoint.sh docker/doctor.sh

# the lifecycle libraries are named by the build (producer) and the runtime
# consumers (entrypoint and doctor); a rename on one side turns the boot step
# into a silent no-op or leaves doctor without its classifier
require_named "environment-contract library path" '/usr/local/lib/dev-server/environment-contract.sh' \
  Dockerfile entrypoint.sh docker/doctor.sh
# the generated seam-clearing artifact is named by the build (producer) and the
# entrypoint (consumer); a rename on one side silently leaves deploy-env seams
# uncleared
require_named "seam clearing artifact path" '/usr/local/lib/dev-server/seam-clearing.sh' \
  Dockerfile entrypoint.sh
# postgres.sh is named by the build (producer), boot and doctor, the hc core
# snapshot refresh library, and the revive kepler-server launch; a rename on
# one side leaves refresh on a stale path
require_named "postgres library path" '/usr/local/lib/dev-server/postgres.sh' \
  Dockerfile entrypoint.sh docker/doctor.sh docker/dev-env-hc-refresh.sh \
  scripts/revive-sessions.sh
# the skill-command merge is named by the build (producer) and the boot
# consumer; the command-surface test drives the same library, so a rename
# cannot split the merge from its proof
require_named "skill-command merge library path" '/usr/local/lib/dev-server/skill-commands.sh' \
  Dockerfile entrypoint.sh
require_named "session-env library path" '/usr/local/lib/dev-server/session-env.sh' \
  Dockerfile entrypoint.sh scripts/revive-sessions.sh
require_named "dev-env-legacy library path" '/usr/local/lib/dev-server/dev-env-legacy.sh' \
  Dockerfile entrypoint.sh
require_named "hc-refresh-lock library path" '/usr/local/lib/dev-server/hc-refresh-lock.sh' \
  Dockerfile docker/dev-env-hc-refresh.sh docker/doctor.sh docker/hc-resume-record.sh
require_named "hc refresh lock default path" '/config/.dev-server/hc-refresh-v2.lock' \
  docker/hc-refresh-lock.sh
# The retired lock filename may appear only in historical CHANGELOG entries
# (releases predating the v2 lock: 1.18.2 and earlier) and the recovery section
# for instances stuck on the inherited 1.18.2 lock.
# Split the pattern so this detector does not itself carry the literal.
old_lock="$OLD_LOCK_NAME"
recovery_title="$OLD_LOCK_RECOVERY_TITLE"
recovery_adr="$OLD_LOCK_RECOVERY_ADR"
while IFS= read -r hit; do
  [ -n "$hit" ] || continue
  rel="${hit#"$DIR"/}"
  case "$rel" in
    CHANGELOG.md)
      if ! awk -v old="$old_lock" '
        /^## / {
          historical = 0
          if (match($0, /^## v?[0-9]+\.[0-9]+\.[0-9]+/)) {
            version = substr($0, RSTART + 3, RLENGTH - 3)
            sub(/^v/, "", version)
            split(version, parts, ".")
            major = parts[1] + 0
            minor = parts[2] + 0
            patch = parts[3] + 0
            historical = (major < 1) || (major == 1 && (minor < 18 || (minor == 18 && patch <= 2)))
          }
        }
        index($0, old) && !historical { found = 1 }
        END { exit found ? 1 : 0 }
      ' "$hit"; then
        echo "check-consistency: old hc refresh lock path '$old_lock' found outside historical CHANGELOG entries in $rel (use hc-refresh-v2.lock)" >&2
        status=1
      fi
      continue
      ;;
    "$recovery_adr")
      if ! awk -v old="$old_lock" -v heading="## $recovery_title" '
        $0 == heading { in_recovery = 1; next }
        in_recovery && /^## / { in_recovery = 0 }
        index($0, old) && !in_recovery { found = 1 }
        END { exit found ? 1 : 0 }
      ' "$hit"; then
        echo "check-consistency: old hc refresh lock path '$old_lock' found outside the recovery section in $rel (use hc-refresh-v2.lock)" >&2
        status=1
      fi
      continue
      ;;
  esac
  echo "check-consistency: old hc refresh lock path '$old_lock' found in $rel (use hc-refresh-v2.lock)" >&2
  status=1
done < <(grep -rIlF --exclude-dir=.git --exclude-dir=.scratch -- "$old_lock" "$DIR" 2>/dev/null || true)
require_named "dev-env-hc-refresh library path" '/usr/local/lib/dev-server/dev-env-hc-refresh.sh' \
  Dockerfile scripts/revive-sessions.sh
require_named "hc-volume library path" '/usr/local/lib/dev-server/hc-volume.sh' \
  Dockerfile entrypoint.sh
require_named "dev-profile library path" '/usr/local/lib/dev-server/dev-profile.sh' \
  Dockerfile entrypoint.sh
# the settings API modules and supervisor are named by the build (producer)
# and the boot consumer; a rename on one side leaves the container without the
# API or its boot env writer
require_named "settings-api module path" '/usr/local/lib/dev-server/settings-api/' \
  Dockerfile entrypoint.sh
require_named "settings-api supervisor path" '/usr/local/bin/dev-server-settings-api' \
  Dockerfile entrypoint.sh
require_named "settings-api status file path" '/run/dev-server/settings-api-status.json' \
  docker/settings-api/runtime.mjs docker/doctor.sh
require_named "hc-resume-record library path" '/usr/local/lib/dev-server/hc-resume-record.sh' \
  Dockerfile docker/doctor.sh docker/dev-env-hc-refresh.sh docker/hc-resume-watcher.sh
require_named "hc-upgrade-hold library path" '/usr/local/lib/dev-server/hc-upgrade-hold.sh' \
  Dockerfile docker/hc-resume-record.sh
require_named "hc upgrade hold default path" '/config/.dev-server/hc-upgrade-hold' \
  docker/hc-upgrade-hold.sh
require_named "hc upgrade hold volume path (shared)" '.dev-server/hc-upgrade-hold' \
  docker/hc-upgrade-hold.sh scripts/lib/agent-upgrade.sh
# the upgrade hold has one parser and one formatter in its library; the host
# and docker exec paths, the deploy guard and the watcher use them, never an
# inline parse or write.
require_named "upgrade hold parser definition" 'hc_upgrade_hold_parse()' \
  docker/hc-upgrade-hold.sh
require_named "upgrade hold formatter definition" 'hc_upgrade_hold_format()' \
  docker/hc-upgrade-hold.sh
require_code_named "upgrade hold parser use" 'hc_upgrade_hold_parse' \
  scripts/lib/agent-upgrade.sh
require_code_named "upgrade hold formatter use" 'hc_upgrade_hold_format' \
  scripts/lib/agent-upgrade.sh
require_code_named "upgrade hold parser use (watcher)" 'hc_upgrade_hold_parse' \
  docker/hc-resume-record.sh
require_code_named "upgrade hold deploy guard take" 'upgrade_upgrade_hold_take' \
  scripts/lib/deploy-snapshot-guard.sh
require_code_named "upgrade hold deploy guard active" 'upgrade_upgrade_hold_active' \
  scripts/lib/deploy-snapshot-guard.sh
for hold_file in scripts/lib/agent-upgrade.sh docker/hc-resume-record.sh \
  scripts/lib/deploy-snapshot-guard.sh scripts/upgrade-instance.sh scripts/deploy.sh; do
  if grep -v '^[[:space:]]*#' "$DIR/$hold_file" | grep -F -- '10#' >/dev/null; then
    echo "check-consistency: $hold_file parses or formats the upgrade hold inline (use docker/hc-upgrade-hold.sh)" >&2
    status=1
  fi
done
for hold_file in docker/hc-upgrade-hold.sh docker/hc-resume-record.sh \
  docker/hc-resume-watcher.sh scripts/lib/agent-upgrade.sh; do
  if grep -nE 'HC_UPGRADE_HOLD_(FILE|TTL)' "$DIR/$hold_file" >/dev/null 2>&1; then
    echo "check-consistency: $hold_file reads ambient HC_UPGRADE_HOLD_* test env (pass explicit path/TTL)" >&2
    status=1
  fi
done
require_named "hc-core-snapshot library path" '/usr/local/lib/dev-server/hc-core-snapshot.sh' \
  Dockerfile docker/doctor.sh docker/dev-env-hc-refresh.sh
require_named "hc-resume-watcher helper" '/usr/local/lib/dev-server/hc_resume_watcher.py' \
  Dockerfile docker/hc-resume-record.sh
# the watcher helper imports sibling modules from its own dir; every repo
# module it imports (transitively) must be copied next to it in the image, or
# the watcher dies on its first tick with ModuleNotFoundError
watcher_mods=(hc_resume_watcher)
for ((i = 0; i < ${#watcher_mods[@]}; i++)); do
  mod="${watcher_mods[$i]}"
  if ! grep -qxF "COPY scripts/lib/$mod.py /usr/local/lib/dev-server/$mod.py" "$DIR/Dockerfile"; then
    echo "check-consistency: watcher module $mod.py is not copied to /usr/local/lib/dev-server/ by the Dockerfile" >&2
    status=1
  fi
  while read -r dep; do
    [ -f "$DIR/scripts/lib/$dep.py" ] || continue
    case " ${watcher_mods[*]} " in *" $dep "*) continue ;; esac
    watcher_mods+=("$dep")
  done < <(sed -nE 's/^[[:space:]]*(from[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]+import|import[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)).*/\2\3/p' \
    "$DIR/scripts/lib/$mod.py")
done
require_named "hc-resume-watcher command path" '/usr/local/bin/hc-resume-watcher' \
  Dockerfile entrypoint.sh
require_named "hc resume record" '/config/.dev-server/hc-resume-record.json' \
  docker/hc-resume-record.sh
require_named "hc resume record path (shared)" '.dev-server/hc-resume-record.json' \
  docker/hc-resume-record.sh scripts/check-consistency.sh

# the image-owned command record is named by the entrypoint (writer), doctor
# (reader) and the environment skill (what agents are told). doctor derives the
# volume-root path from HOME_DIR, so require the full form there and the shared
# path segment everywhere: a coordinated writer+skill rename cannot leave
# doctor behind
require_named "skill-command record" '/config/.dev-server/opencode-skill-commands' \
  entrypoint.sh docker/skill-packs/dev-server-environment/SKILL.md
require_named "skill-command record (volume root)" 'HOME_DIR/.dev-server/opencode-skill-commands' docker/doctor.sh
require_named "skill-command record path (shared)" '.dev-server/opencode-skill-commands' \
  entrypoint.sh docker/doctor.sh docker/skill-packs/dev-server-environment/SKILL.md

# agent install convergence (deploy == Kepler-for-dev-server): every agent in
# docker/agent-install.env must install in the Dockerfile from its declared
# channel into its declared target, with no home-bin shadow. Any divergence
# fails the build: an Update through another channel or into another
# directory would be a second truth.
# shellcheck disable=SC1091
. "$DIR/docker/agent-install.env"
[ -n "${AGENTS:-}" ] || { echo "check-consistency: no agents declared in docker/agent-install.env" >&2; status=1; }
for agent in ${AGENTS:-}; do
  eval "channel=\${${agent}_CHANNEL:-} target=\${${agent}_TARGET:-} shadow=\${${agent}_SHADOW:-}"
  [ -n "$channel" ] && [ -n "$target" ] && [ -n "$shadow" ] \
    || { echo "check-consistency: agent $agent is missing CHANNEL/TARGET/SHADOW in docker/agent-install.env" >&2; status=1; continue; }
  case "$target" in /usr/local/bin/*) ;; *)
    echo "check-consistency: agent $agent target $target is outside the npm prefix /usr/local/bin" >&2; status=1; continue ;;
  esac
  binary="${target##*/}"
  case "$channel" in
    npm)
      if ! grep -F -- '${'"$agent"'_PKG}@${'"$agent"'_VERSION}' "$DIR/Dockerfile" \
          | grep -q 'npm install -g'; then
        echo "check-consistency: agent $agent diverges: Dockerfile does not 'npm install -g \${${agent}_PKG}@\${${agent}_VERSION}'" >&2
        status=1
      fi ;;
    *)
      echo "check-consistency: agent $agent declares unknown channel '$channel'" >&2; status=1; continue ;;
  esac
  version_var="${agent}_VERSION"
  expected_assert="case \"\$($binary --version)\" in *\"\$$version_var\"*)"
  if ! grep -Fq -- "$expected_assert" "$DIR/Dockerfile"; then
    echo "check-consistency: agent $agent target $target does not match its asserted Dockerfile command" >&2
    status=1
  fi
  if grep -qF -- "$shadow" "$DIR/Dockerfile"; then
    echo "check-consistency: agent $agent diverges: shadow token '$shadow' in the Dockerfile (a home-bin copy outside PATH is drift)" >&2
    status=1
  fi
done

provider_pin_summary="managed provider-key list in sync (doctor, settings)"
if [ "$provider_key_pin_skipped" -eq 1 ]; then
  provider_pin_summary="managed provider-key list pin skipped (node not installed)"
fi
seam_pin_summary="internal test seams in sync (seams registry, generated clearing artifact)"
if [ "$seam_pin_skipped" -eq 1 ]; then
  seam_pin_summary="internal test-seam clearing artifact freshness skipped (node not installed)"
fi
[ "$status" -eq 0 ] && echo "check-consistency: injected-key whitelist in sync (entrypoint, compose, env example); chromium smoke command in sync (docs/tools.md, skill, payload); agent-browser executable path in sync (profile, browser skill); maestro skill in sync (build, doctor, environment skill); api skill and settings API paths in sync (build, doctor, environment skill, runtime, skill); chromium container flags path in sync (build, pitfalls); path-mirror record in sync (payload, entrypoint, skill); postgres data path and pg_ctl commands in sync (entrypoint, doctor, skill, docs/tools.md, environment AGENTS.md); postgres versioned-bin resolution in sync (build, postgres library); doctor check-list shared run in sync (docs/tools.md, glossary, skill); environment AGENTS.md runtime path and source path in sync (entrypoint, doctor, skill, build); skill-pack walk library in sync (build, entrypoint, doctor); environment-contract library in sync (build, entrypoint, doctor); postgres library in sync (build, entrypoint, doctor, hc core snapshot refresh, revive launch); skill-command merge library in sync (build, entrypoint); skill-command registry and record in sync (build, entrypoint, doctor, skill); skill-command eligibility case-insensitive qualifier in sync (docs/tools.md, glossary, environment AGENTS.md, skill); session-env validation copy removed with the deploy-only writer; agent install converged (deploy == Kepler); $provider_pin_summary; $seam_pin_summary"
exit $status
