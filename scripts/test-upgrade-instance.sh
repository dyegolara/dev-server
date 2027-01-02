#!/usr/bin/env bash
# test-upgrade-instance.sh - upgrade snapshot/revive with fake docker/hc/sudo.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
. "$DIR/scripts/lib/hc-fixtures.sh"
FIX="$(mktemp -d /tmp/test-upgrade.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
SETTLE_SEC="${UPGRADE_HC_SETTLE_SEC:-0.01}"
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

for tool in jq python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    skipd "$tool not available"
    echo "PASS=$pass FAIL=$fail SKIP=$skip"
    exit 0
  fi
done

BIN="$FIX/bin"
mkdir -p "$BIN" "$FIX/fixtures/hc/get" "$FIX/vol" "$FIX/bk" "$FIX/revive-bin"
cat >"$FIX/revive-bin/sleep" <<EOS
#!/bin/sh
printf '%s\n' "\$*" >>"$FIX/fixtures/sleep.log"
if [ -f "$FIX/fixtures/on-each-sleep.sh" ]; then
  bash "$FIX/fixtures/on-each-sleep.sh"
fi
if [ -f "$FIX/fixtures/on-sleep.sh" ]; then
  bash "$FIX/fixtures/on-sleep.sh"
  rm -f "$FIX/fixtures/on-sleep.sh"
fi
exit 0
EOS
chmod +x "$FIX/revive-bin/sleep"
export FIX BIN

cat >"$BIN/sudo" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = chown ]; then
  shift
  own="$1"
  f="$2"
  printf '%s' "$own" >"$f.ownstub"
  chown "$own" "$f" 2>/dev/null || true
  exit 0
fi
if [ "$1" = env ]; then
  # Like sudo's env_reset: the command sees only PATH and what the env line passes.
  shift
  exec env -i PATH="$PATH" "$@"
fi
if [ "$1" = "mkdir" ] || [ "$1" = "sqlite3" ] || [ "$1" = "test" ] || [ "$1" = "tail" ] || [ "$1" = "readlink" ] || [ "$1" = "cat" ] || [ "$1" = "cp" ] || [ "$1" = "systemctl" ] || [ "$1" = "bash" ] || [ "$1" = docker ]; then
  "$@"
else
  exit 1
fi
EOS
chmod +x "$BIN/sudo"

cat >"$BIN/systemctl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIX/fixtures/systemctl.log"
EOS
chmod +x "$BIN/systemctl"

write_hc() {
  write_fake_hc_resume_fixtures "$BIN/hc" "$FIX/fixtures/hc"
}

write_docker() {
  cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
FIX='$FIX'
DIR='$DIR'
echo "\$*" >>"\$FIX/fixtures/docker.log"
EOF
  cat >>"$BIN/docker" <<'EOS'
case "${1:-}" in
  exec)
    shift
    detach=0 uflag= user= container= inner=()
    env_opts=()
    while [ $# -gt 0 ]; do
      case "$1" in
        -u) user="$2"; shift 2 ;;
        -e) env_opts+=("$2"); export "$2"; shift 2 ;;
        -w) shift 2 ;;
        -d) detach=1; shift ;;
        -i) shift ;;
        *) container="$1"; shift; inner=("$@"); break ;;
      esac
    done
    if [ "$detach" -eq 1 ]; then
      [ "$container" = "dev-box" ] || exit 0
      [ -f "$FIX/fixtures/container.env" ] || exit 0
      mapfile -t cenv <"$FIX/fixtures/container.env"
      rew=()
      for a in "${inner[@]}"; do
        a="${a//\/usr\/local\/lib\/dev-server/$DIR/docker}"
        a="${a//\/config\/.kepler-server/$FIX/kepler-server}"
        rew+=("$a")
      done
      mkdir -p "$FIX/container-config"
      (
        cd "$FIX/container-config" || exit 1
        exec env -i "${cenv[@]}" "${env_opts[@]}" "${rew[@]}"
      )
      exit $?
    fi
    [ "$container" = "dev-box" ] || { exit 0; }
    if [ -f "$FIX/fixtures/hc/core_down" ]; then
      export HC_RESUME_CORE_RUNNING=0
    fi
    if [ "${inner[0]:-}" = bash ] && [ "${inner[1]:-}" = -s ]; then
      if [ "${inner[2]:-}" = -- ]; then
        h_action="${inner[3]:-}"; h_file="${inner[4]:-}"
        h_own="${inner[5]:-}"; h_ttl="${inner[6]:-}"
        case "$h_file" in
          /config/.dev-server/*) h_file="$FIX/vol/.dev-server/${h_file#/config/.dev-server/}" ;;
        esac
        exec bash -s -- "$h_action" "$h_file" "$h_own" "$h_ttl"
      fi
      cat >/dev/null
      exit 0
    fi
    cmd="${inner[*]}"
    case "${inner[0]}" in
      hc) FIX="$FIX" PATH="$FIX/bin:$PATH" "${inner[@]}"; exit $? ;;
      test)
        d="${inner[2]}"
        if [ -f "$FIX/fixtures/kepler-no-port" ]; then
          case "$d" in */.kepler-server/data/server.port) exit 1 ;; esac
        fi
        if [ -f "$FIX/fixtures/kepler-port-check-fails" ]; then
          case "$d" in */.kepler-server/data/server.port) exit 126 ;; esac
        fi
        [ -f "$FIX/fixtures/missing_cwd" ] && case "$d" in *gone*) exit 1;; esac
        case "$d" in
          /tmp/*) [ -f "$FIX/fixtures/tmp${d#/tmp}" ] || exit 1 ;;
        esac
        exit 0
        ;;
      sh)
        if [ "${inner[1]:-}" = -c ]; then
          script="${inner[2]}"
          case "$script" in
            *'ls /tmp/handoff-'*)
              if [ -f "$FIX/fixtures/tmp_handoffs.txt" ]; then
                cat "$FIX/fixtures/tmp_handoffs.txt"
              elif [ -f "$FIX/fixtures/enable_tmp_handoffs" ]; then
                printf '/tmp/handoff-1.md\n'
              fi
              exit 0
              ;;
            *agent/sessions*)
              if [ -f "$FIX/fixtures/kepler-answer-once" ]; then
                if [ -f "$FIX/fixtures/kepler-answered" ]; then
                  printf '%s' '{"error":"not a list"}'
                else
                  printf 'answered' >"$FIX/fixtures/kepler-answered"
                  if [ -f "$FIX/fixtures/kepler-sessions.json" ]; then
                    cat "$FIX/fixtures/kepler-sessions.json"
                  else
                    printf '[]'
                  fi
                fi
              elif [ -f "$FIX/fixtures/kepler-sessions.json" ]; then
                cat "$FIX/fixtures/kepler-sessions.json"
              else
                printf '[]'
              fi
              exit 0
              ;;
            *curl*) exit 0 ;;
          esac
        fi
        exit 0
        ;;
      bash) FIX="$FIX" PATH="$FIX/bin:$PATH" "${inner[@]}"; exit $? ;;
      ps) echo "sshd -D" ;;
      cat)
        path="${inner[1]:-}"
        case "$path" in
          /run/dev-server/settings-api-status.json)
            if [ -f "$FIX/fixtures/settings-api-status.json" ]; then
              cat "$FIX/fixtures/settings-api-status.json"
            else
              exit 1
            fi
            ;;
          *) cat "$path" 2>/dev/null || true ;;
        esac
        ;;
      pgrep)
        [ -f "$FIX/fixtures/kepler-process-check-fails" ] && exit 2
        [ -f "$FIX/fixtures/kepler-running" ] && exit 0
        exit 1
        ;;
      sqlite3)
        if [ -x "$BIN/sqlite3" ] && [[ ":$PATH:" == *":$BIN:"* ]]; then
          FIX="$FIX" PATH="$BIN:$PATH" "${inner[@]}"
        elif command -v sqlite3 >/dev/null 2>&1; then
          "${inner[@]}"
        else
          exit 127
        fi
        ;;
      readlink) echo /config/wt ;;
      git) FIX="$FIX" PATH="$FIX/bin:$PATH" git "${inner[@]:1}" ;;
      *) exit 0 ;;
    esac
    exit 0
    ;;
  top)
    shift; shift
    if [ -f "$FIX/fixtures/docker_top_fails" ]; then echo "docker top failed" >&2; exit 1; fi
    if [ -f "$FIX/fixtures/docker-top.txt" ]; then cat "$FIX/fixtures/docker-top.txt"; else printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1'; fi
    exit 0
    ;;
  info) echo "$FIX/vol"; exit 0 ;;
  system) exit 0 ;;
  image)
    if [ "${2:-}" = "inspect" ] && [ "${3:-}" = "-f" ] && [ "${4:-}" = '{{.Id}}' ]; then
      ref="${5:-}"
      if [ -f "$FIX/img/fail-inspect" ] && [ "$(cat "$FIX/img/fail-inspect")" = "$ref" ]; then
        echo "Error response from daemon: inspect failed for $ref" >&2
        exit 1
      fi
      if [ -f "$FIX/img/tags/$ref" ]; then cat "$FIX/img/tags/$ref"; exit 0; fi
      echo "Error: No such image: $ref" >&2
      exit 1
    fi
    exit 0
    ;;
  images)
    if [ "${2:-}" = "-q" ] && [ -n "${3:-}" ] && [ -f "$FIX/img/tags/$3" ]; then
      cat "$FIX/img/tags/$3"
    elif printf '%s\n' "$@" | grep -qxF -- '--format'; then
      for f in "$FIX"/img/tags/*; do
        [ -f "$f" ] || continue
        id="$(cat "$f")"
        if ! printf '%s\n' "$@" | grep -qxF -- '--no-trunc'; then
          id="${id#sha256:}"; id="${id:0:12}"
        fi
        printf '%s %s\n' "${f##*/}" "$id"
      done
    fi
    exit 0
    ;;
  tag)
    src="${2:-}"; dst="${3:-}"
    if [ -f "$FIX/img/fail-tag" ] && [ "$(cat "$FIX/img/fail-tag")" = "$dst" ]; then
      echo "simulated tag failure for $dst" >&2
      exit 1
    fi
    if [ -f "$FIX/img/tags/$src" ]; then id="$(cat "$FIX/img/tags/$src")"; else id="$src"; fi
    if [ -f "$FIX/img/wrong-tag" ] && [ "$(cat "$FIX/img/wrong-tag")" = "$dst" ]; then id="sha256:wrong"; fi
    mkdir -p "$FIX/img/tags"
    printf '%s' "$id" >"$FIX/img/tags/$dst"
    exit 0
    ;;
  rmi)
    ref="${2:-}"
    if [ -f "$FIX/img/fail-rmi" ] && [ "$(cat "$FIX/img/fail-rmi")" = "$ref" ]; then
      echo "simulated rmi failure for $ref" >&2
      exit 1
    fi
    [ -f "$FIX/img/tags/$ref" ] && rm -f "$FIX/img/tags/$ref"
    exit 0
    ;;
  build)
    if [ -f "$FIX/fixtures/agent_starts_during_build" ]; then
      jq '.status = {state:"working"}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/fixtures/hc/get/t1.json.tmp" \
        && mv "$FIX/fixtures/hc/get/t1.json.tmp" "$FIX/fixtures/hc/get/t1.json"
    fi
    if [ -f "$FIX/fixtures/handoff_appears_during_build" ]; then
      mkdir -p "$FIX/fixtures/tmp"
      printf 'late' >"$FIX/fixtures/tmp/handoff-late.md"
      printf '/tmp/handoff-late.md\n' >"$FIX/fixtures/tmp_handoffs.txt"
    fi
    if [ -f "$FIX/fixtures/moved_to_cannot_during_build" ]; then
      jq '.cwd = "/gone" | .foreground.cwd = "/gone"' "$FIX/fixtures/hc/get/t1.json" \
        >"$FIX/fixtures/hc/get/t1.json.tmp" && mv "$FIX/fixtures/hc/get/t1.json.tmp" "$FIX/fixtures/hc/get/t1.json"
    fi
    if [ -f "$FIX/fixtures/session_swap_during_build" ]; then
      rm -f "$FIX/fixtures/hc/get/t1.json"
      jq -n '{terminals:[{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
      jq -n '{address:"t2",cwd:"/config/wt",name:"grok",
        labels:{"herdr.space":"sp11111111111111111111111111111111","herdr.tab":"tb22222222"},
        status:{state:"idle"},
        foreground:{name:"grok",cwd:"/config/wt",argv:["grok","--resume","sess-new"],pid:101}}' \
        >"$FIX/fixtures/hc/get/t2.json"
      printf '%s\n' 'PID ARGS' '4100101 grok --resume sess-new' >"$FIX/fixtures/docker-top.txt"
      mkdir -p "$FIX/proc/4100101"
      printf 'Name:\tagent\nPid:\t4100101\nNSpid:\t4100101\t101\n' >"$FIX/proc/4100101/status"
    fi
    if [ -f "$FIX/fixtures/unreadable_during_build" ]; then
      printf '1 t1 listed' >"$FIX/fixtures/hc/get_fail_window"
    fi
    if [ -f "$FIX/fixtures/inspect_fails_during_build" ]; then
      touch "$FIX/fixtures/docker_inspect_fails"
    fi
    if [ -f "$FIX/fixtures/mount_inspect_fails_during_build" ]; then
      touch "$FIX/fixtures/mount_inspect_fails"
    fi
    if [ -f "$FIX/fixtures/reset_sqlite_log_on_build" ]; then
      : >"$FIX/fixtures/sqlite.log"
    fi
    if [ -f "$FIX/fixtures/started_at_future_during_build" ]; then
      printf '%s' '2099-01-01T00:00:00.000000000Z' >"$FIX/fixtures/started_at"
    fi
    if [ -f "$FIX/fixtures/expire_upgrade_hold_during_build" ]; then
      mkdir -p "$FIX/vol/.dev-server"
      printf '%s %s\n' "$(( $(date +%s) - 10 ))" old-owner >"$FIX/vol/.dev-server/hc-upgrade-hold"
    fi
    exit 0
    ;;
  rm)
    if [ -f "$FIX/vol/.dev-server/hc-upgrade-hold" ]; then
      printf '%s %s\n' "$(cat "$FIX/vol/.dev-server/hc-upgrade-hold")" "$(date +%s)" \
        >"$FIX/fixtures/hold-at-remove"
    else
      printf 'missing\n' >"$FIX/fixtures/hold-at-remove"
    fi
    exit 0
    ;;
  run)
    case "$*" in
      *'/etc/dev-server-toolchain') [ -f "$FIX/fixtures/prev-toolchain" ] && cat "$FIX/fixtures/prev-toolchain" ;;
      *'/etc/dev-server-version') [ -f "$FIX/fixtures/prev-version" ] && cat "$FIX/fixtures/prev-version" ;;
    esac
    case "$*" in
      *'--name dev-box'*)
        # Recreating the container drops the old processes and their host /proc.
        rm -rf "$FIX/proc"
        if [ -f "$FIX/fixtures/clear_hc_on_recreate" ]; then
          printf '%s' '{"terminals":[]}' >"$FIX/fixtures/hc/ls.json"
        fi
        ;;
    esac
    exit 0
    ;;
  inspect)
    if [ "${2:-}" = "-f" ] && [ "${3:-}" = '{{.Image}}' ]; then
      [ -f "$FIX/img/container-image" ] && cat "$FIX/img/container-image"
      exit 0
    fi
    if [ "${2:-}" = "-f" ] && [ "${3:-}" = '{{.State.StartedAt}}' ]; then
      if [ -f "$FIX/fixtures/started_at" ]; then cat "$FIX/fixtures/started_at"; else date -u +%Y-%m-%dT%H:%M:%SZ; fi
      exit 0
    fi
    if [ -f "$FIX/fixtures/docker_inspect_fails" ]; then
      echo "docker inspect failed" >&2
      exit 1
    fi
    if [ "${2:-}" = "-f" ]; then
      if [ -f "$FIX/fixtures/mount_inspect_fails" ]; then
        case "${3:-}" in *Mounts*) echo "docker inspect failed" >&2; exit 1 ;; esac
      fi
      if [ -f "$FIX/fixtures/empty_volume_path" ]; then echo ""; exit 0; fi
      case "${3:-}" in
        *Mounts*) echo "${FIX_VOL_PATH:-$FIX/vol}"; exit 0 ;;
      esac
      echo "${FIX_VOL_PATH:-$FIX/vol}"; exit 0
    fi
    echo '{}' >"$FIX/fixtures/inspect.json"
    cat "$FIX/fixtures/inspect.json"
    exit 0
    ;;
  cp)
    shift
  src=""; dest=""
  while [ $# -gt 0 ]; do
    case "$1" in
      dev-box:*) src="${1#dev-box:}"; shift ;;
      *) dest="$1"; shift ;;
    esac
  done
  if [ -f "$FIX/fixtures/docker_cp_fails" ]; then echo "docker cp failed" >&2; exit 1; fi
  fixture_src="$FIX/fixtures/tmp${src#/tmp}"
  if [ -f "$fixture_src" ]; then cp "$fixture_src" "$dest" 2>/dev/null; fi
  exit 0
  ;;
  update) exit 0 ;;
  ps)
    if [ "${2:-}" = --format ] && [ "${3:-}" = '{{.Names}}' ]; then
      printf '%s\n' dev-box other-box
      exit 0
    fi
    if [ "${2:-}" = --format ]; then
      echo "dev-box dev-server:1.16.0"
      echo "other-box dev-server:1.15.0"
      exit 0
    fi
    ;;
esac
exit 0
EOS
  chmod +x "$BIN/docker"
}

write_sqlite3() {
  cat >"$BIN/sqlite3" <<'EOS'
#!/usr/bin/env bash
echo "sqlite3 $*" >>"$FIX/fixtures/sqlite.log"
db=""
for arg in "$@"; do
  case "$arg" in
    ".backup "*) [ -f "$FIX/fixtures/sqlite_backup_fails" ] && exit 1; : >"${arg#.backup }"; exit 0 ;;
    *.db) db="$arg" ;;
  esac
done
case "$db" in
  *bk-model*|*bk-identical*|*-preupgrade-*/app.db)
    if [ -f "$FIX/fixtures/kepler-models-identical" ]; then
      echo "sess1|model-live"
    else
      echo "sess1|model-old"
    fi
    exit 0
    ;;
  *kepler-server/data/app.db)
    echo "sess1|model-live"
    exit 0
    ;;
esac
exit 0
EOS
  chmod +x "$BIN/sqlite3"
}

# Fixture PATH: fake bins first, then only /bin and /usr/bin — never ~/.local/bin
# (a host hc) or other entries from the caller's PATH.
upgrade_test_tool_path() {
  local mode="${1:-}"
  case "$mode" in
    no-sqlite3)
      mkdir -p "$FIX/nosql-bin"
      printf '#!/bin/sh\necho "sqlite3: command not found" >&2\nexit 127\n' >"$FIX/nosql-bin/sqlite3"
      chmod +x "$FIX/nosql-bin/sqlite3"
      printf '%s:%s:/bin:/usr/bin' "$FIX/nosql-bin" "$BIN"
      ;;
    *) printf '%s:/bin:/usr/bin' "$BIN" ;;
  esac
}

write_upgrade_sudobin() {
  mkdir -p "$FIX/sudobin"
  cat >"$FIX/sudobin/docker" <<EOS
#!/usr/bin/env bash
[ "\${FAKE_SUDO:-0}" = 1 ] || { echo "permission denied while trying to connect to the Docker daemon socket" >&2; exit 1; }
exec "$BIN/docker" "\$@"
EOS
  cat >"$FIX/sudobin/sudo" <<EOS
#!/usr/bin/env bash
case "\$1" in
  docker) shift; FAKE_SUDO=1 exec "$FIX/sudobin/docker" "\$@" ;;
  env) shift; exec env "\$@" ;;
esac
exec "$BIN/sudo" "\$@"
EOS
  chmod +x "$FIX/sudobin/docker" "$FIX/sudobin/sudo"
}

write_git() {
  cat >"$BIN/git" <<EOF
#!/usr/bin/env bash
FIX='$FIX'
case "\$1" in
  -C)
    cwd="\$2"; shift 2
    case "\$1" in
      rev-parse)
        # With fixtures/git_worktree, /config/wt is a worktree of the main checkout
        # /config/repo. Nothing else is a repo.
        if [ -f "\$FIX/fixtures/git_worktree" ]; then
          case "\$cwd" in
            /config/wt|/config/repo) echo "/config/repo/.git"; exit 0 ;;
          esac
        fi
        echo "fatal: not a git repository: \$cwd" >&2
        exit 128
        ;;
    esac
    ;;
esac
exit 0
EOF
  chmod +x "$BIN/git"
}

run_revive_sessions() {
  local bk="$1"
  PATH="$FIX/revive-bin:$BIN:$PATH" UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 \
    bash "$DIR/scripts/revive-sessions.sh" dev-box dev "$bk/live-sessions.csv" "$bk"
}

# Fixture container for the detached kepler-server start: container env,
# fake node that records the argv/env it received, and a fake setpriv that
# records the drop to the dev user.
setup_kepler_start() {
  init_fixtures
  rm -rf "$FIX/container-bin" "$FIX/container-config" "$FIX/kepler-server" "$FIX/kepler-env"
  mkdir -p "$FIX/container-bin" "$FIX/container-config" \
    "$FIX/kepler-server/bin" "$FIX/kepler-server/server" "$FIX/kepler-server/data"
  cat >"$FIX/fixtures/container.env" <<EOF
PATH=$FIX/container-bin:/usr/bin:/bin
HOME=/root
KEEP_ME=container-keep
DEVSERVER_USER=dev
DEVSERVER_UID=2100
DEVSERVER_GID=2101
DEVSERVER_HOME=/config
DEVSERVER_CUSTOM_TOKEN=container-custom-secret
DEVSERVER_EXTRA=container-extra-secret
SESSION_ENV_FILE=$FIX/kepler-env
DEV_ENV_HC_REFRESH_POSTGRES_LIB=$DIR/docker/postgres.sh
DEV_ENV_SYNC_HC_REFRESH_LOCK_LIB=$DIR/docker/hc-refresh-lock.sh
DEV_ENV_HC_CORE_SNAPSHOT_LIB=$DIR/docker/hc-core-snapshot.sh
DEV_ENV_SYNC_HC_RESUME_RECORD_LIB=$DIR/docker/hc-resume-record.sh
HC_RESUME_REFRESH_LOCK_LIB=$DIR/docker/hc-refresh-lock.sh
EOF
  cat >"$FIX/container-bin/id" <<'EOS'
#!/usr/bin/env bash
if [ "${1:-}" = -u ]; then echo 0; exit 0; fi
exec /usr/bin/id "$@"
EOS
  cat >"$FIX/container-bin/setpriv" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$FIX/fixtures/setpriv.log"
[ -e "$FIX/kepler-server/data/manual-start.log" ] && echo log-existed >>"$FIX/fixtures/setpriv.log"
while [ \$# -gt 0 ]; do
  case "\$1" in
    --reuid=*|--regid=*|--clear-groups) shift ;;
    *) break ;;
  esac
done
exec "\$@"
EOF
  chmod +x "$FIX/container-bin/id" "$FIX/container-bin/setpriv"
  cat >"$FIX/kepler-server/bin/node" <<EOF
#!/usr/bin/env bash
{
  printf 'argv=%s\n' "\$0 \$*"
  printf 'cwd=%s\n' "\$PWD"
} >"$FIX/fixtures/kepler-start.meta"
/usr/bin/env >"$FIX/fixtures/kepler-start.env"
EOF
  chmod +x "$FIX/kepler-server/bin/node"
  : >"$FIX/kepler-server/server/index.js"
  : >"$FIX/fixtures/setpriv.log"
  rm -f "$FIX/fixtures/kepler-start.meta" "$FIX/fixtures/kepler-start.env" "$FIX/fixtures/kepler-running"
  rm -rf "$FIX/bk-kepler-start"
  mkdir -p "$FIX/bk-kepler-start"
  printf 'id,adapter,state,label\nsess1,grok,running,\n' >"$FIX/bk-kepler-start/live-sessions.csv"
  printf '{"agents":[]}\n' >"$FIX/bk-kepler-start/agents.json"
  printf '%s' '[{"id":"sess1","process":{"pid":1}}]' >"$FIX/fixtures/kepler-sessions.json"
}

write_kepler_session_env() {
  cat >"$FIX/kepler-env" <<'EOS'
DEV_ENV_PROVIDER=file-provider
DEV_ENV_MODEL=file-model
OPENAI_API_KEY=file-openai-key
CLAUDE_CODE_OAUTH_TOKEN=file-oauth-token
DEVSERVER_CUSTOM_TOKEN=file-custom-secret
DEVSERVER_EXTRA=file-extra-secret
HOME=/wrong-file-home
USER=wrong-file-user
PATH=/wrong-file-path
EOS
  chmod 600 "$FIX/kepler-env"
}

# map_pid HOST CONTAINER: the fake host /proc says host pid HOST is pid CONTAINER inside the container.
map_pid() {
  mkdir -p "$FIX/proc/$1"
  printf 'Name:\tagent\nPid:\t%s\nNSpid:\t%s\t%s\n' "$1" "$1" "$2" >"$FIX/proc/$1/status"
}

# proc_stat_line HOST STATE CPU_TICKS START_TICKS: one /proc/HOST/stat line.
proc_stat_line() {
  printf '%s (fixture) %s 1 1 1 1 0 -1 0 0 0 0 %s 0 0 0 20 0 0 0 %s 0\n' \
    "$1" "$2" "$3" "$4"
}

# proc_start_ticks AGE_SECONDS: /proc/HOST/stat start time ticks for a
# process that started AGE_SECONDS ago, floored at 0.
PROC_BTIME=1000000000
proc_start_ticks() {
  local age="$1"
  local ticks=$(( ($(date +%s) - age - PROC_BTIME) * 100 ))
  if [ "$ticks" -lt 0 ]; then ticks=0; fi
  printf '%s' "$ticks"
}

# write_proc_stat HOST CPU_TICKS AGE_SECONDS [STATE]: fake /proc/HOST/stat
# with process STATE (default S), utime CPU_TICKS, a start time AGE_SECONDS
# ago, and the shared /proc/stat btime.
write_proc_stat() {
  local host="$1" cpu="$2" age="$3" state="${4:-S}"
  local ticks
  ticks="$(proc_start_ticks "$age")"
  mkdir -p "$FIX/proc/$host"
  proc_stat_line "$host" "$state" "$cpu" "$ticks" >"$FIX/proc/$host/stat"
  printf 'btime %s\n' "$PROC_BTIME" >"$FIX/proc/stat"
}

# start_proc_stat_growth HOST CPU_TICKS AGE_SECONDS: keep increasing utime in
# /proc/HOST/stat until stop_proc_stat_growth, so two readings see CPU use now.
PROC_GROWTH_PIDS=""
start_proc_stat_growth() {
  write_proc_stat "$1" "$2" "$3"
  local host="$1" cpu="$2" age="$3"
  local ticks
  ticks="$(proc_start_ticks "$age")"
  (
    local stop="$FIX/proc/$host/stat.stop"
    while [ ! -e "$stop" ]; do
      proc_stat_line "$host" S "$cpu" "$ticks" >"$FIX/proc/$host/stat"
      cpu=$((cpu + 1))
      sleep 0.005
    done
  ) &
  PROC_GROWTH_PIDS="$PROC_GROWTH_PIDS $!"
}

stop_proc_stat_growth() {
  local host
  for host in "$@"; do
    mkdir -p "$FIX/proc/$host"
    : >"$FIX/proc/$host/stat.stop"
  done
  local pid
  for pid in $PROC_GROWTH_PIDS; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  PROC_GROWTH_PIDS=""
  for host in "$@"; do
    rm -f "$FIX/proc/$host/stat.stop"
  done
}

init_fixtures() {
  while IFS= read -r v; do unset "$v"; done < <(env | sed -n 's/^\(UPGRADE_[^=]*\)=.*/\1/p')
  export UPGRADE_HC_SETTLE_SEC="$SETTLE_SEC"
  unset HC_RESUME_CORE_RUNNING 2>/dev/null || true
  : >"$FIX/deploy.record" 2>/dev/null || true
  rm -rf "$FIX/proc" "$FIX/bk" "$FIX/vol/.dev-server" "$FIX/vol/.kepler-server" "$FIX/img"
  export UPGRADE_HOST_PROC="$FIX/proc"
  unset DEVSERVER_ACK_UNREVIVABLE 2>/dev/null || true
  write_hc
  write_docker
  write_sqlite3
  write_git
  jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
  jq -n --arg a t1 --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
    '{address:$a,cwd:"/config/wt",name:"claude",labels:{"herdr.space":$sp,"herdr.tab":$tb},
      status:{state:"idle"},
      foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-abc-1"],pid:99}}' \
    >"$FIX/fixtures/hc/get/t1.json"
  jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
  : >"$FIX/fixtures/hc/calls.log"
  rm -rf "$FIX/fixtures/hc/docs"
  rm -f "$FIX/fixtures/hc/connect.log" "$FIX/fixtures/hc/connect_fails" "$FIX/fixtures/hc/connect_raw" \
    "$FIX/fixtures/hc/doc_set_races" "$FIX/fixtures/hc/doc_set_race_value"
  : >"$FIX/fixtures/docker.log"
  : >"$FIX/fixtures/systemctl.log"
  : >"$FIX/fixtures/sleep.log"
  printf '%s\n' '{"ok":true,"savedRevision":0,"publishedRevision":0,"hcRefresh":{"state":"applied","reason":null}}' \
    >"$FIX/fixtures/settings-api-status.json"
  rm -f "$FIX/fixtures/refresh-run-state" "$FIX/fixtures/on-each-sleep.sh"
  rm -f "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/tmp_handoffs.txt" "$FIX/fixtures/hc/block_run" "$FIX/fixtures/hc/name_taken" "$FIX/fixtures/hc/run_fails_in" "$FIX/fixtures/hc/run_exits_in" "$FIX/fixtures/hc/run_no_address_in" "$FIX/fixtures/hc/run_bad_address_in" "$FIX/fixtures/hc/core_down_after_run" "$FIX/fixtures/git_worktree" "$FIX/fixtures/kepler-sessions.json" \
    "$FIX/fixtures/container.env" \
    "$FIX/fixtures/kepler-running" "$FIX/fixtures/kepler-models-identical" "$FIX/fixtures/sqlite.log" \
    "$FIX/fixtures/hc/ls_fails" "$FIX/fixtures/hc/ls_fails_after_run" "$FIX/fixtures/hc/ls_fail_window" "$FIX/fixtures/hc/get_fail" \
    "$FIX/fixtures/hc/get_fails_after_run" "$FIX/fixtures/hc/get_fail_window" \
    "$FIX/fixtures/docker_top_fails" "$FIX/fixtures/docker_cp_fails" \
    "$FIX/fixtures/sqlite_backup_fails" "$FIX/fixtures/empty_volume_path" \
    "$FIX/fixtures/mount_inspect_fails" "$FIX/fixtures/mount_inspect_fails_during_build" \
    "$FIX/fixtures/reset_sqlite_log_on_build" \
    "$FIX/fixtures/docker_inspect_fails" "$FIX/fixtures/hc/core_down" \
    "$FIX/fixtures/hc/run_addr_from_ls" "$FIX/fixtures/hc/labels_as_list" \
    "$FIX/fixtures/hc/flip_status_after_get" "$FIX/fixtures/hc/run_hook" "$FIX/fixtures/hc/run_hook.done" \
    "$FIX/fixtures/kepler-no-port" "$FIX/fixtures/kepler-port-check-fails" "$FIX/fixtures/kepler-process-check-fails" \
    "$FIX/fixtures/kepler-answer-once" "$FIX/fixtures/kepler-answered" \
    "$FIX/fixtures/agent_starts_during_build" "$FIX/fixtures/on-sleep.sh" \
    "$FIX/fixtures/handoff_appears_during_build" \
    "$FIX/fixtures/moved_to_cannot_during_build" "$FIX/fixtures/session_swap_during_build" \
    "$FIX/fixtures/unreadable_during_build" "$FIX/fixtures/inspect_fails_during_build" \
    "$FIX/fixtures/started_at_future_during_build" "$FIX/fixtures/clear_hc_on_recreate" \
    "$FIX/fixtures/missing_cwd" \
    "$FIX/fixtures/prev-toolchain" "$FIX/fixtures/prev-version" \
    "$FIX/fixtures/expire_upgrade_hold_during_build" "$FIX/fixtures/hold-at-remove"
  printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' >"$FIX/fixtures/docker-top.txt"
  printf '%s' '2020-01-01T00:00:00.000000000Z' >"$FIX/fixtures/started_at"
  map_pid 4100099 99
}

run_upgrade() {
  local path="${UPGRADE_TEST_PATH:-$(upgrade_test_tool_path)}"
  # shellcheck disable=SC2086
  env UPGRADE_NO_SUDO=1 UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
    UPGRADE_HC_OUTLIVE_FLAG="${UPGRADE_HC_OUTLIVE_FLAG:-0}" \
    UPGRADE_DEPLOY_CMD="${UPGRADE_DEPLOY_CMD:-}" \
    UPGRADE_HC_RESUME_RECORD_LIB="${UPGRADE_HC_RESUME_RECORD_LIB:-$DIR/docker/hc-resume-record.sh}" \
    HC_RESUME_REFRESH_LOCK_LIB="${HC_RESUME_REFRESH_LOCK_LIB:-$DIR/docker/hc-refresh-lock.sh}" \
    HC_RESUME_CORE_RUNNING="${HC_RESUME_CORE_RUNNING:-1}" \
    REPO="${UPGRADE_TEST_REPO:-$DIR}" PATH="$FIX/revive-bin:$path" \
    UPGRADE_STAMP=teststamp bash "$DIR/scripts/upgrade-instance.sh" "$@"
}

# write_hc_term <address> <cwd> <name> <space> <tab> <argv-json> [pid] [status]: an hc get fixture.
write_hc_term() {
  local addr="$1" cwd="$2" name="$3" sp="$4" tb="$5" argv="$6" pid="${7:-}" status="${8:-idle}"
  if [ "$status" = none ]; then
    jq -n --arg a "$addr" --arg cwd "$cwd" --arg name "$name" \
      --arg sp "$sp" --arg tb "$tb" --argjson argv "$argv" --arg pid "$pid" \
      '{address:$a,cwd:$cwd,name:$name,labels:{"herdr.space":$sp,"herdr.tab":$tb},
        foreground:({name:($argv[0]|split("/")|last),cwd:$cwd,argv:$argv}
          + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}' \
      >"$FIX/fixtures/hc/get/$addr.json"
  else
    jq -n --arg a "$addr" --arg cwd "$cwd" --arg name "$name" \
      --arg sp "$sp" --arg tb "$tb" --argjson argv "$argv" --arg pid "$pid" --arg st "$status" \
      '{address:$a,cwd:$cwd,name:$name,labels:{"herdr.space":$sp,"herdr.tab":$tb},status:{state:$st},
        foreground:({name:($argv[0]|split("/")|last),cwd:$cwd,argv:$argv}
          + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}' \
      >"$FIX/fixtures/hc/get/$addr.json"
  fi
}

# hc_set_status <address> <state|none>: rewrite a fixture's terminal status.
hc_set_status() {
  local f="$FIX/fixtures/hc/get/$1.json"
  if [ "$2" = none ]; then
    jq 'del(.status)' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  else
    jq --arg st "$2" '.status = {state:$st}' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  fi
}

# write_hc_live_fixture <address>...: ls.json terminals in order, minimal docker top, empty calls log.
write_hc_live_fixture() {
  local json='[]' a
  for a in "$@"; do
    json="$(jq -c --arg a "$a" '. + [{address:$a}]' <<<"$json")"
  done
  jq -n --argjson terminals "$json" '{terminals:$terminals}' >"$FIX/fixtures/hc/ls.json"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  : >"$FIX/fixtures/hc/calls.log"
}

# snap_build <address> <hc get body> ...: upgrade_snapshot.py build over those
# live terminals, given as the hc-gets file the product writes.
snap_build() {
  local gets='{}'
  while [ "$#" -ge 2 ]; do
    gets="$(jq -c --arg a "$1" --argjson t "$2" '. + {($a): $t}' <<<"$gets")"
    shift 2
  done
  printf '%s' "$gets" >"$FIX/snap-gets.json"
  env -u UPGRADE_KEPLER_FILE UPGRADE_HC_GETS_FILE="$FIX/snap-gets.json" UPGRADE_DOCKER_TOP=$'PID ARGS\n1 bash' \
    python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box s
}

# hc_cmd <snapshot-json> <row-json> <outlive>: the hc run argv the revive builds, one line.
hc_cmd() {
  printf '%s' "$1" >"$FIX/hc-cmd-snap.json"
  printf '%s' "$2" | UPGRADE_SNAPSHOT_FILE="$FIX/hc-cmd-snap.json" UPGRADE_HC_OUTLIVE="$3" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" hc-cmd | jq -r '.[]' | paste -sd' '
}

# nul_json: NUL-terminated argv on stdin -> compact JSON array of its arguments.
nul_json() {
  python3 -c 'import json,sys; b=sys.stdin.buffer.read(); print(json.dumps([x.decode() for x in b.split(b"\0")[:-1]]))' \
    | jq -c .
}

# verify_nn <snapshot-json> <live-gets-json>: the product N/N, acked print jobs included
# unless UPGRADE_ACKED_PRINT says otherwise; UPGRADE_DEPLOY_VERIFY=1 makes it the deploy guard's.
verify_nn() {
  printf '%s' "$2" >"$FIX/nn-live.json"
  printf '%s' "$1" | UPGRADE_LIVE_GETS_FILE="$FIX/nn-live.json" UPGRADE_ACKED_PRINT="${UPGRADE_ACKED_PRINT:-1}" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" verify-nn
}

write_record_deploy() {
  : >"$FIX/deploy.record"
  cat >"$FIX/record-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "DEPLOY RAN with DEVSERVER_KILL_SESSIONS=\${DEVSERVER_KILL_SESSIONS:-}" >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
rm -rf "$FIX/proc"
exit 0
EOS
  chmod +x "$FIX/record-deploy.sh"
}

write_real_deploy_files() {
  cat >"$FIX/real-deploy.env" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:dev
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
  mkdir -p "$FIX/img/tags"
  printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:dev-prev-hold"
  printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:dev"
  printf '%s\n' 'NODE_VERSION="24.0.0"' 'GH_VERSION="2.0.0"' 'BUN_VERSION="1.0.0"' \
    'OPENCODE_VERSION="1.0.0"' 'PLAYWRIGHT_VERSION="1.0.0"' 'AGENT_BROWSER_VERSION="1.0.0"' \
    'MAESTRO_VERSION="1.0.0"' 'COPILOT_VERSION="1.0.0"' 'CLAUDE_CODE_VERSION="2.0.0"' \
    'PI_VERSION="1.0.0"' 'SKILLS_CLI_VERSION="1.0.0"' 'VERCEL_VERSION="1.0.0"' \
    'WRANGLER_VERSION="1.0.0"' 'PNPM_VERSION="1.0.0"' >"$FIX/fixtures/prev-toolchain"
  printf '%s\n' '2.2.0' >"$FIX/fixtures/prev-version"
}
real_deploy_upgrade() {
  local plan="$1" env_file="${2:-$FIX/real-deploy.env}" run_cwd="${3:-}"
  (
    export NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 \
      OPENCODE_VERSION=1.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=1.0.0 \
      MAESTRO_VERSION=1.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 \
      PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=1.0.0 \
      WRANGLER_VERSION=1.0.0 PNPM_VERSION=1.0.0 DEVSERVER_MIN_FREE_GB=0.001 \
      DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0
    if [ -z "$run_cwd" ]; then
      UPGRADE_DEPLOY_CMD="" run_upgrade --approved-plan "$plan" "$env_file" dev-box dev 2>&1
    else
      (
        cd "$run_cwd" || exit 1
        UPGRADE_TEST_REPO="$run_cwd" \
          UPGRADE_DEPLOY_CMD="$DIR/scripts/deploy.sh $env_file --force" \
          run_upgrade --approved-plan "$plan" "$env_file" dev-box dev 2>&1
      )
    fi
  )
}
# postbuild_stop_clean <rc> <out> <want-rc>: a stop after the build, no
# runtime limits or recreate, no volume write, and a fresh plan line last.
postbuild_stop_clean() {
  local rc="$1" out="$2" want="$3"
  [ "$rc" -eq "$want" ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
    && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
    && [ ! -s "$FIX/fixtures/systemctl.log" ] \
    && [ ! -e "$FIX/vol/.dev-server" ] \
    && case "$(printf '%s\n' "$out" | tail -n 1)" in 'plan: {'*) true ;; *) false ;; esac
}

echo "== snapshot live count =="
init_fixtures
out="$(run_upgrade .env.fake dev-box dev 2>&1)" || true
echo "$out" | grep -q 'snapshot: 1 live agent' && ok "live count includes hc agent" || bad "snapshot line: $out"
echo "$out" | grep -q 'shells 0' && ok "shells on line" || bad "shells: $out"

echo "== resume flag forms =="
while read -r want argv; do
  j="$(snap_build t1 "$(jq -n --arg a "$argv" \
    '($a|split(" ")) as $v | {address:"t1",foreground:{argv:$v,cwd:"/x",name:$v[0]},labels:{}}')")"
  got="$(jq -r '.agents[0].resume_id' <<<"$j")"
  [ "$got" = "$want" ] && ok "resume captured: $argv" || bad "resume: $argv want=$want got=$got $j"
done <<'EOR'
id1 claude --resume=id1
id2 grok --resume id2
sid3 claude --session-id sid3
EOR

echo "== resume ids before -- and around non-resume option values =="
while IFS='|' read -r want argv; do
  [ -n "$want" ] || continue
  body="$(jq -nc --argjson v "$argv" \
    '{address:"t1",foreground:{argv:$v,cwd:"/x",name:$v[0]},labels:{}}')"
  j="$(snap_build t1 "$body")"
  got="$(jq -r '.agents[0].resume_id // "-"' <<<"$j")"
  [ "$got" = "$want" ] && ok "resume form: $(jq -c . <<<"$argv")" \
    || bad "resume form: $(jq -c . <<<"$argv") want=$want got=$got"
done <<'EOR'
-|["claude","--","--session-id","abc"]
-|["grok","--","--resume","sess-1"]
-|["opencode","--","--session","sess-1"]
-|["claude","--model","--resume","sess-1"]
-|["claude","--append-system-prompt","--session-id","abc"]
-|["grok","--rules","--session-id","sess-1"]
-|["grok","--prompt-file","--resume","sess-1"]
-|["opencode","--server","--session","sess-1"]
-|["opencode","--prompt","--session","sess-1"]
-|["claude","--model","sess-1"]
-|["grok","--rules","sess-1"]
r1|["claude","--resume","r1"]
r2|["claude","--resume=r2"]
r3|["claude","--session-id","r3"]
r4|["claude","--session-id=r4"]
r5|["claude","-r","r5"]
r6|["claude","-r=r6"]
r7|["grok","--resume","r7"]
r8|["grok","--resume=r8"]
r9|["grok","--session-id","r9"]
r10|["grok","--session-id=r10"]
r11|["grok","-r","r11"]
r12|["grok","-s","r12"]
r13|["grok","-s=r13"]
r14|["opencode","--session","r14"]
r15|["opencode","--session=r15"]
r16|["opencode","-s","r16"]
r17|["opencode","-s=r17"]
r18|["claude","--resume","r18","--","--session-id","abc"]
r19|["grok","-s","r19","--","--resume","sess-1"]
r20|["opencode","--session","r20","--","--session","sess-1"]
r21|["claude","--model","opus","--resume","r21"]
r22|["grok","--rules","rule","--session-id=r22"]
r23|["opencode","--server","sess-1","--session","r23"]
r24|["claude","--worktree","--resume","r24"]
r25|["claude","--add-dir","/a","/b","--resume","r25"]
r-wrap|["bash","-lc","claude --resume r-wrap; exec bash -l"]
EOR

echo "== -- prompt shapes are prompt rows with no resume id =="
while IFS='|' read -r agent argv _lookalike; do
  [ -n "$agent" ] || continue
  body="$(jq -nc --arg a "$agent" --argjson v "$argv" \
    '{address:"t1",cwd:"/wt",name:$a,labels:{},
      foreground:{name:$a,cwd:"/wt",argv:$v}}')"
  j="$(snap_build t1 "$body")"
  row="$(jq -c '.agents[0]' <<<"$j")"
  hc_parts="$(hc_cmd "$j" "$row" 0)"
  got="$(jq -c '.agents[0] | [.source,.mode,.resume_id]' <<<"$j")"
  [ "$got" = '["hc","tui",null]' ] \
    && case "$hc_parts" in *" -- $agent --continue") true ;; *) false ;; esac \
    && ok "snapshot -- prompt row is a prompt row and launches --continue: $agent" \
    || bad "$agent -- snapshot got=$got hc=$hc_parts"
done < <(hc_dash_prompt_cases)

echo "== snapshot, revive and watcher read the same resume id =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rid_cases='t3 claude --session-id sid3
t4 claude --resume=sid4
t5 claude --resume sid5
t6 grok --resume sid6'
while read -r addr argv; do
  jq -n --arg a "$addr" --arg argv "$argv" \
    '($argv|split(" ")) as $v
     | {address:$a,cwd:"/config/rid",name:$v[0],labels:{"herdr.space":"spRID"},status:{state:"idle"},
        foreground:{name:$v[0],cwd:"/config/rid",argv:$v}}' >"$FIX/fixtures/hc/get/$addr.json"
done <<<"$rid_cases"
jq -n '{terminals:[{address:"t3"},{address:"t4"},{address:"t5"},{address:"t6"}]}' >"$FIX/fixtures/hc/ls.json"
want_ids='t3=sid3 t4=sid4 t5=sid5 t6=sid6'
rc=0
SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev >/dev/null 2>&1 || rc=$?
snap_ids="$(jq -r '[.agents[] | "\(.address)=\(.resume_id)"] | sort | join(" ")' \
  "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
rid_live="$(for a in t3 t4 t5 t6; do jq -c --arg a "$a" '{($a): .}' "$FIX/fixtures/hc/get/$a.json"; done | jq -sc 'add')"
printf '%s' "$rid_live" >"$FIX/rid-live.json"
revive_ids="$(jq -nc '{agents:[("sid6","sid5","sid4","sid3") as $s
    | {cwd:"/config/rid",resume_id:$s,
       argv:(if $s == "sid6" then ["grok","--resume","sid6"] else ["claude"] end),
       labels:{},source:"hc",mode:"tui"}]}' \
  | UPGRADE_LIVE_GETS_FILE="$FIX/rid-live.json" python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
  | jq -r '[.agents[] | "\(.live_address)=\(.resume_id)"] | sort | join(" ")')"
watcher_ids="$(
  export HC_RESUME_HC="$BIN/hc" HC_RESUME_CORE_RUNNING=1 HC_RESUME_RECORD_FILE="$FIX/rid-record.json"
  export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
  export HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock"
  # shellcheck disable=SC1091
  . "$DIR/docker/hc-resume-record.sh"
  hc_resume_sync_from_hc >/dev/null 2>&1
  hc_resume_read_rows | jq -r '[.[] | "\(.address)=\(.session_id)"] | sort | join(" ")'
)"
[ "$rc" -eq 0 ] && [ "$snap_ids" = "$want_ids" ] && [ "$revive_ids" = "$want_ids" ] && [ "$watcher_ids" = "$want_ids" ] \
  && ok "snapshot, revive and watcher read the same resume id" \
  || bad "resume ids rc=$rc snapshot=[$snap_ids] revive=[$revive_ids] watcher=[$watcher_ids]"

echo "== print job mode: shared classification =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  j="$(snap_build p1 "$(jq -nc --argjson v "$argv" \
    '{address:"p1",foreground:{argv:$v,cwd:"/w",name:$v[0]},labels:{}}')")"
  got="$(jq -r '.agents[0].mode' <<<"$j")"
  [ "$got" = "$mode" ] \
    && ok "snapshot mode $mode: $what" \
    || bad "snapshot mode $what want=$mode got=$got: $j"
done < <(hc_print_job_cases)

echo "== option-table walk: remote-control and print-job argv shapes =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import upgrade_hc_shared as h

remote_control = [
    (["claude", "remote-control"], True),
    (["claude", "--model", "opus", "remote-control"], True),
    (["claude", "--model=opus", "remote-control"], True),
    (["claude", "--debug", "remote-control"], False),
    (["claude", "--debug", "x", "remote-control"], True),
    (["claude", "--add-dir", "/a", "/b", "--model", "opus", "remote-control"], True),
    (["claude", "--add-dir", "remote-control"], False),
    (["claude", "--resume", "id", "remote-control"], True),
    (["claude", "--", "remote-control"], False),
    (["claude", "--unknown", "remote-control"], False),
    (["claude", "--model", "remote-control"], False),
    (["claude", "--model"], False),
    (["claude", "-p", "remote-control"], False),
    (["claude", "--print", "remote-control"], False),
    (["grok", "remote-control"], False),
]
for argv, want in remote_control:
    got = h.is_remote_control_argv(argv)
    assert got is want, ("remote-control", argv, got, want)

reaches_remote_control = [
    (["claude", "remote-control"], True),
    (["claude", "--model", "opus", "remote-control"], True),
    (["claude", "--debug", "remote-control"], False),
    (["claude", "--debug", "x", "remote-control"], True),
    (["claude", "--unknown", "remote-control"], True),
    (["claude", "--unknown", "value", "remote-control"], True),
    (["claude", "--unknown", "value"], False),
    (["claude", "--unknown", "value", "-p", "remote-control"], False),
    (["claude", "--unknown=1", "remote-control"], True),
    (["claude", "--", "remote-control"], False),
    (["claude", "--model", "remote-control"], False),
    (["claude", "-p", "remote-control"], False),
    (["claude", "--print", "remote-control"], False),
    (["grok", "remote-control"], False),
]
for argv, want in reaches_remote_control:
    got = h.reaches_remote_control_subcommand(argv)
    assert got is want, ("reaches remote-control", argv, got, want)

print_job = [
    (["claude", "-p", "hi"], True),
    (["claude", "-p", "remote-control"], True),
    (["claude", "--print", "remote-control"], True),
    (["claude", "remote-control", "--name", "rc-1"], False),
    (["claude", "--", "-p"], False),
    (["claude", "--model", "-p", "hi"], False),
    (["claude", "--model=-p"], False),
    (["claude", "--add-dir", "-p", "hi"], True),
    (["grok", "--prompt-file=/p"], True),
    (["grok", "--rules", "--single", "fix"], False),
    (["opencode", "--standalone", "run", "hi"], True),
    (["opencode", "--server", "run", "hi"], False),
    (["opencode", "--", "run", "hi"], False),
    (["pi", "--model", "-p", "hi"], False),
    (["pi", "-p", "hi"], True),
]
for argv, want in print_job:
    got = h.is_print_job(argv)
    assert got is want, ("print job", argv, got, want)

resume = [
    (["claude", "--session-id", "-r", "abc"], "abc"),
    (["claude", "--model", "--resume", "s1"], None),
    (["grok", "--prompt-file", "--resume", "s1"], None),
    (["claude", "--resume", "s1", "--", "--session-id", "abc"], "s1"),
]
for argv, want in resume:
    got = h.parse_resume(argv)
    assert got == want, ("resume", argv, got, want)
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "option-table walk keeps remote-control, print-job and resume parsing" \
  || bad "option-table walk: $got"

echo "== hc agent with a different host pid is counted once =="
init_fixtures
printf '%s\n' 'PID ARGS' '4123456 claude --resume sess-abc-1' >"$FIX/fixtures/docker-top.txt"
map_pid 4123456 99
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
n_agents="$(jq '.agents | length' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$n_agents" = 1 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 1, other 0)' \
  && ! echo "$out" | grep -q 'bare agent' \
  && ok "hc agent with a different host pid is counted once" || bad "rc=$rc agents=$n_agents out=$out"

echo "== bare process is still reported =="
init_fixtures
printf '%s\n' 'PID ARGS' '4123456 claude --resume sess-abc-1' '4123457 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4123456 99
map_pid 4123457 77
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 2 live agent(s) (kepler 0, hc 1, other 1)' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): grok chat' \
  && ! echo "$out" | grep -v '^plan: ' | grep -q 'bare agent process.*claude' \
  && ok "bare process is still reported" || bad "rc=$rc out=$out"

echo "== dry-run =="
init_fixtures
write_record_deploy
rc=0
UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && ok "dry-run exit 0" || bad "dry-run rc=$rc"
[ -f "$FIX/deploy.record" ] && [ ! -s "$FIX/deploy.record" ] && ok "dry-run no deploy" \
  || bad "dry-run invoked deploy: $(cat "$FIX/deploy.record" 2>/dev/null)"

echo "== unrevivable bare agent =="
init_fixtures
printf '%s\n' 'PID ARGS' '4100050 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
run_upgrade .env.fake dev-box dev >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 30 ] && ok "unrevivable exit 30" || bad "unrevivable rc=$rc"

echo "== clear snapshot runs deploy =="
init_fixtures
: >"$FIX/deploy.record"
cat >"$FIX/fake-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "DEVSERVER_DEPLOY_SNAPSHOT=\${DEVSERVER_DEPLOY_SNAPSHOT:-}" >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/fake-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/fake-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
grep -q 'DEVSERVER_DEPLOY_SNAPSHOT=.*/bk/' "$FIX/deploy.record" 2>/dev/null \
  && [ "$rc" -eq 0 ] && ok "clear snapshot invoked deploy with backup dir" \
  || bad "deploy snapshot rc=$rc record=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== deploy revive (fake) =="
init_fixtures
cat >"$FIX/clear-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/clear-hc.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ok "revive deploy exit 0" || bad "revive rc=$rc — ${out##*$'\n'}"
grep -qE 'run --bg|hc label' "$FIX/fixtures/hc/calls.log" && ok "hc revive command logged" || bad "no hc revive log"

echo "== herdr.tab round-trip =="
# t1's labels from the snapshot come back on the relaunch, not freshly generated ones.
grep -qxF 'run --bg --label herdr.space=sp11111111111111111111111111111111 --label herdr.tab=tb11111111 --name claude --cwd /config/wt -- claude --resume sess-abc-1' \
  "$FIX/fixtures/hc/calls.log" && ok "herdr.tab on hc run" || bad "tab labels calls=$(grep '^run ' "$FIX/fixtures/hc/calls.log" | tr '\n' '|')"

echo "== slow watcher: first launch after the 45 s wait creates no terminal twice =="
# The deploy clears hc and runs the guard's post-recreate wait/N/N. The boot
# watcher is slow: its first tick (and first launch) comes only after that wait,
# while the upgrade revive is launching. The upgrade hold must keep it out.
init_fixtures
: >"$FIX/fixtures/hc/run.log"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
jq -n '{address:"t1",cwd:"/config/wt",name:"agent-one",labels:{"herdr.space":"spSlow","herdr.tab":"tbSlow1"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-slow-1"]}}' \
  >"$FIX/fixtures/hc/get/t1.json"
jq -n '{address:"t2",cwd:"/config/wt",name:null,labels:{"herdr.space":"spSlow","herdr.tab":"tbSlow2"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-slow-2"]}}' \
  >"$FIX/fixtures/hc/get/t2.json"
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
mkdir -p "$FIX/vol/.dev-server"
jq -nc '{rows:[
  {address:"t1",agent:"claude",session_id:"sess-slow-1",cwd:"/config/wt",
   argv:["claude","--resume","sess-slow-1"],labels:{"herdr.space":"spSlow","herdr.tab":"tbSlow1"},name:"agent-one"},
  {address:"t2",agent:"claude",session_id:"sess-slow-2",cwd:"/config/wt",
   argv:["claude","--resume","sess-slow-2"],labels:{"herdr.space":"spSlow","herdr.tab":"tbSlow2"}}
]}' >"$FIX/vol/.dev-server/hc-resume-record.json"
cat >"$FIX/slow-watcher-deploy.sh" <<EOS
#!/usr/bin/env bash
set -u
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
DEVSERVER_USER=dev
deploy_snapshot_pre_recreate dev-box "$DIR" "\${DEVSERVER_DEPLOY_SNAPSHOT:-}" 0 || exit \$?
echo recreated >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
UPGRADE_SECOND_LOOK=1
DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=45 deploy_snapshot_post_verify dev-box dev "$DIR" "\$DEVSERVER_DEPLOY_SNAPSHOT" || exit \$?
EOS
chmod +x "$FIX/slow-watcher-deploy.sh"
cat >"$FIX/fixtures/hc/run_hook" <<EOS
#!/usr/bin/env bash
HC_RESUME_RECORD_FILE="$FIX/vol/.dev-server/hc-resume-record.json" \\
HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \\
HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \\
HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \\
HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \\
  bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$FIX/vol/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1
EOS
chmod +x "$FIX/fixtures/hc/run_hook"
rm -f "$FIX/fixtures/hc/run_hook.done" "$FIX/watcher-tick.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/slow-watcher-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
runs="$(wc -l <"$FIX/fixtures/hc/run.log" | tr -d ' ')"
live="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
[ "$rc" -eq 0 ] && [ "$runs" -eq 2 ] && [ "$live" -eq 2 ] \
  && [ ! -s "$bk/revive-errors.jsonl" ] \
  && ! grep -qx 45 "$FIX/fixtures/sleep.log" \
  && ! printf '%s\n' "$out" | grep -qE 'MISSING:|name_taken' \
  && ok "slow watcher: first launch after the 45 s wait creates no terminal twice" \
  || bad "slow watcher rc=$rc runs=$runs live=$live errors=$(cat "$bk/revive-errors.jsonl" 2>/dev/null) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"
rm -f "$FIX/fixtures/hc/run_hook" "$FIX/fixtures/hc/run_hook.done"

echo "== upgrade hold exists in the volume before deploy and is released on exit =="
init_fixtures
cat >"$FIX/hold-probe-deploy.sh" <<EOS
#!/usr/bin/env bash
hold="$FIX/vol/.dev-server/hc-upgrade-hold"
if [ -f "\$hold" ]; then
  hold_line="\$(cat "\$hold")"
  printf 'present %s %s\n' "\$hold_line" "\$(date +%s)" >"$FIX/hold-probe"
else
  printf 'missing\n' >"$FIX/hold-probe"
fi
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/hold-probe-deploy.sh"
rm -f "$FIX/hold-probe"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-probe-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
read -r hold_seen hold_expiry hold_owner hold_now <"$FIX/hold-probe" 2>/dev/null || hold_seen=missing
[ "$rc" -eq 0 ] && [ "$hold_seen" = present ] \
  && [ "$hold_expiry" -gt "$hold_now" ] && [ "$hold_expiry" -le $((hold_now + 1800)) ] \
  && [[ "$hold_owner" =~ ^[A-Za-z0-9._-]+$ ]] \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade hold exists in the volume before deploy and is released on exit" \
  || bad "hold probe rc=$rc seen=[$hold_seen] expiry=[${hold_expiry:-}] now=[${hold_now:-}] hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

echo "== upgrade hold is released on a failed revive and own N/N stays 40 =="
init_fixtures
touch "$FIX/fixtures/hc/block_run"
cat >"$FIX/hold-fail-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/hold-fail-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-fail-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade hold is released on a failed revive and own N/N stays 40" \
  || bad "failed revive rc=$rc hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

echo "== upgrade hold is released when deploy fails before the recreate =="
init_fixtures
cat >"$FIX/hold-refuse-deploy.sh" <<EOS
#!/usr/bin/env bash
[ -f "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo present >"$FIX/hold-before-refuse"
exit 1
EOS
chmod +x "$FIX/hold-refuse-deploy.sh"
rm -f "$FIX/hold-before-refuse"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-refuse-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && [ -f "$FIX/hold-before-refuse" ] \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade hold is released when deploy fails before the recreate" \
  || bad "refused deploy rc=$rc hold_seen=$([ -f "$FIX/hold-before-refuse" ] && echo yes || echo no) hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

echo "== upgrade hold is released when the script is signalled =="
init_fixtures
cat >"$FIX/hold-signal-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
echo recreated >>"$FIX/deploy.record"
kill -TERM "\$PPID"
/bin/sleep 0.2
exit 0
EOS
chmod +x "$FIX/hold-signal-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-signal-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 143 ] && grep -q recreated "$FIX/deploy.record" \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade hold is released when the script is signalled" \
  || bad "signalled upgrade rc=$rc recreated=$(grep -c recreated "$FIX/deploy.record" 2>/dev/null || true) hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"

echo "== a killed upgrade leaves a hold that expires within 30 minutes =="
init_fixtures
cat >"$FIX/hold-kill-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
echo recreated >>"$FIX/deploy.record"
kill -KILL "\$PPID"
/bin/sleep 0.2
exit 0
EOS
chmod +x "$FIX/hold-kill-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-kill-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
hold_file="$FIX/vol/.dev-server/hc-upgrade-hold"
hold_ok=0
if [ -f "$hold_file" ]; then
  read -r expiry hold_owner <"$hold_file"
  now="$(date +%s)"
  [ "$expiry" -gt "$now" ] && [ "$expiry" -le $((now + 1800)) ] \
    && [[ "$hold_owner" =~ ^[A-Za-z0-9._-]+$ ]] && hold_ok=1
fi
[ "$rc" -ne 0 ] && grep -q recreated "$FIX/deploy.record" && [ "$hold_ok" -eq 1 ] \
  && ok "a killed upgrade leaves a hold that expires within 30 minutes" \
  || bad "killed upgrade rc=$rc recreated=$(grep -c recreated "$FIX/deploy.record" 2>/dev/null || true) hold_left=$([ -f "$hold_file" ] && cat "$hold_file" || echo none) now=$(date +%s)"
rm -f "$hold_file"
rmdir "$FIX/vol/.dev-server" 2>/dev/null || true

echo "== upgrade renews the hold while the revive works =="
init_fixtures
mkdir -p "$FIX/vol/.dev-server"
sp_default='sp11111111111111111111111111111111'
jq -nc --arg sp "$sp_default" '{rows:[{address:"t1",agent:"claude",session_id:"sess-abc-1",
  cwd:"/config/wt",argv:["claude","--resume","sess-abc-1"],
  labels:{"herdr.space":$sp,"herdr.tab":"tb11111111"},name:"claude"}]}' \
  >"$FIX/vol/.dev-server/hc-resume-record.json"
cat >"$FIX/hold-renew-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/hold-renew-deploy.sh"
cat >"$FIX/fixtures/hc/run_hook" <<EOS
#!/usr/bin/env bash
HC_RESUME_RECORD_FILE="$FIX/vol/.dev-server/hc-resume-record.json" \\
HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \\
HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \\
HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \\
HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \\
  bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$FIX/vol/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1
EOS
chmod +x "$FIX/fixtures/hc/run_hook"
rm -f "$FIX/fixtures/hc/run_hook.done" "$FIX/watcher-tick.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-renew-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(wc -l <"$FIX/fixtures/hc/run.log" | tr -d ' ')"
live="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ "$live" -eq 1 ] \
  && [ ! -s "$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl" ] \
  && ok "upgrade renews the hold while the revive works" \
  || bad "renew rc=$rc runs=$runs live=$live errors=$(cat "$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl" 2>/dev/null) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -5 | tr '\n' '|')"
rm -f "$FIX/fixtures/hc/run_hook" "$FIX/fixtures/hc/run_hook.done"

echo "== more than 200 snapshot rows keep the same live count =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
python3 - "$FIX/fixtures/hc" <<'PY'
import json, os, sys
root = sys.argv[1]
terms = []
for i in range(1, 206):
    addr = "m%d" % i
    body = {
        "address": addr,
        "cwd": "/config/many",
        "name": None,
        "labels": {"herdr.space": "spMany", "herdr.tab": "tb%032d" % i},
        "foreground": {"name": "bash", "cwd": "/config/many", "argv": ["bash"]},
    }
    with open(os.path.join(root, "get", addr + ".json"), "w", encoding="utf-8") as f:
        json.dump(body, f)
    terms.append({"address": addr})
with open(os.path.join(root, "ls.json"), "w", encoding="utf-8") as f:
    json.dump({"terminals": terms}, f)
PY
cat >"$FIX/hold-many-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/hold-many-deploy.sh"
before_live="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/hold-many-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
after_live="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$before_live" -eq 205 ] && [ "$after_live" -eq 205 ] && [ "$rc" -eq 0 ] \
  && [ "$runs" -eq 205 ] \
  && [ ! -s "$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl" ] \
  && ok "more than 200 snapshot rows keep the same live count" \
  || bad "many rows before=$before_live after=$after_live rc=$rc runs=$runs errors=$(cat "$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"
rm -f "$FIX/vol/.dev-server/hc-upgrade-hold"

# write_resume_record_rows <row-json>...: pre-upgrade hc-resume-record.json rows.
write_resume_record_rows() {
  local rows='[]'
  while [ "$#" -gt 0 ]; do
    rows="$(jq -c --argjson r "$1" '. + [$r]' <<<"$rows")"
    shift
  done
  mkdir -p "$FIX/vol/.dev-server"
  jq -nc --argjson rows "$rows" '{rows:$rows}' >"$FIX/vol/.dev-server/hc-resume-record.json"
  cp "$FIX/vol/.dev-server/hc-resume-record.json" "$FIX/record-before.json"
}

record_rows_rekeyed_same() {
  local before="$FIX/record-before.json" now="$FIX/vol/.dev-server/hc-resume-record.json"
  [ -f "$before" ] && [ -f "$now" ] \
    && [ "$(jq -S '[.rows[] | del(.address)]' "$before" 2>/dev/null)" = "$(jq -S '[.rows[] | del(.address)]' "$now" 2>/dev/null)" ] \
    && [ "$(jq '.rows | length' "$before" 2>/dev/null)" = "$(jq '.rows | length' "$now" 2>/dev/null)" ] \
    && jq -e '(.rows | length) == 0 or ([.rows[].address] | all(startswith("preupgrade-")))' "$now" >/dev/null 2>&1
}

old_record_t1() {
  jq -nc '{address:"t1",agent:"claude",session_id:"sess-abc-1",cwd:"/config/wt",
    argv:["claude","--resume","sess-abc-1"],
    labels:{"herdr.space":"sp11111111111111111111111111111111","herdr.tab":"tb11111111"},
    name:"claude"}'
}

stale_record_row() {
  jq -nc '{address:"t-old",agent:"claude",session_id:"sess-stale",cwd:"/config/wt",
    argv:["claude","--resume","sess-stale"],
    labels:{"herdr.space":"spOld","herdr.tab":"tbOld"}}'
}

resume_record_tick() {
  HC_RESUME_RECORD_FILE="$FIX/vol/.dev-server/hc-resume-record.json" \
  HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" HC_RESUME_CORE_RUNNING=1 \
  HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \
    bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$FIX/vol/.dev-server/hc-upgrade-hold" >>"$FIX/watcher-tick.log" 2>&1
}

echo "== resume record follows the revive: stale row gone before hold release, not brought back =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
write_resume_record_rows "$(old_record_t1)" "$(stale_record_row)"
cat >"$FIX/record-deploy.sh" <<EOS
#!/usr/bin/env bash
rm -rf "$FIX/proc"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/record-deploy.sh"
: >"$FIX/fixtures/hc/run.log"
: >"$FIX/watcher-tick.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
record_file="$FIX/vol/.dev-server/hc-resume-record.json"
[ "$rc" -eq 0 ] && [ -f "$record_file" ] \
  && jq -e '
    (.rows | length) == 1
    and .rows[0].address == "t-run-1"
    and .rows[0].agent == "claude"
    and .rows[0].session_id == "sess-abc-1"
    and .rows[0].argv == ["claude","--resume","sess-abc-1"]
    and .rows[0].labels["herdr.space"] == "sp11111111111111111111111111111111"
    and .rows[0].labels["herdr.tab"] == "tb11111111"
    and ([.rows[].session_id] | index("sess-stale") | not)
  ' "$record_file" >/dev/null 2>&1 \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade rewrites the resume record from the live revived terminal and drops stale rows" \
  || bad "record rewrite rc=$rc record=$(cat "$record_file" 2>/dev/null) hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -5 | tr '\n' '|')"
: >"$FIX/fixtures/hc/run.log"
: >"$FIX/fixtures/hc/calls.log"
resume_record_tick
resume_record_tick
[ ! -s "$FIX/fixtures/hc/run.log" ] \
  && jq -e '([.rows[].session_id] | index("sess-stale") | not) and (.rows | length) == 1' "$record_file" >/dev/null 2>&1 \
  && ok "stale resume-record rows do not come back on the first or next watcher tick" \
  || bad "stale tick runs=$(cat "$FIX/fixtures/hc/run.log" 2>/dev/null | tr '\n' '|') record=$(cat "$record_file" 2>/dev/null) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null)"

echo "== a session the final N/N reports missing keeps its record row =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
jq -n '{address:"t2",cwd:"/config/wt2",name:"two",
  labels:{"herdr.space":"sp22222222222222222222222222222222","herdr.tab":"tb22222222"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt2",argv:["claude","--resume","sess-two"]}}' \
  >"$FIX/fixtures/hc/get/t2.json"
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
old_record_t2() {
  jq -nc '{address:"t2",agent:"claude",session_id:"sess-two",cwd:"/config/wt2",
    argv:["claude","--resume","sess-two"],
    labels:{"herdr.space":"sp22222222222222222222222222222222","herdr.tab":"tb22222222"},
    name:"two"}'
}
write_resume_record_rows "$(old_record_t1)" "$(old_record_t2)" "$(stale_record_row)"
cat >"$FIX/record-missing-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s' '/config/wt2' >"$FIX/fixtures/hc/run_fails_in"
exit 0
EOS
chmod +x "$FIX/record-missing-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-missing-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
record_file="$FIX/vol/.dev-server/hc-resume-record.json"
[ "$rc" -eq 40 ] && [ -f "$record_file" ] \
  && jq -e '
    (.rows | length) == 2
    and ([.rows[] | select(.session_id == "sess-abc-1")] | length) == 1
    and ([.rows[] | select(.session_id == "sess-abc-1")][0].address) == "t-run-1"
    and ([.rows[] | select(.session_id == "sess-two")] | length) == 1
    and ([.rows[] | select(.session_id == "sess-two")][0]
         | (.address | startswith("preupgrade-")) and .address != "t2"
           and .agent == "claude" and .cwd == "/config/wt2"
           and .argv == ["claude","--resume","sess-two"] and .name == "two"
           and .labels["herdr.space"] == "sp22222222222222222222222222222222"
           and .labels["herdr.tab"] == "tb22222222")
    and ([.rows[].session_id] | index("sess-stale") | not)
  ' "$record_file" >/dev/null 2>&1 \
  && ok "missing N/N session keeps its record row; live one follows and stale row is dropped" \
  || bad "missing row rc=$rc record=$(cat "$record_file" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "== rekey: a missing session at a reused address is relaunched, nothing typed into the other terminal =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
write_resume_record_rows "$(old_record_t1)" "$(stale_record_row)"
cat >"$FIX/record-reuse-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
jq -n '{address:"t1",cwd:"/config/wt",name:null,labels:{},
  foreground:{name:"bash",cwd:"/config/wt",argv:["bash"]}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf '%s' '/config/wt' >"$FIX/fixtures/hc/run_fails_in"
exit 0
EOS
chmod +x "$FIX/record-reuse-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-reuse-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
record_file="$FIX/vol/.dev-server/hc-resume-record.json"
rekey_ok=0
jq -e '(.rows | length) == 1 and .rows[0].session_id == "sess-abc-1"
  and .rows[0].address != "t1" and .rows[0].address != ""' "$record_file" >/dev/null 2>&1 && rekey_ok=1
rm -f "$FIX/fixtures/hc/run_fails_in"
: >"$FIX/fixtures/hc/run.log"
: >"$FIX/fixtures/hc/send.log"
resume_record_tick
runs="$(grep -c . "$FIX/fixtures/hc/run.log" 2>/dev/null || true)"
new_row="$(jq -c '.rows[] | select(.session_id == "sess-abc-1")' "$record_file" 2>/dev/null)"
[ "$rc" -eq 40 ] && [ "$rekey_ok" -eq 1 ] && [ "$runs" -eq 1 ] \
  && [ ! -s "$FIX/fixtures/hc/send.log" ] \
  && [ "$(jq -r '.foreground.argv | join(" ")' "$FIX/fixtures/hc/get/t-run-1.json" 2>/dev/null)" = "claude --resume sess-abc-1" ] \
  && [ "$(jq -r '.address' <<<"$new_row" 2>/dev/null)" = "t-run-1" ] \
  && ok "watcher relaunches a missing session at a reused old address and types nothing into the other terminal" \
  || bad "rekey reuse rc=$rc rekey=$rekey_ok runs=$runs send=$(cat "$FIX/fixtures/hc/send.log" 2>/dev/null | tr '\n' '|') row=$new_row record=$(cat "$record_file" 2>/dev/null) watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null)"

echo "== core never comes up after recreate: the record keeps every row =="
init_fixtures
write_resume_record_rows "$(old_record_t1)" "$(stale_record_row)"
cat >"$FIX/record-core-down-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/core_down"
exit 0
EOS
chmod +x "$FIX/record-core-down-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-core-down-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && record_rows_rekeyed_same \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "core that never comes up keeps every record row, only rekeyed" \
  || bad "core down rc=$rc record=$(cat "$FIX/vol/.dev-server/hc-resume-record.json" 2>/dev/null) hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"
rm -f "$FIX/fixtures/hc/core_down"

echo "== live list unreadable after recreate: the record keeps every row =="
init_fixtures
write_resume_record_rows "$(old_record_t1)" "$(stale_record_row)"
cat >"$FIX/record-ls-fails-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/ls_fails"
exit 0
EOS
chmod +x "$FIX/record-ls-fails-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-ls-fails-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && record_rows_rekeyed_same \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && printf '%s\n' "$out" | grep -q 'resume record not rewritten: hc ls failed' \
  && ok "unreadable live list keeps every record row and logs the reason" \
  || bad "ls fails rc=$rc record=$(cat "$FIX/vol/.dev-server/hc-resume-record.json" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"
rm -f "$FIX/fixtures/hc/ls_fails"

echo "== script killed during the revive: the record keeps every row =="
init_fixtures
write_resume_record_rows "$(old_record_t1)" "$(stale_record_row)"
cat >"$FIX/record-kill-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "\$PPID" >"$FIX/upgrade.pid"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/record-kill-deploy.sh"
cat >"$FIX/fixtures/hc/run_hook" <<EOS
#!/usr/bin/env bash
kill -KILL "\$(cat "$FIX/upgrade.pid")" 2>/dev/null || true
EOS
chmod +x "$FIX/fixtures/hc/run_hook"
rm -f "$FIX/fixtures/hc/run_hook.done"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-kill-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && [ -f "$FIX/fixtures/hc/run_hook.done" ] \
  && record_rows_rekeyed_same \
  && ok "killed revive keeps every record row, only rekeyed" \
  || bad "killed revive rc=$rc hook=$([ -f "$FIX/fixtures/hc/run_hook.done" ] && echo ran || echo missing) record=$(cat "$FIX/vol/.dev-server/hc-resume-record.json" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"
rm -f "$FIX/fixtures/hc/run_hook" "$FIX/fixtures/hc/run_hook.done" \
  "$FIX/vol/.dev-server/hc-upgrade-hold"

echo "== killed halfway: launches reuse old addresses; watcher brings back every remaining session once =="
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
jq -n '{address:"t2",cwd:"/config/wt2",name:"two",
  labels:{"herdr.space":"sp22222222222222222222222222222222","herdr.tab":"tb22222222"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt2",argv:["claude","--resume","sess-two"]}}' \
  >"$FIX/fixtures/hc/get/t2.json"
jq -n '{address:"t3",cwd:"/config/wt3",name:"three",
  labels:{"herdr.space":"sp33333333333333333333333333333333","herdr.tab":"tb33333333"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/config/wt3",argv:["claude","--resume","sess-three"]}}' \
  >"$FIX/fixtures/hc/get/t3.json"
jq -n '{terminals:[{address:"t1"},{address:"t2"},{address:"t3"}]}' \
  >"$FIX/fixtures/hc/ls.json"
old_record_t3() {
  jq -nc '{address:"t3",agent:"claude",session_id:"sess-three",cwd:"/config/wt3",
    argv:["claude","--resume","sess-three"],
    labels:{"herdr.space":"sp33333333333333333333333333333333","herdr.tab":"tb33333333"},
    name:"three"}'
}
write_resume_record_rows "$(old_record_t1)" "$(old_record_t2)" "$(old_record_t3)"
chmod 600 "$FIX/vol/.dev-server/hc-resume-record.json"
cat >"$FIX/record-kill-reuse-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "\$PPID" >"$FIX/upgrade.pid"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n%s\n' 't2' 't3' >"$FIX/fixtures/hc/run_addrs"
exit 0
EOS
chmod +x "$FIX/record-kill-reuse-deploy.sh"
mv "$BIN/hc" "$BIN/hc.impl"
cat >"$BIN/hc" <<EOS
#!/usr/bin/env bash
if [ "\${1:-}" = run ] && [ "\${2:-}" != --help ]; then
  n=0
  [ -f "$FIX/hc-run-wrapper.count" ] && n=\$(cat "$FIX/hc-run-wrapper.count")
  n=\$((n + 1))
  printf '%s' "\$n" >"$FIX/hc-run-wrapper.count"
  if [ "\$n" -eq 2 ]; then
    kill -KILL "\$(cat "$FIX/upgrade.pid")" 2>/dev/null || true
    exit 137
  fi
fi
exec "$BIN/hc.impl" "\$@"
EOS
chmod +x "$BIN/hc"
: >"$FIX/watcher-tick.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-kill-reuse-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
mv "$BIN/hc.impl" "$BIN/hc" 2>/dev/null || true
record_file="$FIX/vol/.dev-server/hc-resume-record.json"
rekey_ok=0
jq -e '(.rows | length) == 3
  and ([.rows[].address] | unique | length) == 3
  and ([.rows[] | select(.address == "t1" or .address == "t2" or .address == "t3")] | length) == 0
  and ([.rows[].session_id] | sort) == ["sess-abc-1","sess-three","sess-two"]' \
  "$record_file" >/dev/null 2>&1 && rekey_ok=1
[ "$rc" -ne 0 ] && [ "$rekey_ok" -eq 1 ] \
  && record_rows_rekeyed_same \
  && [ "$(stat -c '%a' "$record_file" 2>/dev/null)" = 600 ] \
  && [ "$(cat "$FIX/fixtures/hc/run.log" 2>/dev/null | head -n1)" = "t2" ] \
  && ok "killed after a launch at an old address of a row not yet launched; all rows rekeyed" \
  || bad "kill reuse pre rc=$rc rekey=$rekey_ok mode=$(stat -c '%a' "$record_file" 2>/dev/null) record=$(cat "$record_file" 2>/dev/null) runs=$(tr '\n' '|' <"$FIX/fixtures/hc/run.log" 2>/dev/null) out=$(printf '%s\n' "$out" | tail -4 | tr '\n' '|')"
printf '%s %s\n' "$(( $(date +%s) - 10 ))" old-owner >"$FIX/vol/.dev-server/hc-upgrade-hold"
rm -f "$FIX/fixtures/hc/run_addrs"
: >"$FIX/fixtures/hc/send.log"
resume_record_tick
runs="$(grep -c . "$FIX/fixtures/hc/run.log" 2>/dev/null || true)"
live_n="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json" 2>/dev/null)"
argv_sorted="$(
  for a in $(jq -r '.terminals[].address' "$FIX/fixtures/hc/ls.json" 2>/dev/null); do
    jq -r '.foreground.argv | join(" ")' "$FIX/fixtures/hc/get/$a.json" 2>/dev/null
  done | sort | tr '\n' '|'
)"
[ "$runs" -eq 3 ] && [ "$live_n" -eq 3 ] \
  && [ "$argv_sorted" = "claude --resume sess-abc-1|claude --resume sess-three|claude --resume sess-two|" ] \
  && [ ! -s "$FIX/fixtures/hc/send.log" ] \
  && ok "after the hold expires the watcher brings back every remaining session once" \
  || bad "kill reuse tick runs=$runs live=$live_n argv=$argv_sorted record=$(cat "$record_file" 2>/dev/null) send=$(cat "$FIX/fixtures/hc/send.log" 2>/dev/null | tr '\n' '|') watcher=$(tr '\n' '|' <"$FIX/watcher-tick.log" 2>/dev/null)"
: >"$FIX/fixtures/hc/run.log"
resume_record_tick
[ "$(grep -c . "$FIX/fixtures/hc/run.log" 2>/dev/null || true)" -eq 0 ] \
  && [ "$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json" 2>/dev/null)" -eq 3 ] \
  && ok "next watcher tick launches nothing twice" \
  || bad "kill reuse second tick runs=$(cat "$FIX/fixtures/hc/run.log" 2>/dev/null | tr '\n' '|') live=$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json" 2>/dev/null)"
rm -f "$FIX/fixtures/hc/run_addrs" "$FIX/vol/.dev-server/hc-upgrade-hold" "$FIX/hc-run-wrapper.count"

upgrade_instance_docker_child_result() {
  bash "$DIR/scripts/test-upgrade-docker.sh" </dev/null 2>&1
}

echo "== snapshot saves the herdr layout document =="
init_fixtures
layout_doc='{"spaces":[{"id":"spA","name":"","folder":"/config/wt","color":"teal","tabs":[{"id":"tbA","name":"","root":{"id":"tbA","type":"row","children":[{"id":"pA","type":"block","content":{"terminal":"t1"}}]}}]}]}'
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$layout_doc" 152
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
LAYOUT="$FIX/bk/dev-box-preupgrade-teststamp/herdr-layout.json"
[ "$rc" -eq 0 ] && [ "$(jq -c . "$LAYOUT" 2>/dev/null)" = "{\"value\":$layout_doc,\"version\":152}" ] \
  && ok "backup dir holds herdr-layout.json with value and version" \
  || bad "layout rc=$rc file=$(cat "$LAYOUT" 2>/dev/null) out=$out"
[ "$(jq -sc 'map(.method)' "$FIX/fixtures/hc/connect.log" 2>/dev/null)" = '["doc.get"]' ] \
  && [ "$(jq -sc '.[0].params' "$FIX/fixtures/hc/connect.log")" = '{"name":"herdr-app"}' ] \
  && ok "snapshot reads the layout with one doc.get and writes nothing" \
  || bad "connect.log: $(cat "$FIX/fixtures/hc/connect.log" 2>/dev/null)"
grep -q -- '-i -u dev -e HOME=/config.* dev-box hc connect' "$FIX/fixtures/docker.log" \
  && ok "layout read runs hc connect as the dev user with stdin" \
  || bad "docker.log: $(grep connect "$FIX/fixtures/docker.log")"

echo "== snapshot records a null layout document without a warning =="
init_fixtures
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(jq -c . "$LAYOUT" 2>/dev/null)" = '{"value":null,"version":0}' ] \
  && ok "null layout document is recorded as null" \
  || bad "null layout rc=$rc file=$(cat "$LAYOUT" 2>/dev/null) out=$out"
printf '%s\n' "$out" | grep -qE 'snapshot (warning|failed)|herdr layout' \
  && bad "null layout printed a warning: $out" || ok "null layout prints no warning"

echo "== a failed layout read is a snapshot warning, not a failure =="
for mode in connect_fails core_error garbage; do
  init_fixtures
  case "$mode" in
    connect_fails) touch "$FIX/fixtures/hc/connect_fails" ;;
    core_error) printf '%s\n' '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"core is busy","data":{"kind":"unavailable","hint":"retry"}}}' >"$FIX/fixtures/hc/connect_raw" ;;
    garbage) printf 'not json\n' >"$FIX/fixtures/hc/connect_raw" ;;
  esac
  rc=0
  out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && [ ! -e "$LAYOUT" ] && [ -s "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" ] \
    && printf '%s\n' "$out" | grep -q 'snapshot warning: herdr layout not saved: ' \
    && ! printf '%s\n' "$out" | grep -q 'snapshot failed' \
    && ok "$mode: snapshot succeeds with a warning line" \
    || bad "$mode: rc=$rc layout=$(cat "$LAYOUT" 2>/dev/null) out=$out"
done
[ "$(jq -e '.agents | length' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)" = 1 ] \
  && ok "agents.json is not polluted by the warning" \
  || bad "agents.json: $(head -c 300 "$FIX/bk/dev-box-preupgrade-teststamp/agents.json")"
init_fixtures
touch "$FIX/fixtures/hc/connect_fails"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && grep -qE '^run --bg' "$FIX/fixtures/hc/calls.log" \
  && printf '%s\n' "$out" | grep -q 'snapshot warning: herdr layout not saved' \
  && ok "failed layout read: the upgrade still deploys and revives" \
  || bad "failed layout upgrade rc=$rc out=$out"

echo "== layout read does not start a down hc core =="
init_fixtures
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app '{"spaces":[]}' 3
touch "$FIX/fixtures/hc/core_down"
mkdir -p "$FIX/layout-down"
rc=0
err="$(env UPGRADE_NO_SUDO=1 PATH="$(upgrade_test_tool_path)" \
  UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  bash -c '. "$1"; upgrade_save_herdr_layout dev-box dev "$2"' _ \
  "$DIR/scripts/lib/agent-upgrade.sh" "$FIX/layout-down" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -qx connect "$FIX/fixtures/hc/calls.log" && [ ! -e "$FIX/layout-down/herdr-layout.json" ] \
  && [ -z "$err" ] \
  && [ "$(cat "$FIX/layout-down/snapshot-warnings.txt")" = "herdr layout not saved: hc core not running" ] \
  && ok "core down: no hc connect, a warning in the file, no output, rc 0" \
  || bad "core down rc=$rc err=$err calls=$(cat "$FIX/fixtures/hc/calls.log")"

# reuse_addresses: from here on a run gets t<live terminals + 1>, so a cleared
# hc hands out freed addresses again. init_fixtures turns it off.
reuse_addresses() { : >"$FIX/fixtures/hc/run_addr_from_ls"; }

# layout_revive_fixtures: before the upgrade A's shell is t5 and C's two shells
# t1, t2 (hc ls order t5, t1, t2), each with its space and tab; the layout
# document puts A's pane on t5 and C's on t1, t2. The deploy clears hc, so the
# revive hands out t1, t2, t3: A lands on t1, an address C's pane held.
layout_revive_fixtures() {
  init_fixtures
  reuse_addresses
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  rm -f "$FIX/fixtures/hc/get/"*.json
  local a sp tb cwd
  while read -r a cwd sp tb; do
    jq -n --arg a "$a" --arg c "$cwd" --arg sp "$sp" --arg tb "$tb" \
      '{address:$a,cwd:$c,name:null,labels:{"herdr.space":$sp,"herdr.tab":$tb},
        foreground:{name:"bash",cwd:$c,argv:["bash"]}}' >"$FIX/fixtures/hc/get/$a.json"
  done <<'ROWS'
t5 /config/a spA tbA
t1 /config/c spC tbC1
t2 /config/c spC tbC2
ROWS
  jq -n '{terminals:[{address:"t5"},{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
  fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$(layout_doc t5 t1 t2)" 152
}
# layout_doc <A's terminal> <C's first> <C's second>
layout_doc() {
  jq -nc --arg a "$1" --arg c1 "$2" --arg c2 "$3" '{spaces:[
    {id:"spA",name:"",folder:"/config/a",color:"teal",tabs:[{id:"tbA",name:"",root:{id:"tbA",type:"row",
      children:[{id:"pA",type:"block",content:{terminal:$a}}]}}]},
    {id:"spC",name:"",folder:"/config/c",tabs:[
      {id:"tbC1",name:"",root:{id:"tbC1",type:"row",children:[{id:"pC1",type:"block",content:{terminal:$c1}}]}},
      {id:"tbC2",name:"",root:{id:"tbC2",type:"row",children:[{id:"pC2",type:"block",content:{terminal:$c2}}]}}]}]}'
}
stored_doc() { jq -c . "$FIX/fixtures/hc/docs/herdr-app.json" 2>/dev/null; }
connect_methods() { jq -sc 'map(.method)' "$FIX/fixtures/hc/connect.log" 2>/dev/null; }

echo "== revive rewrites the layout document to live addresses =="
layout_revive_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(stored_doc)" = "{\"value\":$(layout_doc t1 t2 t3),\"version\":153}" ] \
  && ok "alpha: A's pane on t1, C's panes on t2, t3, written at version 153" \
  || bad "alpha rc=$rc doc=$(stored_doc) out=$out"
[ "$(connect_methods)" = '["doc.get","doc.get","doc.set"]' ] \
  && [ "$(jq -sc '.[2].params.version' "$FIX/fixtures/hc/connect.log")" = 152 ] \
  && ok "the write reads the version right before doc.set" || bad "connect.log: $(cat "$FIX/fixtures/hc/connect.log")"
printf '%s\n' "$out" | grep -q 'dev-box: herdr layout rewritten to live addresses (version 153)$' \
  && ok "the run log says the layout was rewritten" || bad "out=$out"

echo "== identity map: no doc.set =="
init_fixtures
reuse_addresses
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app \
  '{"spaces":[{"id":"sp11111111111111111111111111111111","name":"","folder":"/config/wt","tabs":[{"id":"tbA","name":"","root":{"id":"tbA","type":"row","children":[{"id":"pA","type":"block","content":{"terminal":"t1"}}]}}]}]}' 152
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(connect_methods)" = '["doc.get","doc.get"]' ] && [ "$(jq .version "$FIX/fixtures/hc/docs/herdr-app.json")" = 152 ] \
  && ! printf '%s\n' "$out" | grep -q 'herdr layout' \
  && ok "t1 came back as t1: the snapshot read and the pre-write read, nothing written" \
  || bad "identity rc=$rc connect=$(connect_methods) out=$out"

echo "== one doc.set conflict re-reads and retries once =="
layout_revive_fixtures
echo 1 >"$FIX/fixtures/hc/doc_set_races"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(connect_methods)" = '["doc.get","doc.get","doc.set","doc.get","doc.set"]' ] \
  && [ "$(stored_doc)" = "{\"value\":$(layout_doc t1 t2 t3),\"version\":154}" ] \
  && ! printf '%s\n' "$out" | grep -q 'revive error' \
  && ok "conflict once: re-read at 153, written at 154" \
  || bad "retry rc=$rc connect=$(connect_methods) doc=$(stored_doc) out=$out"

echo "== a second conflict is a revive error line and the run completes =="
layout_revive_fixtures
echo 2 >"$FIX/fixtures/hc/doc_set_races"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(connect_methods)" = '["doc.get","doc.get","doc.set","doc.get","doc.set"]' ] \
  && [ "$(jq -c .value "$FIX/fixtures/hc/docs/herdr-app.json")" = "$(layout_doc t5 t1 t2)" ] \
  && printf '%s\n' "$out" | grep -q 'dev-box: revive error: herdr layout not rewritten: doc.set conflict after one retry: document "herdr-app" is at version 154, not 153$' \
  && printf '%s\n' "$out" | grep -q 'post-check' \
  && ok "second conflict: one error line, the document untouched, post-check still runs" \
  || bad "second conflict rc=$rc connect=$(connect_methods) doc=$(stored_doc) out=$out"

echo "== no layout document: the revive runs as before =="
for mode in null missing; do
  layout_revive_fixtures
  if [ "$mode" = null ]; then rm -rf "$FIX/fixtures/hc/docs"; else touch "$FIX/fixtures/hc/connect_fails"; fi
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && [ "$(grep -cx connect "$FIX/fixtures/hc/calls.log")" -eq 1 ] \
    && [ "$(grep -c '^run --bg' "$FIX/fixtures/hc/calls.log")" -eq 3 ] \
    && ! printf '%s\n' "$out" | grep -qE 'herdr layout (rewritten|not rewritten)' \
    && ok "$mode document: three relaunches, no layout write" \
    || bad "$mode rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"
done

echo "== post-check: every pane points at a terminal of its space =="
layout_revive_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'revive error' \
  && ! printf '%s\n' "$out" | grep -q 'MISSING' \
  && ok "alpha: no post-check error, N/N as before" \
  || bad "alpha post-check rc=$rc out=$out"

# A's terminal carries herdr.space=spX while the document puts its pane in spA.
layout_revive_fixtures
jq -c '.labels["herdr.space"]="spX"' "$FIX/fixtures/hc/get/t5.json" >"$FIX/t5.json" \
  && mv "$FIX/t5.json" "$FIX/fixtures/hc/get/t5.json"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
want='revive error: herdr layout pane pA at t1: space spA, terminal herdr.space spX'
[ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c 'revive error')" -eq 1 ] \
  && printf '%s\n' "$out" | grep -qx "$want" \
  && ! printf '%s\n' "$out" | grep -q 'MISSING' \
  && ok "forced mismatch: one error line with pane, address and both spaces; N/N unchanged" \
  || bad "mismatch rc=$rc out=$out"

echo "== post-check and matcher read labels in the {key,val} list shape =="
layout_revive_fixtures
touch "$FIX/fixtures/hc/labels_as_list"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -qE 'revive error|MISSING' \
  && [ "$(stored_doc)" = "{\"value\":$(layout_doc t1 t2 t3),\"version\":153}" ] \
  && ok "list labels: no false mismatch, N/N, the document follows the terminals" \
  || bad "list labels rc=$rc doc=$(stored_doc) out=$out"

layout_revive_fixtures
touch "$FIX/fixtures/hc/labels_as_list"
jq -c '.labels["herdr.space"]="spX"' "$FIX/fixtures/hc/get/t5.json" >"$FIX/t5.json" \
  && mv "$FIX/t5.json" "$FIX/fixtures/hc/get/t5.json"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c 'revive error')" -eq 1 ] \
  && printf '%s\n' "$out" | grep -qx "$want" \
  && ok "list labels: a real mismatch still names pane, address and both spaces" \
  || bad "list mismatch rc=$rc out=$out"
rm -f "$FIX/fixtures/hc/labels_as_list"

echo "== alpha: freed addresses go to space C, A/B/C panes follow their own terminals =="
# Before the upgrade A is t7, B t8 and C's agent pane t10; C also holds t1-t6 and
# t9. hc ls order makes the revive hand out t1..t10 so that t7, t8 and t10 go
# to C's other terminals and A, B, C's own come back as t3, t4, t6.
alpha_doc() { # <jq object: snapshot address -> address shown>
  jq -nc --argjson m "$1" '
    def tab($id; $t): {id:$id,name:"",root:{id:$id,type:"row",children:[{id:("p"+$id),type:"block",content:{terminal:($m[$t] // $t)}}]}};
    {spaces:[
      {id:"spA",name:"",folder:"/config/a",tabs:[tab("tbA";"t7")]},
      {id:"spB",name:"",folder:"/config/b",tabs:[tab("tbB";"t8")]},
      {id:"spC",name:"",folder:"/config/c",tabs:[tab("tbC10";"t10"),tab("tbC1";"t1"),tab("tbC2";"t2"),tab("tbC3";"t3"),
        tab("tbC4";"t4"),tab("tbC5";"t5"),tab("tbC6";"t6"),tab("tbC9";"t9")]}]}'
}
init_fixtures
reuse_addresses
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
alpha_ls='[]'
while read -r a cwd sp tb; do
  jq -n --arg a "$a" --arg c "$cwd" --arg sp "$sp" --arg tb "$tb" \
    '{address:$a,cwd:$c,name:null,labels:{"herdr.space":$sp,"herdr.tab":$tb},
      foreground:{name:"bash",cwd:$c,argv:["bash"]}}' >"$FIX/fixtures/hc/get/$a.json"
  alpha_ls="$(jq -c --arg a "$a" '. + [{address:$a}]' <<<"$alpha_ls")"
done <<'ROWS'
t1 /config/c spC tbC1
t2 /config/c spC tbC2
t7 /config/a spA tbA
t8 /config/b spB tbB
t3 /config/c spC tbC3
t10 /config/c spC tbC10
t4 /config/c spC tbC4
t5 /config/c spC tbC5
t6 /config/c spC tbC6
t9 /config/c spC tbC9
ROWS
jq -n --argjson t "$alpha_ls" '{terminals:$t}' >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$(alpha_doc '{}')" 152
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
alpha_map='{"t1":"t1","t2":"t2","t7":"t3","t8":"t4","t3":"t5","t10":"t6","t4":"t7","t5":"t8","t6":"t9","t9":"t10"}'
[ "$rc" -eq 0 ] && [ "$(jq -r '.labels["herdr.space"]' "$FIX/fixtures/hc/get/t7.json" "$FIX/fixtures/hc/get/t8.json" \
  "$FIX/fixtures/hc/get/t10.json" | sort -u)" = spC ] \
  && [ "$(jq -r '.labels["herdr.space"]' "$FIX/fixtures/hc/get/t3.json" "$FIX/fixtures/hc/get/t4.json" \
  "$FIX/fixtures/hc/get/t6.json" | tr '\n' ' ')" = "spA spB spC " ] \
  && ok "alpha: t7, t8, t10 now belong to space C; A, B, C's own are t3, t4, t6" \
  || bad "alpha fixture rc=$rc out=$out"
[ "$(stored_doc)" = "{\"value\":$(alpha_doc "$alpha_map"),\"version\":153}" ] \
  && ok "alpha: A -> t3, B -> t4, C -> t6, C's other panes in their tabs and order" \
  || bad "alpha doc=$(stored_doc)"
alpha_wrong="$(jq -r '.value.spaces[] | .id as $sp | .tabs[].root.children[].content.terminal | "\($sp) \(.)"' \
  "$FIX/fixtures/hc/docs/herdr-app.json" | while read -r sp t; do
    [ "$(jq -r '.labels["herdr.space"]' "$FIX/fixtures/hc/get/$t.json")" = "$sp" ] || echo "$sp:$t"
  done)"
[ -z "$alpha_wrong" ] && ! printf '%s\n' "$out" | grep -qE 'revive error|MISSING' \
  && ok "alpha: no pane points at a terminal of another space" \
  || bad "alpha wrong=$alpha_wrong out=$out"

# write_watcher_tick_deploy <record-rows-json>: writes watcher-tick-deploy.sh,
# an UPGRADE_DEPLOY_CMD for a recreate that the boot-time watcher ticks after and
# before the upgrade's own revive. It clears hc, then runs one real tick
# (docker/hc-resume-watcher.sh --once) on the same fake hc, with these rows as
# the resume record. The tick's log goes to watcher-tick.log.
write_watcher_tick_deploy() {
  jq -c '{rows:.}' <<<"$1" >"$FIX/watcher-record.json"
  cat >"$FIX/watcher-tick-deploy.sh" <<EOS
#!/usr/bin/env bash
"$FIX/clear-hc.sh" || exit 1
hold="$FIX/vol/.dev-server/hc-upgrade-hold"
saved="$FIX/watcher-hold.saved"
rm -f "\$saved"
[ ! -e "\$hold" ] || mv "\$hold" "\$saved"
restore_hold() { [ ! -e "\$saved" ] || mv "\$saved" "\$hold"; }
trap restore_hold EXIT
HC_RESUME_RECORD_FILE="$FIX/watcher-record.json" HC_RESUME_HC="$BIN/hc" HC_RESUME_HOME="$FIX" \\
  HC_RESUME_CORE_RUNNING=1 HC_RESUME_OUTLIVE=0 HC_REFRESH_LOCK_FILE="$FIX/hc-refresh-v2.lock" \\
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \\
  HC_RESUME_WATCHER_LIB="$DIR/docker/hc-resume-record.sh" \\
  bash "$DIR/docker/hc-resume-watcher.sh" --once --hold-file "$FIX/vol/.dev-server/hc-upgrade-hold" >"$FIX/watcher-tick.log" 2>&1
EOS
  chmod +x "$FIX/watcher-tick-deploy.sh"
}

echo "== a watcher tick before the revive: the revive restores the tab it dropped =="
# Two shells on t1 and t2, each on its own tab. The watcher's record holds only
# the first, so its tick brings back t1 and rewrites the document without the
# second tab. The revive brings the second back on t2: every address is as before.
two_tabs='{"spaces":[{"id":"spA","name":"work","folder":"/config/a","color":"teal","tabs":[
  {"id":"tbOne","name":"build","root":{"id":"tbOne","type":"row","children":[
    {"id":"pOne","type":"block","size":{"weight":2},"content":{"terminal":"t1"}}]}},
  {"id":"tbTwo","name":"logs","root":{"id":"tbTwo","type":"column","children":[
    {"id":"pTwo","type":"block","size":{"px":320},"content":{"terminal":"t2"}}]}}]}]}'
two_tabs="$(jq -c . <<<"$two_tabs")"
init_fixtures
reuse_addresses
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
for row in t1:tbOne t2:tbTwo; do
  jq -n --arg a "${row%:*}" --arg tb "${row#*:}" \
    '{address:$a,cwd:"/config/a",name:null,labels:{"herdr.space":"spA","herdr.tab":$tb},
      foreground:{name:"bash",cwd:"/config/a",argv:["bash"]}}' >"$FIX/fixtures/hc/get/${row%:*}.json"
done
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$two_tabs" 152
write_watcher_tick_deploy '[{"address":"t1","agent":"shell","cwd":"/config/a","argv":["bash"],
  "labels":{"herdr.space":"spA","herdr.tab":"tbOne"}}]'
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/watcher-tick-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
grep -qx 'hc-resume-watcher: herdr layout rewritten to live addresses (version 153)' "$FIX/watcher-tick.log" \
  && [ "$(jq -sc 'map(select(.method=="doc.set"))[0].params.value.spaces[0].tabs | map(.id)' "$FIX/fixtures/hc/connect.log")" = '["tbOne"]' ] \
  && ok "the watcher tick ran first and rewrote the document without the second tab" \
  || bad "tick log=$(cat "$FIX/watcher-tick.log") connect=$(cat "$FIX/fixtures/hc/connect.log")"
[ "$rc" -eq 0 ] && [ "$(stored_doc)" = "{\"value\":$two_tabs,\"version\":154}" ] \
  && ok "the core holds both tabs with the snapshot's ids, names, order and sizes" \
  || bad "watcher first rc=$rc doc=$(stored_doc) out=$out"
printf '%s\n' "$out" | grep -q 'dev-box: herdr layout rewritten to live addresses (version 154)$' \
  && ! printf '%s\n' "$out" | grep -qE 'revive error|MISSING' \
  && ok "the run logs the rewrite" || bad "out=$out"

echo "== the core already holds the result: no doc.set =="
layout_revive_fixtures
cat >"$FIX/rewritten-deploy.sh" <<EOS
#!/usr/bin/env bash
"$FIX/clear-hc.sh" || exit 1
printf '%s' '{"value":$(layout_doc t1 t2 t3),"version":153}' >"$FIX/fixtures/hc/docs/herdr-app.json"
EOS
chmod +x "$FIX/rewritten-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rewritten-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(connect_methods)" = '["doc.get","doc.get"]' ] \
  && [ "$(stored_doc)" = "{\"value\":$(layout_doc t1 t2 t3),\"version\":153}" ] \
  && ! printf '%s\n' "$out" | grep -qE 'herdr layout|revive error' \
  && ok "moved terminals, document already on the live addresses: read, not written" \
  || bad "already equal rc=$rc connect=$(connect_methods) doc=$(stored_doc) out=$out"

echo "== a conflict whose re-read equals the result: no second doc.set =="
layout_revive_fixtures
echo 1 >"$FIX/fixtures/hc/doc_set_races"
layout_doc t1 t2 t3 >"$FIX/fixtures/hc/doc_set_race_value"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(connect_methods)" = '["doc.get","doc.get","doc.set","doc.get"]' ] \
  && [ "$(stored_doc)" = "{\"value\":$(layout_doc t1 t2 t3),\"version\":153}" ] \
  && ! printf '%s\n' "$out" | grep -qE 'herdr layout|revive error' \
  && ok "the other writer wrote the result: one doc.set, no error" \
  || bad "conflict equal rc=$rc connect=$(connect_methods) doc=$(stored_doc) out=$out"
rm -f "$FIX/fixtures/hc/doc_set_race_value"

echo "== a failed doc.get right before the write is a revive error =="
layout_revive_fixtures
# A wrong space label: the post-check would report it, if it ran.
jq -c '.labels["herdr.space"]="spX"' "$FIX/fixtures/hc/get/t5.json" >"$FIX/t5.json" \
  && mv "$FIX/t5.json" "$FIX/fixtures/hc/get/t5.json"
cat >"$FIX/unreachable-deploy.sh" <<EOS
#!/usr/bin/env bash
"$FIX/clear-hc.sh" || exit 1
touch "$FIX/fixtures/hc/connect_fails"
EOS
chmod +x "$FIX/unreachable-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/unreachable-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -qE 'MISSING|herdr layout pane' \
  && printf '%s\n' "$out" | grep -q 'dev-box: revive error: herdr layout not rewritten: doc.get failed: connect: hc: cannot reach the core$' \
  && [ "$(jq -c .value "$FIX/fixtures/hc/docs/herdr-app.json")" = "$(layout_doc t5 t1 t2)" ] \
  && ok "failed read: the not-rewritten line, no post-check, N/N and exit code as before" \
  || bad "failed read rc=$rc doc=$(stored_doc) out=$out"
rm -f "$FIX/fixtures/hc/connect_fails"

echo "== docker fixture suite =="
fixture_rc=0
fixture_out="$(UPGRADE_DOCKER_TEST_FAKE=1 bash "$DIR/scripts/test-upgrade-docker.sh" 2>&1)" || fixture_rc=$?
echo "$fixture_out" | grep -q 'PASS=.*FAIL=0' && [ "$fixture_rc" -eq 0 ] \
  && ok "docker fixture suite passes" || bad "fixture rc=$fixture_rc out=${fixture_out##*$'\n'}"

echo "== snapshot and shared classify agree on one argv =="
# The snapshot stores the shared classification; the revive relaunches from it.
j="$(snap_build \
  c1 '{"address":"c1","foreground":{"argv":["claude","--resume","s1"],"cwd":"/x","name":"claude"},"labels":{}}' \
  c2 '{"address":"c2","foreground":{"argv":["claude","-p","hi"],"cwd":"/x","name":"claude"},"labels":{}}' \
  c3 '{"address":"c3","foreground":{"argv":["bash"],"cwd":"/x","name":"bash"},"labels":{}}')"
classes="$(jq -r '[.agents[] | "\(.address)=\(.source)/\(.mode)/\(.resume_id)"] | sort | join(" ")' <<<"$j")"
c1="$(jq -c '.agents[] | select(.address=="c1")' <<<"$j")"
hc_parts="$(hc_cmd "$j" "$c1" 0)"
[ "$classes" = 'c1=hc/tui/s1 c2=hc/print/null c3=hc_shell/shell/null' ] \
  && case "$hc_parts" in *' -- claude --resume s1') true ;; *) false ;; esac \
  && ok "snapshot and shared classify agree on one argv" || bad "classify classes=$classes hc=$hc_parts"

echo "== relaunch, fix command, and hc run argv agree =="
agent='{"address":"p1","cwd":"/wt","argv":["claude","-p","hi"],"labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"mode":"print","source":"hc","name":"review-1"}'
snap_json="$(jq -nc --argjson a "$agent" '{agents:[$a]}')"
relaunch="$(printf '%s' "$snap_json" | python3 "$DIR/scripts/lib/upgrade_snapshot.py" issues dev-box s dev \
  | jq -r '.[0].relaunch')"
hc_parts="$(hc_cmd "$snap_json" "$agent" 1)"
[ "$relaunch" = "docker exec -u dev -e HOME=/config dev-box $hc_parts" ] \
  && echo "$hc_parts" | grep -q -- '--label herdr.space=sp1 --label herdr.tab=tb1 --name review-1 ' \
  && ok "relaunch, fix command, and hc run argv agree" || bad "argv mismatch relaunch=$relaunch hc=$hc_parts"

echo "== snapshot stores terminal status state =="
j="$(snap_build t1 '{"address":"t1","status":{"state":"running"},"foreground":{"argv":["claude","--resume","s1"],"cwd":"/x","name":"claude"},"labels":{}}')"
echo "$j" | grep -q '"status": "running"' && ok "snapshot stores the terminal status state" || bad "status missing: $j"
j="$(snap_build t1 '{"address":"t1","foreground":{"argv":["claude","--resume","s1"],"cwd":"/x","name":"claude"},"labels":{}}')"
echo "$j" | grep -q '"status": ""' && ok "snapshot stores an empty status when the terminal has none" || bad "status not empty: $j"

echo "== snapshot stores herdr.space from an hc key/val label list =="
j="$(snap_build t1 '{"address":"t1","foreground":{"argv":["grok"],"cwd":"/wt","name":"grok"},"labels":[{"key":"herdr.space","val":"sp1"},{"key":"herdr.tab","val":"tb1"}]}')"
echo "$j" | python3 -c 'import json,sys
a=json.loads(sys.stdin.read())["agents"][0]["labels"]
assert a.get("herdr.space")=="sp1" and a.get("herdr.tab")=="tb1"' \
  && ok "snapshot stores herdr.space from an hc key/val label list" \
  || bad "key/val labels: $j"

echo "== snapshot stores herdr.space from a label object =="
j="$(snap_build t1 '{"address":"t1","foreground":{"argv":["grok"],"cwd":"/wt","name":"grok"},"labels":{"herdr.space":"sp1","herdr.tab":"tb1"}}')"
echo "$j" | python3 -c 'import json,sys
a=json.loads(sys.stdin.read())["agents"][0]["labels"]
assert a.get("herdr.space")=="sp1" and a.get("herdr.tab")=="tb1"' \
  && ok "snapshot stores herdr.space from a label object" \
  || bad "object labels: $j"

echo "== resume id is not a substring of a longer id =="
agent='{"cwd":"/wt","argv":["claude","--resume","ab"],"labels":{"herdr.space":"sp1"},"mode":"tui","source":"hc","resume_id":"ab","name":"claude"}'
snap_json="$(jq -nc --argjson a "$agent" '{agents:[$a]}')"
live_gets="$(jq -nc '
  {"t-live":{"foreground":{"argv":["claude","--resume","abcd"],"cwd":"/other","name":"claude"},
   "cwd":"/other","labels":{"herdr.space":"spX"}}}')"
rc=0
out="$(verify_nn "$snap_json" "$live_gets" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'ab' \
  && ok "resume id is not a substring of a longer id" || bad "rc=$rc out=$out"

echo "== resume id on another cwd is not back =="
agent='{"cwd":"/wt","argv":["claude","--resume","s1"],"labels":{"herdr.space":"sp1"},"mode":"tui","source":"hc","resume_id":"s1","name":"claude"}'
snap_json="$(jq -nc --argjson a "$agent" '{agents:[$a]}')"
live_gets="$(jq -nc '
  {"t-live":{"foreground":{"argv":["claude","--resume","s1"],"cwd":"/other","name":"claude"},
   "cwd":"/other","labels":{"herdr.space":"spX"}}}')"
rc=0
out="$(verify_nn "$snap_json" "$live_gets" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 's1' \
  && ok "resume id on another cwd is not back" || bad "rc=$rc out=$out"

echo "== exact resume id cwd and labels count as back =="
agent='{"cwd":"/wt","argv":["claude","--resume","s1"],"labels":{"herdr.space":"sp1"},"mode":"tui","source":"hc","resume_id":"s1","name":"claude"}'
snap_json="$(jq -nc --argjson a "$agent" '{agents:[$a]}')"
live_gets="$(jq -nc '
  {"t-live":{"name":"claude","foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"},
   "cwd":"/wt","labels":{"herdr.space":"sp1"}}}')"
rc=0
out="$(verify_nn "$snap_json" "$live_gets" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && ok "exact resume id cwd and labels count as back" || bad "rc=$rc out=$out"

echo "== live resume id is not launched twice =="
# The deploy brings the agent back unlabeled under a new address; the revive
# only adds the snapshot's labels to it.
init_fixtures
jq -n '{address:"t8",cwd:"/wt",name:null,labels:{"herdr.space":"spx","herdr.tab":"tbx"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"],pid:99}}' >"$FIX/fixtures/hc/get/t8.json"
jq -n '{terminals:[{address:"t8"}]}' >"$FIX/fixtures/hc/ls.json"
cat >"$FIX/deploy-unlabeled.sh" <<EOS
#!/usr/bin/env bash
jq -n '{address:"t9",cwd:"/wt",name:null,labels:{},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"]}}' >"$FIX/fixtures/hc/get/t9.json"
jq -n '{terminals:[{address:"t9"}]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-unlabeled.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-unlabeled.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && grep -qx 'label t9 herdr.space=spx' "$FIX/fixtures/hc/calls.log" \
  && grep -qx 'label t9 herdr.tab=tbx' "$FIX/fixtures/hc/calls.log" \
  && ok "live resume id is not launched twice" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

# same_cwd_revive <argv-a> <argv-b>: two unlabeled terminals on /config/wt, an
# upgrade whose deploy leaves nothing live; prints "<space> <tab>" per relaunch.
same_cwd_revive() {
  init_fixtures
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  local i=0 argv
  for argv in "$@"; do
    i=$((i + 1))
    jq -n --arg a "w$i" --arg argv "$argv" '($argv|split(" ")) as $v
      | {address:$a,cwd:"/config/wt",name:null,labels:{},status:{state:"idle"},
         foreground:{name:$v[0],cwd:"/config/wt",argv:$v}}' \
      >"$FIX/fixtures/hc/get/w$i.json"
  done
  jq -n '{terminals:[{address:"w1"},{address:"w2"}]}' >"$FIX/fixtures/hc/ls.json"
  local rc=0
  UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev >"$FIX/same-cwd.out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { echo "rc=$rc"; return; }
  grep '^run .*--cwd /config/wt -- ' "$FIX/fixtures/hc/calls.log" \
    | sed -E 's/.*--label herdr\.space=([^ ]+) --label herdr\.tab=([^ ]+) .*/\1 \2/'
}
# two_tabs_one_space <lines>: exactly two relaunches, one valid space id, two distinct valid tab ids.
two_tabs_one_space() {
  [ "$(grep -cE '^sp[0-9a-f]{32} tb[0-9a-f]{32}$' <<<"$1")" -eq 2 ] \
    && [ "$(cut -d' ' -f1 <<<"$1" | sort -u | grep -c .)" -eq 1 ] \
    && [ "$(cut -d' ' -f2 <<<"$1" | sort -u | grep -c .)" -eq 2 ]
}

echo "== two agents on one cwd revive with one space and two tabs =="
got="$(same_cwd_revive 'grok --resume s1' 'grok --resume s2')"
two_tabs_one_space "$got" \
  && ok "two agents on one cwd revive with one space and two tabs" \
  || bad "got=[$got] calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$(cat "$FIX/same-cwd.out")"

echo "== shell rows on one cwd share one space and two tabs =="
got="$(same_cwd_revive bash bash)"
two_tabs_one_space "$got" \
  && ok "shell rows on one cwd share one space and two tabs" \
  || bad "got=[$got] calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$(cat "$FIX/same-cwd.out")"

echo "== tab labels follow the snapshot layout document =="
# w1 sits in a nested split of document tab adopt:tb:t7, w2 floats in tab tbF,
# w3 already carries its own herdr.tab, w4 has no pane in the document, w5
# carries herdr.space spOther while its pane sits in a tab of adopt:sp:t7.
init_fixtures
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
doc_term() { # <addr> <cwd> <argv> <labels-json>
  jq -n --arg a "$1" --arg cwd "$2" --arg argv "$3" --argjson l "$4" '($argv|split(" ")) as $v
    | {address:$a,cwd:$cwd,name:null,labels:$l,status:{state:"idle"},
       foreground:{name:$v[0],cwd:$cwd,argv:$v}}' \
    >"$FIX/fixtures/hc/get/$1.json"
}
doc_term w1 /config/wt 'grok --resume s1' '{}'
doc_term w2 /config/wt 'grok --resume s2' '{}'
doc_term w3 /config/wt 'grok --resume s3' '{"herdr.tab":"tbKeep"}'
doc_term w4 /config/other 'grok --resume s4' '{}'
doc_term w5 /config/third 'grok --resume s5' '{"herdr.space":"spOther"}'
jq -n '{terminals:[{address:"w1"},{address:"w2"},{address:"w3"},{address:"w4"},{address:"w5"}]}' >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app '{"spaces":[{"id":"adopt:sp:t7","name":"","folder":"/config/wt","tabs":[
  {"id":"adopt:tb:t7","name":"","root":{"id":"adopt:tb:t7","type":"row","children":[
    {"id":"pM","type":"block","content":{"mod":"files","props":{"terminal":"w4"}}},
    {"id":"s1","type":"column","children":[{"id":"adopt:p:w1","type":"block","content":{"terminal":"w1"}},
      {"id":"pW3","type":"block","content":{"terminal":"w3"}},
      {"id":"pW5","type":"block","content":{"terminal":"w5"}}]}]}},
  {"id":"tbF","name":"","root":{"id":"tbF","type":"row","children":[],
    "floating":[{"id":"fW2","content":{"terminal":"w2"},"edge":"right"}]}}]}]}' 152
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log")"
run_of() { grep -- "-- grok --resume $1\$" <<<"$runs"; }
[ "$rc" -eq 0 ] && run_of s1 | grep -q -- '--label herdr\.space=adopt:sp:t7 --label herdr\.tab=adopt:tb:t7 ' \
  && ok "a terminal without herdr.tab takes the document tab that holds its pane" \
  || bad "w1 rc=$rc runs=$runs out=$out"
run_of s2 | grep -q -- '--label herdr\.space=adopt:sp:t7 --label herdr\.tab=tbF ' \
  && ok "a floating pane's terminal takes its document tab" || bad "w2 runs=$runs"
run_of s3 | grep -q -- '--label herdr\.tab=tbKeep ' \
  && ok "a terminal that carries herdr.tab keeps it" || bad "w3 runs=$runs"
run_of s4 | grep -Eq -- '--label herdr\.space=sp[0-9a-f]{32} --label herdr\.tab=tb[0-9a-f]{32} ' \
  && ok "a terminal with no pane in the document gets minted ids in the app's form" || bad "w4 runs=$runs"
run_of s5 | grep -Eq -- '--label herdr\.space=spOther --label herdr\.tab=tb[0-9a-f]{32} ' \
  && ok "a terminal whose herdr.space is not its document tab's space keeps it and gets a minted tab" \
  || bad "w5 runs=$runs"

# one_tab_spaces "<space> <tab> <terminal>"...: a document value, one space, tab and pane each.
one_tab_spaces() {
  printf '%s\n' "$@" | jq -Rsc '{spaces:[split("\n")[] | select(. != "") | split(" ") as [$sp,$tb,$t]
    | {id:$sp,name:"",folder:"/config",tabs:[{id:$tb,name:"",root:{id:$tb,type:"row",
        children:[{id:("p"+$tb),type:"block",content:{terminal:$t}}]}}]}]}'
}
# record_rows <address>...: the resume record rows of those doc_term terminals.
record_rows() {
  local a
  for a in "$@"; do
    jq -c '{address, agent:.foreground.name, session_id:.foreground.argv[-1], cwd, argv:.foreground.argv, labels}' \
      "$FIX/fixtures/hc/get/$a.json"
  done | jq -sc .
}
# live_labels_of <session>: "<herdr.space> <herdr.tab>" of each live terminal resuming it.
live_labels_of() {
  local a
  jq -r '.terminals[].address' "$FIX/fixtures/hc/ls.json" | while read -r a; do
    jq -r --arg s "$1" 'select(.foreground.argv[-1] == $s) | "\(.labels["herdr.space"]) \(.labels["herdr.tab"])"' \
      "$FIX/fixtures/hc/get/$a.json"
  done
}
# run_labels_of <session>: "<herdr.space> <herdr.tab>" of each hc run that resumed it.
run_labels_of() {
  grep -- "^run .* -- grok --resume $1\$" "$FIX/fixtures/hc/calls.log" \
    | sed -E 's/.*--label herdr\.space=([^ ]+) --label herdr\.tab=([^ ]+) .*/\1 \2/'
}

echo "== the upgrade gives a watcher-relaunched terminal its document tab =="
# The watcher brings back t11 (herdr.space only) and t12 (no labels) before the
# revive and mints what they lack. It has no record of t13, in t12's folder.
init_fixtures
reuse_addresses
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
doc_term t11 /config/a 'grok --resume s1' '{"herdr.space":"spA"}'
doc_term t12 /config/b 'grok --resume s2' '{}'
doc_term t13 /config/b 'grok --resume s3' '{}'
jq -n '{terminals:[{address:"t11"},{address:"t12"},{address:"t13"}]}' >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$(one_tab_spaces 'spA tbDocA t11' 'spB tbDocB t12')" 152
write_watcher_tick_deploy "$(record_rows t11 t12)"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/watcher-tick-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
grep -Eqx 'spA tb[0-9a-f]{32}' <<<"$(run_labels_of s1)" \
  && grep -Eqx 'sp[0-9a-f]{32} tb[0-9a-f]{32}' <<<"$(run_labels_of s2)" \
  && ok "the watcher tick relaunched first and minted the missing ids" \
  || bad "watcher runs s1=$(run_labels_of s1) s2=$(run_labels_of s2) log=$(cat "$FIX/watcher-tick.log")"
[ "$(live_labels_of s1)" = "spA tbDocA" ] \
  && ok "a terminal with herdr.space and no herdr.tab ends with the document tab" \
  || bad "space only got=[$(live_labels_of s1)] out=$out"
[ "$(live_labels_of s2)" = "spB tbDocB" ] && ! printf '%s\n' "$out" | grep -q 'revive error: herdr layout pane' \
  && ok "a terminal with neither label ends with the document's space and tab, no post-check line" \
  || bad "no labels got=[$(live_labels_of s2)] out=$out"
grep -Eqx 'spB tb[0-9a-f]{32}' <<<"$(run_labels_of s3)" \
  && ok "a row launched in the same folder shares the relabeled row's space" \
  || bad "same folder got=[$(run_labels_of s3)] out=$out"
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'MISSING' \
  && [ "$(grep -c '^run ' "$FIX/fixtures/hc/calls.log")" -eq 3 ] \
  && [ "$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")" -eq 3 ] \
  && ok "N/N counts the relabeled terminals: three terminals, none launched twice" \
  || bad "N/N rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"
[ "$(jq -c .value "$FIX/fixtures/hc/docs/herdr-app.json")" = "$(one_tab_spaces 'spA tbDocA t1' 'spB tbDocB t2')" ] \
  && ok "the document keeps its tabs on the watcher's addresses" \
  || bad "doc=$(stored_doc) out=$out"

echo "== the upgrade keeps a watcher-relaunched terminal's other labels =="
# The document puts each pane in another space and tab. t24 has no pane.
init_fixtures
reuse_addresses
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
doc_term t21 /config/c 'grok --resume s1' '{"herdr.space":"spC","herdr.tab":"tbOwn"}'
doc_term t22 /config/d 'grok --resume s2' '{"herdr.tab":"tbOwnOnly"}'
doc_term t23 /config/e 'grok --resume s3' '{"herdr.space":"spE"}'
doc_term t24 /config/f 'grok --resume s4' '{}'
jq -n '{terminals:[{address:"t21"},{address:"t22"},{address:"t23"},{address:"t24"}]}' >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$(one_tab_spaces 'spX tbX1 t21' 'spY tbX2 t22' 'spZ tbX3 t23')" 152
write_watcher_tick_deploy "$(record_rows t21 t22 t23 t24)"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/watcher-tick-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$(live_labels_of s1)" = "spC tbOwn" ] \
  && grep -Eqx 'sp[0-9a-f]{32} tbOwnOnly' <<<"$(live_labels_of s2)" \
  && grep -Eqx 'spE tb[0-9a-f]{32}' <<<"$(live_labels_of s3)" \
  && [ "$(live_labels_of s2)" = "$(run_labels_of s2)" ] && [ "$(live_labels_of s3)" = "$(run_labels_of s3)" ] \
  && ok "snapshot labels stay, and a tab in another space than herdr.space is not taken" \
  || bad "kept s1=$(live_labels_of s1) s2=$(live_labels_of s2) s3=$(live_labels_of s3) out=$out"
[ -n "$(run_labels_of s4)" ] && [ "$(live_labels_of s4)" = "$(run_labels_of s4)" ] \
  && ok "a terminal with no pane in the document keeps the watcher's labels" \
  || bad "no pane live=$(live_labels_of s4) run=$(run_labels_of s4) out=$out"
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'MISSING' && ! grep -q '^label ' "$FIX/fixtures/hc/calls.log" \
  && [ "$(grep -c '^run ' "$FIX/fixtures/hc/calls.log")" -eq 4 ] \
  && ok "no relabel and no second launch" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== the upgrade leaves each folder in one space =="
# Snapshot without herdr labels unless shown. The watcher records t31-t34, t36
# and t41. /config/wt, a worktree: only t31 has a pane. /config/b: t33 has spY,
# the panes of t34 and t35 are in other spaces. /config/c: no panes. /config/d:
# two panes in two spaces. /config/e: already split, the pane of t41's sibling
# t44 is in the second space.
init_fixtures
reuse_addresses
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
rm -f "$FIX/fixtures/hc/get/"*.json
touch "$FIX/fixtures/git_worktree"
doc_term t31 /config/wt 'grok --resume s1' '{}'
doc_term t32 /config/wt 'grok --resume s2' '{}'
doc_term t33 /config/b 'grok --resume s3' '{"herdr.space":"spY"}'
doc_term t34 /config/b 'grok --resume s4' '{}'
doc_term t35 /config/b 'grok --resume s5' '{}'
doc_term t36 /config/c 'grok --resume s6' '{}'
doc_term t37 /config/c 'grok --resume s7' '{}'
doc_term t38 /config/d 'grok --resume s8' '{}'
doc_term t39 /config/d 'grok --resume s9' '{}'
doc_term t41 /config/e 'grok --resume s11' '{"herdr.space":"spE1"}'
doc_term t43 /config/e 'grok --resume s13' '{"herdr.space":"spE2"}'
doc_term t44 /config/e 'grok --resume s14' '{}'
jq -n '{terminals:[("t31","t32","t33","t34","t35","t36","t37","t38","t39","t41","t43","t44") | {address:.}]}' \
  >"$FIX/fixtures/hc/ls.json"
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app "$(one_tab_spaces 'spX tbX1 t31' 'spX4 tbX4 t34' 'spX5 tbX5 t35' \
  'spD1 tbD1 t38' 'spD2 tbD2 t39' 'spE2 tbE4 t44')" 152
write_watcher_tick_deploy "$(record_rows t31 t32 t33 t34 t36 t41)"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/watcher-tick-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
read -r sp1 tb1 <<<"$(live_labels_of s1)"
[ "$sp1 $tb1" = "spX tbX1" ] && [ "$(live_labels_of s2)" = "spX $(run_labels_of s2 | cut -d' ' -f2)" ] \
  && [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'split across' \
  && ok "a relaunched terminal with no pane joins its sibling's document space and keeps its tab" \
  || bad "wt rc=$rc s1=$(live_labels_of s1) s2=$(live_labels_of s2) out=$out"
[ "$(live_labels_of s4)" = "spY $(run_labels_of s4 | cut -d' ' -f2)" ] \
  && ok "a relaunched terminal joins its sibling's snapshot space, not its pane's space and tab" \
  || bad "snapshot space s3=$(live_labels_of s3) s4=$(live_labels_of s4) run s4=$(run_labels_of s4) out=$out"
grep -Eqx 'spY tb[0-9a-f]{32}' <<<"$(live_labels_of s5)" \
  && ok "a launched row joins its folder's snapshot space, not its pane's space and tab" \
  || bad "launched s5=$(live_labels_of s5) out=$out"
read -r sp6 _ <<<"$(live_labels_of s6)"
grep -Eqx "$sp6 tb[0-9a-f]{32}" <<<"$(live_labels_of s7)" \
  && ok "a launched row joins the space its folder's relaunched terminal has" \
  || bad "live space s6=$(live_labels_of s6) s7=$(live_labels_of s7) out=$out"
[ "$(live_labels_of s8)" = "spD1 tbD1" ] && grep -Eqx 'spD1 tb[0-9a-f]{32}' <<<"$(live_labels_of s9)" \
  && ok "panes of one folder in two spaces: both rows take one" \
  || bad "two panes s8=$(live_labels_of s8) s9=$(live_labels_of s9) out=$out"
[ "$(live_labels_of s14)" = "spE2 tbE4" ] && [ "$(live_labels_of s11 | cut -d' ' -f1)" = spE1 ] \
  && [ "$(live_labels_of s13 | cut -d' ' -f1)" = spE2 ] \
  && ok "in a folder the snapshot had split, a row follows its pane and snapshot spaces stay" \
  || bad "split before s11=$(live_labels_of s11) s13=$(live_labels_of s13) s14=$(live_labels_of s14) out=$out"
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'MISSING' \
  && [ "$(grep -c '^run .* -- grok' "$FIX/fixtures/hc/calls.log")" -eq 12 ] \
  && ok "every row is back once" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== model id diff comes from app.db =="
mkdir -p "$FIX/bk-model"
printf 'id,adapter,state,label\nsess1,grok,running,\n' >"$FIX/bk-model/live-sessions.csv"
printf '{"agents":[]}\n' >"$FIX/bk-model/agents.json"
touch "$FIX/bk-model/app.db"
: >"$FIX/fixtures/sqlite.log"
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess1","process":{"pid":1}}]' >"$FIX/fixtures/kepler-sessions.json"
diff_out="$(run_revive_sessions "$FIX/bk-model" 2>&1)" || true
diff_ok=0
if echo "$diff_out" | grep -q model-old && echo "$diff_out" | grep -q model-live \
  && grep -q 'bk-model/app.db' "$FIX/fixtures/sqlite.log" \
  && grep -q 'kepler-server/data/app.db' "$FIX/fixtures/sqlite.log"; then
  diff_ok=1
fi
echo model-file >"$FIX/bk-model/kepler-model-id.txt"
diff_out2="$(run_revive_sessions "$FIX/bk-model" 2>&1)" || true
if [ "$diff_ok" -eq 1 ] && echo "$diff_out2" | grep -q model-old && echo "$diff_out2" | grep -q model-live \
  && ! echo "$diff_out2" | grep -q model-file; then
  ok "model id diff comes from app.db"
else
  bad "model diff out=$diff_out out2=$diff_out2 log=$(cat "$FIX/fixtures/sqlite.log" 2>/dev/null)"
fi

echo "== identical model ids say models identical =="
mkdir -p "$FIX/bk-identical"
printf 'id,adapter,state,label\nsess1,grok,running,\n' >"$FIX/bk-identical/live-sessions.csv"
printf '{"agents":[]}\n' >"$FIX/bk-identical/agents.json"
touch "$FIX/bk-identical/app.db"
: >"$FIX/fixtures/sqlite.log"
touch "$FIX/fixtures/kepler-running"
touch "$FIX/fixtures/kepler-models-identical"
printf '%s' '[{"id":"sess1","process":{"pid":1}}]' >"$FIX/fixtures/kepler-sessions.json"
ident_out="$(run_revive_sessions "$FIX/bk-identical" 2>&1)" || true
echo "$ident_out" | grep -q 'models identical' && ! echo "$ident_out" | grep -q 'MODEL DIFF' \
  && grep -q 'bk-identical/app.db' "$FIX/fixtures/sqlite.log" \
  && grep -q 'kepler-server/data/app.db' "$FIX/fixtures/sqlite.log" \
  && ok "identical model ids say models identical" || bad "ident out=$ident_out log=$(cat "$FIX/fixtures/sqlite.log" 2>/dev/null)"

echo "== revive starts kepler-server with the session environment =="
setup_kepler_start
write_kepler_session_env
rc=0
start_out="$(run_revive_sessions "$FIX/bk-kepler-start" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qx 'DEV_ENV_PROVIDER=file-provider' "$FIX/fixtures/kepler-start.env" \
  && grep -qx 'DEV_ENV_MODEL=file-model' "$FIX/fixtures/kepler-start.env" \
  && grep -qx 'OPENAI_API_KEY=file-openai-key' "$FIX/fixtures/kepler-start.env" \
  && grep -qx 'CLAUDE_CODE_OAUTH_TOKEN=file-oauth-token' "$FIX/fixtures/kepler-start.env" \
  && grep -qx 'HOME=/config' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^DEVSERVER_' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^KEEP_ME=' "$FIX/fixtures/kepler-start.env" \
  && ! grep -Eq 'container-custom-secret|container-extra-secret|file-custom-secret|file-extra-secret' "$FIX/fixtures/kepler-start.env" \
  && ! grep -Eq 'container-custom-secret|container-extra-secret|file-openai-key|file-oauth-token' "$FIX/fixtures/docker.log" \
  && ! grep -Eq 'container-custom-secret|container-extra-secret|file-openai-key|file-oauth-token' <<<"$start_out" \
  && grep -q '^--reuid=2100 --regid=2101 --clear-groups env HOME=/config ' "$FIX/fixtures/setpriv.log" \
  && ! grep -qx 'log-existed' "$FIX/fixtures/setpriv.log" \
  && grep -Fqx "argv=$FIX/kepler-server/bin/node $FIX/kepler-server/server/index.js --host 127.0.0.1 --port 0 --data-dir $FIX/kepler-server/data --adopt-login-path" "$FIX/fixtures/kepler-start.meta" \
  && [ -f "$FIX/kepler-server/data/manual-start.log" ]; then
  ok "revive starts kepler-server with the session environment"
else
  bad "rc=$rc env=$(tr '\n' '|' <"$FIX/fixtures/kepler-start.env" 2>/dev/null) setpriv=$(tr '\n' '|' <"$FIX/fixtures/setpriv.log" 2>/dev/null) meta=$(cat "$FIX/fixtures/kepler-start.meta" 2>/dev/null) out=$start_out"
fi

echo "== revive filters DEVSERVER_* lines from the session env file =="
setup_kepler_start
printf '%s\n' 'DEV_ENV_PROVIDER=openai' \
  'DEVSERVER_CUSTOM_TOKEN=file-custom-secret' \
  'DEVSERVER_CUSTOM=file-extra-secret' >"$FIX/kepler-env"
chmod 600 "$FIX/kepler-env"
rc=0
start_out="$(run_revive_sessions "$FIX/bk-kepler-start" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && grep -qx 'DEV_ENV_PROVIDER=openai' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^DEVSERVER_' "$FIX/fixtures/kepler-start.env" \
  && ! grep -Eq 'file-custom-secret|file-extra-secret' "$FIX/fixtures/kepler-start.env" \
  && ! grep -Eq 'file-custom-secret|file-extra-secret' "$FIX/fixtures/docker.log" \
  && ! grep -Eq 'file-custom-secret|file-extra-secret' <<<"$start_out" \
  && grep -q '^--reuid=2100 --regid=2101 --clear-groups env HOME=/config ' "$FIX/fixtures/setpriv.log" \
  && ok "revive filters DEVSERVER_* lines from the session env file" \
  || bad "rc=$rc env=$(tr '\n' '|' <"$FIX/fixtures/kepler-start.env" 2>/dev/null) out=$start_out"

echo "== revive starts kepler-server without the session env file =="
setup_kepler_start
rm -f "$FIX/kepler-env"
rc=0
start_out="$(run_revive_sessions "$FIX/bk-kepler-start" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && grep -qx 'KEEP_ME=container-keep' "$FIX/fixtures/kepler-start.env" \
  && grep -qx 'HOME=/config' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^DEVSERVER_' "$FIX/fixtures/kepler-start.env" \
  && ! grep -Eq 'container-custom-secret|container-extra-secret' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^DEV_ENV_PROVIDER=' "$FIX/fixtures/kepler-start.env" \
  && ! grep -q '^DEV_ENV_MODEL=' "$FIX/fixtures/kepler-start.env" \
  && grep -q '^--reuid=2100 --regid=2101 --clear-groups env HOME=/config ' "$FIX/fixtures/setpriv.log" \
  && ! grep -qx 'log-existed' "$FIX/fixtures/setpriv.log" \
  && grep -Fqx "argv=$FIX/kepler-server/bin/node $FIX/kepler-server/server/index.js --host 127.0.0.1 --port 0 --data-dir $FIX/kepler-server/data --adopt-login-path" "$FIX/fixtures/kepler-start.meta" \
  && [ -f "$FIX/kepler-server/data/manual-start.log" ] \
  && ok "revive starts kepler-server without the session env file" \
  || bad "rc=$rc env=$(tr '\n' '|' <"$FIX/fixtures/kepler-start.env" 2>/dev/null) setpriv=$(tr '\n' '|' <"$FIX/fixtures/setpriv.log" 2>/dev/null) out=$start_out"

echo "== running kepler-server is left alone by the revive =="
setup_kepler_start
touch "$FIX/fixtures/kepler-running"
rc=0
start_out="$(run_revive_sessions "$FIX/bk-kepler-start" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && ! grep -q '^exec -d' "$FIX/fixtures/docker.log" \
  && [ ! -e "$FIX/fixtures/kepler-start.env" ] \
  && [ ! -e "$FIX/kepler-server/data/manual-start.log" ] \
  && [ ! -s "$FIX/fixtures/setpriv.log" ] \
  && ok "running kepler-server is left alone by the revive" \
  || bad "rc=$rc docker=$(tr '\n' '|' <"$FIX/fixtures/docker.log" 2>/dev/null) setpriv=$(tr '\n' '|' <"$FIX/fixtures/setpriv.log" 2>/dev/null) out=$start_out"

echo "== revive builds its clean env through the refresh library helper =="
grep -qF 'dev_env_hc_refresh_env_pairs env_prefix' "$DIR/scripts/revive-sessions.sh" \
  && ! grep -qF 'while IFS= read -r -d "" pair' "$DIR/scripts/revive-sessions.sh" \
  && ok "revive builds its clean env through the refresh library helper" \
  || bad "revive-sessions.sh still assembles env pairs itself"

echo "== tmp handoff gates upgrade-instance without the ack =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/fixtures/tmp"
touch "$FIX/fixtures/enable_tmp_handoffs"
printf 'body' >"$FIX/fixtures/tmp/handoff-1.md"
unset DEVSERVER_ACK_UNREVIVABLE 2>/dev/null || true
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q '/tmp/handoff-1.md' \
  && ok "tmp handoff gates upgrade-instance without the ack" \
  || bad "gate rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== tmp handoff copies through upgrade-instance with the ack =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/fixtures/tmp" "$FIX/vol"
touch "$FIX/fixtures/enable_tmp_handoffs"
printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
export DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101
cat >"$FIX/deploy-noop.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/deploy-noop.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
hf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
[ "$rc" -eq 0 ] && [ -f "$hf" ] && [ "$(cat "$hf")" = handoff-body ] \
  && echo "$out" | grep -q '/tmp/handoff-1.md' \
  && echo "$out" | grep -q 'preupgrade-teststamp/tmp/handoff-1.md' \
  && ok "tmp handoff copies through upgrade-instance with the ack" \
  || bad "ack copy rc=$rc hf=$([ -f "$hf" ] && echo yes || echo no) out=$out"

echo "== tmp handoff copy reports both paths and is owned by the dev user =="
init_fixtures
mkdir -p "$FIX/fixtures/tmp" "$FIX/vol"
touch "$FIX/fixtures/enable_tmp_handoffs"
printf 'body' >"$FIX/fixtures/tmp/handoff-1.md"
export UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101 UPGRADE_NO_SUDO=1
export UPGRADE_TMP_ARGV=''
mkdir -p "$FIX/chownbin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\n' "$FIX/fixtures/chown.log" >"$FIX/chownbin/chown"
chmod +x "$FIX/chownbin/chown"
: >"$FIX/fixtures/chown.log"
copy_out="$(UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101 PATH="$FIX/chownbin:$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  issues="$(upgrade_report_unrevivable dev-box dev teststamp "{\"agents\":[]}")"
  upgrade_copy_tmp_files dev-box dev "'"$FIX/vol"'" teststamp "{\"agents\":[]}"
  printf "%s" "$issues"
')"
issues="$copy_out"
hf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
own="$(grep -cxF "2100:2101 $hf" "$FIX/fixtures/chown.log")"
handoff_ok=0
if echo "$issues" | python3 -c 'import json,sys
i=json.load(sys.stdin)
assert i and i[0].get("old")=="/tmp/handoff-1.md"
assert "preupgrade-teststamp/tmp/handoff-1.md" in i[0].get("new","")
' 2>/dev/null && [ -f "$hf" ]; then
  if [ "$own" -eq 1 ] && [ "$(cat "$hf")" = body ]; then handoff_ok=1; fi
fi
[ "$handoff_ok" -eq 1 ] \
  && ok "tmp handoff copy reports both paths and is owned by the dev user" \
  || bad "issues=$issues own=$own hf=$([ -f "$hf" ] && echo yes || echo no) chown=$(cat "$FIX/fixtures/chown.log")"

echo "== argv tmp paths strip trailing sentence punctuation =="
argv_paths="$(printf '%s' '{"agents":[{"argv":["claude","see /tmp/note.md. and `/tmp/notes.txt`, (/tmp/a.md);"]}]}' \
  | python3 "$DIR/scripts/lib/upgrade_snapshot.py" argv-tmp)"
[ "$argv_paths" = "$(printf '%s\n' /tmp/a.md /tmp/note.md /tmp/notes.txt)" ] \
  && ok "argv tmp paths strip trailing sentence punctuation" \
  || bad "argv paths=$argv_paths"

echo "== trailing-dot argv path copies the real file =="
init_fixtures
mkdir -p "$FIX/fixtures/tmp"
printf 'argv-body' >"$FIX/fixtures/tmp/argv-note.md"
argv_json='{"agents":[{"argv":["claude","read /tmp/argv-note.md."]}]}'
rc=0
copy_out="$(UPGRADE_NO_SUDO=1 UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101 PATH="$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  upgrade_copy_tmp_files dev-box dev "'"$FIX/vol"'" teststamp "$1"
' _ "$argv_json" 2>&1)" || rc=$?
af="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/argv-note.md"
[ "$rc" -eq 0 ] && [ -f "$af" ] && [ "$(cat "$af")" = argv-body ] \
  && ok "trailing-dot argv path copies the real file" \
  || bad "rc=$rc af=$([ -f "$af" ] && echo yes || echo no) out=$copy_out"

echo "== missing argv path is skipped without failing =="
init_fixtures
mkdir -p "$FIX/fixtures/tmp"
rm -f "$FIX/fixtures/tmp/no-such-note.md"
rc=0
copy_out="$(UPGRADE_NO_SUDO=1 PATH="$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  upgrade_copy_tmp_files dev-box dev "'"$FIX/vol"'" teststamp "$1"
' _ '{"agents":[{"argv":["claude","read /tmp/no-such-note.md"]}]}' 2>&1)" || rc=$?
mf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/no-such-note.md"
[ "$rc" -eq 0 ] && [ ! -e "$mf" ] \
  && echo "$copy_out" | grep -qF 'skipped missing /tmp path /tmp/no-such-note.md' \
  && ok "missing argv path is skipped without failing" \
  || bad "rc=$rc mf=$([ -e "$mf" ] && echo yes || echo no) out=$copy_out"

echo "== tmp copy checks the dest through sudo =="
init_fixtures
mkdir -p "$FIX/fixtures/tmp" "$FIX/rootstat-bin"
printf 'body' >"$FIX/fixtures/tmp/handoff-1.md"
touch "$FIX/fixtures/enable_tmp_handoffs"
cat >"$FIX/rootstat-bin/sudo" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  test)
    printf '%s\n' "$3" >>"$ROOTSTAT_TEST_LOG"
    grep -qxF "$3" "$ROOTSTAT_COPY_LOG" && exit 0 || exit 1 ;;
  mkdir|chown) exit 0 ;;
  docker)
    shift
    if [ "${1:-}" = cp ]; then
      "$REAL_DOCKER" "$@" || exit $?
      for a in "$@"; do last="$a"; done
      printf '%s\n' "$last" >>"$ROOTSTAT_COPY_LOG"
      exit 0
    fi
    exec "$REAL_DOCKER" "$@"
    ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$FIX/rootstat-bin/sudo"
: >"$FIX/rootstat-copy.log"
: >"$FIX/rootstat-test.log"
rc=0
copy_out="$(UPGRADE_NO_SUDO=0 UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101 \
  ROOTSTAT_TEST_LOG="$FIX/rootstat-test.log" ROOTSTAT_COPY_LOG="$FIX/rootstat-copy.log" \
  REAL_DOCKER="$BIN/docker" PATH="$FIX/rootstat-bin:$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  upgrade_copy_tmp_files dev-box dev "'"$FIX/vol-named"'" teststamp "{\"agents\":[]}"
' 2>&1)" || rc=$?
nf="$FIX/vol-named/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
[ "$rc" -eq 0 ] && [ ! -f "$nf" ] \
  && grep -qxF "$nf" "$FIX/rootstat-copy.log" \
  && grep -qxF "$nf" "$FIX/rootstat-test.log" \
  && ok "tmp copy checks the dest through sudo" \
  || bad "rc=$rc nf=$([ -f "$nf" ] && echo yes || echo no) out=$copy_out copy=$(cat "$FIX/rootstat-copy.log") test=$(cat "$FIX/rootstat-test.log")"

# shellcheck disable=SC1091
. "$DIR/scripts/lib/agent-upgrade.sh"

# Multi-instance host: each instance has its own dev user, hc terminals and git map.
# Fake docker refuses `exec -u` with a user that is not the instance's own.
M="$FIX/multi"
write_multi_fakes() {
  rm -rf "$M"; mkdir -p "$M/bin" "$M/inst"
  cat >"$M/bin/docker" <<EOF
#!/usr/bin/env bash
M='$M'
EOF
  cat >>"$M/bin/docker" <<'EOS'
echo "$*" >>"$M/docker.log"
case "${1:-}" in
  ps) [ -f "$M/ps-empty" ] || for d in "$M"/inst/*/; do echo "$(basename "$d") dev-server:1.16.0"; done ;;
  inspect)
    c="${!#}"
    [ -f "$M/inst/$c/user" ] || exit 1
    printf 'PATH=/usr/bin\nDEVSERVER_USER=%s\nHOME=/config\n' "$(cat "$M/inst/$c/user")" ;;
  exec)
    shift; u=
    while [ $# -gt 0 ]; do
      case "$1" in -u) u="$2"; shift 2 ;; -e) shift 2 ;; *) break ;; esac
    done
    c="$1"; shift
    [ "$u" = "$(cat "$M/inst/$c/user")" ] || { echo "unable to find user $u: no matching entries in passwd file" >&2; exit 126; }
    case "$1" in
      hc) shift; HC_INST="$M/inst/$c" exec "$M/bin/hc" "$@" ;;
      git)
        main="$(awk -v c="$3" '$1 == c { print $2 }' "$M/inst/$c/gitmap" 2>/dev/null)"
        [ -n "$main" ] || exit 128
        echo "$main/.git" ;;
    esac ;;
esac
exit 0
EOS
  # Like hc 0.1.23: a name is unique among live terminals, and kill ends one.
  cat >"$M/bin/hc" <<'EOS'
#!/usr/bin/env bash
case "$1" in
  ls) cat "$HC_INST/ls.json" ;;
  get) cat "$HC_INST/get/$2.json" ;;
  kill)
    echo "kill $2" >>"$HC_INST/runs.log"
    jq --arg a "$2" '.terminals |= map(select(.address != $a))' "$HC_INST/ls.json" >"$HC_INST/ls.tmp"
    mv "$HC_INST/ls.tmp" "$HC_INST/ls.json" ;;
  run)
    shift; echo "run $*" >>"$HC_INST/runs.log"
    name=; prev=
    for a in "$@"; do [ "$prev" = --name ] && name="$a"; [ "$a" = -- ] && break; prev="$a"; done
    if [ -n "$name" ]; then
      for t in $(jq -r '.terminals[].address' "$HC_INST/ls.json"); do
        if [ "$(jq -r '.name // ""' "$HC_INST/get/$t.json")" = "$name" ]; then
          echo "{\"error\":{\"kind\":\"name_taken\"}}"; exit 1
        fi
      done
    fi
    jq '.terminals += [{address:"tnew"}]' "$HC_INST/ls.json" >"$HC_INST/ls.tmp"
    mv "$HC_INST/ls.tmp" "$HC_INST/ls.json"
    echo tnew ;;
esac
EOS
  chmod +x "$M/bin/docker" "$M/bin/hc"
}
# mk_inst <name> <user>
mk_inst() {
  mkdir -p "$M/inst/$1/get"; printf '%s' "$2" >"$M/inst/$1/user"
  jq -n '{terminals:[]}' >"$M/inst/$1/ls.json"
}
# add_term <inst> <addr> <cwd> <argv-json> <labels-json> [name]
add_term() {
  jq -n --arg a "$2" --arg cwd "$3" --argjson argv "$4" --argjson labels "$5" --arg n "${6:-}" \
    '{address:$a,cwd:$cwd,name:(if $n == "" then null else $n end),labels:$labels,
      foreground:{name:($argv[0]),cwd:$cwd,argv:$argv}}' >"$M/inst/$1/get/$2.json"
  jq --arg a "$2" '.terminals += [{address:$a}]' "$M/inst/$1/ls.json" >"$M/inst/$1/ls.tmp"
  mv "$M/inst/$1/ls.tmp" "$M/inst/$1/ls.json"
}
run_multi_postcheck() {
  ( UPGRADE_LIB_DIR="$DIR/scripts/lib" UPGRADE_NO_SUDO=1 UPGRADE_INSTANCES_BASE="$M/none" \
      PATH="$M/bin:$PATH" upgrade_run_herdr_postcheck dev-box dev )
}
three_instances() {
  write_multi_fakes
  mk_inst box-a alice; mk_inst dev-box dev; mk_inst box-c carol
  add_term dev-box t1 /config/d '["claude","--resume","d1"]' '{"herdr.space":"spD","herdr.tab":"tbD"}'
  add_term box-a t1 /config/a '["claude","--resume","a1"]' '{}'
  add_term box-c t1 /config/c '["grok"]' '{}'
}

# git_map <inst> <cwd main>...: what git -C <cwd> rev-parse answers in that instance.
git_map() {
  local inst="$1"; shift
  printf '%s\n' "$@" >"$M/inst/$inst/gitmap"
}

echo "== upgraded instance fails when an agent has no herdr.space =="
write_multi_fakes
mk_inst dev-box dev
git_map dev-box '/wt /repo' '/repo /repo'
add_term dev-box t1 /wt '["grok"]' '{}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: agent t1 missing herdr.space' \
  && ok "upgraded instance fails when an agent has no herdr.space" || bad "rc=$rc out=$out"

echo "== upgraded instance fails when the repo space is missing =="
write_multi_fakes
mk_inst dev-box dev
git_map dev-box '/wt /repo' '/repo /repo'
add_term dev-box t1 /wt '["bash"]' '{"herdr.space":"sp1"}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: missing repo space for main checkout /repo' \
  && ok "upgraded instance fails when the repo space is missing" || bad "rc=$rc out=$out"

echo "== upgraded instance fails when a worktree is split across space ids =="
write_multi_fakes
mk_inst dev-box dev
git_map dev-box '/wt /repo' '/repo /repo'
add_term dev-box r /repo '["bash"]' '{"herdr.space":"spR"}'
add_term dev-box a1 /wt '["grok"]' '{"herdr.space":"sp1"}'
add_term dev-box a2 /wt '["grok"]' '{"herdr.space":"sp2"}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: worktree /wt split across space ids' \
  && ok "upgraded instance fails when a worktree is split across space ids" || bad "rc=$rc out=$out"

echo "== herdr check reads labels in the {key,val} list shape =="
write_multi_fakes
mk_inst dev-box dev
git_map dev-box '/wt /repo' '/repo /repo'
add_term dev-box r /repo '["bash"]' '[{"key":"herdr.space","val":"spR"}]'
add_term dev-box a1 /wt '["grok"]' '[{"key":"herdr.space","val":"sp1"}]'
add_term dev-box a2 /wt '["grok"]' '[{"key":"herdr.space","val":"sp2"}]'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: worktree /wt split across space ids' \
  && ! echo "$out" | grep -q 'missing herdr.space\|missing repo space' \
  && ok "list labels: the split is found, no terminal reads as unlabeled" || bad "rc=$rc out=$out"

echo "== other instance missing repo space warns with the hc run fix =="
write_multi_fakes
mk_inst dev-box dev; mk_inst other-box carol
git_map dev-box '/repo /repo' '/wt /repo'
git_map other-box '/wt /repo' '/repo /repo'
add_term dev-box tr /repo '["bash"]' '{"herdr.space":"sp1"}'
add_term other-box t1 /wt '["bash"]' '{"herdr.space":"sp1"}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
line="$(echo "$out" | grep '^post-check warn: other-box: missing repo space for main checkout /repo')"
cmd="${line#* | }"
rm -f "$M/inst/other-box/runs.log"
[ "$rc" -eq 0 ] && [ "$cmd" != "$line" ] && PATH="$M/bin:$PATH" bash -c "$cmd" >/dev/null 2>&1 \
  && grep -Eqx 'run --bg --label herdr\.space=sp[0-9a-f]{32} --label herdr\.tab=tb[0-9a-f]{32} --cwd /repo -- bash' "$M/inst/other-box/runs.log" \
  && ok "other instance missing repo space warns with the hc run fix" || bad "rc=$rc out=$out"

echo "== other instance warns with the hc run fix and the run still exits 0 =="
write_multi_fakes
mk_inst dev-box dev; mk_inst other-box carol
git_map other-box '/wt /repo' '/repo /repo'
add_term other-box t9 /wt '["grok"]' '{}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q '^post-check warn: other-box: agent t9 missing herdr.space | .* hc run ' \
  && ! echo "$out" | grep -q '^post-check fail' \
  && ok "other instance warns with the hc run fix and the run still exits 0" || bad "rc=$rc out=$out"

echo "== plain shell without herdr.space is not a post-check failure =="
write_multi_fakes
mk_inst dev-box dev
add_term dev-box s1 /wt '["bash"]' '{}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q '^post-check ' && echo "$out" | grep -q 'post-check: read 1 instance(s)$' \
  && ok "plain shell without herdr.space is not a post-check failure" || bad "rc=$rc out=$out"

echo "== post-check reads the upgraded instance even when no listing names it =="
write_multi_fakes
mk_inst dev-box dev
add_term dev-box t1 /wt '["grok"]' '{}'
rc=0
touch "$M/ps-empty"
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: agent t1 missing herdr.space' \
  && ok "post-check reads the upgraded instance even when no listing names it" || bad "rc=$rc out=$out"

echo "== post-check reads every instance =="
three_instances
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(echo "$out" | grep -c '^post-check warn:')" -eq 2 ] \
  && echo "$out" | grep -q '^post-check warn: box-a: agent t1 missing herdr.space' \
  && echo "$out" | grep -q '^post-check warn: box-c: agent t1 missing herdr.space' \
  && ! echo "$out" | grep -q 'Traceback\|post-check fail' \
  && grep -q '^exec -u alice -e HOME=/config box-a hc ls --json$' "$M/docker.log" \
  && grep -q '^exec -u dev -e HOME=/config dev-box hc ls --json$' "$M/docker.log" \
  && grep -q '^exec -u carol -e HOME=/config box-c hc ls --json$' "$M/docker.log" \
  && ok "post-check reads every instance" || bad "rc=$rc out=$out log=$(cat "$M/docker.log")"

echo "== upgraded instance in the middle fails =="
three_instances
add_term dev-box t2 /config/d '["grok"]' '{}'
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: agent t2 missing herdr.space' \
  && [ "$(echo "$out" | grep -c '^post-check warn:')" -eq 2 ] \
  && ok "upgraded instance in the middle fails" || bad "rc=$rc out=$out"

echo "== split worktree warning has a fix command =="
write_multi_fakes
mk_inst dev-box dev; mk_inst box-c carol
printf '/config/wt /config/repo\n/config/repo /config/repo\n' >"$M/inst/box-c/gitmap"
add_term box-c r /config/repo '["bash"]' '{"herdr.space":"spR"}'
add_term box-c a1 /config/wt '["claude","--resume","x1"]' '{"herdr.space":"sp1","herdr.tab":"tb1"}'
add_term box-c a2 /config/wt '["bash"]' '{"herdr.space":"sp2","herdr.tab":"tb2"}' wtshell
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
line="$(echo "$out" | grep '^post-check warn: box-c: worktree /config/wt split across space ids')"
cmd="${line#* | }"
rm -f "$M/inst/box-c/runs.log"
[ "$rc" -eq 0 ] && [ "$cmd" != "$line" ] && PATH="$M/bin:$PATH" bash -c "$cmd" >/dev/null 2>&1 \
  && [ "$(cat "$M/inst/box-c/runs.log")" = "kill a2
run --bg --label herdr.space=sp1 --label herdr.tab=tb2 --name wtshell --cwd /config/wt -- bash" ] \
  && ok "split worktree warning has a fix command" \
  || bad "rc=$rc out=$out runs=$(cat "$M/inst/box-c/runs.log" 2>/dev/null)"

echo "== fix command runs as printed =="
write_multi_fakes
mk_inst dev-box dev; mk_inst box-c carol
printf '/config/wt /config/repo\n/config/repo /config/repo\n' >"$M/inst/box-c/gitmap"
add_term box-c r /config/repo '["bash"]' '{"herdr.space":"spR"}'
add_term box-c t1 /config/wt '["claude","--resume","s1"]' '{}' work
rc=0
out="$(run_multi_postcheck 2>&1)" || rc=$?
line="$(echo "$out" | grep '^post-check warn: box-c: agent t1 missing herdr.space')"
cmd="${line#* | }"
rm -f "$M/inst/box-c/runs.log"
[ "$rc" -eq 0 ] && [ "$cmd" != "$line" ] && case "$cmd" in 'docker exec -u carol -e HOME=/config box-c hc kill t1 && docker exec -u carol -e HOME=/config box-c hc run '*) true ;; *) false ;; esac \
  && ! echo "$cmd" | grep -q -- '--continue' \
  && PATH="$M/bin:$PATH" bash -c "$cmd" >/dev/null 2>&1 \
  && [ "$(sed -n 1p "$M/inst/box-c/runs.log")" = "kill t1" ] \
  && sed -n 2p "$M/inst/box-c/runs.log" | grep -Eqx 'run --bg --label herdr\.space=sp[0-9a-f]{32} --label herdr\.tab=tb[0-9a-f]{32} --name work --cwd /config/wt -- claude --resume s1' \
  && [ "$(jq -c '[.terminals[].address]' "$M/inst/box-c/ls.json")" = '["r","tnew"]' ] \
  && ok "fix command runs as printed" || bad "rc=$rc cmd=$cmd runs=$(cat "$M/inst/box-c/runs.log" 2>/dev/null)"

echo "== herdr check decides repo-space rows through the shared predicate =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

git_worktree = {
    "": "",
    "/repo": "/repo",
    "/wt": "/repo",
    "/repo-attach": "/repo-attach",
    "/wt-attach": "/repo-attach",
    "/repo-wt-only": "/repo-wt-only",
    "/wt-wt-only": "/repo-wt-only",
}
hc_gets = {
    "t1": {"name": "repo-shell", "labels": {"herdr.space": "spMain"},
           "foreground": {"name": "bash", "cwd": "/repo", "argv": ["bash"]}},
    "t2": {"name": "claude", "labels": {"herdr.space": "spWt"},
           "foreground": {"name": "claude", "cwd": "/wt", "argv": ["claude", "--resume", "s1"]}},
    "t3": {"name": "attacher", "labels": {"herdr.space": "spAttach"},
           "foreground": {"name": "hc", "cwd": "/repo-attach", "argv": ["hc", "attach", "t26"]}},
    "t4": {"name": "claude", "labels": {"herdr.space": "spWtAttach"},
           "foreground": {"name": "claude", "cwd": "/wt-attach", "argv": ["claude", "--resume", "s2"]}},
    "t5": {"name": "claude", "labels": {"herdr.space": "spWtOnly"},
           "foreground": {"name": "claude", "cwd": "/wt-wt-only", "argv": ["claude", "--resume", "s3"]}},
    "t6": {"name": "no-cwd", "labels": {"herdr.space": "spEmpty"}, "argv": ["bash"]},
    "t7": {"name": "outside", "labels": {"herdr.space": "spOut"},
           "foreground": {"name": "bash", "cwd": "/outside", "argv": ["bash"]}},
}
calls = []
results = []
real = r.is_repo_space_row


def spy(a, wt):
    result = real(a, wt)
    calls.append(a)
    results.append(result)
    return result


r.is_repo_space_row = spy
try:
    problems = r.herdr_check_instance("dev-box", hc_gets, git_worktree, "dev")
finally:
    r.is_repo_space_row = real

# Every terminal is classified by the helper on the normalized row shape:
# ordinary main-checkout row, worktree rows, attach row with herdr.space,
# no-cwd row (even with "" mapped in the git map), and non-repo cwd.
assert [a["cwd"] for a in calls] == [
    "/repo", "/wt", "/repo-attach", "/wt-attach", "/wt-wt-only", "", "/outside"
], calls
assert all(isinstance(a["labels"], dict) and isinstance(a["argv"], list) for a in calls), calls
assert results == [True, False, False, False, False, False, False], results
summaries = [p.split(" | ")[0] for p in problems]
assert summaries == [
    "dev-box: missing repo space for main checkout /repo-attach",
    "dev-box: missing repo space for main checkout /repo-wt-only",
], problems
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "herdr check decides repo-space rows through the shared predicate" \
  || bad "herdr check repo-space predicate: $got"

echo "== dry-run bare agent exits 30 without a volume write =="
init_fixtures
mkdir -p "$FIX/vol-empty"
export FIX_VOL_PATH="$FIX/vol-empty"
printf '%s\n' 'PID ARGS' '4100050 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
run_upgrade --dry-run .env.fake dev-box dev >/dev/null 2>&1 || rc=$?
unset FIX_VOL_PATH
[ ! -d "$FIX/vol-empty/.dev-server" ] && [ "$rc" -eq 30 ] \
  && ok "dry-run bare agent exits 30 without a volume write" || bad "rc=$rc vol=$(ls -la "$FIX/vol-empty" 2>/dev/null)"

echo "== dry-run runs the post-check =="
init_fixtures
write_record_deploy
jq '.labels = {}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t1.tmp" && mv "$FIX/t1.tmp" "$FIX/fixtures/hc/get/t1.json"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q '^post-check fail: dev-box: agent t1 missing herdr.space' \
  && [ ! -s "$FIX/deploy.record" ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "dry-run runs the post-check" || bad "dry-run post-check rc=$rc out=$out"

echo "== upgrade runs the post-check after the revive =="
init_fixtures
jq '.labels = {}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t1.tmp" && mv "$FIX/t1.tmp" "$FIX/fixtures/hc/get/t1.json"
cat >"$FIX/deploy-keep.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/deploy-keep.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-keep.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && echo "$out" | grep -q 'post-check: read 2 instance(s)$' \
  && echo "$out" | grep -q '^post-check fail: dev-box: agent t1 missing herdr.space' \
  && ok "upgrade runs the post-check after the revive" || bad "rc=$rc out=$out"

echo "== deleted cwd refuses before deploy and names the path =="
init_fixtures
touch "$FIX/fixtures/missing_cwd"
jq -n --arg cwd "/gone/missing" \
  '{address:"t1",cwd:$cwd,name:"grok",labels:{"herdr.space":"sp1"},status:{state:"idle"},
    foreground:{name:"grok",cwd:$cwd,argv:["grok","--resume","s1"],pid:1}}' \
  >"$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 bash' >"$FIX/fixtures/docker-top.txt"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'cwd missing: /gone/missing' \
  && ok "deleted cwd refuses before deploy and names the path" \
  || bad "rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== unreadable Kepler stops before deploy =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/kepler-running"
printf '%s' '{"error":"x"}' >"$FIX/fixtures/kepler-sessions.json"
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'kepler-server: did not answer with a session list' \
  && ok "unreadable Kepler stops before deploy as busy" \
  || bad "unreadable Kepler rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== failed hc ls is busy before the snapshot =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/hc/ls_fails"
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc read failed: hc ls failed' \
  && ok "failed hc ls is busy before the snapshot" \
  || bad "hc ls fail rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== failed hc get is busy before the snapshot =="
init_fixtures
write_record_deploy
printf t1 >"$FIX/fixtures/hc/get_fail"
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc read failed: hc get t1 failed' \
  && ok "failed hc get is busy before the snapshot" \
  || bad "hc get fail rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== terminal that ends between hc ls and hc get still stops the snapshot =="
init_fixtures
write_record_deploy
printf '1 t1 ended' >"$FIX/fixtures/hc/get_fail_window"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'snapshot failed' \
  && ok "terminal that ends between hc ls and hc get still stops the snapshot" \
  || bad "rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== unknown live read mode fails instead of reading leniently =="
init_fixtures
modes=""
for mode in skip-ended ""; do
  rm -f "$FIX/unknown-mode.json"
  rc=0
  out="$(UPGRADE_NO_SUDO=1 HC_RESUME_CORE_RUNNING=1 PATH="$BIN:$PATH" bash -c '
    . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
    upgrade_write_live_gets dev-box dev "$1" "$2"
  ' _ "$FIX/unknown-mode.json" "$mode" 2>&1)" || rc=$?
  modes="$modes[$rc $out $([ -e "$FIX/unknown-mode.json" ] && echo written || echo none)]"
done
[ "$modes" = "[1 unknown live read mode: 'skip-ended' none][1 unknown live read mode: '' none]" ] \
  && [ ! -s "$FIX/fixtures/hc/calls.log" ] \
  && ok "unknown live read mode fails instead of reading leniently" \
  || bad "modes=$modes calls=$(cat "$FIX/fixtures/hc/calls.log")"

echo "== only strict-skip-ended leaves out a finished hc get body =="
init_fixtures
write_hc_term t1 /config/wt claude sp77777777777777777777777777777777 tb77777777 '["claude"]'
write_hc_term t2 /config/wt grok sp77777777777777777777777777777777 tb88888888 '["grok"]'
jq '.state = "finished"' "$FIX/fixtures/hc/get/t2.json" >"$FIX/t2.json" && mv "$FIX/t2.json" "$FIX/fixtures/hc/get/t2.json"
write_hc_live_fixture t1 t2
modes=""
for mode in lenient strict strict-skip-ended; do
  rm -f "$FIX/mode-read.json"
  rc=0
  UPGRADE_NO_SUDO=1 HC_RESUME_CORE_RUNNING=1 PATH="$BIN:$PATH" \
  UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" bash -c '
    . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
    upgrade_write_live_gets dev-box dev "$1" "$2"
  ' _ "$FIX/mode-read.json" "$mode" >/dev/null 2>&1 || rc=$?
  modes="$modes[$mode $rc $(jq -c '[to_entries[] | [.key, .value.state]]' "$FIX/mode-read.json" 2>/dev/null)]"
done
want='[lenient 0 [["t1",null],["t2","finished"]]][strict 0 [["t1",null],["t2","finished"]]]'
want="$want"'[strict-skip-ended 0 [["t1",null]]]'
[ "$modes" = "$want" ] \
  && ok "only strict-skip-ended leaves out a finished hc get body" \
  || bad "modes=$modes"

echo "== failed docker top is busy before the snapshot =="
init_fixtures
write_record_deploy
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100050 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
touch "$FIX/fixtures/docker_top_fails"
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: docker top failed' \
  && ok "failed docker top is busy before the snapshot" \
  || bad "docker top fail rc=$rc deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== failed docker inspect stops the snapshot =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/vol/.kepler-server/data"
touch "$FIX/vol/.kepler-server/data/app.db"
touch "$FIX/fixtures/docker_inspect_fails"
jq -n '[{"id":"sess1","adapterId":"grok","state":"idle","label":"x","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '42 grok agent stdio' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'docker inspect failed' \
  && [ ! -f "$bk/app.db" ] \
  && ok "failed docker inspect stops the snapshot" \
  || bad "inspect fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) app.db=$([ -f "$bk/app.db" ] && echo yes || echo no) out=$out"

echo "== failed app.db backup stops the snapshot =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/vol/.kepler-server/data"
touch "$FIX/vol/.kepler-server/data/app.db"
touch "$FIX/fixtures/sqlite_backup_fails"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '42 grok agent stdio' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'app.db backup failed' \
  && ok "failed app.db backup stops the snapshot" \
  || bad "app.db backup fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== missing sqlite3 with app.db present stops the snapshot =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/vol/.kepler-server/data"
touch "$FIX/vol/.kepler-server/data/app.db"
rm -f "$BIN/sqlite3"
nosql_path="$(upgrade_test_tool_path no-sqlite3)"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '42 grok agent stdio' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_TEST_PATH="$nosql_path" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'app.db backup failed' \
  && ! PATH="$nosql_path" sqlite3 --version >/dev/null 2>&1 \
  && ok "missing sqlite3 with app.db present stops the snapshot" \
  || bad "missing sqlite3 rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== upgrade wait and snapshot do not start a down hc core =="
init_fixtures
write_record_deploy
export HC_RESUME_CORE_RUNNING=0
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
ls_calls=$(grep -c '^ls --json$' "$FIX/fixtures/hc/calls.log" 2>/dev/null) || ls_calls=0
unset HC_RESUME_CORE_RUNNING
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] && [ "$ls_calls" -eq 0 ] \
  && echo "$out" | grep -q 'busy: hc core down' \
  && ok "upgrade wait does not start a down hc core and treats it as busy" \
  || bad "snapshot core-down rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) ls_calls=$ls_calls out=$out"

echo "== upgrade wait does not start a down hc core =="
init_fixtures
cat >"$FIX/core-down-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "DEPLOY RAN" >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/core_down"
exit 0
EOS
chmod +x "$FIX/core-down-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/core-down-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
wait_ls="$(awk '/^DEPLOY RAN/{p=1} p && /^ls --json$/{c++} END{print c+0}' "$FIX/fixtures/hc/calls.log" 2>/dev/null)"
[ -s "$FIX/deploy.record" ] && [ "${wait_ls:-0}" -eq 0 ] \
  && ok "upgrade wait does not start a down hc core" \
  || bad "wait core-down deploy=$(cat "$FIX/deploy.record" 2>/dev/null) wait_ls=${wait_ls:-0} out=$out"

echo "== busy check: idle and done hc agents are free =="
init_fixtures
write_hc_live_fixture t1 t2
write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-abc-1"]' 99 idle
write_hc_term t2 /config/wt grok sp11111111111111111111111111111111 tb22222222 '["grok","--resume","sess-def-2"]' '' done
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:' \
  && ok "idle and done hc agents pass the busy check" \
  || bad "idle/done rc=$rc out=$out"

echo "== busy check: no Kepler server is free =="
init_fixtures
write_hc_live_fixture t1
touch "$FIX/fixtures/kepler-no-port"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:.*kepler' \
  && ok "no port file means no Kepler and stays free" \
  || bad "no-port rc=$rc out=$out"

echo "== busy check: failed Kepler port check is busy =="
init_fixtures
write_hc_live_fixture t1
touch "$FIX/fixtures/kepler-port-check-fails"
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: kepler-server port check failed' \
  && ok "failed Kepler port check is busy, not no Kepler" \
  || bad "port check fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== busy check: port file without kepler-server process is free =="
init_fixtures
write_hc_live_fixture t1
printf '%s' '[{"id":"sess-running","adapterId":"grok","state":"running","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:.*kepler' \
  && ok "port file without a kepler-server process is free" \
  || bad "no-process rc=$rc out=$out"

echo "== busy check: terminal that ended in between is free =="
init_fixtures
printf '0 t1 ended' >"$FIX/fixtures/hc/get_fail_window"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:' \
  && ok "terminal ending between hc ls and hc get is free" \
  || bad "ended-between rc=$rc out=$out"

echo "== busy check: babysit-pr stage alone is free but unrevivable and needs the ack =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr"' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] && ! echo "$out" | grep -q 'busy:' \
  && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
  && echo "$out" | grep -q 'chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "babysit-pr stage alone passes the busy check but is unrevivable without the ack" \
  || bad "babysit alone rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$FIX/deploy.record" ] && ! echo "$out" | grep -q 'busy:' \
  && ok "babysit-pr stage proceeds with the ack" \
  || bad "babysit ack rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
unset DEVSERVER_ACK_UNREVIVABLE 2>/dev/null || true

echo "== busy check: babysit-pr descendant is free but still needs the ack =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr"' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --resume sess-babysit
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && ! echo "$out" | grep -q 'busy:' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-babysit' \
  && ok "babysit-pr descendant does not block the wait but is unrevivable" \
  || bad "babysit desc rc=$rc out=$out"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:' \
  && ok "babysit-pr descendant proceeds with the ack" \
  || bad "babysit ack rc=$rc out=$out"

echo "== busy check: conflicting babysit-pr title and name follows the launch.sh rule =="
for conflict_case in old-idle young old-growth; do
  init_fixtures
  write_record_deploy
  hc_chain_stage_get_body t1 /config/wt 501 implement-spec 100 \
    | jq '.labels.title = "chain #501: implement-spec" | .name = "chain-501-babysit-pr"
      | .status = {state:"idle"}' >"$FIX/fixtures/hc/get/t1.json"
  {
    hc_top_header
    hc_chain_launch_top_row 4100100 4100001 501
    hc_descendant_top_row 4100101 4100100 claude --resume sess-flow
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100; map_pid 4100101 101
  grow_host=""
  case "$conflict_case" in
    old-idle) write_proc_stat 4100101 0 2400 ;;
    young) write_proc_stat 4100101 0 300 ;;
    old-growth) start_proc_stat_growth 4100101 50 2400; grow_host=4100101 ;;
  esac
  rc=0
  if [ "$conflict_case" = old-idle ]; then
    out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
      run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
      && ok "conflicting babysit-pr title and name is free when old at 0 CPU ($conflict_case)" \
      || bad "conflict free rc=$rc out=$out"
  else
    out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
      run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
    [ -n "$grow_host" ] && stop_proc_stat_growth "$grow_host"
    [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
      && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
      && ok "conflicting babysit-pr title and name is busy ($conflict_case)" \
      || bad "conflict busy $conflict_case rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
  fi
done

echo "== busy check: babysit-pr stage is never busy through its launch tree =="
for bs_mode in terminal-title agent-skill shell-parent; do
  init_fixtures
  write_record_deploy
  if [ "$bs_mode" = terminal-title ]; then
    jq -n '{address:"t1",cwd:"/config/wt",name:"chain-501-babysit-pr",
      labels:{title:"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"},
      status:{state:"working"},
      foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-bs"],pid:101}}' \
      >"$FIX/fixtures/hc/get/t1.json"
  else
    jq -n '{address:"t1",cwd:"/config/wt",name:null,
      labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
      status:{state:"working"},
      foreground:{name:"claude",cwd:"/config/wt",
        argv:["claude","--resume","sess-bs","--add-dir","/skills/babysit-pr"],pid:101}}' \
      >"$FIX/fixtures/hc/get/t1.json"
  fi
  write_hc_live_fixture t1
  if [ "$bs_mode" = shell-parent ]; then
    {
      hc_top_header
      hc_chain_launch_top_row 4100099 4100001 501
      hc_chain_launch_top_row 4100100 4100099 501
      hc_descendant_top_row 4100101 4100100 claude --resume sess-bs --add-dir /skills/babysit-pr
    } >"$FIX/fixtures/docker-top.txt"
    map_pid 4100099 99; map_pid 4100100 100; map_pid 4100101 101
  else
    {
      hc_top_header
      hc_chain_launch_top_row 4100100 4100001 501
      hc_descendant_top_row 4100101 4100100 claude --resume sess-bs --add-dir /skills/babysit-pr
    } >"$FIX/fixtures/docker-top.txt"
    map_pid 4100100 100; map_pid 4100101 101
  fi
  rc=0
  out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
    && ok "babysit-pr stage is not busy ($bs_mode)" \
    || bad "babysit tree $bs_mode rc=$rc out=$out"
done

echo "== busy check: grill-with-spec is busy only while its hc status is working =="
for gstate in blocked none; do
  init_fixtures
  write_record_deploy
  if [ "$gstate" = none ]; then
    hc_chain_stage_get_body t1 /config/wt 501 grill-with-spec 100 \
      | jq 'del(.status)' >"$FIX/fixtures/hc/get/t1.json"
  else
    hc_chain_stage_get_body t1 /config/wt 501 grill-with-spec 100 \
      | jq --arg st "$gstate" '.status = {state:$st}' >"$FIX/fixtures/hc/get/t1.json"
  fi
  {
    hc_top_header
    hc_chain_launch_top_row 4100100 4100001 501
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100
  rc=0
  out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
    && ok "grill-with-spec waiting is not busy ($gstate)" \
    || bad "grill $gstate rc=$rc out=$out"
done
init_fixtures
write_record_deploy
hc_chain_stage_get_body t1 /config/wt 501 grill-with-spec 100 \
  | jq '.status = {state:"working"}' >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
  && ok "grill-with-spec working is busy" \
  || bad "grill working rc=$rc out=$out"

echo "== busy check: grill-with-spec with no hc terminal is recognized from its launcher prompt or skill path =="
for gcase in prompt path path-equals; do
  init_fixtures
  write_hc_live_fixture
  {
    hc_top_header
    hc_chain_launch_top_row 4100300 4100001 501
    case "$gcase" in
      prompt) hc_descendant_top_row 4100301 4100300 claude --resume sess-kbg "Run the grill-with-spec skill for this change" ;;
      path) hc_descendant_top_row 4100301 4100300 claude --resume sess-kbg --add-dir /skills/grill-with-spec ;;
      path-equals) hc_descendant_top_row 4100301 4100300 claude --resume sess-kbg --add-dir=/skills/grill-with-spec ;;
    esac
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100300 300; map_pid 4100301 301
  write_proc_stat 4100301 7 300
  write_record_deploy
  rc=0
  out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
    && ok "grill-with-spec with no hc terminal is free ($gcase)" \
    || bad "grill no hc $gcase rc=$rc out=$out"
done

echo "== busy check: grill-with-spec recognized from its argv on an hc terminal is busy only while working =="
for gstate in working blocked; do
  init_fixtures
  write_hc_term t1 /config/wt stage sp11111111111111111111111111111111 tb11111111 \
    '["bash","/opt/skillbook-chain-501/launch.sh"]' 100 "$gstate"
  write_hc_live_fixture t1
  {
    hc_top_header
    hc_chain_launch_top_row 4100100 4100001 501
    hc_descendant_top_row 4100101 4100100 claude --resume sess-grill "Run the grill-with-spec skill for this change"
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100; map_pid 4100101 101
  write_proc_stat 4100101 7 60
  write_record_deploy
  rc=0
  if [ "$gstate" = working ]; then
    out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
      run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
      && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
      && ok "grill-with-spec recognized from its argv is busy while working" \
      || bad "grill argv working rc=$rc out=$out"
  else
    out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
      run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
      && ok "grill-with-spec recognized from its argv is free while waiting on a person" \
      || bad "grill argv waiting rc=$rc out=$out"
  fi
done

echo "== busy check: a live print job with the grill launcher prompt is busy whatever its hc status =="
for pstate in working idle done none; do
  init_fixtures
  write_hc_live_fixture t1
  hc_get_body t1 /config/wt \
    '["claude","-p","--model","X","Run the grill-with-spec skill for spec #129"]' \
    '{"herdr.space":"sp1","herdr.tab":"tb1"}' "$pstate" \
    >"$FIX/fixtures/hc/get/t1.json"
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'busy: hc terminal t1: print job' \
    && ok "hc terminal print job with grill prompt is busy ($pstate)" \
    || bad "hc print grill $pstate rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done

echo "== busy check: a chain stage print job with the grill launcher prompt stays busy =="
for pstate in working idle done none; do
  init_fixtures
  hc_chain_stage_get_body t1 /config/wt 501 grill-with-spec 100 \
    >"$FIX/fixtures/hc/get/t1.json"
  if [ "$pstate" != none ]; then
    jq --arg st "$pstate" '.status = {state:$st}' \
      "$FIX/fixtures/hc/get/t1.json" >"$FIX/fixtures/hc/get/t1.json.tmp" \
      && mv "$FIX/fixtures/hc/get/t1.json.tmp" "$FIX/fixtures/hc/get/t1.json"
  fi
  write_hc_live_fixture t1
  {
    hc_top_header
    hc_chain_launch_top_row 4100100 4100001 501
    hc_descendant_top_row 4100101 4100100 claude -p --model X "Run the grill-with-spec skill for spec #129"
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100; map_pid 4100101 101
  write_proc_stat 4100101 0 2400
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
    && ok "chain stage print job with grill prompt is busy ($pstate)" \
    || bad "chain print grill $pstate rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done

echo "== busy check: a docker-top chain stage print job with the grill launcher prompt stays busy =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100300 4100001 501
  hc_descendant_top_row 4100301 4100300 claude -p --model X "Run the grill-with-spec skill for spec #129"
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100300 300; map_pid 4100301 301
write_proc_stat 4100301 0 2400
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: process 300: chain stage running' \
  && ok "docker-top chain stage print job with grill prompt is busy" \
  || bad "top print grill rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== busy check: babysit-pr started from Kepler under launch.sh is not busy =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100300 4100001 501
  hc_descendant_top_row 4100301 4100300 claude --resume sess-kbs "Run the babysit-pr skill for this PR"
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100300 300; map_pid 4100301 301
write_proc_stat 4100301 7 300
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "babysit-pr started from Kepler under launch.sh is not busy" \
  || bad "kepler babysit rc=$rc out=$out"

echo "== busy check: a stage prompt mentioning another stage does not free it =="
for stage_prompt in \
  "Run the implement-spec skill in this worktree. create-pr opens babysit-pr later" \
  "Run the implement-spec skill in this worktree. grill-with-spec did not run" \
  "create-pr opens babysit-pr later" \
  "Do this work first. Later, Run the babysit-pr skill for the PR." \
  "Do this work first. Later, Run the grill-with-spec skill for this change."; do
  for with_hc in no yes; do
    init_fixtures
    write_record_deploy
    if [ "$with_hc" = yes ]; then
      hc_chain_stage_get_body t1 /config/wt 501 implement-spec 100 >"$FIX/fixtures/hc/get/t1.json"
      write_hc_live_fixture t1
    else
      write_hc_live_fixture
    fi
    {
      hc_top_header
      hc_chain_launch_top_row 4100100 4100001 501
      hc_descendant_top_row 4100101 4100100 claude --resume sess-flow "$stage_prompt"
    } >"$FIX/fixtures/docker-top.txt"
    map_pid 4100100 100; map_pid 4100101 101
    write_proc_stat 4100101 7 60
    rc=0
    out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
      && echo "$out" | grep -q 'busy: .*chain stage running' \
      && ok "implement-spec stays busy ($with_hc hc): $stage_prompt" \
      || bad "stage mention $with_hc rc=$rc out=$out"
  done
done

echo "== busy check: a stage prompt names its own babysit-pr stage under launch.sh =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --resume sess-bs "Run the babysit-pr skill for the pull request"
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_proc_stat 4100101 7 60
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "babysit-pr launcher prompt under launch.sh is not busy" \
  || bad "babysit prompt rc=$rc out=$out"

echo "== busy check: a no-table agent tokenized launcher prompt names its babysit-pr stage =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 codex Run the babysit-pr skill for the pull request
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_proc_stat 4100101 7 60
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "codex tokenized babysit-pr launcher prompt under launch.sh is not busy" \
  || bad "codex babysit prompt rc=$rc out=$out"

echo "== busy check: a no-table agent tokenized grill-with-spec prompt follows the grill busy rule =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100300 4100001 501
  hc_descendant_top_row 4100301 4100300 codex Run the grill-with-spec skill for spec #129
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100300 300; map_pid 4100301 301
write_proc_stat 4100301 7 300
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "codex tokenized grill-with-spec prompt with no hc terminal is free" \
  || bad "codex grill prompt rc=$rc out=$out"

echo "== busy check: babysit-pr started from Kepler with an explicit skill path is not busy =="
for bs_path_argv in "--add-dir /skills/babysit-pr" "--add-dir=/skills/babysit-pr"; do
  init_fixtures
  write_hc_live_fixture
  {
    hc_top_header
    hc_chain_launch_top_row 4100300 4100001 501
    hc_descendant_top_row 4100301 4100300 claude --resume sess-kbs $bs_path_argv
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100300 300; map_pid 4100301 301
  write_proc_stat 4100301 7 300
  write_record_deploy
  rc=0
  out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
    && ok "babysit-pr started from Kepler with an explicit skill path is not busy ($bs_path_argv)" \
    || bad "kepler babysit path $bs_path_argv rc=$rc out=$out"
done

echo "== busy check: a bare stage word in argv does not identify a stage =="
for stage_argv in \
  "claude --resume s do this - babysit-pr later" \
  "claude --name babysit-pr" \
  "claude --name=babysit-pr" \
  "claude --add-dir babysit-pr"; do
  init_fixtures
  write_hc_live_fixture
  {
    hc_top_header
    hc_chain_launch_top_row 4100100 4100001 501
    hc_descendant_top_row 4100101 4100100 $stage_argv
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100; map_pid 4100101 101
  write_proc_stat 4100101 0 60
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'busy: process 100: chain stage running' \
    && ok "bare stage word in argv stays busy under the launch.sh rule ($stage_argv)" \
    || bad "bare stage argv $stage_argv rc=$rc out=$out"
done

echo "== busy check: a bare stage word in argv follows the launch.sh free rule =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --name babysit-pr
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_proc_stat 4100101 0 2400
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "bare stage word in argv is free when old at 0 CPU" \
  || bad "bare stage argv free rc=$rc out=$out"

echo "== busy check: agent argv stage recognition (option values and no-table prompts) =="
if python3 - "$DIR" <<'EOPY'
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1] + "/scripts/lib")
from upgrade_busy import _stage_from_argv

cases = [
    (["claude", "--name", "Run the babysit-pr skill"], None),
    (["claude", "--append-system-prompt", "Run the babysit-pr skill"], None),
    (["claude", "--name=Run the babysit-pr skill"], None),
    (["claude", "--append-system-prompt=Run the babysit-pr skill"], None),
    (["claude", "--resume", "sess", "Run the babysit-pr skill for this PR"], "babysit-pr"),
    (["claude", "--resume", "sess", "--add-dir", "/skills/babysit-pr"], "babysit-pr"),
    (["claude", "--resume", "sess", "--add-dir=/skills/grill-with-spec"], "grill-with-spec"),
    (["claude", "--resume", "sess", "Do this work first. Later, Run the babysit-pr skill for the PR."], None),
    (["claude", "--foo", "Run the babysit-pr skill"], None),
    (["claude", "--unknown", "Run the grill-with-spec skill for spec #129"], None),
    (["claude", "--foo", "--resume", "sess", "Run the babysit-pr skill"], None),
    (["claude", "--foo", "--append-system-prompt", "Run the babysit-pr skill"], "babysit-pr"),
    (["claude", "--foo", "value", "Run the babysit-pr skill"], "babysit-pr"),
    (["claude", "--foo=value", "Run the babysit-pr skill"], "babysit-pr"),
    (["codex", "Run", "the", "babysit-pr", "skill"], "babysit-pr"),
    (["codex", "Run", "the", "grill-with-spec", "skill", "for", "spec #129"], "grill-with-spec"),
    (["codex", "Run the babysit-pr skill for this PR"], "babysit-pr"),
    (["codex", "Please", "Run", "the", "babysit-pr", "skill"], None),
    (["codex", "--name", "Run the babysit-pr skill"], None),
    (["codex", "--name", "Run", "the", "babysit-pr", "skill"], None),
    (["codex", "--add-dir", "/skills/babysit-pr"], "babysit-pr"),
    (["codex", "--", "Run", "the", "babysit-pr", "skill"], "babysit-pr"),
    (["codex", "--model=gpt", "Run", "the", "babysit-pr", "skill"], "babysit-pr"),
]
mismatches = [
    (argv, have, want)
    for argv, want in cases
    for have in [_stage_from_argv(argv)]
    if have != want
]
if mismatches:
    print("mismatches:", mismatches)
    sys.exit(1)
EOPY
then ok "agent argv stage recognition"; else bad "agent argv stage recognition"; fi

echo "== busy check: empty status shell is free, agent and other foregrounds are busy =="
init_fixtures
write_hc_live_fixture t1
hc_plain_shell_get_body t1 /config/wt '{"herdr.space":"sp1","herdr.tab":"tb1"}' 99 \
  >"$FIX/fixtures/hc/get/t1.json"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && ok "empty status shell terminal is free" \
  || bad "empty shell rc=$rc out=$out"
init_fixtures
hc_set_status t1 none
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: hc terminal t1: state missing' \
  && ok "empty status agent terminal is busy" \
  || bad "empty agent rc=$rc out=$out"
init_fixtures
write_hc_live_fixture t1
write_hc_term t1 /config/wt vim sp11111111111111111111111111111111 tb11111111 '["vim"]' 99 none
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: hc terminal t1: state missing' \
  && ok "empty status non-shell non-agent foreground terminal is busy" \
  || bad "empty other rc=$rc out=$out"

echo "== busy check: launch.sh busy by agent age, CPU and matching hc working =="
for launch_case in old-idle old-unchanged young old-growth working suspended-old suspended-young outside-old-idle; do
  init_fixtures
  write_record_deploy
  grow_host=""
  if [ "$launch_case" = outside-old-idle ]; then
    write_hc_live_fixture
    {
      hc_top_header
      hc_chain_launch_top_row 4100200 4100001 501
      hc_descendant_top_row 4100201 4100200 claude --resume sess-out
    } >"$FIX/fixtures/docker-top.txt"
    map_pid 4100200 200; map_pid 4100201 201
    write_proc_stat 4100201 0 2400
  else
    hc_chain_stage_get_body t1 /config/wt 501 implement-spec 100 \
      | jq --arg st "$([ "$launch_case" = working ] && echo working || echo idle)" \
        '.status = {state:$st}' >"$FIX/fixtures/hc/get/t1.json"
    {
      hc_top_header
      hc_chain_launch_top_row 4100100 4100001 501
      hc_descendant_top_row 4100101 4100100 claude --resume sess-flow
    } >"$FIX/fixtures/docker-top.txt"
    map_pid 4100100 100; map_pid 4100101 101
    case "$launch_case" in
      old-idle|working) write_proc_stat 4100101 0 2400 ;;
      old-unchanged) write_proc_stat 4100101 50 2400 ;;
      young) write_proc_stat 4100101 0 300 ;;
      old-growth) start_proc_stat_growth 4100101 50 2400; grow_host=4100101 ;;
      suspended-old) write_proc_stat 4100101 50 2400 T ;;
      suspended-young) write_proc_stat 4100101 50 300 T ;;
    esac
  fi
  case "$launch_case" in
    old-idle|old-unchanged|suspended-old|outside-old-idle)
      rc=0
      out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
        run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
      [ -n "$grow_host" ] && stop_proc_stat_growth "$grow_host"
      [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
        && ok "launch.sh is free when old at 0 CPU ($launch_case)" \
        || bad "launch free $launch_case rc=$rc out=$out"
      ;;
    *)
      rc=0
      out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
        run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
      [ -n "$grow_host" ] && stop_proc_stat_growth "$grow_host"
      [ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
        && ok "launch.sh is busy ($launch_case)" \
        || bad "launch busy $launch_case rc=$rc out=$out"
      ;;
  esac
done

echo "== busy check: claude remote-control is free and relaunches with the same argv =="
sp="sp55555555555555555555555555555555"; tb="tb55555555"
rc_argv='["claude","remote-control","--name","rc-1","--spawn","worktree"]'
for rc_program in claude bash; do
  init_fixtures
  write_hc_term t1 /config/wt remote "$sp" "$tb" "$rc_argv" 99 none
  if [ "$rc_program" = bash ]; then
    jq '.foreground.name = "bash"' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t1.tmp" \
      && mv "$FIX/t1.tmp" "$FIX/fixtures/hc/get/t1.json"
  fi
  printf '%s\n' 'PID ARGS' '4100099 claude remote-control --name rc-1 --spawn worktree' >"$FIX/fixtures/docker-top.txt"
  map_pid 4100099 99
  write_record_deploy
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
  [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
    && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
    && grep -qF -- "--name remote --cwd /config/wt -- claude remote-control --name rc-1 --spawn worktree" <<<"$runs" \
    && ! grep -q -- '--continue' "$FIX/fixtures/hc/calls.log" \
    && ! printf '%s\n' "$out" | grep -q 'MISSING:' \
    && ok "remote-control is free, relaunches with the same argv, and N/N counts it ($rc_program)" \
    || bad "remote-control $rc_program rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"
done
watcher_row='{"address":"t1","agent":"claude","cwd":"/config/wt","labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"argv":["claude","remote-control","--name","rc-1","--spawn","worktree"]}'
printf '%s' "[$watcher_row]" >"$FIX/watcher-rc-rows.json"
watch_argv="$(printf '%s' "$watcher_row" | HC_RESUME_ALL_ROWS_FILE="$FIX/watcher-rc-rows.json" \
  python3 "$DIR/scripts/lib/hc_resume_watcher.py" hc-run-parts - \
  | jq -r '.argv | .[(index("--")+1):] | join(" ")')"
watch_typed="$(printf '%s' "$watcher_row" | HC_RESUME_ALL_ROWS_FILE="$FIX/watcher-rc-rows.json" \
  python3 "$DIR/scripts/lib/hc_resume_watcher.py" typed-command)"
want_rc="claude remote-control --name rc-1 --spawn worktree"
[ "$watch_argv" = "$want_rc" ] && [ "$watch_typed" = "$want_rc" ] \
  && ok "watcher relaunches remote-control with the same argv and no --continue" \
  || bad "watcher remote-control argv=[$watch_argv] typed=[$watch_typed]"

echo "== busy check: unrecognized remote-control argv stays busy =="
for rc_bad in '["claude","--unknown","remote-control"]' '["claude","--unknown","value","remote-control"]' '["claude","--unknown=1","remote-control"]'; do
  for status in idle done; do
    init_fixtures
    write_hc_term t1 /config/wt remote "$sp" "$tb" "$rc_bad" 99 "$status"
    printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
    write_record_deploy
    rc=0
    out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
      && echo "$out" | grep -q 'busy: hc terminal t1: remote-control' \
      && ok "unrecognized remote-control argv is busy ($rc_bad, $status)" \
      || bad "unrecognized remote-control $status $rc_bad rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
  done
done

echo "== busy check: remote-control child using CPU is busy, idle child is free and listed in the plan =="
init_fixtures
write_hc_term t1 /config/wt remote "$sp" "$tb" "$rc_argv" 99 none
{
  hc_top_header
  hc_descendant_top_row 4100099 4100001 claude remote-control --name rc-1 --spawn worktree
  hc_descendant_top_row 4100100 4100099 claude --print --sdk-url wss://example.invalid/session
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100099 99; map_pid 4100100 100
start_proc_stat_growth 4100100 50 2400
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
stop_proc_stat_growth 4100100
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc terminal t1: remote-control child running' \
  && ok "remote-control with a child using CPU is busy" \
  || bad "remote-control child busy rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
init_fixtures
write_hc_term t1 /config/wt remote "$sp" "$tb" "$rc_argv" 99 none
{
  hc_top_header
  hc_descendant_top_row 4100099 4100001 claude remote-control --name rc-1 --spawn worktree
  hc_descendant_top_row 4100100 4100099 claude --print --sdk-url wss://example.invalid/session
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100099 99; map_pid 4100100 100
write_proc_stat 4100100 50 2400
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(printf '%s\n' "$out" | sed -n 's/^plan: //p' | tail -n1)"
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && jq -e '.busy == false and (.busy_reasons | length) == 0
    and (.stops | any(.kind == "agent process" and .agent == "claude"))
    and (.cannot_come_back | any(.kind == "agent process"
      and ((.reasons | join(" ")) | contains("print job"))))' <<<"$plan" >/dev/null \
  && ok "remote-control with an idle child is free and the child is listed in the plan" \
  || bad "remote-control idle child rc=$rc plan=$plan out=$out"

echo "== busy check: one busy poll still leaves Kepler sessions JSON intact =="
init_fixtures
hc_set_status t1 working
printf 'idle' >"$FIX/fixtures/hc/flip_status_after_get"
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-idle","adapterId":"grok","state":"idle","label":"x","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100042 grok chat' \
  >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
rc=0
out="$(
  export WAIT_MAX=60 UPGRADE_NO_SUDO=1 UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_HC_SETTLE_SEC="$SETTLE_SEC"
  export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
  export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" HC_RESUME_CORE_RUNNING=1
  export UPGRADE_HOST_PROC="$FIX/proc" REPO="$DIR"
  PATH="$FIX/revive-bin:$(upgrade_test_tool_path)" bash -c '
    . "$1"; shift
    upgrade_wait_busy "$@"' _ "$DIR/scripts/lib/agent-upgrade.sh" \
    dev-box dev "$FIX/kepler-out.json" 2>&1
)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -qF 'busy: hc terminal t1: working' \
  && jq -e '.[0].id == "sess-idle"' "$FIX/kepler-out.json" >/dev/null 2>&1 \
  && grep -qx '60' "$FIX/fixtures/sleep.log" \
  && ok "a busy poll does not corrupt the Kepler sessions JSON" \
  || bad "busy poll rc=$rc kepler=$(cat "$FIX/kepler-out.json" 2>/dev/null) sleep=$(tr '\n' '|' <"$FIX/fixtures/sleep.log") out=$out"

echo "== busy check: hc working, blocked, missing and unknown states abort =="
for state_case in "working:working" "blocked:blocked" "error:state error" "none:state missing" "staring:state unknown (staring)"; do
  state="${state_case%%:*}"; want="${state_case#*:}"
  init_fixtures
  hc_set_status t1 "$state"
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'busy: hc terminal t1:' \
    && echo "$out" | grep -qF "$want" \
    && ok "hc state $state busy ($want)" \
    || bad "hc state $state rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done

echo "== busy check: live print jobs abort whatever their status =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  [ "$mode" = print ] || continue
  for status in idle done; do
    init_fixtures
    write_hc_live_fixture t1
    hc_get_body t1 /config/wt "$argv" '{"herdr.space":"sp1","herdr.tab":"tb1"}' "$status" \
      >"$FIX/fixtures/hc/get/t1.json"
    printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
    write_record_deploy
    rc=0
    out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
    [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
      && echo "$out" | grep -q 'busy: hc terminal t1: print job' \
      && ok "live print job busy ($status): $what" \
      || bad "print $status $what rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
  done
done < <(hc_print_job_cases)

echo "== busy check: print-looking TUI rows are not print jobs =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  [ "$mode" = tui ] || continue
  init_fixtures
  write_hc_live_fixture t1
  hc_get_body t1 /config/wt "$argv" '{"herdr.space":"sp1","herdr.tab":"tb1"}' idle \
    >"$FIX/fixtures/hc/get/t1.json"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -ne 10 ] && ! echo "$out" | grep -q 'print job' \
    && ok "print-looking TUI row is not busy as a print job: $what" \
    || bad "tui busy $what rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done < <(hc_print_job_cases)

echo "== busy check: shared process tree walks keep neighborhood semantics =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from upgrade_snapshot import ProcessTree

tree = ProcessTree([
    {"host_pid": 10, "pid": 1, "host_ppid": 5},
    {"host_pid": 11, "pid": 2, "host_ppid": 10},
    {"host_pid": 12, "pid": 3, "host_ppid": 11},
    {"host_pid": 20, "pid": 4, "host_ppid": 21},
    {"host_pid": 21, "pid": 5, "host_ppid": 20},
])
assert tree.ancestors_host(12) == [12, 11, 10]
assert tree.ancestors_host(10) == [10]
assert set(tree.descendants_host(10)) == {10, 11, 12}
assert tree.descendants_host(99) == []
assert tree.neighborhood_host(11) == {10, 11, 12}
assert tree.neighborhood_pids(11) == {1, 2, 3}
assert tree.ancestors_host(20) == [20, 21]
assert tree.descendants_host(20) == [20, 21]
assert tree.neighborhood_host(99) == set()
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "shared process tree walks keep neighborhood semantics" \
  || bad "process tree walks: $got"

echo "== busy check: chain stage in hc is busy =="
init_fixtures
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 implement-spec 100 >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc terminal t1: chain stage running' \
  && ok "chain stage found through hc is busy" \
  || bad "hc chain rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== busy check: chain stage outside hc is busy =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100200 4100001 fix-chain
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100200 200
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: process 200: chain stage running' \
  && echo "$out" | grep -q 'launch.sh' \
  && ok "chain stage found through docker top outside hc is busy" \
  || bad "top chain rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== chain stage outside hc is in the snapshot report and needs the ack =="
init_fixtures
write_hc_live_fixture
{
  hc_top_header
  hc_chain_launch_top_row 4100200 4100001 outside-chain
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100200 200
printf '[]' >"$FIX/fixtures/empty-kepler.json"
printf '%s' '{}' >"$FIX/fixtures/hc-empty-gets.json"
chain_json="$(
  UPGRADE_KEPLER_FILE="$FIX/fixtures/empty-kepler.json" \
  UPGRADE_HC_GETS_FILE="$FIX/fixtures/hc-empty-gets.json" \
  UPGRADE_DOCKER_TOP_FILE="$FIX/fixtures/docker-top.txt" \
  UPGRADE_CONTAINER_PID_4100200=200 UPGRADE_PROC_CWD_4100200=/config/wt \
    python3 "$DIR/scripts/lib/upgrade_snapshot.py" build dev-box teststamp
)"
[ "$(jq -r '[.counts.shells,.live_agents] | @tsv' <<<"$chain_json")" = $'1\t0' ] \
  && [ "$(jq -r '[.agents[] | select(.source == "other" and .mode == "shell") | .argv[1]] | .[0]' <<<"$chain_json")" = "/opt/skillbook-chain-outside-chain/launch.sh" ] \
  && ok "outside-hc chain stage is a snapshot shell row" \
  || bad "outside chain snapshot: $chain_json"
chain_issues="$(PATH="$FIX/bin:$PATH" UPGRADE_NO_SUDO=1 FIX="$FIX" bash -c '
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  upgrade_report_unrevivable dev-box dev teststamp "$1"' _ "$chain_json" 2>/dev/null)"
[ "$(jq -r '[.[] | select(.kind == "chain_stage")] | length' <<<"$chain_issues")" = 1 ] \
  && jq -e '.[] | select(.kind == "chain_stage") | .detail | contains("chain stage (not revived): bash /opt/skillbook-chain-outside-chain/launch.sh")' <<<"$chain_issues" >/dev/null \
  && ok "outside-hc chain stage is reported as an unrevivable chain stage" \
  || bad "outside chain issues: $chain_issues"
rc=0
out="$(PATH="$BIN:$PATH" FIX="$FIX" bash -c '
  . "'"$DIR"'/scripts/lib/deploy-snapshot-guard.sh"
  deploy_snapshot_settle_unrevivable dev-box "$1"' _ "$chain_issues" 2>&1)" || rc=$?
[ "$rc" -eq 50 ] && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived)' \
  && ok "outside-hc chain stage refuses without the ack" \
  || bad "outside chain no-ack rc=$rc out=$out"
rc=0
out="$(PATH="$BIN:$PATH" FIX="$FIX" DEVSERVER_ACK_UNREVIVABLE=dev-box bash -c '
  . "'"$DIR"'/scripts/lib/deploy-snapshot-guard.sh"
  deploy_snapshot_settle_unrevivable dev-box "$1"' _ "$chain_issues" 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'deploy: unrevivable: chain stage (not revived)' \
  && ok "outside-hc chain stage proceeds with the ack" \
  || bad "outside chain ack rc=$rc out=$out"
report="$(UPGRADE_HC_GETS_FILE="$FIX/fixtures/hc-empty-gets.json" \
  UPGRADE_DOCKER_TOP_FILE="$FIX/fixtures/docker-top.txt" UPGRADE_KEPLER_FILE="$FIX/fixtures/empty-kepler.json" \
  UPGRADE_CONTAINER_PID_4100200=200 \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" deploy-report dev-box)"
[ "$(jq -r '.chain_stages' <<<"$report")" = 1 ] \
  && ok "deploy report counts a chain stage outside hc" \
  || bad "deploy report chain: $report"

echo "== chain-stage rows are never revive rows or launchable argv =="
chain_row='{"address":"t1","cwd":"/wt","name":"chain-501-babysit-pr","labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"argv":["bash","/opt/skillbook-chain-501/launch.sh"],"mode":"shell","source":"hc_shell"}'
chain_snap_json="$(jq -nc --argjson r "$chain_row" '{agents:[$r]}')"
revive_rows="$(printf '%s' "$chain_snap_json" | UPGRADE_GIT_MAP='{}' \
  python3 "$DIR/scripts/lib/upgrade_revive.py" revive-rows rest)"
printf '%s' "$chain_snap_json" >"$FIX/chain-launch-snap.json"
: >"$FIX/chain-launch.out"
hc_rc=0
printf '%s' "$chain_row" | UPGRADE_SNAPSHOT_FILE="$FIX/chain-launch-snap.json" UPGRADE_HC_OUTLIVE=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" hc-cmd >"$FIX/chain-launch.out" 2>"$FIX/chain-launch.err" || hc_rc=$?
fb_rc=0
printf '%s' "$chain_row" | UPGRADE_SNAPSHOT_FILE="$FIX/chain-launch-snap.json" UPGRADE_HC_OUTLIVE=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd >"$FIX/chain-launch.fb" 2>/dev/null || fb_rc=$?
[ -z "$revive_rows" ] && [ "$hc_rc" -ne 0 ] && [ ! -s "$FIX/chain-launch.out" ] \
  && grep -q 'chain stage' "$FIX/chain-launch.err" \
  && [ "$fb_rc" -eq 4 ] && [ ! -s "$FIX/chain-launch.fb" ] \
  && ok "chain-stage rows are never selected, launched or given a snapshot fallback" \
  || bad "chain_launch revive=[$revive_rows] hc_rc=$hc_rc out=$(cat "$FIX/chain-launch.out") err=$(cat "$FIX/chain-launch.err") fb_rc=$fb_rc"

echo "== both N/N checks exclude chain-stage rows =="
chain_nn_snap="$(jq -nc --argjson chain "$chain_row" '{agents:[$chain,
  {address:"t2",cwd:"/wt",name:"claude",labels:{"herdr.space":"sp1","herdr.tab":"tb2"},
   argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"}]}')"
chain_nn_live="$(jq -nc '{"t8":{name:"claude",cwd:"/wt",labels:{"herdr.space":"sp1","herdr.tab":"tb2"},
  foreground:{cwd:"/wt",argv:["claude","--resume","s1"],name:"claude"}}}')"
rc_up=0; out_up="$(verify_nn "$chain_nn_snap" "$chain_nn_live" 2>&1)" || rc_up=$?
rc_dep=0; out_dep="$(UPGRADE_DEPLOY_VERIFY=1 verify_nn "$chain_nn_snap" "$chain_nn_live" 2>&1)" || rc_dep=$?
[ "$rc_up" -eq 0 ] && jq -e '.ok == true' <<<"$out_up" >/dev/null \
  && [ "$rc_dep" -eq 0 ] && jq -e '.ok == true' <<<"$out_dep" >/dev/null \
  && ok "upgrade and deploy N/N need no chain stage back" \
  || bad "chain nn upgrade=$rc_up/$out_up deploy=$rc_dep/$out_dep"
chain_nn_live_chain="$(jq -c '. + {"t9":{cwd:"/wt",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{cwd:"/wt",argv:["bash","/opt/skillbook-chain-501/launch.sh"],name:"bash"}}}' <<<"$chain_nn_live")"
rc_fresh=0; out_fresh="$(verify_nn "$chain_nn_snap" "$chain_nn_live_chain" 2>&1)" || rc_fresh=$?
[ "$rc_fresh" -eq 0 ] && jq -e '.ok == true' <<<"$out_fresh" >/dev/null \
  && ok "a freshly launched chain stage neither fails nor stands in for another row" \
  || bad "chain nn fresh rc=$rc_fresh out=$out_fresh"

echo "== full unacked upgrade: hc chain stage blocks before deploy (30) =="
init_fixtures
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 >"$FIX/fixtures/hc/get/t1.json"
write_hc_term t2 /config/wt claude sp1 tb22222222 '["claude","--resume","sess-abc-1"]' 101 idle
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100001 claude --resume sess-abc-1
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
  && echo "$out" | grep -q 'chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "unacked hc chain stage blocks the full upgrade (30)" \
  || bad "hc chain full no-ack rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== full acked upgrade: hc chain stage is never revived, N/N and layout drop it =="
fake_hc_doc_seed "$FIX/fixtures/hc" herdr-app '{"spaces":[{"id":"sp1","name":"","folder":"/config/wt","tabs":[{"id":"tb1","name":"","root":{"id":"tb1","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}},{"id":"p2","type":"block","content":{"terminal":"t2"}}]}}]}]}' 7
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
doc="$(jq -c '.value' "$FIX/fixtures/hc/docs/herdr-app.json" 2>/dev/null || true)"
panes="$(jq -r '[.spaces[].tabs[].root | .. | objects | select(.type? == "block") | .content.terminal] | join(",")' <<<"$doc" 2>/dev/null || true)"
[ "$rc" -eq 0 ] \
  && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && grep -q -- '-- claude --resume sess-abc-1$' <<<"$runs" \
  && ! grep -q 'launch.sh' "$FIX/fixtures/hc/calls.log" \
  && [ "$panes" = "t-run-1" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "acked full upgrade with hc chain stage exits 0, launches only the agent and drops the chain pane" \
  || bad "hc chain full acked rc=$rc runs=$(tr '\n' '|' <<<"$runs") panes=$panes calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== full unacked upgrade: docker-top-only chain stage blocks before deploy (30) =="
init_fixtures
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"}' 100 \
  | jq '.name = "chain-501-babysit-pr"' >"$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_chain_launch_top_row 4100101 4100100 501
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
  && echo "$out" | grep -q 'chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "unacked docker-top-only chain stage blocks the full upgrade (30)" \
  || bad "top chain full no-ack rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== full acked upgrade: docker-top-only chain stage is not revived or required =="
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] \
  && [ -z "$runs" ] \
  && ! grep -q 'launch.sh' "$FIX/fixtures/hc/calls.log" \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "acked full upgrade with docker-top-only chain stage exits 0 and revives no stage shell" \
  || bad "top chain full acked rc=$rc runs=$(tr '\n' '|' <<<"$runs") calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== busy check: Kepler free states do not block =="
for kstate in idle unread errored initialized; do
  init_fixtures
  write_hc_live_fixture
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  touch "$FIX/fixtures/kepler-running"
  jq -n --arg id "sess-$kstate" --arg st "$kstate" \
    '[{id:$id,adapterId:"grok",state:$st,label:"",process:{pid:42}}]' \
    >"$FIX/fixtures/kepler-sessions.json"
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'busy:.*kepler' \
    && ok "Kepler session $kstate does not block" \
    || bad "Kepler $kstate rc=$rc out=$out"
done

echo "== busy check: Kepler running, spawning, missing and unknown states are busy =="
for kcase in \
  'running:running:running' \
  'spawning:spawning:spawning' \
  'missing:del:state missing' \
  'paused:paused:state unknown (paused)'; do
  name="${kcase%%:*}"; rest="${kcase#*:}"; mode="${rest%%:*}"; want="${rest#*:}"
  init_fixtures
  write_hc_live_fixture
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  touch "$FIX/fixtures/kepler-running"
  if [ "$mode" = del ]; then
    jq -n --arg id "sess-$name" \
      '[{id:$id,adapterId:"grok",label:"",process:{pid:42}}]' \
      >"$FIX/fixtures/kepler-sessions.json"
  else
    jq -n --arg id "sess-$name" --arg st "$mode" \
      '[{id:$id,adapterId:"grok",state:$st,label:"",process:{pid:42}}]' \
      >"$FIX/fixtures/kepler-sessions.json"
  fi
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q "busy: kepler session sess-$name: $want" \
    && ok "Kepler session $name is busy ($want)" \
    || bad "Kepler $name rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done

echo "== busy check: Kepler running follows turn timestamps =="
k_old="$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=40)).isoformat())')"
k_recent="$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=5)).isoformat())')"
k_now="$(python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).isoformat())')"
for kcase in busy sent-later free received-later free-old-active busy-recent-active; do
  init_fixtures
  write_record_deploy
  touch "$FIX/fixtures/kepler-running"
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  case "$kcase" in
    busy|sent-later)
      jq -n --arg sent "$k_now" --arg recv "$k_old" --arg act "$k_old" \
        '[{id:"sess-k",adapterId:"grok",state:"running",lastSentAt:$sent,
           lastReceivedAt:$recv,lastActiveAt:$act,label:"",process:{pid:42}}]' \
        >"$FIX/fixtures/kepler-sessions.json" ;;
    free|received-later)
      jq -n --arg sent "$k_old" --arg recv "$k_now" --arg act "$k_recent" \
        '[{id:"sess-k",adapterId:"grok",state:"running",lastSentAt:$sent,
           lastReceivedAt:$recv,lastActiveAt:$act,label:"",process:{pid:42}}]' \
        >"$FIX/fixtures/kepler-sessions.json" ;;
    free-old-active)
      jq -n --arg sent "$k_now" --arg act "$k_old" \
        '[{id:"sess-k",adapterId:"grok",state:"running",lastSentAt:$sent,
           lastActiveAt:$act,label:"",process:{pid:42}}]' \
        >"$FIX/fixtures/kepler-sessions.json" ;;
    busy-recent-active)
      jq -n --arg act "$k_recent" \
        '[{id:"sess-k",adapterId:"grok",state:"running",lastActiveAt:$act,
           label:"",process:{pid:42}}]' \
        >"$FIX/fixtures/kepler-sessions.json" ;;
  esac
  case "$kcase" in
    free|received-later|free-old-active)
      rc=0
      out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
      [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'busy:.*kepler' \
        && ok "Kepler running is free ($kcase)" \
        || bad "Kepler $kcase rc=$rc out=$out"
      ;;
    *)
      rc=0
      out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
        run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
      [ "$rc" -eq 10 ] && echo "$out" | grep -q 'busy: kepler session sess-k: running' \
        && ok "Kepler running is busy ($kcase)" \
        || bad "Kepler $kcase rc=$rc out=$out"
      ;;
  esac
done

echo "== busy check: numeric and ISO timestamps share one parsing path =="
if python3 - "$DIR" <<'EOPY'
import sys
sys.path.insert(0, sys.argv[1] + "/scripts/lib")
from upgrade_busy import _parse_time_ms as p

iso_ms = 1767312000000
cases = [
    (p(1767312000), iso_ms),
    (p(1767312000000), iso_ms),
    (p(1767312000.5), 1767312000500),
    (p(1767312000000.0), iso_ms),
    (p("1767312000"), iso_ms),
    (p("1767312000000"), iso_ms),
    (p(" 1767312000 "), iso_ms),
    (p(100_000_000_000), 100_000_000_000_000),
    (p(100_000_000_001), 100_000_000_001),
    (p("100000000000"), 100_000_000_000_000),
    (p("100000000001"), 100_000_000_001),
    (p(float("nan")), None),
    (p("nan"), None),
    (p(True), None),
    (p(False), None),
    (p(None), None),
    (p(""), None),
    (p("  "), None),
    (p([]), None),
    (p("2026-01-02T00:00:00+00:00"), iso_ms),
    (p("2026-01-02T00:00:00Z"), iso_ms),
    (p("2026-01-02T00:00:00"), iso_ms),
    (p("not a time"), None),
]
mismatches = [(got, want) for got, want in cases if got != want]
if mismatches:
    print("mismatches:", mismatches)
    sys.exit(1)
EOPY
then ok "numeric and ISO timestamps parse to the same ms"; else bad "timestamp parsing"; fi

echo "== busy check: process context reads the graph, proc root and boot time once =="
if python3 - "$DIR" <<'EOPY'
import os
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1] + "/scripts/lib")
import upgrade_busy
import upgrade_plan

with tempfile.TemporaryDirectory() as tmp:
    proc = os.path.join(tmp, "proc")
    os.makedirs(proc)
    with open(os.path.join(proc, "stat"), "w", encoding="utf-8") as f:
        f.write("btime 1000000000\n")
    top = os.path.join(tmp, "top")
    with open(top, "w", encoding="utf-8") as f:
        f.write("PID PPID ARGS\n1 0 /sbin/init\n")
    gets = os.path.join(tmp, "gets.json")
    with open(gets, "w", encoding="utf-8") as f:
        f.write("{}")
    os.environ.update(
        UPGRADE_HOST_PROC=proc,
        UPGRADE_DOCKER_TOP_FILE=top,
        UPGRADE_HC_GETS_FILE=gets,
        UPGRADE_KEPLER_FILE="",
        UPGRADE_BUSY_HC_ERROR="",
        UPGRADE_BUSY_TOP_ERROR="",
        UPGRADE_BUSY_KEPLER="none",
        UPGRADE_BUSY_KEPLER_ERROR="",
    )

    counts = {"procs": 0, "graph": 0, "proc_root": 0, "btime": 0}
    real_top = upgrade_busy.docker_top_processes
    real_tree = upgrade_busy.ProcessTree
    real_root = upgrade_busy._proc_root
    real_btime = upgrade_busy._read_btime

    def counting_top():
        counts["procs"] += 1
        return real_top()

    def counting_tree(procs):
        counts["graph"] += 1
        return real_tree(procs)

    def counting_root():
        counts["proc_root"] += 1
        return real_root()

    def counting_btime(root):
        counts["btime"] += 1
        return real_btime(root)

    upgrade_busy.docker_top_processes = counting_top
    upgrade_plan.docker_top_processes = counting_top
    upgrade_busy.ProcessTree = counting_tree
    upgrade_busy._proc_root = counting_root
    upgrade_busy._read_btime = counting_btime

    def check(label, run):
        for key in counts:
            counts[key] = 0
        if run():
            print(label, "check unexpectedly busy")
            sys.exit(1)
        if any(count != 1 for count in counts.values()):
            print(label, "reads not once per check:", counts)
            sys.exit(1)

    check("main", upgrade_busy.main)
    check("plan", lambda: upgrade_plan._busy_lines([]))
EOPY
then ok "process context reads the graph, proc root and boot time once per check"; else bad "process context read once"; fi

echo "== busy check: an unresponsive running kepler-server is busy =="
for body in '' '{"error":"not a list"}' 'not json'; do
  init_fixtures
  write_hc_live_fixture
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  touch "$FIX/fixtures/kepler-running"
  printf '%s' "$body" >"$FIX/fixtures/kepler-sessions.json"
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'busy: kepler-server: did not answer with a session list' \
    && ok "unresponsive kepler-server is busy ($body)" \
    || bad "kepler unreadable $body rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"
done

echo "== busy check: unreadable hc and docker top are busy =="
init_fixtures
touch "$FIX/fixtures/hc/core_down"
write_record_deploy
rc=0
out="$(WAIT_MAX=0 HC_RESUME_CORE_RUNNING=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc core down' \
  && ! grep -q '^ls --json$' "$FIX/fixtures/hc/calls.log" \
  && ok "hc core down is busy" \
  || bad "core down rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) calls=$(cat "$FIX/fixtures/hc/calls.log" 2>/dev/null) out=$out"

init_fixtures
touch "$FIX/fixtures/hc/ls_fails"
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc read failed: hc ls failed' \
  && ok "failed hc ls is busy" \
  || bad "ls fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

init_fixtures
printf t1 >"$FIX/fixtures/hc/get_fail"
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: hc read failed: hc get t1 failed' \
  && ok "failed hc get is busy" \
  || bad "get fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

init_fixtures
touch "$FIX/fixtures/docker_top_fails"
write_record_deploy
rc=0
out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'busy: docker top failed' \
  && ok "failed docker top is busy" \
  || bad "top fail rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== busy check: second look after the build leaves the container untouched =="
init_fixtures
cat >"$FIX/env.fake" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
touch "$FIX/fixtures/agent_starts_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(
  export NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 \
    OPENCODE_VERSION=1.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=1.0.0 \
    MAESTRO_VERSION=1.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 \
    PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=1.0.0 \
    WRANGLER_VERSION=1.0.0 PNPM_VERSION=1.0.0 DEVSERVER_MIN_FREE_GB=0.001
  WAIT_MAX=0 run_upgrade "$FIX/env.fake" dev-box dev 2>&1
)" || rc=$?
[ "$rc" -eq 10 ] \
  && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -q '^rm ' "$FIX/fixtures/docker.log" \
  && ! grep -q '^run -d ' "$FIX/fixtures/docker.log" \
  && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && echo "$out" | grep -q 'busy, nothing changed' \
  && ok "second look catches an agent that starts working during the build before container removal" \
  || bad "second look rc=$rc rm=$(grep -c '^rm ' "$FIX/fixtures/docker.log" || true) out=$(echo "$out" | tail -8)"

echo "== deploy.sh alone keeps its contract while the busy check is only on upgrade =="
init_fixtures
cat >"$FIX/env.fake" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade "$FIX/env.fake" dev-box dev 2>&1)" || rc=$?
snap_dir="$FIX/bk/dev-box-preupgrade-teststamp"
hc_set_status t1 working
: >"$FIX/fixtures/docker.log"
rc_dep=0
dep_out="$(
  export NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 \
    OPENCODE_VERSION=1.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=1.0.0 \
    MAESTRO_VERSION=1.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 \
    PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=1.0.0 \
    WRANGLER_VERSION=1.0.0 PNPM_VERSION=1.0.0 DEVSERVER_MIN_FREE_GB=0.001 \
    DEVSERVER_DEPLOY_SNAPSHOT="$snap_dir" DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0
  env -u DEVSERVER_UPGRADE_SECOND_LOOK PATH="$FIX/revive-bin:$(upgrade_test_tool_path)" \
    UPGRADE_NO_SUDO=1 UPGRADE_HOST_PROC="$FIX/proc" \
    UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
    HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
    HC_RESUME_CORE_RUNNING=1 REPO="$DIR" \
    bash "$DIR/scripts/deploy.sh" "$FIX/env.fake" --force 2>&1
)" || rc_dep=$?
[ "$rc" -eq 0 ] && [ "$rc_dep" -eq 0 ] \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ! echo "$dep_out" | grep -q 'busy, nothing changed' \
  && ok "deploy.sh without the upgrade second-look flag still removes and recreates" \
  || bad "standalone deploy rc=$rc_dep snapshot_rc=$rc rm=$(grep -c '^rm -f dev-box' "$FIX/fixtures/docker.log" || true) out=$(echo "$dep_out" | tail -8)"

echo "== upgrade revive does not start a down hc core =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/vol/.git"
printf '/config/repo /config/repo\n/config/wt /config/repo\n' >"$FIX/fixtures/git_worktree"
cat >"$FIX/revive-core-down-deploy.sh" <<EOS
#!/usr/bin/env bash
echo "DEPLOY RAN" >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/core_down"
exit 0
EOS
chmod +x "$FIX/revive-core-down-deploy.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/revive-core-down-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
revive_run="$(awk '/^DEPLOY RAN/{p=1} p && /^run /{c++} END{print c+0}' "$FIX/fixtures/hc/calls.log" 2>/dev/null)"
revive_label="$(awk '/^DEPLOY RAN/{p=1} p && /^label /{c++} END{print c+0}' "$FIX/fixtures/hc/calls.log" 2>/dev/null)"
[ -s "$FIX/deploy.record" ] && [ "${revive_run:-0}" -eq 0 ] && [ "${revive_label:-0}" -eq 0 ] \
  && echo "$out" | grep -q 'hc revive skipped: hc core still down after boot wait' \
  && ok "upgrade revive does not start a down hc core" \
  || bad "revive core-down deploy=$(cat "$FIX/deploy.record" 2>/dev/null) run=${revive_run:-0} label=${revive_label:-0} out=$out"

echo "== revive waits for the hc refresh before its first launch =="
init_fixtures
cat >"$FIX/clear-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/clear-hc.sh"
printf '%s\n' '{"ok":true,"savedRevision":1,"publishedRevision":1,"hcRefresh":{"state":"pending","reason":null}}' \
  >"$FIX/fixtures/settings-api-status.json"
cat >"$FIX/fixtures/hc/run_hook" <<EOS
#!/usr/bin/env bash
jq -r '.hcRefresh.state' "$FIX/fixtures/settings-api-status.json" >"$FIX/fixtures/refresh-run-state"
EOS
chmod +x "$FIX/fixtures/hc/run_hook"
cat >"$FIX/fixtures/on-sleep.sh" <<EOS
#!/usr/bin/env bash
printf '%s\n' '{"ok":true,"savedRevision":1,"publishedRevision":1,"hcRefresh":{"state":"applied","reason":null}}' \
  >"$FIX/fixtures/settings-api-status.json"
EOS
rc=0
out="$(UPGRADE_REFRESH_WAIT_SEC=4 UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
run_state="$(cat "$FIX/fixtures/refresh-run-state" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && grep -qx '2' "$FIX/fixtures/sleep.log" \
  && [ "$run_state" = applied ] \
  && ! printf '%s\n' "$out" | grep -q 'hc refresh not applied' \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "revive waits for the hc refresh before its first launch" \
  || bad "refresh wait rc=$rc sleep=$(tr '\n' '|' <"$FIX/fixtures/sleep.log") run_state=$run_state out=$(printf '%s\n' "$out" | tail -5 | tr '\n' '|')"

echo "== refresh that never applies: bound passes, revive launches, exit 41 names the problem =="
init_fixtures
cat >"$FIX/clear-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/clear-hc.sh"
printf '%s\n' '{"ok":true,"savedRevision":1,"publishedRevision":1,"hcRefresh":{"state":"problem","reason":"hc core not running or environment mismatch after refresh"}}' \
  >"$FIX/fixtures/settings-api-status.json"
rc=0
out="$(UPGRADE_REFRESH_WAIT_SEC=0 UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 41 ] && [ "$runs" -ge 1 ] \
  && printf '%s\n' "$out" | grep -q 'hc refresh not applied' \
  && printf '%s\n' "$out" | grep -q 'state=problem' \
  && printf '%s\n' "$out" | grep -q 'hc core not running or environment mismatch after refresh' \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "refresh that never applies logs state and reason, launches after the bound, exits 41 and releases the hold" \
  || bad "refresh never applied rc=$rc runs=$runs hold=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo left || echo gone) out=$(printf '%s\n' "$out" | tail -8 | tr '\n' '|')"

echo "== core brought up by the refresh wait still revives =="
init_fixtures
cat >"$FIX/clear-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/core_down"
exit 0
EOS
chmod +x "$FIX/clear-hc.sh"
printf '%s\n' '{"ok":true,"savedRevision":1,"publishedRevision":1,"hcRefresh":{"state":"pending","reason":null}}' \
  >"$FIX/fixtures/settings-api-status.json"
cat >"$FIX/fixtures/on-each-sleep.sh" <<EOS
#!/usr/bin/env bash
count="\$(wc -l <"$FIX/fixtures/sleep.log")"
if [ "\$count" -ge 31 ]; then
  printf '%s\n' '{"ok":true,"savedRevision":1,"publishedRevision":1,"hcRefresh":{"state":"applied","reason":null}}' \
    >"$FIX/fixtures/settings-api-status.json"
  rm -f "$FIX/fixtures/hc/core_down"
fi
EOS
rc=0
out="$(UPGRADE_REFRESH_WAIT_SEC=4 UPGRADE_DEPLOY_CMD="$FIX/clear-hc.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$runs" -ge 1 ] \
  && ! printf '%s\n' "$out" | grep -q 'hc revive skipped' \
  && ok "core brought up by the refresh wait still revives" \
  || bad "late core rc=$rc runs=$runs skip=$(printf '%s\n' "$out" | grep -c 'hc revive skipped' || true) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

echo "== empty volume path stops tmp copy before deploy =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/empty_volume_path"
printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
export DEVSERVER_ACK_UNREVIVABLE=dev-box
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'missing volume path' \
  && ok "empty volume path stops tmp copy before deploy" \
  || bad "empty vol rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== failed tmp copy stops upgrade-instance before deploy =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/fixtures/tmp" "$FIX/vol"
touch "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/docker_cp_fails"
printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
export DEVSERVER_ACK_UNREVIVABLE=dev-box
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
hf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
[ "$rc" -ne 0 ] && [ ! -s "$FIX/deploy.record" ] && [ ! -f "$hf" ] \
  && echo "$out" | grep -q 'failed to copy' \
  && ok "failed tmp copy stops upgrade-instance before deploy" \
  || bad "tmp copy fail rc=$rc hf=$([ -f "$hf" ] && echo yes || echo no) deploy=$(cat "$FIX/deploy.record") out=$out"

echo "== large sessions body =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/kepler-running"
python3 - >"$FIX/fixtures/kepler-sessions.json" <<'EOPY'
import json
rows=[{"id":"sess-live","adapterId":"grok","state":"idle","label":"live one","process":{"pid":42}}]
rows+=[{"id":"00000000-0000-4000-8000-%012d"%i,"adapterId":"opencode","state":"idle",
        "label":"old session %d about some feature branch"%i,"createdAt":"2026-11-01T10:00:00.000Z",
        "updatedAt":"2026-11-02T10:00:00.000Z","overrides":{"modelId":"provider/some-model-name"},
        "process":None} for i in range(2600)]
print(json.dumps(rows))
EOPY
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '42 grok agent stdio' >"$FIX/fixtures/docker-top.txt"
body_bytes="$(wc -c <"$FIX/fixtures/kepler-sessions.json")"
rc=0
out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
csv_rows=$(( $(wc -l <"$FIX/bk/dev-box-preupgrade-teststamp/live-sessions.csv") - 1 ))
[ "$body_bytes" -ge 600000 ] && [ "$rc" -eq 0 ] && [ "$csv_rows" -eq 1 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 1, hc 0, other 0) shells 0' \
  && ok "large sessions body" \
  || bad "large body bytes=$body_bytes rc=$rc csv_rows=$csv_rows out=$(echo "$out" | cut -c1-300)"

echo "== dry-run after the positional arguments =="
init_fixtures
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev --dry-run 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'snapshot: 1 live agent' \
  && echo "$out" | grep -q 'dry-run: snapshot complete, no recreate' \
  && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "dry-run after the positional arguments" \
  || bad "trailing dry-run rc=$rc deploy=$(cat "$FIX/deploy.record") hc=$(cat "$FIX/fixtures/hc/calls.log") out=$out"

echo "== unknown flag is an error =="
init_fixtures
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev --dryrun 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'unknown flag: --dryrun' \
  && ok "unknown flag is an error" || bad "unknown flag rc=$rc out=$out"

echo "== ambient UPGRADE_CWD_OK_JSON does not waive the cwd gate =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/missing_cwd"
jq -n --arg cwd "/gone/ambient" \
  '{address:"t1",cwd:$cwd,name:"claude",labels:{"herdr.space":"sp1"},status:{state:"idle"},
    foreground:{name:"claude",cwd:$cwd,argv:["claude","--resume","s1"],pid:99}}' \
  >"$FIX/fixtures/hc/get/t1.json"
rc=0
out="$(export UPGRADE_CWD_OK_JSON='{}'; UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/missing_cwd"
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] && echo "$out" | grep -q 'cwd missing: /gone/ambient' \
  && ok "ambient UPGRADE_CWD_OK_JSON does not waive the cwd gate" \
  || bad "ambient cwd ok rc=$rc out=$out"

echo "== missing terminal is named on a non-zero exit =="
init_fixtures
touch "$FIX/fixtures/hc/block_run"
cat >"$FIX/strip-hc-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/strip-hc-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/hc/block_run"
echo "$out" | grep -q 'MISSING:' && [ "$rc" -eq 40 ] && ! echo "$out" | grep -q SyntaxError \
  && ok "missing terminal is named on a non-zero exit" || bad "rc=$rc out=${out##*$'\n'}"

echo "== print job report includes the relaunch command =="
for argv_case in \
  '["claude","-p","hi"]' \
  '["opencode","--standalone","run","hi"]' \
  '["opencode","--auto","run","hi"]' \
  '["opencode","--server","localhost","run","hi"]' \
  '["pi","--print","hi"]' \
  '["pi","-p","hi"]'; do
  init_fixtures
  json="$(snap_build p1 "$(jq -nc --argjson v "$argv_case" \
    '{address:"p1",foreground:{argv:$v,cwd:"/w",name:$v[0]},labels:{"herdr.space":"sp1","herdr.tab":"tb1"}}')" 2>/dev/null || echo '{}')"
  issues="$(printf '%s' "$json" | UPGRADE_NO_SUDO=1 PATH="$BIN:$PATH" bash -c '
    # shellcheck disable=SC1091
    . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
    upgrade_report_unrevivable dev-box dev teststamp "$1"
  ' _ "$json")"
  [ "$(jq -r '[.[] | select(.kind == "print_job")] | length' <<<"$issues")" = 1 ] \
    && jq -e '.[] | select(.kind == "print_job") | (.relaunch | contains("herdr.space=sp1"))' <<<"$issues" >/dev/null \
    && ! jq -e '.[] | select(.kind == "uncertain_prompt")' <<<"$issues" >/dev/null \
    && ok "print job report includes the relaunch command: $argv_case" \
    || bad "print job report $argv_case: issues=$issues"
done

echo "== print-job relaunch command runs as printed =="
init_fixtures
jq -n '{address:"p1",cwd:"/config/wt",name:"review-1",labels:{"herdr.space":"sp1","herdr.tab":"tb1"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","-p","hi"],pid:99}}' >"$FIX/fixtures/hc/get/p1.json"
jq -n '{terminals:[{address:"p1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100099 claude -p hi' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
cmd="$(echo "$out" | sed -n 's/.*| relaunch: //p')"
: >"$FIX/fixtures/hc/calls.log"; : >"$FIX/fixtures/docker.log"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
[ "$rc" -eq 12 ] && case "$cmd" in 'docker exec -u dev -e HOME=/config dev-box hc run '*) true ;; *) false ;; esac \
  && PATH="$BIN:$PATH" bash -c "$cmd" >/dev/null 2>&1 \
  && grep -qx 'exec -u dev -e HOME=/config dev-box hc run --bg --outlive-parent --label herdr.space=sp1 --label herdr.tab=tb1 --name review-1 --cwd /config/wt -- claude -p hi' "$FIX/fixtures/docker.log" \
  && ok "print-job relaunch command runs as printed" \
  || bad "rc=$rc cmd=$cmd docker=$(cat "$FIX/fixtures/docker.log")"

echo "== tui without a resume id relaunches with --continue =="
agent='{"cwd":"/wt","argv":["claude"],"labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"mode":"tui","source":"hc","name":"claude"}'
snap_json="$(jq -nc --argjson a "$agent" '{agents:[$a]}')"
hc_parts="$(hc_cmd "$snap_json" "$agent" 1)"
echo "$hc_parts" | grep -q -- '--continue' \
  && ok "tui without a resume id relaunches with --continue" || bad "hc=$hc_parts"

echo "== hc-cmd builds the launched form; fallback-cmd builds the snapshot form =="
printf '%s' "$snap_json" >"$FIX/hc-cmd-snap.json"
hc_parts="$(printf '%s' "$agent" | UPGRADE_SNAPSHOT_FILE="$FIX/hc-cmd-snap.json" UPGRADE_HC_OUTLIVE=1 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" hc-cmd | jq -r '.[]' | paste -sd' ')"
fallback_parts="$(printf '%s' "$agent" | UPGRADE_SNAPSHOT_FILE="$FIX/hc-cmd-snap.json" UPGRADE_HC_OUTLIVE=1 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd | tr '\0' '\n' | paste -sd' ')"
echo "$hc_parts" | grep -q -- '-- claude --continue$' \
  && ! echo "$fallback_parts" | grep -q -- '--continue' \
  && echo "$fallback_parts" | grep -q -- '-- claude$' \
  && ok "hc-cmd builds the launched form; fallback-cmd builds the snapshot form" \
  || bad "hc=$hc_parts fallback=$fallback_parts"

echo "== repo-space shell starts before the worktree terminal =="
init_fixtures
touch "$FIX/fixtures/git_worktree"
: >"$FIX/fixtures/hc/calls.log"
cat >"$FIX/deploy-noop.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/deploy-noop.sh"
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || true
first="$(grep -m1 '^run --bg' "$FIX/fixtures/hc/calls.log" 2>/dev/null || true)"
echo "$out" | grep -q 'repo spaces created 1' \
  && echo "$first" | grep -q -- '--cwd /config/repo' \
  && ok "repo-space shell starts before the worktree terminal" || bad "out=${out##*$'\n'} first=$first"

echo "== failed repo-space shell is reported and not counted =="
init_fixtures
touch "$FIX/fixtures/git_worktree"
printf '/config/repo' >"$FIX/fixtures/hc/run_fails_in"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
repo_runs="$(grep -c '^run .*--cwd /config/repo -- bash$' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 41 ] && [ "$repo_runs" -eq 1 ] && echo "$out" | grep -q 'repo spaces created 0$' \
  && echo "$out" | grep -q '^post-check fail: dev-box: missing repo space for main checkout /config/repo' \
  && echo "$out" | grep -q 'repo space /config/repo: hc run failed: spawn_failed: cannot start a terminal in /config/repo$' \
  && ok "failed repo-space shell is reported and not counted" \
  || bad "rc=$rc repo_runs=$repo_runs out=$out"

echo "== many terminals travel through files =="
# 70 live shells whose hc get bodies total about 200 KB: past the 128 KB a
# single environment variable or argv string can hold.
init_fixtures
pad="$(head -c 2800 /dev/zero | tr '\0' x)"
addrs=()
for i in $(seq 1 70); do
  jq -n --arg a "m$i" --arg pad "$pad" '{address:$a,cwd:"/config/many",name:null,title:$pad,
    labels:{"herdr.space":"spM"},foreground:{name:"bash",cwd:"/config/many",argv:["bash"]}}' \
    >"$FIX/fixtures/hc/get/m$i.json"
  addrs+=("m$i")
done
printf '%s\n' "${addrs[@]}" | jq -R '{address:.}' | jq -s '{terminals:.}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
: >"$FIX/fixtures/hc/calls.log"
gets_bytes="$(cat "$FIX"/fixtures/hc/get/m*.json | wc -c)"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$gets_bytes" -ge 196000 ] && [ "$rc" -eq 0 ] \
  && echo "$out" | grep -qF 'snapshot: 0 live agent(s) (kepler 0, hc 0, other 0) shells 70' \
  && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ! echo "$out" | grep -q 'Argument list too long' \
  && ok "many terminals travel through files" \
  || bad "many terminals bytes=$gets_bytes rc=$rc out=$(echo "$out" | tail -5)"

echo "== worktree map through sudo docker =="
# The operator is not in the docker group: plain docker fails, sudo docker answers.
init_fixtures
touch "$FIX/fixtures/git_worktree"
write_upgrade_sudobin
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(env -u UPGRADE_NO_SUDO UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
  UPGRADE_HC_OUTLIVE_FLAG=0 UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
  UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_CORE_RUNNING=1 UPGRADE_LIB_DIR="$DIR/scripts/lib" \
  REPO="$DIR" PATH="$FIX/sudobin:$(upgrade_test_tool_path)" \
  UPGRADE_STAMP=teststamp bash "$DIR/scripts/upgrade-instance.sh" .env.fake dev-box dev 2>&1)" || rc=$?
repo_runs="$(grep -c -- '--cwd /config/repo -- bash$' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'repo spaces created 1$' && [ "$repo_runs" -eq 1 ] \
  && ok "worktree map through sudo docker" \
  || bad "rc=$rc repo_runs=$repo_runs calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== snapshot repo-space shell launches before the worktree agent =="
# hc ls lists the worktree agent before the main checkout's labeled shell; nothing is live after the deploy.
init_fixtures
touch "$FIX/fixtures/git_worktree"
jq -n '{address:"t9",cwd:"/config/repo",name:null,labels:{"herdr.space":"sprepo"},
  foreground:{name:"bash",cwd:"/config/repo",argv:["bash"],pid:50}}' >"$FIX/fixtures/hc/get/t9.json"
jq -n '{terminals:[{address:"t1"},{address:"t9"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100050 bash' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
cat >"$FIX/deploy-empty.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-empty.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-empty.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first_run="$(sed -n 1p <<<"$runs")"
second_run="$(sed -n 2p <<<"$runs")"
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'repo spaces created 0$' && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && grep -q -- '--label herdr.space=sprepo .*--cwd /config/repo -- bash$' <<<"$first_run" \
  && grep -q -- '--cwd /config/wt -- claude --resume sess-abc-1$' <<<"$second_run" \
  && ok "snapshot repo-space shell launches before the worktree agent" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== an existing repo space is reused =="
# After the deploy a terminal in the main checkout carries herdr.space; the worktree agent is not live.
init_fixtures
touch "$FIX/fixtures/git_worktree"
jq -n '{address:"trepo",cwd:"/config/repo",name:null,labels:{"herdr.space":"spLIVE"},
  foreground:{name:"bash",cwd:"/config/repo",argv:["bash"]}}' >"$FIX/fixtures/hc/get/trepo.json"
cat >"$FIX/deploy-repo-live.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"trepo"}]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-repo-live.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-repo-live.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
repo_runs="$(grep -c '^run .*--cwd /config/repo ' "$FIX/fixtures/hc/calls.log" || true)"
wt_runs="$(grep -c '^run .*--cwd /config/wt -- claude --resume sess-abc-1$' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'repo spaces created 0$' && [ "$repo_runs" -eq 0 ] && [ "$wt_runs" -eq 1 ] \
  && ok "an existing repo space is reused" \
  || bad "rc=$rc repo_runs=$repo_runs wt_runs=$wt_runs calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== kepler revived short count exits non-zero =="
init_fixtures
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100042 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
cat >"$FIX/fake-revive.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 0/1"
EOS
chmod +x "$FIX/fake-revive.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive.sh" UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'revived 0/1' \
  && ok "kepler revived short count exits non-zero" || bad "rc=$rc"

echo "== runtime limits apply on a mismatched revive =="
[ "$rc" -eq 40 ] && grep -qx 'update --cpus 20 dev-box' "$FIX/fixtures/docker.log" \
  && grep -q '^set-property --runtime docker-.*\.scope MemoryHigh=8G$' "$FIX/fixtures/systemctl.log" \
  && ok "runtime limits apply on a mismatched revive" || bad "limits on mismatch rc=$rc"

echo "== runtime limits apply on a matched revive =="
init_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && grep -qx 'update --cpus 20 dev-box' "$FIX/fixtures/docker.log" \
  && grep -q '^set-property --runtime docker-.*\.scope MemoryHigh=8G$' "$FIX/fixtures/systemctl.log" \
  && ok "runtime limits apply on a matched revive" \
  || bad "limits on match rc=$rc docker=$(grep update "$FIX/fixtures/docker.log") systemctl=$(cat "$FIX/fixtures/systemctl.log") out=$out"

echo "== acked print job is not launched and still counts in N/N =="
init_fixtures
jq -n --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
  '{address:"p1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    state:"finished",
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","-p","hi"],pid:99}}' \
  >"$FIX/fixtures/hc/get/p1.json"
jq -n '{terminals:[{address:"p1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100099 claude -p hi' >"$FIX/fixtures/docker-top.txt"
: >"$FIX/fixtures/hc/calls.log"
touch "$FIX/fixtures/hc/block_run"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/hc/block_run"
! grep -q -- ' -p ' "$FIX/fixtures/hc/calls.log" 2>/dev/null \
  && echo "$out" | grep -q 'relaunch' && [ "$rc" -eq 40 ] \
  && ok "acked print job is not launched and still counts in N/N" || bad "rc=$rc calls=$(cat "$FIX/fixtures/hc/calls.log" 2>/dev/null)"

echo "== acked unrevivable is in the deploy environment =="
init_fixtures
jq -n --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
  '{address:"p1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    state:"finished",
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","-p","hi"],pid:99}}' \
  >"$FIX/fixtures/hc/get/p1.json"
jq -n '{terminals:[{address:"p1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100099 claude -p hi' >"$FIX/fixtures/docker-top.txt"
# The deploy runs through sudo, which drops the caller's environment. It records
# what it sees and stops the run, so no boot wait follows.
: >"$FIX/deploy.record"
cat >"$FIX/deploy-env-stop.sh" <<EOS
#!/usr/bin/env bash
echo "ack=\${DEVSERVER_ACK_UNREVIVABLE-unset} kill=\${DEVSERVER_KILL_SESSIONS-unset} snap=\${DEVSERVER_DEPLOY_SNAPSHOT-unset}" >>"$FIX/deploy.record"
echo "deploy: stopped by the test"
exit 1
EOS
chmod +x "$FIX/deploy-env-stop.sh"
write_upgrade_sudobin
rc=0
out="$(env -u UPGRADE_NO_SUDO UPGRADE_BACKUP_BASE="$FIX/bk" UPGRADE_INSTANCES_BASE="$FIX/inst" \
  UPGRADE_LIB_DIR="$DIR/scripts/lib" UPGRADE_STAMP=teststamp \
  UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
  HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" \
  HC_RESUME_CORE_RUNNING=1 \
  REPO="$DIR" PATH="$FIX/sudobin:$(upgrade_test_tool_path)" \
  DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/deploy-env-stop.sh" \
  bash "$DIR/scripts/upgrade-instance.sh" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && echo "$out" | grep -q 'unrevivable: 1 item(s)$' \
  && echo "$out" | grep -q 'DEVSERVER_ACK_UNREVIVABLE set; unrevivable items acknowledged$' \
  && echo "$out" | grep -q 'deploy rc=1: deploy: stopped by the test$' \
  && [ "$(cat "$FIX/deploy.record")" = "ack=dev-box kill=dev-box snap=$FIX/bk/dev-box-preupgrade-teststamp" ] \
  && ok "acked unrevivable is in the deploy environment" \
  || bad "rc=$rc record=$(cat "$FIX/deploy.record") out=$out"

echo "== hc terminal running npm is relaunched =="
init_fixtures
jq -n '{address:"t2",cwd:"/config/wt",name:"web",status:{state:"idle"},labels:{"herdr.space":"sp11111111111111111111111111111111","herdr.tab":"tb22222222"},
  foreground:{name:"npm",cwd:"/config/wt",argv:["npm","run","dev"],pid:101}}' >"$FIX/fixtures/hc/get/t2.json"
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '99 claude --resume sess-abc-1' '101 npm run dev' >"$FIX/fixtures/docker-top.txt"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
npm_run="$(grep '^run .* -- npm run dev$' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'bare agent' \
  && echo "$npm_run" | grep -q -- '--label herdr.space=sp11111111111111111111111111111111' \
  && echo "$npm_run" | grep -q -- '--label herdr.tab=tb22222222' \
  && echo "$npm_run" | grep -q -- '--name web' \
  && echo "$npm_run" | grep -q -- '--cwd /config/wt --' \
  && ok "hc terminal running npm is relaunched" || bad "rc=$rc run=$npm_run out=$out"

echo "== failed hc run is reported =="
init_fixtures
jq -n --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
  '{address:"t1",cwd:"/config/wt",name:"review-1",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    status:{state:"idle"},
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-abc-1"],pid:99}}' \
  >"$FIX/fixtures/hc/get/t1.json"
printf 'review-1' >"$FIX/fixtures/hc/name_taken"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
[ "$rc" -eq 40 ] && echo "$missing" | grep -q 'name=review-1' \
  && echo "$missing" | grep -q 'reason=hc run failed: name_taken:' \
  && echo "$missing" | grep -q 'a live terminal is already named \\\?"review-1\\\?"' \
  && ok "failed hc run is reported" || bad "rc=$rc missing=$missing out=$out"

echo "== launched-record with no parseable address records a revive error =="
errs="$FIX/no-address-errors.jsonl"
row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude","--resume","s1"]}'
: >"$errs"
rec_out="$FIX/no-address-record.out"
rc=0
printf '%s' "$row" | UPGRADE_HC_OUTPUT='hc: started without an address payload' \
  UPGRADE_REVIVE_ERRORS="$errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" launched-record >"$rec_out" || rc=$?
[ "$rc" -ne 0 ] && [ ! -s "$rec_out" ] \
  && jq -e '.address=="t1" and .kind=="no_address" and .error=="hc run exited 0 without a parseable address"' "$errs" >/dev/null \
  && ok "launched-record with no parseable address records a revive error" \
  || bad "rc=$rc record=$(cat "$rec_out" 2>/dev/null) errs=$(cat "$errs" 2>/dev/null)"

echo "== launched-record with a valid address records the launched row =="
row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude","--resume","s1"]}'
rec="$(printf '%s' "$row" | UPGRADE_HC_OUTPUT=$'hc: starting\n{"address":"t-run-1"}\n' \
  python3 "$DIR/scripts/lib/upgrade_revive.py" launched-record)" \
  && [ "$(jq -r '.address' <<<"$rec")" = "t-run-1" ] \
  && [ "$(jq -c '.row' <<<"$rec")" = "$(jq -c . <<<"$row")" ] \
  && ok "launched-record with a valid address records the launched row" \
  || bad "rec=$rec"

echo "== run-error keeps hc's own error text =="
row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude"]}'
run_error_errs="$FIX/run-error-errors.jsonl"
: >"$run_error_errs"
run_error_out="$(printf '%s' "$row" | UPGRADE_HC_OUTPUT='{"error":{"kind":"name_taken","message":"a live terminal is already named \"claude\""}}' UPGRADE_HC_RC=1 \
  UPGRADE_REVIVE_ERRORS="$run_error_errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" run-error)"
err_rec="$(cat "$run_error_errs")"
[ -z "$run_error_out" ] \
  && [ "$(jq -r '.address' <<<"$err_rec")" = "t1" ] \
  && [ "$(jq -r '.kind' <<<"$err_rec")" = "hc_run" ] \
  && [ "$(jq -r '.error' <<<"$err_rec")" = 'name_taken: a live terminal is already named "claude"' ] \
  && ok "run-error keeps hc's own error text" \
  || bad "out=$run_error_out err_rec=$err_rec"

echo "== hc run exit 0 with no address JSON reports a revive error =="
init_fixtures
printf '/config/wt' >"$FIX/fixtures/hc/run_no_address_in"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
err_line="$(cat "$errs" 2>/dev/null || true)"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
lines="$(wc -l <"$errs" 2>/dev/null | tr -d ' ')"
[ "$rc" -eq 40 ] && [ "$runs" -eq 1 ] && [ "$lines" = 1 ] \
  && echo "$err_line" | jq -e '.address == "t1" and .kind == "no_address" and .error == "hc run exited 0 without a parseable address"' >/dev/null \
  && echo "$missing" | grep -q 'reason=hc run exited 0 without a parseable address' \
  && ! echo "$missing" | grep -q 'exited right after relaunch' \
  && ! echo "$missing" | grep -q 'hc run failed:' \
  && ok "hc run exit 0 with no address JSON reports a revive error" \
  || bad "rc=$rc runs=$runs lines=${lines:-0} errs=$err_line missing=$missing out=$out"

echo "== hc run exit 0 with malformed address JSON reports a revive error =="
init_fixtures
printf '/config/wt' >"$FIX/fixtures/hc/run_bad_address_in"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
err_line="$(cat "$errs" 2>/dev/null || true)"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
lines="$(wc -l <"$errs" 2>/dev/null | tr -d ' ')"
[ "$rc" -eq 40 ] && [ "$runs" -eq 1 ] && [ "$lines" = 1 ] \
  && echo "$err_line" | jq -e '.address == "t1" and .kind == "no_address" and .error == "hc run exited 0 without a parseable address"' >/dev/null \
  && echo "$missing" | grep -q 'reason=hc run exited 0 without a parseable address' \
  && ! echo "$missing" | grep -q 'exited right after relaunch' \
  && ! echo "$missing" | grep -q 'hc run failed:' \
  && ok "hc run exit 0 with malformed address JSON reports a revive error" \
  || bad "rc=$rc runs=$runs lines=${lines:-0} errs=$err_line missing=$missing out=$out"

echo "== relaunched row that exits right after launch is reported =="
init_fixtures
printf '/config/wt' >"$FIX/fixtures/hc/run_exits_in"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
err_line="$(cat "$errs" 2>/dev/null || true)"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
lines="$(wc -l <"$errs" 2>/dev/null | tr -d ' ')"
[ "$rc" -eq 40 ] && [ "$runs" -eq 1 ] && [ "$lines" = 1 ] \
  && echo "$err_line" | jq -e '.address == "t1" and .error == "exited right after relaunch"' >/dev/null \
  && echo "$missing" | grep -q 'reason=exited right after relaunch' \
  && ! echo "$missing" | grep -q 'hc run failed:' \
  && ! echo "$out" | grep -q 'not live after revive' \
  && ok "relaunched row that exits right after launch is reported" \
  || bad "rc=$rc runs=$runs lines=${lines:-0} errs=$err_line missing=$missing out=$out"

echo "== revive error record without error does not read a reason key =="
errs="$FIX/legacy-reason-errors.jsonl"
printf '%s\n' '{"address":"t1","reason":"legacy reason","kind":"not_live"}' >"$errs"
missing="$(jq -n '{missing:[{address:"t1",cwd:"/config/wt",name:"claude",argv:["claude"],labels:{}}]}' \
  | UPGRADE_REVIVE_ERRORS="$errs" python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
[ "$missing" = "MISSING: address=t1 name=claude labels=- cwd=/config/wt argv=claude reason=not live after revive" ] \
  && ! echo "$missing" | grep -q 'legacy reason' \
  && ok "revive error record without error does not read a reason key" \
  || bad "missing=$missing"

echo "== relaunched row that stays live gets no revive error =="
init_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$runs" -eq 1 ] && [ ! -s "$errs" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "relaunched row that stays live gets no revive error" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== settle subcommands print dead rows and record not_live errors =="
settle_dead_row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{"herdr.space":"spW","herdr.tab":"tbW"},"argv":["claude"],"mode":"tui","source":"hc"}'
settle_live_row='{"address":"t2","cwd":"/config/wt","name":"grok","labels":{},"argv":["grok"],"mode":"tui","source":"hc"}'
settle_launched="$FIX/settle-launched.jsonl"
settle_live="$FIX/settle-live.json"
settle_errors="$FIX/settle-errors.jsonl"
printf '%s\n%s\n' \
  "{\"address\":\"t-run-1\",\"row\":$settle_dead_row}" \
  "{\"address\":\"t-run-2\",\"row\":$settle_live_row}" >"$settle_launched"
printf '%s' '{"t-run-2":{"cwd":"/config/wt","foreground":{"argv":["grok"],"cwd":"/config/wt","name":"grok"}}}' >"$settle_live"
: >"$settle_errors"
settle_dead_out="$(python3 "$DIR/scripts/lib/upgrade_revive.py" settle-dead-rows "$settle_launched" "$settle_live")"
settle_err_out="$(UPGRADE_REVIVE_ERRORS="$settle_errors" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" settle-not-live-errors "$settle_launched" "$settle_live")"
[ "$(printf '%s\n' "$settle_dead_out" | grep -c . || true)" -eq 1 ] \
  && jq -e --argjson want "$settle_dead_row" '. == $want' <<<"$settle_dead_out" >/dev/null \
  && [ -z "$settle_err_out" ] \
  && [ "$(grep -c . "$settle_errors" || true)" -eq 1 ] \
  && jq -e '.address=="t1" and .kind=="not_live" and .error=="exited right after relaunch"' "$settle_errors" >/dev/null \
  && ok "settle subcommands print dead rows and record not_live errors" \
  || bad "dead=$settle_dead_out err=$settle_err_out errs=$(cat "$settle_errors" 2>/dev/null)"

echo "== revive error producers write only through the errors file =="
producer_row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude"]}'
producer_errs="$FIX/producer-errors.jsonl"
: >"$producer_errs"
builder_out="$(printf '%s' "$producer_row" | UPGRADE_BUILDER_SUBCMD=hc-cmd UPGRADE_BUILDER_RC=7 \
  UPGRADE_BUILDER_STDERR='boom' UPGRADE_REVIVE_ERRORS="$producer_errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" builder-error)"
no_argv_out="$(printf '%s' "$producer_row" | UPGRADE_REVIVE_ERRORS="$producer_errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" no-argv-error)"
not_live_out="$(printf '%s' "$producer_row" | UPGRADE_REVIVE_ERRORS="$producer_errs" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" not-live-error)"
missing_env_rc=0
missing_env_out="$(printf '%s' "$producer_row" | env -u UPGRADE_REVIVE_ERRORS \
  python3 "$DIR/scripts/lib/upgrade_revive.py" not-live-error 2>&1)" || missing_env_rc=$?
[ "$builder_out" = "argv builder hc-cmd failed (exit 7): boom" ] \
  && [ -z "$no_argv_out" ] && [ -z "$not_live_out" ] \
  && [ "$(grep -c . "$producer_errs" || true)" -eq 3 ] \
  && jq -s -e 'any(.[]; .address=="t1" and .kind=="builder_error"
       and .error=="argv builder hc-cmd failed (exit 7): boom")' "$producer_errs" >/dev/null \
  && jq -s -e 'any(.[]; .address=="t1" and .kind=="no_argv"
       and .error=="launch argv builder produced no argv")' "$producer_errs" >/dev/null \
  && jq -s -e 'any(.[]; .address=="t1" and .kind=="not_live"
       and .error=="exited right after relaunch")' "$producer_errs" >/dev/null \
  && [ "$missing_env_rc" -ne 0 ] && echo "$missing_env_out" | grep -q 'UPGRADE_REVIVE_ERRORS' \
  && ! grep -qF '>>"$errors"' "$DIR/scripts/lib/agent-upgrade.sh" \
  && ok "revive error producers write only through the errors file" \
  || bad "builder=$builder_out no_argv=$no_argv_out not_live=$not_live_out missing_env_rc=$missing_env_rc missing_env=$missing_env_out errs=$(cat "$producer_errs" 2>/dev/null)"

echo "== settle waits once per non-empty launch batch and never for an empty one =="
init_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
empty_waits="$(grep -c . "$FIX/fixtures/sleep.log" || true)"
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"
write_hc_term t2 /config/wt claude2 "$sp" "$tbt" '["claude","--resume","s2"]'
write_hc_live_fixture t1 t2
rc2=0
out2="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc2=$?
batch_runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
batch_waits="$(grep -c . "$FIX/fixtures/sleep.log" || true)"
batch_wait_arg="$(sed -n 1p "$FIX/fixtures/sleep.log" 2>/dev/null || true)"
init_fixtures
sp="sp55555555555555555555555555555555"; tbt="tb55555555"
write_hc_term t1 /config/wt claude "$sp" "$tbt" '["claude"]' 99
printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
write_hc_live_fixture t1
printf '%s\n' 'PID ARGS' '4100099 claude' >"$FIX/fixtures/docker-top.txt"
rc3=0
out3="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc3=$?
fallback_waits="$(grep -c . "$FIX/fixtures/sleep.log" || true)"
[ "$rc" -eq 0 ] && [ "$empty_waits" -eq 0 ] \
  && [ "$rc2" -eq 0 ] && [ "$batch_runs" -eq 2 ] && [ "$batch_waits" -eq 1 ] \
  && [ "$batch_wait_arg" = "$SETTLE_SEC" ] \
  && [ "$rc3" -eq 0 ] && [ "$fallback_waits" -eq 2 ] \
  && ok "settle waits once per non-empty launch batch and never for an empty one" \
  || bad "rc=$rc empty=$empty_waits rc2=$rc2 runs=$batch_runs waits=$batch_waits wait_arg=$batch_wait_arg rc3=$rc3 fallback_waits=$fallback_waits out=$out2 out3=$out3"

echo "== core down at the settle check does not report the row exited =="
init_fixtures
touch "$FIX/fixtures/hc/core_down_after_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
[ "$rc" -eq 40 ] && [ ! -s "$errs" ] \
  && echo "$missing" | grep -q 'reason=not live after revive' \
  && ! echo "$out" | grep -q 'exited right after relaunch' \
  && ok "core down at the settle check does not report the row exited" \
  || bad "rc=$rc errs=$(cat "$errs" 2>/dev/null) missing=$missing out=$out"

echo "== settle live-list refresh failure with the core alive is loud and records a reason =="
init_fixtures
sp="sp66666666666666666666666666666666"; tb="tb66666666"
write_hc_term t1 /config/wt claude "$sp" "$tb" '["claude"]' 99
printf '%s\n' 'PID ARGS' '4100099 claude' >"$FIX/fixtures/docker-top.txt"
cat >"$FIX/deploy-ls-fails.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
touch "$FIX/fixtures/hc/ls_fails"
exit 0
EOS
chmod +x "$FIX/deploy-ls-fails.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-ls-fails.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
err_line="$(cat "$errs" 2>/dev/null || true)"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && [ "$runs" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude --continue" ] \
  && echo "$out" | grep -Eq 'dev-box: settle live-list refresh failed: hc ls failed' \
  && jq -e '.address=="t1" and .kind=="live_refresh" and .error=="live-list refresh failed: hc ls failed"' <<<"$err_line" >/dev/null \
  && echo "$missing" | grep -q 'reason=live-list refresh failed: hc ls failed' \
  && ! echo "$out" | grep -q 'not live after revive' \
  && ok "settle live-list refresh failure with the core alive is loud and records a reason" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") errs=$err_line missing=$missing out=$out"

# An unrelated terminal t90 is live after the recreate.
cat >"$FIX/deploy-other-terminal.sh" <<EOS
#!/usr/bin/env bash
jq -n '{address:"t90",cwd:"/config/other",foreground:{name:"bash",cwd:"/config/other",argv:["bash"]}}' >"$FIX/fixtures/hc/get/t90.json"
jq -n '{terminals:[{address:"t90"}]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/deploy-other-terminal.sh"

# settle_get_race <address pattern> <ended|listed|ls_fails|finished> <deploy script>:
# revives a bare claude and, once its --continue form launched, sets off the
# fake hc get window of that mode for the addresses matching the pattern in the
# settle read. The --continue form exits unless the mode is finished, which
# makes hc get answer with state "finished" instead.
settle_get_race() {
  init_fixtures
  write_hc_term t1 /config/wt claude sp66666666666666666666666666666666 tb66666666 '["claude"]'
  write_hc_live_fixture t1
  [ "$2" = finished ] || printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
  printf '0 %s %s --continue' "$1" "$2" >"$FIX/fixtures/hc/get_fails_after_run"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/$3" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  runs="$(sed -n 's/^run .* -- //p' "$FIX/fixtures/hc/calls.log" | paste -sd'|')"
  errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
}

echo "== terminal that ends during the settle read does not block the fallback =="
settle_get_race t90 ended deploy-other-terminal.sh
[ "$rc" -eq 0 ] && [ "$runs" = "claude --continue|claude" ] && [ ! -s "$errs" ] \
  && [ ! -f "$FIX/fixtures/hc/get_fails_after_run" ] \
  && [ "$(jq -c '[.terminals[].address]' "$FIX/fixtures/hc/ls.json")" = '["t-run-2"]' ] \
  && ! echo "$out" | grep -q 'MISSING:\|live-list refresh failed' \
  && ok "terminal that ends during the settle read does not block the fallback" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

for mode in listed ls_fails; do
  echo "== failed hc get in the settle read launches no fallback ($mode) =="
  settle_get_race t90 "$mode" deploy-other-terminal.sh
  [ "$rc" -eq 40 ] && [ "$runs" = "claude --continue" ] \
    && [ "$(jq -c '[.address,.kind,.error]' "$errs")" = '["t1","live_refresh","live-list refresh failed: hc get t90 failed"]' ] \
    && echo "$out" | grep -q 'MISSING: address=t1 .*reason=live-list refresh failed: hc get t90 failed$' \
    && ok "failed hc get in the settle read launches no fallback ($mode)" \
    || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"
done

echo "== --continue form that finishes in the settle read gets its fallback =="
settle_get_race t-run-1 finished strip-hc-deploy.sh
[ "$rc" -eq 0 ] && [ "$runs" = "claude --continue|claude" ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '[.terminals[].address]' "$FIX/fixtures/hc/ls.json")" = '["t-run-2"]' ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "--continue form that finishes in the settle read gets its fallback" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== fallback that finishes in the settle read is reported as exited =="
settle_get_race 't-run-[12]' finished strip-hc-deploy.sh
[ "$rc" -eq 40 ] && [ "$runs" = "claude --continue|claude" ] \
  && [ "$(jq -c '[.address,.kind,.error]' "$errs")" = '["t1","not_live","exited right after relaunch"]' ] \
  && echo "$out" | grep -q 'MISSING: address=t1 .*reason=exited right after relaunch$' \
  && ! echo "$out" | grep -q 'not live after revive' \
  && ok "fallback that finishes in the settle read is reported as exited" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== --continue rule lives in one shared helper =="
# hc-fixtures.sh is test data: it spells the launched form out.
cont_files="$(grep -rl --exclude='test-*.sh' --exclude='hc-fixtures.sh' --exclude-dir='__pycache__' -- '--continue' "$DIR/scripts" "$DIR/docker" 2>/dev/null | sort)"
[ "$cont_files" = "$DIR/scripts/lib/upgrade_hc_shared.py" ] \
  && ok "--continue rule lives in one shared helper" \
  || bad "--continue appears in: $cont_files"

echo "== bare claude row comes back in snapshot form when --continue exits =="
init_fixtures
sp="sp11111111111111111111111111111111"; tb="tb11111111"
printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t1 /config/wt claude "$sp" "$tb" '["claude"]' 99
printf '%s\n' 'PID ARGS' '4100099 claude' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
live_addr="$(jq -r '.terminals[0].address // empty' "$FIX/fixtures/hc/ls.json" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude --continue" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude" ] \
  && [ ! -s "$errs" ] && ! echo "$out" | grep -q 'MISSING:' \
  && [ -n "$live_addr" ] \
  && jq -e --arg sp "$sp" --arg tb "$tb" --arg addr "$live_addr" \
       '.address==$addr and .name=="claude" and .cwd=="/config/wt"
        and .labels["herdr.space"]==$sp and .labels["herdr.tab"]==$tb
        and .foreground.argv==["claude"]' "$FIX/fixtures/hc/get/$live_addr.json" >/dev/null \
  && ok "bare claude row comes back in snapshot form when --continue exits" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") errs=$(cat "$errs" 2>/dev/null) get=$(cat "$FIX/fixtures/hc/get/$live_addr.json" 2>/dev/null) out=$out"

echo "== grok prompt row launches --continue without the prompt and does not fall back =="
init_fixtures
sp="sp22222222222222222222222222222222"; tb="tb22222222"
write_hc_term t1 /config/wt grok "$sp" "$tb" '["grok","explain this repo"]' 99
printf '%s\n' 'PID ARGS' '4100099 grok explain this repo' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && [ "$runs" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name grok --cwd /config/wt -- grok --continue" ] \
  && [ ! -s "$errs" ] && ! echo "$out" | grep -q 'MISSING:' \
  && ok "grok prompt row launches --continue without the prompt and does not fall back" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") errs=$(cat "$errs" 2>/dev/null) out=$out"

# The prompt holds a newline and the row ends in an empty argument.
multiline_argv='["grok","Fix the bug\nThen run tests",""]'

echo "== multi-line prompt is dropped from the --continue launch =="
init_fixtures
sp="sp22222222222222222222222222222222"; tb="tb22222222"
write_hc_term t1 /config/wt grok "$sp" "$tb" "$multiline_argv"
write_hc_live_fixture t1
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
launched_argv="$(jq -c .foreground.argv "$FIX/fixtures/hc/get/t-run-1.json" 2>/dev/null || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . "$FIX/fixtures/hc/run.log")" -eq 1 ] \
  && [ "$launched_argv" = '["grok","--continue"]' ] \
  && ! grep -q 'Then run tests' "$FIX/fixtures/hc/calls.log" \
  && [ ! -s "$errs" ] && ! echo "$out" | grep -q 'MISSING:' \
  && ok "multi-line prompt is dropped from the --continue launch" \
  || bad "rc=$rc argv=$launched_argv errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== multi-line prompt --continue exits: no fallback and N/N fails =="
init_fixtures
printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t1 /config/wt grok "$sp" "$tb" "$multiline_argv"
write_hc_live_fixture t1
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
missing="$(echo "$out" | grep '^MISSING: address=t1 ' || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . "$FIX/fixtures/hc/run.log")" -eq 1 ] \
  && grep -q '^run .*-- grok --continue$' "$FIX/fixtures/hc/calls.log" \
  && ! grep -q 'Then run tests' "$FIX/fixtures/hc/calls.log" \
  && [ "$(grep -c '^MISSING: address=t1 ' <<<"$out")" -eq 1 ] \
  && echo "$missing" | grep -q 'reason=exited right after relaunch' \
  && jq -e '.address=="t1" and .kind=="not_live" and .error=="exited right after relaunch"' "$errs" >/dev/null \
  && ok "multi-line prompt --continue exits: no fallback and N/N fails" \
  || bad "rc=$rc errs=$(cat "$errs" 2>/dev/null) missing=$missing out=$out"

echo "== multi-line prompt prints one missing line in both styles =="
errs="$FIX/multiline-missing-errors.jsonl"
printf '%s\n' '{"address":"t1","error":"exited right after relaunch","kind":"not_live"}' >"$errs"
missing_json="$(jq -n '{missing:[{address:"t1",cwd:"/config/wt",name:"g",argv:["grok","Fix the bug\nThen run"],labels:{}}]}')"
upgrade_missing="$(UPGRADE_REVIVE_ERRORS="$errs" python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade <<<"$missing_json")"
deploy_missing="$(UPGRADE_REVIVE_ERRORS="$errs" python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing deploy <<<"$missing_json")"
want=' address=t1 name=g labels=- cwd=/config/wt argv=grok Fix the bug\nThen run reason=exited right after relaunch'
[ "$upgrade_missing" = "MISSING:$want" ] && [ "$deploy_missing" = "deploy: missing:$want" ] \
  && ok "multi-line prompt prints one missing line in both styles" \
  || bad "upgrade=$upgrade_missing deploy=$deploy_missing"

echo "== both --continue and snapshot forms exit: two launches and one revive error =="
init_fixtures
sp="sp33333333333333333333333333333333"; tb="tb33333333"
printf '/config/wt' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t1 /config/wt claude "$sp" "$tb" '["claude"]' 99
printf '%s\n' 'PID ARGS' '4100099 claude' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
lines="$(wc -l <"$errs" 2>/dev/null | tr -d ' ')"
err_line="$(cat "$errs" 2>/dev/null || true)"
missing="$(echo "$out" | grep 'MISSING: address=t1 ' || true)"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude --continue" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude" ] \
  && [ "$lines" = 1 ] \
  && jq -e '.address=="t1" and .kind=="not_live" and (.error|length)>0' <<<"$err_line" >/dev/null \
  && echo "$missing" | grep -q 'reason=exited right after relaunch' \
  && ! echo "$out" | grep -q 'hc run failed:' \
  && ok "both --continue and snapshot forms exit: two launches and one revive error" \
  || bad "rc=$rc lines=${lines:-0} runs=$(tr '\n' '|' <<<"$runs") errs=$err_line missing=$missing out=$out"

echo "== row already recorded with --continue has no fallback =="
init_fixtures
sp="sp44444444444444444444444444444444"; tb="tb44444444"
printf '/config/wt' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t1 /config/wt claude "$sp" "$tb" '["claude","--continue"]' 99
printf '%s\n' 'PID ARGS' '4100099 claude --continue' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
lines="$(wc -l <"$errs" 2>/dev/null | tr -d ' ')"
err_line="$(cat "$errs" 2>/dev/null || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && [ "$runs" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name claude --cwd /config/wt -- claude --continue" ] \
  && [ "$lines" = 1 ] \
  && jq -e '.address=="t1" and .kind=="not_live" and .error=="exited right after relaunch"' <<<"$err_line" >/dev/null \
  && echo "$out" | grep -q 'MISSING: address=t1 .*reason=exited right after relaunch' \
  && ok "row already recorded with --continue has no fallback" \
  || bad "rc=$rc lines=${lines:-0} runs=$(tr '\n' '|' <<<"$runs") errs=$err_line out=$out"

# Prompt shapes from the shared fixtures: the launched argv and the
# snapshot-form fallback are built in one place for every agent and case.
prompt_case_row() { # <agent> <mode> <argv-json>
  jq -nc --arg agent "$1" --arg mode "$2" --argjson argv "$3" \
    '{address:"t1",cwd:"/wt",name:$agent,labels:{"herdr.space":"spW","herdr.tab":"tbW"},
      argv:$argv,mode:$mode,source:"hc"}'
}
prompt_get() { # <address> <cwd> <argv-json> <space> <tab>
  local labels
  labels="$(jq -nc --arg sp "$4" --arg tb "$5" '{"herdr.space":$sp,"herdr.tab":$tb}')"
  hc_get_body "$1" "$2" "$3" "$labels" >"$FIX/fixtures/hc/get/$1.json"
}

echo "== launch argv drops prompts and keeps options, ids and print jobs =="
while IFS='|' read -r case_name agent mode argv launch had_prompt reason; do
  [ -n "$case_name" ] || continue
  row="$(prompt_case_row "$agent" "$mode" "$argv")"
  jq -nc --argjson r "$row" '{agents:[$r]}' >"$FIX/prompt-snap.json"
  : >"$FIX/prompt-hc.out"; : >"$FIX/prompt-hc.err"; hc_rc=0
  printf '%s' "$row" | UPGRADE_SNAPSHOT_FILE="$FIX/prompt-snap.json" UPGRADE_HC_OUTLIVE=0 \
    python3 "$DIR/scripts/lib/upgrade_revive.py" hc-cmd >"$FIX/prompt-hc.out" 2>"$FIX/prompt-hc.err" || hc_rc=$?
  if [ "$launch" = "-" ]; then
    [ "$hc_rc" -ne 0 ] && grep -qF -- "$reason" "$FIX/prompt-hc.err" \
      && ok "not launched (uncertain prompt): $case_name" \
      || bad "uncertain $case_name rc=$hc_rc err=$(cat "$FIX/prompt-hc.err")"
  else
    launched="$(jq -c '.[index("--")+1:]' "$FIX/prompt-hc.out" 2>/dev/null || true)"
    [ "$hc_rc" -eq 0 ] && [ "$launched" = "$(jq -c . <<<"$launch")" ] \
      && ok "launch argv: $case_name" \
      || bad "launch $case_name rc=$hc_rc got=$launched want=$launch err=$(cat "$FIX/prompt-hc.err")"
  fi
done < <(hc_prompt_cases)

echo "== snapshot-form fallback only for prompt-free rows that changed =="
while IFS='|' read -r case_name agent mode argv launch had_prompt reason; do
  [ -n "$case_name" ] || continue
  row="$(prompt_case_row "$agent" "$mode" "$argv")"
  jq -nc --argjson r "$row" '{agents:[$r]}' >"$FIX/prompt-snap.json"
  : >"$FIX/prompt-fb.out"; fb_rc=0
  printf '%s' "$row" | UPGRADE_SNAPSHOT_FILE="$FIX/prompt-snap.json" UPGRADE_HC_OUTLIVE=0 \
    python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd >"$FIX/prompt-fb.out" 2>/dev/null || fb_rc=$?
  if [ "$launch" = "-" ] || [ "$had_prompt" = 1 ] \
    || [ "$(jq -c . <<<"$launch")" = "$(jq -c . <<<"$argv")" ]; then
    [ "$fb_rc" -eq 4 ] && [ ! -s "$FIX/prompt-fb.out" ] \
      && ok "no snapshot-form fallback: $case_name" \
      || bad "fallback $case_name rc=$fb_rc out=$(nul_json <"$FIX/prompt-fb.out")"
  else
    fb_json="$(nul_json <"$FIX/prompt-fb.out")"
    fb_tail="$(jq -c '.[index("--")+1:]' <<<"$fb_json")"
    [ "$fb_rc" -eq 0 ] && [ "$fb_tail" = "$(jq -c . <<<"$argv")" ] \
      && ok "snapshot-form fallback: $case_name" \
      || bad "fallback $case_name rc=$fb_rc got=$fb_tail want=$(jq -c . <<<"$argv")"
  fi
done < <(hc_prompt_cases)

echo "== uncertain prompt rows are unrevivable and never launched =="
while IFS='|' read -r case_name agent mode argv launch had_prompt reason; do
  [ "$launch" = "-" ] || continue
  init_fixtures
  hc_get_body t1 /config/wt "$argv" >"$FIX/fixtures/hc/get/t1.json"
  write_hc_live_fixture t1
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  no_run=1; grep -q '^run ' "$FIX/fixtures/hc/calls.log" && no_run=0
  [ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
    && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
    && echo "$out" | grep -qF -- "$reason" \
    && [ "$no_run" -eq 1 ] && [ ! -s "$FIX/fixtures/hc/run.log" ] \
    && ok "unrevivable before recreate: $case_name" \
    || bad "unrevivable $case_name rc=$rc out=$out calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log")"
  rc=0
  out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" \
    run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  missing="$(grep '^MISSING: address=t1 ' <<<"$out" || true)"
  no_run=1; grep -q '^run ' "$FIX/fixtures/hc/calls.log" && no_run=0
  [ "$rc" -eq 40 ] && [ "$no_run" -eq 1 ] && [ ! -s "$FIX/fixtures/hc/run.log" ] \
    && [ -n "$missing" ] && echo "$missing" | grep -qF -- "$reason" \
    && ok "missing after ack, never launched: $case_name" \
    || bad "acked $case_name rc=$rc missing=$missing calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"
done < <(hc_prompt_cases)

echo "== prompt-free opencode row keeps snapshot-form fallback =="
init_fixtures
sp="sp77777777777777777777777777777777"; tb="tb77777777"
printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t1 /config/wt opencode "$sp" "$tb" '["opencode","--auto"]' 99
write_hc_live_fixture t1
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first="$(sed -n 1p <<<"$runs")"; second="$(sed -n 2p <<<"$runs")"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name opencode --cwd /config/wt -- opencode --continue --auto" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tb --name opencode --cwd /config/wt -- opencode --auto" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "prompt-free opencode row keeps snapshot-form fallback" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== --continue rows of different agents in one folder both launch =="
init_fixtures
prompt_get t1 /config/a '["claude","--model","x","PROMPT_ALPHA"]' spA tb1
prompt_get t2 /config/a '["grok","PROMPT_BETA"]' spA tb2
write_hc_live_fixture t1 t2
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && grep -q -- '-- claude --continue --model x$' <<<"$runs" \
  && grep -q -- '-- grok --continue$' <<<"$runs" \
  && ! grep -q 'PROMPT_' "$FIX/fixtures/hc/calls.log" \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "--continue rows of different agents in one folder both launch" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== --continue rows of one agent in different folders both launch =="
init_fixtures
prompt_get t1 /config/a '["claude","PROMPT_A"]' spA tb1
prompt_get t2 /config/b '["claude","PROMPT_B"]' spB tb2
write_hc_live_fixture t1 t2
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$(grep -c -- '-- claude --continue$' <<<"$runs")" -eq 2 ] \
  && ! grep -q 'PROMPT_' "$FIX/fixtures/hc/calls.log" \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "--continue rows of one agent in different folders both launch" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== two --continue rows of one agent in one folder are unrevivable =="
init_fixtures
prompt_get t1 /config/wt '["claude","PROMPT_ONE"]' spW tb1
prompt_get t2 /config/wt '["claude","PROMPT_TWO"]' spW tb2
write_hc_live_fixture t1 t2
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'unrevivable: 2 item(s)' \
  && [ "$(grep -c -- '--continue cannot be told apart' <<<"$out")" -ge 2 ] \
  && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "two --continue rows of one agent in one folder are unrevivable" \
  || bad "rc=$rc out=$out calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log")"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
missing="$(grep '^MISSING: address=' <<<"$out" || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$missing")" -eq 2 ] \
  && grep -q '^MISSING: address=t1 .*--continue cannot be told apart' <<<"$missing" \
  && grep -q '^MISSING: address=t2 .*--continue cannot be told apart' <<<"$missing" \
  && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ! grep -q 'PROMPT_' "$FIX/fixtures/hc/calls.log" \
  && ok "two --continue rows stay missing after the ack and are never launched" \
  || bad "rc=$rc missing=$missing calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== a no-id row beside an id row in one folder is unrevivable =="
init_fixtures
prompt_get t1 /config/wt '["claude","--resume","sess-id"]' spW tb1
prompt_get t2 /config/wt '["claude","PROMPT_SIDE"]' spW tb2
write_hc_live_fixture t1 t2
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
  && echo "$out" | grep -q -- '--continue cannot be told apart' \
  && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "a no-id row beside an id row in one folder is unrevivable" \
  || bad "rc=$rc out=$out calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log")"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
missing="$(grep '^MISSING: address=' <<<"$out" || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && grep -q -- '-- claude --resume sess-id$' <<<"$runs" \
  && ! grep -q 'PROMPT_SIDE' "$FIX/fixtures/hc/calls.log" \
  && [ "$(grep -c . <<<"$missing")" -eq 1 ] \
  && grep -q '^MISSING: address=t2 .*--continue cannot be told apart' <<<"$missing" \
  && ok "the id row launches and the no-id row stays missing after the ack" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") missing=$missing out=$out"

echo "== launch results separate builder no-argv from no fallback =="
same_row='{"address":"t1","cwd":"/wt","argv":["claude","--continue"],"labels":{"herdr.space":"sp1","herdr.tab":"tb1"},"mode":"tui","source":"hc","name":"claude"}'
jq -nc --argjson a "$same_row" '{agents:[$a]}' >"$FIX/no-fallback-snap.json"
fallback_code=0
fallback_out="$(printf '%s' "$same_row" | UPGRADE_SNAPSHOT_FILE="$FIX/no-fallback-snap.json" UPGRADE_HC_OUTLIVE=0 \
  python3 "$DIR/scripts/lib/upgrade_revive.py" fallback-cmd 2>/dev/null)" || fallback_code=$?
[ "$fallback_code" -eq 4 ] && [ -z "$fallback_out" ] \
  && ok "fallback-cmd reports no fallback with its own exit code" \
  || bad "rc=$fallback_code out=$fallback_out"

no_argv_row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude"],"mode":"tui","source":"hc"}'
jq -nc --argjson a "$no_argv_row" '{agents:[$a]}' >"$FIX/no-argv-snap.json"
mkdir -p "$FIX/builder-lib"
cat >"$FIX/builder-lib/upgrade_revive.py" <<'EOS'
#!/usr/bin/env python3
import os, sys
if sys.argv[1:2] == ["hc-cmd"]:
    sys.exit(0)
os.execv(sys.executable, [sys.executable, os.environ["REAL_REVIVE_PY"], *sys.argv[1:]])
EOS
chmod +x "$FIX/builder-lib/upgrade_revive.py"
: >"$FIX/builder-launched.jsonl"
: >"$FIX/builder-errors.jsonl"
builder_rc=0
(
  export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$FIX/builder-lib" REAL_REVIVE_PY="$DIR/scripts/lib/upgrade_revive.py"
  export PATH="$BIN:/bin:/usr/bin"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/agent-upgrade.sh"
  _upgrade_launch_hc_row dev-box dev "$FIX/no-argv-snap.json" 0 "$no_argv_row" \
    hc-cmd "$FIX/builder-launched.jsonl" "$FIX/builder-errors.jsonl" --nul
) || builder_rc=$?
fallback_helper_rc=0
(
  export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib"
  export PATH="$BIN:/bin:/usr/bin"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/agent-upgrade.sh"
  _upgrade_launch_hc_row dev-box dev "$FIX/no-fallback-snap.json" 0 "$same_row" \
    fallback-cmd "$FIX/builder-launched.jsonl" "$FIX/builder-errors.jsonl"
) || fallback_helper_rc=$?
no_argv_missing="$(jq -n --argjson a "$no_argv_row" '{missing:[$a]}' \
  | UPGRADE_REVIVE_ERRORS="$FIX/builder-errors.jsonl" python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
[ "$builder_rc" -eq 2 ] && [ "$fallback_helper_rc" -eq 4 ] \
  && [ ! -s "$FIX/builder-launched.jsonl" ] \
  && jq -e '.address=="t1" and .kind=="no_argv" and .error=="launch argv builder produced no argv"' \
       "$FIX/builder-errors.jsonl" >/dev/null \
  && echo "$no_argv_missing" | grep -q 'reason=launch argv builder produced no argv' \
  && ! echo "$no_argv_missing" | grep -q 'hc run failed:' \
  && ok "launch results separate builder no-argv from no fallback" \
  || bad "builder_rc=$builder_rc fallback_rc=$fallback_helper_rc errs=$(cat "$FIX/builder-errors.jsonl" 2>/dev/null) missing=$no_argv_missing"

echo "== argv builder failure records a revive error for the row =="
fail_row='{"address":"t1","cwd":"/config/wt","name":"claude","labels":{},"argv":["claude"],"mode":"tui","source":"hc"}'
: >"$FIX/builder-fail-launched.jsonl"
: >"$FIX/builder-fail-errors.jsonl"
builder_fail_rc=0
builder_fail_out="$(
  (
    export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib"
    export PATH="$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/agent-upgrade.sh"
    _upgrade_launch_hc_row dev-box dev "$FIX/no-such-snapshot.json" 0 "$fail_row" \
      hc-cmd "$FIX/builder-fail-launched.jsonl" "$FIX/builder-fail-errors.jsonl" --nul
  ) 2>&1
)" || builder_fail_rc=$?
builder_fail_missing="$(jq -n --argjson a "$fail_row" '{missing:[$a]}' \
  | UPGRADE_REVIVE_ERRORS="$FIX/builder-fail-errors.jsonl" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
builder_fail_record="$(jq -r '.error' "$FIX/builder-fail-errors.jsonl" 2>/dev/null)"
builder_fail_logged="$(sed -n 's/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] dev-box: //p' <<<"$builder_fail_out" | tail -n 1)"
builder_fail_reason="${builder_fail_missing#*reason=}"
[ "$builder_fail_rc" -eq 1 ] \
  && [ ! -s "$FIX/builder-fail-launched.jsonl" ] \
  && [ "$(grep -c . "$FIX/builder-fail-errors.jsonl" || true)" -eq 1 ] \
  && jq -e '.address=="t1" and .kind=="builder_error"
       and (.error | startswith("argv builder hc-cmd failed (exit 1): "))
       and (.error | contains("no-such-snapshot.json"))' \
       "$FIX/builder-fail-errors.jsonl" >/dev/null \
  && [ -n "$builder_fail_record" ] \
  && [ "$builder_fail_logged" = "$builder_fail_record" ] \
  && [ "$builder_fail_reason" = "$builder_fail_record" ] \
  && echo "$builder_fail_out" | grep -q 'argv builder hc-cmd failed (exit 1):' \
  && echo "$builder_fail_missing" | grep -q '^MISSING: address=t1 ' \
  && echo "$builder_fail_missing" | grep -q 'reason=argv builder hc-cmd failed (exit 1):' \
  && echo "$builder_fail_missing" | grep -q 'no-such-snapshot.json' \
  && ! echo "$builder_fail_missing" | grep -q 'hc run failed:' \
  && ! echo "$builder_fail_missing" | grep -q 'reason=not live after revive' \
  && ok "argv builder failure records a revive error for the row" \
  || bad "rc=$builder_fail_rc out=$builder_fail_out errs=$(cat "$FIX/builder-fail-errors.jsonl" 2>/dev/null) missing=$builder_fail_missing record=$builder_fail_record logged=$builder_fail_logged"

echo "== fallback builder failure records a revive error for the row =="
: >"$FIX/builder-fail-errors.jsonl"
fallback_fail_rc=0
fallback_fail_out="$(
  (
    export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib"
    export PATH="$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/agent-upgrade.sh"
    _upgrade_launch_hc_row dev-box dev "$FIX/no-such-snapshot.json" 0 "$fail_row" \
      fallback-cmd "$FIX/builder-fail-launched.jsonl" "$FIX/builder-fail-errors.jsonl"
  ) 2>&1
)" || fallback_fail_rc=$?
fallback_fail_missing="$(jq -n --argjson a "$fail_row" '{missing:[$a]}' \
  | UPGRADE_REVIVE_ERRORS="$FIX/builder-fail-errors.jsonl" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
fallback_fail_record="$(jq -r '.error' "$FIX/builder-fail-errors.jsonl" 2>/dev/null)"
fallback_fail_logged="$(sed -n 's/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] dev-box: //p' <<<"$fallback_fail_out" | tail -n 1)"
fallback_fail_reason="${fallback_fail_missing#*reason=}"
[ "$fallback_fail_rc" -eq 1 ] \
  && [ ! -s "$FIX/builder-fail-launched.jsonl" ] \
  && [ "$(grep -c . "$FIX/builder-fail-errors.jsonl" || true)" -eq 1 ] \
  && jq -e '.address=="t1" and .kind=="builder_error"
       and (.error | startswith("argv builder fallback-cmd failed (exit 1): "))
       and (.error | contains("no-such-snapshot.json"))' \
       "$FIX/builder-fail-errors.jsonl" >/dev/null \
  && [ -n "$fallback_fail_record" ] \
  && [ "$fallback_fail_logged" = "$fallback_fail_record" ] \
  && [ "$fallback_fail_reason" = "$fallback_fail_record" ] \
  && echo "$fallback_fail_out" | grep -q 'argv builder fallback-cmd failed (exit 1):' \
  && echo "$fallback_fail_missing" | grep -q 'reason=argv builder fallback-cmd failed (exit 1):' \
  && ! echo "$fallback_fail_missing" | grep -q 'hc run failed:' \
  && ok "fallback builder failure records a revive error for the row" \
  || bad "rc=$fallback_fail_rc out=$fallback_fail_out errs=$(cat "$FIX/builder-fail-errors.jsonl" 2>/dev/null) missing=$fallback_fail_missing record=$fallback_fail_record logged=$fallback_fail_logged"

echo "== builder failure log and revive error share the python-built reason =="
mkdir -p "$FIX/reason-lib"
cat >"$FIX/reason-lib/upgrade_revive.py" <<'EOS'
#!/usr/bin/env python3
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("real_revive", os.environ["REAL_REVIVE_PY"])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.builder_error_reason = lambda subcmd, rc, stderr: f"python reason {subcmd} {rc} {' '.join(stderr.split())}"
mod.main()
EOS
chmod +x "$FIX/reason-lib/upgrade_revive.py"
: >"$FIX/builder-fail-launched.jsonl"
: >"$FIX/reason-errors.jsonl"
reason_rc=0
reason_out="$(
  (
    export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$FIX/reason-lib" REAL_REVIVE_PY="$DIR/scripts/lib/upgrade_revive.py"
    export PATH="$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/agent-upgrade.sh"
    _upgrade_launch_hc_row dev-box dev "$FIX/no-such-snapshot.json" 0 "$fail_row" \
      hc-cmd "$FIX/builder-fail-launched.jsonl" "$FIX/reason-errors.jsonl" --nul
  ) 2>&1
)" || reason_rc=$?
reason_record="$(jq -r '.error' "$FIX/reason-errors.jsonl" 2>/dev/null)"
reason_logged="$(sed -n 's/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] dev-box: //p' <<<"$reason_out" | tail -n 1)"
reason_missing="$(jq -n --argjson a "$fail_row" '{missing:[$a]}' \
  | UPGRADE_REVIVE_ERRORS="$FIX/reason-errors.jsonl" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
reason_missing_text="${reason_missing#*reason=}"
[ "$reason_rc" -eq 1 ] \
  && [ ! -s "$FIX/builder-fail-launched.jsonl" ] \
  && [ "$(grep -c . "$FIX/reason-errors.jsonl" || true)" -eq 1 ] \
  && [[ "$reason_record" == "python reason hc-cmd 1 "*"no-such-snapshot.json"* ]] \
  && [ "$reason_logged" = "$reason_record" ] \
  && [ "$reason_missing_text" = "$reason_record" ] \
  && ok "builder failure log and revive error share the python-built reason" \
  || bad "rc=$reason_rc log=$reason_logged record=$reason_record errs=$(cat "$FIX/reason-errors.jsonl" 2>/dev/null) missing=$reason_missing"

echo "== argv builder stderr reaches python raw and is normalized once =="
mkdir -p "$FIX/raw-stderr-lib"
cat >"$FIX/raw-stderr-lib/upgrade_revive.py" <<'EOS'
#!/usr/bin/env python3
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("real_revive", os.environ["REAL_REVIVE_PY"])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
subcmd = sys.argv[1] if len(sys.argv) > 1 else ""
if subcmd == "hc-cmd":
    sys.stderr.write("first  line\nsecond line  \n")
    sys.exit(7)
if subcmd == "builder-error":
    with open(os.environ["UPGRADE_TEST_BUILDER_STDERR_FILE"], "w", encoding="utf-8") as f:
        f.write(os.environ.get("UPGRADE_BUILDER_STDERR", ""))
mod.main()
EOS
chmod +x "$FIX/raw-stderr-lib/upgrade_revive.py"
: >"$FIX/builder-fail-launched.jsonl"
: >"$FIX/raw-stderr-errors.jsonl"
raw_stderr_rc=0
raw_stderr_out="$(
  (
    export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$FIX/raw-stderr-lib" REAL_REVIVE_PY="$DIR/scripts/lib/upgrade_revive.py"
    export UPGRADE_TEST_BUILDER_STDERR_FILE="$FIX/raw-stderr-passed.txt"
    export PATH="$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/agent-upgrade.sh"
    _upgrade_launch_hc_row dev-box dev "$FIX/no-such-snapshot.json" 0 "$fail_row" \
      hc-cmd "$FIX/builder-fail-launched.jsonl" "$FIX/raw-stderr-errors.jsonl" --nul
  ) 2>&1
)" || raw_stderr_rc=$?
raw_record="$(jq -r '.error' "$FIX/raw-stderr-errors.jsonl" 2>/dev/null)"
raw_logged="$(sed -n 's/^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] dev-box: //p' <<<"$raw_stderr_out" | tail -n 1)"
raw_missing="$(jq -n --argjson a "$fail_row" '{missing:[$a]}' \
  | UPGRADE_REVIVE_ERRORS="$FIX/raw-stderr-errors.jsonl" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
raw_missing_text="${raw_missing#*reason=}"
[ "$raw_stderr_rc" -eq 1 ] \
  && [ ! -s "$FIX/builder-fail-launched.jsonl" ] \
  && [ "$(wc -l <"$FIX/raw-stderr-passed.txt" | tr -d ' ')" -eq 1 ] \
  && [ "$raw_record" = "argv builder hc-cmd failed (exit 7): first line second line" ] \
  && [ "$raw_logged" = "$raw_record" ] \
  && [ "$raw_missing_text" = "$raw_record" ] \
  && ok "argv builder stderr reaches python raw and is normalized once" \
  || bad "rc=$raw_stderr_rc passed=$(printf '%q' "$(cat "$FIX/raw-stderr-passed.txt" 2>/dev/null)") log=$raw_logged record=$raw_record missing=$raw_missing"

echo "== hc attach row launches last at its target's live address =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
snap_order="$(jq -r '[.agents[].address] | join(",")' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$snap_order" = "t27,t26" ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --resume s1" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach t-run-1" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "hc attach row launches last at its target's live address" \
  || bad "rc=$rc order=$snap_order runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== hc attach row points at its target's fallback address =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
third="$(sed -n 3p <<<"$runs")"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 3 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --continue" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude" ] \
  && [ "$third" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach t-run-2" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "hc attach row points at its target's fallback address" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

# A prompt-started agent has no resume id: it comes back as --continue, and an
# attach to it follows it there.
echo "== hc attach row follows a target that survives in the --continue form =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","fix the login bug"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$(sed -n 1p <<<"$runs")" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --continue" ] \
  && [ "$(sed -n 2p <<<"$runs")" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach t-run-1" ] \
  && ! echo "$out" | grep -qE 'MISSING:|was not revived' \
  && ok "hc attach row follows a target that survives in the --continue form" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

# The target is already back in the --continue form when the revive starts.
echo "== hc attach row follows a target that came back as --continue before the revive =="
init_fixtures
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","fix the login bug"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_live_fixture t27 t26
write_hc_term t9 /config/wt claude "$sp" "$tbt" '["claude","--continue"]'
cat >"$FIX/continue-back-deploy.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[{address:"t9"}]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/continue-back-deploy.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/continue-back-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] \
  && [ "$runs" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach t9" ] \
  && ! echo "$out" | grep -qE 'MISSING:|was not revived' \
  && ok "hc attach row follows a target that came back as --continue before the revive" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== hc attach row whose target is not revived is not launched =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"; tbb="tb33333333"
write_hc_term t26 /config/wt held "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_term t28 /config/wt attacher2 "$sp" "$tbb" '["hc","attach","held"]'
write_hc_live_fixture t27 t28 t26
printf 'held' >"$FIX/fixtures/hc/name_taken"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/hc/name_taken"
attach_runs="$(grep -c -- '-- hc attach' "$FIX/fixtures/hc/calls.log" || true)"
missing27="$(echo "$out" | grep 'MISSING: address=t27 ' || true)"
missing28="$(echo "$out" | grep 'MISSING: address=t28 ' || true)"
errs_file="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
[ "$rc" -eq 40 ] && [ "$attach_runs" -eq 0 ] \
  && echo "$missing27" | grep -q 'reason=target t26 was not revived' \
  && echo "$missing28" | grep -q 'reason=target held was not revived' \
  && jq -r 'select(.kind=="missing_target") | .error' "$errs_file" | grep -qx 'target t26 was not revived' \
  && jq -r 'select(.kind=="missing_target") | .error' "$errs_file" | grep -qx 'target held was not revived' \
  && ok "hc attach row whose target is not revived is not launched" \
  || bad "rc=$rc attach_runs=$attach_runs missing27=$missing27 missing28=$missing28 errs=$(cat "$errs_file" 2>/dev/null) out=$out"

echo "== unparseable hc attach row is recorded and does not stop other attach rows =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"; tbb="tb33333333"; tbc="tb44444444"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_term t28 /config/wt badattacher "$sp" "$tbb" '["hc","attach","--newopt","t26"]'
write_hc_term t29 /config/wt attacher2 "$sp" "$tbc" '["hc","attach","--json","t26"]'
write_hc_live_fixture t28 t29 t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
errs_file="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
missing="$(echo "$out" | grep '^MISSING:' || true)"
err_line="$(cat "$errs_file" 2>/dev/null || true)"
[ "$rc" -eq 40 ] && [ "$(grep -c . <<<"$runs")" -eq 3 ] \
  && ! echo "$runs" | grep -q -- '--newopt' \
  && echo "$runs" | grep -qxF "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --resume s1" \
  && echo "$runs" | grep -qxF "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach t-run-1" \
  && echo "$runs" | grep -qxF "run --bg --label herdr.space=$sp --label herdr.tab=$tbc --name attacher2 --cwd /config/wt -- hc attach --json t-run-1" \
  && [ "$(grep -c . <<<"$missing")" -eq 1 ] \
  && echo "$missing" | grep -q '^MISSING: address=t28 ' \
  && echo "$missing" | grep -q -- "--newopt" \
  && ! echo "$missing" | grep -q 'reason=not live after revive' \
  && jq -e '.address=="t28" and .kind=="unparseable_attach" and (.error | contains("--newopt"))' <<<"$err_line" >/dev/null \
  && ok "unparseable hc attach row is recorded and does not stop other attach rows" \
  || bad "rc=$rc lines=$(grep -c . <<<"$runs") runs=$(tr '\n' '|' <<<"$runs") missing=$missing errs=$err_line out=$out"

# revive_reason <address>: the reason on the MISSING line for address in $out.
revive_reason() { sed -n "s/^MISSING: address=$1 .* reason=//p" <<<"$out"; }

echo "== failed live-list refresh between attach launches keeps the launched target pending =="
init_fixtures
sp="sp11111111111111111111111111111111"
write_hc_term t26 /config/wt claude "$sp" tb11111111 '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attB "$sp" tb22222222 '["hc","attach","t26"]'
write_hc_term t28 /config/wt attC "$sp" tb33333333 '["hc","attach","--json","t26"]'
write_hc_term t29 /config/wt attD "$sp" tb44444444 '["hc","attach","t27"]'
write_hc_term t30 /config/wt attE "$sp" tb55555555 '["hc","attach","--json","t27"]'
write_hc_live_fixture t26 t27 t28 t29 t30
# The refreshes before t28 and t29 fail; the one before t30 answers.
printf '0 2 hc attach t-run-1' >"$FIX/fixtures/hc/ls_fails_after_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
attach_runs="$(sed -n 's/^run .* -- \(hc attach\)/\1/p' "$FIX/fixtures/hc/calls.log" | paste -sd'|')"
errs="$FIX/bk/dev-box-preupgrade-teststamp/revive-errors.jsonl"
[ "$rc" -eq 40 ] \
  && [ "$attach_runs" = "hc attach t-run-1|hc attach --json t-run-1|hc attach --json t-run-2" ] \
  && [ "$(jq -c '[.address,.kind,.error]' "$errs")" = '["t29","live_refresh","live-list refresh failed: hc ls failed"]' ] \
  && [ "$(grep -c '^MISSING:' <<<"$out")" -eq 1 ] \
  && [ "$(revive_reason t29)" = "live-list refresh failed: hc ls failed" ] \
  && [ "$(grep -c 'dev-box: attach live-list refresh failed: hc ls failed' <<<"$out")" -eq 2 ] \
  && ok "failed live-list refresh between attach launches keeps the launched target pending" \
  || bad "rc=$rc attach_runs=$attach_runs errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== failed refresh does not hide an attach target whose own launch failed =="
init_fixtures
write_hc_term t26 /config/wt claude "$sp" tb11111111 '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attB "$sp" tb22222222 '["hc","attach","t26"]'
write_hc_term t28 /config/refused attC "$sp" tb33333333 '["hc","attach","t26"]'
write_hc_term t29 /config/wt attD "$sp" tb44444444 '["hc","attach","t28"]'
write_hc_live_fixture t26 t27 t28 t29
printf '/config/refused' >"$FIX/fixtures/hc/run_fails_in"
printf '0 2 hc attach t-run-1' >"$FIX/fixtures/hc/ls_fails_after_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && [ "$(grep -c '^MISSING:' <<<"$out")" -eq 2 ] \
  && [[ "$(revive_reason t28)" == "hc run failed: spawn_failed:"* ]] \
  && [ "$(revive_reason t29)" = "target t28 was not revived" ] \
  && ok "failed refresh does not hide an attach target whose own launch failed" \
  || bad "rc=$rc t28=$(revive_reason t28) t29=$(revive_reason t29) out=$out"

echo "== failed initial live list of the attach phase launches no attach and says why =="
init_fixtures
write_hc_term t26 /config/wt claude "$sp" tb11111111 '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attB "$sp" tb22222222 '["hc","attach","t26"]'
write_hc_term t28 /config/wt attC "$sp" tb33333333 '["hc","attach","machine/t7"]'
write_hc_term t29 /config/wt attD "$sp" tb44444444 '["hc","attach","--newopt","t26"]'
write_hc_term t30 /config/wt attE "$sp" tb55555555 '["hc","attach","gone"]'
write_hc_live_fixture t26 t27 t28 t29 t30
# The settle of the rest phase reads the list; the attach phase cannot.
printf '1 1 claude --resume s1' >"$FIX/fixtures/hc/ls_fails_after_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && [ "$(grep -c '^run ' "$FIX/fixtures/hc/calls.log")" -eq 1 ] \
  && [ "$(grep -c '^MISSING:' <<<"$out")" -eq 4 ] \
  && [ "$(revive_reason t27)" = "live-list refresh failed: hc ls failed" ] \
  && [ "$(revive_reason t28)" = "live-list refresh failed: hc ls failed" ] \
  && [[ "$(revive_reason t29)" == *"--newopt"* ]] \
  && [ "$(revive_reason t30)" = "target gone was not revived" ] \
  && ok "failed initial live list of the attach phase launches no attach and says why" \
  || bad "rc=$rc runs=$(grep '^run ' "$FIX/fixtures/hc/calls.log") out=$out"

# attach_get_race <address> <ended|listed|ls_fails|finished> <deploy script>:
# revives t26 and an attach to it, and sets off the fake hc get window of that
# mode for the address in the first read of the attach phase (the settle of the
# rest phase reads the address first).
attach_get_race() {
  init_fixtures
  write_hc_term t26 /config/wt claude "$sp" tb11111111 '["claude","--resume","s1"]'
  write_hc_term t27 /config/wt attB "$sp" tb22222222 '["hc","attach","t26"]'
  write_hc_live_fixture t26 t27
  printf '1 %s %s claude --resume s1' "$1" "$2" >"$FIX/fixtures/hc/get_fails_after_run"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/$3" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  runs="$(sed -n 's/^run .* -- //p' "$FIX/fixtures/hc/calls.log" | paste -sd'|')"
}

echo "== terminal that ends during the first attach read does not block the attach =="
attach_get_race t90 ended deploy-other-terminal.sh
[ "$rc" -eq 0 ] && [ "$runs" = "claude --resume s1|hc attach t-run-1" ] && [ ! -s "$errs" ] \
  && [ "$(jq -c '[.terminals[].address]' "$FIX/fixtures/hc/ls.json")" = '["t-run-1","t-run-2"]' ] \
  && ! echo "$out" | grep -q 'MISSING:\|live-list refresh failed' \
  && ok "terminal that ends during the first attach read does not block the attach" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

for mode in listed ls_fails; do
  echo "== failed hc get in the first attach read launches no attach ($mode) =="
  attach_get_race t90 "$mode" deploy-other-terminal.sh
  [ "$rc" -eq 40 ] && [ "$runs" = "claude --resume s1" ] \
    && [ "$(jq -c '[.address,.kind,.error]' "$errs")" = '["t27","live_refresh","live-list refresh failed: hc get t90 failed"]' ] \
    && [ "$(revive_reason t27)" = "live-list refresh failed: hc get t90 failed" ] \
    && ok "failed hc get in the first attach read launches no attach ($mode)" \
    || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"
done

echo "== target that finishes in the first attach read launches no attach =="
# The settle read sees t-run-1 live; it finishes before the attach read's hc get.
attach_get_race t-run-1 finished strip-hc-deploy.sh
[ "$rc" -eq 40 ] && [ "$runs" = "claude --resume s1" ] \
  && [ "$(revive_reason t27)" = "target t26 was not revived" ] \
  && ! echo "$out" | grep -q 'live-list refresh failed' \
  && ok "target that finishes in the first attach read launches no attach" \
  || bad "rc=$rc runs=$runs errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== core down in the attach phase reports no attach row =="
init_fixtures
write_hc_term t26 /config/wt claude "$sp" tb11111111 '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attB "$sp" tb22222222 '["hc","attach","t26"]'
write_hc_live_fixture t26 t27
touch "$FIX/fixtures/hc/core_down_after_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && [ ! -s "$errs" ] \
  && [ "$(revive_reason t27)" = "not live after revive" ] \
  && ! echo "$out" | grep -q 'live-list refresh failed' \
  && ok "core down in the attach phase reports no attach row" \
  || bad "rc=$rc errs=$(cat "$errs" 2>/dev/null) out=$out"

echo "== attach plan failure stops the attach phase =="
init_fixtures
write_hc_live_fixture t1
printf '%s' '{"agents":"not-a-list"}' >"$FIX/attach-plan-bad.json"
: >"$FIX/attach-plan-errors.jsonl"
rc=0
out="$(
  export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib" UPGRADE_HC_OUTLIVE_FLAG=0
  export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
  export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" HC_RESUME_CORE_RUNNING=1
  export PATH="$BIN:/bin:/usr/bin"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/agent-upgrade.sh"
  upgrade_revive_attach_agents dev-box dev "$FIX/attach-plan-bad.json" "$FIX/attach-plan-errors.jsonl"
)" 2>&1 || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'attach plan failed' \
  && [ "$runs" -eq 0 ] && [ ! -s "$FIX/attach-plan-errors.jsonl" ] \
  && ok "attach plan failure stops the attach phase" \
  || bad "rc=$rc runs=$runs errs=$(cat "$FIX/attach-plan-errors.jsonl" 2>/dev/null) out=$out"

echo "== attach phase lives outside the generic revive row loop =="
generic_body="$(awk '/^upgrade_revive_hc_agents\(\) \{/{p=1} p{print} p && /^\}$/{exit}' "$DIR/scripts/lib/agent-upgrade.sh")"
attach_body="$(awk '/^upgrade_revive_attach_agents\(\) \{/{p=1} p{print} p && /^\}$/{exit}' "$DIR/scripts/lib/agent-upgrade.sh")"
generic_attach="$(printf '%s\n' "$generic_body" | grep -oiE 'attach|live_dirty' | sort -u | paste -sd, -)"
attach_missing=""
for tok in attach-plan attach-sync attach-rewrite live_dirty; do
  printf '%s\n' "$attach_body" | grep -qF -- "$tok" || attach_missing="$attach_missing $tok"
done
[ -n "$generic_body" ] && [ -z "$generic_attach" ] \
  && [ -n "$attach_body" ] && [ -z "$attach_missing" ] \
  && ok "attach phase lives outside the generic revive row loop" \
  || bad "generic_attach=${generic_attach:-none} attach_missing=${attach_missing:-none} generic=${generic_body:0:160}"

echo "== revive phases share the setup and teardown scaffold =="
phase_scaffold_missing=""
for body in "$generic_body" "$attach_body"; do
  for helper in _upgrade_revive_phase_setup _upgrade_revive_phase_teardown \
    _upgrade_revive_row_ready _upgrade_revive_launch_phase_row; do
    printf '%s\n' "$body" | grep -qF -- "$helper" || phase_scaffold_missing="$phase_scaffold_missing $helper"
  done
done
[ -n "$generic_body" ] && [ -n "$attach_body" ] && [ -z "$phase_scaffold_missing" ] \
  && ok "revive phases share the setup and teardown scaffold" \
  || bad "phase_scaffold_missing=${phase_scaffold_missing:-none}"

echo "== hc attach rewrite keeps flags before the address =="
for spec in \
  '["hc","attach","--history","200","t26"]|["hc","attach","--history","200","t-run-1"]' \
  '["hc","attach","--history=200","t26"]|["hc","attach","--history=200","t-run-1"]' \
  '["hc","attach","--json","t26"]|["hc","attach","--json","t-run-1"]' \
  '["hc","attach","--observe","t26"]|["hc","attach","--observe","t-run-1"]' \
  '["hc","attach","--observe","--history","200","t26"]|["hc","attach","--observe","--history","200","t-run-1"]' \
  '["hc","attach","--","t26"]|["hc","attach","--","t-run-1"]'; do
  orig="${spec%%|*}"
  expected="${spec#*|}"
  init_fixtures
  sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
  write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
  write_hc_term t27 /config/wt attacher "$sp" "$tba" "$orig"
  write_hc_live_fixture t27 t26
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
  second="$(sed -n 2p <<<"$runs")"
  want="run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- $(jq -r 'join(" ")' <<<"$expected")"
  [ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] && [ "$second" = "$want" ] \
    && ! echo "$out" | grep -q 'MISSING:' \
    && ok "hc attach rewrite keeps flags before the address: $orig" \
    || bad "rc=$rc orig=$orig second=$second want=$want out=$out"
done

echo "== hc attach value-taking options are tied to hc attach --help =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

assert r.ATTACH_VALUE_OPTIONS == frozenset({"--history"}), r.ATTACH_VALUE_OPTIONS
cases = [
    (["hc", "attach", "t26"], 2),
    (["hc", "attach", "--json", "t26"], 3),
    (["hc", "attach", "--observe", "t26"], 3),
    (["hc", "attach", "--history", "200", "t26"], 4),
    (["hc", "attach", "--history=200", "t26"], 3),
    (["hc", "attach", "--observe", "--history", "200", "t26"], 5),
    (["hc", "attach", "--", "t26"], 3),
    (["hc", "attach", "--", "-t26"], 3),
    (["hc", "attach", "machine/t7"], 2),
    (["hc", "attach", "--history"], None),
    (["hc", "attach", "--help"], None),
]
for argv, want in cases:
    got = r.attach_target_index(argv)
    assert got == want, (argv, got, want)
# An option missing from the hc attach --help surface fails loudly
# instead of taking its value for the target.
for argv in (["hc", "attach", "--newopt", "v", "t26"],
             ["hc", "attach", "--newopt=v", "t26"]):
    try:
        r.attach_target_index(argv)
    except ValueError as e:
        assert "--newopt" in str(e), e
    else:
        raise AssertionError(("unknown option accepted", argv))
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "hc attach value-taking options are tied to hc attach --help" \
  || bad "attach value-taking options: $got"

echo "== attach deps and expected argv share one target resolution =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r


def row(address, name, argv):
    return {"address": address, "name": name, "argv": argv}


rows = [
    row("t26", "claude", ["claude", "--resume", "s1"]),
    row("t27", "att_addr", ["hc", "attach", "t26"]),
    row("t28", "att_name", ["hc", "attach", "att_addr"]),
    row("t29", "att_machine", ["hc", "attach", "machine/t7"]),
    row("t30", "att_bare", ["hc", "attach"]),
    row("t31", "att_bad", ["hc", "attach", "--newopt", "t26"]),
    row("t32", "att_missing", ["hc", "attach", "held"]),
    row("t33", "att_addr_dep", ["hc", "attach", "t28"]),
    row("t34", "att_self", ["hc", "attach", "t34"]),
]
g = r.AttachGraph(rows)
got_deps = g.deps_for(g.attach_indices())
want_deps = {
    1: set(),  # address target, non-attach row
    2: {1},    # local name target, attach row
    3: set(),  # machine/ target stays as written
    4: set(),  # untargeted hc attach
    5: set(),  # unparseable attach row
    6: set(),  # unknown target
    7: {2},    # address target, attach row
    8: set(),  # self target is not a dependency
}
assert got_deps == want_deps, (got_deps, want_deps)

found = {0: "t-run-1", 1: "t-run-2", 2: "t-run-3"}
assert g.attach_info(1, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "t-run-1"], missing_target=None)
assert g.attach_info(2, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "att_addr"], missing_target=None)
assert g.attach_info(3, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "machine/t7"], missing_target=None)
assert g.attach_info(4, found) == r.AttachInfo(
    expected_argv=["hc", "attach"], missing_target=None)
bad = g.attach_info(5, found)
assert bad.missing_target is None and bad.error and "--newopt" in bad.error, bad
assert bad.expected_argv == ["hc", "attach", "--newopt", "t26"], bad
assert g.attach_info(6, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "held"], missing_target="held")
assert g.attach_info(7, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "t-run-3"], missing_target=None)
assert g.attach_info(8, found) == r.AttachInfo(
    expected_argv=["hc", "attach", "t34"], missing_target="t34")
empty = {}
assert g.attach_info(1, empty) == r.AttachInfo(
    expected_argv=["hc", "attach", "t26"], missing_target="t26")
assert g.attach_info(2, empty) == r.AttachInfo(
    expected_argv=["hc", "attach", "att_addr"], missing_target="att_addr")
assert g.attach_info(7, empty) == r.AttachInfo(
    expected_argv=["hc", "attach", "t28"], missing_target="t28")
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "attach deps and expected argv share one target resolution" \
  || bad "attach target resolution: $got"

echo "== match_snapshot_rows returns only the matched addresses =="
got="$(python3 - "$DIR/scripts/lib" <<'PY' 2>&1
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import upgrade_revive as r

rows = [
    {"address": "t26", "name": "claude", "cwd": "/wt",
     "argv": ["claude", "--resume", "s1"],
     "labels": {"herdr.space": "spW", "herdr.tab": "tbW"}},
    {"address": "t27", "name": "attB", "cwd": "/wt",
     "argv": ["hc", "attach", "t26"],
     "labels": {"herdr.space": "spW", "herdr.tab": "tbA"}},
    {"address": "t28", "name": "attMissing", "cwd": "/wt",
     "argv": ["hc", "attach", "held"],
     "labels": {"herdr.space": "spW", "herdr.tab": "tbM"}},
]
live = {
    "t-run-1": {"name": "claude", "cwd": "/wt",
                "foreground": {"argv": ["claude", "--resume", "s1"], "cwd": "/wt", "name": "claude"},
                "labels": {"herdr.space": "spW", "herdr.tab": "tbW"}},
    "t-run-2": {"name": "attB", "cwd": "/wt",
                "foreground": {"argv": ["hc", "attach", "t-run-1"], "cwd": "/wt", "name": "hc"},
                "labels": {"herdr.space": "spW", "herdr.tab": "tbA"}},
}
got = r.match_snapshot_rows(live, rows, r.match_terminal)
assert got == {0: "t-run-1", 1: "t-run-2"}, got
print("ok")
PY
)" && [ "$got" = "ok" ] \
  && ok "match_snapshot_rows returns only the matched addresses" \
  || bad "match_snapshot_rows return: $got"

echo "== hc attach to a terminal name stays as written =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
write_hc_term t26 /config/wt work "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","work"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
second="$(sed -n 2p <<<"$runs")"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach work" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "hc attach to a terminal name stays as written" \
  || bad "rc=$rc second=$second runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== hc attach to machine/t7 stays as written =="
init_fixtures
sp="sp11111111111111111111111111111111"; tba="tb22222222"
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","machine/t7"]'
write_hc_live_fixture t27
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && [ "$runs" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/wt -- hc attach machine/t7" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "hc attach to machine/t7 stays as written" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== hc attach row launches after the attach row it points at =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"; tbb="tb33333333"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attB "$sp" "$tba" '["hc","attach","t26"]'
write_hc_term t28 /config/wt attA "$sp" "$tbb" '["hc","attach","t27"]'
write_hc_live_fixture t28 t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
third="$(sed -n 3p <<<"$runs")"
[ "$rc" -eq 0 ] && [ "$(grep -c . <<<"$runs")" -eq 3 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --resume s1" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attB --cwd /config/wt -- hc attach t-run-1" ] \
  && [ "$third" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbb --name attA --cwd /config/wt -- hc attach t-run-2" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "hc attach row launches after the attach row it points at" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== attach plan serializes only rows, found, order and pending =="
contract_snap="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"},
  {address:"t27",cwd:"/wt",name:"attB",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"},
  {address:"t28",cwd:"/wt",name:"attA",labels:{"herdr.space":"spW","herdr.tab":"tbB"},argv:["hc","attach","t27"],mode:"other",source:"hc"}
]}')"
printf '%s' "$contract_snap" >"$FIX/contract-snap.json"
printf '%s' '{"t1":{"cwd":"/wt","foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"},"labels":{"herdr.space":"spW","herdr.tab":"tbW"}}}' \
  >"$FIX/contract-live.json"
UPGRADE_LIVE_GETS_FILE="$FIX/contract-live.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" attach-plan <"$FIX/contract-snap.json" \
  >"$FIX/contract-plan.json" 2>/dev/null || true
contract_keys="$(jq -r 'keys_unsorted | sort | join(",")' "$FIX/contract-plan.json" 2>/dev/null || true)"
contract_roundtrip="$(python3 - "$FIX/contract-plan.json" "$DIR/scripts/lib" 2>/dev/null <<'PY' || true
import json, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[2])
from upgrade_revive import AttachPlan
with open(sys.argv[1], encoding="utf-8") as f:
    before = json.load(f)
print("yes" if AttachPlan.load(sys.argv[1]).to_dict() == before else "no")
PY
)"
[ "$contract_keys" = "found,order,pending,rows" ] && [ "$contract_roundtrip" = "yes" ] \
  && ok "attach plan serializes only rows, found, order and pending" \
  || bad "keys=$contract_keys roundtrip=$contract_roundtrip plan=$(cat "$FIX/contract-plan.json" 2>/dev/null)"

echo "== attach rewrite reads the attach phase plan, not snapshot or live files =="
plan_snap="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"},
  {address:"t27",cwd:"/wt",name:"attB",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"},
  {address:"t28",cwd:"/wt",name:"attA",labels:{"herdr.space":"spW","herdr.tab":"tbB"},argv:["hc","attach","t27"],mode:"other",source:"hc"},
  {address:"t29",cwd:"/wt",name:"attC",labels:{"herdr.space":"spW","herdr.tab":"tbC"},argv:["hc","attach","held"],mode:"other",source:"hc"}
]}')"
printf '%s' "$plan_snap" >"$FIX/plan-snap.json"
printf '%s' '{"t1":{"name":"claude","cwd":"/wt","foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"},"labels":{"herdr.space":"spW","herdr.tab":"tbW"}}}' \
  >"$FIX/plan-live1.json"
plan_json="$(UPGRADE_LIVE_GETS_FILE="$FIX/plan-live1.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" attach-plan <"$FIX/plan-snap.json" 2>/dev/null)" || plan_json=""
printf '%s' "$plan_json" >"$FIX/plan.json"
: >"$FIX/plan-errors.jsonl"
plan_rewrite() {
  printf '%s' "$1" | UPGRADE_ATTACH_PLAN="$FIX/plan.json" \
    UPGRADE_SNAPSHOT_FILE=/nonexistent/snap.json UPGRADE_LIVE_GETS_FILE=/nonexistent/live.json \
    UPGRADE_REVIVE_ERRORS="$FIX/plan-errors.jsonl" \
    python3 "$DIR/scripts/lib/upgrade_revive.py" attach-rewrite 2>/dev/null
}
t27_row="$(jq -c '.agents[] | select(.address=="t27")' <<<"$plan_snap")"
t27_out="$(plan_rewrite "$t27_row")" || true
printf '%s' '{"t1":{"name":"claude","cwd":"/wt","foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"},"labels":{"herdr.space":"spW","herdr.tab":"tbW"}},"t2":{"name":"attB","cwd":"/wt","foreground":{"argv":["hc","attach","t1"],"cwd":"/wt","name":"hc"},"labels":{"herdr.space":"spW","herdr.tab":"tbA"}}}' \
  >"$FIX/plan-live2.json"
python3 "$DIR/scripts/lib/upgrade_revive.py" attach-sync "$FIX/plan.json" "$FIX/plan-live2.json" 2>/dev/null || true
t28_row="$(jq -c '.agents[] | select(.address=="t28")' <<<"$plan_snap")"
t28_out="$(plan_rewrite "$t28_row")" || true
t29_row="$(jq -c '.agents[] | select(.address=="t29")' <<<"$plan_snap")"
rc29=0
t29_out="$(plan_rewrite "$t29_row")" || rc29=$?
[ -n "$plan_json" ] && [ "$(jq -r '.argv | join(" ")' <<<"$t27_out" 2>/dev/null)" = "hc attach t1" ] \
  && [ "$(jq -r '.argv | join(" ")' <<<"$t28_out" 2>/dev/null)" = "hc attach t2" ] \
  && [ "$rc29" -ne 0 ] && [ -z "$t29_out" ] \
  && grep -qx 'target held was not revived' <(jq -r '.error' "$FIX/plan-errors.jsonl") \
  && ok "attach rewrite reads the attach phase plan, not snapshot or live files" \
  || bad "plan=${plan_json:-empty} t27=$t27_out t28=$t28_out rc29=$rc29 t29=$t29_out errs=$(cat "$FIX/plan-errors.jsonl" 2>/dev/null)"

echo "== attach row missing from the attach plan records an error and is not launched =="
missing_plan_snap="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"},
  {address:"t27",cwd:"/wt",name:"attB",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"}
]}')"
printf '%s' "$missing_plan_snap" >"$FIX/missing-plan-snap.json"
printf '%s' '{"t1":{"cwd":"/wt","foreground":{"argv":["claude","--resume","s1"],"cwd":"/wt","name":"claude"},"labels":{"herdr.space":"spW","herdr.tab":"tbW"}}}' \
  >"$FIX/missing-plan-live.json"
UPGRADE_LIVE_GETS_FILE="$FIX/missing-plan-live.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" attach-plan <"$FIX/missing-plan-snap.json" \
  >"$FIX/missing-plan.json" 2>/dev/null || true
unplanned_row='{"address":"t99","cwd":"/wt","name":"unplanned","labels":{"herdr.space":"spW","herdr.tab":"tbZ"},"argv":["hc","attach","t26"],"mode":"other","source":"hc"}'
: >"$FIX/missing-plan-errors.jsonl"
rc_unplanned=0
unplanned_out="$(printf '%s' "$unplanned_row" | UPGRADE_ATTACH_PLAN="$FIX/missing-plan.json" \
  UPGRADE_REVIVE_ERRORS="$FIX/missing-plan-errors.jsonl" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" attach-rewrite 2>/dev/null)" || rc_unplanned=$?
unplanned_missing="$(printf '{"missing":[%s]}' "$unplanned_row" | \
  UPGRADE_REVIVE_ERRORS="$FIX/missing-plan-errors.jsonl" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" print-missing upgrade)"
non_attach_row='{"address":"t26","cwd":"/wt","name":"claude","argv":["claude","--resume","s1"],"mode":"tui","source":"hc"}'
non_attach_out="$(printf '%s' "$non_attach_row" | UPGRADE_ATTACH_PLAN="$FIX/missing-plan.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" attach-rewrite 2>/dev/null)" || non_attach_out=""
[ -s "$FIX/missing-plan.json" ] && [ "$rc_unplanned" -ne 0 ] && [ -z "$unplanned_out" ] \
  && jq -e '.pending == []' "$FIX/missing-plan.json" >/dev/null \
  && jq -e '.address=="t99" and .kind=="missing_plan_entry" and .error=="attach row t99 has no entry in the attach plan"' \
    "$FIX/missing-plan-errors.jsonl" >/dev/null \
  && echo "$unplanned_missing" | grep -q '^MISSING: address=t99 ' \
  && echo "$unplanned_missing" | grep -q 'reason=attach row t99 has no entry in the attach plan' \
  && [ "$(jq -c . <<<"$non_attach_out")" = "$(jq -c . <<<"$non_attach_row")" ] \
  && ok "attach row missing from the attach plan records an error and is not launched" \
  || bad "rc=$rc_unplanned out=$unplanned_out pending=$(jq -c .pending "$FIX/missing-plan.json" 2>/dev/null) errs=$(cat "$FIX/missing-plan-errors.jsonl" 2>/dev/null) missing=$unplanned_missing non_attach=$non_attach_out"

echo "== attach plan records a pending index once and saves it =="
pending_ok="$(python3 - "$FIX/pending-plan.json" "$DIR/scripts/lib" 2>&1 <<'PY' || true
import json, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[2])
from upgrade_revive import AttachPlan

path = sys.argv[1]
plan = AttachPlan([])
plan.add_pending(2, path)
with open(path, encoding="utf-8") as f:
    once = json.load(f)["pending"]
# An already-pending index is not duplicated, and the plan is still saved.
plan.order = [7]
plan.add_pending(2, path)
with open(path, encoding="utf-8") as f:
    twice = json.load(f)
print("yes" if once == [2] and twice["pending"] == [2] and twice["order"] == [7] else "no")
PY
)"
[ "$pending_ok" = "yes" ] \
  && ok "attach plan records a pending index once and saves it" \
  || bad "attach plan pending: $pending_ok"

echo "== attach row in a main checkout does not stand in for the repo space =="
init_fixtures
touch "$FIX/fixtures/git_worktree"
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
write_hc_term t27 /config/repo attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
first="$(sed -n 1p <<<"$runs")"
second="$(sed -n 2p <<<"$runs")"
third="$(sed -n 3p <<<"$runs")"
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'repo spaces created 1$' \
  && [ "$(grep -c . <<<"$runs")" -eq 3 ] \
  && [ "$first" = "run --bg --label herdr.space=$sp --cwd /config/repo -- bash" ] \
  && [ "$second" = "run --bg --label herdr.space=$sp --label herdr.tab=$tbt --name claude --cwd /config/wt -- claude --resume s1" ] \
  && [ "$third" = "run --bg --label herdr.space=$sp --label herdr.tab=$tba --name attacher --cwd /config/repo -- hc attach t-run-2" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "attach row in a main checkout does not stand in for the repo space" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== rerun with the rewritten attach already live launches nothing =="
init_fixtures
sp="sp11111111111111111111111111111111"; tbt="tb11111111"; tba="tb22222222"
write_hc_term t26 /config/wt claude "$sp" "$tbt" '["claude","--resume","s1"]'
write_hc_term t27 /config/wt attacher "$sp" "$tba" '["hc","attach","t26"]'
write_hc_live_fixture t27 t26
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
cp "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" "$FIX/rerun-old.json"
for a in $(jq -r '.terminals[].address' "$FIX/fixtures/hc/ls.json"); do
  jq -c --arg a "$a" '{($a): .}' "$FIX/fixtures/hc/get/$a.json"
done | jq -s 'add' >"$FIX/rerun-live.json"
attach_live_addr="$(jq -r 'to_entries[] | select(.value.foreground.argv[0]=="hc") | .key' "$FIX/rerun-live.json")"
target_live_addr="$(jq -r 'to_entries[] | select(.value.foreground.argv[0]!="hc") | .key' "$FIX/rerun-live.json")"
attach_live_argv="$(jq -r 'to_entries[] | select(.value.foreground.argv[0]=="hc") | .value.foreground.argv | join(" ")' "$FIX/rerun-live.json")"
UPGRADE_LIVE_GETS_FILE="$FIX/rerun-live.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
  <"$FIX/rerun-old.json" >"$FIX/rerun-snap.json"
got_attach="$(jq -r '.agents[] | select(.address=="t27") | .live_address // ""' "$FIX/rerun-snap.json")"
got_target="$(jq -r '.agents[] | select(.address=="t26") | .live_address // ""' "$FIX/rerun-snap.json")"
: >"$FIX/fixtures/hc/calls.log"
: >"$FIX/rerun-errors.jsonl"
(
  export UPGRADE_NO_SUDO=1 UPGRADE_LIB_DIR="$DIR/scripts/lib" UPGRADE_HC_OUTLIVE_FLAG=0
  export UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh"
  export HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh" HC_RESUME_CORE_RUNNING=1
  export PATH="$BIN:/bin:/usr/bin"
  # shellcheck disable=SC1091
  . "$DIR/scripts/lib/agent-upgrade.sh"
  upgrade_revive_hc_agents dev-box dev "$FIX/rerun-snap.json" "$FIX/rerun-errors.jsonl" repo-space
  upgrade_revive_hc_agents dev-box dev "$FIX/rerun-snap.json" "$FIX/rerun-errors.jsonl" rest
  upgrade_revive_attach_agents dev-box dev "$FIX/rerun-snap.json" "$FIX/rerun-errors.jsonl"
)
rerun_rc=$?
rerun_runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
rerun_ls="$(grep -c '^ls --json$' "$FIX/fixtures/hc/calls.log" || true)"
rc_nn=0
verify_nn "$(cat "$FIX/rerun-old.json")" "$(cat "$FIX/rerun-live.json")" >/dev/null 2>&1 || rc_nn=$?
[ "$rc" -eq 0 ] && [ -n "$attach_live_addr" ] && [ -n "$target_live_addr" ] \
  && [ "$attach_live_argv" = "hc attach $target_live_addr" ] \
  && [ "$got_attach" = "$attach_live_addr" ] && [ "$got_target" = "$target_live_addr" ] \
  && [ "$rerun_rc" -eq 0 ] && [ "$rerun_runs" -eq 0 ] && [ "$rerun_ls" -eq 3 ] \
  && [ ! -s "$FIX/rerun-errors.jsonl" ] \
  && [ "$rc_nn" -eq 0 ] \
  && ok "rerun with the rewritten attach already live launches nothing" \
  || bad "rc=$rc attach=$got_attach/$attach_live_addr target=$got_target/$target_live_addr argv=$attach_live_argv rerun_rc=$rerun_rc runs=$rerun_runs ls=$rerun_ls errs=$(cat "$FIX/rerun-errors.jsonl" 2>/dev/null) nn_rc=$rc_nn calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== live attach to the moved target's old address does not satisfy the row =="
snap_json="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",name:"claude",labels:{"herdr.space":"spW","herdr.tab":"tbW"},argv:["claude","--resume","s1"],resume_id:"s1",mode:"tui",source:"hc"},
  {address:"t30",cwd:"/other",name:"grok",labels:{"herdr.space":"spO","herdr.tab":"tbO"},argv:["grok","--resume","s2"],resume_id:"s2",mode:"tui",source:"hc"},
  {address:"t27",cwd:"/wt",name:"attacher",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"}
]}')"
live_wrong="$(jq -nc '{
  "t8":{name:"claude",cwd:"/wt",foreground:{argv:["claude","--resume","s1"],cwd:"/wt",name:"claude"},labels:{"herdr.space":"spW","herdr.tab":"tbW"}},
  "t26":{name:"grok",cwd:"/other",foreground:{argv:["grok","--resume","s2"],cwd:"/other",name:"grok"},labels:{"herdr.space":"spO","herdr.tab":"tbO"}},
  "t9":{name:"attacher",cwd:"/wt",foreground:{argv:["hc","attach","t26"],cwd:"/wt",name:"hc"},labels:{"herdr.space":"spW","herdr.tab":"tbA"}}
}')"
live_right="$(jq -nc '{
  "t8":{name:"claude",cwd:"/wt",foreground:{argv:["claude","--resume","s1"],cwd:"/wt",name:"claude"},labels:{"herdr.space":"spW","herdr.tab":"tbW"}},
  "t26":{name:"grok",cwd:"/other",foreground:{argv:["grok","--resume","s2"],cwd:"/other",name:"grok"},labels:{"herdr.space":"spO","herdr.tab":"tbO"}},
  "t9":{name:"attacher",cwd:"/wt",foreground:{argv:["hc","attach","t8"],cwd:"/wt",name:"hc"},labels:{"herdr.space":"spW","herdr.tab":"tbA"}}
}')"
rc_wrong=0
out_wrong="$(verify_nn "$snap_json" "$live_wrong" 2>&1)" || rc_wrong=$?
missing_addrs="$(jq -r '[.missing[].address] | join(",")' <<<"$out_wrong" 2>/dev/null || true)"
rc_right=0
out_right="$(verify_nn "$snap_json" "$live_right" 2>&1)" || rc_right=$?
[ "$rc_wrong" -ne 0 ] && [ "$missing_addrs" = "t27" ] && [ "$rc_right" -eq 0 ] \
  && jq -e '.ok == true' <<<"$out_right" >/dev/null \
  && ok "live attach to the moved target's old address does not satisfy the row" \
  || bad "wrong_rc=$rc_wrong missing=$missing_addrs right_rc=$rc_right wrong=$out_wrong right=$out_right"

# nn_missing <deploy> <acked> <snapshot-json> <live-gets-json>: "rc:missing addresses" of one N/N.
nn_missing() {
  local out rc=0
  out="$(UPGRADE_DEPLOY_VERIFY="$1" UPGRADE_ACKED_PRINT="$2" verify_nn "$3" "$4")" || rc=$?
  printf '%s:%s' "$rc" "$(jq -r '[.missing[].address] | join(",")' <<<"$out")"
}

echo "== deploy guard and upgrade N/N agree on an attach to an unlabeled shell =="
snap_json="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",labels:{},argv:["bash"],mode:"shell",source:"hc_shell"},
  {address:"t27",cwd:"/wt",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"}
]}')"
live_shell="$(jq -nc '{"t8":{cwd:"/wt",foreground:{argv:["bash"],cwd:"/wt",name:"bash"},labels:{}}}')"
live_both="$(jq -c '. + {"t9":{cwd:"/wt",foreground:{argv:["hc","attach","t8"],cwd:"/wt",name:"hc"},labels:{"herdr.space":"spW","herdr.tab":"tbA"}}}' <<<"$live_shell")"
got="$(nn_missing 0 1 "$snap_json" "$live_both") $(nn_missing 1 1 "$snap_json" "$live_both")"
[ "$got" = "0: 0:" ] \
  && ok "deploy guard and upgrade N/N agree on an attach to an unlabeled shell" \
  || bad "upgrade, deploy: $got"
got="$(nn_missing 0 1 "$snap_json" "$live_shell") $(nn_missing 1 1 "$snap_json" "$live_shell")"
[ "$got" = "1:t27 1:t27" ] \
  && ok "both N/N checks report an attach whose own terminal is not live" \
  || bad "upgrade, deploy: $got"

echo "== both N/N checks accept an attach to a target in the --continue form =="
snap_json="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",labels:{"herdr.space":"spW","herdr.tab":"tbW"},argv:["claude","p one"],mode:"tui",source:"hc"},
  {address:"t27",cwd:"/wt",labels:{"herdr.space":"spW","herdr.tab":"tbA"},argv:["hc","attach","t26"],mode:"other",source:"hc"}
]}')"
live_continue="$(jq -nc '{
  "t8":{cwd:"/wt",foreground:{argv:["claude","--continue"],cwd:"/wt",name:"claude"},labels:{"herdr.space":"spW","herdr.tab":"tbW"}},
  "t9":{cwd:"/wt",foreground:{argv:["hc","attach","t8"],cwd:"/wt",name:"hc"},labels:{"herdr.space":"spW","herdr.tab":"tbA"}}}')"
got="$(nn_missing 0 1 "$snap_json" "$live_continue") $(nn_missing 1 1 "$snap_json" "$live_continue")"
[ "$got" = "0: 0:" ] \
  && ok "both N/N checks accept an attach to a target in the --continue form" \
  || bad "upgrade, deploy: $got"
live_old_prompt="$(jq -nc '{
  "t8":{cwd:"/wt",foreground:{argv:["claude","--continue","p one"],cwd:"/wt",name:"claude"},labels:{"herdr.space":"spW","herdr.tab":"tbW"}},
  "t9":{cwd:"/wt",foreground:{argv:["hc","attach","t8"],cwd:"/wt",name:"hc"},labels:{"herdr.space":"spW","herdr.tab":"tbA"}}}')"
got="$(nn_missing 0 1 "$snap_json" "$live_old_prompt") $(nn_missing 1 1 "$snap_json" "$live_old_prompt")"
[ "$got" = "1:t26,t27 1:t26,t27" ] \
  && ok "both N/N checks reject the old prompt-replaying form" \
  || bad "upgrade, deploy old form: $got"

echo "== only the deploy guard's N/N leaves out a dead unlabeled shell =="
snap_json="$(jq -nc '{agents:[
  {address:"t26",cwd:"/wt",labels:{},argv:["bash"],mode:"shell",source:"hc_shell"},
  {address:"p1",cwd:"/wt",labels:{},argv:["claude","-p","hi"],mode:"print",source:"hc"},
  {address:null,cwd:"/wt",labels:{},argv:["grok"],mode:"tui",source:"kepler"}
]}')"
got="$(for acked in 0 1; do nn_missing 0 "$acked" "$snap_json" '{}'; echo; nn_missing 1 "$acked" "$snap_json" '{}'; echo; done | paste -sd' ')"
[ "$got" = "1:t26 0: 1:t26,p1 1:p1" ] \
  && ok "only the deploy guard's N/N leaves out a dead unlabeled shell" \
  || bad "unacked upgrade, deploy, acked upgrade, deploy: $got"

echo "== fake hc drops an exiting terminal from ls and frees its name =="
init_fixtures
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '/config/wt' >"$FIX/fixtures/hc/run_exits_in"
first="$(PATH="$BIN:$PATH" "$BIN/hc" run --bg --name same --cwd /config/wt -- bash 2>&1)"
rc1=$?
gone="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
got="$(PATH="$BIN:$PATH" "$BIN/hc" run --bg --name same --cwd /other -- bash 2>&1)"
rc2=$?
[ "$rc1" -eq 0 ] && echo "$first" | jq -e '.address' >/dev/null \
  && [ "$gone" -eq 0 ] && [ "$rc2" -eq 0 ] && echo "$got" | jq -e '.address' >/dev/null \
  && [ "$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")" -eq 1 ] \
  && ok "fake hc drops an exiting terminal from ls and frees its name" \
  || bad "rc1=$rc1 first=$first gone=$gone rc2=$rc2 got=$got"

echo "== herdr fix command leaves print-job terminals unchanged =="
for spec in \
  'claude|["claude","-p","hi"]|claude -p hi' \
  'grok|["grok","--single","hi"]|grok --single hi'; do
  IFS='|' read -r agent argv want <<<"$spec"
  payload="$(jq -nc --argjson argv "$argv" --arg agent "$agent" \
    '{"dev-box":{gets:{t1:{name:"work",cwd:"/wt",labels:{},
      foreground:{name:$agent,cwd:"/wt",argv:$argv}}},git_map:{}}}')"
  out="$(printf '%s' "$payload" \
    | python3 "$DIR/scripts/lib/upgrade_revive.py" herdr-check dev-box 2>/dev/null || true)"
  line="$(jq -r '.fail[] | select(test("agent t1 missing herdr.space"))' <<<"$out")"
  [ -n "$line" ] && ! grep -q -- '--continue' <<<"$line" \
    && grep -q -- "--cwd /wt -- $want\$" <<<"$line" \
    && ok "herdr fix command leaves $agent print-job terminal unchanged" \
    || bad "herdr fix $agent print job: $out"
done

echo "== print-job relaunch and fix command use the terminal's own name =="
named='{"address":"p1","name":"review-1","foreground":{"argv":["claude","-p","hi"],"cwd":"/w","name":"claude"},"labels":{"herdr.space":"sp1","herdr.tab":"tb1"}}'
unnamed='{"address":"p2","name":null,"foreground":{"argv":["claude","-p","yo"],"cwd":"/w","name":"claude"},"labels":{"herdr.space":"sp1","herdr.tab":"tb2"}}'
issues="$(snap_build p1 "$named" p2 "$unnamed" \
  | python3 "$DIR/scripts/lib/upgrade_snapshot.py" issues dev-box s dev)"
rl1="$(jq -r '.[] | select(.entry.address=="p1") | .relaunch' <<<"$issues")"
rl2="$(jq -r '.[] | select(.entry.address=="p2") | .relaunch' <<<"$issues")"
fix="$(jq -nc '{"dev-box":{gets:{
    "t1":{name:"review-1",foreground:{argv:["grok"],cwd:"/wt",name:"grok"},labels:{}},
    "t2":{name:null,foreground:{argv:["grok"],cwd:"/wt2",name:"grok"},labels:{}}},git_map:{}}}' \
  | python3 "$DIR/scripts/lib/upgrade_revive.py" herdr-check dev-box || true)"
fix1="$(jq -r '.fail[] | select(test("agent t1 "))' <<<"$fix")"
fix2="$(jq -r '.fail[] | select(test("agent t2 "))' <<<"$fix")"
echo "$rl1" | grep -q -- '--name review-1 ' && ! echo "$rl1" | grep -q -- '--name claude' \
  && [ -n "$rl2" ] && ! echo "$rl2" | grep -q -- '--name' \
  && echo "$fix1" | grep -q -- '--name review-1 ' && ! echo "$fix1" | grep -q -- '--name grok' \
  && [ -n "$fix2" ] && ! echo "$fix2" | grep -q -- '--name' \
  && ok "print-job relaunch and fix command use the terminal's own name" \
  || bad "rl1=$rl1 rl2=$rl2 fix1=$fix1 fix2=$fix2"

echo "== reconnected Kepler session passes N/N =="
init_fixtures
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100042 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
cat >"$FIX/fake-revive.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 1/1"
EOS
chmod +x "$FIX/fake-revive.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive.sh" UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
kepler_labels="$(jq -c '[.agents[] | select(.source == "kepler") | .labels]' \
  "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$kepler_labels" = '[{}]' ] \
  && ok "reconnected Kepler session passes N/N" || bad "rc=$rc kepler_labels=$kepler_labels out=$out"

echo "== upgrade-instance Kepler revive gets no second snapshot wait =="
init_fixtures
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100042 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$DIR/scripts/revive-sessions.sh" UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$FIX/fixtures/sleep.log" ] \
  && echo "$out" | grep -q 'revived 1/1' \
  && ok "upgrade-instance Kepler revive gets no second snapshot wait" \
  || bad "upgrade no second wait rc=$rc sleeps=$(tr '\n' '|' <"$FIX/fixtures/sleep.log" 2>/dev/null) out=$out"

kepler_model_upgrade() {
  init_fixtures
  local test_path
  test_path="$(upgrade_test_tool_path)"
  if [ "${2:-}" = no-sqlite3 ]; then
    rm -f "$BIN/sqlite3"
    test_path="$(upgrade_test_tool_path no-sqlite3)"
  fi
  [ "${1:-}" = identical ] && touch "$FIX/fixtures/kepler-models-identical"
  printf '%s' '[{"id":"sess1","adapterId":"grok","state":"idle","process":{"pid":42}}]' \
    >"$FIX/fixtures/kepler-sessions.json"
  printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100042 grok chat' >"$FIX/fixtures/docker-top.txt"
  map_pid 4100042 42
  touch "$FIX/fixtures/kepler-running"
  rm -rf "$FIX/bk/dev-box-preupgrade-teststamp"
  mkdir -p "$FIX/vol/.kepler-server/data"
  : >"$FIX/vol/.kepler-server/data/app.db"
  : >"$FIX/fixtures/sqlite.log"
  UPGRADE_TEST_PATH="$test_path" UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
    run_upgrade .env.fake dev-box dev 2>&1
}

echo "== model diff reaches the operator =="
rc=0
out="$(kepler_model_upgrade)" || rc=$?
echo "$out" | grep -q 'MODEL DIFF:' \
  && echo "$out" | grep -q 'sess1|model-old' && echo "$out" | grep -q 'sess1|model-live' \
  && ! echo "$out" | grep -q 'models identical' \
  && grep -q -- "-readonly $FIX/bk/dev-box-preupgrade-teststamp/app.db" "$FIX/fixtures/sqlite.log" \
  && grep -q -- "-readonly $FIX/vol/.kepler-server/data/app.db select" "$FIX/fixtures/sqlite.log" \
  && ok "model diff reaches the operator" || bad "rc=$rc out=$out log=$(cat "$FIX/fixtures/sqlite.log" 2>/dev/null)"

echo "== identical models =="
rc=0
out="$(kepler_model_upgrade identical)" || rc=$?
echo "$out" | grep -q 'models identical' && ! echo "$out" | grep -q 'MODEL DIFF' \
  && ok "identical models" || bad "rc=$rc out=$out"

echo "== no sqlite3 on the host =="
nosql_path="$(upgrade_test_tool_path no-sqlite3)"
rc=0
out="$(kepler_model_upgrade '' no-sqlite3)" || rc=$?
[ "$rc" -eq 11 ] && echo "$out" | grep -q 'app.db backup failed' \
  && ! PATH="$nosql_path" sqlite3 --version >/dev/null 2>&1 \
  && ok "no sqlite3 on the host" || bad "rc=$rc out=$out"

echo "== live shell is not launched twice =="
init_fixtures
jq -n '{address:"t1",cwd:"/config/repo",name:null,labels:{"herdr.space":"spREPO"},
  foreground:{name:"bash",cwd:"/config/repo",argv:["bash"],pid:77}}' >"$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100077 bash' >"$FIX/fixtures/docker-top.txt"
map_pid 4100077 77
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
terms="$(jq '.terminals | length' "$FIX/fixtures/hc/ls.json")"
[ "$rc" -eq 0 ] && [ "$runs" -eq 0 ] && [ "$terms" -eq 1 ] \
  && ok "live shell is not launched twice" \
  || bad "rc=$rc runs=$runs terminals=$terms calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

# deploy.sh exits 51 when its post-recreate N/N fails (the watcher alone did not
# bring every entry back). This deploy runs the real guard and post-recreate
# verification from deploy-snapshot-guard.sh around a fake recreate.
cat >"$FIX/deploy-guard-51.sh" <<EOS
#!/usr/bin/env bash
set -u
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
DEVSERVER_USER=dev
deploy_snapshot_pre_recreate dev-box "$DIR" "\${DEVSERVER_DEPLOY_SNAPSHOT:-}" 0 || exit \$?
# Test the guard's own post-recreate N/N path, which the hold otherwise skips.
# Hide the hold only from the guard, then restore it for the upgrade.
hold="$FIX/vol/.dev-server/hc-upgrade-hold"
saved="$FIX/guard-hold.saved"
cp "\$hold" "\$saved" 2>/dev/null || true
rm -f "\$hold"
echo recreated >>"$FIX/deploy.record"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
rc=0
DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 deploy_snapshot_post_verify dev-box dev "$DIR" "\$DEVSERVER_DEPLOY_SNAPSHOT" || rc=\$?
if [ -s "\$saved" ]; then mkdir -p "$FIX/vol/.dev-server"; cp "\$saved" "\$hold"; fi
rm -f "\$saved"
exit \$rc
EOS
chmod +x "$FIX/deploy-guard-51.sh"

# One labeled agent (t1 from init_fixtures) and one unlabeled shell.
deploy51_fixtures() {
  init_fixtures
  : >"$FIX/deploy.record"
  jq -n '{address:"t2",cwd:"/config/wt",name:null,labels:{},
    foreground:{name:"bash",cwd:"/config/wt",argv:["bash"],pid:77}}' >"$FIX/fixtures/hc/get/t2.json"
  jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
  printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' '4100077 bash' >"$FIX/fixtures/docker-top.txt"
  map_pid 4100077 77
}

echo "== deploy exit 51 is followed by the revive =="
deploy51_fixtures
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-51.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
deploy_log="$(cat "$FIX/bk/dev-box-preupgrade-teststamp/deploy.log" 2>/dev/null)"
agent_run="$(grep -c '^run .* -- claude --resume sess-abc-1$' "$FIX/fixtures/hc/calls.log" || true)"
shell_run="$(grep -c '^run .*--cwd /config/wt -- bash$' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && grep -q recreated "$FIX/deploy.record" \
  && echo "$out" | grep -q 'deploy rc=51' && echo "$deploy_log" | grep -q 'deploy: missing: address=t1 ' \
  && [ "$agent_run" -eq 1 ] && [ "$shell_run" -eq 1 ] \
  && grep -q 'update --cpus' "$FIX/fixtures/docker.log" \
  && ok "deploy exit 51 is followed by the revive" \
  || bad "rc=$rc agent_run=$agent_run shell_run=$shell_run calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") deploy=$deploy_log out=$out"

echo "== deploy exit 51 with a row that stays missing =="
deploy51_fixtures
jq '.name = "review-1"' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t1.tmp" && mv "$FIX/t1.tmp" "$FIX/fixtures/hc/get/t1.json"
printf 'review-1' >"$FIX/fixtures/hc/name_taken"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-51.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/hc/name_taken"
missing="$(echo "$out" | grep 'MISSING: ' | grep 'name=review-1' || true)"
[ "$rc" -eq 40 ] && grep -q recreated "$FIX/deploy.record" && [ -n "$missing" ] \
  && grep -q 'update --cpus' "$FIX/fixtures/docker.log" \
  && ok "deploy exit 51 with a row that stays missing" || bad "rc=$rc missing=$missing out=$out"

# A claude, grok or opencode TUI agent started with a prompt has no resume id;
# the revive launches it with --continue and without the prompt.
prompt='fix the login bug'
# prompt_agent_fixtures <agent>: t1 runs <agent> with that prompt.
prompt_agent_fixtures() {
  init_fixtures
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  local argv
  if [ "$1" = opencode ]; then
    argv="$(jq -nc --arg p "$prompt" '["opencode","--prompt",$p]')"
  else
    argv="$(jq -nc --arg p "$prompt" --arg a "$1" '[$a,$p]')"
  fi
  hc_get_body t1 /config/wt "$argv" >"$FIX/fixtures/hc/get/t1.json"
}
for agent in grok claude opencode; do
  echo "== $agent started with a prompt is N/N OK after the --continue revive =="
  prompt_agent_fixtures "$agent"
  write_record_deploy
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] && ! echo "$out" | grep -q 'MISSING:' \
    && [ "$(grep -c "^run .*--cwd /config/wt -- $agent --continue\$" "$FIX/fixtures/hc/calls.log")" -eq 1 ] \
    && ! grep -q 'fix the login bug' "$FIX/fixtures/hc/calls.log" \
    && ! grep -q -- '--prompt' "$FIX/fixtures/hc/calls.log" \
    && ok "$agent started with a prompt is N/N OK after the --continue revive" \
    || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

  echo "== $agent prompt row --continue exits: no fallback and N/N fails =="
  prompt_agent_fixtures "$agent"
  printf -- '--continue' >"$FIX/fixtures/hc/run_exits_in"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 40 ] \
    && [ "$(grep -c "^run .*--cwd /config/wt -- $agent --continue\$" "$FIX/fixtures/hc/calls.log")" -eq 1 ] \
    && ! grep -q 'fix the login bug' "$FIX/fixtures/hc/calls.log" \
    && ! grep -q -- '--prompt' "$FIX/fixtures/hc/calls.log" \
    && echo "$out" | grep -q '^MISSING: address=t1 ' \
    && ok "$agent prompt row --continue exits: no fallback and N/N fails" \
    || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

  # The recreate brings the terminal back in the --continue form before the
  # guard's N/N, then upgrade-instance.sh runs its own revive.
  prompt_agent_fixtures "$agent"
  hc_get_body t9 /config/wt "$(jq -nc --arg a "$agent" '[$a,"--continue"]')" >"$FIX/fixtures/hc/get/t9.json"
  sed 's/{terminals:\[\]}/{terminals:[{address:"t9"}]}/' "$FIX/deploy-guard-51.sh" >"$FIX/deploy-guard-continue.sh"
  chmod +x "$FIX/deploy-guard-continue.sh"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-continue.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  deploy_log="$(cat "$FIX/bk/dev-box-preupgrade-teststamp/deploy.log" 2>/dev/null)"
  echo "== deploy guard accepts the --continue form of $agent =="
  grep -q recreated "$FIX/deploy.record" && echo "$out" | grep -q 'deploy rc=0' \
    && ! echo "$deploy_log" | grep -q 'deploy: missing:' \
    && ok "deploy guard accepts the --continue form of $agent" || bad "deploy=$deploy_log out=$out"
  echo "== a rerun of the revive does not launch $agent again =="
  [ "$rc" -eq 0 ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
    && ok "a rerun of the revive does not launch $agent again" \
    || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"
done

echo "== print-looking TUI rows revive with --continue and are N/N OK =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  [ "$mode" = tui ] && [ "$launch" != "-" ] || continue
  init_fixtures
  printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
  hc_get_body t1 /config/wt "$argv" >"$FIX/fixtures/hc/get/t1.json"
  write_hc_live_fixture t1
  write_record_deploy
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  snap_mode="$(jq -r '.agents[0].mode' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
  want_run=" -- $(jq -r 'join(" ")' <<<"$launch")"
  runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
  [ "$rc" -eq 0 ] && [ "$snap_mode" = tui ] \
    && ! echo "$out" | grep -qE 'MISSING:|unrevivable:' \
    && [ "$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)" -eq 1 ] \
    && grep -qF -- "$want_run" <<<"$runs" \
    && ok "print-looking TUI row revives with --continue: $what" \
    || bad "false alarm $what rc=$rc mode=$snap_mode runs=$(tr '\n' '|' <<<"$runs") out=$out"
done < <(hc_print_job_cases)

# nn_case <ok|missing> <what> <row argv> <live argv>: one snapshot row against one live terminal.
nn_case() {
  local out rc=0 want=0
  [ "$1" = ok ] || want=1
  out="$(verify_nn "$(snap_build s1 "$(hc_get_body s1 /config/wt "$3")")" \
    "$(jq -nc --argjson t "$(hc_get_body n1 /config/wt "$4")" '{n1:$t}')")" || rc=$?
  [ "$rc" -eq "$want" ] && [ "$(jq '.missing | length' <<<"$out")" = "$want" ] \
    && ok "N/N $1: $2" || bad "N/N $1: $2: rc=$rc out=$out"
}
echo "== N/N matches a resume id in any form on either side =="
for row in '"--resume","r1"' '"--resume=r1"' '"--session-id","r1"'; do
  for live in '"--resume","r1"' '"--resume=r1"' '"--session-id","r1"'; do
    nn_case ok "claude $row as $live" "[\"claude\",$row]" "[\"claude\",$live]"
  done
done
echo "== N/N accepts a prompt row back as --continue without the prompt =="
nn_case ok "claude prompt row back as --continue" '["claude","p one"]' '["claude","--continue"]'
nn_case ok "grok prompt row back as --continue" '["grok","p one"]' '["grok","--continue"]'
nn_case ok "opencode prompt option row back as --continue" '["opencode","--prompt","p one"]' '["opencode","--continue"]'
nn_case ok "a --continue row with a prompt back as --continue" '["grok","--continue","p one"]' '["grok","--continue"]'
nn_case missing "the old prompt-replaying form" '["grok","p one"]' '["grok","--continue","p one"]'
echo "== N/N treats -- prompt shapes as --continue prompt rows =="
while IFS='|' read -r agent argv lookalike; do
  [ -n "$agent" ] || continue
  nn_case ok "$agent -- prompt row back as --continue" "$argv" "[\"$agent\",\"--continue\"]"
  nn_case missing "$agent -- prompt row is not a resume id row" "$argv" "$lookalike"
done < <(hc_dash_prompt_cases)
echo "== N/N uses the shared print-job classification =="
while IFS='|' read -r what agent mode argv launch; do
  [ -n "$what" ] || continue
  if [ "$mode" = print ]; then
    nn_case ok "$what original argv" "$argv" "$argv"
    if ! jq -e 'any(.[]; test("^(--resume|--session-id|--session)(=|$)"))' <<<"$argv" >/dev/null; then
      nn_case missing "$what changed to --continue" "$argv" \
        "$(jq -nc --argjson v "$argv" '[$v[0],"--continue"] + $v[1:]')"
    fi
  elif [ "$launch" != "-" ]; then
    nn_case ok "$what back in launched form" "$argv" "$launch"
  else
    nn_case ok "$what original argv" "$argv" "$argv"
    nn_case missing "$what cannot come back as --continue" "$argv" \
      "$(jq -nc --argjson v "$argv" '[$v[0],"--continue"] + $v[1:]')"
  fi
done < <(hc_print_job_cases)
echo "== N/N accepts nothing looser than the revived argv =="
nn_case missing "another prompt" '["grok","p one"]' '["grok","--continue","p two"]'
nn_case missing "another agent" '["grok","p one"]' '["claude","--continue","p one"]'
nn_case missing "another agent, plain form" '["grok","p one"]' '["claude","p one"]'
nn_case missing "--continue elsewhere in the argv" '["grok","p one"]' '["grok","p one","--continue"]'
nn_case missing "a --continue row and the plain form" '["grok","--continue","p one"]' '["grok","p one"]'
nn_case missing "an agent with no table and arguments" '["codex","p one"]' '["codex","--continue","p one"]'
nn_case missing "a resume id row and a --continue terminal" '["claude","--resume","r1"]' '["claude","--continue","--resume"]'
nn_case missing "a resume id row and --continue with its prompt" '["claude","--resume","r1","p"]' '["claude","--continue","p"]'
nn_case ok "an opencode global-option print job unchanged" '["opencode","--standalone","run","p one"]' '["opencode","--standalone","run","p one"]'
nn_case ok "an opencode option-value print job unchanged" '["opencode","--server","localhost","run","p one"]' '["opencode","--server","localhost","run","p one"]'
nn_case ok "a pi -p print job unchanged" '["pi","-p","p one"]' '["pi","-p","p one"]'
nn_case ok "a pi --print job unchanged" '["pi","--print","p one"]' '["pi","--print","p one"]'
nn_case missing "a claude print job" '["claude","-p","p one"]' '["claude","--continue","-p","p one"]'
nn_case missing "a grok print job" '["grok","--single","p one"]' '["grok","--continue","--single","p one"]'
nn_case missing "a grok prompt-file print job" '["grok","--prompt-file","p.txt"]' '["grok","--continue","--prompt-file","p.txt"]'
nn_case missing "a grok prompt-json print job" '["grok","--prompt-json","p.json"]' '["grok","--continue","--prompt-json","p.json"]'
nn_case missing "an opencode print job" '["opencode","run","p one"]' '["opencode","--continue","run","p one"]'
nn_case missing "an opencode print job with a global option" '["opencode","--standalone","run","p one"]' '["opencode","--continue","--standalone","run","p one"]'
nn_case missing "an opencode print job in the old dropped-prompt form" '["opencode","--standalone","run","p one"]' '["opencode","--continue","--standalone"]'
nn_case missing "an opencode print job with an option value" '["opencode","--server","localhost","run","p one"]' '["opencode","--continue","--server","localhost","run","p one"]'
nn_case missing "an opencode option-value print job in the old dropped-prompt form" '["opencode","--server","localhost","run","p one"]' '["opencode","--continue","--server","localhost"]'
nn_case missing "a pi --print job" '["pi","--print","p one"]' '["pi","--continue","--print","p one"]'
nn_case missing "a pi -p job" '["pi","-p","p one"]' '["pi","--continue","-p","p one"]'

echo "== plain and --continue rows in one cwd keep their own terminals =="
# pair_live <rows-json> <live-gets-json>: the live address each row takes, "-" for none.
pair_live() {
  local rows="$1" live="$2" args=() row addr labels
  while IFS= read -r row; do
    addr="$(jq -r '.address' <<<"$row")"
    labels="$(jq -c '.labels // {}' <<<"$row")"
    args+=("$addr" "$(hc_get_body "$addr" "$(jq -r '.cwd' <<<"$row")" "$(jq -c '.argv' <<<"$row")" "$labels")")
  done < <(jq -c '.[]' <<<"$rows")
  printf '%s' "$live" >"$FIX/pair-live.json"
  snap_build "${args[@]}" \
    | UPGRADE_LIVE_GETS_FILE="$FIX/pair-live.json" python3 "$DIR/scripts/lib/upgrade_revive.py" assign-labels \
    | jq -r --argjson rows "$rows" \
      '[.agents as $agents | $rows[] | .address as $addr
        | (($agents[] | select(.address == $addr) | .live_address) // "-")] | join(" ")'
}
for live_order in pc cp; do
  live="$(hc_pair_live_gets "$live_order")"
  got="$(pair_live "$(hc_pair_rows plain-first)" "$live") / $(pair_live "$(hc_pair_rows continue-first)" "$live")"
  [ "$got" = "p c / c p" ] && ok "both forms live, $(jq -c keys_unsorted <<<"$live")" || bad "pair: $got"
done
# Only the --continue terminal is live: the row that names it exactly takes it.
live="$(hc_pair_live_gets only-c)"
got="$(pair_live "$(hc_pair_rows plain-first)" "$live") / $(pair_live "$(hc_pair_rows continue-first)" "$live")"
[ "$got" = "- c / c -" ] && ok "only the --continue form live" || bad "pair with one live: $got"

echo "== revive prefers more Herdr labels over exact argv =="
plain_more='{"herdr.space":"spPlain","herdr.tab":"tbPlain"}'
live="$(hc_pair_live_gets only-c "$plain_more")"
got="$(pair_live "$(hc_pair_rows plain-first "$plain_more" '{}')" "$live") / $(pair_live "$(hc_pair_rows continue-first "$plain_more" '{}')" "$live")"
[ "$got" = "c - / - c" ] \
  && ok "plain row with more Herdr labels takes the --continue terminal in both row orders" \
  || bad "revive more labels: $got"

echo "== revive ranks one Herdr label between zero and two =="
one_label='{"herdr.space":"spPlain"}'
two_labels='{"herdr.space":"spPlain","herdr.tab":"tbPlain"}'
for spec in "one label beats zero|$one_label|{}" "two labels beat one|$two_labels|$one_label"; do
  IFS='|' read -r what plain_labels continue_labels <<<"$spec"
  live="$(hc_pair_live_gets only-c "$plain_labels")"
  got="$(pair_live "$(hc_pair_rows plain-first "$plain_labels" "$continue_labels")" "$live") / $(pair_live "$(hc_pair_rows continue-first "$plain_labels" "$continue_labels")" "$live")"
  [ "$got" = "c - / - c" ] && ok "revive: $what" || bad "revive $what: $got"
done

echo "== one live terminal backs one snapshot row =="
# Two shells in the main checkout and two claude --continue in the worktree; the
# deploy brings back one of each. Each live terminal backs one row: the guard's
# N/N names the other two, and the revive launches exactly those two.
init_fixtures
: >"$FIX/deploy.record"
for t in s1 s2; do
  jq -n --arg a "$t" '{address:$a,cwd:"/config/repo",name:null,labels:{"herdr.space":"spR"},
    foreground:{name:"bash",cwd:"/config/repo",argv:["bash"]}}' >"$FIX/fixtures/hc/get/$t.json"
done
for t in c1 c2; do
  cwd=/config/wt; [ "$t" = c2 ] && cwd=/config/wt2
  jq -n --arg a "$t" --arg cwd "$cwd" '{address:$a,cwd:$cwd,name:null,labels:{"herdr.space":"spW"},
    status:{state:"idle"},
    foreground:{name:"claude",cwd:$cwd,argv:["claude","--continue"]}}' >"$FIX/fixtures/hc/get/$t.json"
done
jq -n '{terminals:[{address:"s1"},{address:"s2"},{address:"c1"},{address:"c2"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
cat >"$FIX/deploy-guard-half.sh" <<EOS
#!/usr/bin/env bash
set -u
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"
DEVSERVER_USER=dev
deploy_snapshot_pre_recreate dev-box "$DIR" "\${DEVSERVER_DEPLOY_SNAPSHOT:-}" 0 || exit \$?
# Test the guard's own post-recreate N/N path, which the hold otherwise skips.
# Hide the hold only from the guard, then restore it for the upgrade.
hold="$FIX/vol/.dev-server/hc-upgrade-hold"
saved="$FIX/guard-hold.saved"
cp "\$hold" "\$saved" 2>/dev/null || true
rm -f "\$hold"
echo recreated >>"$FIX/deploy.record"
jq -n '{terminals:[{address:"s1"},{address:"c1"}]}' >"$FIX/fixtures/hc/ls.json"
rc=0
DEVSERVER_DEPLOY_SNAPSHOT_WAIT_SEC=0 deploy_snapshot_post_verify dev-box dev "$DIR" "\$DEVSERVER_DEPLOY_SNAPSHOT" || rc=\$?
if [ -s "\$saved" ]; then mkdir -p "$FIX/vol/.dev-server"; cp "\$saved" "\$hold"; fi
rm -f "\$saved"
exit \$rc
EOS
chmod +x "$FIX/deploy-guard-half.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-guard-half.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
deploy_log="$(cat "$FIX/bk/dev-box-preupgrade-teststamp/deploy.log" 2>/dev/null)"
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && grep -q recreated "$FIX/deploy.record" && echo "$out" | grep -q 'deploy rc=51' \
  && [ "$(echo "$deploy_log" | grep -c '^deploy: missing: ')" -eq 2 ] \
  && [ "$(grep -c . <<<"$runs")" -eq 2 ] \
  && [ "$(grep -c -- '--label herdr.space=spR .*--cwd /config/repo -- bash$' <<<"$runs")" -eq 1 ] \
  && [ "$(grep -c -- '--label herdr.space=spW .*--cwd /config/wt2 -- claude --continue$' <<<"$runs")" -eq 1 ] \
  && ok "one live terminal backs one snapshot row" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") deploy=$deploy_log out=$out"

echo "== large docker top travels through a file =="
init_fixtures
pad="$(head -c 131000 /dev/zero | tr '\0' z)"
printf 'PID ARGS\n1 /sbin/init\n4100099 claude --resume sess-abc-1\n4100200 sleep %s\n' "$pad" \
  >"$FIX/fixtures/docker-top.txt"
[ "$(wc -c <"$FIX/fixtures/docker-top.txt")" -ge 128000 ] || bad "docker top fixture too small"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' >"$FIX/fixtures/docker-top.txt"
[ "$rc" -eq 0 ] \
  && ! echo "$out" | grep -q 'Argument list too long' \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 1, other 0)' \
  && ok "large docker top travels through a file" \
  || bad "rc=$rc out=$out"

echo "== revive match keeps the ADR-0021 label rule =="
init_fixtures
printf '%s\n' 'PID ARGS' '4100099 claude --resume sess-abc-1' >"$FIX/fixtures/docker-top.txt"
jq -n '{address:"t8",cwd:"/wt",name:null,labels:{"herdr.space":"spx","herdr.tab":"tbx"},
  status:{state:"idle"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"],pid:99}}' >"$FIX/fixtures/hc/get/t8.json"
jq -n '{terminals:[{address:"t8"}]}' >"$FIX/fixtures/hc/ls.json"
cat >"$FIX/deploy-wrong-herdr.sh" <<EOS
#!/usr/bin/env bash
jq -n '{address:"t9",cwd:"/wt",name:null,labels:{"herdr.space":"spWrong","herdr.tab":"tbWrong"},
  foreground:{name:"claude",cwd:"/wt",argv:["claude","--resume","s1"]}}' >"$FIX/fixtures/hc/get/t9.json"
jq -n '{terminals:[{address:"t9"}]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-wrong-herdr.sh"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-wrong-herdr.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && grep -qx 'label t9 herdr.space=spx' "$FIX/fixtures/hc/calls.log" \
  && ok "revive match keeps the ADR-0021 label rule" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

echo "== deploy exit 1 is still a failed deploy =="
init_fixtures
cat >"$FIX/deploy-1.sh" <<'EOS'
#!/usr/bin/env bash
echo "deploy: build failed"
exit 1
EOS
chmod +x "$FIX/deploy-1.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-1.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 20 ] && [ "$runs" -eq 0 ] && grep -q 'update --cpus' "$FIX/fixtures/docker.log" \
  && ok "deploy exit 1 is still a failed deploy" || bad "rc=$rc runs=$runs out=$out"

# Resume wrapper: `bash -lc '<agent> --resume <id>; exec bash -l'` is its inner
# agent, else a plain shell.
echo "== resume wrapper terminal is an hc agent in the snapshot =="
for bash in bash /bin/bash; do
  wrap_body="$(hc_wrapper_get_body w1 /config/wt claude sess-wrap-1 '{"herdr.space":"spW","herdr.tab":"tbW"}' 99)"
  wrap_json="$(jq -nc --arg b "$bash" --argjson t "$wrap_body" \
    '$t | .foreground.argv[0] = $b')"
  j="$(snap_build w1 "$wrap_json")"
  got="$(jq -r '[.agents[0] | .source, .mode, (.resume_id // "-")] | @tsv' <<<"$j")"
  raw_argv="$(jq -c '.agents[0].argv' <<<"$j")"
  want_argv="$(hc_wrapper_argv claude sess-wrap-1 | jq -c --arg b "$bash" '.[0] = $b')"
  counts="$(jq -r '[.counts.hc,.counts.kepler,.counts.other,.counts.shells] | @tsv' <<<"$j")"
  [ "$got" = $'hc\ttui\tsess-wrap-1' ] \
    && [ "$raw_argv" = "$want_argv" ] \
    && [ "$counts" = $'1\t0\t0\t0' ] \
    && ok "wrapper row is an hc agent with inner id, raw argv and mode ($bash)" \
    || bad "wrapper $bash got=$got raw=$raw_argv want=$want_argv counts=$counts"
done

echo "== only the exact resume wrapper counts as an agent =="
while IFS='|' read -r what argv_json; do
  body="$(jq -nc --argjson v "$argv_json" \
    '{address:"n1",foreground:{name:"bash",argv:$v,cwd:"/wt"},labels:{}}')"
  j="$(snap_build n1 "$body")"
  got="$(jq -r '[.agents[0].source, .agents[0].mode, (.agents[0].resume_id // "-")] | @tsv' <<<"$j")"
  [ "$got" = $'hc_shell\tshell\t-' ] \
    && ok "$what stays a plain shell" \
    || bad "$what got=$got"
done <<'EOF'
missing tail|["bash","-lc","claude --resume s1"]
extra command before tail|["bash","-lc","claude --resume s1; echo hi; exec bash -l"]
echo before command|["bash","-lc","echo hi; claude --resume s1; exec bash -l"]
not bash|["sh","-lc","claude --resume s1; exec bash -l"]
not -lc|["bash","-c","claude --resume s1; exec bash -l"]
text after tail|["bash","-lc","claude --resume s1; exec bash -l; echo x"]
other tail|["bash","-lc","claude --resume s1; exec zsh -l"]
not an agent|["bash","-lc","vim --resume s1; exec bash -l"]
extra argv|["bash","-lc","claude --resume s1; exec bash -l","extra"]
shell operator inside|["bash","-lc","claude --resume s1 && true; exec bash -l"]
EOF

echo "== N/N matches direct and wrapper resume rows both ways =="
wrap_snap="$(snap_build s1 "$(hc_wrapper_get_body s1 /config/wt claude r1)")"
direct_snap="$(snap_build s1 "$(hc_get_body s1 /config/wt '["claude","--resume","r1"]')")"
direct_live="$(jq -nc --argjson t "$(hc_get_body n1 /config/wt '["claude","--resume","r1"]')" '{n1:$t}')"
wrap_live="$(jq -nc --argjson t "$(hc_wrapper_get_body n1 /config/wt claude r1)" '{n1:$t}')"
rc=0; out="$(verify_nn "$wrap_snap" "$direct_live")" || rc=$?
[ "$rc" -eq 0 ] && ok "N/N: wrapper row comes back as direct --resume" \
  || bad "wrapper->direct rc=$rc out=$out"
rc=0; out="$(verify_nn "$direct_snap" "$wrap_live")" || rc=$?
[ "$rc" -eq 0 ] && ok "N/N: direct row comes back as wrapper" \
  || bad "direct->wrapper rc=$rc out=$out"
rc=0; out="$(verify_nn "$wrap_snap" "$wrap_live")" || rc=$?
[ "$rc" -eq 0 ] && ok "N/N: wrapper row comes back as wrapper" \
  || bad "wrapper->wrapper rc=$rc out=$out"

echo "== N/N still reports a wrapper row missing when the terminal changed =="
bash_live="$(jq -nc --argjson t "$(hc_get_body n1 /config/wt '["bash","-l"]')" '{n1:$t}')"
rc=0; out="$(verify_nn "$wrap_snap" "$bash_live")" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 's1' \
  && ok "wrapper row missing when the same terminal is back as bash -l" \
  || bad "bash -l rc=$rc out=$out"
other_live="$(jq -nc --argjson t "$(hc_wrapper_get_body n1 /config/wt claude r2)" '{n1:$t}')"
rc=0; out="$(verify_nn "$wrap_snap" "$other_live")" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 's1' \
  && ok "wrapper row missing when the wrapper has another id" \
  || bad "other id rc=$rc out=$out"

echo "== direct and wrapper rows with one id match one to one =="
pair_same="$(jq -nc --argjson a "$(jq -c '.agents[0]' <<<"$direct_snap")" \
  --argjson b "$(jq -c '.agents[0]' <<<"$wrap_snap")" \
  '($b | .address = "s2") as $b2 | {agents:[$a,$b2]}')"
rc=0; out="$(verify_nn "$pair_same" "$direct_live")" || rc=$?
[ "$rc" -ne 0 ] && [ "$(jq '.missing | length' <<<"$out")" -eq 1 ] \
  && ok "one live terminal backs one direct or wrapper row" \
  || bad "pair same rc=$rc out=$out"

echo "== revive relaunches a wrapper row with its raw argv =="
init_fixtures
hc_wrapper_get_body t1 /config/wt claude sess-wrap-r '{"herdr.space":"spW","herdr.tab":"tbW"}' 99 \
  >"$FIX/fixtures/hc/get/t1.json"
write_hc_live_fixture t1
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] \
  && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && [ "$runs" = "run --bg --label herdr.space=spW --label herdr.tab=tbW --cwd /config/wt -- bash -lc claude --resume sess-wrap-r; exec bash -l" ] \
  && ! echo "$out" | grep -q 'MISSING:' \
  && ok "revive relaunches the wrapper row with its raw argv" \
  || bad "rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== revive does not launch a wrapper row again when it is already back in the other form =="
init_fixtures
hc_wrapper_get_body t1 /config/wt claude sess-wrap-r '{"herdr.space":"spW","herdr.tab":"tbW"}' 99 \
  >"$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
cat >"$FIX/deploy-direct-back.sh" <<EOS
#!/usr/bin/env bash
jq -nc '{address:"t9",cwd:"/config/wt",name:null,labels:{"herdr.space":"spW","herdr.tab":"tbW"},
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-wrap-r"]}}' >"$FIX/fixtures/hc/get/t9.json"
jq -n '{terminals:[{address:"t9"}]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-direct-back.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-direct-back.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "revive matches a direct --resume terminal to the wrapper row" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

init_fixtures
write_hc_term t1 /config/wt claude spW tbW '["claude","--resume","sess-wrap-r"]' 99
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
cat >"$FIX/deploy-wrap-back.sh" <<EOS
#!/usr/bin/env bash
. "$DIR/scripts/lib/hc-fixtures.sh"
hc_wrapper_get_body t9 /config/wt claude sess-wrap-r '{"herdr.space":"spW","herdr.tab":"tbW"}' \
  >"\$FIX/fixtures/hc/get/t9.json"
jq '.name = "claude"' "\$FIX/fixtures/hc/get/t9.json" >"\$FIX/fixtures/hc/get/t9.tmp" \
  && mv "\$FIX/fixtures/hc/get/t9.tmp" "\$FIX/fixtures/hc/get/t9.json"
jq -n '{terminals:[{address:"t9"}]}' >"\$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-wrap-back.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-wrap-back.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && ok "revive matches a wrapper terminal to the direct row" \
  || bad "rc=$rc calls=$(tr '\n' '|' <"$FIX/fixtures/hc/calls.log") out=$out"

# Process ancestry from `docker top -eo pid,ppid,args`.
echo "== snapshot excludes an agent under an hc terminal from other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_wrapper_get_body t1 /config/wt claude sess-hc '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-hc; exec bash -l"
  hc_descendant_top_row 4100101 4100100 node orbiter.js
  hc_descendant_top_row 4100102 4100101 claude --resume sess-hc
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101; map_pid 4100102 102
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
snap_agents="$(jq '.agents | length' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
[ "$rc" -eq 0 ] && [ "$snap_agents" = 1 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 1, other 0) shells 0' \
  && ! echo "$out" | grep -q 'bare agent' \
  && ok "snapshot absorbs the wrapper's own topmost agent below it" \
  || bad "rc=$rc agents=$snap_agents out=$out"

echo "== wrapper topmost agent with another id stays other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_wrapper_get_body t1 /config/wt claude sess-hc '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-hc; exec bash -l"
  hc_descendant_top_row 4100102 4100100 claude --resume sess-other
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100102 102
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 2 live agent(s) (kepler 0, hc 1, other 1) shells 0' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-other' \
  && ok "topmost agent below wrapper with another id stays other" \
  || bad "rc=$rc out=$out"

echo "== agent below a plain shell terminal stays other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100102 4100100 claude --resume sess-shell-child
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100102 102
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 0, other 1) shells 1' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-shell-child' \
  && ok "agent under a plain shell terminal stays other" \
  || bad "rc=$rc out=$out"

echo "== deploy report keeps an agent under a plain shell terminal bare =="
jq -nc --argjson t "$(hc_plain_shell_get_body t1 /config/wt '{"herdr.space":"spW","herdr.tab":"tbW"}' 100)" \
  '{t1:$t}' >"$FIX/deploy-report-plain-gets.json"
printf '[]' >"$FIX/deploy-report-kepler.json"
report="$(UPGRADE_HC_GETS_FILE="$FIX/deploy-report-plain-gets.json" \
  UPGRADE_DOCKER_TOP_FILE="$FIX/fixtures/docker-top.txt" UPGRADE_KEPLER_FILE="$FIX/deploy-report-kepler.json" \
  UPGRADE_CONTAINER_PID_4100100=100 UPGRADE_CONTAINER_PID_4100102=102 \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" deploy-report test-c)"
got="$(jq -r '[.live_agents,.bare_agents,(.terminals|length)] | @tsv' <<<"$report")"
[ "$got" = $'0\t1\t1' ] \
  && ok "deploy report keeps an agent under a plain shell terminal bare" \
  || bad "deploy report plain shell got=$got report=$report"

echo "== agent under a chain launch.sh stays other and the chain stage is unrevivable =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  | jq '.name = "chain-501-babysit-pr"' >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_chain_launch_top_row 4100101 4100100 501
  hc_descendant_top_row 4100102 4100101 claude --resume sess-chain-child
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101; map_pid 4100102 102
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 0, other 1) shells 2' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-chain-child' \
  && echo "$out" | grep -q 'chain stage (not revived): bash /opt/skillbook-chain-501/launch.sh' \
  && ok "agent under a chain launch.sh stays other and the chain stage is unrevivable" \
  || bad "rc=$rc out=$out"

echo "== agent nested below the wrapper's agent stays other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_wrapper_get_body t1 /config/wt claude sess-hc '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-hc; exec bash -l"
  hc_nested_agent_top_row 4100102 4100100 claude --resume sess-hc
  hc_nested_agent_top_row 4100103 4100102 claude --resume sess-nested
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100102 102; map_pid 4100103 103
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bare_lines="$(echo "$out" | grep -c 'bare agent process (not under hc or kepler-server):' || true)"
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 2 live agent(s) (kepler 0, hc 1, other 1) shells 0' \
  && [ "$bare_lines" -eq 1 ] \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-nested' \
  && ok "agent nested below the wrapper's agent stays other" \
  || bad "rc=$rc bare_lines=$bare_lines out=$out"

echo "== agent nested below a direct hc agent stays other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
write_hc_term t1 /config/wt claude spW tbW '["claude","--resume","sess-direct"]' 100
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 claude --resume sess-direct
  hc_nested_agent_top_row 4100102 4100100 claude --resume sess-nested
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100102 102
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 2 live agent(s) (kepler 0, hc 1, other 1) shells 0' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-nested' \
  && ok "agent nested below a direct hc agent stays other" \
  || bad "rc=$rc out=$out"

echo "== snapshot keeps an agent with unknown ancestry as other =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_wrapper_get_body t1 /config/wt claude sess-hc '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-hc; exec bash -l"
  hc_descendant_top_row 4100103 4100999 claude --resume sess-bare
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100103 103
rc=0
out="$(SNAPSHOT_ONLY=1 run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 2 live agent(s) (kepler 0, hc 1, other 1) shells 0' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-bare' \
  && ok "unknown ancestry stays other and blocks as unrevivable" \
  || bad "rc=$rc out=$out"

echo "== deploy report excludes agents under hc and keeps a bare one =="
dtop="$FIX/deploy-report-top.txt"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-hc; exec bash -l"
  hc_descendant_top_row 4100101 4100100 node orbiter.js
  hc_descendant_top_row 4100102 4100101 claude --resume sess-hc
} >"$dtop"
jq -nc --argjson t "$(hc_wrapper_get_body t1 /config/wt claude sess-hc '{"herdr.space":"spW","herdr.tab":"tbW"}' 100)" \
  '{t1:$t}' >"$FIX/deploy-report-gets.json"
printf '[]' >"$FIX/deploy-report-kepler.json"
report="$(UPGRADE_HC_GETS_FILE="$FIX/deploy-report-gets.json" \
  UPGRADE_DOCKER_TOP_FILE="$dtop" UPGRADE_KEPLER_FILE="$FIX/deploy-report-kepler.json" \
  UPGRADE_CONTAINER_PID_4100100=100 UPGRADE_CONTAINER_PID_4100101=101 UPGRADE_CONTAINER_PID_4100102=102 \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" deploy-report test-c)"
got="$(jq -r '[.live_agents,.bare_agents,.kepler_live,(.terminals|length)] | @tsv' <<<"$report")"
[ "$got" = $'1\t0\t0\t1' ] \
  && ok "deploy report counts the wrapper live and not the descendant as bare" \
  || bad "deploy report got=$got report=$report"
hc_descendant_top_row 4100103 4100999 claude --resume sess-bare >>"$dtop"
report="$(UPGRADE_HC_GETS_FILE="$FIX/deploy-report-gets.json" \
  UPGRADE_DOCKER_TOP_FILE="$dtop" UPGRADE_KEPLER_FILE="$FIX/deploy-report-kepler.json" \
  UPGRADE_CONTAINER_PID_4100100=100 UPGRADE_CONTAINER_PID_4100101=101 \
  UPGRADE_CONTAINER_PID_4100102=102 UPGRADE_CONTAINER_PID_4100103=103 \
  python3 "$DIR/scripts/lib/upgrade_snapshot.py" deploy-report test-c)"
got="$(jq -r '[.live_agents,.bare_agents,.kepler_live] | @tsv' <<<"$report")"
[ "$got" = $'1\t1\t0' ] \
  && ok "deploy report keeps a bare agent with unknown ancestry" \
  || bad "deploy report bare got=$got report=$report"

# Kepler agents two levels under the orbiter belong to the Kepler session and
# the Kepler rows count as kepler, never as shells.
setup_kepler_descendants() {
  init_fixtures
  jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
  local sessions='[]'
  {
    hc_top_header
    local i=0 pid
    for id in k1 k2 k3; do
      pid=$((200 + i * 100))
      hc_descendant_top_row $((4100000 + pid)) $((4100000 + pid - 1)) node orbiter.js
      hc_descendant_top_row $((4100000 + pid + 1)) $((4100000 + pid)) node runner.js
      hc_descendant_top_row $((4100000 + pid + 2)) $((4100000 + pid + 1)) claude --resume session-$id
      map_pid $((4100000 + pid)) "$pid"
      map_pid $((4100000 + pid + 1)) $((pid + 1))
      map_pid $((4100000 + pid + 2)) $((pid + 2))
      sessions="$(jq -c --argjson s "$(hc_kepler_overlap_session "$id" "$pid" claude-code idle)" \
        '. + [$s]' <<<"$sessions")"
      i=$((i + 1))
    done
  } >"$FIX/fixtures/docker-top.txt"
  printf '%s' "$sessions" >"$FIX/fixtures/kepler-sessions.json"
  touch "$FIX/fixtures/kepler-running"
}

echo "== Kepler 3/3 revived with agents two levels under the orbiter =="
setup_kepler_descendants
cat >"$FIX/fake-revive-3.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 3/3"
EOS
chmod +x "$FIX/fake-revive-3.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-3.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
snap_file="$FIX/bk/dev-box-preupgrade-teststamp/agents.json"
csv_rows=$(( $(wc -l <"$FIX/bk/dev-box-preupgrade-teststamp/live-sessions.csv") - 1 ))
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -qF 'snapshot: 3 live agent(s) (kepler 3, hc 0, other 0) shells 0' \
  && [ "$(jq '[.agents[] | select(.source == "kepler")] | length' "$snap_file")" -eq 3 ] \
  && [ "$csv_rows" -eq 3 ] \
  && ok "Kepler 3/3 with agents two levels under the orbiter exits 0" \
  || bad "rc=$rc csv_rows=$csv_rows out=$out"

echo "== Kepler 2/3 fails the verdict =="
setup_kepler_descendants
cat >"$FIX/fake-revive-2.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 2/3"
EOS
chmod +x "$FIX/fake-revive-2.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-2.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && echo "$out" | grep -q 'revived 2/3' \
  && ok "Kepler 2/3 exits 40" \
  || bad "rc=$rc out=$out"

echo "== Kepler revive without a revived verdict exits 40 =="
setup_kepler_descendants
cat >"$FIX/fake-revive-no-verdict.sh" <<'EOS'
#!/usr/bin/env bash
echo "reconnect done"
exit 0
EOS
chmod +x "$FIX/fake-revive-no-verdict.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-no-verdict.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && echo "$out" | grep -q 'reconnect done' \
  && ok "Kepler revive without a revived line exits 40" \
  || bad "rc=$rc out=$out"

echo "== a bare claude outside both process trees fails the verdict =="
setup_kepler_descendants
hc_descendant_top_row 4100900 4100001 claude --resume sess-bare >>"$FIX/fixtures/docker-top.txt"
map_pid 4100900 900
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-3.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] \
  && echo "$out" | grep -qF 'snapshot: 4 live agent(s) (kepler 3, hc 0, other 1) shells 0' \
  && echo "$out" | grep -q 'bare agent process (not under hc or kepler-server): claude --resume sess-bare' \
  && ok "bare claude outside both trees blocks as unrevivable" \
  || bad "rc=$rc out=$out"

echo "== hc wrapper that Kepler also lists is one hc row, not reconnected =="
setup_overlap() {
  init_fixtures
  jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
  hc_wrapper_get_body t1 /config/wt claude sess-overlap '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
    >"$FIX/fixtures/hc/get/t1.json"
  {
    hc_top_header
    hc_descendant_top_row 4100100 4100001 bash -lc "claude --resume sess-overlap; exec bash -l"
    hc_descendant_top_row 4100102 4100100 claude --resume sess-overlap
  } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100100 100; map_pid 4100102 102
  hc_kepler_overlap_session k-overlap 102 >"$FIX/fixtures/kepler-sessions.json"
  printf '%s' "[$(cat "$FIX/fixtures/kepler-sessions.json")]" >"$FIX/fixtures/kepler-sessions.json"
  touch "$FIX/fixtures/kepler-running"
  cat >"$FIX/fake-revive-called.sh" <<EOS
#!/usr/bin/env bash
echo called >>"$FIX/revive-called"
echo "revived 0/0"
EOS
  chmod +x "$FIX/fake-revive-called.sh"
  rm -f "$FIX/revive-called"
}
setup_overlap
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-called.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
snap_file="$FIX/bk/dev-box-preupgrade-teststamp/agents.json"
csv_rows=$(( $(wc -l <"$FIX/bk/dev-box-preupgrade-teststamp/live-sessions.csv") - 1 ))
overlap_kepler="$(jq -r '[.agents[] | select(.address == "t1") | (.kepler_id // "-")] | join(",")' "$snap_file")"
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 0, hc 1, other 0) shells 0' \
  && [ "$overlap_kepler" = k-overlap ] && [ "$csv_rows" -eq 0 ] \
  && [ ! -e "$FIX/revive-called" ] \
  && ok "hc wrapper that Kepler also lists is one hc row and not reconnected" \
  || bad "rc=$rc kepler=$overlap_kepler csv_rows=$csv_rows called=$([ -e "$FIX/revive-called" ] && echo yes || echo no) out=$out"

echo "== the hc terminal Kepler also listed missing still fails =="
setup_overlap
touch "$FIX/fixtures/hc/block_run"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-called.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/strip-hc-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
rm -f "$FIX/fixtures/hc/block_run"
[ "$rc" -eq 40 ] && echo "$out" | grep -q 'MISSING: address=t1 ' \
  && [ ! -e "$FIX/revive-called" ] \
  && ok "overlapping hc terminal not back exits 40" \
  || bad "rc=$rc out=$out"

echo "== kepler-server sessions under an hc shell stay Kepler rows and reconnect =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100200 4100100 node /config/.kepler-server/server/index.js
  hc_descendant_top_row 4100201 4100200 node runner.js
  hc_descendant_top_row 4100202 4100201 claude --resume session-k
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100200 200; map_pid 4100201 201; map_pid 4100202 202
printf '%s' "[$(hc_kepler_overlap_session k-shell 200 claude-code idle)]" \
  >"$FIX/fixtures/kepler-sessions.json"
touch "$FIX/fixtures/kepler-running"
cat >"$FIX/fake-revive-shell.sh" <<EOS
#!/usr/bin/env bash
cp "\$3" "$FIX/revive-shell.csv"
echo "revived 1/1"
EOS
chmod +x "$FIX/fake-revive-shell.sh"
rm -f "$FIX/revive-shell.csv"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-shell.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-noop.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
snap_file="$FIX/bk/dev-box-preupgrade-teststamp/agents.json"
hc_shell_kepler="$(jq -r '[.agents[] | select(.source == "hc_shell") | has("kepler_id")] | join(",")' "$snap_file" 2>/dev/null)"
kepler_rows="$(jq -r '[.agents[] | select(.source == "kepler") | .kepler_id] | join(",")' "$snap_file" 2>/dev/null)"
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -qF 'snapshot: 1 live agent(s) (kepler 1, hc 0, other 0) shells 1' \
  && [ -f "$FIX/revive-shell.csv" ] && grep -q '^k-shell,' "$FIX/revive-shell.csv" \
  && [ "$hc_shell_kepler" = false ] && [ "$kepler_rows" = k-shell ] \
  && ok "kepler-server sessions under an hc shell stay Kepler rows and reconnect" \
  || bad "rc=$rc hc_shell=$hc_shell_kepler kepler=$kepler_rows csv=$(cat "$FIX/revive-shell.csv" 2>/dev/null) out=$out"

# Real hc cases: an isolated core under $FIX, never the instance's own core.
real_hc="$(command -v hc 2>/dev/null || true)"
real_cc="$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)"
# The stub and its cwd stay outside /tmp: a /tmp path in an argv is an unrevivable item.
REAL=""
if [ -n "$real_hc" ] && [ -n "$real_cc" ]; then
  mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}" 2>/dev/null
  REAL="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/test-upgrade-real.XXXXXX" 2>/dev/null)" || REAL=""
  case "$REAL" in */tmp/*) rm -rf "$REAL"; REAL="" ;; esac
fi
if [ -z "$REAL" ]; then
  skipd "real hc revive cases (hc, a C compiler, or a cache dir outside /tmp is missing)"
else
  mkdir -p "$REAL/home" "$REAL/c" "$REAL/s" "$REAL/ca" "$REAL/r" "$REAL/d" "$REAL/w" "$REAL/stub"
  printf '#include <unistd.h>\nint main(void) {\n  const char r[] = "\\033]7501;state=idle\\033\\\\";\n  write(1, r, sizeof(r) - 1);\n  pause();\n  return 0;\n}\n' >"$REAL/stub/claude.c"
  "$real_cc" -o "$REAL/stub/claude" "$REAL/stub/claude.c"
  cat >"$REAL/hc" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$REAL/calls.log"
exec env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET HOME="$REAL/home" XDG_CONFIG_HOME="$REAL/c" \
  XDG_STATE_HOME="$REAL/s" XDG_CACHE_HOME="$REAL/ca" XDG_RUNTIME_DIR="$REAL/r" XDG_DATA_HOME="$REAL/d" \
  HC_SESSION="upgrade-test-$$" HC_SOCKET="$REAL/r/core.sock" "$real_hc" "\$@"
EOS
  chmod +x "$REAL/hc"
  cat >"$REAL/kill-all.sh" <<EOS
#!/usr/bin/env bash
for a in \$("$REAL/hc" ls --json | jq -r '.terminals[].address'); do "$REAL/hc" kill "\$a" >/dev/null 2>&1; done
for _ in \$(seq 50); do
  [ "\$("$REAL/hc" ls --json | jq '.terminals | length')" = 0 ] && exit 0
  sleep 0.1
done
exit 1
EOS
  chmod +x "$REAL/kill-all.sh"
  real_stop() { "$REAL/hc" server stop >/dev/null 2>&1 || true; }
  trap 'real_stop; rm -rf "$FIX" "$REAL"' EXIT
  # Installs the real-hc wrapper where the fake docker runs hc, then starts the core.
  real_setup() {
    init_fixtures
    real_stop
    cp "$REAL/hc" "$BIN/hc"
    # Each cwd is its own main checkout, so no repo-space shell joins the live list.
    printf '#!/usr/bin/env bash\n[ "$1" = -C ] && echo "$2/.git"\nexit 0\n' >"$BIN/git"
    printf '%s\n' 'PID ARGS' '1 bash' >"$FIX/fixtures/docker-top.txt"
    "$REAL/hc" server start >/dev/null 2>&1
    : >"$REAL/calls.log"
  }
  live_names() {
    "$REAL/hc" ls --json | jq -r '.terminals[].address' | while read -r a; do
      "$REAL/hc" get "$a" --json | jq -r '.name // "-"'
    done | sort | tr '\n' ' '
  }

  echo "== two named agents come back with their names =="
  real_setup
  "$REAL/hc" run --bg --name review-1 --cwd "$REAL/w" -- "$REAL/stub/claude" --resume s-1 >/dev/null
  "$REAL/hc" run --bg --name review-2 --cwd "$REAL/w" -- "$REAL/stub/claude" --resume s-2 >/dev/null
  jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$REAL/kill-all.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  names="$(live_names)"
  [ "$rc" -eq 0 ] && [ "$names" = "review-1 review-2 " ] \
    && ok "two named agents come back with their names" || bad "rc=$rc names=$names out=$out"

  echo "== unnamed terminal is relaunched without --name =="
  real_setup
  "$REAL/hc" run --bg --cwd "$REAL/w" -- "$REAL/stub/claude" --resume s-3 >/dev/null
  : >"$REAL/calls.log"
  rc=0
  out="$(UPGRADE_DEPLOY_CMD="$REAL/kill-all.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  revive_run="$(grep "^run .* -- $REAL/stub/claude --resume s-3\$" "$REAL/calls.log" || true)"
  back="$("$REAL/hc" ls --json | jq -r '.terminals[].address' | while read -r a; do
    "$REAL/hc" get "$a" --json | jq -c '[.name, .argv]'; done)"
  [ "$rc" -eq 0 ] && [ -n "$revive_run" ] && ! echo "$revive_run" | grep -q -- '--name' \
    && [ "$back" = "[null,[\"$REAL/stub/claude\",\"--resume\",\"s-3\"]]" ] \
    && ok "unnamed terminal is relaunched without --name" || bad "rc=$rc run=$revive_run back=$back out=$out"
  real_stop
  write_hc
  write_git
fi

upgrade_instance_parent_accepts_docker_child() {
  local rc=0 out
  out="$(upgrade_instance_docker_child_result)" || rc=$?
  if [ "$rc" -ne 0 ]; then return 1; fi
  if echo "$out" | grep -q '^SKIP:'; then return 0; fi
  if echo "$out" | grep -q '^PASS:'; then return 0; fi
  if echo "$out" | grep -q 'PASS=.*FAIL=0'; then return 0; fi
  return 1
}

upgrade_instance_parent_rejects_docker_child() {
  local rc=0 out
  out="$(upgrade_instance_docker_child_result)" || rc=$?
  [ "$rc" -ne 0 ]
}

echo "== image rotation: upgrade success rotates the held image into -prev =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
cat >"$FIX/rotation-deploy-noop.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/rotation-deploy-noop.sh"
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:older' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
image_generations="$(cat "$FIX"/img/tags/* 2>/dev/null | sort -u | grep -c . || true)"
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/img/tags/dev-server:app" 2>/dev/null)" = sha256:new ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:old ] \
  && [ ! -e "$FIX/img/tags/dev-server:app-prev-hold" ] \
  && [ "$image_generations" -le 2 ] \
  && ok "upgrade success rotates the held image into -prev and keeps two generations" \
  || bad "image rotation success rc=$rc gens=$image_generations tags=$(ls "$FIX/img/tags" 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -5)"

echo "== image rotation: failed upgrade keeps the last good -prev and hold; a later good one keeps it =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:bad' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
touch "$FIX/fixtures/hc/block_run"
cat >"$FIX/rotation-strip-hc.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/rotation-strip-hc.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-strip-hc.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:old ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app-prev-hold" 2>/dev/null)" = sha256:old ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app" 2>/dev/null)" = sha256:bad ] \
  && ok "failed upgrade keeps the last good -prev and the hold tag" \
  || bad "image rotation failed rc=$rc tags=$(for f in "$FIX"/img/tags/*; do printf '%s=%s ' "${f##*/}" "$(cat "$f")"; done) out=$(echo "$out" | tail -5)"
rm -f "$FIX/fixtures/hc/block_run"
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
cat >"$FIX/rotation-deploy-noop.sh" <<'EOS'
#!/usr/bin/env bash
exit 0
EOS
chmod +x "$FIX/rotation-deploy-noop.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
image_generations="$(cat "$FIX"/img/tags/* 2>/dev/null | sort -u | grep -c . || true)"
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/img/tags/dev-server:app" 2>/dev/null)" = sha256:new ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:old ] \
  && [ ! -e "$FIX/img/tags/dev-server:app-prev-hold" ] \
  && [ "$image_generations" -le 2 ] \
  && ok "a good upgrade after a failed one keeps the last good image as -prev" \
  || bad "image rotation good-after-fail rc=$rc gens=$image_generations tags=$(for f in "$FIX"/img/tags/*; do printf '%s=%s ' "${f##*/}" "$(cat "$f")"; done) out=$(echo "$out" | tail -5)"

echo "== image rotation: dry-run does not rotate -prev =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:older' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade --dry-run "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:older ] \
  && [ "$(cat "$FIX/img/tags/dev-server:app-prev-hold" 2>/dev/null)" = sha256:old ] \
  && ok "dry-run success does not rotate -prev" \
  || bad "image rotation dry-run rc=$rc tags=$(for f in "$FIX"/img/tags/*; do printf '%s=%s ' "${f##*/}" "$(cat "$f")"; done) out=$(echo "$out" | tail -5)"

echo "== image rotation: a failed -prev tag after a successful upgrade is non-zero =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:older' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
printf '%s' 'dev-server:app-prev' >"$FIX/img/fail-tag"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:older ] \
  && echo "$out" | grep -q 'previous image' \
  && echo "$out" | grep -q 'simulated tag failure' \
  && ok "a failed -prev tag after upgrade fails with a reason" \
  || bad "image rotation failed prev tag rc=$rc out=$(echo "$out" | tail -6)"

echo "== image rotation: a failed hold drop after a successful upgrade exits 20 with a reason =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:older' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
printf '%s' 'dev-server:app-prev-hold' >"$FIX/img/fail-rmi"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && [ "$(cat "$FIX/img/tags/dev-server:app-prev" 2>/dev/null)" = sha256:old ] \
  && [ -e "$FIX/img/tags/dev-server:app-prev-hold" ] \
  && echo "$out" | grep -q 'previous image' \
  && echo "$out" | grep -q 'cannot drop dev-server:app-prev-hold' \
  && echo "$out" | grep -q 'simulated rmi failure' \
  && ok "a failed hold drop after a successful upgrade exits 20 with a reason" \
  || bad "image rotation failed hold drop rc=$rc tags=$(ls "$FIX/img/tags" 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -6)"

echo "== image rotation: an unreadable hold tag after a successful upgrade exits 20 with a reason =="
init_fixtures
cat >"$FIX/env.rotation" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:app
DEVSERVER_PORT=2222
VOLUME_PATH=$FIX/vol
EOS
mkdir -p "$FIX/img/tags"
printf '%s' 'sha256:new' >"$FIX/img/tags/dev-server:app"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev"
printf '%s' 'sha256:old' >"$FIX/img/tags/dev-server:app-prev-hold"
printf '%s' 'dev-server:app-prev-hold' >"$FIX/img/fail-inspect"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/rotation-deploy-noop.sh" run_upgrade "$FIX/env.rotation" dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 20 ] && [ -e "$FIX/img/tags/dev-server:app-prev-hold" ] \
  && echo "$out" | grep -q 'previous image' \
  && echo "$out" | grep -q 'cannot inspect image dev-server:app-prev-hold' \
  && ok "an unreadable hold tag after a successful upgrade exits 20 with a reason" \
  || bad "image rotation hold inspect rc=$rc tags=$(ls "$FIX/img/tags" 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -6)"

plan_line_of() { printf '%s\n' "$1" | tail -n 1; }
plan_json_of() { plan_line_of "$1" | sed -n 's/^plan: //p'; }

# guard_refuses_snapshot_dir <dir>: the deploy.sh pre-recreate guard refuses a
# snapshot directory (exit 50) in the current fixtures.
guard_refuses_snapshot_dir() {
  local dir="$1" rc=0
  (
    cd "$DIR" || exit 1
    export UPGRADE_NO_SUDO=1 DEVSERVER_USER=dev UPGRADE_HOST_PROC="$FIX/proc" \
      HC_RESUME_CORE_RUNNING=1 UPGRADE_HC_RESUME_RECORD_LIB="$DIR/docker/hc-resume-record.sh" \
      HC_RESUME_REFRESH_LOCK_LIB="$DIR/docker/hc-refresh-lock.sh"
    PATH="$BIN:/bin:/usr/bin"
    # shellcheck disable=SC1091
    . "$DIR/scripts/lib/deploy-snapshot-guard.sh"
    deploy_snapshot_pre_recreate dev-box "$DIR" "$dir" 0
  ) >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 50 ]
}

echo "== dry-run: busy agent returns 12 at once with the plan and leaves nothing =="
init_fixtures
hc_set_status t1 working
write_record_deploy
mkdir -p "$FIX/drytmp"
rc=0
out="$(TMPDIR="$FIX/drytmp" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
last="$(plan_line_of "$out")"; plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] && [ ! -s "$FIX/fixtures/sleep.log" ] && [ ! -s "$FIX/deploy.record" ] \
  && [ ! -e "$FIX/bk" ] && [ -z "$(ls -A "$FIX/drytmp")" ] \
  && case "$last" in 'plan: {'*) true ;; *) false ;; esac \
  && jq -e '.busy == true and (.busy_reasons | length) == 1 and (.busy_reasons[0] | contains("working"))' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && ok "dry-run working agent returns 12 without sleep, prints plan last and leaves nothing" \
  || bad "dry-run busy rc=$rc last=$last bk=$(ls -d "$FIX/bk" 2>/dev/null) tmp=$(ls -A "$FIX/drytmp" 2>/dev/null) out=$out"

echo "== dry-run: blocked dialog returns 12 with its reason =="
init_fixtures
hc_set_status t1 blocked
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] && jq -e '.busy == true and (.busy_reasons[0] | contains("blocked"))' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'busy: hc terminal t1: blocked' \
  && ok "dry-run blocked dialog returns 12 with its reason" \
  || bad "dry-run blocked rc=$rc out=$out"

echo "== dry-run plan: only babysit-pr is not busy, cannot come back and needs the ack =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{ hc_top_header; hc_chain_launch_top_row 4100100 4100001 501; } >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && jq -e '.busy == false and (.busy_reasons | length) == 0
    and (.cannot_come_back | length) == 1
    and (.cannot_come_back[0].kind == "chain stage")
    and (.cannot_come_back[0].id == "t1@77")
    and (.cannot_come_back[0].approvable == true)
    and ((.cannot_come_back[0].reasons | join(" ")) | contains("chain stage"))' <<<"$plan" >/dev/null \
  && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && echo "$out" | grep -q 'chain stage (not revived)' \
  && ok "dry-run babysit-pr is not busy, listed under cannot come back with approvable true, exits 30" \
  || bad "babysit plan rc=$rc plan=$plan out=$out"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "dry-run babysit-pr with ack exits 0 with the plan last" \
  || bad "babysit ack rc=$rc out=$out"

echo "== dry-run plan: hc terminal with babysit-pr title/name only is not busy, cannot come back and needs the ack =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"spW","herdr.tab":"tbW"}' 100 \
  | jq '.name = "chain-501-babysit-pr" | . + {created_ms: 77}' >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100101 4100100 claude --resume sess-babysit
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && jq -e '.busy == false and (.busy_reasons | length) == 0 and (.unknown | length) == 0
    and (.stops | length) == 1
    and (.stops[0].kind == "chain stage" and .stops[0].id == "t1@77")
    and (.comes_back | length) == 0
    and (.cannot_come_back | length) == 1
    and (.cannot_come_back[0].kind == "chain stage")
    and (.cannot_come_back[0].id == "t1@77")
    and (.cannot_come_back[0].approvable == true)
    and ((.cannot_come_back[0].reasons | join(" ")) | contains("chain stage"))
    and ((.cannot_come_back[0].reasons | join(" ")) | contains("bare agent process"))
    and ([.cannot_come_back[] | select(.id == "sess-babysit")] | length == 0)' \
    <<<"$plan" >/dev/null \
  && ok "title/name-only babysit-pr stage is one chain stage item with folded descendants, not busy, exits 30" \
  || bad "title/name-only babysit plan rc=$rc plan=$plan out=$out"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "title/name-only babysit-pr stage with ack exits 0 with the plan last" \
  || bad "title/name-only babysit ack rc=$rc out=$out"

echo "== finished babysit-pr shell is an ordinary hc terminal that comes back =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"}' 100 \
  | jq '.name = "chain-501-babysit-pr" | . + {created_ms: 77, status:{state:"idle"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 0 ] && [ ! -s "$FIX/deploy.record" ] \
  && jq -e '.busy == false and (.stops | length) == 1
    and (.comes_back | length) == 1
    and (.comes_back[0].kind == "hc terminal")
    and (.comes_back[0].id == "t1@77")
    and (.cannot_come_back | length) == 0
    and (.unknown | length) == 0' <<<"$plan" >/dev/null \
  && ! printf '%s\n' "$out" | grep -q 'chain stage' \
  && ok "finished babysit-pr shell is a plain hc terminal and dry-run exits 0 without ack" \
  || bad "finished babysit dry-run rc=$rc plan=$plan out=$out"
: >"$FIX/fixtures/hc/calls.log"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && [ "$(grep -c . <<<"$runs")" -eq 1 ] \
  && grep -q -- '--name chain-501-babysit-pr --cwd /config/wt -- bash$' <<<"$runs" \
  && ! printf '%s\n' "$out" | grep -q 'MISSING:' \
  && ok "finished babysit-pr shell is revived and counted in final N/N without ack" \
  || bad "finished babysit full rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== babysit-pr shell with an agent under it is never revived =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"}' 100 \
  | jq '.name = "chain-501-babysit-pr" | . + {created_ms: 77, status:{state:"idle"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100101 4100100 claude --resume sess-babysit
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ -z "$runs" ] && ! printf '%s\n' "$out" | grep -q 'launch.sh' \
  && ok "babysit-pr shell with an agent under it is not revived" \
  || bad "babysit agent revive rc=$rc runs=$(tr '\n' '|' <<<"$runs") out=$out"

echo "== random-suffix launch.sh under a babysit-pr shell is one chain stage item =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"}' 100 \
  | jq '.name = "chain-501-babysit-pr" | . + {created_ms: 77, status:{state:"idle"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100101 4100100 bash /opt/skillbook-chain-Ab3xYz/launch.sh
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 30 ] && ! printf '%s\n' "$out" | grep -q 'busy:' \
  && echo "$out" | grep -q 'unrevivable: 1 item(s)' \
  && [ "$(printf '%s\n' "$out" | grep -c 'chain stage (not revived):')" -eq 1 ] \
  && jq -e '.busy == false and (.stops | length) == 1
    and (.comes_back | length) == 0
    and (.cannot_come_back | length) == 1
    and (.cannot_come_back[0].kind == "chain stage")
    and (.cannot_come_back[0].id == "t1@77")' <<<"$plan" >/dev/null \
  && ok "random-suffix launch.sh under a babysit-pr shell is one item and one chain_stage line" \
  || bad "random suffix stage rc=$rc plan=$plan out=$out"

echo "== /tmp random-suffix launch.sh under a babysit-pr shell is one chain stage =="
init_fixtures
jq -n '{terminals:[{address:"t1"}]}' >"$FIX/fixtures/hc/ls.json"
hc_plain_shell_get_body t1 /config/wt '{"title":"chain #501: babysit-pr","herdr.space":"sp1","herdr.tab":"tb1"}' 100 \
  | jq '.name = "chain-501-babysit-pr" | . + {created_ms: 77, status:{state:"idle"}}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_descendant_top_row 4100100 4100001 bash
  hc_descendant_top_row 4100101 4100100 bash /tmp/skillbook-chain-Qz9Wv2/launch.sh
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 30 ] \
  && [ "$(printf '%s\n' "$out" | grep -c 'chain stage (not revived):')" -eq 1 ] \
  && jq -e '.busy == false and (.cannot_come_back | length) == 1
    and (.cannot_come_back[0].kind == "chain stage")
    and (.cannot_come_back[0].id == "t1@77")' <<<"$plan" >/dev/null \
  && ok "/tmp random-suffix launch.sh under a babysit-pr shell is one chain stage item" \
  || bad "tmp random suffix stage rc=$rc plan=$plan out=$out"

echo "== dry-run: unreadable sources exit 12, list unknown and keep readable parts =="
for case in hc_down hc_ls hc_get top kepler_body kepler_port; do
  init_fixtures
  if [ "$case" = hc_get ]; then
    write_hc_live_fixture t1 t2
    write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-t1"]' 99 idle
  else
    write_hc_live_fixture t2
  fi
  write_hc_term t2 /config/wt claude sp11111111111111111111111111111111 tb22222222 '["claude","--resume","sess-t2"]' 101 idle
  touch "$FIX/fixtures/kepler-running"
  printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42}}]' \
    >"$FIX/fixtures/kepler-sessions.json"
  { hc_top_header; hc_descendant_top_row 4100042 4100001 grok chat; } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100042 42
  part=""; cause=""; readable=""
  case "$case" in
    hc_down) touch "$FIX/fixtures/hc/core_down"; part=hc; cause="hc core down"; readable=sess-k1 ;;
    hc_ls) touch "$FIX/fixtures/hc/ls_fails"; part=hc; cause="hc ls failed"; readable=sess-k1 ;;
    hc_get) printf 't1' >"$FIX/fixtures/hc/get_fail"; part=hc; cause="hc get t1 failed"; readable=sess-t2 ;;
    top) touch "$FIX/fixtures/docker_top_fails"; part="docker top"; cause="docker top failed"; readable=sess-t2 ;;
    kepler_body)
      printf '%s' '{"error":"not a list"}' >"$FIX/fixtures/kepler-sessions.json"
      part=kepler; cause="kepler-server: did not answer with a session list"; readable=sess-t2 ;;
    kepler_port) touch "$FIX/fixtures/kepler-port-check-fails"; part=kepler; cause="kepler-server port check failed"; readable=sess-t2 ;;
  esac
  write_record_deploy
  rc=0
  out="$(WAIT_MAX=0 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  plan="$(plan_json_of "$out")"
  [ "$rc" -eq 12 ] && [ ! -s "$FIX/deploy.record" ] && [ ! -s "$FIX/fixtures/sleep.log" ] \
    && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
    && jq -e --arg p "$part" --arg c "$cause" \
      '.busy == true and (.unknown | any(.part == $p and .cause == $c))' <<<"$plan" >/dev/null \
    && jq -e --arg id "$readable" '.stops | any(.id == $id)' <<<"$plan" >/dev/null \
    && ok "dry-run $case: exit 12, unknown $part ($cause), readable $readable kept" \
    || bad "dry-run $case rc=$rc plan=$plan out=$out"
done

echo "== dry-run: terminal ending between hc ls and hc get is not unknown or busy =="
init_fixtures
write_hc_live_fixture t1
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
printf '0 t1 ended' >"$FIX/fixtures/hc/get_fail_window"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 0 ] && jq -e '.busy == false and (.unknown | length) == 0
    and (.stops | length) == 0 and (.comes_back | length) == 0' <<<"$plan" >/dev/null \
  && ! echo "$out" | grep -q 'busy:' \
  && ok "terminal ending between hc ls and hc get is neither unknown nor busy" \
  || bad "ended plan rc=$rc plan=$plan out=$out"
init_fixtures
write_hc_live_fixture t1
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
printf '0 t1 finished' >"$FIX/fixtures/hc/get_fail_window"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 0 ] && jq -e '.busy == false and (.unknown | length) == 0
    and (.stops | length) == 0 and (.comes_back | length) == 0' <<<"$plan" >/dev/null \
  && ! echo "$out" | grep -q 'busy:' \
  && ok "terminal finished between hc ls and hc get is neither unknown nor busy" \
  || bad "finished plan rc=$rc plan=$plan out=$out"

echo "== dry-run: busy and unrevivable lists both and exits 12 =="
init_fixtures
hc_set_status t1 working
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"
printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] && jq -e '.busy == true
  and (.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-1.md" and .approvable == true))' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && echo "$out" | grep -q '/tmp/handoff-1.md' \
  && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "dry-run busy with unrevivable items exits 12 with both in the plan" \
  || bad "busy unrevivable rc=$rc plan=$plan out=$out"

echo "== dry-run: container inspect failure exits 11 with no plan line =="
init_fixtures
touch "$FIX/fixtures/docker_inspect_fails"
write_record_deploy
mkdir -p "$FIX/drytmp"
rc=0
out="$(TMPDIR="$FIX/drytmp" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] && [ ! -e "$FIX/bk" ] \
  && [ -z "$(ls -A "$FIX/drytmp")" ] \
  && ! printf '%s\n' "$out" | grep -q '^plan: ' \
  && ok "dry-run inspect failure exits 11 with no plan line and leaves nothing" \
  || bad "inspect fail rc=$rc out=$out"

echo "== dry-run plan: idle exits 0, two runs print the same plan and change nothing =="
init_fixtures
write_record_deploy
mkdir -p "$FIX/drytmp" "$FIX/vol/.kepler-server/data" "$FIX/img/tags"
: >"$FIX/vol/.kepler-server/data/app.db"
printf '%s' 'sha256:keep' >"$FIX/img/tags/dev-server:keep"
vol_before="$(find "$FIX/vol" -type f -exec sha256sum {} + | sort)"
rc1=0
out1="$(TMPDIR="$FIX/drytmp" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc1=$?
rc2=0
out2="$(TMPDIR="$FIX/drytmp" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc2=$?
plan1="$(plan_line_of "$out1")"; plan2="$(plan_line_of "$out2")"
vol_after="$(find "$FIX/vol" -type f -exec sha256sum {} + | sort)"
[ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ -n "$plan1" ] && [ "$plan1" = "$plan2" ] \
  && [ "$(jq -r '.container + " " + (.busy|tostring)' <<<"$(plan_json_of "$out1")")" = "dev-box false" ] \
  && [ ! -s "$FIX/deploy.record" ] && [ ! -e "$FIX/bk" ] && [ -z "$(ls -A "$FIX/drytmp")" ] \
  && [ ! -e "$FIX/fixtures/sqlite.log" ] && [ "$vol_before" = "$vol_after" ] \
  && [ "$(cat "$FIX/img/tags/dev-server:keep")" = "sha256:keep" ] \
  && ! grep -Eq '^(update|rm|run|build|tag|rmi|cp|start|restart|kill)( |$)' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(label|run|send) ' "$FIX/fixtures/hc/calls.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] \
  && ok "dry-run idle exits 0, two runs print the same plan, no deploy/volume/image writes, nothing on host" \
  || bad "idle dry-run rc=$rc1/$rc2 plan1=$plan1 plan2=$plan2 deploy=$(cat "$FIX/deploy.record") bk=$(ls -d "$FIX/bk" 2>/dev/null) tmp=$(ls -A "$FIX/drytmp" 2>/dev/null) sqlite=$([ -e "$FIX/fixtures/sqlite.log" ] && echo yes) vol_same=$([ "$vol_before" = "$vol_after" ] && echo yes || echo no) tags=$(ls "$FIX/img/tags") docker=$(grep -E '^(update|rm|run|build|tag|rmi|cp|start|restart|kill)( |$)' "$FIX/fixtures/docker.log" | head -3)"

echo "== dry-run: SNAPSHOT_ONLY=1 prints the same plan and keeps its backup directory =="
init_fixtures
write_record_deploy
rc=0
dry_out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$FIX/bk" ] || true
rc_snap=0
snap_out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc_snap=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$rc" -eq 0 ] && [ "$rc_snap" -eq 0 ] \
  && [ "$(plan_line_of "$dry_out")" = "$(plan_line_of "$snap_out")" ] \
  && [ -f "$bk/agents.json" ] && [ -f "$bk/live-sessions.csv" ] \
  && [ ! -s "$FIX/deploy.record" ] \
  && ok "SNAPSHOT_ONLY=1 prints the same plan and keeps agents.json and live-sessions.csv" \
  || bad "snapshot-only rc=$rc/$rc_snap dry=$(plan_line_of "$dry_out") snap=$(plan_line_of "$snap_out") bk=$(ls "$bk" 2>/dev/null) out=$snap_out"
init_fixtures
hc_set_status t1 working
write_record_deploy
rc=0
out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$rc" -eq 12 ] && [ -f "$bk/agents.json" ] && [ -f "$bk/live-sessions.csv" ] \
  && jq -e '.busy == true' <<<"$(plan_json_of "$out")" >/dev/null \
  && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "SNAPSHOT_ONLY=1 busy exits 12, prints the plan last and keeps its backup directory" \
  || bad "snapshot-only busy rc=$rc bk=$(ls "$bk" 2>/dev/null) out=$out"

echo "== dry-run plan: plan stable ids, approvable, reasons on the item, chain descendants folded =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/missing_cwd"
mkdir -p "$FIX/fixtures/tmp"
printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
write_hc_live_fixture t1 t2 t3 t4 t5
write_hc_term t1 /config/wt claude spW tb1 '["claude","--resume","sess-r1"]' 101 idle
write_hc_term t2 /config/wt bash spW tb2 '["bash"]' '' idle
jq '. + {created_ms: 42, name: null}' "$FIX/fixtures/hc/get/t2.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t2.json"
write_hc_term t3 /gone/x claude spW tb3 '["claude","--resume","sess-t3"]' 103 idle
jq '. + {resume_id: null, foreground: {name:"claude", cwd:"/gone/x", argv:["claude"]}}' \
  "$FIX/fixtures/hc/get/t3.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t3.json"
jq 'del(.created_ms)' "$FIX/fixtures/hc/get/t3.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t3.json"
jq -n '{address:"t4",cwd:"/config/wt",name:"note",labels:{"herdr.space":"spW","herdr.tab":"tb4"},
  status:{state:"idle"},created_ms:9,
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--append-system-prompt","/tmp/argv-note.md"],pid:104}}' \
  >"$FIX/fixtures/hc/get/t4.json"
hc_chain_stage_get_body t5 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t5.json"
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k1","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
{
  hc_top_header
  hc_descendant_top_row 4100042 4100001 grok chat
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100901 4100100 claude --resume sess-babysit
  hc_descendant_top_row 4100050 4100001 grok chat
  hc_chain_launch_top_row 4100200 4100001 7
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42; map_pid 4100100 100; map_pid 4100901 901; map_pid 4100050 50; map_pid 4100200 200
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] && [ "$(jq -r '.format' <<<"$plan")" = 1 ] \
  && jq -e '
    (.stops | any(.id == "sess-r1" and .kind == "hc terminal"))
    and (.comes_back | any(.id == "sess-r1"))
    and (.comes_back | any(.id == "t2@42"))
    and (.comes_back | any(.kind == "Kepler session" and .id == "sess-k1"))
    and (.cannot_come_back | any(.kind == "hc terminal" and .id == null and .approvable == false and ((.reasons | join(" ")) | contains("cwd missing"))))
    and (.cannot_come_back | any(.id == "t4@9" and .approvable == true and ((.reasons | join(" ")) | contains("argv references /tmp/argv-note.md"))))
    and ([.cannot_come_back[] | select(.id == "t4@9")] | length == 1)
    and ([.cannot_come_back[] | select(.id == "t4@9") | .reasons | length] == [2])
    and (.cannot_come_back | all(has("approvable")))
    and (.stops | all(has("kind") and has("id") and has("agent") and has("name") and has("folder")))
    and (.comes_back | all(has("kind") and has("id") and has("agent") and has("name") and has("folder")))
    and (.cannot_come_back | any(.kind == "agent process" and .id == null and .approvable == false))
    and (.cannot_come_back | any(.kind == "chain stage" and .id == null and .approvable == false))
    and (.cannot_come_back | any(.kind == "chain stage" and .id == "t5@77" and .approvable == true and ((.reasons | join(" ")) | contains("bare agent process")) and ((.reasons | join(" ")) | contains("chain stage"))))
    and (.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-1.md" and .approvable == true))
    and ([.stops[] | select(.kind == "file")] | length == 0)
    and ([.stops[] | select(.id == "/tmp/argv-note.md")] | length == 0)
    and ([.cannot_come_back[] | select(.id == "sess-babysit")] | length == 0)
  ' <<<"$plan" >/dev/null \
  && ok "plan carries stable ids, approvable, one item per session, folded babysit descendants and reasons on the terminal" \
  || bad "plan content rc=$rc plan=$plan out=$out"

echo "== dry-run plan: plan line carries no prompts, pids, backup paths or tokens =="
init_fixtures
write_record_deploy
write_hc_live_fixture t1
hc_get_body t1 /config/wt '["claude","-p","SECRET-PROMPT-WORDS"]' '{"herdr.space":"sp1","herdr.tab":"tb1"}' idle \
  >"$FIX/fixtures/hc/get/t1.json"
jq '. + {created_ms: 5}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
printf '%s\n' 'PID PPID ARGS' '4198765 4198764 claude -p SECRET-PROMPT-WORDS' >"$FIX/fixtures/docker-top.txt"
map_pid 4198765 987654
rc=0
out="$(OPENAI_API_KEY=sk-secret-token UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan_line="$(plan_line_of "$out")"
[ "$rc" -eq 12 ] && case "$plan_line" in 'plan: {'*) true ;; *) false ;; esac \
  && ! printf '%s\n' "$plan_line" | grep -q 'SECRET-PROMPT-WORDS' \
  && ! printf '%s\n' "$plan_line" | grep -q 'sk-secret-token' \
  && ! printf '%s\n' "$plan_line" | grep -q '987654' \
  && ! printf '%s\n' "$plan_line" | grep -q '4198765' \
  && ! printf '%s\n' "$plan_line" | grep -q 'preupgrade' \
  && ! printf '%s\n' "$plan_line" | grep -q "$FIX" \
  && ! printf '%s\n' "$plan_line" | grep -q 'teststamp' \
  && ok "plan line has no prompt, token, pid, backup path or run stamp" \
  || bad "plan leak rc=$rc line=$plan_line"

echo "== dry-run: result order is 11, 12, 41, 30, 0 and the plan is printed before 12/41/30/0 =="
init_fixtures
hc_set_status t1 working
jq '.labels = {}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 12 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && jq -e '.busy == true and (.cannot_come_back | length) > 0' <<<"$(plan_json_of "$out")" >/dev/null \
  && ok "busy, post-check failure and unrevivable items exit 12 with the plan last" \
  || bad "order 12 rc=$rc out=$out"
init_fixtures
jq '.labels = {}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 41 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && jq -e '.busy == false and (.cannot_come_back | length) > 0' <<<"$(plan_json_of "$out")" >/dev/null \
  && ok "post-check failure beats unrevivable exit 30, exits 41 with the plan last" \
  || bad "order 41 rc=$rc out=$out"
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 30 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "unrevivable without ack exits 30 with the plan last" \
  || bad "order 30 rc=$rc out=$out"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
  && ok "unrevivable with ack exits 0 with the plan last" \
  || bad "order 0 rc=$rc out=$out"

real_plan_of() { printf '%s\n' "$1" | sed -n 's/^plan: //p' | tail -n 1; }

echo "== real upgrade: busy for the whole wait exits 10 with no plan line and leaves the container untouched =="
init_fixtures
hc_set_status t1 working
write_record_deploy
: >"$FIX/fixtures/docker.log"
rc=0
out="$(WAIT_MAX=60 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 10 ] && [ ! -s "$FIX/deploy.record" ] \
  && [ ! -e "$FIX/bk/dev-box-preupgrade-teststamp" ] \
  && ! printf '%s\n' "$out" | grep -q '^plan: ' \
  && grep -qx '60' "$FIX/fixtures/sleep.log" \
  && echo "$out" | grep -q 'ABORT: 1 busy item(s) after 60s' \
  && ! grep -Eq '^(update|rm|run|build|tag|rmi|cp|start|restart|kill)( |$)' "$FIX/fixtures/docker.log" \
  && ok "real upgrade busy for the whole wait exits 10 with no plan line and leaves the container untouched" \
  || bad "real upgrade busy wait rc=$rc deploy=$(cat "$FIX/deploy.record" 2>/dev/null) bk=$(ls -d "$FIX/bk" 2>/dev/null) sleep=$(tr '\n' '|' <"$FIX/fixtures/sleep.log") out=$out"

echo "== real upgrade: computes the plan after the wait from the sessions at that time =="
init_fixtures
hc_set_status t1 working
write_record_deploy
cat >"$FIX/fixtures/on-sleep.sh" <<EOS
#!/usr/bin/env bash
rm -f "$FIX/fixtures/hc/get/t1.json"
jq -n '{terminals:[{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
jq -n '{address:"t2",cwd:"/config/wt",name:"claude",
  labels:{"herdr.space":"sp1","herdr.tab":"tb1"},status:{state:"idle"},created_ms:222,
  foreground:{name:"claude",cwd:"/config/wt",argv:["claude","--resume","sess-new"],pid:101}}' \
  >"$FIX/fixtures/hc/get/t2.json"
printf '%s\n' 'PID ARGS' '4100101 claude --resume sess-new' >"$FIX/fixtures/docker-top.txt"
mkdir -p "$FIX/proc/4100101"
printf 'Name:\tagent\nPid:\t4100101\nNSpid:\t4100101\t101\n' >"$FIX/proc/4100101/status"
EOS
rc=0
out="$(WAIT_MAX=60 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && jq -e '(.busy == false)
    and (.stops | any(.kind == "hc terminal" and .id == "sess-new" and .agent == "claude" and .folder == "/config/wt"))
    and ([.stops[] | select(.id == "sess-abc-1")] | length == 0)' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && grep -qx '60' "$FIX/fixtures/sleep.log" \
  && [ "$(jq -r '.agents[0].resume_id' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)" = "sess-new" ] \
  && ok "real upgrade prints a plan computed after the wait with the current sessions" \
  || bad "real upgrade wait change rc=$rc plan=$plan snap=$(cat "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null | head -c 300) out=$out"

echo "== real upgrade: prints the plan from its snapshot before the unrevivable gate and the deploy =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
plan_ln="$(printf '%s\n' "$out" | grep -n '^plan: ' | head -1 | cut -d: -f1)"
gate_ln="$(printf '%s\n' "$out" | grep -n 'refusing recreate' | head -1 | cut -d: -f1)"
[ "$rc" -eq 30 ] && [ ! -s "$FIX/deploy.record" ] \
  && jq -e '(.busy == false)
    and (.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-1.md" and .approvable == true))
    and (.stops | any(.kind == "hc terminal" and .id == "sess-abc-1"))' <<<"$plan" >/dev/null \
  && [ -n "$plan_ln" ] && [ -n "$gate_ln" ] && [ "$plan_ln" -lt "$gate_ln" ] \
  && ok "real upgrade prints the snapshot plan before the unrevivable gate" \
  || bad "real upgrade pre-gate rc=$rc plan_ln=$plan_ln gate_ln=$gate_ln plan=$plan out=$out"
init_fixtures
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
snap_id="$(jq -r '.agents[0].resume_id' "$FIX/bk/dev-box-preupgrade-teststamp/agents.json" 2>/dev/null)"
plan_ln="$(printf '%s\n' "$out" | grep -n '^plan: ' | head -1 | cut -d: -f1)"
snap_ln="$(printf '%s\n' "$out" | grep -n 'snapshot: 1 live agent' | head -1 | cut -d: -f1)"
deploy_ln="$(printf '%s\n' "$out" | grep -n 'deploy rc=' | head -1 | cut -d: -f1)"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && jq -e --arg id "$snap_id" '(.busy == false) and (.stops | any(.kind == "hc terminal" and .id == $id))' <<<"$plan" >/dev/null \
  && [ -n "$plan_ln" ] && [ -n "$snap_ln" ] && [ -n "$deploy_ln" ] \
  && [ "$snap_ln" -lt "$plan_ln" ] && [ "$plan_ln" -lt "$deploy_ln" ] \
  && ok "real upgrade prints the snapshot plan after the snapshot and before the deploy" \
  || bad "real upgrade pre-deploy rc=$rc snap_ln=$snap_ln plan_ln=$plan_ln deploy_ln=$deploy_ln plan=$plan out=$out"

write_valid_plan() {
  local file="$1" filter="${2:-.}"
  jq -n --arg c dev-box '{format:1,container:$c,stops:[],comes_back:[],
    cannot_come_back:[],unknown:[],busy:false,busy_reasons:[]}' | jq "$filter" >"$file"
}
approved_plan_from_dry() {
  local out rc=0
  out="$(run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  printf '%s\n' "$out" | tail -n 1 | sed -n 's/^plan: //p' >"$1"
  jq -e '.format == 1' "$1" >/dev/null
}
prebuild_13_clean() {
  local rc="$1" out="$2"
  [ "$rc" -eq 13 ] && [ ! -s "$FIX/deploy.record" ] \
    && [ ! -e "$FIX/vol/.dev-server/preupgrade-teststamp" ] \
    && [ ! -s "$FIX/fixtures/systemctl.log" ] \
    && ! grep -Eq '^(update|rm|run|build|tag|rmi|cp)( |$)' "$FIX/fixtures/docker.log" \
    && case "$(printf '%s\n' "$out" | tail -n 1)" in 'plan: {'*) true ;; *) false ;; esac
}

echo "== approved plan: refused with 2 before wait, snapshot or build =="
mkdir -p "$FIX/plans"
ap_valid="$FIX/plans/valid.json"
ap_unreadable="$FIX/plans/unreadable.json"
ap_empty="$FIX/plans/empty.json"
ap_malformed="$FIX/plans/malformed.json"
ap_missing_part="$FIX/plans/missing-part.json"
ap_wrong_type="$FIX/plans/wrong-type.json"
ap_other_format="$FIX/plans/other-format.json"
ap_other_container="$FIX/plans/other-container.json"
ap_missing_busy_reasons="$FIX/plans/missing-busy-reasons.json"
ap_wrong_busy_reasons="$FIX/plans/wrong-busy-reasons.json"
ap_busy_no_reasons="$FIX/plans/busy-no-reasons.json"
ap_idle_with_reasons="$FIX/plans/idle-with-reasons.json"
write_valid_plan "$ap_valid"
write_valid_plan "$ap_unreadable"
chmod 000 "$ap_unreadable"
: >"$ap_empty"
printf '{' >"$ap_malformed"
write_valid_plan "$ap_missing_part" 'del(.stops)'
write_valid_plan "$ap_missing_busy_reasons" 'del(.busy_reasons)'
write_valid_plan "$ap_wrong_type" '.busy = "no"'
write_valid_plan "$ap_wrong_busy_reasons" '.busy_reasons = [1]'
write_valid_plan "$ap_busy_no_reasons" '.busy = true | .busy_reasons = []'
write_valid_plan "$ap_idle_with_reasons" '.busy = false | .busy_reasons = ["unexpected"]'
write_valid_plan "$ap_other_format" '.format = 2'
write_valid_plan "$ap_other_container" '.container = "other"'
for plan_case in "missing:$FIX/plans/absent.json" "unreadable:$ap_unreadable" "empty:$ap_empty" \
  "malformed:$ap_malformed" "missing-part:$ap_missing_part" "missing-busy-reasons:$ap_missing_busy_reasons" \
  "wrong-type:$ap_wrong_type" "wrong-busy-reasons:$ap_wrong_busy_reasons" \
  "busy-no-reasons:$ap_busy_no_reasons" "idle-with-reasons:$ap_idle_with_reasons" \
  "other-format:$ap_other_format" "other-container:$ap_other_container"; do
  access="${plan_case%%:*}"; plan_file="${plan_case#*:}"
  init_fixtures
  write_record_deploy
  rc=0
  out="$(run_upgrade --approved-plan "$plan_file" .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 2 ] && [ ! -s "$FIX/fixtures/sleep.log" ] \
    && [ ! -e "$FIX/bk/dev-box-preupgrade-teststamp" ] && [ ! -s "$FIX/deploy.record" ] \
    && [ ! -s "$FIX/fixtures/docker.log" ] && echo "$out" | grep -qi 'approved.plan' \
    && ok "approved plan refused with 2 before wait, snapshot or build ($access)" \
    || bad "approved plan $access rc=$rc out=$out"
done
chmod 600 "$ap_unreadable"
init_fixtures
write_record_deploy
rc=0
out="$(run_upgrade --approved-plan "" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/fixtures/sleep.log" ] && [ ! -s "$FIX/deploy.record" ] \
  && [ ! -s "$FIX/fixtures/docker.log" ] \
  && ok "approved plan empty flag value refused with 2" || bad "approved empty value rc=$rc out=$out"
init_fixtures
write_record_deploy
rc=0
out="$(run_upgrade --approved-plan= .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$FIX/fixtures/sleep.log" ] && [ ! -s "$FIX/deploy.record" ] \
  && ok "approved plan empty --flag= value refused with 2" || bad "approved empty= rc=$rc out=$out"
for dry_mode in dry snapshot; do
  init_fixtures
  write_record_deploy
  rc=0
  if [ "$dry_mode" = dry ]; then
    out="$(run_upgrade --approved-plan "$ap_valid" --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
  else
    out="$(SNAPSHOT_ONLY=1 run_upgrade --approved-plan "$ap_valid" .env.fake dev-box dev 2>&1)" || rc=$?
  fi
  [ "$rc" -eq 2 ] && [ ! -s "$FIX/fixtures/sleep.log" ] \
    && [ ! -e "$FIX/bk/dev-box-preupgrade-teststamp" ] && [ ! -s "$FIX/deploy.record" ] \
    && [ ! -s "$FIX/fixtures/docker.log" ] \
    && ok "approved plan refused with 2 together with $dry_mode" \
    || bad "approved plan with $dry_mode rc=$rc out=$out"
done

echo "== approved plan: pre-build comparison stops with 13 for a new unrevivable item, untouched and plan last =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/clean.json"
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/clean.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-1.md" and .approvable == true)' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: file id=/tmp/handoff-1.md' \
  && echo "$out" | grep -q '/tmp/handoff-1.md' \
  && ok "new unrevivable item stops before build with 13, reasons printed, plan last and untouched" \
  || bad "new unrevivable rc=$rc plan=$plan out=$out"

echo "== approved plan: mismatch together with a general ack still stops with 13 before the build =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/clean-ack.json"
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box run_upgrade --approved-plan "$FIX/plans/clean-ack.json" \
  .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.id == "/tmp/handoff-1.md")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'handoff-1.md' \
  && ok "mismatch plus a general ack still exits 13 before the build" \
  || bad "general ack mismatch rc=$rc plan=$plan out=$out"

echo "== approved plan: item moved from comes back to cannot come back stops with 13 =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/moved.json"
touch "$FIX/fixtures/missing_cwd"
write_hc_term t1 /gone claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-abc-1"]' 99 idle
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/moved.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-abc-1"
      and ((.reasons | join(" ")) | contains("cwd missing")))' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: hc terminal id=sess-abc-1' \
  && echo "$out" | grep -q 'cwd missing' \
  && ok "item moved from comes back to cannot come back stops with 13" \
  || bad "moved item rc=$rc plan=$plan out=$out"

echo "== approved plan: session ended since approval continues =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/ended.json"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID PPID ARGS' >"$FIX/fixtures/docker-top.txt"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/ended.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && [ "$(jq -c '.stops' <<<"$plan")" = '[]' ] \
  && ok "session ended since approval continues" \
  || bad "ended session rc=$rc plan=$plan out=$out"

echo "== approved plan: the plan busy flag is ignored =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/busy-flag.json"
jq '.busy = true | .busy_reasons = ["kept from approval"]' "$FIX/plans/busy-flag.json" \
  >"$FIX/plans/busy-flag.tmp" && mv "$FIX/plans/busy-flag.tmp" "$FIX/plans/busy-flag.json"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/busy-flag.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && ok "the approved plan busy flag is ignored" \
  || bad "approved busy flag rc=$rc out=$out"

echo "== approved plan: new session that comes back continues and is revived =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/new-comes-back.json"
write_hc_term t2 /config/wt grok sp11111111111111111111111111111111 tb22222222 '["grok","--resume","sess-new"]' 101 idle
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID PPID ARGS' '4100099 claude --resume sess-abc-1' '4100101 grok --resume sess-new' \
  >"$FIX/fixtures/docker-top.txt"
map_pid 4100101 101
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/new-comes-back.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && jq -e '.stops | any(.kind == "hc terminal" and .id == "sess-new")
    and any(.kind == "hc terminal" and .id == "sess-abc-1")' <<<"$plan" >/dev/null \
  && grep -q -- '-- claude --resume sess-abc-1$' <<<"$runs" \
  && grep -q -- '-- grok --resume sess-new$' <<<"$runs" \
  && ok "new session that comes back continues and is revived" \
  || bad "new comes back rc=$rc runs=$(tr '\n' '|' <<<"$runs") plan=$plan out=$out"

echo "== approved plan: approved item that gains a second reason or another name/folder continues =="
init_fixtures
write_record_deploy
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{ hc_top_header; hc_chain_launch_top_row 4100100 4100001 501; } >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
approved_plan_from_dry "$FIX/plans/chain-one.json"
touch "$FIX/fixtures/missing_cwd"
hc_chain_stage_get_body t1 /gone 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "renamed-stage" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/chain-one.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && jq -e '([.cannot_come_back[] | select(.kind == "chain stage" and .id == "t1@77")] | length) == 1
    and (.cannot_come_back[] | select(.id == "t1@77") | .reasons | length) == 2
    and (.cannot_come_back[] | select(.id == "t1@77") | .name) == "renamed-stage"
    and (.cannot_come_back[] | select(.id == "t1@77") | .folder) == "/gone"' <<<"$plan" >/dev/null \
  && ok "approved item gaining a second reason or another name/folder continues (same kind and id)" \
  || bad "second reason rc=$rc plan=$plan out=$out"

echo "== approved plan: part unreadable after the busy check passed exits 13 with unknown =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/readable.json"
printf '1 t1 listed' >"$FIX/fixtures/hc/get_fail_window"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/readable.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.unknown | any(.part == "hc" and .cause == "hc get t1 failed")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: unknown hc: hc get t1 failed' \
  && ok "part unreadable after the busy check passed exits 13 and is listed under unknown" \
  || bad "unreadable after busy rc=$rc plan=$plan out=$out"

echo "== approved plan: no plan can be built exits 11 with no plan line =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/for-11.json"
touch "$FIX/fixtures/docker_inspect_fails"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/for-11.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 11 ] && [ ! -s "$FIX/deploy.record" ] \
  && ! printf '%s\n' "$out" | grep -q '^plan: ' \
  && ok "approved-plan run with no buildable plan exits 11 and prints no plan line" \
  || bad "no plan rc=$rc out=$out"

echo "== approved plan: same name and folder with another id stops with 13 =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/missing_cwd"
printf '%s\n' 'PID PPID ARGS' >"$FIX/fixtures/docker-top.txt"
write_hc_term t1 /gone claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-a"]' 99 idle
jq '. + {created_ms: 100}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
approved_plan_from_dry "$FIX/plans/name-id.json"
jq '.foreground.argv = ["claude","--resume","sess-b"]' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" \
  && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/name-id.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.id == "sess-b" and .kind == "hc terminal"
      and .name == "claude" and .folder == "/gone")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: hc terminal id=sess-b' \
  && ok "same name and folder with another id stops with 13" \
  || bad "same name another id rc=$rc plan=$plan out=$out"

echo "== approved plan: same address with another created_ms stops with 13 =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/missing_cwd"
printf '%s\n' 'PID PPID ARGS' >"$FIX/fixtures/docker-top.txt"
write_hc_term t1 /gone claude sp11111111111111111111111111111111 tb11111111 '["bash"]' '' idle
jq '. + {created_ms: 100}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
approved_plan_from_dry "$FIX/plans/cm100.json"
jq '.created_ms = 200' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" \
  && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/cm100.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "t1@200")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: hc terminal id=t1@200' \
  && ok "same address with another created_ms stops with 13" \
  || bad "same address created_ms rc=$rc plan=$plan out=$out"

echo "== approved plan: bare agent without a stable id is approvable false and always stops =="
init_fixtures
write_record_deploy
write_hc_live_fixture
printf '%s\n' 'PID PPID ARGS' '4100050 4100001 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
approved_plan_from_dry "$FIX/plans/bare.json"
jq -e '.cannot_come_back | any(.kind == "agent process" and .id == null and .approvable == false)' \
  "$FIX/plans/bare.json" >/dev/null
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/bare.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "agent process" and .id == null and .approvable == false)' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'no stable id, cannot be approved' \
  && ok "bare agent without a stable id is approvable false and stops even when listed in the approved plan" \
  || bad "bare agent approved rc=$rc plan=$plan out=$out"

echo "== approved plan: new handoff path stops with 13 =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'one' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/handoff-one.json"
printf '/tmp/handoff-2.md\n' >"$FIX/fixtures/tmp_handoffs.txt"
printf 'two' >"$FIX/fixtures/tmp/handoff-2.md"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/handoff-one.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-2.md")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: file id=/tmp/handoff-2.md' \
  && ok "new handoff path stops with 13 before build and leaves the volume untouched" \
  || bad "new handoff rc=$rc plan=$plan out=$out"

echo "== approved plan: same handoff path with changed content continues and copies the current content =="
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'one' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/handoff-same.json"
printf 'two' >"$FIX/fixtures/tmp/handoff-1.md"
write_real_deploy_files
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/handoff-same.json")" || rc=$?
copied="$(cat "$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md" 2>/dev/null)"
build_ln="$(grep -n '^build ' "$FIX/fixtures/docker.log" | head -1 | cut -d: -f1)"
cp_ln="$(grep -n '^cp dev-box:/tmp/handoff-1\.md ' "$FIX/fixtures/docker.log" | head -1 | cut -d: -f1)"
[ "$rc" -eq 0 ] && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && [ "$copied" = two ] && [ -n "$build_ln" ] && [ -n "$cp_ln" ] && [ "$build_ln" -lt "$cp_ln" ] \
  && ok "same handoff path with changed content continues and copies the current content after the build" \
  || bad "handoff content rc=$rc copied=[$copied] build=$build_ln cp=$cp_ln out=$(echo "$out" | tail -8)"

echo "== approved plan: two items with one id, only one approved, stops with 13 =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/missing_cwd"
printf '%s\n' 'PID PPID ARGS' >"$FIX/fixtures/docker-top.txt"
write_hc_term t1 /gone claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-dup"]' 99 idle
approved_plan_from_dry "$FIX/plans/dup-one.json"
write_hc_term t2 /gone claude sp11111111111111111111111111111111 tb22222222 '["claude","--resume","sess-dup"]' 101 idle
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID PPID ARGS' '4100099 claude --resume sess-dup' '4100101 claude --resume sess-dup' \
  >"$FIX/fixtures/docker-top.txt"
map_pid 4100101 101
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/dup-one.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '[.cannot_come_back[] | select(.kind == "hc terminal" and .id == "sess-dup")] | length == 2' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: hc terminal id=sess-dup' \
  && ok "two items with one id and one approved item stops with 13" \
  || bad "two same ids rc=$rc plan=$plan out=$out"

echo "== approved plan: the plan is the ack passed to deploy and the general ack is ignored =="
init_fixtures
write_record_deploy
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'h' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/check-ack.json"
cat >"$FIX/check-approved-deploy.sh" <<EOS
#!/usr/bin/env bash
printf 'APPROVED=%s ACK=%s\n' "\${DEVSERVER_APPROVED_PLAN:-}" "\${DEVSERVER_ACK_UNREVIVABLE:-}" >>"$FIX/deploy.record"
[ -n "\${DEVSERVER_APPROVED_PLAN:-}" ] && [ -e "\${DEVSERVER_APPROVED_PLAN}" ] || exit 99
[ -z "\${DEVSERVER_ACK_UNREVIVABLE:-}" ] || exit 98
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
exit 0
EOS
chmod +x "$FIX/check-approved-deploy.sh"
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/check-approved-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/check-ack.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && grep -q '^APPROVED=/.*/plan.json ACK=$' "$FIX/deploy.record" \
  && ok "approved plan is passed to deploy and the general ack is ignored" \
  || bad "approved deploy env rc=$rc record=$(cat "$FIX/deploy.record" 2>/dev/null) out=$out"

echo "== approved plan: deploy.sh refused-approved-plan result 52 maps to 13 without runtime limits =="
init_fixtures
write_record_deploy
approved_plan_from_dry "$FIX/plans/for-52.json"
cat >"$FIX/deploy-52.sh" <<EOS
#!/usr/bin/env bash
echo "DEPLOY52" >>"$FIX/deploy.record"
echo "deploy: stop: hc terminal id=ghost: bare agent process (not under hc or kepler-server); not in the approved plan"
exit 52
EOS
chmod +x "$FIX/deploy-52.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-52.sh" \
  run_upgrade --approved-plan "$FIX/plans/for-52.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 13 ] && [ -s "$FIX/deploy.record" ] \
  && echo "$out" | grep -q 'deploy: stop: hc terminal id=ghost' \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] \
  && ! grep -Eq '^update( |$)' "$FIX/fixtures/docker.log" \
  && ok "deploy.sh refused-approved-plan 52 reaches upgrade-instance as 13 without runtime limits" \
  || bad "deploy 52 rc=$rc out=$out"

echo "== approved plan: approved unrevivable items continue through the guard in real deploy.sh without the general ack =="
init_fixtures
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{ hc_top_header; hc_chain_launch_top_row 4100100 4100001 501; } >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
approved_plan_from_dry "$FIX/plans/real-guard.json"
write_real_deploy_files
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/real-guard.json")" || rc=$?
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -q 'deploy rc=0' \
  && ! echo "$out" | grep -q 'refusing recreate' \
  && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && grep -q '^run -d --name dev-box' "$FIX/fixtures/docker.log" \
  && ok "approved unrevivable items continue through the guard in real deploy.sh without the general ack" \
  || bad "real deploy approved rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== approved plan: deploy.sh refused approved plan result reaches callers as 13, not 20, with no runtime limits =="
init_fixtures
approved_plan_from_dry "$FIX/plans/real-guard-52.json"
touch "$FIX/fixtures/handoff_appears_during_build"
write_real_deploy_files
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/real-guard-52.json")" || rc=$?
[ "$(postbuild_stop_clean "$rc" "$out" 13 && echo yes)" = yes ] \
  && echo "$out" | grep -q 'deploy: stop: file id=/tmp/handoff-late.md' \
  && echo "$out" | grep -q 'plan: {' \
  && ok "deploy.sh refused approved plan reaches callers as 13, not 20, without runtime limits or recreate" \
  || bad "real deploy refused rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== SNAPSHOT_ONLY=1 unreadable sources leave no trusted snapshot files =="
for case in hc_down hc_ls hc_get top kepler_body kepler_port kepler_process; do
  init_fixtures
  if [ "$case" = hc_get ]; then
    write_hc_live_fixture t1 t2
    write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-t1"]' 99 idle
  else
    write_hc_live_fixture t2
  fi
  write_hc_term t2 /config/wt claude sp11111111111111111111111111111111 tb22222222 '["claude","--resume","sess-t2"]' 101 idle
  touch "$FIX/fixtures/kepler-running"
  printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42}}]' \
    >"$FIX/fixtures/kepler-sessions.json"
  { hc_top_header; hc_descendant_top_row 4100042 4100001 grok chat; } >"$FIX/fixtures/docker-top.txt"
  map_pid 4100042 42
  case "$case" in
    hc_down) touch "$FIX/fixtures/hc/core_down" ;;
    hc_ls) touch "$FIX/fixtures/hc/ls_fails" ;;
    hc_get) printf 't1' >"$FIX/fixtures/hc/get_fail" ;;
    top) touch "$FIX/fixtures/docker_top_fails" ;;
    kepler_body) printf '%s' '{"error":"not a list"}' >"$FIX/fixtures/kepler-sessions.json" ;;
    kepler_port) touch "$FIX/fixtures/kepler-port-check-fails" ;;
    kepler_process) touch "$FIX/fixtures/kepler-process-check-fails" ;;
  esac
  write_record_deploy
  bk="$FIX/bk/dev-box-preupgrade-teststamp"
  mkdir -p "$bk"
  printf '{"container":"dev-box","agents":[]}\n' >"$bk/agents.json"
  printf 'id,adapter,state,label\n' >"$bk/live-sessions.csv"
  rc=0
  out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
    run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
  [ "$rc" -eq 12 ] && [ ! -s "$FIX/fixtures/sleep.log" ] && [ ! -s "$FIX/deploy.record" ] \
    && [ ! -e "$bk/agents.json" ] && [ ! -e "$bk/live-sessions.csv" ] \
    && case "$(plan_line_of "$out")" in 'plan: {'*) true ;; *) false ;; esac \
    && guard_refuses_snapshot_dir "$bk" \
    && ok "SNAPSHOT_ONLY=1 $case: exit 12, no trusted snapshot files, guard refuses" \
    || bad "SNAPSHOT_ONLY=1 $case rc=$rc files=$(ls "$bk" 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -5)"
done

echo "== SNAPSHOT_ONLY=1 complete busy snapshot keeps both trusted files =="
init_fixtures
hc_set_status t1 working
write_record_deploy
rc=0
out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$rc" -eq 12 ] && [ -f "$bk/agents.json" ] && [ -f "$bk/live-sessions.csv" ] \
  && jq -e '.busy == true and (.unknown | length) == 0' <<<"$(plan_json_of "$out")" >/dev/null \
  && ok "complete busy SNAPSHOT_ONLY keeps agents.json and live-sessions.csv" \
  || bad "complete busy SNAPSHOT_ONLY rc=$rc files=$(ls "$bk" 2>/dev/null | tr '\n' ' ') out=$out"

echo "== failed hc get keeps that terminal's top agent only under unknown =="
init_fixtures
write_hc_live_fixture t1 t2
write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-t1"]' 99 idle
write_hc_term t2 /config/wt claude sp11111111111111111111111111111111 tb22222222 '["claude","--resume","sess-t2"]' 101 idle
printf 't2' >"$FIX/fixtures/hc/get_fail"
printf '%s\n' 'PID PPID ARGS' '4100099 4100001 claude --resume sess-t1' '4100101 4100001 claude --resume sess-t2' \
  >"$FIX/fixtures/docker-top.txt"
map_pid 4100099 99; map_pid 4100101 101
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] \
  && jq -e '
    (.unknown | any(.part == "hc" and .cause == "hc get t2 failed"))
    and (.unknown | any(.part == "agent process" and .kind == "agent process"
      and .cause == "hc get t2 failed" and .id == "sess-t2" and .agent == "claude"
      and .folder == "/config/wt"))
    and (.stops | any(.kind == "hc terminal" and .id == "sess-t1"))
    and (.comes_back | any(.kind == "hc terminal" and .id == "sess-t1"))
    and ((.stops + .comes_back + .cannot_come_back) | map(select(.id == "sess-t2")) | length) == 0
    and (.cannot_come_back | all(.kind != "agent process"))
  ' <<<"$plan" >/dev/null \
  && ok "failed hc get: the top-only agent is only under unknown with the cause" \
  || bad "failed hc get rc=$rc plan=$plan out=$out"

echo "== hc core down keeps a top-only hc agent only under unknown =="
init_fixtures
touch "$FIX/fixtures/hc/core_down"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] \
  && jq -e '
    (.unknown | any(.part == "hc" and .cause == "hc core down"))
    and (.unknown | any(.part == "agent process" and .kind == "agent process"
      and .cause == "hc core down" and .id == "sess-abc-1" and .agent == "claude"
      and .folder == "/config/wt"))
    and ((.stops + .comes_back + .cannot_come_back) | map(select(.id == "sess-abc-1")) | length) == 0
  ' <<<"$plan" >/dev/null \
  && ok "hc core down: top-only hc agent only under unknown with the cause" \
  || bad "hc core down rc=$rc plan=$plan out=$out"

echo "== unresponsive kepler-server keeps its top agent only under unknown =="
init_fixtures
write_hc_live_fixture
printf '%s' '{"error":"not a list"}' >"$FIX/fixtures/kepler-sessions.json"
touch "$FIX/fixtures/kepler-running"
printf '%s\n' 'PID PPID ARGS' '4100042 4100001 grok --resume sess-k1' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 12 ] \
  && jq -e '
    (.unknown | any(.part == "kepler" and .cause == "kepler-server: did not answer with a session list"))
    and (.unknown | any(.part == "agent process" and .kind == "agent process"
      and .cause == "kepler-server: did not answer with a session list"
      and .id == "sess-k1" and .agent == "grok" and .folder == "/config/wt"))
    and ((.stops + .comes_back + .cannot_come_back) | map(select(.id == "sess-k1")) | length) == 0
    and (.stops | length) == 0 and (.cannot_come_back | length) == 0
  ' <<<"$plan" >/dev/null \
  && ok "unresponsive kepler-server: its top agent only under unknown with the cause" \
  || bad "unresponsive kepler rc=$rc plan=$plan out=$out"

echo "== a real bare agent with both parts read stays under cannot_come_back =="
init_fixtures
write_hc_live_fixture
printf '%s\n' 'PID PPID ARGS' '4100050 4100001 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100050 50
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" run_upgrade --dry-run .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(plan_json_of "$out")"
[ "$rc" -eq 30 ] \
  && jq -e '
    (.unknown | length) == 0
    and (.cannot_come_back | any(.kind == "agent process" and .id == null and .approvable == false
      and .agent == "grok" and .folder == "/config/wt"))
  ' <<<"$plan" >/dev/null \
  && ok "real bare agent with both parts read stays under cannot_come_back" \
  || bad "bare agent rc=$rc plan=$plan out=$out"

echo "== Kepler label stays out of the plan line and in live-sessions.csv =="
init_fixtures
write_hc_live_fixture
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"PROMPT-WORDS first message","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
printf '%s\n' 'PID PPID ARGS' '4100042 4100001 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
write_record_deploy
rc=0
out="$(SNAPSHOT_ONLY=1 UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
plan_line="$(plan_line_of "$out")"
plan="$(plan_json_of "$out")"
[ "$rc" -eq 0 ] && [ -f "$bk/live-sessions.csv" ] \
  && jq -e '(.stops | any(.kind == "Kepler session" and .id == "sess-k1" and .agent == "grok" and .name == null))
    and (.comes_back | any(.kind == "Kepler session" and .id == "sess-k1" and .name == null))' <<<"$plan" >/dev/null \
  && ! printf '%s\n' "$plan_line" | grep -q 'PROMPT-WORDS' \
  && grep -q 'PROMPT-WORDS first message' "$bk/live-sessions.csv" \
  && ok "Kepler label is not in the plan line and stays in live-sessions.csv" \
  || bad "kepler label rc=$rc plan_line=$plan_line csv=$(cat "$bk/live-sessions.csv" 2>/dev/null) out=$out"

echo "== approved-plan comparison holds for a Kepler item with name null after a label change =="
init_fixtures
write_hc_live_fixture
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"first label","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
printf '%s\n' 'PID PPID ARGS' '4100042 4100001 grok chat' >"$FIX/fixtures/docker-top.txt"
map_pid 4100042 42
write_record_deploy
cat >"$FIX/fake-revive-kepler.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 1/1"
EOS
chmod +x "$FIX/fake-revive-kepler.sh"
approved_plan_from_dry "$FIX/plans/kepler-null.json"
jq -e '.stops | any(.kind == "Kepler session" and .id == "sess-k1" and .name == null)' \
  "$FIX/plans/kepler-null.json" >/dev/null \
  || bad "approved Kepler plan missing name null"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"another message text","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-kepler.sh" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/kepler-null.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$rc" -eq 0 ] && [ -s "$FIX/deploy.record" ] \
  && jq -e '.stops | any(.kind == "Kepler session" and .id == "sess-k1" and .name == null)' <<<"$plan" >/dev/null \
  && ! printf '%s\n' "$out" | grep -q 'another message text' \
  && ok "approved-plan comparison holds for a Kepler item with name null after a label change" \
  || bad "approved kepler label rc=$rc plan=$plan out=$out"

echo "== approved-plan kepler failure after the busy check exits 13 and leaves no trusted files =="
init_fixtures
write_record_deploy
write_hc_live_fixture t1
write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 '["claude","--resume","sess-abc-1"]' 99 idle
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
{
  hc_top_header
  hc_descendant_top_row 4100099 4100001 claude --resume sess-abc-1
  hc_descendant_top_row 4100042 4100001 grok --resume sess-k1
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100099 99; map_pid 4100042 42
approved_plan_from_dry "$FIX/plans/kepler-after-busy.json"
jq -e '.unknown | length == 0' "$FIX/plans/kepler-after-busy.json" >/dev/null
touch "$FIX/fixtures/kepler-answer-once"
bk="$FIX/bk/dev-box-preupgrade-teststamp"
mkdir -p "$bk"
printf '{"container":"dev-box","agents":[]}\n' >"$bk/agents.json"
printf 'id,adapter,state,label\n' >"$bk/live-sessions.csv"
rc=0
out="$(run_upgrade --approved-plan "$FIX/plans/kepler-after-busy.json" .env.fake dev-box dev 2>&1)" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(prebuild_13_clean "$rc" "$out" && echo yes)" = yes ] \
  && jq -e '.unknown | any(.part == "kepler" and .cause == "kepler-server: did not answer with a session list")' <<<"$plan" >/dev/null \
  && jq -e '.unknown | any(.part == "agent process" and .kind == "agent process"
       and .cause == "kepler-server: did not answer with a session list"
       and .id == "sess-k1" and .agent == "grok")' <<<"$plan" >/dev/null \
  && [ ! -e "$bk/agents.json" ] && [ ! -e "$bk/live-sessions.csv" ] \
  && echo "$out" | grep -q 'stop: unknown agent process' \
  && guard_refuses_snapshot_dir "$bk" \
  && ok "approved-plan kepler after busy check: 13, unknown cause, no trusted files, guard refuses" \
  || bad "approved kepler after busy rc=$rc files=$(ls "$bk" 2>/dev/null | tr '\n' ' ') plan=$plan out=$out"

echo "== during the build an item moved to cannot come back stops with 13 after the build =="
init_fixtures
touch "$FIX/fixtures/missing_cwd"
approved_plan_from_dry "$FIX/plans/moved-during-build.json"
write_real_deploy_files
touch "$FIX/fixtures/moved_to_cannot_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/moved-during-build.json")" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(postbuild_stop_clean "$rc" "$out" 13 && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-abc-1"
      and ((.reasons | join(" ")) | contains("cwd missing")))' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: hc terminal id=sess-abc-1' \
  && echo "$out" | grep -q 'cwd missing' \
  && ok "during the build an item moved to cannot come back stops with 13 after the build" \
  || bad "moved during build rc=$rc plan=$plan out=$(echo "$out" | tail -12)"

echo "== during the build an agent starts a turn exits 10 with the container untouched =="
init_fixtures
approved_plan_from_dry "$FIX/plans/busy-during-build.json"
write_real_deploy_files
touch "$FIX/fixtures/agent_starts_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/busy-during-build.json")" || rc=$?
plan_lines="$(printf '%s\n' "$out" | grep -c '^plan: ' || true)"
[ "$rc" -eq 10 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] && [ ! -e "$FIX/vol/.dev-server" ] \
  && echo "$out" | grep -q 'busy: hc terminal t1: working' \
  && echo "$out" | grep -q 'busy, nothing changed' \
  && [ "$plan_lines" -eq 1 ] \
  && ok "during the build an agent starts a turn exits 10 with the container untouched" \
  || bad "busy during build rc=$rc plan_lines=$plan_lines log=$(grep -E '^(build|rm|update|run) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -10)"

echo "== during the build a session ended and a new one comes back; revive and N/N use the new snapshot =="
init_fixtures
approved_plan_from_dry "$FIX/plans/swap-during-build.json"
write_real_deploy_files
touch "$FIX/fixtures/session_swap_during_build" "$FIX/fixtures/clear_hc_on_recreate"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/swap-during-build.json")" || rc=$?
plan="$(real_plan_of "$out")"
bk="$FIX/bk/dev-box-preupgrade-teststamp"
runs="$(grep '^run ' "$FIX/fixtures/hc/calls.log" || true)"
[ "$rc" -eq 0 ] && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && jq -e '(.stops | any(.kind == "hc terminal" and .id == "sess-new"))
    and ([.stops[] | select(.id == "sess-abc-1")] | length == 0)' <<<"$plan" >/dev/null \
  && grep -q -- '-- grok --resume sess-new$' <<<"$runs" \
  && grep -q 'sess-new' "$bk/agents.json" && ! grep -q 'sess-abc-1' "$bk/agents.json" \
  && grep -q 'sess-new' "$bk/deploy.log" && ! grep -q 'sess-abc-1' "$bk/deploy.log" \
  && ok "during the build session swap: revive and N/N use the new snapshot" \
  || bad "swap during build rc=$rc runs=$(tr '\n' '|' <<<"$runs") plan=$plan agents=$(cat "$bk/agents.json" 2>/dev/null | head -c 300) deploylog=$(tail -6 "$bk/deploy.log" 2>/dev/null | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== mismatch during the build together with a general ack still exits 13 =="
init_fixtures
approved_plan_from_dry "$FIX/plans/ack-during-build.json"
write_real_deploy_files
touch "$FIX/fixtures/handoff_appears_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(export DEVSERVER_ACK_UNREVIVABLE=dev-box; real_deploy_upgrade "$FIX/plans/ack-during-build.json")" || rc=$?
plan="$(real_plan_of "$out")"
[ "$(postbuild_stop_clean "$rc" "$out" 13 && echo yes)" = yes ] \
  && jq -e '.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-late.md")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: file id=/tmp/handoff-late.md' \
  && ok "mismatch during the build together with a general ack still exits 13" \
  || bad "ack during build rc=$rc plan=$plan out=$(echo "$out" | tail -10)"

echo "== failed copy of an approved handoff exits 11 with path and error after the build =="
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'h' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/copy-fail.json"
write_real_deploy_files
touch "$FIX/fixtures/docker_cp_fails"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/copy-fail.json")" || rc=$?
build_ln="$(grep -n '^build ' "$FIX/fixtures/docker.log" | head -1 | cut -d: -f1)"
cp_ln="$(grep -n '^cp dev-box:/tmp/handoff-1\.md ' "$FIX/fixtures/docker.log" | head -1 | cut -d: -f1)"
[ "$rc" -eq 11 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && [ -n "$build_ln" ] && [ -n "$cp_ln" ] && [ "$build_ln" -lt "$cp_ln" ] \
  && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] \
  && echo "$out" | grep -q '/tmp/handoff-1.md' \
  && echo "$out" | grep -q 'failed to copy' \
  && echo "$out" | grep -q 'docker cp failed' \
  && [ ! -e "$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md" ] \
  && ok "failed copy of an approved handoff exits 11 with path and error after the build" \
  || bad "copy failure rc=$rc build=$build_ln cp=$cp_ln log=$(grep -E '^(build|rm|update|cp) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== a handoff file gone by copy time fails with 11 and names the path =="
init_fixtures
mkdir -p "$FIX/fixtures/tmp"
rc=0
out="$(UPGRADE_NO_SUDO=1 UPGRADE_DEV_UID=2100 UPGRADE_DEV_GID=2101 PATH="$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "$1/scripts/lib/agent-upgrade.sh"
  upgrade_copy_tmp_files dev-box dev "$2" teststamp "{\"agents\":[]}" "/tmp/handoff-gone.md"
' _ "$DIR" "$FIX/vol" 2>&1)" || rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'failed to copy /tmp/handoff-gone.md' \
  && ok "a handoff file gone by copy time fails and names the path" \
  || bad "gone handoff rc=$rc out=$out"

echo "== part unreadable in the second snapshot exits 13 with unknown and leaves no trusted files =="
init_fixtures
approved_plan_from_dry "$FIX/plans/unreadable-second.json"
write_real_deploy_files
touch "$FIX/fixtures/unreadable_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/unreadable-second.json")" || rc=$?
plan="$(real_plan_of "$out")"
bk="$FIX/bk/dev-box-preupgrade-teststamp"
[ "$(postbuild_stop_clean "$rc" "$out" 13 && echo yes)" = yes ] \
  && jq -e '.unknown | any(.part == "hc" and .cause == "hc get t1 failed")' <<<"$plan" >/dev/null \
  && echo "$out" | grep -q 'stop: unknown hc: hc get t1 failed' \
  && [ ! -e "$bk/agents.json" ] && [ ! -e "$bk/live-sessions.csv" ] \
  && guard_refuses_snapshot_dir "$bk" \
  && ok "part unreadable in the second snapshot exits 13 with unknown and leaves no trusted files" \
  || bad "unreadable second snapshot rc=$rc plan=$plan files=$(ls "$bk" 2>/dev/null | tr '\n' ' ') out=$(echo "$out" | tail -12)"

echo "== no plan can be built in the second snapshot exits 11 with no fresh plan line =="
init_fixtures
approved_plan_from_dry "$FIX/plans/unbuildable-second.json"
write_real_deploy_files
touch "$FIX/fixtures/inspect_fails_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/unbuildable-second.json")" || rc=$?
bk="$FIX/bk/dev-box-preupgrade-teststamp"
plan_lines="$(printf '%s\n' "$out" | grep -c '^plan: ' || true)"
[ "$rc" -eq 11 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] && [ ! -e "$FIX/vol/.dev-server" ] \
  && [ "$plan_lines" -eq 1 ] \
  && ! grep -q '^plan: ' "$bk/deploy.log" 2>/dev/null \
  && echo "$out" | grep -q 'snapshot failed: docker inspect failed' \
  && ok "no plan can be built in the second snapshot exits 11 with no fresh plan line" \
  || bad "unbuildable second snapshot rc=$rc plan_lines=$plan_lines out=$(echo "$out" | tail -12)"

echo "== other guard refusals after the second snapshot still exit 20 =="
init_fixtures
approved_plan_from_dry "$FIX/plans/guard-20.json"
write_real_deploy_files
touch "$FIX/fixtures/started_at_future_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/guard-20.json")" || rc=$?
[ "$rc" -eq 20 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && grep -q '^update --cpus 20 dev-box' "$FIX/fixtures/docker.log" \
  && [ -s "$FIX/fixtures/systemctl.log" ] \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && grep -q 'refusing recreate without a fresh upgrade snapshot' "$FIX/bk/dev-box-preupgrade-teststamp/deploy.log" \
  && ok "other guard refusals after the second snapshot still exit 20" \
  || bad "guard refusal 20 rc=$rc log=$(grep -E '^(build|rm|update|run) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== volume-name VOLUME_PATH copies the handoff and backs up app.db at the inspected host path =="
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/reset_sqlite_log_on_build"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/volname.json"
write_real_deploy_files
cat >"$FIX/real-deploy-volname.env" <<EOS
CONTAINER_NAME=dev-box
DEVSERVER_USER=dev
DEVSERVER_IMAGE=dev-server:dev
DEVSERVER_PORT=2222
VOLUME_PATH=example-vol
EOS
mkdir -p "$FIX/vol/.kepler-server/data"
rm -rf "$FIX/cwd-volname" && mkdir -p "$FIX/cwd-volname"
touch "$FIX/vol/.kepler-server/data/app.db"
: >"$FIX/fixtures/sqlite.log"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/volname.json" "$FIX/real-deploy-volname.env" "$FIX/cwd-volname")" || rc=$?
hf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
backups="$(grep -cF "sqlite3 -readonly $FIX/vol/.kepler-server/data/app.db .backup $FIX/bk/dev-box-preupgrade-teststamp/app.db" "$FIX/fixtures/sqlite.log" || true)"
[ "$rc" -eq 0 ] \
  && [ -f "$hf" ] && [ "$(cat "$hf")" = handoff-body ] \
  && [ ! -e "$FIX/cwd-volname/example-vol" ] && [ ! -e "$DIR/example-vol" ] \
  && [ "$backups" -eq 1 ] \
  && grep -qF "cp dev-box:/tmp/handoff-1.md $hf" "$FIX/fixtures/docker.log" \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && grep -q '^run -d --name dev-box ' "$FIX/fixtures/docker.log" \
  && ok "volume-name VOLUME_PATH copies to the inspected host path, creates nothing relative, backs up app.db after build" \
  || bad "volume-name rc=$rc hf=$([ -f "$hf" ] && cat "$hf" || echo missing) rel=$(ls -A "$FIX/cwd-volname" 2>/dev/null | tr '\n' '|') repo_rel=$([ -e "$DIR/example-vol" ] && echo yes || echo no) backups=$backups sqlite=$(tr '\n' '|' <"$FIX/fixtures/sqlite.log") log=$(grep -E '^(build|cp|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== empty mount path in the second snapshot exits 11 with container untouched =="
init_fixtures
approved_plan_from_dry "$FIX/plans/vol-empty.json"
write_real_deploy_files
touch "$FIX/fixtures/empty_volume_path"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/vol-empty.json")" || rc=$?
[ "$rc" -eq 11 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] && [ ! -e "$FIX/vol/.dev-server" ] \
  && [ "$(printf '%s\n' "$out" | grep -c '^plan: ' || true)" -eq 1 ] \
  && echo "$out" | grep -q 'snapshot failed: docker inspect failed' \
  && ok "empty mount path in the second snapshot exits 11 with no runtime limits or recreate" \
  || bad "empty mount rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== unreadable mount path in the second snapshot exits 11 with container untouched =="
init_fixtures
approved_plan_from_dry "$FIX/plans/vol-unreadable.json"
write_real_deploy_files
touch "$FIX/fixtures/mount_inspect_fails_during_build"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/vol-unreadable.json")" || rc=$?
[ "$rc" -eq 11 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && ! grep -Eq '^(update|rm)|^run -d ' "$FIX/fixtures/docker.log" \
  && [ ! -s "$FIX/fixtures/systemctl.log" ] && [ ! -e "$FIX/vol/.dev-server" ] \
  && [ "$(printf '%s\n' "$out" | grep -c '^plan: ' || true)" -eq 1 ] \
  && echo "$out" | grep -q 'snapshot failed: docker inspect failed' \
  && ok "unreadable mount path in the second snapshot exits 11 with no runtime limits or recreate" \
  || bad "unreadable mount rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== absolute VOLUME_PATH still copies the handoff and backs up app.db after the build =="
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs" "$FIX/fixtures/reset_sqlite_log_on_build"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/abs-vol.json"
write_real_deploy_files
mkdir -p "$FIX/vol/.kepler-server/data"
touch "$FIX/vol/.kepler-server/data/app.db"
: >"$FIX/fixtures/sqlite.log"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/abs-vol.json")" || rc=$?
hf="$FIX/vol/.dev-server/preupgrade-teststamp/tmp/handoff-1.md"
backups="$(grep -cF "sqlite3 -readonly $FIX/vol/.kepler-server/data/app.db .backup $FIX/bk/dev-box-preupgrade-teststamp/app.db" "$FIX/fixtures/sqlite.log" || true)"
[ "$rc" -eq 0 ] && [ -f "$hf" ] && [ "$(cat "$hf")" = handoff-body ] \
  && [ "$backups" -eq 1 ] \
  && grep -qF "cp dev-box:/tmp/handoff-1.md $hf" "$FIX/fixtures/docker.log" \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && ok "absolute VOLUME_PATH still copies the handoff and backs up app.db after the build" \
  || bad "abs vol rc=$rc hf=$([ -f "$hf" ] && cat "$hf" || echo missing) backups=$backups log=$(grep -E '^(build|cp|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -12)"

echo "== upgrade hold is renewed after a slow build, before the old container is removed =="
init_fixtures
mkdir -p "$FIX/plans"
approved_plan_from_dry "$FIX/plans/hold-renew-during-deploy.json"
write_real_deploy_files
touch "$FIX/fixtures/expire_upgrade_hold_during_build"
: >"$FIX/fixtures/docker.log"
rm -f "$FIX/fixtures/hold-at-remove"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/hold-renew-during-deploy.json")" || rc=$?
hold_at_remove="$(cat "$FIX/fixtures/hold-at-remove" 2>/dev/null || true)"
read -r rem_expiry rem_owner rem_now <<<"$hold_at_remove"
[ "$rc" -eq 0 ] && grep -q '^build ' "$FIX/fixtures/docker.log" \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && [ "$hold_at_remove" != missing ] && [ -n "$rem_expiry" ] \
  && [[ "$rem_owner" =~ ^[A-Za-z0-9._-]+$ ]] \
  && [ "$rem_expiry" -gt "$rem_now" ] && [ "$rem_expiry" -le $((rem_now + 1800)) ] \
  && [ ! -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] \
  && ok "upgrade hold is renewed after a slow build, before the old container is removed" \
  || bad "slow build hold rc=$rc at_remove=[$hold_at_remove] now=$(date +%s) hold_left=$([ -e "$FIX/vol/.dev-server/hc-upgrade-hold" ] && echo yes || echo no) out=$(printf '%s\n' "$out" | tail -6 | tr '\n' '|')"

mkdir -p "$FIX/plans"
echo "== only approved losses (hc terminal and Kepler session) exits 0 and lists each =="
init_fixtures
write_hc_live_fixture t1
write_hc_term t1 /config/wt claude sp11111111111111111111111111111111 tb11111111 \
  '["claude","--resume","sess-loss","--newopt","x"]' 99 idle
jq '. + {created_ms: 55}' "$FIX/fixtures/hc/get/t1.json" >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
touch "$FIX/fixtures/kepler-running" "$FIX/fixtures/missing_cwd"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/gone"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/only-losses.json"
cat >"$FIX/deploy-clear-kepler.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '[]' >"$FIX/fixtures/kepler-sessions.json"
rm -rf "$FIX/proc"
EOS
chmod +x "$FIX/deploy-clear-kepler.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-clear-kepler.sh" \
  run_upgrade --approved-plan "$FIX/plans/only-losses.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && [ "$(printf '%s\n' "$out" | grep -c '^approved losses:')" -eq 1 ] \
  && echo "$out" | grep -q '^approved losses:.*hc terminal id=sess-loss agent=claude name=claude folder=/config/wt' \
  && echo "$out" | grep -q '^approved losses:.*Kepler session id=sess-k1 agent=grok' \
  && echo "$out" | grep -q '^approved losses:.*folder=/gone' \
  && echo "$out" | grep -q 'revived 0/0' \
  && ok "only approved losses from hc and Kepler exit 0 and appear on the approved losses line" \
  || bad "only approved losses rc=$rc out=$out"

echo "== approved Kepler loss with a test revive script count still lists the loss =="
init_fixtures
touch "$FIX/fixtures/kepler-running" "$FIX/fixtures/missing_cwd"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/gone"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/kepler-fake-only.json"
cat >"$FIX/fake-revive-01.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 0/1"
EOS
chmod +x "$FIX/fake-revive-01.sh"
write_record_deploy
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-01.sh" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/kepler-fake-only.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q '^approved losses:.*Kepler session id=sess-k1 agent=grok' \
  && ok "an approved Kepler loss with a test revive script count exits 0 and is listed" \
  || bad "kepler fake only rc=$rc out=$out"

echo "== a test revive script shortfall with an expected Kepler session cannot hide a real loss =="
init_fixtures
touch "$FIX/fixtures/kepler-running" "$FIX/fixtures/missing_cwd"
printf '%s' '[{"id":"k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/gone"}},{"id":"k2","adapterId":"grok","state":"idle","label":"k","process":{"pid":43,"cwd":"/config/wt"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/kepler-fake-short.json"
cat >"$FIX/fake-revive-12.sh" <<'EOS'
#!/usr/bin/env bash
echo "revived 1/2"
EOS
chmod +x "$FIX/fake-revive-12.sh"
write_record_deploy
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-12.sh" UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/kepler-fake-short.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && echo "$out" | grep -q '^approved losses:.*Kepler session id=k1 ' \
  && ok "a Kepler count shortfall with an expected session still exits 40" \
  || bad "kepler fake short rc=$rc out=$out"

echo "== only approved losses through the real deploy second snapshot exit 0 =="
init_fixtures
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{ hc_top_header; hc_chain_launch_top_row 4100100 4100001 501; } >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
approved_plan_from_dry "$FIX/plans/real-loss.json"
write_real_deploy_files
touch "$FIX/fixtures/clear_hc_on_recreate"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/real-loss.json")" || rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'deploy rc=0' \
  && echo "$out" | grep -q '^approved losses:.*chain stage id=t1@77 agent=.* name=chain-501-babysit-pr folder=/config/wt' \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && ok "only approved losses through the real deploy second snapshot exit 0 and list the loss" \
  || bad "real deploy loss rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -14)"

echo "== a chain stage approved loss excludes its folded descendant from the expected set =="
init_fixtures
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --resume sess-child
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
approved_plan_from_dry "$FIX/plans/chain-descendant.json"
jq -e '.cannot_come_back | length == 1 and any(.kind == "chain stage" and .id == "t1@77")' \
  "$FIX/plans/chain-descendant.json" >/dev/null
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/chain-descendant.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -q '^approved losses:.*chain stage id=t1@77 agent=.* name=chain-501-babysit-pr folder=/config/wt' \
  && ! printf '%s\n' "$out" | grep -q 'MISSING:' \
  && ok "an approved chain stage loss excludes its folded descendant from the expected set" \
  || bad "chain descendant rc=$rc out=$out"

echo "== an approved loss plus a real missing session exits 40 with both reported =="
init_fixtures
write_hc_live_fixture t1 t2
hc_chain_stage_get_body t2 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t2.json"
{ hc_top_header; hc_chain_launch_top_row 4100100 4100001 501; } >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100
approved_plan_from_dry "$FIX/plans/loss-plus-missing.json"
touch "$FIX/fixtures/hc/block_run"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/loss-plus-missing.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] \
  && echo "$out" | grep -q '^approved losses:.*chain stage id=t2@77 agent=.* name=chain-501-babysit-pr folder=/config/wt' \
  && echo "$out" | grep -q 'MISSING: address=t1 ' \
  && ok "an approved loss plus a real missing session exits 40 and lists both" \
  || bad "approved loss plus real rc=$rc out=$out"

echo "== approved as loss but comes back in the final snapshot and missing exits 40 as missing =="
init_fixtures
touch "$FIX/fixtures/missing_cwd"
jq '.cwd = "/gone" | .foreground.cwd = "/gone"' "$FIX/fixtures/hc/get/t1.json" \
  >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
approved_plan_from_dry "$FIX/plans/was-loss.json"
jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-abc-1")' \
  "$FIX/plans/was-loss.json" >/dev/null
rm -f "$FIX/fixtures/missing_cwd"
jq '.cwd = "/config/wt" | .foreground.cwd = "/config/wt"' "$FIX/fixtures/hc/get/t1.json" \
  >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
touch "$FIX/fixtures/hc/block_run"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/was-loss.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && echo "$out" | grep -q 'MISSING: address=t1 ' \
  && ok "an item approved as a loss but under comes back in the final snapshot is reported missing, not approved" \
  || bad "was loss rc=$rc out=$out"

echo "== without an approved plan an acknowledged item not back keeps today's count and exit =="
init_fixtures
jq -n --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
  '{address:"p1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    state:"finished",
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","-p","hi"],pid:99}}' \
  >"$FIX/fixtures/hc/get/p1.json"
jq -n '{terminals:[{address:"p1"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '4100099 claude -p hi' >"$FIX/fixtures/docker-top.txt"
write_record_deploy
rc=0
out="$(DEVSERVER_ACK_UNREVIVABLE=dev-box UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && echo "$out" | grep -q 'MISSING: address=p1 ' \
  && ok "without an approved plan an acknowledged item not back exits 40 as before" \
  || bad "no flag acked rc=$rc out=$out"

echo "== an approved print job loss prints its item and no prompt =="
init_fixtures
mkdir -p "$FIX/plans"
p1_body="$(jq -nc --arg sp sp11111111111111111111111111111111 --arg tb tb11111111 \
  '{address:"p1",cwd:"/config/wt",name:"claude",labels:{"herdr.space":$sp,"herdr.tab":$tb},
    created_ms:42,
    foreground:{name:"claude",cwd:"/config/wt",argv:["claude","-p","PROMPT-SECRET"],pid:99}}')"
p1_snap="$(snap_build p1 "$p1_body")"
printf '%s' "$p1_snap" >"$FIX/print-snap.json"
printf '%s' "$p1_snap" | UPGRADE_NO_SUDO=1 PATH="$BIN:$PATH" bash -c '
  # shellcheck disable=SC1091
  . "'"$DIR"'/scripts/lib/agent-upgrade.sh"
  upgrade_report_unrevivable dev-box dev teststamp "$1"
' _ "$p1_snap" >"$FIX/print-issues.json"
: >"$FIX/print-unknown.tsv"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/print-top.txt"
UPGRADE_HC_GETS_FILE= UPGRADE_KEPLER_FILE= UPGRADE_DOCKER_TOP_FILE="$FIX/print-top.txt" \
  python3 "$DIR/scripts/lib/upgrade_plan.py" build dev-box "$FIX/print-snap.json" \
  "$FIX/print-issues.json" "$FIX/print-unknown.tsv" "$FIX/print-busy.txt" \
  >"$FIX/plans/print-loss.json"
jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "p1@42"
    and ((.reasons | join(" ")) | contains("print job")))' \
  "$FIX/plans/print-loss.json" >/dev/null
printf '{}' >"$FIX/print-live.json"
rc=0
UPGRADE_LIVE_GETS_FILE="$FIX/print-live.json" \
UPGRADE_APPROVED_PLAN_FILE="$FIX/plans/print-loss.json" \
UPGRADE_FINAL_PLAN_FILE="$FIX/plans/print-loss.json" \
  python3 "$DIR/scripts/lib/upgrade_revive.py" verify-final <"$FIX/print-snap.json" \
  >"$FIX/print-final.json" || rc=$?
[ "$rc" -eq 0 ] && ! grep -q 'PROMPT-SECRET' "$FIX/plans/print-loss.json" \
  && jq -e '.approved_losses_line
    | contains("hc terminal id=p1@42 agent=claude name=claude folder=/config/wt")
    and (contains("PROMPT-SECRET") | not)' "$FIX/print-final.json" >/dev/null \
  && ok "an approved print job loss prints its item and no prompt" \
  || bad "print loss final=$(cat "$FIX/print-final.json" 2>/dev/null) plan=$(cat "$FIX/plans/print-loss.json" 2>/dev/null)"

echo "== a copied handoff file approved as a loss is not listed as a loss =="
init_fixtures
touch "$FIX/fixtures/enable_tmp_handoffs"
mkdir -p "$FIX/fixtures/tmp"; printf 'handoff-body' >"$FIX/fixtures/tmp/handoff-1.md"
approved_plan_from_dry "$FIX/plans/handoff-loss.json"
jq -e '.cannot_come_back | any(.kind == "file" and .id == "/tmp/handoff-1.md")' \
  "$FIX/plans/handoff-loss.json" >/dev/null
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/handoff-loss.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && ok "a copied handoff file approved as a loss is not listed as a loss" \
  || bad "handoff loss rc=$rc out=$out"

echo "== remaining expected items match live terminals first, so an approved loss takes no other terminal =="
init_fixtures
write_hc_live_fixture t1 t2
write_hc_term t1 /config/wt loss-t1 sp11111111111111111111111111111111 tb11111111 \
  '["claude","--resume","sess-dup","--add-dir","/tmp/note"]' 99 idle
write_hc_term t2 /config/wt live-t2 sp11111111111111111111111111111111 tb11111111 \
  '["claude","--resume","sess-dup"]' 101 idle
jq -n '{terminals:[{address:"t1"},{address:"t2"}]}' >"$FIX/fixtures/hc/ls.json"
printf '%s\n' 'PID ARGS' '1 /sbin/init' >"$FIX/fixtures/docker-top.txt"
approved_plan_from_dry "$FIX/plans/dup-loss.json"
jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-dup" and .name == "loss-t1")' \
  "$FIX/plans/dup-loss.json" >/dev/null
printf '/tmp/note' >"$FIX/fixtures/hc/run_exits_in"
write_record_deploy
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/record-deploy.sh" \
  run_upgrade --approved-plan "$FIX/plans/dup-loss.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -q '^approved losses:.*hc terminal id=sess-dup agent=claude name=loss-t1 folder=/config/wt' \
  && ! printf '%s\n' "$out" | grep -q 'MISSING:' \
  && ok "the remaining expected item matches its live terminal before the approved loss is considered" \
  || bad "loss steals terminal rc=$rc out=$out"

echo "== Kepler approved-loss verdict uses session ids, not only the two numbers =="
init_fixtures
touch "$FIX/fixtures/kepler-running" "$FIX/fixtures/missing_cwd"
printf '%s' '[{"id":"k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/gone"}},{"id":"k2","adapterId":"grok","state":"idle","label":"k","process":{"pid":43,"cwd":"/config/wt"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/kepler-ids.json"
cat >"$FIX/deploy-kepler-swap.sh" <<EOS
#!/usr/bin/env bash
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
printf '%s' '[{"id":"k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/gone"}},{"id":"k2","adapterId":"grok","state":"idle","label":"k","process":{"cwd":"/config/wt"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
rm -rf "$FIX/proc"
EOS
chmod +x "$FIX/deploy-kepler-swap.sh"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-kepler-swap.sh" \
  run_upgrade --approved-plan "$FIX/plans/kepler-ids.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && echo "$out" | grep -q 'revived 0/1' \
  && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && ok "Kepler approved-loss verdict uses session ids (approved k1 back, real k2 missing exits 40)" \
  || bad "Kepler ids rc=$rc out=$out"

echo "== approved babysit-pr stage with an agent folds it from the final snapshot after /proc is gone (real deploy) =="
init_fixtures
write_hc_live_fixture t1
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --resume sess-child
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
approved_plan_from_dry "$FIX/plans/real-chain-descendant.json"
jq -e '.cannot_come_back | length == 1 and any(.kind == "chain stage" and .id == "t1@77")' \
  "$FIX/plans/real-chain-descendant.json" >/dev/null
write_real_deploy_files
touch "$FIX/fixtures/clear_hc_on_recreate"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/real-chain-descendant.json")" || rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$FIX/proc" ] \
  && grep -q '^rm -f dev-box' "$FIX/fixtures/docker.log" \
  && echo "$out" | grep -q '^approved losses:.*chain stage id=t1@77 agent=.* name=chain-501-babysit-pr folder=/config/wt' \
  && ! printf '%s\n' "$out" | grep -q 'MISSING:' \
  && ok "an approved babysit-pr stage with an agent exits 0 after /proc is gone, lists the stage and prints no MISSING" \
  || bad "real chain descendant rc=$rc proc=$([ -e "$FIX/proc" ] && echo present || echo gone) log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -14)"

echo "== in the same setup a session outside the stage that does not come back still exits 40 as missing =="
init_fixtures
write_hc_live_fixture t1 t2
hc_chain_stage_get_body t1 /config/wt 501 babysit-pr 100 \
  | jq '.labels.title = "chain #501: babysit-pr" | .name = "chain-501-babysit-pr" | . + {created_ms: 77}' \
  >"$FIX/fixtures/hc/get/t1.json"
write_hc_term t2 /config/wt claude sp11111111111111111111111111111111 tb22222222 \
  '["claude","--resume","sess-outside"]' 102 idle
{
  hc_top_header
  hc_chain_launch_top_row 4100100 4100001 501
  hc_descendant_top_row 4100101 4100100 claude --resume sess-child
} >"$FIX/fixtures/docker-top.txt"
map_pid 4100100 100; map_pid 4100101 101
approved_plan_from_dry "$FIX/plans/real-chain-missing.json"
write_real_deploy_files
touch "$FIX/fixtures/clear_hc_on_recreate" "$FIX/fixtures/hc/block_run"
: >"$FIX/fixtures/docker.log"
rc=0
out="$(real_deploy_upgrade "$FIX/plans/real-chain-missing.json")" || rc=$?
[ "$rc" -eq 40 ] && [ ! -e "$FIX/proc" ] \
  && echo "$out" | grep -q '^approved losses:.*chain stage id=t1@77 agent=.* name=chain-501-babysit-pr folder=/config/wt' \
  && echo "$out" | grep -q 'MISSING: address=t2 ' \
  && ok "a session outside the approved stage that does not come back exits 40 and is listed as missing" \
  || bad "real chain missing rc=$rc log=$(grep -E '^(build|rm|run|update) ' "$FIX/fixtures/docker.log" | tr '\n' '|') out=$(echo "$out" | tail -14)"

echo "== an unusable final plan after recreate still runs hc and Kepler revive, then exits 40 with the cause =="
init_fixtures
write_hc_live_fixture t1
touch "$FIX/fixtures/kepler-running"
printf '%s' '[{"id":"sess-k1","adapterId":"grok","state":"idle","label":"k","process":{"pid":42,"cwd":"/config/wt"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/bad-final-plan.json"
cat >"$FIX/deploy-bad-final-plan.sh" <<EOS
#!/usr/bin/env bash
rm -rf "$FIX/proc"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
echo 'plan: {not-json'
EOS
chmod +x "$FIX/deploy-bad-final-plan.sh"
cat >"$FIX/fake-revive-called.sh" <<EOS
#!/usr/bin/env bash
printf 'called\n' >>"$FIX/fixtures/revive-called.log"
echo "revived 0/1"
EOS
chmod +x "$FIX/fake-revive-called.sh"
rm -f "$FIX/fixtures/revive-called.log"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-called.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-bad-final-plan.sh" \
  run_upgrade --approved-plan "$FIX/plans/bad-final-plan.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && [ -s "$FIX/fixtures/revive-called.log" ] \
  && grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && echo "$out" | grep -q 'final count failed' \
  && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && ok "a bad final plan still allows hc and Kepler revive, exits 40 with the cause and no approved losses line" \
  || bad "bad final plan rc=$rc revive=$([ -s "$FIX/fixtures/revive-called.log" ] && echo called || echo none) runs=$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true) out=$(echo "$out" | tail -14)"

echo "== an approved plan unreadable after recreate still revives, exits 40 and counts no approved loss =="
init_fixtures
touch "$FIX/fixtures/missing_cwd"
write_hc_live_fixture t1
jq '.cwd = "/gone" | .foreground.cwd = "/gone"' "$FIX/fixtures/hc/get/t1.json" \
  >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
approved_plan_from_dry "$FIX/plans/corrupt-approved-plan.json"
jq -e '.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-abc-1")' \
  "$FIX/plans/corrupt-approved-plan.json" >/dev/null
cat >"$FIX/deploy-corrupt-approved-plan.sh" <<EOS
#!/usr/bin/env bash
rm -rf "$FIX/proc"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
if [ -n "\${DEVSERVER_APPROVED_PLAN:-}" ]; then
  printf '{broken' >"\$DEVSERVER_APPROVED_PLAN"
fi
exit 0
EOS
chmod +x "$FIX/deploy-corrupt-approved-plan.sh"
touch "$FIX/fixtures/hc/block_run"
rc=0
out="$(UPGRADE_DEPLOY_CMD="$FIX/deploy-corrupt-approved-plan.sh" \
  run_upgrade --approved-plan "$FIX/plans/corrupt-approved-plan.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] && grep -q '^run ' "$FIX/fixtures/hc/calls.log" \
  && echo "$out" | grep -q 'final count failed' \
  && ! printf '%s\n' "$out" | grep -q '^approved losses:' \
  && echo "$out" | grep -q 'MISSING: address=t1 ' \
  && ok "an approved plan unreadable after recreate revives, exits 40 with the cause and counts no approved loss" \
  || bad "corrupt approved plan rc=$rc runs=$(grep -c '^run ' "$FIX/fixtures/hc/calls.log" || true) out=$(echo "$out" | tail -14)"

echo "== with an approved plan a missing Kepler session is printed with its id and no label or prompt =="
init_fixtures
touch "$FIX/fixtures/kepler-running" "$FIX/fixtures/missing_cwd"
write_hc_live_fixture t1
jq '.cwd = "/gone" | .foreground.cwd = "/gone"' "$FIX/fixtures/hc/get/t1.json" \
  >"$FIX/t.tmp" && mv "$FIX/t.tmp" "$FIX/fixtures/hc/get/t1.json"
printf '%s' '[{"id":"k-ok","adapterId":"grok","state":"idle","label":"ok-label","process":{"pid":42,"cwd":"/config/wt"}},{"id":"k-loss","adapterId":"grok","state":"idle","label":"LOSS-LABEL-SECRET","process":{"pid":43,"cwd":"/gone"}},{"id":"k-miss","adapterId":"grok","state":"idle","label":"MISS-LABEL-PROMPT-SECRET","process":{"pid":44,"cwd":"/config/wt"}}]' \
  >"$FIX/fixtures/kepler-sessions.json"
approved_plan_from_dry "$FIX/plans/kepler-missing-id.json"
jq -e '(.cannot_come_back | any(.kind == "Kepler session" and .id == "k-loss"))
  and (.cannot_come_back | any(.kind == "hc terminal" and .id == "sess-abc-1"))
  and ([.cannot_come_back[] | select(.id == "k-miss")] | length == 0)' \
  "$FIX/plans/kepler-missing-id.json" >/dev/null
cat >"$FIX/fake-revive-result.sh" <<'EOS'
#!/usr/bin/env bash
python3 -c 'import json, os
p=os.environ.get("UPGRADE_KEPLER_RESULT_FILE","")
if p:
    with open(p,"w",encoding="utf-8") as f:
        json.dump({"all_back":["k-ok"],"expected":["k-ok","k-miss"],
                   "missing":["k-miss"],"excluded":["k-loss"],
                   "excluded_back":[],"excluded_not_back":["k-loss"]}, f)
'
echo "revived 1/2"
EOS
chmod +x "$FIX/fake-revive-result.sh"
cat >"$FIX/deploy-kepler-same.sh" <<EOS
#!/usr/bin/env bash
rm -rf "$FIX/proc"
jq -n '{terminals:[]}' >"$FIX/fixtures/hc/ls.json"
EOS
chmod +x "$FIX/deploy-kepler-same.sh"
rc=0
out="$(UPGRADE_REVIVE_SESSIONS_SCRIPT="$FIX/fake-revive-result.sh" \
  UPGRADE_DEPLOY_CMD="$FIX/deploy-kepler-same.sh" \
  run_upgrade --approved-plan "$FIX/plans/kepler-missing-id.json" .env.fake dev-box dev 2>&1)" || rc=$?
[ "$rc" -eq 40 ] \
  && echo "$out" | grep -q '^MISSING: Kepler session id=k-miss' \
  && ! printf '%s\n' "$out" | grep -q 'MISSING:.*k-loss' \
  && ! printf '%s\n' "$out" | grep -q 'LOSS-LABEL-SECRET' \
  && ! printf '%s\n' "$out" | grep -q 'MISS-LABEL-PROMPT-SECRET' \
  && echo "$out" | grep -q '^approved losses:.*Kepler session id=k-loss' \
  && ok "an approved plan prints a missing Kepler session with its id and no label or prompt, and not an approved one" \
  || bad "missing kepler id rc=$rc out=$(echo "$out" | tail -16)"

echo "== parent accepts docker child pass without SKIP =="
UPGRADE_DOCKER_TEST_MODE=pass upgrade_instance_parent_accepts_docker_child \
  && ok "parent accepts docker child pass without SKIP" \
  || bad "pass child parent"

echo "== parent fails when the docker child fails =="
UPGRADE_DOCKER_TEST_MODE=fail upgrade_instance_parent_rejects_docker_child \
  && ok "parent fails when the docker child fails" || bad "fail child parent"

echo "== parent accepts docker child skip =="
PATH="$BIN:$PATH" upgrade_instance_parent_accepts_docker_child \
  && ok "parent accepts docker child skip" || bad "skip child parent"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]