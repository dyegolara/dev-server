#!/usr/bin/env bash
# deploy-from-inspect.sh <env-file> - recreate a container from its own
# `docker inspect`, with no `docker build` and no `docker tag`.
# The throwaway Docker test runs it as upgrade-instance.sh's UPGRADE_DEPLOY_CMD.
# The recreate sits between the same snapshot guard and post-recreate N/N check
# deploy.sh calls, so it exits 0, 50 (guard refused) or 51 (N/N mismatch) like
# deploy.sh. It writes only the saved inspect, under DEPLOY_DIR.
set -euo pipefail

ENV_FILE="${1:?usage: deploy-from-inspect.sh <env-file>}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"

# Same rule as deploy.sh: the ack and the snapshot dir come from the caller,
# never from a line in the env file.
readonly ACK_UNREVIVABLE="${DEVSERVER_ACK_UNREVIVABLE:-}"
readonly SNAPSHOT_DIR_IN="${DEVSERVER_DEPLOY_SNAPSHOT:-}"
# Same rule as deploy.sh: only upgrade-instance.sh sets this; the env file
# cannot turn the snapshot guard's post-recreate N/N on or off.
readonly UPGRADE_SECOND_LOOK_IN="${DEVSERVER_UPGRADE_SECOND_LOOK:-}"
unset DEVSERVER_UPGRADE_SECOND_LOOK
: "${DEPLOY_DIR:?deploy-from-inspect.sh: set DEPLOY_DIR; the saved inspect is written there}"

set -a; . "$ENV_FILE"; set +a
: "${CONTAINER_NAME:?missing in $ENV_FILE}"
: "${DEVSERVER_USER:?missing in $ENV_FILE}"
export DEVSERVER_ACK_UNREVIVABLE="$ACK_UNREVIVABLE"
export DEVSERVER_DEPLOY_SNAPSHOT="$SNAPSHOT_DIR_IN"
UPGRADE_SECOND_LOOK="$UPGRADE_SECOND_LOOK_IN"
export UPGRADE_SECOND_LOOK

# shellcheck disable=SC1091
. "$DIR/scripts/lib/deploy-snapshot-guard.sh"

deploy_snapshot_pre_recreate "$CONTAINER_NAME" "$DIR" "$DEVSERVER_DEPLOY_SNAPSHOT" 0 || exit $?

mkdir -p "$DEPLOY_DIR"
spec="$DEPLOY_DIR/$CONTAINER_NAME.inspect.json"
docker inspect "$CONTAINER_NAME" >"$spec"

# docker run arguments that rebuild the container from the saved inspect:
# name, env, mounts, restart policy, ports, then the image by id with the
# container's own entrypoint and command.
mapfile -d '' run_args < <(python3 - "$spec" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))[0]
cfg = c.get("Config") or {}
host = c.get("HostConfig") or {}
out = ["--name", c["Name"].lstrip("/")]
for e in cfg.get("Env") or []:
    out += ["-e", e]
for m in c.get("Mounts") or []:
    src = m.get("Name") if m.get("Type") == "volume" else m.get("Source")
    spec = "%s:%s" % (src, m["Destination"])
    if m.get("RW") is False:
        spec += ":ro"
    out += ["-v", spec]
restart = (host.get("RestartPolicy") or {}).get("Name") or ""
if restart not in ("", "no"):
    out += ["--restart", restart]
for port, binds in (host.get("PortBindings") or {}).items():
    for b in binds or []:
        hp = b.get("HostPort") or ""
        ip = b.get("HostIp") or ""
        out += ["-p", "%s%s:%s" % (ip + ":" if ip else "", hp, port)]
entry = cfg.get("Entrypoint") or []
if entry:
    out += ["--entrypoint", entry[0]]
out.append(c["Image"])
out += entry[1:] + (cfg.get("Cmd") or [])
sys.stdout.write("\0".join(out) + "\0")
PY
)
[ "${#run_args[@]}" -gt 0 ] || { echo "deploy: cannot read $spec" >&2; exit 1; }

docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
docker run -d "${run_args[@]}" >/dev/null
echo "deploy: recreated $CONTAINER_NAME from $spec (no build, no tag)"

if [ -n "${UPGRADE_DOCKER_TEST_POST_RECREATE_BOOT:-}" ]; then
  # Only scripts/test-upgrade-docker.sh sets this for throwaway hc cores (ADR-0016).
  bash -c "$UPGRADE_DOCKER_TEST_POST_RECREATE_BOOT"
fi

deploy_snapshot_post_verify "$CONTAINER_NAME" "$DEVSERVER_USER" "$DIR" \
  "${DEVSERVER_DEPLOY_SNAPSHOT:-}" || exit $?
echo "OK: $CONTAINER_NAME"
