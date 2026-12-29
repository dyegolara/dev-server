#!/usr/bin/env bash
# preview.sh - open an SSH port-forward to a dev-server and the browser.
# Runs on the operator's machine (macOS/Linux), not inside the container.
# The container's `preview <port>` prints the equivalent one-shot command.
#
# Usage: scripts/preview.sh [user@]host <ssh-port> <local-port> [remote-port]
set -euo pipefail

usage="usage: preview.sh [user@]host <ssh-port> <local-port> [remote-port]"
TARGET="${1:?$usage}"
SSH_PORT="${2:?$usage}"
LOCAL="${3:?$usage}"
REMOTE="${4:-$LOCAL}"

open_browser() {
  if command -v open >/dev/null 2>&1; then open "http://localhost:$LOCAL"
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "http://localhost:$LOCAL"
  else echo "open http://localhost:$LOCAL in your browser"; fi
}

if (exec 3<>"/dev/tcp/localhost/$LOCAL") 2>/dev/null; then
  echo "preview.sh: local port $LOCAL is already in use" >&2
  exit 1
fi
echo "==> ssh -N -L $LOCAL:localhost:$REMOTE -p $SSH_PORT $TARGET"
ssh -N -o ExitOnForwardFailure=yes -L "$LOCAL:localhost:$REMOTE" -p "$SSH_PORT" "$TARGET" &
ssh_pid=$!
cleanup() {
  if kill -0 "$ssh_pid" 2>/dev/null; then
    kill "$ssh_pid" 2>/dev/null || true
  fi
  wait "$ssh_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while :; do
  if ! kill -0 "$ssh_pid" 2>/dev/null; then
    wait "$ssh_pid"
    exit $?
  fi
  if (exec 3<>"/dev/tcp/localhost/$LOCAL") 2>/dev/null; then
    break
  fi
  sleep 0.1
done

open_browser
wait "$ssh_pid"
