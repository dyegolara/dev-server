#!/usr/bin/env bash
# deploy.sh - builds and runs a dev-server container.
# Usage:
#   ./scripts/deploy.sh <env-file>              (local)
#   ./scripts/deploy.sh <env-file> user@host    (remote, builds on the target host)
#
# The env-file defines everything (see .env.example). Keys go inline as base64.
# toolchain.env (repo root) is the single source of truth for image versions.
set -euo pipefail

ENV_FILE="${1:?usage: deploy.sh <env-file> [user@host] [--prune-all] [--force] [--gate-only]}"
shift
HOST=""
DIR="$(cd "$(dirname "$0")/.." && pwd)"

# Owner-authorized session kill is taken from the CALLER's environment before
# anything is sourced, then dropped: the env-file (committed, rsynced to the
# host and re-read there) must never be able to authorize killing sessions.
readonly KILL_SESSIONS="${DEVSERVER_KILL_SESSIONS:-}"
unset DEVSERVER_KILL_SESSIONS
# The unrevivable ack follows the same rule: typed by the operator, never
# a standing line in the env-file.
readonly ACK_UNREVIVABLE="${DEVSERVER_ACK_UNREVIVABLE:-}"
unset DEVSERVER_ACK_UNREVIVABLE
readonly DEPLOY_SNAPSHOT_DIR_IN="${DEVSERVER_DEPLOY_SNAPSHOT:-}"
unset DEVSERVER_DEPLOY_SNAPSHOT
# Only upgrade-instance.sh sets this, so deploy.sh run on its own keeps its contract.
readonly UPGRADE_SECOND_LOOK_IN="${DEVSERVER_UPGRADE_SECOND_LOOK:-}"
unset DEVSERVER_UPGRADE_SECOND_LOOK
# The validated approved-plan copy from upgrade-instance.sh.
readonly APPROVED_PLAN_IN="${DEVSERVER_APPROVED_PLAN:-}"
unset DEVSERVER_APPROVED_PLAN
# The upgrade run owner, passed the same way as DEVSERVER_UPGRADE_SECOND_LOOK.
readonly UPGRADE_HOLD_OWNER_IN="${DEVSERVER_UPGRADE_HOLD_OWNER:-}"
unset DEVSERVER_UPGRADE_HOLD_OWNER

# optional flags travel as one comma-separated word into the host-side payload
FLAGS=""
SNAPSHOT_FLAG=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prune-all) FLAGS="${FLAGS:+$FLAGS,}prune-all" ;;
    --force) FLAGS="${FLAGS:+$FLAGS,}force" ;;
    --gate-only) FLAGS="${FLAGS:+$FLAGS,}gate-only" ;;
    --snapshot) SNAPSHOT_FLAG=1 ;;
    --*)
      echo "usage: deploy.sh <env-file> [user@host] [--prune-all] [--force] [--gate-only] [--snapshot]" >&2
      exit 2
      ;;
    *)
      if [ -n "$HOST" ]; then
        echo "deploy: unexpected extra argument: $1" >&2
        exit 2
      fi
      HOST="$1"
      ;;
  esac
  shift
done

# toolchain.env first (defaults), then the env-file (overrides win)
set -a; . "$DIR/toolchain.env"; source "$ENV_FILE"; set +a
: "${CONTAINER_NAME:?missing in $ENV_FILE}"
: "${DEVSERVER_USER:?missing}"
: "${DEVSERVER_PORT:?missing}"
: "${VOLUME_PATH:?missing (absolute path of the home on the host)}"

# Repo version stamped into the image: VERSION file is the source of truth
# (bumped every PR, semver). No VERSION file -> git describe fallback.
DEVSERVER_VERSION="$(cat "$DIR/VERSION" 2>/dev/null || git -C "$DIR" describe --tags --always --dirty 2>/dev/null || echo unknown)"
export DEVSERVER_VERSION

DEPLOY_DIR="${DEPLOY_DIR:-/srv/dev-server}"
SRC="$DEPLOY_DIR/src"
ENV_NAME="$(basename "$ENV_FILE")"
# The dashboard pull is gone; an old env file may still carry its variables.
# Warn by variable name only: their values (the pull token in particular) must
# never be printed. Deploy continues.
for removed_var in DEVSERVER_DASHBOARD_URL DEVSERVER_DASHBOARD_TOKEN \
  DEVSERVER_DASHBOARD_HOST_IP DEV_ENV_SYNC_INTERVAL; do
  if [ -n "${!removed_var+x}" ]; then
    echo "deploy: warning: $removed_var is set in $ENV_NAME but is no longer used" >&2
  fi
done
VERSION_OVERRIDES=""
for v in $(grep -oE '^[A-Z_0-9]+_VERSION' "$DIR/toolchain.env"); do
  VERSION_OVERRIDES+="$v=$(printf '%q' "${!v:-}")"$'\n'
done
VERSION_OVERRIDES_B64="$(printf '%s' "$VERSION_OVERRIDES" | base64 | tr -d '\n')"

# One build-and-run script, executed either on the target host or here.
# Kept POSIX-ish (no arrays, no indirect expansion) so bash 3.2 on macOS runs it too.
build_and_run() {
  cat <<'EOS'
set -euo pipefail
ENV_PATH="$1"; BUILD_CONTEXT="$2"; DEVSERVER_VERSION="${3:-unknown}"
FLAGS="${4:-}"
set -a; source "$ENV_PATH"; set +a
# Owner-authorized session kill arrives as a positional, never through the
# env file: assigned after the source so an env-file line cannot set it.
DEVSERVER_KILL_SESSIONS="${6:-}"
export DEVSERVER_KILL_SESSIONS
DEPLOY_SNAPSHOT_PATH="${7:-}"
DEPLOY_SNAPSHOT_FLAG="${8:-0}"
export DEVSERVER_DEPLOY_SNAPSHOT="$DEPLOY_SNAPSHOT_PATH"
DEVSERVER_ACK_UNREVIVABLE="${9:-}"
export DEVSERVER_ACK_UNREVIVABLE
UPGRADE_SECOND_LOOK="${10:-}"
DEVSERVER_APPROVED_PLAN="${11:-}"
export DEVSERVER_APPROVED_PLAN
UPGRADE_HOLD_OWNER="${12:-}"
# Preserve caller-supplied version overrides across the SSH boundary.
VERSION_OVERRIDES_B64="${5:-}"
if [ -n "$VERSION_OVERRIDES_B64" ]; then
  VERSION_OVERRIDES="$(printf '%s' "$VERSION_OVERRIDES_B64" | base64 -d)" || exit 1
  set -a
  eval "$VERSION_OVERRIDES"
  set +a
fi
# host-side helpers travel with the build context (rsynced for remote)
. "$BUILD_CONTEXT/scripts/deploy-lib.sh"
# Read the old image's frozen record before replacing its tag. The tag is
# configurable so an instance whose official name differs from its linux user
# does not need a hand re-tag after every deploy.
IMAGE="${DEVSERVER_IMAGE:-dev-server:$DEVSERVER_USER}"
case ",$FLAGS," in *,prune-all,*) DEVSERVER_PRUNE_ALL=1 ;; esac
case ",$FLAGS," in *,force,*) DEVSERVER_FORCE=1 ;; esac
# fixed-space preflight: refuse to build on a nearly-full backing store
deploy_preflight_space
# quiescence gate: refuse to recreate while agents work or work is unpushed
deploy_gate "$CONTAINER_NAME" "${DEVSERVER_UID:-0}" "$BUILD_CONTEXT/scripts/deploy-lib.sh"
# --gate-only: report the verdict and stop before building or touching anything
case ",$FLAGS," in
  *,gate-only,*)
    echo "deploy: --gate-only given; nothing was built and $CONTAINER_NAME was not touched"
    exit 0
    ;;
esac

# Hold the running image under a tag before the build moves the image tag, so
# it is never untagged; a failed build or refused recreate leaves -prev alone.
existing_container=0
if deploy_docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qxF -- "$CONTAINER_NAME"; then
  existing_container=1
fi
deploy_image_hold "$CONTAINER_NAME" "$IMAGE" || exit 1

# Previous-image inspection and toolchain resolution are build-only work.
PREV_IMAGE="$(docker images -q "$IMAGE" 2>/dev/null || true)"
PREVIOUS_TOOLCHAIN="$(mktemp)"
PREVIOUS_VERSION=""
if [ -n "$PREV_IMAGE" ]; then
  docker run --rm --entrypoint /bin/cat "$IMAGE" /etc/dev-server-toolchain > "$PREVIOUS_TOOLCHAIN" \
    || { echo "deploy: cannot read previous toolchain record" >&2; rm -f "$PREVIOUS_TOOLCHAIN"; exit 1; }
  PREVIOUS_VERSION="$(docker run --rm --entrypoint /bin/cat "$IMAGE" /etc/dev-server-version)" \
    || { echo "deploy: cannot read previous repository version" >&2; rm -f "$PREVIOUS_TOOLCHAIN"; exit 1; }
  [ -n "$PREVIOUS_VERSION" ] || { echo "deploy: previous repository version is empty" >&2; rm -f "$PREVIOUS_TOOLCHAIN"; exit 1; }
else
  rm -f "$PREVIOUS_TOOLCHAIN"
  PREVIOUS_TOOLCHAIN=""
fi
# resolver-then-freeze: ^major ranges become exact versions now, so this build
# carries latest-in-major and the next one resolves equal-or-newer by
# construction (a major moves only when its range in toolchain.env moves).
# The || exit 1 is load-bearing: eval of an empty string would succeed and
# let ranges leak into the build as exacts.
FROZEN_VERSIONS="$(bash "$BUILD_CONTEXT/scripts/resolve-toolchain.sh" "$BUILD_CONTEXT/toolchain.env" "$PREVIOUS_TOOLCHAIN" "$PREVIOUS_VERSION" "$DEVSERVER_VERSION")" \
  || { rm -f "$PREVIOUS_TOOLCHAIN"; exit 1; }
rm -f "$PREVIOUS_TOOLCHAIN"
eval "$FROZEN_VERSIONS"

# the variable list is derived from toolchain.env (single source of truth)
BUILD_ARGS="--build-arg DEVSERVER_VERSION=$DEVSERVER_VERSION"
for v in $(grep -oE '^[A-Z_0-9]+' "$BUILD_CONTEXT/toolchain.env"); do
  eval "val=\${$v:-}"
  [ -n "$val" ] && BUILD_ARGS="$BUILD_ARGS --build-arg $v=$val"
done
# fail the build when a copied list (injected-key whitelist) has drifted
bash "$BUILD_CONTEXT/scripts/check-consistency.sh"
# shellcheck disable=SC2086
docker build $BUILD_ARGS -t "$IMAGE" "$BUILD_CONTEXT"

DNS_ARGS=""
: "${DEVSERVER_DNS:=1.1.1.1,9.9.9.9}"
for d in ${DEVSERVER_DNS//,/ }; do DNS_ARGS="$DNS_ARGS --dns $d"; done
API_PORT_ARGS=""
if [ -n "${DEVSERVER_API_PORT:-}" ]; then
  API_PORT_ARGS="-p ${DEVSERVER_API_BIND:-127.0.0.1}:${DEVSERVER_API_PORT}:7322"
fi
# The build may have taken long enough for a session to start.
deploy_gate "$CONTAINER_NAME" "${DEVSERVER_UID:-0}" "$BUILD_CONTEXT/scripts/deploy-lib.sh"
# shellcheck disable=SC1091
. "$BUILD_CONTEXT/scripts/lib/deploy-snapshot-guard.sh"
if [ "$UPGRADE_SECOND_LOOK" = 1 ] && [ -n "$DEVSERVER_APPROVED_PLAN" ]; then
  # Approved-plan order after the build: busy check, second snapshot
  # with plan comparison, copy, then the guard and last busy look below.
  deploy_snapshot_busy_second_look "$CONTAINER_NAME" "$DEVSERVER_USER" "$BUILD_CONTEXT" || exit $?
  deploy_snapshot_approved_refresh "$CONTAINER_NAME" "$DEVSERVER_USER" "$BUILD_CONTEXT" \
    "${DEVSERVER_DEPLOY_SNAPSHOT:-}" "$DEVSERVER_APPROVED_PLAN" || exit $?
fi
deploy_snapshot_pre_recreate "$CONTAINER_NAME" "$BUILD_CONTEXT" \
  "${DEVSERVER_DEPLOY_SNAPSHOT:-}" "$DEPLOY_SNAPSHOT_FLAG" || exit $?
if [ "$UPGRADE_SECOND_LOOK" = 1 ]; then
  deploy_snapshot_busy_second_look "$CONTAINER_NAME" "$DEVSERVER_USER" "$BUILD_CONTEXT" || exit $?
  # Renew the upgrade hold after the build and last busy check, right before
  # the old container is removed; a plain deploy.sh never takes a hold.
  deploy_snapshot_renew_upgrade_hold "$CONTAINER_NAME" "$BUILD_CONTEXT" || exit $?
fi
# Set -prev after the last check and right before removing the container, so a
# failed upgrade after the recreate still names the image that was running.
# On the upgrade path the hold must exist even if the container list is stale.
hold_required="$existing_container"
[ "$UPGRADE_SECOND_LOOK" = 1 ] && hold_required=1
deploy_set_previous "$IMAGE" "$hold_required" || exit 1
docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
# shellcheck disable=SC2086
docker run -d --name "$CONTAINER_NAME" --restart always $DNS_ARGS $API_PORT_ARGS \
  -p "$DEVSERVER_PORT:22" \
  -v "$VOLUME_PATH:/config" \
  --env-file "$ENV_PATH" \
  "$IMAGE" >/dev/null
docker ps --format '{{.Names}}\t{{.Ports}}\t{{.Status}}' | grep "^$CONTAINER_NAME"
# prune daemon cache only on request; the older previous-image generation was
# already rotated when -prev was set before the recreate
deploy_prune_cache
deploy_snapshot_post_verify "$CONTAINER_NAME" "${DEVSERVER_USER}" "$BUILD_CONTEXT" \
  "${DEVSERVER_DEPLOY_SNAPSHOT:-}" || exit $?
# upgrade-instance.sh drops the hold only when its whole upgrade exits 0
if [ "$UPGRADE_SECOND_LOOK" != 1 ]; then
  deploy_promote_previous "$IMAGE" "$existing_container" || exit 1
fi
EOS
}

if [ -n "$HOST" ]; then
  echo "==> syncing repo (no secrets) to $HOST:$SRC"
  ssh "$HOST" "mkdir -p '$SRC' '$DEPLOY_DIR/envs'"
  # .env.example ships on purpose (check-consistency whitelist); real .env*
  # files and secrets/ never leave this machine.
  rsync -a --delete --exclude .git --include '.env.example' --exclude '.env*' \
    --exclude secrets/ -e ssh "$DIR/" "$HOST:$SRC/"
  rsync -a -e ssh "$ENV_FILE" "$HOST:$DEPLOY_DIR/envs/"
  ssh "$HOST" "chmod 600 '$DEPLOY_DIR/envs/$ENV_NAME'"
  APPROVED_PLAN_PATH=""
  if [ -n "$APPROVED_PLAN_IN" ]; then
    # Large JSON travels as a file (ADR-0021 decision 7), never argv/env.
    APPROVED_PLAN_PATH="$DEPLOY_DIR/envs/$ENV_NAME.approved-plan"
    rsync -a -e ssh "$APPROVED_PLAN_IN" "$HOST:$APPROVED_PLAN_PATH"
    ssh "$HOST" "chmod 600 '$APPROVED_PLAN_PATH'"
  fi
  echo "==> build + run on $HOST"
  REMOTE_ARGS=""
  for arg in "$DEPLOY_DIR/envs/$ENV_NAME" "$SRC" "$DEVSERVER_VERSION" "$FLAGS" "$VERSION_OVERRIDES_B64" "$KILL_SESSIONS" "$DEPLOY_SNAPSHOT_DIR_IN" "$SNAPSHOT_FLAG" "$ACK_UNREVIVABLE" "$UPGRADE_SECOND_LOOK_IN" "$APPROVED_PLAN_PATH" "$UPGRADE_HOLD_OWNER_IN"; do
    quoted_arg="${arg//\'/\'\\\'\'}"
    REMOTE_ARGS="${REMOTE_ARGS:+$REMOTE_ARGS }'$quoted_arg'"
  done
  build_and_run | ssh "$HOST" "bash -s -- $REMOTE_ARGS"
else
  echo "==> local build + run"
  APPROVED_PLAN_PATH="$APPROVED_PLAN_IN"
  build_and_run | bash -s -- "$ENV_FILE" "$DIR" "$DEVSERVER_VERSION" "$FLAGS" "$VERSION_OVERRIDES_B64" "$KILL_SESSIONS" "$DEPLOY_SNAPSHOT_DIR_IN" "$SNAPSHOT_FLAG" "$ACK_UNREVIVABLE" "$UPGRADE_SECOND_LOOK_IN" "$APPROVED_PLAN_PATH" "$UPGRADE_HOLD_OWNER_IN"
fi
echo "OK: $CONTAINER_NAME on :$DEVSERVER_PORT"
