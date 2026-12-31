#!/usr/bin/env bash
# test-postgres-port-recovery.sh - checks that test-postgres-lifecycle.sh picks
# its temporary port below Linux's default outgoing range and recovers when
# its first chosen port is already in use on 127.0.0.1.
# Skips when PostgreSQL binaries or python3 are unavailable.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-pg-port-recovery.XXXXXX)"
LISTENER_PID=""
cleanup() {
  if [ -n "$LISTENER_PID" ]; then
    kill "$LISTENER_PID" >/dev/null 2>&1 || true
    wait "$LISTENER_PID" >/dev/null 2>&1 || true
  fi
  rm -rf "$FIX"
}
trap cleanup EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

# shellcheck disable=SC1091
. "$DIR/docker/postgres.sh"
PG_BIN="$(postgres_bin_dir)"
if [ -z "$PG_BIN" ] || [ ! -x "$PG_BIN/initdb" ] || [ ! -x "$PG_BIN/pg_ctl" ] \
   || ! command -v python3 >/dev/null 2>&1; then
  skipd "PostgreSQL binaries or python3 unavailable"
  echo
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

# Listen on a free port below 32768 and hold it so the lifecycle test's first
# chosen port is already in use on 127.0.0.1.
python3 - "$FIX/port" <<'PY' &
import os
import random
import socket
import sys

port_file = sys.argv[1]
for _ in range(200):
    port = random.randint(20000, 31999)
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("127.0.0.1", port))
    except OSError:
        sock.close()
        continue
    sock.listen(8)
    tmp = port_file + ".tmp"
    with open(tmp, "w") as handle:
        handle.write(str(port))
    os.replace(tmp, port_file)
    while True:
        try:
            conn, _ = sock.accept()
            conn.close()
        except OSError:
            break
    break
else:
    sys.exit(1)
PY
LISTENER_PID=$!
for _ in $(seq 1 100); do
  [ -s "$FIX/port" ] && break
  kill -0 "$LISTENER_PID" 2>/dev/null || break
  sleep 0.05
done
if [ ! -s "$FIX/port" ]; then
  bad "could not start an occupied-port listener on 127.0.0.1"
  echo
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 1
fi
OCCUPIED="$(cat "$FIX/port")"

out="$(PG_TEST_FIRST_PORT="$OCCUPIED" bash "$DIR/scripts/test-postgres-lifecycle.sh" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && grep -qE '^PASS=[0-9]+ FAIL=0 SKIP=[0-9]+$' <<<"$out"; then
  ok "lifecycle test passes when first chosen port $OCCUPIED is in use on 127.0.0.1"
else
  bad "lifecycle test failed with occupied first port $OCCUPIED (rc=$rc): $(tail -10 <<<"$out" | tr '\n' ' ')"
fi

chosen="$(sed -n 's/^PASS: prepare (test port \([0-9][0-9]*\)) exits 0 on an initialized cluster$/\1/p' <<<"$out" | head -1)"
if [ -n "$chosen" ] && [ "$chosen" -lt 32768 ]; then
  ok "chosen test port is below 32768 ($chosen)"
else
  bad "chosen test port is not below 32768 (got: ${chosen:-none})"
fi
if [ -n "$chosen" ] && [ "$chosen" != "$OCCUPIED" ]; then
  ok "lifecycle test moved off the occupied port ($OCCUPIED -> $chosen)"
else
  bad "lifecycle test did not move off the occupied port (occupied=$OCCUPIED chosen=${chosen:-none})"
fi
if [ -n "$chosen" ] && grep -qE "attempt on port $OCCUPIED failed \(prepare rc=0, start rc=[0-9]+\); retrying on port $chosen" <<<"$out"; then
  ok "lifecycle test retried after the occupied first port and reported the failed attempt"
else
  bad "no retry message for the occupied first port $OCCUPIED -> ${chosen:-none}"
fi

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
