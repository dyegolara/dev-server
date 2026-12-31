# fake-docker.sh - the one fake docker case stub for the upgrade golden checks.
# Sourced by tests; does not define ok or bad (each check keeps its own, ADR-0013).
#
# write_fake_docker <path> <fix-dir> [knob=value ...]
# Writes an executable fake docker whose fixture root is <fix-dir>; the fake hc
# lives beside it in the bin directory, first on the PATH of inner commands.
# Only the container dev-box does anything; other containers exit 0.
# Knobs (defaults in parentheses):
#   log=<file>              docker argv log (<fix-dir>/fixtures/docker.log)
#   version=<text>          /etc/dev-server-version and image tag (1.16.0)
#   uid=<n> / gid=<n>       docker exec id -u / id -g answers (1000/1000)
#   top=<file>              docker top body file
#                           (<fix-dir>/fixtures/docker-top.txt; missing file
#                           answers PID ARGS and 1 /sbin/init)
#   kepler_sessions=<file>  /agent/sessions body
#                           (<fix-dir>/fixtures/kepler-sessions.json; missing
#                           file answers [])
#   kepler_running=<file>   pgrep succeeds when this file exists
#                           (<fix-dir>/fixtures/kepler-running)
#   git_worktree=<file>     when this file exists, git -C /config/wt and
#                           /config/repo answer /config/repo/.git; otherwise
#                           git exits 128 (<fix-dir>/fixtures/git_worktree)
#   started_at=<text>       docker inspect StartedAt
#                           (2020-01-01T00:00:00.000000000Z)
#   inspect_id=<text>       docker inspect {{.Id}} (empty)
#   readlink=<text>         docker exec readlink answer (empty)
#   tmp_fixture=<dir>       when set, test -f /tmp/<rel> requires
#                           <dir>/tmp<rel> (unset: test succeeds)
#   detach=<exit|run>       exec -d exits 0 without running (exit), or runs
#                           the inner command (run)
write_fake_docker() {
  local path="$1" fix="$2"
  shift 2
  local log="$fix/fixtures/docker.log"
  local version="1.16.0" uid=1000 gid=1000
  local top="$fix/fixtures/docker-top.txt"
  local kepler_sessions="$fix/fixtures/kepler-sessions.json"
  local kepler_running="$fix/fixtures/kepler-running"
  local git_worktree="$fix/fixtures/git_worktree"
  local started_at="2020-01-01T00:00:00.000000000Z"
  local inspect_id="" readlink_out="" tmp_fixture=""
  local detach=exit kv k v
  for kv in "$@"; do
    k="${kv%%=*}"
    v="${kv#*=}"
    case "$k" in
      log) log="$v" ;;
      version) version="$v" ;;
      uid) uid="$v" ;;
      gid) gid="$v" ;;
      top) top="$v" ;;
      kepler_sessions) kepler_sessions="$v" ;;
      kepler_running) kepler_running="$v" ;;
      git_worktree) git_worktree="$v" ;;
      started_at) started_at="$v" ;;
      inspect_id) inspect_id="$v" ;;
      readlink) readlink_out="$v" ;;
      tmp_fixture) tmp_fixture="$v" ;;
      detach) detach="$v" ;;
      *)
        echo "write_fake_docker: unknown knob '$k'" >&2
        return 2
        ;;
    esac
  done
  case "$detach" in
    exit|run) ;;
    *)
      echo "write_fake_docker: detach must be exit or run" >&2
      return 2
      ;;
  esac
  local bin detach_run=0
  bin="$(cd "$(dirname "$path")" && pwd)"
  if [ "$detach" = run ]; then detach_run=1; fi
  mkdir -p "$bin"
  cat >"$path" <<EOF
#!/usr/bin/env bash
FIX='$fix'
BIN='$bin'
LOG='$log'
VERSION='$version'
UID_VALUE='$uid'
GID_VALUE='$gid'
TOP_FILE='$top'
KEPLER_SESSIONS='$kepler_sessions'
KEPLER_RUNNING='$kepler_running'
GIT_WORKTREE='$git_worktree'
STARTED_AT='$started_at'
INSPECT_ID='$inspect_id'
READLINK_OUT='$readlink_out'
TMP_FIXTURE='$tmp_fixture'
DETACH_RUN='$detach_run'
printf '%s\n' "\$*" >>"\$LOG" 2>/dev/null || true
case "\${1:-}" in
  exec)
    shift
    detach=0
    while [ \$# -gt 0 ]; do
      case "\$1" in
        -u|-w) shift 2 ;;
        -e) export "\$2"; shift 2 ;;
        -d) detach=1; shift ;;
        -i) shift ;;
        --) shift; break ;;
        *) break ;;
      esac
    done
    container="\${1:-}"
    [ \$# -gt 0 ] && shift
    inner=("\$@")
    [ "\$container" = "dev-box" ] || exit 0
    if [ "\$detach" = 1 ] && [ "\$DETACH_RUN" != 1 ]; then exit 0; fi
    case "\${inner[0]:-}" in
      hc) PATH="\$BIN:\$PATH" "\$BIN/hc" "\${inner[@]:1}"; exit \$? ;;
      bash) PATH="\$BIN:\$PATH" /bin/bash "\${inner[@]:1}"; exit \$? ;;
      git)
        cwd=""
        [ "\${inner[1]:-}" = -C ] && cwd="\${inner[2]:-}"
        if [ -f "\$GIT_WORKTREE" ]; then
          case "\$cwd" in
            /config/wt|/config/repo) printf '%s\n' /config/repo/.git; exit 0 ;;
          esac
        fi
        printf 'fatal: not a git repository: %s\n' "\$cwd" >&2
        exit 128 ;;
      id)
        if [ "\${inner[1]:-}" = -u ]; then printf '%s\n' "\$UID_VALUE"; else printf '%s\n' "\$GID_VALUE"; fi
        exit 0 ;;
      sh)
        if [ "\${inner[1]:-}" = -c ]; then
          case "\${inner[2]:-}" in
            *agent/sessions*)
              if [ -f "\$KEPLER_SESSIONS" ]; then cat "\$KEPLER_SESSIONS"; else printf '[]'; fi
              exit 0 ;;
          esac
        fi
        exit 0 ;;
      test)
        case "\${inner[2]:-}" in
          /tmp/*)
            if [ -n "\$TMP_FIXTURE" ] && [ ! -f "\$TMP_FIXTURE/tmp\${inner[2]#/tmp}" ]; then exit 1; fi ;;
        esac
        exit 0 ;;
      ps) echo "sshd -D"; exit 0 ;;
      cat)
        case "\${inner[1]:-}" in
          /etc/dev-server-version) printf '%s\n' "\$VERSION" ;;
          /run/dev-server/settings-api-status.json)
            if [ -f "\$FIX/fixtures/settings-api-status.json" ]; then
              cat "\$FIX/fixtures/settings-api-status.json"
            else
              printf '%s\n' '{"ok":true,"savedRevision":0,"publishedRevision":0,"hcRefresh":{"state":"applied","reason":null}}'
            fi ;;
        esac
        exit 0 ;;
      pgrep)
        [ -f "\$KEPLER_RUNNING" ] && exit 0
        exit 1 ;;
      readlink)
        if [ -n "\$READLINK_OUT" ]; then printf '%s\n' "\$READLINK_OUT"; fi
        exit 0 ;;
      *) exit 0 ;;
    esac ;;
  top)
    if [ -f "\$TOP_FILE" ]; then cat "\$TOP_FILE"; else printf '%s\n' 'PID ARGS' '1 /sbin/init'; fi
    exit 0 ;;
  inspect)
    if [ "\${2:-}" = -f ]; then
      case "\${3:-}" in
        *StartedAt*) printf '%s\n' "\$STARTED_AT" ;;
        *Mounts*) printf '%s\n' "\$FIX/vol" ;;
        *Config.Env*) printf '%s\n' 'PATH=/usr/bin' 'DEVSERVER_USER=dev' 'HOME=/config' ;;
        '{{.Id}}')
          if [ -f "\$FIX/fixtures/fake-container-dynamic" ]; then
            if [ -f "\$FIX/fixtures/fake-container-id" ]; then
              cat "\$FIX/fixtures/fake-container-id"
            else
              echo "Error response from daemon: No such container" >&2
              exit 1
            fi
          elif [ -f "\$FIX/fixtures/fake-container-id" ]; then
            cat "\$FIX/fixtures/fake-container-id"
          else
            printf '%s\n' "\$INSPECT_ID"
          fi ;;
      esac
      exit 0
    fi
    printf '{"Mounts":[{"Destination":"/config","Source":"%s"}]}\n' "\$FIX/vol"
    exit 0 ;;
  rm)
    if [ -f "\$FIX/fixtures/fake-container-dynamic" ]; then
      rm -f "\$FIX/fixtures/fake-container-id"
    fi
    exit 0 ;;
  run)
    if [ -f "\$FIX/fixtures/fake-container-dynamic" ]; then
      name="" prev=""
      for a in "\$@"; do
        [ "\$prev" = "--name" ] && name="\$a"
        prev="\$a"
      done
      if [ "\$name" = "dev-box" ]; then
        seq="\$(cat "\$FIX/fixtures/fake-container-id-seq" 2>/dev/null || echo 0)"
        seq=\$((seq + 1))
        printf '%s' "\$seq" >"\$FIX/fixtures/fake-container-id-seq"
        printf 'cid-%s' "\$seq" >"\$FIX/fixtures/fake-container-id"
      fi
    fi
    exit 0 ;;
  ps)
    if [ "\${2:-}" = --format ]; then
      case "\${3:-}" in
        '{{.Names}}') printf '%s\n' dev-box ;;
        '{{.Names}} {{.Image}}') printf '%s\n' "dev-box dev-server:\$VERSION" ;;
      esac
    fi
    exit 0 ;;
  update) exit 0 ;;
esac
exit 0
EOF
  chmod +x "$path"
}
