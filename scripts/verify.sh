#!/usr/bin/env bash
# verify.sh - validates a live dev-server. Usage: ./scripts/verify.sh [user@host] <port> [user]
set -euo pipefail
HOST="${1:?usage: verify.sh [user@host] <port> [user]}"
PORT="${2:?}"
USER_NAME="${3:?}"
SSH_TARGET="$USER_NAME@${HOST#*@}"
PORT_ARG="-p $PORT"
KEYOPT="${KEYFILE:+-i $KEYFILE}"
DIR="$(cd "$(dirname "$0")" && pwd)"

echo "==> $SSH_TARGET $PORT_ARG"
# the payload is repo-local: doctor.sh travels with the checkout (deploy.sh
# rsyncs the whole repo). Fail with the missing path instead of a raw cat error.
for f in "$DIR/extract-agent-keys.sh" "$DIR/../docker/doctor.sh"; do
  [ -r "$f" ] || { echo "ERROR: missing payload file: $f (run from a repo checkout)" >&2; exit 1; }
done
# the remote payload embeds the canonical injected-key extractor (the shell
# parser for the whitelist; the consistency check uses the same file against
# the repo copy and parity tests pin the JS boot reader to it)
# shellcheck disable=SC2086
{
  cat "$DIR/extract-agent-keys.sh"
  # the runtime-contract payload: one shared file, two entry points (ADR-0004).
  # Piped over SSH here; baked on the PATH as `doctor` in the image. The
  # shebang of doctor.sh is a comment to the remote bash - harmless.
  cat "$DIR/../docker/doctor.sh"
} | ssh $PORT_ARG $KEYOPT -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$SSH_TARGET" bash -s
echo "==> verify OK"
