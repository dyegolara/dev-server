# agent-upgrade.sh - shared helpers for upgrade-instance.sh.
# shellcheck shell=bash

[[ -n ${_AGENT_UPGRADE_LIB_LOADED:-} ]] && return 0
_AGENT_UPGRADE_LIB_LOADED=1

readonly UPGRADE_RC_WAIT=10
readonly UPGRADE_RC_SNAPSHOT=11
readonly UPGRADE_RC_BUSY=12
readonly UPGRADE_RC_PLAN_MISMATCH=13
readonly UPGRADE_RC_DEPLOY=20
readonly UPGRADE_RC_UNREVIVABLE=30
readonly UPGRADE_RC_REVIVE_MISMATCH=40
readonly UPGRADE_RC_HERDR_LAYOUT=41

# _upgrade_launch_hc_row results.
readonly UPGRADE_LAUNCH_OK=0
readonly UPGRADE_LAUNCH_FAILED=1
readonly UPGRADE_LAUNCH_BUILDER_NO_ARGV=2
readonly UPGRADE_LAUNCH_CORE_DOWN=3
# Matches NO_FALLBACK_EXIT in upgrade_revive.py.
readonly UPGRADE_LAUNCH_NO_FALLBACK=4
readonly UPGRADE_LAUNCH_ADOPTED=5
readonly UPGRADE_LAUNCH_HOLD_LOST=6

UPGRADE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPGRADE_HOLD_LIB="${UPGRADE_HOLD_LIB:-$(cd "$UPGRADE_LIB_DIR/../.." && pwd)/docker/hc-upgrade-hold.sh}"
# shellcheck disable=SC1090
if [ -r "$UPGRADE_HOLD_LIB" ]; then . "$UPGRADE_HOLD_LIB"; fi

_upgrade_sudo() {
  if [ "${UPGRADE_NO_SUDO:-0}" = 1 ]; then "$@"; else sudo "$@"; fi
}

_upgrade_docker() { _upgrade_sudo docker "$@"; }

upgrade_log() {
  local c="$1"; shift
  echo "[$(date +%T)] $c: $*"
}

upgrade_backup_base() {
  local c="$1" stamp="$2"
  local base="${UPGRADE_BACKUP_BASE:-/opt/dev-servers}"
  printf '%s/%s-preupgrade-%s' "$base" "$c" "$stamp"
}

upgrade_sessions_json() {
  local c="$1" u="$2"
  _upgrade_docker exec -u "$u" "$c" sh -c '[ -f /config/.kepler-server/data/server.port ] || exit 3
P=$(cat /config/.kepler-server/data/server.port); T=$(cat /config/.kepler-server/data/server.token)
curl -s -m 30 -H "Authorization: Bearer $T" http://127.0.0.1:$P/agent/sessions' 2>/dev/null || true
}

# upgrade_busy_check <container> <user> <kepler-out>
# One busy check over hc agents, chain stages and Kepler sessions.
# Prints one "busy: ..." line per busy item (empty when free) and returns 1
# when anything is busy or unreadable, 0 when free. On a free check writes the
# Kepler sessions JSON (valid list, or empty when there is no Kepler server)
# to <kepler-out>. Unreadable hc, docker top, or a running Kepler server that
# does not answer with a list is busy; never read as zero.
upgrade_busy_check() {
  local c="$1" u="$2" kepler_out="$3"
  local work gets top_file hc_error="" top_error="" kepler_mode="none" kepler_file=""
  local kepler_error="" items py_rc=0 port_rc=0 proc_rc=0
  work="$(mktemp -d)"
  gets="$work/gets.json"
  top_file="$work/top"
  if ! upgrade_hc_core_running "$c" "$u"; then
    hc_error="hc core down"
  elif ! upgrade_write_live_gets "$c" "$u" "$gets" strict-skip-ended 2>"$work/hc.err"; then
    hc_error="$(tr '\n' ' ' <"$work/hc.err" | sed 's/[[:space:]]*$//')"
    [ -n "$hc_error" ] || hc_error="hc ls failed"
  fi
  if ! upgrade_docker_top "$c" >"$top_file" 2>/dev/null; then
    top_error="docker top failed"
  else
    upgrade_export_top_pids "$top_file"
  fi
  _upgrade_docker exec -u "$u" -e HOME=/config "$c" \
    test -f /config/.kepler-server/data/server.port >/dev/null 2>&1 || port_rc=$?
  if [ "$port_rc" -eq 0 ]; then
    _upgrade_docker exec "$c" pgrep -f 'kepler-server/server/index.js' >/dev/null 2>&1
    proc_rc=$?
    if [ "$proc_rc" -eq 0 ]; then
      kepler_mode="running"
      kepler_file="$work/kepler.json"
      upgrade_sessions_json "$c" "$u" >"$kepler_file"
    elif [ "$proc_rc" -ne 1 ]; then
      kepler_error="kepler-server process check failed"
    fi
  elif [ "$port_rc" -ne 1 ]; then
    # Only exit 1 means the port file is absent; a failed docker exec is unknown.
    kepler_error="kepler-server port check failed"
  fi
  local gets_env="$gets" top_env="$top_file"
  [ -n "$hc_error" ] && gets_env=""
  [ -n "$top_error" ] && top_env=""
  items="$(
    UPGRADE_HC_GETS_FILE="$gets_env" UPGRADE_BUSY_HC_ERROR="$hc_error" \
    UPGRADE_DOCKER_TOP_FILE="$top_env" UPGRADE_BUSY_TOP_ERROR="$top_error" \
    UPGRADE_BUSY_KEPLER="$kepler_mode" UPGRADE_BUSY_KEPLER_ERROR="$kepler_error" \
    UPGRADE_KEPLER_FILE="$kepler_file" \
      python3 "$UPGRADE_LIB_DIR/upgrade_busy.py" 2>"$work/py.err"
  )" || py_rc=$?
  if [ "$py_rc" -ne 0 ] && [ -z "$items" ]; then
    items="busy: busy check failed: $(tr '\n' ' ' <"$work/py.err" 2>/dev/null)"
  fi
  if [ -n "$items" ]; then
    printf '%s\n' "$items" | sed '/^$/d'
    rm -rf "$work"
    return 1
  fi
  if [ "$kepler_mode" = running ]; then
    cp "$kepler_file" "$kepler_out"
  else
    : >"$kepler_out"
  fi
  rm -rf "$work"
  return 0
}

# upgrade_wait_busy <container> <user> <kepler-out>
# Polls upgrade_busy_check until free, printing each busy item and its reason,
# then writes the Kepler sessions JSON to <kepler-out>. WAIT_MAX defaults to
# 1800 s, poll interval 60 s, abort exit 10.
upgrade_wait_busy() {
  local c="$1" u="$2" out="$3" waited=0 max="${WAIT_MAX:-1800}" tmp items n line
  tmp="$(mktemp)"
  while :; do
    items="$(upgrade_busy_check "$c" "$u" "$tmp")"
    if [ -z "$items" ]; then
      cp "$tmp" "$out"
      rm -f "$tmp"
      return 0
    fi
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      upgrade_log "$c" "$line"
    done <<<"$items"
    n="$(printf '%s\n' "$items" | grep -c . || true)"
    if [ "$waited" -ge "$max" ]; then
      upgrade_log "$c" "ABORT: $n busy item(s) after ${max}s"
      rm -f "$tmp"
      return "$UPGRADE_RC_WAIT"
    fi
    upgrade_log "$c" "waiting: $n busy item(s)"
    sleep 60
    waited=$((waited + 60))
  done
}

# _upgrade_hc_docker_exec [-i] <user> [docker exec option...] <container> <command...>:
# `docker exec` as the dev user, with HC_RESUME_CORE_RUNNING forwarded when set.
_upgrade_hc_docker_exec() {
  local args=()
  if [ "$1" = -i ]; then args+=(-i); shift; fi
  args+=(-u "$1" -e HOME=/config)
  shift
  if [ -n "${HC_RESUME_CORE_RUNNING+x}" ]; then
    args+=(-e "HC_RESUME_CORE_RUNNING=$HC_RESUME_CORE_RUNNING")
  fi
  _upgrade_docker exec "${args[@]}" "$@"
}

# True when the container hc core answers on its unix socket (ADR-0016 / ADR-0019).
upgrade_hc_core_running() {
  local c="$1" u="$2" lock
  if [ -n "${UPGRADE_HC_RESUME_RECORD_LIB:-}" ] && [ -r "$UPGRADE_HC_RESUME_RECORD_LIB" ]; then
    lock="${HC_RESUME_REFRESH_LOCK_LIB:-$(cd "$UPGRADE_LIB_DIR/../.." && pwd)/docker/hc-refresh-lock.sh}"
    _upgrade_hc_docker_exec "$u" -e "HC_RESUME_REFRESH_LOCK_LIB=$lock" "$c" \
      bash -c '. "$1"; hc_resume_core_running' _ "$UPGRADE_HC_RESUME_RECORD_LIB" 2>/dev/null
  else
    _upgrade_hc_docker_exec "$u" "$c" bash -c \
      '. /usr/local/lib/dev-server/hc-resume-record.sh; hc_resume_core_running' 2>/dev/null
  fi
}

upgrade_volume_path() {
  local c="$1" vol
  vol="$(_upgrade_docker inspect -f '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}' "$c" 2>/dev/null)" || return 1
  printf '%s' "$vol"
}

# The upgrade hold lives in the persistent /config volume; only the upgrade
# path writes it, before deploy removes the old container.
upgrade_upgrade_hold_file() {
  local c="$1" vol
  if [ -n "${UPGRADE_HOLD_FILE:-}" ]; then
    printf '%s\n' "$UPGRADE_HOLD_FILE"
    return 0
  fi
  vol="$(upgrade_volume_path "$c")" || return 1
  case "$vol" in
    /*) ;;
    *) return 1 ;;
  esac
  printf '%s/.dev-server/hc-upgrade-hold\n' "$vol"
}

_upgrade_hold_host_usable() {
  local file="$1" vol
  vol="$(dirname "$(dirname "$file")")"
  if [ "${UPGRADE_NO_SUDO:-0}" = 1 ]; then
    [ -d "$vol" ] && [ -r "$vol" ] && [ -w "$vol" ]
  else
    _upgrade_sudo test -d "$vol" >/dev/null 2>&1
  fi
}

# The one script run on the side that holds the hold file: host, sudo host or
# docker exec. It types its action, the file, the owner and the TTL as argv.
_upgrade_hold_script() {
  [ -r "$UPGRADE_HOLD_LIB" ] || return 1
  cat "$UPGRADE_HOLD_LIB" || return 1
  cat <<'EOS'

action="${1:-}"
file="${2:-}"
own="${3:-}"
ttl="${4:-1800}"
result() { printf '%s\n' "$*"; }
hc_upgrade_hold_parse "$file" >/dev/null
read_err="${HC_UPGRADE_HOLD_READ_ERROR:-0}"
state="${HC_UPGRADE_HOLD_STATE:-unreadable}"
owner="${HC_UPGRADE_HOLD_OWNER:-}"
if [ "$read_err" != 0 ]; then
  result read-error
  exit 24
fi
case "$action" in
  active)
    if [ "$state" = active ]; then result ok; exit 0; fi
    result "inactive $state"
    exit 22 ;;
  take)
    if [ "$state" = active ] && [ "$owner" != "$own" ]; then
      result conflict
      exit 21
    fi
    expiry=$(( $(date +%s) + ttl ))
    line="$(hc_upgrade_hold_format "$expiry" "$own")" || {
      result "write-failed invalid owner or expiry"
      exit 23
    }
    err="$(hc_upgrade_hold_write "$file" "$line" 2>&1)" || {
      result "write-failed $(printf '%s' "$err" | tr '\n' ' ')"
      exit 23
    }
    result ok
    exit 0 ;;
  renew)
    if [ "$state" != active ]; then
      case "$state" in
        none) reason=gone ;;
        expired) reason=expired ;;
        empty) reason=empty ;;
        *) reason=unreadable ;;
      esac
      result "lost $reason"
      exit 22
    fi
    if [ "$owner" != "$own" ]; then
      result "lost another owner"
      exit 22
    fi
    expiry=$(( $(date +%s) + ttl ))
    line="$(hc_upgrade_hold_format "$expiry" "$own")" || {
      result "write-failed invalid owner or expiry"
      exit 23
    }
    err="$(hc_upgrade_hold_write "$file" "$line" 2>&1)" || {
      result "write-failed $(printf '%s' "$err" | tr '\n' ' ')"
      exit 23
    }
    result ok
    exit 0 ;;
  release)
    if [ "$state" != none ] && [ -n "$own" ] && [ "$owner" = "$own" ]; then
      err="$(rm -f "$file" 2>&1)" || {
        result "write-failed $(printf '%s' "$err" | tr '\n' ' ')"
        exit 23
      }
      rmdir "$(dirname "$file")" 2>/dev/null || true
    fi
    result ok
    exit 0 ;;
  *)
    result bad-action
    exit 25 ;;
esac
EOS
}

_upgrade_hold_action_out=""
_upgrade_hold_run_script() {
  local channel="$1" c="$2" file="$3" action="$4" own="$5"
  local script out rc=0
  script="$(mktemp "${TMPDIR:-/tmp}/upgrade-hold-action.XXXXXX")" || {
    _upgrade_hold_action_out="error no temp script"
    return 1
  }
  if ! _upgrade_hold_script >"$script" 2>/dev/null; then
    rm -f "$script"
    _upgrade_hold_action_out="error no hold library"
    return 1
  fi
  if [ "$channel" = exec ]; then
    out="$(_upgrade_docker exec -i -u 0 "$c" bash -s -- "$action" "$file" "$own" "${UPGRADE_HOLD_TTL:-1800}" <"$script" 2>/dev/null)" || rc=$?
  elif [ "$channel" = sudo ]; then
    out="$(_upgrade_sudo bash "$script" "$action" "$file" "$own" "${UPGRADE_HOLD_TTL:-1800}" 2>/dev/null)" || rc=$?
  else
    out="$(bash "$script" "$action" "$file" "$own" "${UPGRADE_HOLD_TTL:-1800}" 2>/dev/null)" || rc=$?
  fi
  rm -f "$script"
  _upgrade_hold_action_out="${out%%$'\n'*}"
  case "$_upgrade_hold_action_out" in
    ok|conflict|read-error|bad-action|inactive\ *|lost\ *|write-failed\ *) return 0 ;;
    *)
      _upgrade_hold_action_out="error exit $rc"
      return 1 ;;
  esac
}

UPGRADE_HOLD_ACTION_RESULT=""
UPGRADE_HOLD_ACTION_REASON=""
_upgrade_hold_action() {
  local action="$1" c="$2" file="$3" own="$4" channel side_file attempt rc out
  UPGRADE_HOLD_ACTION_RESULT=""
  UPGRADE_HOLD_ACTION_REASON=""
  if [ -n "$file" ] && _upgrade_hold_host_usable "$file"; then
    if [ "${UPGRADE_NO_SUDO:-0}" = 1 ]; then channel=host; else channel=sudo; fi
    side_file="$file"
  else
    channel=exec
    side_file="/config/.dev-server/hc-upgrade-hold"
    if [ -z "$c" ]; then
      UPGRADE_HOLD_ACTION_RESULT=read-failed
      UPGRADE_HOLD_ACTION_REASON="no container"
      return 0
    fi
  fi
  for attempt in 1 2 3; do
    rc=0
    _upgrade_hold_run_script "$channel" "$c" "$side_file" "$action" "$own" || rc=$?
    if [ "$rc" -eq 0 ]; then
      out="$_upgrade_hold_action_out"
      case "$out" in
        ok) UPGRADE_HOLD_ACTION_RESULT=ok; return 0 ;;
        conflict) UPGRADE_HOLD_ACTION_RESULT=conflict; return 0 ;;
        lost\ *)
          UPGRADE_HOLD_ACTION_RESULT=lost
          UPGRADE_HOLD_ACTION_REASON="${out#lost }"
          return 0 ;;
        write-failed\ *)
          UPGRADE_HOLD_ACTION_RESULT=write-failed
          UPGRADE_HOLD_ACTION_REASON="${out#write-failed }"
          return 0 ;;
        inactive\ *)
          UPGRADE_HOLD_ACTION_RESULT=inactive
          UPGRADE_HOLD_ACTION_REASON="${out#inactive }"
          return 0 ;;
        read-error) ;;
        *) ;;
      esac
    fi
    [ "$attempt" -ge 3 ] || sleep 0.2
  done
  UPGRADE_HOLD_ACTION_RESULT=read-failed
  UPGRADE_HOLD_ACTION_REASON="read failed"
  return 0
}

_upgrade_hold_resolve_file() {
  local c="$1"
  if [ -z "${UPGRADE_HOLD_FILE:-}" ] && [ -n "$c" ]; then
    UPGRADE_HOLD_FILE="$(upgrade_upgrade_hold_file "$c" 2>/dev/null || true)"
  fi
  if [ -n "${UPGRADE_HOLD_FILE:-}" ]; then export UPGRADE_HOLD_FILE; fi
}

upgrade_upgrade_hold_lost() {
  if [ "${UPGRADE_HOLD_LOST:-0}" = 1 ]; then return 0; fi
  [ -n "${UPGRADE_HOLD_LOST_FILE:-}" ] && [ -e "$UPGRADE_HOLD_LOST_FILE" ]
}

upgrade_upgrade_hold_mark_lost() {
  local reason="${1:-unknown}" first=0
  if [ -n "${UPGRADE_HOLD_LOST_FILE:-}" ]; then
    if [ ! -e "$UPGRADE_HOLD_LOST_FILE" ]; then
      printf '%s\n' "$reason" >"$UPGRADE_HOLD_LOST_FILE" 2>/dev/null || true
      first=1
    fi
  elif [ "${UPGRADE_HOLD_LOST:-0}" != 1 ]; then
    first=1
  fi
  UPGRADE_HOLD_LOST=1
  if [ "$first" = 1 ]; then
    upgrade_log "${UPGRADE_HOLD_CONTAINER:-upgrade}" "upgrade hold lost: $reason"
    # Reads may have failed while the hold was still our own; release only our
    # own hold so the watcher can work once reads succeed.
    upgrade_upgrade_hold_release_file "${UPGRADE_HOLD_FILE:-}" || true
  fi
}

# Take a fresh hold before the old container is removed. A valid unexpired
# hold of another run is never touched and returns 10.
upgrade_upgrade_hold_take() {
  local c="$1" own
  UPGRADE_HOLD_WRITE_ERROR=""
  own="${UPGRADE_HOLD_OWNER:-}"
  if [ -z "$own" ]; then
    UPGRADE_HOLD_WRITE_ERROR="missing upgrade hold owner"
    return 1
  fi
  UPGRADE_HOLD_CONTAINER="$c"
  export UPGRADE_HOLD_CONTAINER
  _upgrade_hold_resolve_file "$c"
  _upgrade_hold_action take "$c" "${UPGRADE_HOLD_FILE:-}" "$own"
  case "$UPGRADE_HOLD_ACTION_RESULT" in
    ok) return 0 ;;
    conflict) return 10 ;;
    write-failed)
      UPGRADE_HOLD_WRITE_ERROR="${UPGRADE_HOLD_ACTION_REASON:-cannot write hold}"
      return 1 ;;
    *)
      UPGRADE_HOLD_WRITE_ERROR="cannot read hold: ${UPGRADE_HOLD_ACTION_REASON:-unknown error}"
      return 1 ;;
  esac
}

_upgrade_hold_clear_renew_warn() {
  UPGRADE_HOLD_RENEW_WARNED=""
  if [ -n "${UPGRADE_HOLD_WARN_FILE:-}" ]; then
    rm -f "$UPGRADE_HOLD_WARN_FILE" 2>/dev/null || true
  fi
}

# Renewed by progress only, and only while the hold is unexpired and its own.
# A failed read is retried a few times; any other non-own state loses the hold
# for good. A failed write while the hold is still valid and its own is not a
# loss: log it once per failure streak and go on.
upgrade_upgrade_hold_renew() {
  local c="${UPGRADE_HOLD_CONTAINER:-}" own="${UPGRADE_HOLD_OWNER:-}"
  local file="${UPGRADE_HOLD_FILE:-}" reason
  upgrade_upgrade_hold_lost && return 1
  if [ -z "$own" ]; then return 0; fi
  if [ -z "$file" ] && [ -z "$c" ]; then return 0; fi
  UPGRADE_HOLD_CONTAINER="$c"
  export UPGRADE_HOLD_CONTAINER
  _upgrade_hold_resolve_file "$c"
  file="${UPGRADE_HOLD_FILE:-}"
  _upgrade_hold_action renew "$c" "$file" "$own"
  case "$UPGRADE_HOLD_ACTION_RESULT" in
    ok)
      _upgrade_hold_clear_renew_warn
      return 0 ;;
    write-failed)
      if [ -n "${UPGRADE_HOLD_WARN_FILE:-}" ]; then
        [ ! -e "$UPGRADE_HOLD_WARN_FILE" ] || return 0
      else
        [ -z "${UPGRADE_HOLD_RENEW_WARNED:-}" ] || return 0
      fi
      UPGRADE_HOLD_RENEW_WARNED=1
      export UPGRADE_HOLD_RENEW_WARNED
      reason="${UPGRADE_HOLD_ACTION_REASON:-unknown error}"
      upgrade_log "${c:-upgrade}" "upgrade hold renewal failed: $reason"
      if [ -n "${UPGRADE_HOLD_WARN_FILE:-}" ]; then
        : >"$UPGRADE_HOLD_WARN_FILE" 2>/dev/null || true
      fi
      return 0 ;;
    lost)
      upgrade_upgrade_hold_mark_lost "${UPGRADE_HOLD_ACTION_REASON:-unknown}"
      return 1 ;;
    *)
      upgrade_upgrade_hold_mark_lost "${UPGRADE_HOLD_ACTION_REASON:-read failed}"
      return 1 ;;
  esac
}

upgrade_upgrade_hold_release_file() {
  local file="${1:-${UPGRADE_HOLD_FILE:-}}" own="${UPGRADE_HOLD_OWNER:-}"
  local c="${UPGRADE_HOLD_CONTAINER:-}"
  [ -n "$own" ] || return 0
  if [ -n "$file" ]; then UPGRADE_HOLD_FILE="$file"; fi
  _upgrade_hold_action release "$c" "$file" "$own"
  return 0
}

# True while the hold file carries any valid, unexpired hold (any owner).
upgrade_upgrade_hold_active() {
  local c="$1" file="${UPGRADE_HOLD_FILE:-}"
  if [ -z "$file" ]; then
    file="$(upgrade_upgrade_hold_file "$c" 2>/dev/null || true)"
  fi
  _upgrade_hold_action active "$c" "$file" "${UPGRADE_HOLD_OWNER:-}"
  [ "$UPGRADE_HOLD_ACTION_RESULT" = ok ]
}

# _upgrade_hc_resume_record_file <container>: the volume resume record path.
_upgrade_hc_resume_record_file() {
  local vol
  vol="$(upgrade_volume_path "$1")" || return 1
  case "$vol" in
    /*) ;;
    *) return 1 ;;
  esac
  printf '%s/.dev-server/hc-resume-record.json' "$vol"
}

# _upgrade_write_resume_record <container> <file> <new-content>
# Atomic replace in the same directory, keeping the old file's owner and mode.
_upgrade_write_resume_record() {
  local file="$2" new="$3" tmp mode uid_gid
  if [ "${UPGRADE_NO_SUDO:-0}" = 1 ]; then
    mkdir -p "$(dirname "$file")" || return 1
    mode=""
    [ -e "$file" ] && mode="$(stat -c '%a' "$file" 2>/dev/null || true)"
    tmp="$(mktemp "$(dirname "$file")/.hc-resume-record.XXXXXX")" || return 1
    if ! cp "$new" "$tmp" || ! chmod "${mode:-644}" "$tmp" || ! mv -f "$tmp" "$file"; then
      rm -f "$tmp"
      return 1
    fi
    return 0
  fi
  _upgrade_sudo mkdir -p "$(dirname "$file")" || return 1
  tmp="${file}.tmp.$$"
  _upgrade_sudo cp "$new" "$tmp" || return 1
  uid_gid=""
  mode=""
  if _upgrade_sudo test -e "$file" 2>/dev/null; then
    uid_gid="$(_upgrade_sudo stat -c '%u:%g' "$file" 2>/dev/null || true)"
    mode="$(_upgrade_sudo stat -c '%a' "$file" 2>/dev/null || true)"
  fi
  [ -n "$uid_gid" ] || uid_gid="${UPGRADE_DEV_UID:-1000}:${UPGRADE_DEV_GID:-1000}"
  _upgrade_sudo chown "$uid_gid" "$tmp" 2>/dev/null || true
  _upgrade_sudo chmod "${mode:-644}" "$tmp" 2>/dev/null || true
  _upgrade_sudo mv -f "$tmp" "$file" || {
    _upgrade_sudo rm -f "$tmp" 2>/dev/null || true
    return 1
  }
}

# upgrade_rekey_hc_resume_record <container> <work-dir>
# After the recreate and before the first launch, gives every record row a
# unique address the new core cannot hand out. Only the address changes; a
# missing record is left absent. Reason on stderr when it fails.
upgrade_rekey_hc_resume_record() {
  local c="$1" work="$2"
  local file old="$work/hc-resume-record.old.json" new="$work/hc-resume-record.rekey.json" err="$work/hc-resume-record.err"
  upgrade_upgrade_hold_lost && return 0
  file="$(_upgrade_hc_resume_record_file "$c")" || { echo "volume path unavailable" >&2; return 1; }
  if [ ! -e "$file" ] \
    && { [ "${UPGRADE_NO_SUDO:-0}" = 1 ] || ! _upgrade_sudo test -e "$file" 2>/dev/null; }; then
    return 0
  fi
  if [ -f "$file" ] && [ -r "$file" ]; then
    cat "$file" >"$old" 2>/dev/null || { echo "cannot read resume record" >&2; return 1; }
  elif ! _upgrade_sudo cat "$file" >"$old" 2>/dev/null; then
    echo "cannot read resume record" >&2
    return 1
  fi
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" rekey-record "$old" >"$new" 2>"$err"; then
    cat "$err" >&2 2>/dev/null || true
    [ -s "$err" ] || echo "cannot rekey resume record" >&2
    return 1
  fi
  upgrade_upgrade_hold_renew || return 0
  _upgrade_write_resume_record "$c" "$file" "$new" || { echo "cannot write resume record" >&2; return 1; }
}

# upgrade_rewrite_hc_resume_record <container> <user> <snapshot> <live-gets> <nn-json> <work-dir>
# Rebinds the volume resume record to the live terminals from a strict live
# list, keeping old rows only for final N/N missing sessions. A missing old
# record is an empty one; any read or write failure leaves the record untouched.
# Reason on stderr when it fails.
upgrade_rewrite_hc_resume_record() {
  local c="$1" u="$2" snap="$3" live="$4" nn="$5" work="$6"
  local file old="$work/hc-resume-record.old.json" new="$work/hc-resume-record.new.json" err="$work/hc-resume-record.err"
  upgrade_upgrade_hold_lost && return 0
  [ -f "$snap" ] && [ -f "$live" ] && [ -f "$nn" ] || { echo "missing rewrite input" >&2; return 1; }
  file="$(_upgrade_hc_resume_record_file "$c")" || { echo "volume path unavailable" >&2; return 1; }
  if [ ! -e "$file" ] \
    && { [ "${UPGRADE_NO_SUDO:-0}" = 1 ] || ! _upgrade_sudo test -e "$file" 2>/dev/null; }; then
    printf '%s' '{"rows":[]}' >"$old" || return 1
  elif [ -f "$file" ] && [ -r "$file" ]; then
    cat "$file" >"$old" 2>/dev/null || { echo "cannot read resume record" >&2; return 1; }
  elif ! _upgrade_sudo cat "$file" >"$old" 2>/dev/null; then
    echo "cannot read resume record" >&2
    return 1
  fi
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" rewrite-record \
      "$snap" "$live" "$nn" "$old" >"$new" 2>"$err"; then
    cat "$err" >&2 2>/dev/null || true
    [ -s "$err" ] || echo "cannot rewrite resume record" >&2
    return 1
  fi
  upgrade_upgrade_hold_renew || return 0
  _upgrade_write_resume_record "$c" "$file" "$new" || { echo "cannot write resume record" >&2; return 1; }
}

upgrade_kepler_csv() {
  printf '%s' "$1" | python3 -c 'import json,sys
try: L=json.load(sys.stdin)
except Exception: L=[]
excluded=set()
if len(sys.argv) > 1 and sys.argv[1]:
    try:
        with open(sys.argv[1], encoding="utf-8") as f: snap=json.load(f)
        for a in snap.get("agents", []):
            if a.get("source") in ("hc", "hc_shell") and a.get("kepler_id"):
                excluded.add(str(a["kepler_id"]))
    except Exception:
        pass
print("id,adapter,state,label")
for s in L:
  if s.get("process") and str(s.get("id")) not in excluded:
    print(s["id"],s["adapterId"],s["state"],(s.get("label") or "").replace(","," "),sep=",")' "${2:-}"
}

# _upgrade_hc_ended <container> <user> <address> <dir>
# True when a fresh hc ls answers and no longer lists <address>. A down core or
# a failed or unparsable hc ls is false: liveness unknown.
_upgrade_hc_ended() {
  local c="$1" u="$2" addr="$3" dir="$4"
  upgrade_hc_core_running "$c" "$u" || return 1
  _upgrade_hc_docker_exec "$u" "$c" hc ls --json </dev/null >"$dir/ls-again" 2>/dev/null || return 1
  python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" ls-addresses "$dir/ls-again" strict \
    >"$dir/addresses-again" 2>/dev/null || return 1
  ! grep -qxF -- "$addr" "$dir/addresses-again"
}

# upgrade_write_live_gets <container> <user> <out-file> [lenient|strict|strict-skip-ended]
# Writes {address: hc get body} for every terminal hc ls lists, in that order.
# The bodies go through files: about 2 KB a terminal passes the per-variable
# environment limit at about 60 terminals. With lenient, the default, a failed
# hc ls is an empty list and a failed hc get an empty body. With strict, either
# one fails the call with its cause on stderr. strict-skip-ended is strict, but
# a terminal whose hc get failed and that a second hc ls no longer lists has
# ended: it is left out instead. So is a terminal whose hc get body has state
# "finished"; a body without state is live. lenient and strict keep a finished
# body. Any other mode fails the call.
upgrade_write_live_gets() {
  local c="$1" u="$2" out="$3" mode="${4-lenient}" strict="" dir addr i=0
  case "$mode" in
    lenient) ;;
    strict|strict-skip-ended) strict=strict ;;
    *) echo "unknown live read mode: '$mode'" >&2; return 1 ;;
  esac
  dir="$(mktemp -d)"
  if ! upgrade_hc_core_running "$c" "$u"; then
    if [ -n "$strict" ]; then echo "hc ls failed" >&2; rm -rf "$dir"; return 1; fi
    : >"$dir/ls"
  elif ! _upgrade_hc_docker_exec "$u" "$c" hc ls --json >"$dir/ls" 2>/dev/null; then
    if [ -n "$strict" ]; then echo "hc ls failed" >&2; rm -rf "$dir"; return 1; fi
    : >"$dir/ls"
  fi
  # shellcheck disable=SC2086
  python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" ls-addresses "$dir/ls" $strict >"$dir/addresses" \
    || { rm -rf "$dir"; return 1; }
  while IFS= read -r addr; do
    i=$((i + 1))
    if ! upgrade_hc_core_running "$c" "$u"; then
      if [ -n "$strict" ]; then echo "hc get $addr failed" >&2; rm -rf "$dir"; return 1; fi
      : >"$dir/$i"
    elif ! _upgrade_hc_docker_exec "$u" "$c" hc get "$addr" --json </dev/null >"$dir/$i" 2>/dev/null \
      && [ -n "$strict" ]; then
      # gets-map leaves out an address without a body file.
      if [ "$mode" = strict-skip-ended ] && _upgrade_hc_ended "$c" "$u" "$addr" "$dir"; then rm -f "$dir/$i"; continue; fi
      echo "hc get $addr failed" >&2; rm -rf "$dir"; return 1
    fi
  done <"$dir/addresses"
  # The revive launches without --rm, so hc get can still answer for a terminal
  # that finished after hc ls listed it; gets-map leaves out its body in
  # strict-skip-ended.
  python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" gets-map "$dir" ${strict:+"$mode"} >"$out" \
    || { rm -rf "$dir"; return 1; }
  rm -rf "$dir"
}

# upgrade_refresh_live_gets <container> <user> <live-file> <mode> [wanted-name]
# Updates <live-file> from one hc ls --json: hc get runs only for an address
# new since the last read or holding the wanted name. Same modes as
# upgrade_write_live_gets. Lenient failures keep the previous list.
upgrade_refresh_live_gets() {
  local c="$1" u="$2" live="$3" mode="${4-lenient}" wanted="${5:-}"
  local strict="" dir idx addr
  case "$mode" in
    lenient) ;;
    strict|strict-skip-ended) strict=strict ;;
    *) echo "unknown live read mode: '$mode'" >&2; return 1 ;;
  esac
  dir="$(mktemp -d)"
  if ! upgrade_hc_core_running "$c" "$u"; then
    if [ -n "$strict" ]; then echo "hc ls failed" >&2; rm -rf "$dir"; return 1; fi
    rm -rf "$dir"; return 0
  fi
  if ! _upgrade_hc_docker_exec "$u" "$c" hc ls --json </dev/null >"$dir/ls" 2>/dev/null; then
    if [ -n "$strict" ]; then echo "hc ls failed" >&2; rm -rf "$dir"; return 1; fi
    rm -rf "$dir"; return 0
  fi
  local plan_args=("$live" "$dir/ls" "$dir/need")
  [ -n "$wanted" ] && plan_args+=("$wanted")
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" live-refresh-plan \
      "${plan_args[@]}" 2>"$dir/plan.err"; then
    if [ -n "$strict" ]; then cat "$dir/plan.err" >&2; rm -rf "$dir"; return 1; fi
    rm -rf "$dir"; return 0
  fi
  while IFS=$'\t' read -r idx addr; do
    [ -n "$addr" ] || continue
    if ! upgrade_hc_core_running "$c" "$u"; then
      if [ -n "$strict" ]; then echo "hc get $addr failed" >&2; rm -rf "$dir"; return 1; fi
      : >"$dir/$idx"
      continue
    fi
    if ! _upgrade_hc_docker_exec "$u" "$c" hc get "$addr" --json </dev/null >"$dir/$idx" 2>/dev/null; then
      if [ -n "$strict" ] && [ "$mode" = strict-skip-ended ] \
        && _upgrade_hc_ended "$c" "$u" "$addr" "$dir"; then
        rm -f "$dir/$idx"
        continue
      fi
      if [ -n "$strict" ]; then echo "hc get $addr failed" >&2; rm -rf "$dir"; return 1; fi
      : >"$dir/$idx"
    fi
  done <"$dir/need"
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" live-refresh-merge \
      "$live" "$dir/ls" "$dir/need" "$dir" "$dir/out" "$mode" 2>"$dir/merge.err"; then
    if [ -n "$strict" ]; then cat "$dir/merge.err" >&2; rm -rf "$dir"; return 1; fi
    rm -rf "$dir"; return 0
  fi
  mv "$dir/out" "$live"
  rm -rf "$dir"
}

upgrade_docker_top() {
  local c="$1"
  _upgrade_docker top "$c" -eo pid,ppid,args
}

# `docker top` prints host pids; hc and kepler-server report pids inside the
# container. The last NSpid field of the host /proc entry is the container pid.
upgrade_container_pid() {
  local host_pid="$1"
  _upgrade_sudo cat "${UPGRADE_HOST_PROC:-/proc}/$host_pid/status" 2>/dev/null \
    | awk '$1 == "NSpid:" { print $NF }'
}

upgrade_proc_cwd() {
  local c="$1" host_pid="$2" container_pid="$3"
  _upgrade_sudo readlink "${UPGRADE_HOST_PROC:-/proc}/$host_pid/cwd" 2>/dev/null || \
    _upgrade_docker exec "$c" readlink "/proc/$container_pid/cwd" 2>/dev/null || true
}

# upgrade_export_top_pids <top-file> [container] [pids-out]: export each host
# pid's container pid from a `docker top` body, and with a container also its
# cwd. With pids-out, save the host/container pairs captured while the
# container is running, so a later match never reads /proc after a recreate.
upgrade_export_top_pids() {
  local top_file="$1" container="${2:-}" pids_out="${3:-}" host_pid container_pid
  if [ -n "$pids_out" ]; then
    : >"$pids_out" || return 1
  fi
  while read -r host_pid; do
    [ -n "$host_pid" ] || continue
    container_pid="$(upgrade_container_pid "$host_pid")"
    export "UPGRADE_CONTAINER_PID_${host_pid}=${container_pid:-$host_pid}"
    if [ -n "$pids_out" ]; then
      printf '%s %s\n' "$host_pid" "${container_pid:-$host_pid}" >>"$pids_out"
    fi
    if [ -n "$container" ]; then
      export "UPGRADE_PROC_CWD_${host_pid}=$(upgrade_proc_cwd "$container" "$host_pid" "${container_pid:-$host_pid}")"
    fi
  done < <(UPGRADE_DOCKER_TOP_FILE="$top_file" python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" top-pids)
}

# upgrade_hc_connect <container> <user>: `hc connect` in the container as the dev
# user, stdin passed through. Gated on a running core: hc connect starts one.
upgrade_hc_connect() {
  local c="$1" u="$2"
  upgrade_hc_core_running "$c" "$u" </dev/null || { echo "hc core not running" >&2; return 1; }
  _upgrade_hc_docker_exec -i "$u" "$c" hc connect
}

# _upgrade_with_hc_connect <container> <user> <command...>: runs <command...>
# with `-- <argv>` appended, the argv a child process execs to reach
# upgrade_hc_connect.
_upgrade_with_hc_connect() {
  local c="$1" u="$2"
  shift 2
  "$@" -- bash -c '. "$1"; upgrade_hc_connect "$2" "$3"' _ "$UPGRADE_LIB_DIR/agent-upgrade.sh" "$c" "$u"
}

# upgrade_save_herdr_layout <container> <user> <bk>
# Saves the Herdr app layout document (doc.get over upgrade_hc_connect, which
# never starts a stopped core) to <bk>/herdr-layout.json as {"value", "version"}.
# Never fails the snapshot: a failed read appends its cause to
# <bk>/snapshot-warnings.txt and returns 0. It prints nothing: the caller's
# stdout is agents.json and its last stderr line is the snapshot failure cause.
# Each caller shows the warnings file once the snapshot is done.
upgrade_save_herdr_layout() {
  local c="$1" u="$2" bk="$3" cause
  rm -f "$bk/herdr-layout.json"
  cause="$(_upgrade_with_hc_connect "$c" "$u" \
    python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" layout-doc "$bk/herdr-layout.json" \
    </dev/null 2>&1 >/dev/null)" && return 0
  rm -f "$bk/herdr-layout.json"
  printf 'herdr layout not saved: %s\n' "${cause##*$'\n'}" >>"$bk/snapshot-warnings.txt"
  return 0
}

# upgrade_write_herdr_layout <container> <user> <bk> <snapshot-file> <live-gets-file> <acked-print>
# After the revive: rewrites the layout document saved in <bk>/herdr-layout.json
# onto the live addresses. Prints one line to log when it wrote or failed;
# nothing when there is no document or the core already holds the result
# (ADR-0021 addendum point 2). The post-check (ADR-0021 addendum point 4)
# writes one revive error line per pane not on a live terminal of its space
# to <bk>/layout-errors.txt, for print-missing.
upgrade_write_herdr_layout() {
  local c="$1" u="$2" bk="$3" snap="$4" live="$5" acked="$6"
  if upgrade_upgrade_hold_lost; then return 0; fi
  rm -f "$bk/layout-errors.txt"
  [ -f "$bk/herdr-layout.json" ] || return 0
  upgrade_upgrade_hold_renew || return 0
  UPGRADE_LIVE_GETS_FILE="$live" UPGRADE_ACKED_PRINT="$acked" UPGRADE_LAYOUT_ERRORS="$bk/layout-errors.txt" \
    _upgrade_with_hc_connect "$c" "$u" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" write-layout "$bk/herdr-layout.json" <"$snap"
}

# upgrade_write_label_errors <bk> <snapshot-file> <live-gets-file> <acked-print> [approved-plan] [final-plan]
# Writes one revive error line per snapshot label a restored live terminal
# lacks (or holds with another value) to <bk>/label-errors.txt. A missing
# session stays N/N's exit 40, not a label failure. Fails closed: exit 1 with
# lines is a label failure; any other failure writes one error line with the
# cause, so the run ends in exit 41 too.
upgrade_write_label_errors() {
  local bk="$1" snap="$2" live="$3" acked="$4"
  local approved="${5:-}" final="${6:-}"
  local -a envs=("UPGRADE_LIVE_GETS_FILE=$live" "UPGRADE_ACKED_PRINT=$acked")
  if [ -n "$approved" ] && [ -n "$final" ]; then
    envs+=("UPGRADE_APPROVED_PLAN_FILE=$approved" "UPGRADE_FINAL_PLAN_FILE=$final")
  fi
  local err_file="$bk/label-errors.err" rc=0 cause
  rm -f "$bk/label-errors.txt" "$err_file"
  env "${envs[@]}" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" label-check <"$snap" \
    >"$bk/label-errors.txt" 2>"$err_file" || rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$bk/label-errors.txt" ]; then
    rm -f "$err_file"
    return 0
  fi
  if [ "$rc" -eq 1 ] && [ -s "$bk/label-errors.txt" ]; then
    rm -f "$err_file"
    return 0
  fi
  cause="$(tr '\n' ' ' <"$err_file" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  if [ -z "$cause" ]; then
    if [ "$rc" -eq 0 ]; then
      cause="label check exited 0 with errors"
    else
      cause="label check failed (exit $rc)"
    fi
  fi
  printf 'revive error: label check failed: %s\n' "$cause" >"$bk/label-errors.txt"
  rm -f "$err_file"
  return 0
}

# upgrade_plan_unknown_add <unknown-tsv> <part> <cause>: append one unreadable
# part to the plan's unknown list.
upgrade_plan_unknown_add() {
  local file="$1" part="$2" cause="$3"
  part="$(printf '%s' "$part" | tr '\t\n' '  ')"
  cause="$(printf '%s' "$cause" | tr '\t\n' '  ' | sed 's/[[:space:]]*$//')"
  [ -n "$cause" ] || cause="unreadable"
  printf '%s\t%s\n' "$part" "$cause" >>"$file"
}

# upgrade_collect_plan_inputs <container> <user> <backup-dir> <unknown-tsv>
# Lenient single read for a dry run/SNAPSHOT_ONLY plan: one
# unreadable source is recorded in <unknown-tsv> and the readable parts are
# kept. Returns 1 only when the container cannot be inspected. Exports the
# input files for build_snapshot and upgrade_plan.py.
upgrade_collect_plan_inputs() {
  local c="$1" u="$2" bk="$3" unknown="$4"
  local hcdir addr i=0 cause cause_file port_rc=0 proc_rc=0 body_rc
  mkdir -p "$bk"
  : >"$unknown"
  rm -f "$bk/docker-pids"
  if ! _upgrade_docker inspect "$c" >"$bk/inspect.json" 2>/dev/null; then
    echo "docker inspect failed" >&2
    return 1
  fi
  if [ ! -s "$bk/inspect.json" ]; then
    echo "docker inspect failed" >&2
    return 1
  fi
  export UPGRADE_HC_GETS_FILE="$bk/hc-gets.json"
  export UPGRADE_DOCKER_TOP_FILE="$bk/docker-top"
  export UPGRADE_KEPLER_FILE="$bk/kepler-sessions.json"
  printf '%s' '{}' >"$UPGRADE_HC_GETS_FILE"
  printf '%s\n' 'PID PPID ARGS' >"$UPGRADE_DOCKER_TOP_FILE"
  printf '%s' '[]' >"$UPGRADE_KEPLER_FILE"
  if ! upgrade_hc_core_running "$c" "$u"; then
    upgrade_plan_unknown_add "$unknown" hc "hc core down"
  else
    hcdir="$(mktemp -d)"
    if ! _upgrade_hc_docker_exec "$u" "$c" hc ls --json >"$hcdir/ls" 2>/dev/null; then
      upgrade_plan_unknown_add "$unknown" hc "hc ls failed"
    elif ! python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" ls-addresses "$hcdir/ls" strict \
      >"$hcdir/addresses" 2>"$hcdir/ls-addresses.err"; then
      cause="$(tail -1 "$hcdir/ls-addresses.err" 2>/dev/null)"
      upgrade_plan_unknown_add "$unknown" hc "${cause:-hc ls failed}"
    else
      while IFS= read -r addr; do
        [ -n "$addr" ] || continue
        i=$((i + 1))
        if ! upgrade_hc_core_running "$c" "$u"; then
          upgrade_plan_unknown_add "$unknown" hc "hc core down"
          break
        fi
        if ! _upgrade_hc_docker_exec "$u" "$c" hc get "$addr" --json </dev/null >"$hcdir/$i" 2>/dev/null; then
          rm -f "$hcdir/$i"
          if _upgrade_hc_ended "$c" "$u" "$addr" "$hcdir"; then
            continue
          fi
          upgrade_plan_unknown_add "$unknown" hc "hc get $addr failed"
          continue
        fi
        python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(d, dict) else 1)' "$hcdir/$i"
        body_rc=$?
        if [ "$body_rc" -ne 0 ]; then
          rm -f "$hcdir/$i"
          upgrade_plan_unknown_add "$unknown" hc "hc get $addr printed unparsable output"
        fi
      done <"$hcdir/addresses"
    fi
    if [ -f "$hcdir/ls" ]; then
      python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" gets-map "$hcdir" strict-skip-ended >"$UPGRADE_HC_GETS_FILE" 2>/dev/null \
        || printf '%s' '{}' >"$UPGRADE_HC_GETS_FILE"
    fi
    rm -rf "$hcdir"
  fi
  if ! upgrade_docker_top "$c" >"$UPGRADE_DOCKER_TOP_FILE" 2>/dev/null; then
    upgrade_plan_unknown_add "$unknown" "docker top" "docker top failed"
    printf '%s\n' 'PID PPID ARGS' >"$UPGRADE_DOCKER_TOP_FILE"
  else
    upgrade_export_top_pids "$UPGRADE_DOCKER_TOP_FILE" "$c" "$bk/docker-pids"
  fi
  _upgrade_docker exec -u "$u" -e HOME=/config "$c" \
    test -f /config/.kepler-server/data/server.port >/dev/null 2>&1 || port_rc=$?
  if [ "$port_rc" -eq 0 ]; then
    _upgrade_docker exec "$c" pgrep -f 'kepler-server/server/index.js' >/dev/null 2>&1
    proc_rc=$?
    if [ "$proc_rc" -eq 0 ]; then
      cause_file="$(mktemp)"
      upgrade_sessions_json "$c" "$u" >"$cause_file"
      if python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(d, list) and all(isinstance(x, dict) for x in d) else 1)' "$cause_file"; then
        cp "$cause_file" "$UPGRADE_KEPLER_FILE"
      else
        upgrade_plan_unknown_add "$unknown" kepler "kepler-server: did not answer with a session list"
      fi
      rm -f "$cause_file"
    elif [ "$proc_rc" -ne 1 ]; then
      upgrade_plan_unknown_add "$unknown" kepler "kepler-server process check failed"
    fi
  elif [ "$port_rc" -ne 1 ]; then
    upgrade_plan_unknown_add "$unknown" kepler "kepler-server port check failed"
  fi
  return 0
}

# upgrade_build_snapshot_plan <container> <user> <stamp> <backup-dir> <work-dir>
# Lenient snapshot and plan pipeline shared by dry run/SNAPSHOT_ONLY, the
# approved-plan pre-build check and the approved-plan second snapshot. Reads
# the readable parts, writes the snapshot files into <backup-dir>, and writes
# agents.json, issues.json, busy.txt and plan.json into <work-dir>.
# On failure prints the cause on stderr and returns 1.
upgrade_build_snapshot_plan() {
  local c="$1" u="$2" stamp="$3" bk="$4" work="$5"
  local unknown="$work/unknown.tsv" cause
  mkdir -p "$bk" "$work" || { echo "cannot create work directories" >&2; return 1; }
  if ! upgrade_collect_plan_inputs "$c" "$u" "$bk" "$unknown" 2>"$work/collect.err"; then
    cause="$(tail -1 "$work/collect.err" 2>/dev/null || true)"
    echo "${cause:-cannot read the container}" >&2
    return 1
  fi
  upgrade_save_herdr_layout "$c" "$u" "$bk"
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" build "$c" "$stamp" \
    >"$work/agents.json" 2>"$work/snapshot.err"; then
    cause="$(tail -1 "$work/snapshot.err" 2>/dev/null || true)"
    echo "${cause:-snapshot build failed}" >&2
    return 1
  fi
  if ! python3 -c 'import json,sys
d=json.load(open(sys.argv[1], encoding="utf-8"))
assert isinstance(d,dict) and isinstance(d.get("agents"),list)' "$work/agents.json" 2>/dev/null; then
    echo "agents.json is empty or invalid" >&2
    return 1
  fi
  if ! upgrade_write_snapshot_files "$bk" "$(cat "$work/agents.json")" \
    "$(cat "${UPGRADE_KEPLER_FILE:-}" 2>/dev/null || true)" "$unknown"; then
    echo "cannot write snapshot files" >&2
    return 1
  fi
  if ! upgrade_report_unrevivable "$c" "$u" "$stamp" "$(cat "$work/agents.json")" \
    >"$work/issues.json" 2>"$work/issues.err"; then
    cause="$(tail -1 "$work/issues.err" 2>/dev/null || true)"
    echo "unrevivable report: ${cause:-failed}" >&2
    return 1
  fi
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' \
    "$work/issues.json" 2>/dev/null; then
    echo "unrevivable report is not JSON" >&2
    return 1
  fi
  if ! python3 "$UPGRADE_LIB_DIR/upgrade_plan.py" build "$c" "$work/agents.json" \
    "$work/issues.json" "$unknown" "$work/busy.txt" >"$work/plan.json" 2>"$work/plan.err"; then
    cause="$(tail -1 "$work/plan.err" 2>/dev/null || true)"
    echo "plan failed: ${cause:-cannot build plan}" >&2
    return 1
  fi
  if ! python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' \
    "$work/plan.json" 2>/dev/null; then
    echo "plan failed: empty plan" >&2
    return 1
  fi
  return 0
}

# upgrade_compare_plan <approved-plan> <current-plan> <work-dir>
# Runs the approved-plan comparison (ADR-0021 decision 11) and writes
# <work-dir>/stops.txt and compare.err.
# Returns 0 on a match, 13 on a mismatch, or 1 with the cause on stderr.
upgrade_compare_plan() {
  local approved="$1" current="$2" work="$3" rc=0 cause
  python3 "$UPGRADE_LIB_DIR/upgrade_plan.py" compare "$approved" "$current" \
    >"$work/stops.txt" 2>"$work/compare.err" || rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq "$UPGRADE_RC_PLAN_MISMATCH" ]; then
    return "$rc"
  fi
  cause="$(tail -1 "$work/compare.err" 2>/dev/null || true)"
  echo "approved-plan comparison failed: ${cause:-failed}" >&2
  return 1
}

# upgrade_write_snapshot_files <bk> <agents-json> <kepler-json> [<unknown-tsv>]
# Writes agents.txt and, only when nothing is under unknown, the trusted
# snapshot files agents.json and live-sessions.csv. With any unknown
# part neither trusted name is left in <bk>, including a copy from an earlier
# run with the same stamp, so an incomplete snapshot cannot pass as one to
# revive from. Shared by dry-run/SNAPSHOT_ONLY, the approved-plan pre-build
# snapshot and the approved-plan second snapshot.
upgrade_write_snapshot_files() {
  local bk="$1" json="$2" kepler="$3" unknown="${4:-}"
  if [ -n "$unknown" ] && [ -s "$unknown" ]; then
    rm -f "$bk/agents.json" "$bk/live-sessions.csv"
  else
    printf '%s\n' "$json" >"$bk/agents.json" || return 1
    upgrade_kepler_csv "$kepler" "$bk/agents.json" >"$bk/live-sessions.csv" || return 1
  fi
  printf '%s' "$json" | python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" txt "$bk/agents.txt" || return 1
}

# Prints agents.json on success. On failure prints the cause on stderr and
# returns non-zero; agents.json is then absent or empty.
upgrade_collect_snapshot() {
  local c="$1" u="$2" bk="$3" stamp="$4" J="$5" keep_top="${6:-}"
  local vol db json
  rm -f "$bk/agents.json" "$bk/snapshot-warnings.txt" "$bk/docker-pids"
  printf '%s' "$J" >"$bk/kepler-sessions.json"
  if ! _upgrade_docker inspect "$c" >"$bk/inspect.json" 2>/dev/null; then
    echo "docker inspect failed" >&2
    return "$UPGRADE_RC_SNAPSHOT"
  fi
  if [ ! -s "$bk/inspect.json" ]; then
    echo "docker inspect failed" >&2
    return "$UPGRADE_RC_SNAPSHOT"
  fi
  vol="$(upgrade_volume_path "$c")" || {
    echo "docker inspect failed" >&2
    return "$UPGRADE_RC_SNAPSHOT"
  }
  db="$vol/.kepler-server/data/app.db"
  if [ -n "$vol" ] && _upgrade_sudo test -f "$db" 2>/dev/null; then
    if ! _upgrade_sudo sqlite3 -readonly "$db" ".backup $bk/app.db" 2>/dev/null; then
      echo "Kepler app.db backup failed" >&2
      return "$UPGRADE_RC_SNAPSHOT"
    fi
  fi
  export UPGRADE_KEPLER_FILE="$bk/kepler-sessions.json"
  upgrade_write_live_gets "$c" "$u" "$bk/hc-gets.json" strict || return 1
  export UPGRADE_HC_GETS_FILE="$bk/hc-gets.json"
  upgrade_save_herdr_layout "$c" "$u" "$bk"
  local top_file
  if [ -n "$keep_top" ]; then
    top_file="$keep_top"
  else
    top_file="$(mktemp "${TMPDIR:-/tmp}/upgrade-docker-top.XXXXXX")"
  fi
  upgrade_docker_top "$c" >"$top_file" || { rm -f "$top_file"; echo "docker top failed" >&2; return 1; }
  export UPGRADE_DOCKER_TOP_FILE="$top_file"
  unset UPGRADE_DOCKER_TOP
  upgrade_export_top_pids "$top_file" "$c" "$bk/docker-pids"
  json="$(python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" build "$c" "$stamp")" || { rm -f "$top_file"; return 1; }
  [ -n "$keep_top" ] || rm -f "$top_file"
  unset UPGRADE_DOCKER_TOP_FILE
  if ! printf '%s' "$json" | python3 -c 'import json,sys
d=json.load(sys.stdin)
assert isinstance(d,dict) and isinstance(d.get("agents"),list)' 2>/dev/null; then
    echo "agents.json is empty or invalid" >&2
    return 1
  fi
  # A Kepler session hc won (its own or absorbed process) is not reconnected.
  upgrade_write_snapshot_files "$bk" "$json" "$J" || return 1
  printf '%s' "$json"
}

upgrade_print_snapshot_line() {
  local bk="$1" json="$2"
  printf '%s' "$json" | python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" line "$bk"
}

upgrade_cwd_exists() {
  local c="$1" u="$2" cwd="$3"
  [ -z "$cwd" ] && return 0
  _upgrade_docker exec -u "$u" -e HOME=/config "$c" test -d "$cwd" 2>/dev/null
}

upgrade_tmp_handoffs() {
  local c="$1" u="$2"
  _upgrade_docker exec -u "$u" -e HOME=/config "$c" sh -c 'ls /tmp/handoff-*.md 2>/dev/null || true'
}

upgrade_report_unrevivable() {
  local c="$1" u="$2" stamp="$3" json="$4"
  local handoffs argv_tmp cwd_file cwd
  handoffs="$(upgrade_tmp_handoffs "$c" "$u")"
  export UPGRADE_TMP_HANDOFFS="$handoffs"
  argv_tmp="$(printf '%s' "$json" | python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" argv-tmp)"
  export UPGRADE_TMP_ARGV="$argv_tmp"
  cwd_file="$(mktemp)"
  while read -r cwd; do
    [ -z "$cwd" ] && continue
    if upgrade_cwd_exists "$c" "$u" "$cwd"; then echo "$cwd	1"; else echo "$cwd	0"; fi
  done >"$cwd_file" < <(printf '%s' "$json" | python3 -c 'import json,sys
for a in json.load(sys.stdin).get("agents",[]):
    cwd=a.get("cwd") or ""
    if cwd: print(cwd)')
  export UPGRADE_CWD_OK_JSON="$(python3 -c 'import json,sys
out={}
for line in open(sys.argv[1]):
    line=line.strip()
    if not line: continue
    cwd,ok=line.split("\t",1)
    out[cwd]=ok=="1"
print(json.dumps(out))' "$cwd_file")"
  rm -f "$cwd_file"
  printf '%s' "$json" | python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" issues "$c" "$stamp" "$u"
}

upgrade_tmp_path_exists() {
  local c="$1" u="$2" p="$3"
  _upgrade_docker exec -u "$u" -e HOME=/config "$c" test -f "$p" 2>/dev/null
}

# upgrade_copy_tmp_files <container> <user> <volume> <stamp> <snapshot-json> [<handoffs>]
# With a 6th argument, <handoffs> is the snapshot's handoff list instead of a
# fresh live listing, so a handoff that vanished since the snapshot fails.
upgrade_copy_tmp_files() {
  local c="$1" u="$2" vol="$3" stamp="$4" json="$5"
  local dest_root paths handoffs argv_tmp p rel dest_file err
  if [ "$#" -ge 6 ]; then
    handoffs="$6"
  else
    handoffs="$(upgrade_tmp_handoffs "$c" "$u")"
  fi
  argv_tmp="$(printf '%s' "$json" | python3 "$UPGRADE_LIB_DIR/upgrade_snapshot.py" argv-tmp)"
  paths="$(printf '%s\n%s' "$handoffs" "$argv_tmp" | grep -v '^$' | sort -u)"
  if [ -z "$vol" ]; then
    if [ -n "$paths" ]; then
      echo "missing volume path for preupgrade /tmp copy" >&2
      return 1
    fi
    return 0
  fi
  case "$vol" in
    /*) ;;
    *) echo "preupgrade /tmp copy needs an absolute volume path" >&2; return 1 ;;
  esac
  dest_root="$vol/.dev-server/preupgrade-$stamp/tmp"
  _upgrade_sudo mkdir -p "$dest_root"
  _upgrade_sudo chown "${UPGRADE_DEV_UID:-1000}:${UPGRADE_DEV_GID:-1000}" "$dest_root" 2>/dev/null || true
  while read -r p; do
    [ -n "$p" ] || continue
    rel="${p#/tmp/}"
    dest_file="$dest_root/$rel"
    if ! printf '%s\n' "$handoffs" | grep -qxF -- "$p" \
      && ! upgrade_tmp_path_exists "$c" "$u" "$p"; then
      echo "skipped missing /tmp path $p"
      continue
    fi
    _upgrade_sudo mkdir -p "$(dirname "$dest_file")"
    if ! err="$(_upgrade_docker cp "$c:$p" "$dest_file" 2>&1)"; then
      echo "failed to copy $p into preupgrade backup${err:+: $err}" >&2
      return 1
    fi
    if ! _upgrade_sudo test -f "$dest_file" 2>/dev/null; then
      echo "failed to copy $p into preupgrade backup" >&2
      return 1
    fi
    _upgrade_sudo chown "${UPGRADE_DEV_UID:-1000}:${UPGRADE_DEV_GID:-1000}" "$dest_file" 2>/dev/null || true
  done <<<"$paths"
}

# Copies each /tmp path the unrevivable report names (old -> new) inside the
# container, so the report names exactly what was written. deploy.sh uses it:
# it has neither host root nor a reason to resolve the volume's host path.
# An argv reference (kind tmp_argv) can name a file that no longer exists: it
# is skipped with a log line. A handoff, or an argv file that exists, whose
# copy fails still fails the call.
upgrade_copy_issue_files() {
  local c="$1" u="$2" owner="$3" issues="$4" rows kind old new err
  rows="$(printf '%s' "$issues" | python3 -c 'import json,sys
for i in json.load(sys.stdin):
  if i.get("old") and i.get("new"): print((i.get("kind") or "")+"\t"+i["old"]+"\t"+i["new"])')" || return 1
  while IFS=$'\t' read -r kind old new; do
    [ -n "$old" ] || continue
    _upgrade_docker exec -u "$u" "$c" mkdir -p "${new%/*}" || return 1
    if ! err="$(_upgrade_docker exec -u 0 "$c" cp -a -- "$old" "$new" 2>&1)"; then
      if [ "$kind" = tmp_argv ] && ! _upgrade_docker exec -u 0 "$c" test -e "$old" 2>/dev/null; then
        echo "skipped missing /tmp path $old"
        continue
      fi
      [ -z "$err" ] || printf '%s\n' "$err" >&2
      return 1
    fi
    _upgrade_docker exec -u 0 "$c" chown -R "$owner" "$new" || return 1
  done <<<"$rows"
}

upgrade_hc_outlive_flag() {
  local c="$1" u="$2"
  if upgrade_upgrade_hold_lost; then
    echo 0
    return 0
  fi
  if [ -n "${UPGRADE_HC_OUTLIVE_FLAG:-}" ]; then
    echo "$UPGRADE_HC_OUTLIVE_FLAG"
    return 0
  fi
  if _upgrade_docker exec -u "$u" -e HOME=/config "$c" hc run --help 2>&1 | grep -q outlive-parent; then
    echo 1
  else
    echo 0
  fi
}

# Waits for the recreated container's boot: PID 1 is sshd, then the hc core
# answers as the dev user. Used by upgrade-instance.sh and deploy.sh.
upgrade_wait_boot() {
  local c="$1" u="$2" i args
  for i in $(seq 1 90); do
    args="$(_upgrade_docker exec "$c" ps -o args= -p 1 2>/dev/null || true)"
    case "$args" in *sshd*) break ;; esac
    sleep 5
  done
  for i in $(seq 1 30); do
    upgrade_hc_core_running "$c" "$u" && return 0
    sleep 2
  done
  return 1
}

# Reads the Settings API status file into UPGRADE_HC_REFRESH_STATE,
# UPGRADE_HC_REFRESH_REASON and UPGRADE_HC_REFRESH_PROBLEM.
upgrade_hc_refresh_status() {
  local c="$1" raw state reason problem
  UPGRADE_HC_REFRESH_STATE="unavailable"
  UPGRADE_HC_REFRESH_REASON="settings API status file unavailable"
  UPGRADE_HC_REFRESH_PROBLEM=""
  raw="$(_upgrade_docker exec "$c" cat /run/dev-server/settings-api-status.json 2>/dev/null)" || return 1
  [ -n "$raw" ] || return 1
  state="$(printf '%s' "$raw" | jq -er '.hcRefresh.state // empty' 2>/dev/null)" || state=""
  if [ -z "$state" ]; then
    UPGRADE_HC_REFRESH_REASON="settings API status file invalid"
    return 1
  fi
  reason="$(printf '%s' "$raw" | jq -r '.hcRefresh.reason // empty' 2>/dev/null || true)"
  problem="$(printf '%s' "$raw" | jq -r 'if .ok == false then (.problem // "settings API not ok") else "" end' 2>/dev/null || true)"
  [ -n "$problem" ] && [ -z "$reason" ] && reason="$problem"
  UPGRADE_HC_REFRESH_STATE="$state"
  UPGRADE_HC_REFRESH_REASON="$reason"
  UPGRADE_HC_REFRESH_PROBLEM="$problem"
  return 0
}

# True when the last upgrade_hc_refresh_status read says the refresh applied.
upgrade_hc_refresh_is_applied() {
  [ "${UPGRADE_HC_REFRESH_STATE:-}" = applied ] && [ -z "${UPGRADE_HC_REFRESH_PROBLEM:-}" ]
}

# Waits with a bound until the Settings API reports the hc refresh applied.
# Logs the state and reason when the bound passes and returns non-zero.
upgrade_wait_hc_refresh() {
  local c="$1" max="${UPGRADE_REFRESH_WAIT_SEC:-90}" waited=0
  case "$max" in ''|*[!0-9]*) max=90 ;; esac
  while :; do
    if upgrade_hc_refresh_status "$c" && upgrade_hc_refresh_is_applied; then
      return 0
    fi
    if [ "$waited" -ge "$max" ]; then
      upgrade_log "$c" "hc refresh not applied after ${max}s: state=${UPGRADE_HC_REFRESH_STATE:-unavailable} reason=${UPGRADE_HC_REFRESH_REASON:-none}"
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

# UPGRADE_SKIP_RUNTIME_LIMITS=1 skips both sudo calls, for a throwaway
# container (scripts/test-upgrade-docker.sh); the skip is printed every time.
upgrade_apply_runtime_limits() {
  local c="$1"
  if [ "${UPGRADE_SKIP_RUNTIME_LIMITS:-0}" = 1 ]; then
    upgrade_log "$c" "runtime limits skipped: UPGRADE_SKIP_RUNTIME_LIMITS=1"
    return 0
  fi
  _upgrade_docker update --cpus 20 "$c" >/dev/null 2>&1 || true
  local id
  id="$(_upgrade_docker inspect -f '{{.Id}}' "$c" 2>/dev/null || true)"
  [ -n "$id" ] || return 0
  _upgrade_sudo systemctl set-property --runtime "docker-$id.scope" MemoryHigh=8G 2>/dev/null || true
}

upgrade_list_instances() {
  local names="" base f n line img
  while read -r n img; do
    case "$img" in dev-server:*) names="$(printf '%s\n%s' "$names" "$n")" ;; esac
  done < <(_upgrade_sudo docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null || true)
  base="${UPGRADE_INSTANCES_BASE:-/opt/dev-servers}"
  if [ -d "$base" ]; then
    for f in "$base"/*-compose.yml; do
      [ -f "$f" ] || continue
      n="$(basename "$f" -compose.yml)"
      names="$(printf '%s\n%s' "$names" "$n")"
    done
    for f in "$base"/.env.*; do
      [ -f "$f" ] || continue
      n="$(basename "$f")"
      case "$n" in
        .env.example) continue ;;
      esac
      # Read only the CONTAINER_NAME value; never source the file or print
      # other lines.
      n=""
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          CONTAINER_NAME=*)
            n="${line#CONTAINER_NAME=}"
            break
            ;;
        esac
      done < "$f"
      if [ -n "$n" ]; then
        n="${n%$'\r'}"
        n="${n#"${n%%[![:space:]]*}"}"
        n="${n%"${n##*[![:space:]]}"}"
        case "$n" in
          \"*\") n="${n#\"}"; n="${n%\"}" ;;
          \'*\') n="${n#\'}"; n="${n%\'}" ;;
        esac
        n="${n#"${n%%[![:space:]]*}"}"
        n="${n%"${n##*[![:space:]]}"}"
      fi
      if [ -z "$n" ]; then
        n="$(basename "$f")"
        n="${n#.env.}"
        case "$n" in
          *-*) n="${n%-*}" ;;
        esac
      fi
      [ -n "$n" ] || continue
      names="$(printf '%s\n%s' "$names" "$n")"
    done
  fi
  printf '%s\n' "$names" | sed '/^$/d' | sort -u
}

# upgrade_git_worktree_map <container> <user> <json-with-agents>
# Prints {cwd: main checkout} for every agent cwd that is inside a git repo.
upgrade_git_worktree_map() {
  local c="$1" u="$2" json="$3" cwd main
  local -a pairs=()
  while IFS= read -r cwd; do
    main="$(_upgrade_docker exec -u "$u" -e HOME=/config "$c" \
      git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || continue
    [ -n "$main" ] || continue
    pairs+=("$cwd" "${main%/.git}")
  done < <(printf '%s' "$json" | python3 -c 'import json,sys
for cwd in dict.fromkeys(a.get("cwd") or "" for a in json.load(sys.stdin).get("agents",[])):
    if cwd: print(cwd)')
  python3 -c 'import json,sys; a=sys.argv[1:]; print(json.dumps(dict(zip(a[::2],a[1::2]))))' "${pairs[@]}"
}

# _upgrade_refresh_live_strict <container> <user> <live-file> <caller> <error-var>
# Refreshes the live list strictly, leaving out a terminal that ended between
# hc ls and its hc get. On failure returns 1 with hc's failure in
# <error-var>, after logging it on stderr as <caller>'s; returns 2 without
# logging when the core is down (liveness unknown).
_upgrade_refresh_live_strict() {
  local c="$1" u="$2" live="$3" caller="$4"
  local -n _refresh_error="$5"
  local err_file refresh_rc=0
  _refresh_error=""
  err_file="$(mktemp)"
  if ! upgrade_write_live_gets "$c" "$u" "$live" strict-skip-ended 2>"$err_file"; then
    _refresh_error="$(tr '\n' ' ' <"$err_file" | sed 's/[[:space:]]*$//')"
    refresh_rc=2
    if upgrade_hc_core_running "$c" "$u"; then
      refresh_rc=1
      upgrade_log "$c" "$caller live-list refresh failed: $_refresh_error" >&2
    fi
  fi
  rm -f "$err_file"
  return "$refresh_rc"
}

# _upgrade_refresh_live_gets_strict <container> <user> <live-file> <caller> <error-var> [wanted-name]
# Incremental strict live-list refresh: one hc ls --json and hc get only for an
# address new since the last read or holding the wanted name. On failure
# returns 1 with hc's failure in <error-var>, after logging it on stderr as
# <caller>'s; returns 2 without logging when the core is down (liveness
# unknown). Leaves <live-file> unchanged on failure.
_upgrade_refresh_live_gets_strict() {
  local c="$1" u="$2" live="$3" caller="$4"
  local -n _refresh_live_error="$5"
  local wanted="${6:-}"
  local err_file refresh_rc=0
  _refresh_live_error=""
  err_file="$(mktemp)"
  if ! upgrade_refresh_live_gets "$c" "$u" "$live" strict-skip-ended "$wanted" 2>"$err_file"; then
    _refresh_live_error="$(tr '\n' ' ' <"$err_file" | sed 's/[[:space:]]*$//')"
    refresh_rc=2
    if upgrade_hc_core_running "$c" "$u"; then
      refresh_rc=1
      upgrade_log "$c" "$caller live-list refresh failed: $_refresh_live_error" >&2
    fi
  fi
  rm -f "$err_file"
  return "$refresh_rc"
}

# _upgrade_settle_batch <container> <user> <launched-file> <live-file> <subcmd> <errors-file> [incremental]
# An empty batch or a down core returns without waiting and prints nothing.
# A non-empty batch while the core is up waits one settle window, checks the
# core again, refreshes the live list strictly, and runs <subcmd> over the rows
# that are no longer live: settle-dead-rows prints their snapshot rows and
# settle-not-live-errors writes not_live revive errors into <errors-file>.
# With incremental set, the strict refresh is incremental (one hc ls --json
# and hc get only for an address new since the last read or the wanted name).
# When the strict refresh fails, a core
# that is down still records no revive error (liveness unknown); a core that is
# up is reported on stderr and records a live_refresh revive error for every
# launched row into <errors-file>, and no dead rows are printed so no
# snapshot-form fallback launches from a batch whose liveness is unknown.
_upgrade_settle_batch() {
  local c="$1" u="$2" launched="$3" live="$4" subcmd="$5" errors="$6"
  local incremental="${7:-0}" err refresh_rc=0
  [ -s "$launched" ] || return 0
  upgrade_hc_core_running "$c" "$u" || return 0
  sleep "${UPGRADE_HC_SETTLE_SEC:-3}"
  upgrade_hc_core_running "$c" "$u" || return 0
  if [ "$incremental" = 1 ]; then
    _upgrade_refresh_live_gets_strict "$c" "$u" "$live" settle err || refresh_rc=$?
  else
    _upgrade_refresh_live_strict "$c" "$u" "$live" settle err || refresh_rc=$?
  fi
  [ "$refresh_rc" -ne 2 ] || return 0
  if [ "$refresh_rc" -ne 0 ]; then
    UPGRADE_REVIVE_ERRORS="$errors" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" \
      live-refresh-errors "$launched" "$err"
    return 1
  fi
  UPGRADE_REVIVE_ERRORS="$errors" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" "$subcmd" "$launched" "$live"
}

# _upgrade_launch_hc_row <container> <user> <snapshot-file> <outlive> <row> <subcmd> <launched-file> <errors-file> [args...]
# Builds the launch argv through upgrade_revive.py <subcmd>, which prints each
# argument NUL-terminated so an argument may hold newlines, checks the core
# gate, runs it in the container, and records run-error on failure or
# launched-record on success into <launched-file>. A launched-record with no
# parseable address records a no_address revive error into <errors-file>.
# Returns UPGRADE_LAUNCH_OK after a successful launch,
# UPGRADE_LAUNCH_FAILED after a failed hc run, a launch with no parseable
# address, or a non-zero argv builder (after logging the reason and recording
# the same builder_error revive error into <errors-file>),
# UPGRADE_LAUNCH_BUILDER_NO_ARGV when the builder produced no argv
# (after recording a no_argv revive error into <errors-file>),
# UPGRADE_LAUNCH_CORE_DOWN when the core is down, and UPGRADE_LAUNCH_NO_FALLBACK
# when fallback-cmd reports the row has no snapshot-form fallback.
_upgrade_launch_hc_row() {
  local c="$1" u="$2" snap_file="$3" outlive="$4" row="$5" subcmd="$6"
  local launched="$7" errors="$8"
  shift 8
  local -a run_argv=()
  local run_rc=0 run_out argv_file builder_rc=0 builder_err_file builder_err builder_reason
  _UPGRADE_ADOPTED_ADDR=""
  argv_file="$(mktemp)"
  builder_err_file="$(mktemp)"
  printf '%s' "$row" | UPGRADE_SNAPSHOT_FILE="$snap_file" \
    UPGRADE_HC_OUTLIVE="$outlive" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" "$subcmd" "$@" \
    >"$argv_file" 2>"$builder_err_file" || builder_rc=$?
  mapfile -d '' -t run_argv <"$argv_file"
  builder_err="$(cat "$builder_err_file")"
  rm -f "$argv_file" "$builder_err_file"
  if [ "$builder_rc" -eq "$UPGRADE_LAUNCH_NO_FALLBACK" ]; then
    return "$UPGRADE_LAUNCH_NO_FALLBACK"
  fi
  if [ "$builder_rc" -ne 0 ]; then
    builder_reason="$(printf '%s' "$row" | UPGRADE_BUILDER_SUBCMD="$subcmd" UPGRADE_BUILDER_RC="$builder_rc" \
      UPGRADE_BUILDER_STDERR="$builder_err" UPGRADE_REVIVE_ERRORS="$errors" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" builder-error)"
    upgrade_log "$c" "$builder_reason" >&2
    return "$UPGRADE_LAUNCH_FAILED"
  fi
  if [ "${#run_argv[@]}" -eq 0 ]; then
    printf '%s' "$row" | UPGRADE_REVIVE_ERRORS="$errors" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" no-argv-error
    return "$UPGRADE_LAUNCH_BUILDER_NO_ARGV"
  fi
  upgrade_hc_core_running "$c" "$u" || return "$UPGRADE_LAUNCH_CORE_DOWN"
  upgrade_upgrade_hold_renew || return "$UPGRADE_LAUNCH_HOLD_LOST"
  run_out="$(_upgrade_docker exec -u "$u" -e HOME=/config "$c" "${run_argv[@]}" 2>&1)" || run_rc=$?
  if [ "$run_rc" -ne 0 ]; then
    if [[ "$run_out" == *name_taken* ]] && [ -n "${UPGRADE_REVIVE_LIVE_FILE:-}" ] \
      && upgrade_hc_core_running "$c" "$u"; then
      local row_name holder_out holder_rc=0
      row_name="$(printf '%s' "$row" | python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" row-name 2>/dev/null)" || row_name=""
      if [ -n "$row_name" ]; then
        upgrade_refresh_live_gets "$c" "$u" "$UPGRADE_REVIVE_LIVE_FILE" lenient "$row_name" || true
        holder_out="$(printf '%s' "$row" | \
          UPGRADE_LIVE_GETS_FILE="$UPGRADE_REVIVE_LIVE_FILE" \
          UPGRADE_CLAIMED_FILE="${UPGRADE_REVIVE_CLAIMED_FILE:-/dev/null}" \
          UPGRADE_RESERVED_FILE="${UPGRADE_REVIVE_RESERVED_FILE:-/dev/null}" \
          UPGRADE_LAUNCHED_FILE="${UPGRADE_REVIVE_LAUNCHED_FILE:-/dev/null}" \
          UPGRADE_FALLBACK_LAUNCHED_FILE="${UPGRADE_REVIVE_FALLBACK_LAUNCHED_FILE:-/dev/null}" \
          UPGRADE_HC_OUTPUT="$run_out" UPGRADE_HC_RC="$run_rc" \
          UPGRADE_REVIVE_ERRORS="$errors" \
          python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" name-taken 2>/dev/null)" || holder_rc=$?
        if [ "$holder_rc" -eq 0 ] && _upgrade_restore_matched_labels "$c" "$u" "$holder_out"; then
          _UPGRADE_ADOPTED_ADDR="$_UPGRADE_MATCHED_ADDR"
          if [ -n "$_UPGRADE_ADOPTED_ADDR" ] && [ -n "${UPGRADE_REVIVE_CLAIMED_FILE:-}" ] \
            && [ "$UPGRADE_REVIVE_CLAIMED_FILE" != /dev/null ]; then
            printf '%s\n' "$_UPGRADE_ADOPTED_ADDR" >>"$UPGRADE_REVIVE_CLAIMED_FILE"
          fi
          return "$UPGRADE_LAUNCH_ADOPTED"
        fi
        if [ "$holder_rc" -eq 1 ]; then
          return "$UPGRADE_LAUNCH_FAILED"
        fi
      fi
    fi
    printf '%s' "$row" | UPGRADE_HC_OUTPUT="$run_out" UPGRADE_HC_RC="$run_rc" \
      UPGRADE_REVIVE_ERRORS="$errors" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" run-error
    return "$UPGRADE_LAUNCH_FAILED"
  fi
  if ! printf '%s' "$row" | UPGRADE_HC_OUTPUT="$run_out" UPGRADE_REVIVE_ERRORS="$errors" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" launched-record >>"$launched"; then
    return "$UPGRADE_LAUNCH_FAILED"
  fi
  return "$UPGRADE_LAUNCH_OK"
}

# _upgrade_apply_missing_labels <container> <user> <address> <kv...>
_upgrade_apply_missing_labels() {
  local c="$1" u="$2" addr="$3" kv
  shift 3
  [ -n "$addr" ] || return 0
  if upgrade_hc_core_running "$c" "$u"; then
    for kv in "$@"; do
      [ -n "$kv" ] || continue
      upgrade_upgrade_hold_renew || break
      _upgrade_docker exec -u "$u" -e HOME=/config "$c" hc label "$addr" "$kv" 2>/dev/null || true
    done
  fi
  return 0
}

# _upgrade_decode_matched <output>: the one decoder for the matched/address/k=v
# protocol printed by match-row, missing-labels and name-taken. Sets
# _UPGRADE_MATCHED_ADDR and _UPGRADE_MATCHED_LABELS; returns 1 when unmatched.
_upgrade_decode_matched() {
  local -a lines=()
  _UPGRADE_MATCHED_ADDR=""
  _UPGRADE_MATCHED_LABELS=()
  mapfile -t lines <<<"$1"
  [ "${lines[0]:-}" = matched ] || return 1
  _UPGRADE_MATCHED_ADDR="${lines[1]:-}"
  [ -n "$_UPGRADE_MATCHED_ADDR" ] || return 1
  _UPGRADE_MATCHED_LABELS=("${lines[@]:2}")
  return 0
}

# _upgrade_restore_matched_labels <container> <user> <matched-output>
# Applies the missing snapshot labels printed by match-row/missing-labels/name-taken.
_upgrade_restore_matched_labels() {
  local c="$1" u="$2" out="$3"
  _upgrade_decode_matched "$out" || return 1
  _upgrade_apply_missing_labels "$c" "$u" "$_UPGRADE_MATCHED_ADDR" "${_UPGRADE_MATCHED_LABELS[@]}"
  return 0
}

# _upgrade_revive_matched_labels <container> <user> <row> <live-file>
# If the row assign-labels matched to a live terminal, adds the snapshot
# labels it lacks and returns 0; returns 1 when the row still needs a launch.
_upgrade_revive_matched_labels() {
  local c="$1" u="$2" row="$3" live="$4" out
  out="$(printf '%s' "$row" | UPGRADE_LIVE_GETS_FILE="$live" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" missing-labels)"
  _upgrade_restore_matched_labels "$c" "$u" "$out"
}

# _upgrade_revive_write_reserved <snapshot-file> <out-file>
_upgrade_revive_write_reserved() {
  python3 - "$1" >"$2" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        snap = json.load(f)
except Exception:
    snap = {}
out = {}
for a in snap.get("agents", []) if isinstance(snap, dict) else []:
    if not isinstance(a, dict):
        continue
    la = a.get("live_address")
    if a.get("address") and la:
        out[str(a["address"])] = str(la)
print(json.dumps(out))
PY
}

# _upgrade_revive_prelaunch_adopt <container> <user> <row> <live> <claimed> <reserved> <launched> <fallback> [already-refreshed] [label-kv]
# Refreshes the live list before a launch and adopts a free live terminal that
# is the same session; labels are restored (plus <label-kv> when given). With
# already-refreshed set, the caller refreshed <live> for this row already.
# Returns 0 when adopted; the adopted address is in _UPGRADE_MATCHED_ADDR.
_upgrade_revive_prelaunch_adopt() {
  local c="$1" u="$2" row="$3" live="$4" claimed="$5" reserved="$6" launched="$7" fallback="$8"
  local already_refreshed="${9:-0}" label_kv="${10:-}"
  local want_name match_out match_rc=0
  local -a match_cmd=(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" match-row)
  if [ "$already_refreshed" != 1 ]; then
    want_name="$(printf '%s' "$row" | python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" row-name 2>/dev/null)" || want_name=""
    upgrade_refresh_live_gets "$c" "$u" "$live" lenient "$want_name" || true
  fi
  [ -n "$label_kv" ] && match_cmd+=(--label "$label_kv")
  match_out="$(printf '%s' "$row" | UPGRADE_LIVE_GETS_FILE="$live" \
    UPGRADE_CLAIMED_FILE="$claimed" UPGRADE_RESERVED_FILE="$reserved" \
    UPGRADE_LAUNCHED_FILE="$launched" UPGRADE_FALLBACK_LAUNCHED_FILE="$fallback" \
    "${match_cmd[@]}" 2>/dev/null)" || match_rc=$?
  [ "$match_rc" -eq 0 ] || return 1
  _upgrade_restore_matched_labels "$c" "$u" "$match_out" || return 1
  printf '%s\n' "$_UPGRADE_MATCHED_ADDR" >>"$claimed"
  return 0
}

# _upgrade_repo_space_prelaunch <container> <user> <live-file> <claimed-file> <main> <space>
# Refreshes the live list before a missing repo-space shell launch and adopts a
# free live shell in <main> that is the same session as the unnamed repo-space
# row, restoring its herdr.space label. Returns 0 when adopted, 1 to launch it.
_upgrade_repo_space_prelaunch() {
  local c="$1" u="$2" live="$3" claimed="$4" main="$5" space="$6"
  local row
  row="$(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" repo-space-row "$main")" || return 1
  _upgrade_revive_prelaunch_adopt "$c" "$u" "$row" "$live" "$claimed" /dev/null /dev/null /dev/null 0 \
    "herdr.space=$space"
}

# upgrade_revive_repo_spaces <container> <user> <snapshot-file> <live-file> <claimed-file> [log-fn]
# Revives the repo-space shells from upgrade_revive.py repo-spaces: each
# missing space refreshes the live list, adopts a live same-session shell or
# launches one, honoring the core gate and the hold. <log-fn> receives a launch
# failure line (stderr when empty). UPGRADE_REPO_SPACES_CREATED is the number
# of shells actually launched; an adopted shell is not counted as created.
upgrade_revive_repo_spaces() {
  local c="$1" u="$2" snap="$3" live="$4" claimed="$5" log_fn="${6:-}"
  local main space run_rc run_out outlive=""
  UPGRADE_REPO_SPACES_CREATED=0
  upgrade_write_live_gets "$c" "$u" "$live"
  : >"$claimed"
  [ "$(upgrade_hc_outlive_flag "$c" "$u")" = 1 ] && outlive="--outlive-parent"
  while IFS=$'\t' read -r main space; do
    [ -n "$main" ] || continue
    upgrade_hc_core_running "$c" "$u" || continue
    upgrade_upgrade_hold_renew || break
    if _upgrade_repo_space_prelaunch "$c" "$u" "$live" "$claimed" "$main" "$space"; then
      continue
    fi
    upgrade_upgrade_hold_renew || break
    run_rc=0
    # shellcheck disable=SC2086
    run_out="$(_upgrade_docker exec -u "$u" -e HOME=/config -w "$main" "$c" \
      hc run --bg $outlive --label "herdr.space=$space" --cwd "$main" -- bash 2>&1)" || run_rc=$?
    if [ "$run_rc" -eq 0 ]; then
      UPGRADE_REPO_SPACES_CREATED=$((UPGRADE_REPO_SPACES_CREATED + 1))
    else
      local line="repo space $main: hc run failed: $(UPGRADE_HC_OUTPUT="$run_out" UPGRADE_HC_RC="$run_rc" \
        python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" run-error-text)"
      if [ -n "$log_fn" ]; then "$log_fn" "$line"; else echo "$line" >&2; fi
    fi
  done < <(UPGRADE_LIVE_GETS_FILE="$live" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" repo-spaces <"$snap")
}

# _upgrade_revive_settle_launched <container> <user> <snapshot-file> <outlive> <errors-file> <live-file> <launched-file> <fallback-launched-file> [incremental]
# Settles <launched-file>, relaunches each dead row once in its snapshot form
# into <fallback-launched-file>, and settles those fallback launches.
_upgrade_revive_settle_launched() {
  local c="$1" u="$2" snap_file="$3" outlive="$4" errors="$5"
  local live="$6" launched="$7" fallback_launched="$8" incremental="${9:-0}"
  local claimed="${UPGRADE_REVIVE_CLAIMED_FILE:-/dev/null}"
  local reserved="${UPGRADE_REVIVE_RESERVED_FILE:-/dev/null}"
  local dead row launch_rc
  dead="$(mktemp)"
  _upgrade_settle_batch "$c" "$u" "$launched" "$live" settle-dead-rows "$errors" "$incremental" >"$dead"
  if [ -s "$dead" ] && ! upgrade_upgrade_hold_lost; then
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      upgrade_upgrade_hold_renew || break
      if _upgrade_revive_prelaunch_adopt "$c" "$u" "$row" "$live" \
        "$claimed" "$reserved" "$launched" "$fallback_launched"; then
        continue
      fi
      launch_rc="$UPGRADE_LAUNCH_OK"
      _upgrade_launch_hc_row "$c" "$u" "$snap_file" "$outlive" "$row" \
        fallback-cmd "$fallback_launched" "$errors" || launch_rc=$?
      if [ -n "${_UPGRADE_ADOPTED_ADDR:-}" ]; then
        _UPGRADE_ADOPTED_ADDR=""
      elif [ "$launch_rc" -eq "$UPGRADE_LAUNCH_NO_FALLBACK" ]; then
        printf '%s' "$row" | UPGRADE_REVIVE_ERRORS="$errors" \
          python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" not-live-error
      fi
    done <"$dead"
  fi
  _upgrade_settle_batch "$c" "$u" "$fallback_launched" "$live" settle-not-live-errors "$errors" "$incremental" >/dev/null
  rm -f "$dead"
}

# _upgrade_revive_phase_setup <container> <user> <outlive-var> <live-var> <launched-var> <fallback-var>
# Sets up one revive phase: outlive flag and temp files. Each phase reads its
# own initial live list.
_upgrade_revive_phase_setup() {
  local c="$1" u="$2"
  local -n _outlive="$3" _live="$4" _launched="$5" _fallback="$6"
  _outlive="$(upgrade_hc_outlive_flag "$c" "$u")"
  _live="$(mktemp)"
  _launched="$(mktemp)"
  _fallback="$(mktemp)"
}

# _upgrade_revive_phase_teardown <container> <user> <snapshot-file> <outlive> <errors-file> <live-file> <launched-file> <fallback-launched-file> [--incremental] [extra-file...]
# Settles the phase's launched batch and removes its temp files.
_upgrade_revive_phase_teardown() {
  local c="$1" u="$2" snap_file="$3" outlive="$4" errors="$5"
  local live="$6" launched="$7" fallback_launched="$8"
  local incremental=0
  shift 8
  if [ "${1:-}" = --incremental ]; then
    incremental=1
    shift
  fi
  _upgrade_revive_settle_launched "$c" "$u" "$snap_file" "$outlive" "$errors" \
    "$live" "$launched" "$fallback_launched" "$incremental"
  rm -f "$live" "$launched" "$fallback_launched" "$@"
}

# _upgrade_revive_row_ready <container> <user> <row> <live-file>
# True when the row needs a launch: not matched to a live terminal and the core
# is up. A matched row gets its missing labels first.
_upgrade_revive_row_ready() {
  _upgrade_revive_matched_labels "$1" "$2" "$3" "$4" && return 1
  upgrade_hc_core_running "$1" "$2"
}

# _upgrade_revive_launch_phase_row <container> <user> <snapshot-file> <outlive> <row> <launched-file> <errors-file>
# Launches one hc-cmd row of a revive phase into <launched-file>.
_upgrade_revive_launch_phase_row() {
  _upgrade_launch_hc_row "$1" "$2" "$3" "$4" "$5" hc-cmd "$6" "$7" --nul
}

# upgrade_revive_hc_agents <container> <user> <snapshot-file> <errors-file> <repo-space|rest>
# Revives the snapshot rows of one generic phase (upgrade_revive.py revive-rows; reads UPGRADE_GIT_MAP).
# A row that assign-labels matched to a live terminal (live_address) only gets the
# row's labels that terminal does not carry; any other row is launched. A failed
# hc run appends {"address","error","kind"} to <errors-file> for the N/N report.
# After a batch
# that launched rows, waits UPGRADE_HC_SETTLE_SEC (default 3) and checks each
# returned address against the live list when the core is up. A row that is not
# live and whose launched argv differs from its snapshot argv is relaunched once
# in the snapshot form with the same labels, then settled again. Any other dead
# row, or a fallback that is not live either, takes the error shape with kind
# not_live and reason "exited right after relaunch". A settle batch whose strict
# live-list refresh fails with the core still up records a live_refresh revive
# error naming the failure for each launched row and launches no fallback. An
# hc run that exits 0 without a parseable address records a no_address revive
# error instead of a launched row. An argv builder failure logs the reason
# python built (subcommand, exit code, stderr) and records the same reason as a
# builder_error revive error, launching no row. Wait once per batch.
upgrade_revive_hc_agents() {
  local c="$1" u="$2" snap_file="$3" errors="$4" phase="$5"
  local row outlive live launched fallback_launched reserved claimed
  if upgrade_upgrade_hold_lost; then return 0; fi
  _upgrade_revive_phase_setup "$c" "$u" outlive live launched fallback_launched
  reserved="$(mktemp)"
  claimed="$(mktemp)"
  _upgrade_revive_write_reserved "$snap_file" "$reserved"
  local -x UPGRADE_REVIVE_LIVE_FILE="$live" \
    UPGRADE_REVIVE_CLAIMED_FILE="$claimed" \
    UPGRADE_REVIVE_RESERVED_FILE="$reserved" \
    UPGRADE_REVIVE_LAUNCHED_FILE="$launched" \
    UPGRADE_REVIVE_FALLBACK_LAUNCHED_FILE="$fallback_launched"
  upgrade_write_live_gets "$c" "$u" "$live"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if ! upgrade_upgrade_hold_renew; then break; fi
    if _upgrade_revive_row_ready "$c" "$u" "$row" "$live"; then
      if _upgrade_revive_prelaunch_adopt "$c" "$u" "$row" "$live" \
        "$claimed" "$reserved" "$launched" "$fallback_launched"; then
        continue
      fi
      _UPGRADE_ADOPTED_ADDR=""
      _upgrade_revive_launch_phase_row "$c" "$u" "$snap_file" "$outlive" \
        "$row" "$launched" "$errors" || true
      _UPGRADE_ADOPTED_ADDR=""
    fi
  done < <(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" revive-rows "$phase" <"$snap_file")
  _upgrade_revive_phase_teardown "$c" "$u" "$snap_file" "$outlive" "$errors" \
    "$live" "$launched" "$fallback_launched" "$reserved" "$claimed"
}

# upgrade_revive_attach_agents <container> <user> <snapshot-file> <errors-file>
# Revives the snapshot's hc attach rows after repo-space and rest (including
# their fallbacks): one matching and attach graph is computed for the phase,
# each attach row's target address is rewritten from that plan to the target's
# live address, and a row whose target was not revived is not launched and
# records a missing_target revive error naming the target. After a launch the
# live list is refreshed incrementally and strictly (one hc ls --json, hc get
# only for a new address or the next row's wanted name) and the plan synced
# before the next row; that row's adoption check reuses the refreshed list.
# When that refresh fails the plan is not synced and the next row retries: a row
# whose target already has a live address still launches, and a row whose target
# launched since the last good list records a live_refresh revive error instead.
# When the initial list fails, no row launches and each row that could have
# launched records that error. A row with an unknown option, or whose target
# matches no snapshot row, keeps its own reason.
# While the core is down no row is reported. A plan that
# cannot be built stops the phase and returns 1. Launched rows settle as one
# batch at the end of the phase. An attach row's launched and snapshot argv are
# the same, so a dead one has no fallback: it launches once and records a
# not_live revive error.
upgrade_revive_attach_agents() {
  local c="$1" u="$2" snap_file="$3" errors="$4"
  local row outlive live launched fallback_launched attach_plan resolved live_dirty=0 live_ok=0
  local reserved claimed refresh_err row_name live_refreshed=0
  local -a rewrite_args=()
  if upgrade_upgrade_hold_lost; then return 0; fi
  if [ "$(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" has-attach <"$snap_file")" != yes ]; then
    return 0
  fi
  _upgrade_revive_phase_setup "$c" "$u" outlive live launched fallback_launched
  reserved="$(mktemp)"
  claimed="$(mktemp)"
  _upgrade_revive_write_reserved "$snap_file" "$reserved"
  local -x UPGRADE_REVIVE_LIVE_FILE="$live" \
    UPGRADE_REVIVE_CLAIMED_FILE="$claimed" \
    UPGRADE_REVIVE_RESERVED_FILE="$reserved" \
    UPGRADE_REVIVE_LAUNCHED_FILE="$launched" \
    UPGRADE_REVIVE_FALLBACK_LAUNCHED_FILE="$fallback_launched"
  if _upgrade_refresh_live_gets_strict "$c" "$u" "$live" attach refresh_err; then
    live_ok=1
  else
    rewrite_args=(--no-live-list)
  fi
  # One matching and attach graph for the whole attach phase.
  attach_plan="$(mktemp)"
  if ! UPGRADE_LIVE_GETS_FILE="$live" python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" attach-plan \
    <"$snap_file" >"$attach_plan" || [ ! -s "$attach_plan" ]; then
    upgrade_log "$c" "attach phase stopped: attach plan failed"
    rm -f "$live" "$launched" "$fallback_launched" "$reserved" "$claimed" "$attach_plan"
    return 1
  fi
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if ! upgrade_upgrade_hold_renew; then break; fi
    live_refreshed=0
    if [ "$live_dirty" = 1 ]; then
      row_name="$(printf '%s' "$row" | python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" row-name 2>/dev/null)" || row_name=""
      if _upgrade_refresh_live_gets_strict "$c" "$u" "$live" attach refresh_err "$row_name"; then
        python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" attach-sync "$attach_plan" "$live"
        live_dirty=0
        live_ok=1
        live_refreshed=1
      else
        live_ok=0
      fi
    fi
    _upgrade_revive_row_ready "$c" "$u" "$row" "$live" || continue
    if ! resolved="$(printf '%s' "$row" | UPGRADE_ATTACH_PLAN="$attach_plan" \
      UPGRADE_LIVE_REFRESH_ERROR="$refresh_err" UPGRADE_ATTACH_LAUNCHED="$launched" \
      UPGRADE_REVIVE_ERRORS="$errors" \
      python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" attach-rewrite "${rewrite_args[@]}")"; then
      continue
    fi
    row="$resolved"
    if [ "$live_ok" = 1 ] && _upgrade_revive_prelaunch_adopt "$c" "$u" "$row" "$live" \
      "$claimed" "$reserved" "$launched" "$fallback_launched" "$live_refreshed"; then
      live_dirty=1
      continue
    fi
    _UPGRADE_ADOPTED_ADDR=""
    if _upgrade_revive_launch_phase_row "$c" "$u" "$snap_file" "$outlive" \
      "$row" "$launched" "$errors"; then
      live_dirty=1
    elif [ -n "${_UPGRADE_ADOPTED_ADDR:-}" ]; then
      live_dirty=1
      _UPGRADE_ADOPTED_ADDR=""
    fi
  done < <(UPGRADE_ATTACH_PLAN="$attach_plan" \
    python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" revive-rows attach <"$snap_file")
  _upgrade_revive_phase_teardown "$c" "$u" "$snap_file" "$outlive" "$errors" \
    "$live" "$launched" "$fallback_launched" --incremental "$reserved" "$claimed" "$attach_plan"
}

# upgrade_instance_user <container>: DEVSERVER_USER from the container's env, empty if unknown.
upgrade_instance_user() {
  _upgrade_docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
    | sed -n 's/^DEVSERVER_USER=//p' | head -n 1
}

# upgrade_run_herdr_postcheck <upgraded> <user>
# Reads every instance (the upgraded one always) as its own dev user; the upgraded
# instance's problems exit 41, other instances' problems are warnings with a fix
# command. Each instance's hc terminals go through a file, never the environment.
upgrade_run_herdr_postcheck() {
  local upgraded="$1" u="$2"
  local work inst inst_dir inst_user n=0 out rc
  work="$(mktemp -d)"
  while IFS= read -r inst; do
    [ -n "$inst" ] || continue
    n=$((n + 1))
    inst_dir="$work/$(printf '%04d' "$n")"
    mkdir -p "$inst_dir"
    printf '%s' "$inst" >"$inst_dir/name"
    inst_user="$(upgrade_instance_user "$inst")"
    [ -n "$inst_user" ] || [ "$inst" != "$upgraded" ] || inst_user="$u"
    printf '%s' "$inst_user" >"$inst_dir/user"
    if [ -z "$inst_user" ]; then
      echo "no DEVSERVER_USER in docker inspect; not checked" >"$inst_dir/error"
    elif ! upgrade_write_live_gets "$inst" "$inst_user" "$inst_dir/gets.json" strict 2>/dev/null; then
      echo "hc ls --json failed as user $inst_user; not checked" >"$inst_dir/error"
    else
      upgrade_git_worktree_map "$inst" "$inst_user" \
        "$(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" gets-cwds <"$inst_dir/gets.json")" >"$inst_dir/git_map.json"
    fi
  done < <({ printf '%s\n' "$upgraded"; upgrade_list_instances; } | awk 'NF && !seen[$0]++')
  rc=0
  out="$(python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" herdr-payload "$work" \
    | python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" herdr-check "$upgraded" "$u" 2>&1)" || rc=$?
  rm -rf "$work"
  upgrade_log "$upgraded" "post-check: read $n instance(s)"
  printf '%s' "$out" | python3 "$UPGRADE_LIB_DIR/upgrade_revive.py" print-postcheck
  [ "$rc" -eq 0 ] || return "$UPGRADE_RC_HERDR_LAYOUT"
}
