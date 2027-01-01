#!/usr/bin/env bash
# test-deploy-lib.sh - exercises scripts/deploy-lib.sh with stub docker/git/df on the PATH.
# Fixtures never touch the real daemon: every case builds a fake bin dir.
# Skips the Makefile build and version-guard cases when make is not installed.
# That skip is accepted on purpose: the repo checks must also
# run on a host without make, so reverting it would break them there.
# ADR-0013 records the suite's shape: the runner, this skip and the helpers.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-deploy-lib.XXXXXX)"
export FIX
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

# deploy.sh and deploy-lib.sh read these names from the caller environment.
deploy_without_caller_deploy_env() {
  env -u DEVSERVER_IMAGE \
      -u DEVSERVER_MIN_FREE_GB \
      -u DEVSERVER_PRUNE_ALL \
      -u DEVSERVER_FORCE \
      -u DEVSERVER_KILL_SESSIONS \
      -u DEVSERVER_UID \
      -u DEVSERVER_DNS \
      -u DEVSERVER_DASHBOARD_URL \
      -u DEVSERVER_DASHBOARD_TOKEN \
      -u DEVSERVER_DASHBOARD_HOST_IP \
      -u DEV_ENV_SYNC_INTERVAL \
      -u DEVSERVER_API_PORT \
      -u DEVSERVER_API_BIND \
      -u DEVSERVER_USER \
      -u DEVSERVER_PORT \
      "$@"
}

mkbins() {
  # mkbins <avail-kb> <docker-root>: fake docker+df recording their args
  local avail="$1" root="$2" b="$FIX/bin-$RANDOM"
  mkdir -p "$b"
  cat > "$b/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$FIX/docker-args"
if [ "\$1" = "info" ]; then echo "$root"; exit 0; fi
if [ "\$1" = "system" ]; then echo "FakeReclaimable 1.5GB"; exit 0; fi
exit 0
EOS
  cat > "$b/df" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$FIX/df-args"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/loop2 20971520 15000000 $avail 90% $root"
EOS
  chmod +x "$b/docker" "$b/df"
  echo "$b"
}

echo "== space preflight =="
DOCK="$(mkbins 4718592 /fake/docker)"  # 4.5 GB free < 5 GB floor
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "4.5 GB free -> exit 1" || bad "refuse exit code (got $rc)"
echo "$out" | grep -q "5 GB" && ok "message names the 5 GB floor" || bad "floor in message: $out"
echo "$out" | grep -q "docker system prune\|reclaim" && ok "message suggests reclaim" || bad "reclaim hint: $out"
grep -q "/fake/docker" "$FIX/df-args" && ok "checked path comes from docker info, not hardcoded" || bad "df target"

DOCK="$(mkbins 6291456 /fake/docker)"  # 6 GB free >= floor
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "6 GB free -> exit 0" || bad "pass exit code (got $rc)"
echo "$out" | grep -q "FakeReclaimable" && ok "advisory system-df output shown" || bad "advisory output"

DOCK="$(mkbins 6291456 /fake/docker)"  # 6 GB free but floor raised to 10
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" DEVSERVER_MIN_FREE_GB=10 bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "env floor override respected" || bad "override (got $rc)"

: > "$FIX/docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" DEVSERVER_MIN_FREE_GB=oops bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "invalid floor override rejected" || bad "invalid override (got $rc)"
echo "$out" | grep -q "positive number" && ok "invalid floor explains requirement" || bad "invalid floor message: $out"
grep -q "info" "$FIX/docker-args" && bad "invalid floor must fail before Docker" || ok "invalid floor fails before Docker"

: > "$FIX/docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" DEVSERVER_MIN_FREE_GB=0 bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "zero floor override rejected" || bad "zero override (got $rc)"

NOINFO="$FIX/bin-$RANDOM"; mkdir -p "$NOINFO"
printf '#!/usr/bin/env bash\nexit 1\n' > "$NOINFO/docker"; chmod +x "$NOINFO/docker"
out="$(deploy_without_caller_deploy_env PATH="$NOINFO:$PATH" bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "unreadable storage root fails closed" || bad "fail-closed (got $rc)"
echo "$out" | grep -q "cannot determine" && ok "fail-closed names the cause" || bad "fail-closed message: $out"

echo "== daemon-side space fallback (containerised daemon) =="
mkcontainerdaemon() {
  # mkbins variant for a daemon whose root lives inside a VM (Colima, Docker
  # Desktop): this host cannot read it, the daemon can. An empty <avail-kb>
  # makes the daemon side unreadable too.
  local avail="$1" b="$FIX/bin-$RANDOM"
  mkdir -p "$b"
  cat > "$b/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$FIX/docker-args"
if [ "\$1" = "info" ]; then echo "/vm/docker"; exit 0; fi
if [ "\$1" = "run" ]; then
  [ -n "$avail" ] || exit 0
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  echo "/dev/vda1 20971520 15000000 $avail 90% /vm/docker"
  exit 0
fi
exit 0
EOS
  cat > "$b/df" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$b/docker" "$b/df"
  echo "$b"
}

: > "$FIX/docker-args"
DOCK="$(mkcontainerdaemon 6291456)"  # 6 GB free, visible only inside the daemon
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -euo pipefail -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "unreadable host root falls back to the daemon" || bad "vm fallback rc (got $rc): $out"
grep -q 'run --rm -v /vm/docker:/vm/docker:ro' "$FIX/docker-args" && ok "fallback mounts the daemon root read-only" || bad "fallback args: $(cat "$FIX/docker-args")"
echo "$out" | grep -q "6.0 GB free" && ok "fallback reports the daemon's free space" || bad "fallback message: $out"

DOCK="$(mkcontainerdaemon '')"  # unreadable on both sides
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -euo pipefail -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "unreadable on both sides still fails closed" || bad "double failure rc (got $rc)"
echo "$out" | grep -q "cannot read free space" && ok "double failure names the cause" || bad "double failure message: $out"

echo "== scoped prune and previous-image tag name =="
mkdocker() {
  # stub docker recording every invocation
  local b="$FIX/bin-$RANDOM"
  mkdir -p "$b"
  cat > "$b/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$FIX/docker-args"
EOS
  chmod +x "$b/docker"
  echo "$b"
}
> "$FIX/docker-args"
DOCK="$(mkdocker)"
deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -c '. "$0"; deploy_prune_cache' "$DIR/scripts/deploy-lib.sh" >/dev/null 2>&1
grep -q "builder prune" "$FIX/docker-args" && bad "default must leave daemon-wide build cache untouched" || ok "default leaves build cache untouched"

> "$FIX/docker-args"
deploy_without_caller_deploy_env PATH="$DOCK:$PATH" DEVSERVER_PRUNE_ALL=1 bash -c '. "$0"; deploy_prune_cache' "$DIR/scripts/deploy-lib.sh" >/dev/null 2>&1
grep -q "builder prune -a -f" "$FIX/docker-args" && ok "aggressive flag prunes all cache" || bad "prune -a"

printf 'DEVSERVER_USER=test\nDEVSERVER_IMAGE=dev-server:named\n' >"$FIX/image-env"
out="$(deploy_without_caller_deploy_env bash -c '. "$0"; deploy_image_from_env "$1"' "$DIR/scripts/deploy-lib.sh" "$FIX/image-env")"
[ "$out" = "dev-server:named" ] && ok "previous-image tag follows DEVSERVER_IMAGE" || bad "image from env: $out"
printf 'DEVSERVER_USER=test\n' >"$FIX/image-env"
out="$(deploy_without_caller_deploy_env bash -c '. "$0"; deploy_image_from_env "$1"' "$DIR/scripts/deploy-lib.sh" "$FIX/image-env")"
[ "$out" = "dev-server:test" ] && ok "previous-image tag defaults to dev-server/<user>" || bad "default image: $out"

echo "== quiescence gate =="
mkgate() {
  # host-side stub docker + container-side stub bin; answers via env
  local b="$FIX/bin-$RANDOM" cb="$FIX/cbin-$RANDOM"
  mkdir -p "$b" "$cb"
  cat > "$b/docker" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$FIX/gate-docker-args"
if [ "\$1" = "ps" ]; then printf '%s' "\${STUB_RUNNING:-}"; exit 0; fi
if [ "\$1" = "exec" ]; then
  PATH="$cb:\$PATH" GATE_HOME="\${GATE_HOME:-/config}" bash -s
  exit \$?
fi
exit 0
EOS
  cat > "$cb/who" <<'EOS'
#!/usr/bin/env bash
printf '%s' "${STUB_WHO:-}"
EOS
  cat > "$cb/ps" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "${STUB_PS:-}"
EOS
  cat > "$cb/git" <<'EOS'
#!/usr/bin/env bash
if [ "$1" = "-c" ]; then shift 2; fi
if [ "$1" = "-C" ]; then repo="$2"; shift 2; fi
printf '%s\n' "$*" >> "$FIX/git-args"
case "$*" in
  "status --porcelain") [ "${repo:-}" = "${STUB_DIRTY_REPO:-}" ] && printf '%s' "${STUB_DIRTY:-}" ;;
  "rev-list --count"*) [ "${repo:-}" = "${STUB_AHEAD_REPO:-}" ] && printf '%s' "${STUB_AHEAD:-0}" || echo 0 ;;
esac
EOS
  cat > "$cb/find" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "${STUB_REPOS:-}"
EOS
  chmod +x "$b/docker" "$cb/who" "$cb/ps" "$cb/git" "$cb/find"
  echo "$b"
}
GATE="$(mkgate)"
> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env DEVSERVER_FORCE=1 STUB_RUNNING="dev-box" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "force on a clean container passes" || bad "force rc (got $rc)"
grep -q "exec" "$FIX/gate-docker-args" && ok "force still inspects the container" || bad "force skipped the check"

# --force waives open work, never a live session: recreation kills agents the
# client cannot reopen, so that class needs its own owner-typed ack.
out="$(deploy_without_caller_deploy_env DEVSERVER_FORCE=1 STUB_RUNNING="dev-box" STUB_REPOS="/config/work/a/.git" STUB_DIRTY_REPO="/config/work/a" STUB_DIRTY=" M main.py" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "force waives uncommitted work" || bad "force+dirty rc (got $rc): $out"

out="$(deploy_without_caller_deploy_env DEVSERVER_FORCE=1 STUB_RUNNING="dev-box" STUB_PS="/usr/local/bin/opencode acp" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "force never waives a live agent" || bad "force+live rc (got $rc): $out"
echo "$out" | grep -q "BLOCKED by 1 live session" && ok "force+live names the block" || bad "force+live message: $out"

out="$(deploy_without_caller_deploy_env DEVSERVER_FORCE=1 STUB_RUNNING="dev-box" STUB_WHO="dev pts/0 (host)" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "force never waives a live login" || bad "force+login rc (got $rc): $out"

out="$(deploy_without_caller_deploy_env DEVSERVER_FORCE=1 DEVSERVER_KILL_SESSIONS="dev-box" STUB_RUNNING="dev-box" STUB_PS="/usr/local/bin/opencode acp" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "container-named ack allows the kill" || bad "ack rc (got $rc): $out"
echo "$out" | grep -q "owner-authorized" && ok "ack is announced" || bad "ack silent"

out="$(deploy_without_caller_deploy_env DEVSERVER_KILL_SESSIONS="other-box" STUB_RUNNING="dev-box" STUB_PS="/usr/local/bin/opencode acp" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "ack naming another container refuses" || bad "wrong ack rc (got $rc): $out"

out="$(deploy_without_caller_deploy_env DEVSERVER_KILL_SESSIONS="other-box" STUB_RUNNING="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "ack naming another container refuses when target is absent" || bad "wrong absent-container ack rc (got $rc): $out"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="other" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "missing container passes vacuous" || bad "vacuous rc (got $rc)"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_WHO="dev pts/0 x" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "active login blocks" || bad "login rc (got $rc)"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_PS="/usr/local/bin/opencode serve" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "agent process blocks" || bad "agent rc (got $rc)"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_PS="/usr/local/bin/claude --resume" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "long-running agent process still blocks" || bad "long-running agent rc (got $rc): $out"

for agent in "/config/.local/bin/cursor-agent --disable-sigusr1 --use-system-ca /config/.local/share/cursor-agent/versions/2026.12.02-5c6ebdc/index.js acp" "/config/.local/bin/codex app-server" "/config/.local/bin/gemini --experimental-acp" "/config/.local/bin/grok acp"; do
  > "$FIX/gate-docker-args"
  out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_PS="$agent" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
  name="${agent%% *}"; name="${name##*/}"
  [ "$rc" -eq 1 ] && echo "$out" | grep -q "gate\[live\]: active agent process" && ok "volume-installed $name blocks as live" || bad "$name rc (got $rc): $out"
done

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_PS="/config/.kepler/runtimes/abc/bin/kepler-orbiter --socket x" STUB_REPOS="" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "kepler orbiter alone is not an agent" || bad "orbiter rc (got $rc): $out"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_REPOS="/config/work/a/.git" STUB_DIRTY_REPO="/config/work/a" STUB_DIRTY=" M main.py" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "uncommitted work blocks" || bad "dirty rc (got $rc): $out"

> "$FIX/gate-docker-args"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_REPOS="/config/work/a/.git" STUB_AHEAD_REPO="/config/work/a" STUB_AHEAD="3" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "unpushed commits block" || bad "ahead rc (got $rc): $out"
grep -q "rev-list --count HEAD --branches --not --remotes" "$FIX/git-args" && ok "checks all branches and detached HEAD" || bad "all-branches git check missing"

echo "== deploy CLI and gate timing =="
DEPLOY_BIN="$FIX/deploy-bin"; mkdir -p "$DEPLOY_BIN"
cat > "$DEPLOY_BIN/docker" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$FIX/deploy-docker-args"
case "$1" in
  image)
    if [ "$2" = "inspect" ]; then
      case "$*" in
        *-prev-hold*) [ -f "$FIX/deploy-hold" ] && echo old-id || { echo "Error: No such image: dev-server:test-prev-hold" >&2; exit 1; } ;;
        *-prev*) [ -f "$FIX/deploy-prev" ] && cat "$FIX/deploy-prev" || { echo "Error: No such image: dev-server:test-prev" >&2; exit 1; } ;;
        *) echo new-id ;;
      esac
    fi
    ;;
  run)
    case "$*" in
      */etc/dev-server-toolchain) cat "$FIX/previous-toolchain" ;;
      */etc/dev-server-version) printf '%s\n' "${STUB_PREVIOUS_VERSION:-0.0.0}" ;;
    esac
    ;;
  info) echo /fake/docker ;;
  ps)
    case "$*" in *"{{.Names}}"*) echo test-container ;; *) echo "test-container 0.0.0.0:2222->22/tcp Up" ;; esac
    ;;
  exec)
    # the snapshot guard lists hc through the same docker; an idle hc
    case "$*" in *" hc ls --json") echo '{"terminals":[]}'; exit 0 ;; esac
    [ "$2" = -i ] || exit 0  # only exec -i reads stdin
    printf '%s\n' "${DEVSERVER_KILL_SESSIONS:-}" > "$FIX/deploy-kill-sessions"
    cat >/dev/null
    if [ "${STUB_GATE_WORK:-0}" = "1" ]; then
      echo "gate[work]: synthetic open work"
      exit 1
    fi
    ;;
  inspect)
    case "$*" in
      *'{{.Image}}'*) echo old-id ;;
      *'{{.Id}}'*)
        case "$*" in
          *-prev-hold*) [ -f "$FIX/deploy-hold" ] && echo old-id || { echo "Error: No such image: dev-server:test-prev-hold" >&2; exit 1; } ;;
          *-prev*) [ -f "$FIX/deploy-prev" ] && cat "$FIX/deploy-prev" || { echo "Error: No such image: dev-server:test-prev" >&2; exit 1; } ;;
          *) echo new-id ;;
        esac ;;
      *) echo '[]' ;;
    esac
    ;;
  tag)
    case "$3" in
      *-prev-hold) printf '%s' "$2" > "$FIX/deploy-hold" ;;
      *-prev) printf '%s' "$2" > "$FIX/deploy-prev" ;;
    esac
    ;;
  rmi)
    case "$2" in
      *-prev-hold) rm -f "$FIX/deploy-hold" ;;
      *-prev) rm -f "$FIX/deploy-prev" ;;
    esac
    ;;
  images)
    if [ "$2" = "-q" ]; then echo new-id; else echo "old-id <none>:<none>"; fi
    ;;
esac
EOS
cat > "$DEPLOY_BIN/df" <<'EOS'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/loop2 20971520 15000000 6291456 90% /fake/docker"
EOS
chmod +x "$DEPLOY_BIN/docker" "$DEPLOY_BIN/df"
DEPLOY_ENV="$FIX/deploy.env"
cat > "$DEPLOY_ENV" <<'EOS'
CONTAINER_NAME=test-container
DEVSERVER_USER=test
DEVSERVER_PORT=2222
VOLUME_PATH=/tmp/dev-server-test
EOS
cat > "$FIX/deploy-with-ack.env" <<'EOS'
CONTAINER_NAME=test-container
DEVSERVER_USER=test
DEVSERVER_PORT=2222
VOLUME_PATH=/tmp/dev-server-test
KILL_SESSIONS=$CONTAINER_NAME
EOS
cat > "$FIX/previous-toolchain" <<'EOS'
NODE_VERSION="1.0.0"
GH_VERSION="1.0.0"
BUN_VERSION="1.0.0"
OPENCODE_VERSION="1.0.0"
PLAYWRIGHT_VERSION="1.0.0"
AGENT_BROWSER_VERSION="1.0.0"
MAESTRO_VERSION="1.0.0"
COPILOT_VERSION="1.0.0"
CLAUDE_CODE_VERSION="2.0.0"
PI_VERSION="1.0.0"
SKILLS_CLI_VERSION="1.0.0"
VERCEL_VERSION="1.0.0"
WRANGLER_VERSION="1.0.0"
PNPM_VERSION="1.0.0"
EOS

: > "$FIX/deploy-docker-args"
# hermetic resolver: exact versions pass resolve-toolchain.sh through with no
# network, so this harness never depends on live registries.
FROZEN_EXACTS="NODE_VERSION=24.0.0 GH_VERSION=2.0.0 BUN_VERSION=1.0.0 OPENCODE_VERSION=1.0.0 PLAYWRIGHT_VERSION=1.0.0 AGENT_BROWSER_VERSION=1.0.0 MAESTRO_VERSION=1.0.0 COPILOT_VERSION=1.0.0 CLAUDE_CODE_VERSION=2.0.0 PI_VERSION=1.0.0 SKILLS_CLI_VERSION=1.0.0 VERCEL_VERSION=1.0.0 WRANGLER_VERSION=1.0.0 PNPM_VERSION=1.0.0"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$FIX/deploy-with-ack.env" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'readonly variable' \
  && ok "env-file cannot overwrite the caller's kill-session snapshot" || bad "env-file acknowledgement was not rejected: $out"

out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force --prune-all 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "local flags are parsed after env path" || bad "local flags rc (got $rc): $out"
grep -q "builder prune -a -f" "$FIX/deploy-docker-args" && ok "both flags reach the host payload" || bad "combined flags were lost"
grep -q "^exec " "$FIX/deploy-docker-args" && ok "force still evaluates the gate in the payload" || bad "force skipped the gate in the payload"

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" STUB_PREVIOUS_VERSION="$(cat "$DIR/VERSION")" env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --gate-only 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "gate-only succeeds before same-version toolchain guard" || bad "gate-only rc (got $rc): $out"
! grep -q '^run --rm\|^images -q\|^build ' "$FIX/deploy-docker-args" \
  && ok "gate-only skips previous-image inspection and building" || bad "gate-only performed build-only work: $(cat "$FIX/deploy-docker-args")"

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" STUB_GATE_WORK=1 env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q '^build ' "$FIX/deploy-docker-args" \
  && ok "deploy applies --force before the first gate" || bad "--force did not waive first-gate work: $out"

cat > "$DEPLOY_BIN/ssh" <<'EOS'
#!/usr/bin/env bash
printf '<%s>' "$@" >> "$FIX/ssh-args"
printf '\n' >> "$FIX/ssh-args"
case "${2:-}" in
  "bash -s -- "*) exec /bin/bash -c "$2" ;;
esac
EOS
cat > "$DEPLOY_BIN/rsync" <<'EOS'
#!/usr/bin/env bash
source_path="${@: -2:1}"
dest="${@: -1}"
dest="${dest#*:}"
case "$dest" in
  "$FIX/remote/src/"*)
    rm -rf "$FIX/remote/src"
    mkdir -p "$FIX/remote/src"
    cp -a "$TEST_DIR/." "$FIX/remote/src/"
    ;;
  "$FIX/remote/envs/"*)
    mkdir -p "$FIX/remote/envs"
    cp "$source_path" "$FIX/remote/envs/"
    ;;
esac
exit 0
EOS
chmod +x "$DEPLOY_BIN/ssh" "$DEPLOY_BIN/rsync"
export TEST_DIR="$DIR"
: > "$FIX/ssh-args"
FROZEN_EXACTS_REMOTE="${FROZEN_EXACTS/OPENCODE_VERSION=1.0.0/OPENCODE_VERSION=2.0.0}"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" DEPLOY_DIR="$FIX/remote" env $FROZEN_EXACTS_REMOTE "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force --prune-all test@host 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "remote host can follow flags" || bad "remote flag deploy rc (got $rc): $out"
grep -q "'force,prune-all'" "$FIX/ssh-args" && ok "remote flags stay one quoted argument" || bad "remote flags were split"
grep -q 'OPENCODE_VERSION=2.0.0' "$FIX/deploy-docker-args" \
  && ok "executed remote resolver uses the caller's version override" || bad "remote resolver lost the caller's override"

: > "$FIX/deploy-kill-sessions"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" DEPLOY_DIR="$FIX/remote" DEVSERVER_KILL_SESSIONS=test-container env $FROZEN_EXACTS_REMOTE "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" test@host 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "remote payload accepts acknowledgement without flags" || bad "remote acknowledgement rc (got $rc): $out"
grep -qx "test-container" "$FIX/deploy-kill-sessions" \
  && ok "remote shell quoting preserves empty flags before acknowledgement" || bad "remote acknowledgement shifted from its positional argument"

echo "== Makefile repository-version guard =="
: > "$FIX/previous-toolchain"
for assignment in $FROZEN_EXACTS; do
  printf '%s="%s"\n' "${assignment%%=*}" "${assignment#*=}" >> "$FIX/previous-toolchain"
done
repo_version="$(cat "$DIR/VERSION")"
MAKE_CHANGED="${FROZEN_EXACTS/OPENCODE_VERSION=1.0.0/OPENCODE_VERSION=1.0.1}"
if command -v make >/dev/null 2>&1; then
  : > "$FIX/deploy-docker-args"
  out="$(cd "$DIR" && PATH="$DEPLOY_BIN:$PATH" STUB_PREVIOUS_VERSION="$repo_version" \
    env $FROZEN_EXACTS make build 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && grep -q -- "--build-arg DEVSERVER_VERSION=$repo_version" "$FIX/deploy-docker-args" \
    && ok "Makefile build stamps the repository version" || bad "Makefile build (rc=$rc): $out"

  : > "$FIX/deploy-docker-args"
  out="$(cd "$DIR" && PATH="$DEPLOY_BIN:$PATH" STUB_PREVIOUS_VERSION="$repo_version" \
    env $MAKE_CHANGED make build 2>&1)"; rc=$?
  [ "$rc" -ne 0 ] && echo "$out" | grep -q 'without a repository VERSION bump' \
    && ! grep -q '^build ' "$FIX/deploy-docker-args" \
    && ok "Makefile rejects changed toolchain under unchanged VERSION" || bad "Makefile version guard (rc=$rc): $out"
else
  skipd "Makefile build and version-guard cases (make not installed here)"
fi

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" STUB_PREVIOUS_VERSION="$repo_version" \
  env $MAKE_CHANGED "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'without a repository VERSION bump' \
  && ! grep -q '^build ' "$FIX/deploy-docker-args" \
  && ok "deploy rejects changed toolchain under unchanged VERSION" || bad "deploy version guard (rc=$rc): $out"

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "unforced local deployment succeeds" || bad "unforced deploy rc (got $rc): $out"
exec_count="$(grep -c '^exec -i ' "$FIX/deploy-docker-args" || true)"
[ "$exec_count" -eq 2 ] && ok "quiescence is checked before and after build" || bad "expected two gate checks, got $exec_count"
build_line="$(grep -n '^build ' "$FIX/deploy-docker-args" | cut -d: -f1)"
second_gate_line="$(grep -n '^exec -i ' "$FIX/deploy-docker-args" | tail -1 | cut -d: -f1)"
remove_line="$(grep -n '^rm -f test-container$' "$FIX/deploy-docker-args" | cut -d: -f1)"
[ "$build_line" -lt "$second_gate_line" ] && [ "$second_gate_line" -lt "$remove_line" ] \
  && ok "post-build gate runs immediately before container removal" || bad "post-build gate order is wrong"

echo "== image tag =="
: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" DEVSERVER_IMAGE=dev-server:named env $FROZEN_EXACTS "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "DEVSERVER_IMAGE deploy succeeds" || bad "image override rc (got $rc): $out"
grep -q -- "-t dev-server:named" "$FIX/deploy-docker-args" && ok "DEVSERVER_IMAGE names the built image" || bad "override tag missing: $(cat "$FIX/deploy-docker-args")"

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS \
  "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "default deploy still succeeds" || bad "default deploy rc (got $rc): $out"
grep -q -- "-t dev-server:test" "$FIX/deploy-docker-args" && ok "default tag stays dev-server/<user>" || bad "default tag missing: $(cat "$FIX/deploy-docker-args")"

echo "== removed dashboard env warnings and settings API port publication =="
write_deploy_variant() { # <file> [extra env lines...]
  local file="$1"; shift
  {
    printf '%s\n' "CONTAINER_NAME=test-container" "DEVSERVER_USER=test" \
      "DEVSERVER_PORT=2222" "VOLUME_PATH=/tmp/dev-server-test"
    [ "$#" -gt 0 ] && printf '%s\n' "$@"
  } > "$file"
}
run_deploy_variant() { # <env-file> [extra deploy args...]
  local file="$1"; shift
  : > "$FIX/deploy-docker-args"
  deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS \
    "$DIR/scripts/deploy.sh" "$file" --force "$@"
}
last_docker_run_line() {
  grep '^run -d --name test-container' "$FIX/deploy-docker-args" | tail -1
}

WARN_SECRET='dash-fixture-secret-454'
write_deploy_variant "$FIX/removed-vars.env" \
  'DEVSERVER_DASHBOARD_URL=http://dashboard.local:3300' \
  "DEVSERVER_DASHBOARD_TOKEN=$WARN_SECRET" \
  'DEVSERVER_DASHBOARD_HOST_IP=192.0.2.10' \
  'DEV_ENV_SYNC_INTERVAL=9'
out="$(run_deploy_variant "$FIX/removed-vars.env" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "deploy continues with removed dashboard variables in the env file" \
  || bad "deploy with removed vars rc (got $rc): $out"
for removed_var in DEVSERVER_DASHBOARD_URL DEVSERVER_DASHBOARD_TOKEN \
  DEVSERVER_DASHBOARD_HOST_IP DEV_ENV_SYNC_INTERVAL; do
  echo "$out" | grep -q "$removed_var" \
    && ok "deploy warns about removed variable $removed_var" \
    || bad "missing warning for $removed_var: $out"
done
if echo "$out" | grep -qF "$WARN_SECRET" \
  || echo "$out" | grep -q 'dashboard.local' \
  || echo "$out" | grep -q '192\.0\.2\.10' \
  || echo "$out" | grep -q 'INTERVAL=9'; then
  bad "deploy warning printed a removed variable value: $out"
else
  ok "deploy warning prints removed variable names only"
fi
run_line="$(last_docker_run_line)"
[ -n "$run_line" ] && ! printf '%s' "$run_line" | grep -q -- '--add-host' \
  && ! printf '%s' "$run_line" | grep -q 'dashboard.local' \
  && ok "deploy never passes --add-host dashboard.local" \
  || bad "dashboard add-host survived: $run_line"

write_deploy_variant "$FIX/api-no-port.env"
out="$(run_deploy_variant "$FIX/api-no-port.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && printf '%s' "$run_line" | grep -q -- '-p 2222:22' \
  && ! printf '%s' "$run_line" | grep -q ':7322' \
  && ok "deploy publishes only SSH when DEVSERVER_API_PORT is unset" \
  || bad "no API port: rc=$rc run=$run_line out=$out"

write_deploy_variant "$FIX/api-port.env" 'DEVSERVER_API_PORT=17322'
out="$(run_deploy_variant "$FIX/api-port.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && printf '%s' "$run_line" | grep -q -- '-p 127.0.0.1:17322:7322' \
  && ok "DEVSERVER_API_PORT publishes 127.0.0.1 by default and targets container port 7322" \
  || bad "default API publish: rc=$rc run=$run_line out=$out"

write_deploy_variant "$FIX/api-port-lan.env" 'DEVSERVER_API_PORT=17323' 'DEVSERVER_API_BIND=192.168.10.20'
out="$(run_deploy_variant "$FIX/api-port-lan.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && printf '%s' "$run_line" | grep -q -- '-p 192.168.10.20:17323:7322' \
  && ok "DEVSERVER_API_BIND explicitly publishes a LAN address" \
  || bad "LAN API publish: rc=$rc run=$run_line out=$out"

write_deploy_variant "$FIX/api-port-wildcard.env" 'DEVSERVER_API_PORT=17324' 'DEVSERVER_API_BIND=0.0.0.0'
out="$(run_deploy_variant "$FIX/api-port-wildcard.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && printf '%s' "$run_line" | grep -q -- '-p 0.0.0.0:17324:7322' \
  && ok "DEVSERVER_API_BIND=0.0.0.0 is honored when set explicitly" \
  || bad "wildcard API publish: rc=$rc run=$run_line out=$out"

write_deploy_variant "$FIX/api-bind-only.env" 'DEVSERVER_API_BIND=0.0.0.0' 'DEVSERVER_API_PORT='
out="$(run_deploy_variant "$FIX/api-bind-only.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && ! printf '%s' "$run_line" | grep -q ':7322' \
  && ok "DEVSERVER_API_BIND alone or an empty port publishes nothing" \
  || bad "bind-only API publish: rc=$rc run=$run_line out=$out"

write_deploy_variant "$FIX/dns.env" 'DEVSERVER_DNS=8.8.8.8,1.0.0.1'
out="$(run_deploy_variant "$FIX/dns.env" 2>&1)"; rc=$?
run_line="$(last_docker_run_line)"
[ "$rc" -eq 0 ] && printf '%s' "$run_line" | grep -q -- '--dns 8.8.8.8 --dns 1.0.0.1' \
  && ok "deploy.sh passes one --dns per DEVSERVER_DNS address" \
  || bad "deploy DNS args: rc=$rc line=$run_line out=$out"

compose_ports="$(grep -E '^[[:space:]]*-[[:space:]]*"[^"]*:7322"' "$DIR/docker-compose.yml" || true)"
[ -n "$compose_ports" ] && printf '%s' "$compose_ports" | grep -q '127\.0\.0\.1' \
  && ok "docker-compose publishes the API port on 127.0.0.1 by default" \
  || bad "compose API port default: $compose_ports"
grep -qE '^[[:space:]]+DEVSERVER_API_TOKEN:' "$DIR/docker-compose.yml" \
  && ok "docker-compose passes DEVSERVER_API_TOKEN to the container" \
  || bad "compose DEVSERVER_API_TOKEN missing"
grep -qE '^[[:space:]]+DEVSERVER_API_READ_TOKEN:[[:space:]]*\$\{DEVSERVER_API_READ_TOKEN:-\}[[:space:]]*$' \
  "$DIR/docker-compose.yml" \
  && ok "docker-compose passes DEVSERVER_API_READ_TOKEN to the container" \
  || bad "compose DEVSERVER_API_READ_TOKEN pass-through missing"
! grep -qi 'dashboard' "$DIR/docker-compose.yml" \
  && ok "docker-compose has no dashboard variables or host entries" \
  || bad "dashboard references remain in docker-compose.yml"

echo "== compose passes documented provider keys and DEV_ENV_* =="
for key in OPENCODE_API_KEY XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY; do
  compose_key_line="$(grep -E "^[[:space:]]+${key}:" "$DIR/docker-compose.yml" || true)"
  [ -n "$compose_key_line" ] && printf '%s' "$compose_key_line" | grep -qF "\${${key}:-}" \
    && ok "docker-compose explicitly passes $key" \
    || bad "docker-compose does not pass $key: $compose_key_line"
done
compose_env_file="$(grep -A3 -E '^[[:space:]]+env_file:' "$DIR/docker-compose.yml" || true)"
printf '%s\n' "$compose_env_file" | grep -qE '^[[:space:]]*-[[:space:]]*path:[[:space:]]*\.env[[:space:]]*$' \
  && printf '%s\n' "$compose_env_file" | grep -qE '^[[:space:]]*required:[[:space:]]*false[[:space:]]*$' \
  && ok "docker-compose loads .env through env_file so DEV_ENV_* reaches the container" \
  || bad "docker-compose env_file .env missing or required: $compose_env_file"
for key in OPENCODE_API_KEY XAI_API_KEY COPILOT_GITHUB_TOKEN OPENCODE_GO_API_KEY; do
  grep -qE "^# ${key}=" "$DIR/.env.example" \
    && ok ".env.example documents $key" \
    || bad ".env.example missing $key"
done
grep -q 'DEV_ENV_' "$DIR/.env.example" \
  && ok ".env.example documents DEV_ENV_* chain variables" \
  || bad ".env.example does not mention DEV_ENV_*"
grep -q 'OPENCODE_GO_API_KEY' "$DIR/.env.example" \
  && grep -qi 'alias' "$DIR/.env.example" \
  && ok ".env.example names OPENCODE_GO_API_KEY as an alias" \
  || bad ".env.example does not name the OPENCODE_GO_API_KEY alias"
grep -q 'env_file' "$DIR/.env.example" \
  && ok ".env.example describes compose loading .env through env_file" \
  || bad ".env.example does not describe compose's .env pass-through"

for env_name in DEVSERVER_API_TOKEN DEVSERVER_API_READ_TOKEN DEVSERVER_API_PORT DEVSERVER_API_BIND; do
  grep -q "$env_name" "$DIR/.env.example" \
    && ok ".env.example documents $env_name" \
    || bad ".env.example missing $env_name"
done
if grep -qiE 'DEVSERVER_DASHBOARD|DEV_ENV_SYNC_INTERVAL|dashboard\.local' "$DIR/.env.example"; then
  bad ".env.example still documents removed dashboard variables"
else
  ok ".env.example removes dashboard variables"
fi

echo "== compose DNS renders one address per dns item =="
compose_dns_entries() { # <compose-file>
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    /^[ \t]+dns:[ \t]*/ {
      line = $0
      sub(/^[ \t]+dns:[ \t]*/, "", line)
      sub(/[ \t]+#.*$/, "", line)
      if (line != "") { print trim(line); in_dns = 0; next }
      in_dns = 1
      next
    }
    in_dns {
      if ($0 ~ /^[ \t]*-[ \t]*/) {
        item = $0
        sub(/^[ \t]*-[ \t]*/, "", item)
        sub(/[ \t]+#.*$/, "", item)
        print trim(item)
        next
      }
      if ($0 ~ /^[ \t]*(#|$)/) next
      in_dns = 0
    }
  ' "$1"
}
compose_dns_env_entries() { # <env-file>
  sed -nE 's/^[[:space:]]*(DEVSERVER_DNS[A-Z0-9_]*)=([^#]*).*/\1=\2/p' "$1" \
    | sed -E 's/[[:space:]]+$//'
}
render_compose_dns_entries() { # <env-file-or-empty>
  local envfile="$1" expr
  (
    if [ -n "$envfile" ] && [ -r "$envfile" ]; then
      while IFS='=' read -r key value; do
        [ -n "$key" ] || continue
        export "$key=$value"
      done < <(compose_dns_env_entries "$envfile")
    fi
    while IFS= read -r expr; do
      local out="" rest="$expr" prefix inner var default val
      while [[ "$rest" == *'${'* ]]; do
        prefix="${rest%%\$\{*}"
        out+="$prefix"
        rest="${rest#*\$\{}"
        inner="${rest%%\}*}"
        rest="${rest#*\}}"
        if [[ "$inner" == *':-'* ]]; then
          var="${inner%%:-*}"
          default="${inner#*:-}"
          val="${!var:-}"
          [ -n "$val" ] || val="$default"
        else
          var="${inner%%:*}"
          val="${!var:-}"
        fi
        out+="$val"
      done
      printf '%s%s\n' "$out" "$rest"
    done < <(compose_dns_entries "$DIR/docker-compose.yml")
  )
}
check_compose_dns() { # <label> <env-file>
  local label="$1" envfile="$2" rendered items count
  rendered="$(render_compose_dns_entries "$envfile")"
  items="$(printf '%s\n' "$rendered" | sed '/^$/d')"
  count="$(printf '%s\n' "$items" | grep -c . || true)"
  [ "$count" -eq 2 ] \
    && ! printf '%s\n' "$items" | grep -q ',' \
    && printf '%s\n' "$items" | grep -qxF -- '1.1.1.1' \
    && printf '%s\n' "$items" | grep -qxF -- '9.9.9.9' \
    && ok "compose DNS with $label renders each address as its own dns item" \
    || bad "compose DNS with $label rendered: $(printf '%s' "$items" | tr '\n' ' ')"
}
: > "$FIX/empty.env"
cp "$DIR/.env.example" "$FIX/env-example-copy.env"
check_compose_dns "an empty .env" "$FIX/empty.env"
check_compose_dns "a .env copied from .env.example" "$FIX/env-example-copy.env"

grep -q 'DEVSERVER_DNS' "$DIR/.env.example" \
  && grep -q 'DEVSERVER_DNS_PRIMARY' "$DIR/.env.example" \
  && grep -q 'DEVSERVER_DNS_SECONDARY' "$DIR/.env.example" \
  && grep -q 'deploy.sh' "$DIR/.env.example" \
  && grep -q 'docker-compose.yml' "$DIR/.env.example" \
  && ok ".env.example says which DNS variable deploy.sh and compose read" \
  || bad ".env.example does not document the deploy/compose DNS variables"
grep -q 'DEVSERVER_DNS' "$DIR/docs/install.md" \
  && grep -q 'DEVSERVER_DNS_PRIMARY' "$DIR/docs/install.md" \
  && grep -q 'DEVSERVER_DNS_SECONDARY' "$DIR/docs/install.md" \
  && grep -q 'deploy.sh' "$DIR/docs/install.md" \
  && grep -q 'docker-compose.yml' "$DIR/docs/install.md" \
  && ok "docs/install.md says which DNS variable deploy.sh and compose read" \
  || bad "docs/install.md does not document the deploy/compose DNS variables"

[ ! -e "$DIR/docker/dev-env-sync.sh" ] \
  && ok "docker/dev-env-sync.sh is deleted" \
  || bad "docker/dev-env-sync.sh still exists"
for prod_file in entrypoint.sh Dockerfile docker/doctor.sh docker/session-env.sh \
  scripts/check-consistency.sh scripts/deploy-lib.sh scripts/revive-sessions.sh; do
  if grep -qiE 'DEVSERVER_DASHBOARD|DEV_ENV_SYNC_INTERVAL|dev-env-sync|dashboard' "$DIR/$prod_file"; then
    bad "dashboard or sync residue remains in $prod_file"
  else
    ok "no dashboard or sync residue in $prod_file"
  fi
done
for removed_name in DEVSERVER_DASHBOARD_URL DEVSERVER_DASHBOARD_TOKEN \
  DEVSERVER_DASHBOARD_HOST_IP DEV_ENV_SYNC_INTERVAL; do
  grep -qF "$removed_name" "$DIR/scripts/deploy.sh" \
    && ok "deploy.sh names removed variable $removed_name for its warning" \
    || bad "deploy.sh missing warning name $removed_name"
done
! grep -qF -- '--add-host dashboard.local' "$DIR/scripts/deploy.sh" \
  && ok "deploy.sh never adds dashboard.local to the host" \
  || bad "deploy.sh still adds dashboard.local"
export DEVSERVER_IMAGE=dev-server:beta DEVSERVER_MIN_FREE_GB=1 DEVSERVER_PRUNE_ALL=1 \
  DEVSERVER_FORCE=1 DEVSERVER_KILL_SESSIONS=dev-box DEVSERVER_UID=9999 \
  DEVSERVER_DNS=8.8.8.8 DEVSERVER_API_PORT=19999 DEVSERVER_API_BIND=192.0.2.1 \
  DEVSERVER_USER=ambient-user DEVSERVER_PORT=9999

DOCK="$(mkbins 4718592 /fake/docker)"
out="$(deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -c '. "$0"; deploy_preflight_space' "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && echo "$out" | grep -q "5 GB" && ok "ambient deploy env leaves 5 GB floor" \
  || bad "ambient floor (rc=$rc): $out"

> "$FIX/docker-args"
DOCK="$(mkdocker)"
deploy_without_caller_deploy_env PATH="$DOCK:$PATH" bash -c '. "$0"; deploy_prune_cache' "$DIR/scripts/deploy-lib.sh" >/dev/null 2>&1
grep -q "builder prune" "$FIX/docker-args" && bad "ambient env enables prune-all by default" \
  || ok "ambient PRUNE_ALL ignored for scoped prune"

> "$FIX/gate-docker-args"
GATE="$(mkgate)"
out="$(deploy_without_caller_deploy_env STUB_RUNNING="dev-box" STUB_REPOS="/config/work/a/.git" STUB_DIRTY_REPO="/config/work/a" STUB_DIRTY=" M main.py" PATH="$GATE:$PATH" bash -c '. "$0"; deploy_gate "$1" "$2" "$3"' "$DIR/scripts/deploy-lib.sh" dev-box 1000 "$DIR/scripts/deploy-lib.sh" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "ambient FORCE ignored when force is off" || bad "ambient force waived dirty work (rc=$rc): $out"

: > "$FIX/deploy-docker-args"
out="$(deploy_without_caller_deploy_env PATH="$DEPLOY_BIN:$PATH" env $FROZEN_EXACTS \
  "$DIR/scripts/deploy.sh" "$DEPLOY_ENV" --force 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q -- "-t dev-server:test" "$FIX/deploy-docker-args" \
  && ok "ambient deploy env leaves default image tag" \
  || bad "ambient image tag (rc=$rc): $(cat "$FIX/deploy-docker-args")"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
