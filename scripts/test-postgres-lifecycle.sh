#!/usr/bin/env bash
# test-postgres-lifecycle.sh - exercises the Local Postgres contract (ADR-0009)
# against a real PostgreSQL binary in a temporary data directory:
#   initialize, start, connect, stop, stale pid, major mismatch.
# The cluster lifecycle logic lives in docker/postgres.sh (sourced by the
# entrypoint) so this test drives the same code the image runs, not a copy.
# Skips when no PostgreSQL binaries are available; never touches a live
# cluster (the temporary cluster uses a free port and its own socket dir).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-pg-lifecycle.XXXXXX)"
DOCTOR_DATA=""
DATA=""
cleanup() {
  if [ -n "${PG_BIN:-}" ]; then
    for data in "$DATA" "$DOCTOR_DATA"; do
      if [ -n "$data" ]; then
        "$PG_BIN/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true
      fi
    done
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

if [ -z "$PG_BIN" ] || [ ! -x "$PG_BIN/initdb" ] || [ ! -x "$PG_BIN/pg_ctl" ]; then
  skipd "no PostgreSQL server binaries on this host"
  echo
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

host_5432_occupied() {
  local ipv4=0 ipv6=0
  "$PG_BIN/pg_isready" -h 127.0.0.1 -p 5432 >/dev/null 2>&1 && ipv4=1
  "$PG_BIN/pg_isready" -h ::1 -p 5432 >/dev/null 2>&1 && ipv6=1
  [ "$ipv4" -eq 1 ] || [ "$ipv6" -eq 1 ]
}

if host_5432_occupied; then
  HOST_5432_OCCUPIED=1
else
  HOST_5432_OCCUPIED=0
fi

HOME_FIX="$FIX/home"
DATA="$HOME_FIX/.dev-server/postgres"
SOCK="$FIX/socket"
UID_NOW="$(id -u)"
GID_NOW="$(id -g)"
mkdir -p "$HOME_FIX"
# The dev-user identity, packed through the library's named builder.
postgres_identity DEV_USER_IDENTITY uid="$UID_NOW" gid="$GID_NOW" home="$HOME_FIX"

# Test-only: force the first port candidate to exercise the retry path.
# Ignore a malformed override instead of using it as a port.
FIRST_PORT="${PG_TEST_FIRST_PORT:-}"
if [[ ! "$FIRST_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$FIRST_PORT" -gt 65535 ]; then
  FIRST_PORT=""
fi
# Test ports stay below 32768, outside Linux's default ephemeral range (32768-60999).
free_port() { # [exclude-port]
  local p n
  if [ -n "$FIRST_PORT" ]; then
    printf '%s\n' "$FIRST_PORT"
    return 0
  fi
  for n in $(seq 1 40); do
    p=$((20000 + RANDOM % 12000))
    [ "$p" != "${1:-}" ] || continue
    if ! "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$p" >/dev/null 2>&1 \
       && ! "$PG_BIN/pg_isready" -h ::1 -p "$p" >/dev/null 2>&1 \
       && ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
      printf '%s\n' "$p"; return 0
    fi
  done
  return 1
}
PORT="$(free_port)" || { skipd "no free TCP port for the temporary cluster"; echo; echo "PASS=$pass FAIL=$fail SKIP=$skip"; exit 0; }
FIRST_PORT=""
PGLOG="$DATA/../logs/postgres.log"

prepare() { # [port]
  postgres_prepare "$PG_BIN" "$DATA" "$SOCK" DEV_USER_IDENTITY "${1:-}" >"$FIX/out" 2>&1
}
pg_status() { "$PG_BIN/pg_ctl" -D "$DATA" status >/dev/null 2>&1; }
psql_q() { postgres_query "$PG_BIN/psql" 127.0.0.1 "$PORT" "$1"; }
stop_cluster() { "$PG_BIN/pg_ctl" -D "$DATA" -m fast -w stop >/dev/null 2>&1 || true; }

echo "== initialize: stopped by default, standard port =="
prepare
rc=$?
[ "$rc" -eq 0 ] && ok "prepare exits 0 on a fresh volume" || bad "prepare on fresh volume (rc=$rc): $(cat "$FIX/out")"
[ -s "$DATA/PG_VERSION" ] && ok "cluster initialized in the volume" || bad "PG_VERSION missing"
if pg_status; then
  bad "boot contract: cluster is running after prepare (must stay stopped)"
else
  ok "boot contract: cluster is stopped after prepare"
fi
if [ "$HOST_5432_OCCUPIED" -eq 1 ]; then
  skipd "host 5432 is occupied; stopped-state port assertion skipped"
elif host_5432_occupied; then
  bad "boot contract: a listener appeared on 5432 after the initial check"
else
  ok "boot contract: nothing listens on 5432 after prepare"
fi

echo "== start / connect / stop (documented pg_ctl commands) =="
attempts=0
while :; do
  attempts=$((attempts + 1))
  prepare "$PORT"
  prep_rc=$?
  start_rc=1
  if [ "$prep_rc" -eq 0 ]; then
    "$PG_BIN/pg_ctl" -D "$DATA" -l "$PGLOG" -w -t 30 start >/dev/null 2>&1
    start_rc=$?
  fi
  if [ "$prep_rc" -eq 0 ] && [ "$start_rc" -eq 0 ] && pg_status \
     && "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PORT" >/dev/null 2>&1; then
    break
  fi
  stop_cluster
  [ "$attempts" -lt 5 ] || break
  next_port="$(free_port "$PORT")" || break
  echo "attempt on port $PORT failed (prepare rc=$prep_rc, start rc=$start_rc); retrying on port $next_port"
  PORT="$next_port"
done
[ "$prep_rc" -eq 0 ] && ok "prepare (test port $PORT) exits 0 on an initialized cluster" \
  || bad "prepare on initialized cluster (rc=$prep_rc): $(cat "$FIX/out")"
[ "$start_rc" -eq 0 ] && ok "pg_ctl start" || bad "pg_ctl start (rc=$start_rc): $(tail -3 "$PGLOG" 2>/dev/null)"
pg_status && ok "pg_ctl status reports running" || bad "pg_ctl status after start"
out="$(psql_q 'SHOW port' 2>&1)"
[ "$out" = "$PORT" ] && ok "SHOW port is the prepared port ($PORT), re-asserted at boot" \
  || bad "prepared port (got: $out)"
out="$(psql_q 'SHOW listen_addresses' 2>&1)"
[ "$out" = "localhost" ] && ok "SHOW listen_addresses is localhost" \
  || bad "listen_addresses (got: $out)"
out="$(psql_q 'SHOW unix_socket_directories' 2>&1)"
[ "$out" = "$SOCK" ] && ok "SHOW unix_socket_directories is the managed socket dir" \
  || bad "unix_socket_directories (got: $out)"
out="$(postgres_query "$PG_BIN/psql" "$SOCK" "$PORT" 'SELECT 1' 2>&1)"
[ "$out" = "1" ] && ok "psql connects through the managed socket dir via the shared one-shot query" \
  || bad "socket connection (got: $out)"
out="$(psql_q 'SHOW password_encryption' 2>&1)"
[ "$out" = "scram-sha-256" ] && ok "SHOW password_encryption is scram-sha-256" \
  || bad "password_encryption (got: $out)"
out="$(psql_q 'SELECT 1' 2>&1)"
[ "$out" = "1" ] && ok "postgres/postgres connects on 127.0.0.1:$PORT" \
  || bad "postgres login (got: $out)"
out="$(psql_q "SELECT 1 FROM pg_available_extensions WHERE name = 'uuid-ossp'" 2>&1)"
[ "$out" = "1" ] && ok "uuid-ossp is available" || bad "uuid-ossp availability (got: $out)"
if [ "$HOST_5432_OCCUPIED" -eq 1 ]; then
  skipd "host 5432 is occupied; temporary-port exclusivity assertion skipped"
elif host_5432_occupied; then
  bad "temporary-port exclusivity: a listener appeared on 5432 after the initial check"
else
  ok "the cluster listens on $PORT only; default 5432 is not listening"
fi
"$PG_BIN/pg_ctl" -D "$DATA" -m fast -w stop >/dev/null 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "pg_ctl stop" || bad "pg_ctl stop (rc=$rc)"
pg_status && bad "cluster still running after stop" || ok "cluster stopped after pg_ctl stop"

echo "== stale postmaster.pid =="
printf '999999\n%s\n5432\n/tmp\n127.0.0.1\n' "$DATA" > "$DATA/postmaster.pid"
prepare "$PORT"
rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$DATA/postmaster.pid" ] && grep -q "cleared a stale postgres postmaster.pid" "$FIX/out"; then
  ok "stale postmaster.pid cleared when the cluster is stopped"
else
  bad "stale pid cleanup (rc=$rc, pid exists=$([ -e "$DATA/postmaster.pid" ] && echo yes || echo no)): $(cat "$FIX/out")"
fi

echo "== a running cluster is not clobbered =="
"$PG_BIN/pg_ctl" -D "$DATA" -l "$PGLOG" -w -t 30 start >/dev/null 2>&1
pid_before="$(cat "$DATA/postmaster.pid" 2>/dev/null | head -1)"
prepare "$PORT"
rc=$?
pid_after="$(cat "$DATA/postmaster.pid" 2>/dev/null | head -1)"
if [ "$rc" -eq 0 ] && [ -n "$pid_before" ] && [ "$pid_before" = "$pid_after" ] && psql_q 'SELECT 1' >/dev/null 2>&1; then
  ok "prepare leaves a running cluster and its postmaster.pid untouched"
else
  bad "running-cluster prepare (rc=$rc, pid $pid_before -> $pid_after): $(cat "$FIX/out")"
fi
stop_cluster

echo "== major mismatch =="
pg_major="$(postgres_cluster_version "$DATA")"
bad_major=$((pg_major - 1))
[ "$bad_major" -ge 9 ] || bad_major=9
printf '%s\n' "$bad_major" > "$DATA/PG_VERSION"
prepare "$PORT"
rc=$?
if [ "$rc" -eq 3 ] && grep -q "v$bad_major" "$FIX/out" && grep -q "not start" "$FIX/out"; then
  ok "major-mismatched cluster is refused with a named warning"
else
  bad "major mismatch (rc=$rc): $(cat "$FIX/out")"
fi
[ "$(cat "$DATA/PG_VERSION")" = "$bad_major" ] && ok "mismatched data directory is left untouched" \
  || bad "mismatched PG_VERSION was rewritten"
printf '%s\n' "$pg_major" > "$DATA/PG_VERSION"
prepare "$PORT"
rc=$?
[ "$rc" -eq 0 ] && ok "matching cluster prepares again after the mismatch is removed" \
  || bad "prepare after mismatch removed (rc=$rc): $(cat "$FIX/out")"

echo "== a non-empty, uninitialized directory =="
BADDATA="$FIX/bad/postgres"
mkdir -p "$BADDATA"
printf 'user file\n' > "$BADDATA/keep.txt"
postgres_prepare "$PG_BIN" "$BADDATA" "$SOCK" DEV_USER_IDENTITY "$PORT" >"$FIX/out" 2>&1
rc=$?
if [ "$rc" -eq 4 ] && [ -f "$BADDATA/keep.txt" ] && [ ! -e "$BADDATA/PG_VERSION" ]; then
  ok "a non-empty uninitialized directory is refused and left untouched"
else
  bad "non-empty directory (rc=$rc): $(cat "$FIX/out")"
fi

echo "== doctor contract: not installed vs installed but stopped vs running =="
doctor_harness_build "$FIX/doctor-pg.sh" --section postgres \
  || bad "postgres section harness build failed"

# The stopped-cluster contract: the binaries and the volume cluster are
# OK, reachability is WARN (the expected stopped state), and neither the login
# nor uuid-ossp is a hard check while stopped. Both stopped cases below drive
# their own Doctor invocation and share this verdict.
assert_stopped_cluster() { # <case label> <exit status> <doctor output>
  local label="$1" rc="$2" out="$3"
  if [ "$rc" -eq 0 ] \
     && grep -q "OK    postgres server installed" <<<"$out" \
     && grep -q "OK    postgres cluster in the volume" <<<"$out" \
     && grep -q "WARN  postgres reachable" <<<"$out" \
     && ! grep -q "postgres login" <<<"$out" \
     && ! grep -q "uuid-ossp" <<<"$out"; then
    ok "$label"
  else
    bad "doctor $label (rc=$rc): $out"
  fi
}

if [ "$HOST_5432_OCCUPIED" -eq 0 ]; then
  STOPHOME="$FIX/doctor-stopped"
  mkdir -p "$STOPHOME/.dev-server/postgres"
  printf '%s\n' "$(postgres_cluster_version "$DATA")" > "$STOPHOME/.dev-server/postgres/PG_VERSION"
  out="$(HOME_DIR="$STOPHOME" pg_bin="$PG_BIN" bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  assert_stopped_cluster \
    "stopped cluster: installed + initialized OK, reachability WARN, no login/uuid-ossp checks" \
    "$rc" "$out"

  # This fixture models a library-less invocation: the override points at a
  # nonexistent path, so Doctor cannot resolve the versioned tree and must find
  # the bare binary names on PATH. A real pre-contract image exits 2 at SCOPE in
  # the full run; the --section seam this test drives skips that gate, so the
  # stop/installation fallback can be exercised on its own.
  out="$(HOME_DIR="$STOPHOME" pg_bin= postgres_lib="$FIX/no-postgres/postgres.sh" \
    PATH="$PG_BIN:$PATH" bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  assert_stopped_cluster \
    "stopped cluster without pg_bin: PATH binaries report installed + stopped WARN" \
    "$rc" "$out"

  # The same absent install through the PATH fallback: no versioned pg_bin and
  # no PostgreSQL binary on PATH. The server is MISSING, not a stopped cluster.
  NO_PG_PATH="$FIX/no-pg-path"
  mkdir -p "$NO_PG_PATH"
  ln -s "$(command -v bash)" "$NO_PG_PATH/bash"
  out="$(HOME_DIR="$STOPHOME" pg_bin= postgres_lib="$FIX/no-postgres/postgres.sh" \
    PATH="$NO_PG_PATH" bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING postgres server installed" \
     && echo "$out" | grep -q "OK    postgres cluster in the volume" \
     && ! echo "$out" | grep -q "WARN  postgres reachable"; then
    ok "absent from PATH: server is MISSING (not confused with stopped)"
  else
    bad "doctor PATH-fallback absent case (rc=$rc): $out"
  fi

  out="$(HOME_DIR="$FIX/doctor-absent" pg_bin="$FIX/no-postgres" bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING postgres server installed" \
     && echo "$out" | grep -q "MISSING postgres cluster in the volume"; then
    ok "absent install: server and cluster are MISSING (not confused with stopped)"
  else
    bad "doctor absent-install case (rc=$rc): $out"
  fi
else
  skipd "host 5432 is occupied; stopped-cluster Doctor fixtures skipped"
fi

if [ "$HOST_5432_OCCUPIED" -eq 0 ]; then
  DOCTOR_HOME="$FIX/doctor-running"
  DOCTOR_DATA="$DOCTOR_HOME/.dev-server/postgres"
  mkdir -p "$DOCTOR_HOME"
  postgres_prepare "$PG_BIN" "$DOCTOR_DATA" "$FIX/doctor-socket" DEV_USER_IDENTITY >/dev/null 2>&1
  "$PG_BIN/pg_ctl" -D "$DOCTOR_DATA" -l "$DOCTOR_HOME/postgres.log" -w -t 30 start >/dev/null 2>&1
  out="$(HOME_DIR="$DOCTOR_HOME" pg_bin="$PG_BIN" bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    postgres reachable" \
     && echo "$out" | grep -q "OK    postgres login postgres (trust)" \
     && echo "$out" | grep -q "OK    postgres uuid-ossp extension available"; then
    ok "running cluster: reachability, login and uuid-ossp are hard checks"
  else
    bad "doctor running-cluster case (rc=$rc): $out"
  fi
  out="$(HOME_DIR="$DOCTOR_HOME" pg_bin="$PG_BIN" postgres_lib="$FIX/no-postgres/postgres.sh" \
    bash "$FIX/doctor-pg.sh" 2>&1)"; rc=$?
  "$PG_BIN/pg_ctl" -D "$DOCTOR_DATA" -m fast -w stop >/dev/null 2>&1 || true
  DOCTOR_DATA=""
  if [ "$rc" -ne 0 ] \
     && echo "$out" | grep -q "MISSING postgres query library at $FIX/no-postgres/postgres.sh" \
     && echo "$out" | grep -q "SKIP  postgres login postgres (trust)" \
     && echo "$out" | grep -q "SKIP  postgres uuid-ossp extension available" \
     && ! echo "$out" | grep -q "MISSING postgres login" \
     && ! echo "$out" | grep -q "MISSING postgres uuid-ossp"; then
    ok "running cluster without query library: MISSING library, login/uuid-ossp SKIP (no false cluster MISSING)"
  else
    bad "doctor running-cluster missing-library case (rc=$rc): $out"
  fi
else
  skipd "host 5432 is occupied; running-cluster Doctor fixtures skipped"
fi

echo "== operator contract: no alias, no opt-out, no auto-start, no boot-time creation =="
for f in "$DIR/entrypoint.sh" "$DIR/Dockerfile" "$DIR/docker-compose.yml" "$DIR/.env.example"; do
  if grep -qE '5454|socat|DEVSERVER_POSTGRES' "$f"; then
    bad "$(basename "$f") still carries the provisional alias/opt-out contract"
  else
    ok "$(basename "$f") carries no 5454 alias, socat or DEVSERVER_POSTGRES* variable"
  fi
done

# Boot contract through cluster behavior (ADR-0009): the entrypoint's boot
# calls postgres_prepare, the same library call this test drives. The
# initialize case above asserts that call leaves the cluster stopped; here a
# fresh prepare must also leave only initdb's roles and databases -- no boot
# step creates a role or database.
prepare "$PORT"
rc=$?
[ "$rc" -eq 0 ] && ok "the boot prepare exits 0 on an initialized cluster" \
  || bad "the boot prepare failed (rc=$rc): $(cat "$FIX/out")"
"$PG_BIN/pg_ctl" -D "$DATA" -l "$PGLOG" -w -t 30 start >/dev/null 2>&1
start_rc=$?
[ "$start_rc" -eq 0 ] && ok "pg_ctl start after the boot prepare" \
  || bad "pg_ctl start after the boot prepare failed (rc=$start_rc): $(tail -3 "$PGLOG" 2>/dev/null)"
# initdb creates one superuser role (postgres) and the postgres, template0 and
# template1 databases; PostgreSQL's own system roles are pg_-prefixed.
if [ "$start_rc" -eq 0 ]; then
  out="$(psql_q "SELECT rolname FROM pg_roles WHERE rolname !~ '^pg_' ORDER BY 1" 2>&1)"
  if [ "$out" = "postgres" ]; then
    ok "the boot-prepared cluster has only initdb's role (postgres)"
  else
    bad "the boot-prepared cluster's role listing differs from initdb's defaults (got: $out)"
  fi
  out="$(psql_q "SELECT datname FROM pg_database ORDER BY 1" 2>&1)"
  if [ "$out" = $'postgres\ntemplate0\ntemplate1' ]; then
    ok "the boot-prepared cluster has only initdb's databases (postgres, template0, template1)"
  else
    bad "the boot-prepared cluster's database listing differs from initdb's defaults (got: $out)"
  fi
fi
stop_cluster

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
