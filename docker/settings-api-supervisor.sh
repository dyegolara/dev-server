#!/usr/bin/env bash
# settings-api-supervisor - keep the single Node settings API process alive.
# Test overrides are CLI flags only; production starts it with no arguments,
# so values in the deploy env-file cannot change the command or pid path.
set -u
umask 077

NODE_BIN="node"
SERVER="/usr/local/lib/dev-server/settings-api/server.mjs"
PID_FILE="/run/dev-server/settings-api.pid"
RESTART_DELAY="1"
SERVER_ARGS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --node|--server|--pid-file|--restart-delay)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "settings-api-supervisor: missing value for $1" >&2
        exit 2
      fi
      case "$1" in
        --node) NODE_BIN="$2" ;;
        --server) SERVER="$2" ;;
        --pid-file) PID_FILE="$2" ;;
        --restart-delay) RESTART_DELAY="$2" ;;
      esac
      shift 2
      ;;
    --)
      shift
      SERVER_ARGS=("$@")
      break
      ;;
    *)
      echo "settings-api-supervisor: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

PID_DIR="$(dirname "$PID_FILE")"
mkdir -p "$PID_DIR"
chmod 700 "$PID_DIR" 2>/dev/null || true
if [ "$(id -u)" -eq 0 ]; then
  chown root:root "$PID_DIR" 2>/dev/null || true
fi

child=""
stopping=0

cleanup() {
  stopping=1
  if [ -n "$child" ] && kill -0 "$child" 2>/dev/null; then
    kill "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  exit 0
}
trap cleanup TERM INT

while [ "$stopping" -eq 0 ]; do
  "$NODE_BIN" "$SERVER" "${SERVER_ARGS[@]}" &
  child=$!
  printf '%s\n' "$child" > "$PID_FILE"
  chmod 600 "$PID_FILE"
  if [ "$(id -u)" -eq 0 ]; then
    chown root:root "$PID_FILE" 2>/dev/null || true
  fi
  wait "$child"
  rc=$?
  child=""
  [ "$stopping" -eq 1 ] && break
  echo "[settings-api-supervisor] API process exited (status $rc); restarting" >&2
  sleep "$RESTART_DELAY"
done
