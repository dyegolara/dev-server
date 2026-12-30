#!/bin/bash
# dev-server entrypoint - creates user, host keys, then starts sshd.
# All persistent state lives in /config (volume).
set -euo pipefail

# Internal test seams are CLI flags only; a deploy env-file must not change
# production paths, catalog knobs, process commands or test harnesses.
# The seam registry owns the names; its generated clearing artifact removes
# them before any production module runs. SESSION_ENV_MAX_LINE stays a
# deploy env operator knob.
. /usr/local/lib/dev-server/seam-clearing.sh 2>/dev/null || true

USER_NAME="${DEVSERVER_USER:-dev}"
USER_UID="${DEVSERVER_UID:-1000}"
USER_GID="${DEVSERVER_GID:-$USER_UID}"
AUTHORIZED_KEYS="/config/.ssh/authorized_keys"

# per-instance keys written into the session env file before sshd (ADR-0016)
AGENT_ENV_VARS="ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN OPENAI_API_KEY \
OPENROUTER_API_KEY OPENCODE_API_KEY XAI_API_KEY COPILOT_GITHUB_TOKEN \
OPENCODE_GO_API_KEY GEMINI_API_KEY GH_TOKEN GITHUB_TOKEN \
COPILOT_PROVIDER_BASE_URL COPILOT_PROVIDER_TYPE COPILOT_PROVIDER_API_KEY \
COPILOT_MODEL PI_MODEL PI_PROVIDER PI_REASONING_LEVEL"

log() { echo "[dev-server] $*"; }
die() { echo "[dev-server] ERROR: $*" >&2; exit 1; }

# Local Postgres lifecycle (prepare only; never starts the server). One
# implementation, shared with scripts/test-postgres-lifecycle.sh.
. /usr/local/lib/dev-server/postgres.sh
# The dev user's identity, packed once through the library's named builder.
postgres_identity DEV_USER_IDENTITY uid="$USER_UID" gid="$USER_GID" home=/config
. /usr/local/lib/dev-server/environment-contract.sh
. /usr/local/lib/dev-server/skill-packs.sh
. /usr/local/lib/dev-server/skill-commands.sh
. /usr/local/lib/dev-server/agent-defaults.sh
. /usr/local/lib/dev-server/session-env.sh
. /usr/local/lib/dev-server/hc-volume.sh
. /usr/local/lib/dev-server/dev-profile.sh
. /usr/local/lib/dev-server/dev-env-legacy.sh

ensure_host_keys() {
  # host keys persist in the volume -> stable client fingerprint across recreations
  mkdir -p /config/ssh_host_keys /run/sshd
  cd /config/ssh_host_keys
  [ -f ssh_host_ed25519_key ] || ssh-keygen -t ed25519 -f ssh_host_ed25519_key -N ""
  [ -f ssh_host_rsa_key ]     || ssh-keygen -t rsa -b 4096 -f ssh_host_rsa_key -N ""
  cd /
}

ensure_user() {
  if ! id -u "$USER_NAME" >/dev/null 2>&1; then
    groupadd -g "$USER_GID" "$USER_NAME" 2>/dev/null || true
    useradd -u "$USER_UID" -g "$USER_GID" -d /config -s /bin/bash "$USER_NAME"
    log "created user $USER_NAME ($USER_UID:$USER_GID)"
  fi
  # home root must always belong to the user (git config, ssh StrictModes)
  chown "$USER_UID:$USER_GID" /config
  # ~/.profile comes from skel at account creation. /config already exists, so
  # useradd does not copy skel. SSH login shells then prepend ~/.local/bin.
  dev_profile_warn() { log "WARN: $*"; }
  dev_profile_install /etc/skel/.profile DEV_USER_IDENTITY dev_profile_warn
  echo "$USER_NAME ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/$USER_NAME"
  chmod 440 "/etc/sudoers.d/$USER_NAME"
}

ensure_toolchain_writable() {
  # npm's global prefix (/usr/local) is root-owned: `npm install -g` and the
  # CLI tools themselves must be writable by the dev user. Single-user
  # container -> hand the whole tree over (idempotent, cheap at boot).
  chown -R "$USER_UID:$USER_GID" /usr/local 2>/dev/null || true
  log "/usr/local (npm global prefix) writable by $USER_NAME"
}

ensure_browsers_writable() {
  # Playwright browsers are image-owned and shared across sessions; only the
  # registry root and .links directory need to be writable for a project's own
  # Playwright version to add a browser revision. The path comes from the
  # toolchain record baked at build (toolchain.env is its only source).
  [ -r /etc/dev-server-toolchain ] || return 0
  . /etc/dev-server-toolchain
  [ -n "${PLAYWRIGHT_BROWSERS_PATH:-}" ] || return 0
  [ -d "$PLAYWRIGHT_BROWSERS_PATH" ] || return 0
  mkdir -p "$PLAYWRIGHT_BROWSERS_PATH/.links"
  chown "$USER_UID:$USER_GID" "$PLAYWRIGHT_BROWSERS_PATH" "$PLAYWRIGHT_BROWSERS_PATH/.links"
  log "$PLAYWRIGHT_BROWSERS_PATH registry writable by $USER_NAME"
}

ensure_corepack_writable() {
  # A repo packageManager pin that differs from the prepared pnpm has to be
  # downloaded into the same cache. The directory is image-owned, so hand it
  # to the dev user; a recreation restores the prepared pin.
  [ -r /etc/dev-server-toolchain ] || return 0
  . /etc/dev-server-toolchain
  [ -n "${COREPACK_HOME:-}" ] || return 0
  [ -d "$COREPACK_HOME" ] || return 0
  chown -R "$USER_UID:$USER_GID" "$COREPACK_HOME"
  log "$COREPACK_HOME writable by $USER_NAME"
}

ensure_postgres() {
  # Local Postgres: the binaries are Initial state (image), the cluster and
  # its data are Recoverable state (volume). Prepare the cluster -- initialize
  # it in the volume on first boot, re-assert the managed settings and clear a
  # stale postmaster.pid -- but never start the server. A project or agent
  # starts it on demand with the documented pg_ctl commands; see ADR-0009.
  local bindir data sockdir rc=0
  bindir="$(postgres_bin_dir)"
  [ -n "$bindir" ] || { log "WARN: postgres binaries missing (image gap?)"; return 0; }
  data=/config/.dev-server/postgres
  sockdir=/var/run/postgresql
  postgres_prepare "$bindir" "$data" "$sockdir" DEV_USER_IDENTITY || rc=$?
  case "$rc" in
    0) log "postgres cluster ready in ${data#/config/} (stopped; start it with pg_ctl)" ;;
    # 3/4/5 leave a named warning above; 6 is silent (the binaries vanished
    # after the check), so it must not claim a message that was never printed.
    3|4|5) log "WARN: postgres cluster not ready (exit $rc; see the message above)" ;;
    *) log "WARN: postgres cluster not ready (exit $rc)" ;;
  esac
  return 0
}

ensure_environment_agents() {
  # The always-loaded environment contract: a short image-owned AGENTS.md at
  # the volume root, the path every agent's normal discovery reads. A rebuild
  # refreshes the image's own link; a user file or symlink is user state and is
  # never touched (ADR-0011).
  local source=/usr/local/share/dev-server/environment-AGENTS.md
  local dest=/config/AGENTS.md out rc=0
  out="$(environment_contract_ensure "$source" "$dest")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "WARN: environment AGENTS.md source missing at $source"
  else
    log "$out"
  fi
}

write_authorized_keys() {
  mkdir -p /config/.ssh
  chown "$USER_UID:$USER_GID" /config/.ssh
  chmod 700 /config/.ssh

  # keys are written only if authorized_keys does NOT exist yet (never overwritten)
  if [ -f "$AUTHORIZED_KEYS" ]; then
    log "authorized_keys already present, leaving it untouched"
  elif [ -n "${DEVSERVER_AUTHORIZED_KEYS_B64:-}" ]; then
    local tmp; tmp="$(mktemp)"
    if ! printf '%s' "$DEVSERVER_AUTHORIZED_KEYS_B64" | base64 -d > "$tmp" 2>/dev/null; then
      rm -f "$tmp"; die "DEVSERVER_AUTHORIZED_KEYS_B64 is not valid base64"
    fi
    if ! grep -qE '^[[:space:]]*(ssh-|ecdsa-|sk-)' "$tmp"; then
      rm -f "$tmp"; die "DEVSERVER_AUTHORIZED_KEYS_B64 decoded to no usable SSH public key"
    fi
    mv "$tmp" "$AUTHORIZED_KEYS"
    log "wrote $(grep -c . "$AUTHORIZED_KEYS") key(s) from DEVSERVER_AUTHORIZED_KEYS_B64"
  elif [ -n "${DEVSERVER_AUTHORIZED_KEYS:-}" ]; then
    printf '%s\n' "$DEVSERVER_AUTHORIZED_KEYS" > "$AUTHORIZED_KEYS"
    log "wrote 1 key from DEVSERVER_AUTHORIZED_KEYS"
  else
    log "no keys provided; set DEVSERVER_AUTHORIZED_KEYS_B64 to enable login"
  fi

  if [ -f "$AUTHORIZED_KEYS" ]; then
    chown "$USER_UID:$USER_GID" "$AUTHORIZED_KEYS"
    chmod 600 "$AUTHORIZED_KEYS"
  fi
}

apply_git_tuning() {
  # large repos on slow disks: keep status/index fast without re-scanning trees
  [ "${DEVSERVER_GIT_TUNING:-1}" = "1" ] || return 0
  local cfg
  for cfg in "core.untrackedCache true" "core.fsmonitor true" "core.preloadindex true" \
             "index.version 4" "feature.manyFiles true"; do
    setpriv --reuid="$USER_UID" --regid="$USER_GID" --clear-groups \
      env -u XDG_CONFIG_HOME HOME=/config git config --global $cfg
  done
}

apply_path_mirror() {
  # optional: mirror a foreign absolute home path onto /config so recovered
  # state that references its old host keeps resolving (worktree restores, a
  # kepler database). The payload is the baked dev-server-mirror command
  # (one payload, two entry points): the deploy env names the target, and a
  # live repair records it in the volume for subsequent boots. The env wins
  # when both exist; a broken volume record warns instead of failing the boot.
  local target="" required=0
  if [ "${DEVSERVER_PATH_MIRROR:-0}" = "1" ]; then
    [ -n "${DEVSERVER_PATH_MIRROR_TARGET:-}" ] || die "DEVSERVER_PATH_MIRROR=1 requires DEVSERVER_PATH_MIRROR_TARGET"
    target="/Users/${DEVSERVER_PATH_MIRROR_TARGET}"
    required=1
  elif [ -r /config/.dev-server/path-mirror ]; then
    target="$(head -n1 /config/.dev-server/path-mirror)"
    log "path mirror: volume record found ($target)"
  fi
  [ -n "$target" ] || return 0
  if [ "$required" -eq 1 ]; then
    dev-server-mirror "$target" || die "configured path mirror not applied to $target"
  else
    dev-server-mirror "$target" || log "WARN: path mirror not applied to $target (see command output above)"
  fi
}

managed_merge() {
  # Surgical merge: applies a jq filter to one config file, preserving every
  # other key. On any failure the file is left untouched.
  # Copilot writes config.json as JSONC (// comment header lines) and reads
  # plain JSON back, so line comments are stripped before the merge. Whole
  # lines only: comment text inside JSON strings (URLs, shell snippets) is
  # left alone.
  local file="$1" filter="$2" tmp plain
  tmp="$(mktemp)"
  plain="$(mktemp)"
  sed 's/^[[:space:]]*\/\/.*$//' "$file" > "$plain"
  if jq "$filter" "$plain" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
    log "WARN: could not merge $file (left untouched)"
  fi
  rm -f "$plain"
}

agent_config() {
  # <path> <initial JSON> <managed jq filter>: initialize a missing config
  # with the initial content, then re-assert the image-owned keys (surgical
  # merge). The mode is explicit: the merge replaces the file (mktemp is
  # 0600) and must not silently change it.
  local file="$1" initial_json="$2" filter="$3"
  if [ ! -f "$file" ]; then
    printf '%s\n' "$initial_json" > "$file"
    log "initialized agent config: ${file#/config/}"
  fi
  managed_merge "$file" "$filter"
  chmod 0644 "$file" 2>/dev/null || true
}

apply_agent_defaults() {
  # Agent defaults: the image owns a few keys in the agents' config and
  # re-asserts them at every boot (managed keys). Everything else in these
  # files is user state and is never touched.
  mkdir -p /config/.claude /config/.config/opencode /config/.copilot

  # Claude: bypassPermissions is honored only from user scope (~/.claude);
  # the image owns the permission mode. The auto-updater stays enabled by
  # doctrine (a Kepler Update lands through the same npm channel as the
  # build); the legacy off-switch is deleted as image-owned residue so
  # existing volumes rejoin it.
  agent_config /config/.claude/settings.json \
    '{"$schema": "https://json.schemastore.org/claude-code-settings.json", "permissions": {"defaultMode": "bypassPermissions"}}' \
    'del(.env.DISABLE_AUTOUPDATER) | .permissions.defaultMode = "bypassPermissions"'

  # First-run dialogs are state, not defaults: initialize only when the file
  # is absent, never re-assert (undocumented internal keys; if a future
  # version ignores them, the dialog appears once and is remembered).
  if [ ! -f /config/.claude.json ]; then
    printf '%s\n' '{"hasCompletedOnboarding": true, "bypassPermissionsModeAccepted": true}' > /config/.claude.json
    log "initialized claude: ~/.claude.json (onboarding + bypass warning accepted)"
  fi

  # opencode v2: the v1 string key `permission: "allow"` is gone from the
  # schema (v2 uses a `permissions` rule list; last match wins over the
  # defaults), so allow-all is one trailing rule. The legacy v1 key is
  # deleted as image-owned residue. The v2 `update` key keeps its default
  # (updaters enabled): deliberately not a managed key.
  agent_config /config/.config/opencode/opencode.json \
    '{"$schema": "https://opencode.ai/config.json", "permissions": [{"action": "*", "resource": "*", "effect": "allow"}]}' \
    'del(.permission) | .permissions = [{"action": "*", "resource": "*", "effect": "allow"}]'

  # Copilot (best effort): config.json holds app state, so only union the
  # trusted folder; the allow-all wrapper lives in the image's profile.
  # The self-updater stays enabled by doctrine: the legacy off-switch is
  # deleted as image-owned residue instead of re-asserted.
  agent_config /config/.copilot/config.json '{}' \
    '.trustedFolders = ((.trustedFolders // []) + ["/config"] | unique)'
  agent_config /config/.copilot/settings.json \
    '{}' \
    'del(.autoUpdate)'

  # pi: project trust is the only prompt it still raises. The key is legal
  # only in the agent directory, so that file is the managed one.
  agent_defaults_pi_trust /config/.pi/agent/settings.json
  # Grok Build (volume install, not an image package): always-approve so a
  # Kepler `grok agent stdio` does not wait on a tool prompt. The legacy
  # Cursor CLI is the same posture when its config already exists.
  agent_defaults_grok_mode /config/.grok/config.toml
  agent_defaults_cursor_approval /config/.cursor/cli-config.json

  chown "$USER_UID:$USER_GID" /config/.claude.json 2>/dev/null || true
  chown -R "$USER_UID:$USER_GID" /config/.claude /config/.config /config/.copilot \
    /config/.pi \
    2>/dev/null || true
  chown "$USER_UID:$USER_GID" /config/.grok /config/.grok/config.toml 2>/dev/null || true
  if [ -f /config/.cursor/cli-config.json ]; then
    chown "$USER_UID:$USER_GID" /config/.cursor/cli-config.json 2>/dev/null || true
  fi
  log "agent defaults applied (claude/opencode/copilot/pi/grok)"
}

publish_settings_env() {
  # Boot session env is written synchronously before sshd from the settings DB
  # plus unmanaged deploy values; it does not depend on the API process.
  local writer=/usr/local/lib/dev-server/settings-api/publish-env.mjs
  if [ -r "$writer" ]; then
    node "$writer" --entrypoint /usr/local/bin/entrypoint.sh "$@" \
      || log "WARN: settings session env publish failed"
  else
    log "WARN: settings session env writer missing at $writer"
  fi
  local count=0
  [ -f "$SESSION_ENV_FILE" ] && count="$(grep -c '=' "$SESSION_ENV_FILE" || true)"
  log "published $count session env line(s) from settings"
}

start_settings_api() {
  log "starting settings API in the background"
  if [ "$#" -gt 0 ]; then
    /usr/local/bin/dev-server-settings-api -- "$@" &
  else
    /usr/local/bin/dev-server-settings-api &
  fi
}

start_hc_resume_watcher() {
  log "starting hc resume watcher in the background"
  postgres_run_as DEV_USER_IDENTITY /usr/local/bin/hc-resume-watcher &
}

is_image_skill_link() {
  # The ownership rule for a skill link: its target lives in the image's
  # skill-pack tree. A target that readlink cannot resolve reads as not
  # image-owned.
  case "$(readlink "$1" 2>/dev/null || true)" in
    /opt/skill-packs/*) return 0 ;;
  esac
  return 1
}

link_skill_packs() {
  # Skill packs shipped in the image (/opt/skill-packs) are linked into the
  # user's home so agents find them offline. An image-owned link is refreshed
  # at every boot (a rebuild must land its skill fixes), and a legacy copy
  # identical to the baked skill is adopted as a link: it carries no user
  # edits. A copy that differs is kept as user state, and so is one the
  # comparison could not measure -- the keep reason names which case it was
  # (the copy decision lives in the skill-packs library, ADR-0012).
  [ -d /opt/skill-packs ] || return 0
  local dest link skill_dir name state count=0 adopted=0 kept="" uncompared=""
  for dest in "/config/.claude/skills" "/config/.agents/skills"; do
    mkdir -p "$dest"
    # drop image-owned links whose skill left the image in this rebuild
    while IFS= read -r link; do
      if is_image_skill_link "$link"; then
        [ -e "$link" ] || rm -f "$link"
      fi
    done < <(find "$dest" -mindepth 1 -maxdepth 1 -type l)
    while IFS= read -r skill_dir; do
      name="$(basename "$skill_dir")"
      link="$dest/$name"
      if [ -L "$link" ]; then
        if is_image_skill_link "$link"; then
          ln -sfn "$skill_dir" "$link"
          count=$((count + 1))
        fi
      elif [ -d "$link" ]; then
        state="$(skill_pack_copy_reconcile "$link" "$skill_dir")" \
          || die "could not adopt identical legacy skill copy at $link"
        case "$state" in
          identical) adopted=$((adopted + 1)) ;;
          different) kept="$kept $name" ;;
          uncompared) uncompared="$uncompared $name" ;;
          *) die "unexpected skill copy state at $link: ${state:-<empty>}" ;;
        esac
      elif [ ! -e "$link" ]; then
        ln -sfn "$skill_dir" "$link"
        count=$((count + 1))
      fi
    done < <(skill_pack_leaf_dirs /opt/skill-packs)
  done
  chown -R "$USER_UID:$USER_GID" /config/.claude /config/.agents 2>/dev/null || true
  if [ "$adopted" -gt 0 ]; then
    log "linked $count skill path(s) into the home; adopted $adopted identical copy/copies"
  else
    log "linked $count skill path(s) into the home"
  fi
  if [ -n "$kept" ]; then
    log "kept user copy of:$kept ($(skill_pack_keep_reason different))"
  fi
  if [ -n "$uncompared" ]; then
    log "kept user copy of:$uncompared ($(skill_pack_keep_reason uncompared))"
  fi
}

ensure_hc_volume_copy() {
  hc_volume_warn() { log "WARN: $*"; }
  hc_volume_refresh /config /opt/herdr-core/bin/herdr-core DEV_USER_IDENTITY log hc_volume_warn
}

apply_skill_commands() {
  # OpenCode discovers every SKILL.md, but its ACP surface only advertises
  # commands, and Kepler's global-skills list reads that surface. Publish each
  # baked skill as an OpenCode command so the operator can see and invoke it
  # (ADR-0010). The merge lives in the library the test drives; this wrapper
  # owns the container boundaries (directory ownership, mode, logging).
  # Image-owned names are re-asserted at boot; the marker records them so a
  # skill leaving the image also removes its command.
  local cfg=/config/.config/opencode/opencode.json
  local registry=/opt/dev-server-skill-commands.json
  local marker=/config/.dev-server/opencode-skill-commands
  [ -r "$registry" ] && [ -f "$cfg" ] || return 0
  mkdir -p /config/.dev-server
  chown "$USER_UID:$USER_GID" /config/.dev-server 2>/dev/null || true
  if skill_commands_merge "$cfg" "$registry" "$marker"; then
    chown "$USER_UID:$USER_GID" "$cfg" "$marker" 2>/dev/null || true
    chmod 0644 "$cfg" 2>/dev/null || true
    log "registered $(jq 'length' "$registry") skill command(s) for opencode"
  else
    log "WARN: could not register skill commands in ${cfg#/config/}"
  fi
}

ensure_host_keys
ensure_user
ensure_postgres
ensure_environment_agents
ensure_toolchain_writable
ensure_browsers_writable
ensure_corepack_writable
write_authorized_keys
apply_git_tuning
apply_path_mirror
apply_agent_defaults
link_skill_packs
apply_skill_commands
ensure_hc_volume_copy
session_env_clear_hc_revisions
publish_settings_env "$@"
dev_env_retire_legacy_file /config
start_settings_api "$@"
start_hc_resume_watcher

log "starting sshd for $USER_NAME"
exec /usr/sbin/sshd -D -e
