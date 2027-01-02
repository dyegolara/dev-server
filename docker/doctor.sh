#!/usr/bin/env bash
# doctor - reports the runtime state of a live dev-server container.
# One shared payload with two entry points (ADR-0004): verify.sh pipes this
# same file over SSH after a deploy, and the image bakes it on the PATH so
# any agent session can self-diagnose from inside. Prints per-check verdicts:
# OK when the check holds, MISSING when the contract is broken, WARN for
# optional or environmental conditions (visible, never a broken contract),
# SKIP for a check that does not apply on this host, DRIFT when an image-owned
# skill link is a copy or points outside the image, and LEAK when an
# injected-key value is found in the home.
# INFO lines carry installed versions (reported, never gated: a minor drift
# is not a contract violation).
#
# Exit codes: 0 the contract holds; 1 the contract is broken; 2 this image
# predates the contract (a single SCOPE line, checks not runnable); 3 usage.
#
# Usage: doctor [--quick|--whoami|--report-gap <error>|--section <name>]
#
# --section <name> is the narrow test seam for fixture homes: it runs only the
# named section, skips the full-container contract-marker gate and the
# injected-key extractor load, and exits with that section's own failure flag.
# The names live in the SECTIONS list below; dispatch and usage share it.
set -u

# ---- scope and identity ---------------------------------------------------
# An image built before the contract has no contract marker: it cannot be
# checked by this payload. Say that as one scope line instead of a wall of
# MISSING lines, with its own exit code.
IMAGE_VERSION="$(cat /etc/dev-server-version 2>/dev/null || true)"
HOME_DIR="${HOME:-/config}"

session_origin() {
  # ssh | harness | exec | unknown
  # The process tree is the evidence: a real login shell descends from an
  # sshd process, a docker exec is a direct child of container init, and a
  # harness spawn has a supervisor in between. SSH_* alone is not enough:
  # a harness started from an SSH session leaks the variables into every
  # session it spawns.
  local pid=$$ ppid comm chain="" n=0
  while [ "$n" -lt 32 ]; do
    ppid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || true)"
    case "$ppid" in ''|*[!0-9]*) break ;; esac
    [ "$ppid" -le 1 ] && break
    comm="$(cat "/proc/$ppid/comm" 2>/dev/null || true)"
    chain="$chain $comm"
    pid="$ppid"
    n=$((n + 1))
  done
  case "$chain" in *sshd*) echo ssh; return 0 ;; esac
  if [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}${SSH_CLIENT:-}" ]; then echo harness; return 0; fi
  ppid="$(awk '{print $4}' "/proc/$$/stat" 2>/dev/null || true)"
  case "$ppid" in 1) echo exec ;; *) echo harness ;; esac
}
identity_line() {
  printf 'image %s  user %s  home %s  session %s\n' \
    "${IMAGE_VERSION:-pre-contract}" "$(id -un 2>/dev/null || echo unknown)" \
    "$HOME_DIR" "$(session_origin)"
}

report_gap() {
  # Append a structured image-gap entry to a log in Recoverable state (the
  # home), so the operator collects gaps without re-asking. Never persist an
  # error containing an injected-key value.
  local error="$1" dest="$HOME_DIR/image-gaps.md" self quick_out="" keys k val pid1_env
  local -a secret_values=()
  if ! command -v extract_agent_keys >/dev/null 2>&1; then
    [ -r /usr/local/lib/dev-server/extract-agent-keys.sh ] &&
      . /usr/local/lib/dev-server/extract-agent-keys.sh
  fi
  if ! command -v extract_agent_keys >/dev/null 2>&1 ||
     [ ! -r /usr/local/bin/entrypoint.sh ] ||
     ! command -v sudo >/dev/null 2>&1; then
    echo "doctor: cannot verify injected keys; refusing to write report" >&2
    return 1
  fi
  keys="$(extract_agent_keys /usr/local/bin/entrypoint.sh)" || {
    echo "doctor: cannot verify injected keys; refusing to write report" >&2
    return 1
  }
  if [ -z "$keys" ]; then
    echo "doctor: cannot verify injected keys; refusing to write report" >&2
    return 1
  fi
  if ! pid1_env="$(set -o pipefail; sudo -n cat /proc/1/environ 2>/dev/null | tr '\0' '\n')"; then
    echo "doctor: cannot verify injected keys; refusing to write report" >&2
    return 1
  fi
  for k in $keys; do
    val="$(printf '%s\n' "$pid1_env" | sed -n "s/^$k=//p" | head -1)"
    if [ -n "$val" ]; then
      case "$error" in
        *"$val"*)
          echo "doctor: refusing to report an error containing an injected-key value" >&2
          return 1
          ;;
      esac
      secret_values+=("$val")
    fi
  done
  self="${BASH_SOURCE[0]:-}"
  case "$self" in
    ''|bash|*/bash|-bash) quick_out="(doctor output unavailable in this invocation)" ;;
    *) if [ -r "$self" ]; then quick_out="$(bash "$self" --quick 2>&1 || true)"
       else quick_out="(doctor output unavailable: $self not readable)"; fi ;;
  esac
  for val in "${secret_values[@]}"; do
    quick_out="${quick_out//"$val"/[REDACTED]}"
  done
  : 2>/dev/null >> "$dest" || { echo "doctor: cannot write $dest" >&2; return 1; }
  {
    printf '\n## %s\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    identity_line
    printf '\nerror: %s\n\n' "$error"
    printf 'doctor --quick:\n\n```\n%s\n```\n' "$quick_out"
  } >> "$dest" || { echo "doctor: cannot write $dest" >&2; return 1; }
  echo "reported in $dest"
}

MODE=full
SECTION=""
SECTIONS="postgres environment session-env skill-commands ponytail converged kepler hc sshd"
case "${1:-}" in
  --whoami) MODE=whoami ;;
  --quick) MODE=quick ;;
  --report-gap) MODE=report-gap; GAP_ERROR="${2:-}" ;;
  --section) MODE=section; SECTION="${2:-}" ;;
  "") ;;
  *) echo "usage: doctor [--quick|--whoami|--report-gap <error>|--section <name>]" >&2; exit 3 ;;
esac

if [ "$MODE" = whoami ]; then
  identity_line
  exit 0
fi

if [ "$MODE" = report-gap ]; then
  [ -n "$GAP_ERROR" ] || { echo "usage: doctor --report-gap <error>" >&2; exit 3; }
  report_gap "$GAP_ERROR" || exit 1
  exit 0
fi

fail=0
check() {
  # check <description> <command...>: one OK/MISSING line + failure flag
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  OK    $desc"; else echo "  MISSING $desc"; fail=1; fi
}
warn() {
  # warn <description> <command...>: like check, for checks whose failure is
  # not a contract violation (optional tuning, environmental conditions).
  # One OK/WARN line; the verdict is untouched.
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  OK    $desc"; else echo "  WARN  $desc"; fi
}
warnv() {
  # warnv <description> <command...>: like warn, but on failure prints the
  # failing process's last diagnostic lines (the reason a WARN is a WARN)
  local desc="$1" out
  shift
  out="$(mktemp)"
  if "$@" >/dev/null 2>"$out"; then
    echo "  OK    $desc"
  else
    echo "  WARN  $desc"
    tail -n 2 "$out" | sed 's/^/        /'
  fi
  rm -f "$out"
}
smoke() {
  # smoke <description> <command...>: like check, but on failure prints the
  # failing process's last diagnostic lines (e.g. the missing shared library)
  # instead of swallowing them - a broken dependency must be nameable here
  local desc="$1" out
  shift
  out="$(mktemp)"
  if "$@" >/dev/null 2>"$out"; then
    echo "  OK    $desc"
  else
    echo "  MISSING $desc"
    tail -n 2 "$out" | sed 's/^/        /'
    fail=1
  fi
  rm -f "$out"
}
info_line() { echo "  INFO  $1"; }
at_version() { [ -n "$2" ] || return 1; case "$("$1" --version 2>/dev/null)" in *"$2"*) return 0;; *) return 1;; esac; }
payload_lib_path() {
  # payload_lib_path <basename> <image-path>: a fixture harness runs this
  # payload from the repo checkout, where the library is a sibling; the image
  # install keeps it under /usr/local/lib. Resolve the same way for every
  # library the sections source.
  local sibling="${BASH_SOURCE[0]%/*}/$1"
  if [ -r "$sibling" ]; then printf '%s\n' "$sibling"; else printf '%s\n' "$2"; fi
}

# ---- named sections -------------------------------------------------------
# Each section is the same code the full run executes; `doctor --section`
# dispatches to one of them against the current home. Keep the full-run call
# order below, and keep the printed OK/WARN/MISSING lines stable: they are the
# contract the shell tests assert.
section_skill_commands() {
  # the ACP bridge (ADR-0010): a baked skill must also be an advertised command,
  # or Kepler's global-skills list cannot see it
  check "opencode skill commands registered" jq -e '.commands["grill-with-spec"].template | type == "string"' "$HOME_DIR/.config/opencode/opencode.json"
  # ADR-0012: the generator skips an ineligible skill with a build warning, so
  # the drop must also be visible in a live container. Compare the baked skills
  # on disk (leaf-shaped: a directory containing SKILL.md is a skill) against
  # the image-owned command names the entrypoint recorded. A skill left without
  # a command is a WARN, not a contract break; the hard check above is the
  # grill-with-spec registration.
  skill_packs="${skill_packs:-/opt/skill-packs}"
  skill_command_record="${skill_command_record:-$HOME_DIR/.dev-server/opencode-skill-commands}"
  if [ ! -r "$skill_command_record" ]; then
    echo "  WARN  skill command record missing at $skill_command_record (baked skills not compared)"
  elif [ -d "$skill_packs" ]; then
    # One walk, shared with the boot linker (ADR-0012). The path resolves
    # sibling-first through payload_lib_path (see section_postgres).
    skill_packs_lib="${skill_packs_lib:-$(payload_lib_path skill-packs.sh /usr/local/lib/dev-server/skill-packs.sh)}"
    if [ ! -r "$skill_packs_lib" ]; then
      echo "  MISSING skill walk library at $skill_packs_lib"
      fail=1
      return 0
    fi
    # shellcheck disable=SC1090
    . "$skill_packs_lib"
    missing_commands=0
    while IFS= read -r skill_dir; do
      skill_name="${skill_dir##*/}"
      if ! grep -qxF -- "$skill_name" "$skill_command_record"; then
        echo "  WARN  skill $skill_name has no image-owned OpenCode command (absent from $skill_command_record)"
        missing_commands=1
      fi
    done < <(skill_pack_leaf_dirs "$skill_packs")
    [ "$missing_commands" -eq 0 ] && echo "  OK    every baked skill has an image-owned OpenCode command"
  else
    echo "  SKIP  skill commands (no baked skill root at $skill_packs)"
  fi
}

section_postgres() {
  # local postgres (ADR-0009): binaries from the image, cluster and data in the
  # volume. The server is stopped by default, so stopped reachability is the
  # expected state (WARN), not a broken contract. The login and the contrib
  # extension are hard checks only while the server is running.
  pg_data="$HOME_DIR/.dev-server/postgres"
  pg_port=5432
  # The image's library owns the one-shot query and resolves the versioned
  # tree; a fixture can override the path to exercise the PATH fallback this
  # section keeps for a library-less invocation. Resolve it sibling-first in
  # the same helper the skill walk uses.
  postgres_lib="${postgres_lib:-$(payload_lib_path postgres.sh /usr/local/lib/dev-server/postgres.sh)}"
  if [ -r "$postgres_lib" ]; then
    # shellcheck disable=SC1090
    . "$postgres_lib"
    [ -n "${pg_bin:-}" ] || pg_bin="$(postgres_bin_dir)"
  fi
  pg_binary() {
    # Resolve one Local Postgres binary: the versioned tree, else PATH. A bare
    # name must never reach a file test, which would probe the current directory.
    if [ -n "${pg_bin:-}" ]; then
      printf '%s/%s\n' "$pg_bin" "$1"
    else
      command -v "$1" 2>/dev/null
    fi
  }
  postgres_bin="$(pg_binary postgres)"
  psql_bin="$(pg_binary psql)"
  pg_isready_bin="$(pg_binary pg_isready)"
  check "postgres server installed" test -x "$postgres_bin"
  check "postgres cluster in the volume" test -s "$pg_data/PG_VERSION"
  pg_running() { "$pg_isready_bin" -h 127.0.0.1 -p "$pg_port" >/dev/null 2>&1; }
  pg_returns_one() { [ "$(postgres_query "$psql_bin" 127.0.0.1 "$pg_port" "$1" 2>/dev/null)" = "1" ]; }
  if pg_running; then
    check "postgres reachable (127.0.0.1:$pg_port)" pg_running
    if command -v postgres_query >/dev/null 2>&1; then
      check "postgres login postgres (trust)" pg_returns_one 'SELECT 1'
      check "postgres uuid-ossp extension available" pg_returns_one "SELECT 1 FROM pg_available_extensions WHERE name = 'uuid-ossp'"
    else
      # The cluster is up, so the query library is part of this check's
      # contract: say it is missing instead of blaming the cluster's login
      # and extension through an undefined helper.
      echo "  MISSING postgres query library at $postgres_lib"
      fail=1
      echo "  SKIP  postgres login postgres (trust) (no postgres query library)"
      echo "  SKIP  postgres uuid-ossp extension available (no postgres query library)"
    fi
  else
    if [ -x "$pg_isready_bin" ]; then
      echo "  WARN  postgres reachable (127.0.0.1:$pg_port): stopped (expected; start it with pg_ctl)"
    fi
  fi
  info_line "postgres $("$psql_bin" --version 2>/dev/null | head -n1)"
}

section_kepler() {
  KEPLER_HOME="$HOME_DIR/.kepler-server"
  if [ -e "$KEPLER_HOME" ]; then
    check "kepler install readable" test -r "$KEPLER_HOME"
    check "kepler runtime binary executable" test -x "$KEPLER_HOME/bin/node"
    check "kepler server readable" test -r "$KEPLER_HOME/server/index.js"
    check "kepler data dir writable" test -d "$KEPLER_HOME/data" -a -w "$KEPLER_HOME/data"
  else
    echo "  SKIP  kepler install (no $KEPLER_HOME; not a kepler host)"
  fi
}

doctor_source_lib() {
  local lib="$1"
  [ -r "$lib" ] || return 1
  # shellcheck disable=SC1091
  . "$lib"
  # The library uses set -euo pipefail; doctor keeps set -u only so later
  # pipelines (e.g. grep | head for SESSION_ENV_FILE) are not gated on SIGPIPE.
  set +e
  set +o pipefail
  set -u
  return 0
}

doctor_hc_resume_lib() {
  local lib="${DOCTOR_HC_RESUME_LIB:-$(payload_lib_path hc-resume-record.sh /usr/local/lib/dev-server/hc-resume-record.sh)}"
  if [ -r "$lib" ]; then
    HC_RESUME_REFRESH_LOCK_LIB="${HC_RESUME_REFRESH_LOCK_LIB:-$(payload_lib_path hc-refresh-lock.sh /usr/local/lib/dev-server/hc-refresh-lock.sh)}"
    doctor_source_lib "$lib"
  fi
}

doctor_hc_core_socket_running() {
  local home="$1" sock lock
  lock="$home/.local/state/herdr-core/default/core.lock"
  if [ -f "$lock" ]; then
    sock="$(cat "$lock")"
  else
    sock="$home/.local/state/herdr-core/default/default.sock"
  fi
  [ -S "$sock" ] || return 1
  awk -v sock="$sock" '
    $4 == "00010000" && $6 == "01" && $NF == sock { found = 1 }
    END { exit found ? 0 : 1 }
  ' /proc/net/unix
}

doctor_hc_core_running() {
  HC_RESUME_HOME="${HOME_DIR:-/config}"
  if declare -F hc_resume_core_running >/dev/null 2>&1; then
    hc_resume_core_running
    return
  fi
  doctor_hc_core_socket_running "$HC_RESUME_HOME"
}

doctor_hc_status_json() {
  if [ -n "${DOCTOR_HC_STATUS_JSON_FILE:-}" ] && [ -r "$DOCTOR_HC_STATUS_JSON_FILE" ]; then
    cat "$DOCTOR_HC_STATUS_JSON_FILE"
  elif [ -n "${DOCTOR_HC_STATUS_JSON:-}" ]; then
    printf '%s\n' "$DOCTOR_HC_STATUS_JSON"
  else
    local hc_bin
    hc_bin="$(command -v hc 2>/dev/null || true)"
    if [ -n "$hc_bin" ]; then
      doctor_hc_resume_lib
      if doctor_hc_core_running; then
        "$hc_bin" server status --json 2>/dev/null || true
      fi
    fi
  fi
}

doctor_hc_core_pid() {
  local pid="" status_json=""
  if [ -n "${DOCTOR_HC_CORE_PID:-}" ]; then
    printf '%s' "$DOCTOR_HC_CORE_PID"
    return 0
  fi
  status_json="$(doctor_hc_status_json)"
  if [ -n "$status_json" ]; then
    pid="$(jq -r '.pid // empty' <<<"$status_json" 2>/dev/null || true)"
  fi
  printf '%s' "$pid"
}

doctor_hc_core_environ_path() {
  printf '%s/%s/environ\n' "${SESSION_ENV_HC_PROC_ROOT:-/proc}" "$1"
}

doctor_hc_core_snapshot_lib() {
  local lib="${DOCTOR_HC_CORE_SNAPSHOT_LIB:-$(payload_lib_path hc-core-snapshot.sh /usr/local/lib/dev-server/hc-core-snapshot.sh)}"
  if [ -r "$lib" ]; then
    doctor_source_lib "$lib" >/dev/null 2>&1 || true
  fi
}

doctor_hc_core_read_environ() {
  # Read the core environ as newline-separated lines; non-zero when unreadable.
  local pid="$1"
  if declare -F session_env_hc_core_read_environ >/dev/null 2>&1; then
    session_env_hc_core_read_environ "$pid" 2>/dev/null
    return
  fi
  if [ -n "${SESSION_ENV_HC_CORE_ENV_FILE:-}" ] && [ -r "$SESSION_ENV_HC_CORE_ENV_FILE" ]; then
    cat "$SESSION_ENV_HC_CORE_ENV_FILE"
    return 0
  fi
  ( set -o pipefail; cat "$(doctor_hc_core_environ_path "$pid")" 2>/dev/null | tr '\0' '\n' )
}

section_hc() {
  # The image ships an unpinned fallback under /usr/local/bin; a volume copy in
  # ~/.local/bin wins on PATH. No hc on PATH is an image gap. A newer volume
  # binary is fine. A stopped server is expected — available does not mean running.
  local hc_bin
  hc_bin="$(command -v hc 2>/dev/null || true)"
  if [ -z "$hc_bin" ]; then
    echo "  MISSING hc on PATH"
    fail=1
    return 0
  fi
  echo "  OK    hc on PATH"
  info_line "hc $($hc_bin --version 2>/dev/null | head -n1)"
  doctor_hc_resume_lib
  unset HC_RESUME_CORE_RUNNING
  if doctor_hc_core_running; then
    echo "  OK    hc server status reachable"
  else
    echo "  OK    hc server stopped (expected)"
  fi
}

section_converged() {
  # Group 2 (same place + same method): every agent binary resolves to the npm
  # prefix bin and is an npm-global symlink into the prefix lib tree. Group 3
  # (update): no updater off-switch may be set (a disabled updater breaks the
  # Update path the convergence promises).
  bindir="${TARGET_BIN_DIR:-/usr/local/bin}"
  target_ok() { [ "$(command -v "$1" 2>/dev/null)" = "$bindir/$1" ]; }
  npm_linked() {
    local t npm_libdir
    t="$(readlink -f "$bindir/$1" 2>/dev/null || true)"
    npm_libdir="${bindir%/bin}/lib/node_modules"
    case "$t" in "$npm_libdir"/*) return 0 ;; *) return 1 ;; esac
  }
  converged() { target_ok "$1" && npm_linked "$1"; }
  check "opencode converged (place + method)" converged opencode
  check "claude converged (place + method)" converged claude
  check "copilot converged (place + method)" converged copilot
  check "pi converged (place + method)" converged pi
  check "no opencode shadow outside PATH" test ! -e "$HOME_DIR/.opencode/bin/opencode"
  check "claude updater enabled" jq -e '.env.DISABLE_AUTOUPDATER != "1"' "$HOME_DIR/.claude/settings.json"
  check "copilot updater enabled" jq -e '.autoUpdate != false' "$HOME_DIR/.copilot/settings.json"
  check "opencode updater enabled" jq -e '.update != "disable"' "$HOME_DIR/.config/opencode/opencode.json"
}

section_session_env() {
  session_env_doctor_checks
}

# Root-owned 0600 files under /run/dev-server are not open to the login user;
# read them the same way we read PID 1 environ.
session_env_sudo_cat() {
  local path="$1"
  if [ -r "$path" ]; then
    cat "$path"
    return 0
  fi
  sudo -n cat "$path" 2>/dev/null
}

session_env_sudo_readable() {
  local path="$1"
  [ -r "$path" ] && return 0
  sudo -n test -r "$path" 2>/dev/null
}

session_env_sudo_is_regfile() {
  local path="$1"
  [ -f "$path" ] && return 0
  sudo -n test -f "$path" 2>/dev/null
}

session_env_sudo_stat_owner_mode() {
  local path="$1" out
  out="$(stat -c '%U:%a' "$path" 2>/dev/null || true)"
  if [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  sudo -n stat -c '%U:%a' "$path" 2>/dev/null || true
}

doctor_pid1_env_lines() {
  if [ -n "${DOCTOR_PID1_ENV_FILE:-}" ] && [ -r "$DOCTOR_PID1_ENV_FILE" ]; then
    cat "$DOCTOR_PID1_ENV_FILE"
    return 0
  fi
  sudo -n cat /proc/1/environ 2>/dev/null | tr '\0' '\n'
}

doctor_refresh_lock_inherited_fd_check() {
  local lock_file="${HC_REFRESH_LOCK_FILE:-}" proc_root="${SESSION_ENV_HC_PROC_ROOT:-/proc}" holder_pid
  local ok_line="  OK    refresh lock has no inherited-fd signature"
  [ -n "$lock_file" ] || return 0
  declare -F _hc_refresh_lock_inherited_fd_pid >/dev/null 2>&1 || return 0
  if [ ! -e "$lock_file" ]; then
    echo "$ok_line"
    return 0
  fi
  if holder_pid="$(_hc_refresh_lock_inherited_fd_pid "$lock_file" "$proc_root" 2>/dev/null)"; then
    echo "  WARN  refresh lock inherited-fd signature (dead flock holder pid $holder_pid): /proc/locks shows FLOCK WRITE on $lock_file while a live process still has the lock file open"
  else
    echo "$ok_line"
  fi
}

doctor_hc_core_snapshot_skip() {
  echo "  SKIP  hc core snapshot stale check (no running core or session env file)"
}

doctor_settings_health_lines() {
  local saved_rev published_rev hc_refresh_state hc_refresh_reason
  echo "  OK    settings database healthy"
  saved_rev="$(printf '%s\n' "$settings_status_json" | jq -r '.savedRevision // empty' 2>/dev/null || true)"
  published_rev="$(printf '%s\n' "$settings_status_json" | jq -r '.publishedRevision // empty' 2>/dev/null || true)"
  if [ -n "$saved_rev" ] || [ -n "$published_rev" ]; then
    info_line "settings revisions: saved ${saved_rev:-unknown}, published ${published_rev:-unknown}"
  fi
  hc_refresh_state="$(printf '%s\n' "$settings_status_json" | jq -r '.hcRefresh.state // empty' 2>/dev/null || true)"
  hc_refresh_reason="$(printf '%s\n' "$settings_status_json" | jq -r '.hcRefresh.reason // empty' 2>/dev/null || true)"
  case "$hc_refresh_state" in
    applied) echo "  OK    hc refresh applied" ;;
    pending) echo "  INFO  hc refresh pending" ;;
    problem) echo "  WARN  hc refresh problem: ${hc_refresh_reason:-unknown problem}" ;;
  esac
}

session_env_doctor_checks() {
  SESSION_ENV_FILE="${SESSION_ENV_FILE:-/run/dev-server/env}"
  SESSION_ENV_LIB="${DEV_ENV_SYNC_SESSION_ENV_LIB:-/usr/local/lib/dev-server/session-env.sh}"
  if [ ! -r "$SESSION_ENV_LIB" ]; then
    _session_env_doctor_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -r "$_session_env_doctor_dir/session-env.sh" ]; then
      SESSION_ENV_LIB="$_session_env_doctor_dir/session-env.sh"
    fi
  fi
  if [ -r "$SESSION_ENV_LIB" ]; then
    # shellcheck disable=SC1091
    . "$SESSION_ENV_LIB"
  fi
  pam_env_line='session required pam_env.so readenv=1 envfile=/run/dev-server/env'
  check "session env PAM line present" grep -qF "$pam_env_line" /etc/pam.d/sshd
  session_env_file_ok() {
    session_env_sudo_is_regfile "$SESSION_ENV_FILE" || return 1
    [ "$(session_env_sudo_stat_owner_mode "$SESSION_ENV_FILE")" = 'root:600' ]
  }
  check "session env file root-owned mode 0600" session_env_file_ok
  if session_env_sudo_is_regfile "$SESSION_ENV_FILE"; then
    applied_count="$(session_env_sudo_cat "$SESSION_ENV_FILE" | grep -c '=' || true)"
    info_line "session env applied variables: $applied_count"
  else
    info_line "session env applied variables: 0"
  fi
  settings_status_file="${SETTINGS_API_STATUS_FILE:-/run/dev-server/settings-api-status.json}"
  settings_status_json=""
  if session_env_sudo_readable "$settings_status_file"; then
    settings_status_json="$(session_env_sudo_cat "$settings_status_file" 2>/dev/null || true)"
  fi
  if ! printf '%s\n' "$settings_status_json" \
      | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
    echo "  MISSING settings database: settings API status unreadable at $settings_status_file"
    fail=1
  elif printf '%s\n' "$settings_status_json" | jq -e '(.ok == false) or ((.problem // "") != "")' >/dev/null 2>&1; then
    settings_problem="$(printf '%s\n' "$settings_status_json" | jq -r '.problem // "settings database unreadable"' 2>/dev/null || true)"
    [ -n "$settings_problem" ] || settings_problem="settings database unreadable"
    if printf '%s\n' "$settings_status_json" \
        | jq -e '(.ok == false) and (.problemKind == "publish")' >/dev/null 2>&1; then
      doctor_settings_health_lines
      echo "  MISSING session env publish: $settings_problem"
    else
      echo "  MISSING settings database: $settings_problem"
    fi
    fail=1
  elif printf '%s\n' "$settings_status_json" | jq -e '.ok == true' >/dev/null 2>&1; then
    doctor_settings_health_lines
  else
    echo "  MISSING settings database: settings API status unreadable at $settings_status_file"
    fail=1
  fi
  hc_refresh_lock_lib="${DOCTOR_HC_REFRESH_LOCK_LIB:-$(payload_lib_path hc-refresh-lock.sh /usr/local/lib/dev-server/hc-refresh-lock.sh)}"
  doctor_source_lib "$hc_refresh_lock_lib" >/dev/null 2>&1 || true
  doctor_refresh_lock_inherited_fd_check
  if [ -f "$HOME_DIR/.dev-env" ]; then
    echo "  WARN  legacy ~/.dev-env still present in the home"
  else
    echo "  OK    no legacy ~/.dev-env in the home"
  fi
  hc_core_pid="$(doctor_hc_core_pid)"
  if [ -n "$hc_core_pid" ] && session_env_sudo_readable "$SESSION_ENV_FILE"; then
    hc_env=""
    hc_env_readable=0
    doctor_hc_core_snapshot_lib
    if hc_env="$(doctor_hc_core_read_environ "$hc_core_pid")"; then
      hc_env_readable=1
    fi
    if [ "$hc_env_readable" -eq 0 ] && [ -e "$(doctor_hc_core_environ_path "$hc_core_pid")" ]; then
      echo "  SKIP  hc core snapshot stale check (core environ not readable by this user)"
    elif [ "$hc_env_readable" -eq 0 ]; then
      doctor_hc_core_snapshot_skip
    else
      hc_devserver_leak=0
      hc_stale=0
      if declare -F session_env_hc_core_snapshot_classify >/dev/null 2>&1; then
        session_env_hc_core_snapshot_classify "$hc_env" hc_devserver_leak hc_stale
      else
        doctor_hc_core_snapshot_skip
        hc_devserver_leak=0
        hc_stale=0
      fi
      if [ "$hc_devserver_leak" -eq 1 ]; then
        echo "  MISSING hc core environment must not carry DEVSERVER_* names"
        fail=1
      elif declare -F session_env_hc_core_snapshot_classify >/dev/null 2>&1; then
        if [ "$hc_stale" -eq 1 ]; then
          echo "  WARN  hc core snapshot stale relative to the session env file"
        else
          echo "  OK    hc core snapshot matches the session env file"
        fi
      fi
    fi
  else
    doctor_hc_core_snapshot_skip
  fi
  if [ -n "${DOCTOR_KEPLER_PID:-}" ]; then
    kepler_pid="$DOCTOR_KEPLER_PID"
  else
    kepler_pid="$(pgrep -f '/config/.kepler-server/server/index.js' 2>/dev/null | head -1 || true)"
  fi
  kepler_env=""
  kepler_env_readable=0
  kepler_environ_path=""
  if [ -n "$kepler_pid" ] && session_env_sudo_readable "$SESSION_ENV_FILE"; then
    kepler_environ_path="${SESSION_ENV_HC_PROC_ROOT:-/proc}/$kepler_pid/environ"
    if kepler_env="$(set -o pipefail; cat "$kepler_environ_path" 2>/dev/null | tr '\0' '\n')"; then
      kepler_env_readable=1
    fi
  fi
  if [ "$kepler_env_readable" -eq 1 ]; then
    kepler_stale=0
    declare -A session_env_file_map=()
    declare -A kepler_env_map=()
    if declare -F session_env_read_map >/dev/null 2>&1; then
      session_env_read_map session_env_file_map
    fi
    while IFS= read -r proc_line; do
      [ -n "$proc_line" ] || continue
      name="${proc_line%%=*}"
      kepler_env_map["$name"]="${proc_line#*=}"
      case "$name" in
        DEV_ENV_*|*_API_KEY|*_TOKEN|PI_MODEL|PI_PROVIDER|PI_REASONING_LEVEL|COPILOT_*|GH_TOKEN|GITHUB_TOKEN)
          kepler_val="${kepler_env_map[$name]}"
          if [ -n "${session_env_file_map[$name]+x}" ]; then
            file_val="${session_env_file_map[$name]}"
            if [ -n "$file_val" ] && [ "$kepler_val" != "$file_val" ]; then
              kepler_stale=1
              break
            fi
          elif [ -n "$kepler_val" ]; then
            kepler_stale=1
            break
          fi
          ;;
      esac
    done <<<"$kepler_env"
    if [ "$kepler_stale" -eq 0 ]; then
      for name in "${!session_env_file_map[@]}"; do
        case "$name" in
          DEV_ENV_*)
            if [ -z "${kepler_env_map[$name]+x}" ]; then
              kepler_stale=1
              break
            fi
            ;;
        esac
      done
    fi
    if [ "$kepler_stale" -eq 1 ]; then
      echo "  WARN  Kepler-for-dev-server environment stale relative to the session env file"
    else
      echo "  OK    Kepler-for-dev-server environment matches the session env file"
    fi
  elif [ -e "$kepler_environ_path" ]; then
    echo "  SKIP  Kepler-for-dev-server stale check (server environ not readable by this user)"
  else
    echo "  SKIP  Kepler-for-dev-server stale check (no running server or session env file)"
  fi
}

section_ponytail() {
  toolchain_file="${toolchain_file:-/etc/dev-server-toolchain}"
  if [ -r "$toolchain_file" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$toolchain_file"
    set +a
  fi
  expected_ponytail_path="${PONYTAIL_SKILL_PATH:-}"
  ponytail_file_ok() {
    [ -n "$expected_ponytail_path" ] && [ -f "$expected_ponytail_path" ] && [ -r "$expected_ponytail_path" ]
  }
  ponytail_env_ok() {
    local login_val login_env=(HOME="$HOME_DIR")
    # A login shell must read the profile record, not inherit Doctor's sourced exports.
    # Fixture seams: ponytail_login_toolchain picks the record;
    # ponytail_profile_file sources the repo profile when the image copy is stale.
    if [ -n "${ponytail_login_toolchain:-}" ] && [ -r "${ponytail_profile_file:-}" ]; then
      login_env+=(DEV_SERVER_TOOLCHAIN="$ponytail_login_toolchain")
      login_val="$(
        env -i "${login_env[@]}" bash -c \
          '. "$1"; bash -c "printf %s \"\${PONYTAIL_SKILL_PATH:-}\""' _ "$ponytail_profile_file" 2>/dev/null
      )" || true
    else
      login_val="$(env -i HOME="$HOME_DIR" bash -lc 'printf %s "${PONYTAIL_SKILL_PATH:-}"' 2>/dev/null)" || true
    fi
    [ "$login_val" = "$expected_ponytail_path" ]
  }
  local session_env_file="${SESSION_ENV_FILE:-/run/dev-server/env}"
  local -a session_env_lines=()
  local session_env_ponytail_value="" _ponytail_line
  if session_env_sudo_is_regfile "$session_env_file"; then
    while IFS= read -r _ponytail_line || [ -n "$_ponytail_line" ]; do
      [ -n "$_ponytail_line" ] || continue
      # PAM ignores malformed lines; env -i fails on an invalid variable name.
      case "$_ponytail_line" in
        *=*)
          case "${_ponytail_line%%=*}" in
            ''|[0-9]*|*[!A-Za-z0-9_]*) ;;
            *) session_env_lines+=("$_ponytail_line") ;;
          esac
          ;;
      esac
      case "$_ponytail_line" in
        PONYTAIL_SKILL_PATH=*) session_env_ponytail_value="${_ponytail_line#PONYTAIL_SKILL_PATH=}" ;;
      esac
    done < <(session_env_sudo_cat "$session_env_file" 2>/dev/null || true)
  fi
  ponytail_session_env_ok() {
    [ -n "$expected_ponytail_path" ] && [ "$session_env_ponytail_value" = "$expected_ponytail_path" ]
  }
  ponytail_session_env_nonlogin_ok() {
    local nonlogin_val
    # A non-login shell from the published session env only, not Doctor's exports.
    nonlogin_val="$(env -i "${session_env_lines[@]}" bash -c 'printf %s "${PONYTAIL_SKILL_PATH:-}"' 2>/dev/null)" || true
    [ -n "$expected_ponytail_path" ] && [ "$nonlogin_val" = "$expected_ponytail_path" ]
  }
  ponytail_hc_core_check() {
    local hc_core_pid="$1" hc_env="" core_val=""
    if [ -z "$hc_core_pid" ]; then
      echo "  SKIP  ponytail path in hc core environment (no running core)"
      return 0
    fi
    doctor_hc_core_snapshot_lib
    if ! declare -F session_env_hc_core_read_environ >/dev/null 2>&1; then
      echo "  SKIP  ponytail path in hc core environment (core snapshot helper unavailable)"
      return 0
    fi
    if ! hc_env="$(doctor_hc_core_read_environ "$hc_core_pid")"; then
      if [ -e "$(doctor_hc_core_environ_path "$hc_core_pid")" ]; then
        echo "  SKIP  ponytail path in hc core environment (core environ not readable by this user)"
      else
        echo "  SKIP  ponytail path in hc core environment (no running core)"
      fi
      return 0
    fi
    core_val="$(printf '%s\n' "$hc_env" | sed -n 's/^PONYTAIL_SKILL_PATH=//p' | head -n 1)" || true
    if [ -n "$expected_ponytail_path" ] && [ "$core_val" = "$expected_ponytail_path" ]; then
      echo "  OK    ponytail path in hc core environment"
    else
      echo "  WARN  ponytail path missing from hc core environment"
    fi
  }
  ponytail_not_linked() {
    local d
    for d in "$HOME_DIR/.claude/skills" "$HOME_DIR/.agents/skills"; do
      [ -e "$d/ponytail" ] || [ -L "$d/ponytail" ] || continue
      return 1
    done
    return 0
  }
  ponytail_not_a_command() {
    local reg="${skill_commands_json:-/opt/dev-server-skill-commands.json}"
    [ ! -r "$reg" ] && return 0
    ! jq -e '.commands["ponytail"]' "$reg" >/dev/null 2>&1
  }
  check "ponytail skill readable (record: ${expected_ponytail_path:-absent})" ponytail_file_ok
  check "ponytail path exported (login shell)" ponytail_env_ok
  check "ponytail path in session env file" ponytail_session_env_ok
  check "ponytail path exported (non-login shell from session env)" ponytail_session_env_nonlogin_ok
  ponytail_hc_core_check "$(doctor_hc_core_pid)"
  check "ponytail not linked as agent skill" ponytail_not_linked
  check "ponytail not registered as skill command" ponytail_not_a_command
}

section_environment() {
  # The always-loaded environment contract (ADR-0011) must be delivered at the
  # volume root: the image's own link, or a user file the image never touches.
  # A missing delivery, another entry, or a user symlink that does not resolve
  # to a regular file is a hard contract break.
  # The classification has one implementation, shared with the boot linker
  # (ADR-0012's one-implementation rule); a fixture resolves it sibling-first.
  # The runtime path is the volume root: /config/AGENTS.md in the image.
  env_source="${env_source:-/usr/local/share/dev-server/environment-AGENTS.md}"
  env_doc="$HOME_DIR/AGENTS.md"
  environment_contract_lib="${environment_contract_lib:-$(payload_lib_path environment-contract.sh /usr/local/lib/dev-server/environment-contract.sh)}"
  if [ ! -r "$environment_contract_lib" ]; then
    echo "  MISSING environment contract library at $environment_contract_lib"
    fail=1
    return 0
  fi
  # shellcheck disable=SC1090
  . "$environment_contract_lib"
  env_kind="$(environment_contract_classify "$env_source" "$env_doc")"
  # Every delivered kind must resolve to a readable regular file; the broken
  # delivery verdict and its failure flag exist once for every arm.
  env_delivery_ok() { [ -r "$env_doc" ] && [ -f "$env_doc" ]; }
  env_delivery_missing() {
    echo "  MISSING environment AGENTS.md delivery at $env_doc"; fail=1
  }
  case "$env_kind" in
    image-link)
      if env_delivery_ok; then
        echo "  OK    environment AGENTS.md is the image link"
      else
        env_delivery_missing
      fi
      ;;
    user-file|user-link)
      if env_delivery_ok; then
        echo "  OK    environment AGENTS.md is user state (image link not installed)"
      else
        env_delivery_missing
      fi
      ;;
    *)
      # missing, a dangling link, an other entry, or a user symlink that does
      # not resolve to a readable regular file: nothing readable is delivered
      env_delivery_missing
      ;;
  esac
}

section_sshd() {
  # sshd effective config: password auth must be off. Fixture seams:
  # DOCTOR_SSHD_BIN overrides the sshd executable (default: sshd on PATH, else
  # /usr/sbin/sshd). DOCTOR_SSHD_CONFIG_DIR overrides the drop-in directory
  # (default /etc/ssh/sshd_config.d).
  password_auth_verdict() {
    case "$1" in
      off) echo "  OK    password auth off" ;;
      on)
        echo "  MISSING password auth off"
        fail=1
        ;;
    esac
  }
  local sshd_bin config_dir effective user dropin_readable dropin_off f
  config_dir="${DOCTOR_SSHD_CONFIG_DIR:-/etc/ssh/sshd_config.d}"
  if [ -n "${DOCTOR_SSHD_BIN:-}" ]; then
    sshd_bin="$DOCTOR_SSHD_BIN"
  elif command -v sshd >/dev/null 2>&1; then
    sshd_bin="$(command -v sshd)"
  else
    sshd_bin=/usr/sbin/sshd
  fi
  effective=""
  if [ "$(id -u)" -eq 0 ]; then
    effective="$("$sshd_bin" -T 2>/dev/null)" || effective=""
  else
    effective="$(sudo -n "$sshd_bin" -T 2>/dev/null)" || effective=""
  fi
  if [ -n "$effective" ]; then
    if printf '%s\n' "$effective" | grep -qi '^passwordauthentication[[:space:]]\+no'; then
      password_auth_verdict off
    else
      password_auth_verdict on
    fi
    return 0
  fi
  dropin_readable=0
  dropin_off=0
  for f in "$config_dir"/*.conf; do
    [ -e "$f" ] || continue
    [ -r "$f" ] || continue
    dropin_readable=1
    if grep -q '^PasswordAuthentication no' "$f" 2>/dev/null; then
      dropin_off=1
      break
    fi
  done
  if [ "$dropin_off" -eq 1 ]; then
    password_auth_verdict off
  elif [ "$dropin_readable" -eq 1 ]; then
    password_auth_verdict on
  else
    user="$(id -un 2>/dev/null || echo unknown)"
    echo "  SKIP  password auth off (sshd config not readable as $user)"
  fi
}

if [ "$MODE" = section ]; then
  for section_name in $SECTIONS; do
    if [ "$SECTION" = "$section_name" ]; then
      "section_${section_name//-/_}"
      exit "$fail"
    fi
  done
  section_names="$(printf '%s|' $SECTIONS)"
  echo "usage: doctor --section <${section_names%|}>" >&2
  exit 3
fi

if [ ! -r /etc/dev-server-environment-contract ]; then
  echo "  SCOPE this image predates the environment contract (no contract marker); checks skipped"
  exit 2
fi

# The injected-key whitelist's canonical shell parser lives in
# scripts/extract-agent-keys.sh (parity-pinned to the JS boot reader).
# verify.sh embeds it before this payload, so the function is already defined
# there; doctor in the image sources the baked copy instead. A missing baked
# copy must be named here, not surface later as a whitelist failure.
EXTRACTOR=/usr/local/lib/dev-server/extract-agent-keys.sh
extractor_ok=1
if command -v extract_agent_keys >/dev/null 2>&1; then
  :
elif [ -r "$EXTRACTOR" ]; then
  . "$EXTRACTOR"
else
  echo "  MISSING injected-key extractor ($EXTRACTOR)"
  fail=1
  extractor_ok=0
fi

# ---- full run -------------------------------------------------------------
for t in git gh node npm bun opencode claude copilot pi python3 rg fd tmux psql pg_isready preview agent-browser maestro java vercel wrangler pnpm gcc g++ make; do
  check "$t" command -v "$t"
done
check "python3 venv module" python3 -c "import venv"
# group 3 (install) + group 4: Kepler installs and updates through the npm
# prefix, so the prefix must be fully writable and npm's own root must agree
# with it (a reconfigured prefix would split the install method in two).
check "npm global prefix writable" test -w /usr/local/lib/node_modules -a -w /usr/local/bin
npm_root_ok() { [ "$(npm root -g 2>/dev/null)" = "/usr/local/lib/node_modules" ]; }
check "npm global root under the prefix" npm_root_ok
# zero-touch agent defaults: managed keys re-asserted at boot
check "claude managed key (bypassPermissions)" jq -e '.permissions.defaultMode == "bypassPermissions"' "$HOME_DIR/.claude/settings.json"
check "opencode managed key (v2 allow-all)" jq -e '.permissions == [{"action": "*", "resource": "*", "effect": "allow"}]' "$HOME_DIR/.config/opencode/opencode.json"
section_skill_commands
check "copilot trusted folder" jq -e '.trustedFolders | index("/config")' "$HOME_DIR/.copilot/config.json"
check "copilot allow-all wrapper (login shell)" bash -lc 'type copilot | grep -q -- --allow-all'
# shellcheck disable=SC1091
. "$(payload_lib_path agent-defaults.sh /usr/local/lib/dev-server/agent-defaults.sh)"
check "pi managed key (defaultProjectTrust always)" jq -e '.defaultProjectTrust == "always"' "$HOME_DIR/.pi/agent/settings.json"
check "grok managed key (always-approve)" agent_defaults_grok_mode_ok "$HOME_DIR/.grok/config.toml"
if [ -f "$HOME_DIR/.cursor/cli-config.json" ]; then
  check "cursor managed key (approvalMode unrestricted)" jq -e '.approvalMode == "unrestricted"' "$HOME_DIR/.cursor/cli-config.json"
else
  echo "  SKIP  cursor managed key (approvalMode unrestricted) (no legacy Cursor CLI config)"
fi
# group 3 (read): the frozen toolchain record. Agent versions below are
# INFO lines (reported, never gated).
check "toolchain version file" test -r /etc/dev-server-toolchain
set -a; . /etc/dev-server-toolchain 2>/dev/null || true; set +a
for t in opencode claude copilot pi; do
  ver="$("$t" --version 2>/dev/null | head -n 1)"
  info_line "$t ${ver:-unknown}"
done
# agent-browser and Maestro are toolchain too. The Maestro launcher starts a
# JVM, so --quick skips that probe like the browser smokes; the wrapper keeps
# the analytics banner and the update check out of the captured output.
check "agent-browser pinned (record: ${AGENT_BROWSER_VERSION:-absent})" at_version agent-browser "${AGENT_BROWSER_VERSION:-}"
info_line "agent-browser $(agent-browser --version 2>/dev/null | head -n 1)"
check "vercel pinned (record: ${VERCEL_VERSION:-absent})" at_version vercel "${VERCEL_VERSION:-}"
info_line "vercel $(vercel --version 2>/dev/null | head -n 1)"
check "wrangler pinned (record: ${WRANGLER_VERSION:-absent})" at_version wrangler "${WRANGLER_VERSION:-}"
info_line "wrangler $(wrangler --version 2>/dev/null | head -n 1)"
check "pnpm pinned (record: ${PNPM_VERSION:-absent})" at_version pnpm "${PNPM_VERSION:-}"
info_line "pnpm $(pnpm --version 2>/dev/null | head -n 1)"
maestro_at_version() {
  [ -n "$1" ] || return 1
  case "$(MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_DISABLE_UPDATE_CHECK=true maestro --version 2>/dev/null)" in
    *"$1"*) return 0 ;;
  esac
  return 1
}
if [ "$MODE" = quick ]; then
  echo "  SKIP  maestro pinned/probe (--quick)"
else
  check "maestro pinned (record: ${MAESTRO_VERSION:-absent})" maestro_at_version "${MAESTRO_VERSION:-}"
  info_line "maestro $(MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_DISABLE_UPDATE_CHECK=true maestro --version 2>/dev/null | tail -n 1)"
fi
section_postgres
# group 1: Kepler-for-dev-server install. A dev-server without kepler is a
# valid deployment, so an absent install skips instead of failing; a present
# but incomplete one is broken.
section_kepler
section_hc
section_converged
# browser stack: baked, zero-touch (ADR-0003). The session env only arrives via
# the session env file through PAM (ADR-0016 / PITFALLS #18), so env and behavioural smokes run in a
# login shell; both smokes are headless and offline (about:blank). The browser
# path is pinned in toolchain.env and read here from the image's toolchain
# record; the browsers-revision check mirrors the Dockerfile's build assert.
expected_browsers_path="${PLAYWRIGHT_BROWSERS_PATH:-}"
browser_env_ok() {
  # session values must equal the image's record, not a hardcoded literal
  [ "$(bash -lc 'printf %s "${PLAYWRIGHT_BROWSERS_PATH:-}"' 2>/dev/null)" = "$expected_browsers_path" ] &&
    [ "$(bash -lc 'printf %s "${PLAYWRIGHT_SKIP_BROWSER_GC:-}"' 2>/dev/null)" = "1" ]
}
check "playwright pinned (record: ${PLAYWRIGHT_VERSION:-absent})" at_version playwright "${PLAYWRIGHT_VERSION:-}"
check "chromium on PATH" command -v chromium
check "browsers env exported (login shell)" browser_env_ok
section_ponytail
# same revision check the build runs: the browsers must be the ones the pin
# expects (read from the installed Playwright's browsers.json)
browsers_json="$(find /usr/local/lib/node_modules -name browsers.json -path '*playwright-core*' 2>/dev/null | head -1)"
chromium_rev="$(jq -r '.browsers[] | select(.name == "chromium") | .revision' "$browsers_json" 2>/dev/null)" || true
if [ -n "$chromium_rev" ]; then
  check "browsers at the pinned revision ($expected_browsers_path/chromium-$chromium_rev)" test -d "$expected_browsers_path/chromium-$chromium_rev"
else
  echo "  MISSING browsers at the pinned revision (cannot read the installed playwright's browsers.json)"; fail=1
fi
section_environment

# the skill name is the image's baked contract identifier (docker/skill-packs/):
# the home entry must be the image's link into the skill-pack area, not a copy
# (a replaced copy drifts silently from the baked contract)
check_skill_link() {
  local name="$1" d target ok=1
  for d in "$HOME_DIR/.claude/skills" "$HOME_DIR/.agents/skills"; do
    if [ ! -e "$d/$name" ]; then
      echo "  MISSING $name skill not linked in $d"; fail=1; ok=0
    elif [ ! -L "$d/$name" ]; then
      echo "  DRIFT   $name skill in $d is a copy, not the image link"; fail=1; ok=0
    else
      target="$(readlink -f "$d/$name" 2>/dev/null || true)"
      if [ "$target" != "/opt/skill-packs/$name" ]; then
        echo "  DRIFT   $name skill in $d links to $target (outside /opt/skill-packs)"; fail=1; ok=0
      fi
    fi
  done
  [ "$ok" -eq 1 ] && echo "  OK    $name skill linked into the image"
  return 0
}
check_skill_link dev-server-api
check_skill_link dev-server-browsers
check_skill_link dev-server-environment
check_skill_link dev-server-maestro
playwright_smoke() {
  # a unique artifact per run: two concurrent doctors must not collide
  local png; png="$(mktemp --suffix=.png /tmp/doctor-smoke.XXXXXX)"
  rm -f "$png"   # playwright writes the file itself
  if PNG="$png" bash -lc 'playwright screenshot about:blank "$PNG" && test -s "$PNG"'; then
    rm -f "$png"; return 0
  fi
  rm -f "$png"; return 1
}
agent_browser_smoke() {
  # one unique session per run; close it even when open fails
  local session="doctor-smoke-$$-$(date +%s)"
  bash -lc "AGENT_BROWSER_NO_VERSION_CHECK=1 agent-browser --session '$session' open about:blank >&2; rc=\$?; AGENT_BROWSER_NO_VERSION_CHECK=1 agent-browser --session '$session' close >/dev/null 2>&1; exit \$rc"
}
maestro_smoke() {
  # check-syntax proves the CLI and JVM without a device; unique file per run
  local flow rc
  flow="$(mktemp --suffix=.yaml /tmp/doctor-maestro.XXXXXX)"
  printf 'appId: com.example.doctor\n---\n- launchApp\n' > "$flow"
  bash -lc "MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_DISABLE_UPDATE_CHECK=true maestro check-syntax '$flow'" >&2
  rc=$?
  rm -f "$flow"
  return "$rc"
}
if [ "$MODE" = quick ]; then
  echo "  SKIP  browser smokes (--quick)"
else
  smoke "smoke: playwright screenshots a blank page" playwright_smoke
  # the headless chromium command mirrors docs/tools.md and the baked skill (keep in sync)
  smoke "smoke: chromium dumps a blank page" bash -lc 'set -o pipefail; chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank | grep -qi "<html"'
  smoke "smoke: agent-browser opens a blank page" agent_browser_smoke
  smoke "smoke: maestro validates a flow" maestro_smoke
  # proves the image-owned flags in /etc/chromium.d/dev-server: this launch
  # has no explicit --no-sandbox and must still start (ADR-0014)
  smoke "smoke: chromium starts without an explicit sandbox flag" bash -lc 'set -o pipefail; chromium --headless --disable-gpu --dump-dom about:blank | grep -qi "<html"'
fi
# injected keys: deploy env -> session env file -> this session; secret-shaped
# values must never sit in the home (ADR-0016).
if [ -z "${SESSION_ENV_FILE:-}" ]; then
  SESSION_ENV_FILE="$(grep -o '/run/dev-server/env' /usr/local/bin/entrypoint.sh 2>/dev/null | head -1)"
  : "${SESSION_ENV_FILE:=/run/dev-server/env}"
fi
session_env_doctor_checks
if [ "$extractor_ok" = 0 ]; then
  echo "  SKIP  injected-key checks (extractor unavailable)"
else
SESSION_ORIGIN="$(session_origin)"
AGENT_KEYS=""
if [ -r /usr/local/bin/entrypoint.sh ]; then
  AGENT_KEYS="$(extract_agent_keys /usr/local/bin/entrypoint.sh)"
fi
if [ -n "$AGENT_KEYS" ]; then
  echo "  OK    injected-key whitelist (derived from entrypoint)"
else
  echo "  MISSING injected-key whitelist (derived from entrypoint)"; fail=1
fi
PID1_ENV="$(doctor_pid1_env_lines)"
check "container environment readable" test -n "$PID1_ENV"
# >>> injected keys (predicates + sweep kept contiguous so the sweep can be exercised in isolation) >>>
pid1_has() { printf '%s\n' "$PID1_ENV" | grep -q "^$1="; }
pid1_value() { printf '%s\n' "$PID1_ENV" | sed -n "s/^$1=//p" | head -1; }
key_in_file() {
  local name="$1" val="$2" cur
  cur="$(session_env_sudo_cat "$SESSION_ENV_FILE" 2>/dev/null | sed -n "s/^$name=//p" | head -1)"
  [ "$cur" = "$val" ]
}
key_in_session() {
  local name="$1" val="$2" cur
  eval "cur=\${$name:-}"
  [ "$cur" = "$val" ]
}
key_bridged() { key_in_file "$1" "$2" && key_in_session "$1" "$2"; }
key_not_exported() { [ -z "${!1:-}" ]; }
# Provider key names owned by the root-only settings DB (ADR-0022). After
# first-boot import the deploy env is ignored for them, so they get no
# deploy->session bridge check; their values still join the home leak sweep.
MANAGED_PROVIDER_KEYS="OPENCODE_API_KEY OPENROUTER_API_KEY OPENAI_API_KEY XAI_API_KEY ANTHROPIC_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY"
managed_provider_key() {
  local candidate="$1" key
  for key in $MANAGED_PROVIDER_KEYS; do
    [ "$candidate" = "$key" ] && return 0
  done
  return 1
}
leak_sweep() {
  # One pass for every secret-shaped value: a per-key scan costs a full home
  # walk each, which is minutes on multi-GB homes. Never prints values, only
  # the files that contain one; respects a time budget. The API's own root-only
  # DB files are binary SQLite and hold managed provider keys intentionally, so
  # the home walk skips them for the full value set and scans them as text for
  # unmanaged values only.
  local patterns unmanaged_patterns out rc=0 db_rc=0 db_file
  local db_failed=0 db_timed_out=0
  local -a db_files=(
    "$HOME_DIR/.dev-server/api/settings.db"
    "$HOME_DIR/.dev-server/api/settings.db-wal"
    "$HOME_DIR/.dev-server/api/settings.db-shm"
    "$HOME_DIR/.dev-server/api/settings.db-journal"
  )
  patterns="$(mktemp)"; unmanaged_patterns="$(mktemp)"; out="$(mktemp)"
  printf '%s\n' "${secret_values[@]}" > "$patterns"
  timeout "${DOCTOR_SWEEP_BUDGET:-30}" find "$HOME_DIR" \
    \( -path "${db_files[0]}" \
       -o -path "${db_files[1]}" \
       -o -path "${db_files[2]}" \
       -o -path "${db_files[3]}" \) -prune -o \
    -type d \( -name .git -o -name node_modules -o -name .cache \
      -o -name .npm -o -name .bun \) -prune -o \
    -type f -exec grep -IlF -f "$patterns" -- {} + > "$out" 2>/dev/null || rc=$?
  if [ "${#unmanaged_secret_values[@]}" -gt 0 ]; then
    printf '%s\n' "${unmanaged_secret_values[@]}" > "$unmanaged_patterns"
    local -a db_readable=() db_sudo=()
    for db_file in "${db_files[@]}"; do
      if [ -r "$db_file" ]; then
        db_readable+=("$db_file")
      elif sudo -n test -f "$db_file" 2>/dev/null; then
        db_sudo+=("$db_file")
      fi
    done
    if [ "${#db_readable[@]}" -gt 0 ]; then
      timeout "${DOCTOR_SWEEP_BUDGET:-30}" \
        grep -alF -f "$unmanaged_patterns" -- "${db_readable[@]}" >> "$out" 2>/dev/null
      db_rc=$?
      case "$db_rc" in 0|1) ;; 124) db_timed_out=1 ;; *) db_failed="$db_rc" ;; esac
    fi
    if [ "${#db_sudo[@]}" -gt 0 ]; then
      timeout "${DOCTOR_SWEEP_BUDGET:-30}" \
        sudo -n grep -alF -f "$unmanaged_patterns" -- "${db_sudo[@]}" >> "$out" 2>/dev/null
      db_rc=$?
      case "$db_rc" in 0|1) ;; 124) db_timed_out=1 ;; *) db_failed="$db_rc" ;; esac
    fi
  fi
  if [ "$rc" -eq 124 ] || [ "$db_timed_out" -eq 1 ]; then
    echo "  WARN  home leak sweep hit its ${DOCTOR_SWEEP_BUDGET:-30}s budget (set DOCTOR_SWEEP_BUDGET=<seconds> to extend)"
  elif { [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; } || [ "$db_failed" -ne 0 ]; then
    local fail_rc="$rc"
    if [ "$fail_rc" -eq 0 ] || [ "$fail_rc" -eq 1 ]; then fail_rc="$db_failed"; fi
    echo "  WARN  home leak sweep failed (grep exit $fail_rc)"
  elif [ -s "$out" ]; then
    echo "  LEAK  injected-key value found in the home:"; sed 's/^/        /' "$out" | head -5; fail=1
  else
    echo "  OK    no injected-key value in the home"
  fi
  rm -f "$patterns" "$unmanaged_patterns" "$out"
}
secret_values=()
unmanaged_secret_values=()
for k in $AGENT_KEYS; do
  managed_provider_key "$k" && continue
  if pid1_has "$k"; then
    val="$(pid1_value "$k")"
    if [ -n "$val" ]; then
      if [ "$SESSION_ORIGIN" = ssh ]; then
        check "$k bridged deploy->session env file->session" key_bridged "$k" "$val"
      else
        check "$k bridged deploy->session env file" key_in_file "$k" "$val"
        if key_in_session "$k" "$val"; then
          echo "  OK    $k inherited by this $SESSION_ORIGIN session"
        else
          echo "  SKIP  $k not inherited by this $SESSION_ORIGIN session"
        fi
      fi
      case "$k" in *_API_KEY|*_TOKEN) secret_values+=("$val"); unmanaged_secret_values+=("$val") ;; esac
    else
      check "$k empty at deploy, not exported" key_not_exported "$k"
    fi
  else
    echo "  SKIP  $k not set at deploy"
  fi
done
for k in $AGENT_KEYS; do
  case "$k" in *_API_KEY|*_TOKEN) ;; *) continue ;; esac
  managed_provider_key "$k" && continue
  pid1_has "$k" && [ -n "$(pid1_value "$k")" ] && continue
  file_val="$(session_env_sudo_cat "$SESSION_ENV_FILE" 2>/dev/null | sed -n "s/^$k=//p" | head -1)"
  [ -n "$file_val" ] && { secret_values+=("$file_val"); unmanaged_secret_values+=("$file_val"); }
done
for k in $MANAGED_PROVIDER_KEYS; do
  if pid1_has "$k"; then
    val="$(pid1_value "$k")"
    [ -n "$val" ] && secret_values+=("$val")
  fi
  file_val="$(session_env_sudo_cat "$SESSION_ENV_FILE" 2>/dev/null | sed -n "s/^$k=//p" | head -1)"
  [ -n "$file_val" ] && secret_values+=("$file_val")
done
if [ "${#secret_values[@]}" -eq 0 ]; then
  echo "  SKIP  no secret-shaped values to sweep in the home"
elif [ "$MODE" = quick ]; then
  echo "  SKIP  home leak sweep (--quick)"
else
  leak_sweep
fi
fi
# <<< injected keys <<<
# git tuning (optional per docs/install.md: slow disks benefit, nothing depends on it)
git_tuned() { [ "$(git config --global "$1" 2>/dev/null)" = "$2" ]; }
warn "git core.untrackedCache=true" git_tuned core.untrackedCache true
warn "git core.fsmonitor=true" git_tuned core.fsmonitor true
warn "git index.version=4" git_tuned index.version 4
# network speed (DNS + TLS): any well-known HTTPS endpoint works; a failure
# here is environmental, so it warns instead of failing the contract. Retries
# once and names the leg that failed (dns / connect / tls / slow).
https_check() {
  local url="${DOCTOR_HTTPS_URL:-https://example.com}"
  local attempts=2 max_time=15 attempt=1 rc=0 t leg=""
  [ "$MODE" = quick ] && { attempts=1; max_time=3; }
  while [ "$attempt" -le "$attempts" ]; do
    rc=0
    t="$(curl -sS -o /dev/null --connect-timeout 5 --max-time "$max_time" \
          -w '%{time_total}' "$url" 2>/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      awk -v t="$t" 'BEGIN{exit !(t<1)}' && return 0
      leg="slow (${t}s)"
    else
      case "$rc" in
        6) leg="dns (curl exit 6)" ;;
        7) leg="connect (curl exit 7)" ;;
        28) leg="timeout (curl exit 28)" ;;
        35|60) leg="tls (curl exit $rc)" ;;
        *) leg="curl exit $rc" ;;
      esac
    fi
    attempt=$((attempt + 1))
  done
  printf 'network leg: %s\n' "$leg" >&2
  return 1
}
warnv "https reachable (<1s)" https_check
# host health: a struggling host is not a broken contract. Cheap enough for
# --quick; warns, never fails, and names the condition (Unraid's docker.img
# exhaustion shows up exactly as unexplained slowness and failing smokes).
host_health() {
  local issues="" pct load cpus psi
  pct="$(df -P "$HOME_DIR" 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
  if [ -n "$pct" ] && [ "$pct" -ge 90 ] 2>/dev/null; then issues="$issues home ${pct}% full;"; fi
  load="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || true)"
  cpus="$(nproc 2>/dev/null || echo 1)"
  if [ -n "$load" ] && awk -v l="$load" -v n="$cpus" 'BEGIN{exit !(l > 2*n)}' 2>/dev/null; then
    issues="$issues load ${load} on ${cpus} cpus;"
  fi
  if [ -r /proc/pressure/io ]; then
    psi="$(awk '/^some/{sub(/.*avg10=/,""); sub(/ .*/,""); print; exit}' /proc/pressure/io 2>/dev/null || true)"
    if [ -n "$psi" ] && awk -v p="$psi" 'BEGIN{exit !(p > 50)}' 2>/dev/null; then
      issues="$issues io pressure ${psi}%;"
    fi
  fi
  if [ -n "$issues" ]; then echo "  WARN  host health:$issues"; else echo "  OK    host health"; fi
}
host_health
section_sshd
exit $fail
