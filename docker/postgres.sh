#!/usr/bin/env bash
# Local Postgres cluster lifecycle (ADR-0009).
#
# The binaries are Initial state (the image); the cluster and its data are
# Recoverable state (the volume). This library only *prepares* the cluster --
# it never starts the server. A project or an agent starts it on demand with
# the documented pg_ctl commands in the environment AGENTS.md.
#
# Sourced by entrypoint.sh and exercised by scripts/test-postgres-lifecycle.sh
# (one implementation, not a copy).
#
# The dev-user identity travels through this API as one record, passed by name
# (a bash nameref). postgres_identity packs it once from named fields
# (uid=..., gid=..., home=...), so the field set is stated in one place and no
# caller depends on a field order. The record is read only at the boundaries
# that need the primitives as primitives: the privileged drop
# (postgres_run_as/postgres_exec_as) and filesystem ownership (postgres_own).

# postgres_identity <name> uid=<uid> gid=<gid> home=<path>
# The identity record's only pack site.
postgres_identity() {
  local name="$1" uid="" gid="" home=""
  shift
  local field
  for field in "$@"; do
    case "$field" in
      uid=*) uid="${field#*=}" ;;
      gid=*) gid="${field#*=}" ;;
      home=*) home="${field#*=}" ;;
      *) echo "postgres_identity: unknown field '$field' (want uid=, gid=, home=)" >&2; return 2 ;;
    esac
  done
  if [ -z "$uid" ] || [ -z "$gid" ] || [ -z "$home" ]; then
    echo "postgres_identity: uid=, gid= and home= are required" >&2
    return 2
  fi
  declare -gA "$name"
  local -n identity="$name"
  identity=([uid]="$uid" [gid]="$gid" [home]="$home")
}

postgres_bin_dir() {
  # Latest PostgreSQL major the image ships, Debian's versioned tree.
  ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1 || true
}

postgres_cluster_version() {
  [ -s "$1/PG_VERSION" ] && cat "$1/PG_VERSION"
}

# postgres_query <psql-binary> <host> <port> <query>
# The one-shot query both doctor and the lifecycle test use: the documented
# postgres/postgres login, tuple-only output. The binary, host and port stay
# the caller's (Doctor resolves the image tree or PATH and queries loopback;
# the lifecycle test drives its temporary cluster over loopback or through the
# managed socket dir).
postgres_query() {
  env PGPASSWORD=postgres "$1" -h "$2" -p "$3" -U postgres -d postgres -Atqc "$4"
}

# Builds the privilege-drop prefix for an identity into the named array.
_postgres_run_as_prefix() {
  local out_name="$1" identity_name="$2"
  local -n _prefix="$out_name"
  local -n run_identity="$identity_name"
  local uid="${run_identity[uid]}" gid="${run_identity[gid]}" home="${run_identity[home]}"
  if [ "$(id -u)" -eq 0 ]; then
    _prefix=(setpriv --reuid="$uid" --regid="$gid" --clear-groups env HOME="$home")
  else
    _prefix=(env HOME="$home")
  fi
}

# postgres_run_as <identity> <command...>
# As root (the container boot) drop to the dev user, exactly as the rest of the
# entrypoint does. As that user already (the lifecycle test), run directly.
postgres_run_as() {
  local identity_name="$1"
  shift
  local -a prefix=()
  _postgres_run_as_prefix prefix "$identity_name"
  "${prefix[@]}" "$@"
}

# postgres_exec_as <identity> <command...>
# postgres_run_as for a long-lived child: exec the dropped command so no
# parent stays behind holding the caller's environment.
postgres_exec_as() {
  local identity_name="$1"
  shift
  local -a prefix=()
  _postgres_run_as_prefix prefix "$identity_name"
  exec "${prefix[@]}" "$@"
}

# postgres_own <path> <identity>
# The filesystem-ownership boundary: as root (the container boot) hand the path
# to the dev user; as that user already (the lifecycle test) it is already
# theirs. The identity record is unpacked here, and only here, for ownership.
postgres_own() {
  local path="$1" identity_name="$2" flags="${3:-}"
  [ "$(id -u)" -eq 0 ] || return 0
  local -n own_identity="$identity_name"
  if [ "$flags" = -R ]; then
    chown -R "${own_identity[uid]}:${own_identity[gid]}" "$path" 2>/dev/null || true
  else
    chown "${own_identity[uid]}:${own_identity[gid]}" "$path"
  fi
}

postgres_mkdir() {
  # postgres_mkdir <path> <mode> <identity>
  local path="$1" mode="$2" identity_name="$3"
  if [ "$(id -u)" -eq 0 ]; then
    install -d -m "$mode" "$path"
  else
    mkdir -p "$path"
    chmod "$mode" "$path"
  fi
  postgres_own "$path" "$identity_name"
}

# postgres_prepare <bindir> <data> <sockdir> <identity> [port]
#
# Returns:
#   0  cluster ready (initialized, managed settings written, stale pid cleared)
#   3  data directory belongs to another major (refused, untouched)
#   4  data directory is neither empty nor an initialized cluster (untouched)
#   5  initdb failed
#   6  no usable PostgreSQL binaries
# The server is never started.
postgres_prepare() {
  local bindir="$1" data="$2" sockdir="$3" identity_name="$4" port="${5:-5432}"
  [ -n "$bindir" ] && [ -x "$bindir/initdb" ] && [ -x "$bindir/pg_ctl" ] || return 6

  local parent logdir logfile version major
  parent="$(dirname "$data")"
  logdir="$parent/logs"
  logfile="$logdir/postgres-initdb.log"
  postgres_mkdir "$parent" 700 "$identity_name"
  postgres_mkdir "$logdir" 700 "$identity_name"
  postgres_mkdir "$data" 700 "$identity_name"
  # Debian clients (bare `psql`) look in the standard socket directory;
  # /var/run is tmpfs and is recreated by the container.
  postgres_mkdir "$sockdir" 2775 "$identity_name"

  version="$(postgres_cluster_version "$data")"
  major="$(basename "$(dirname "$bindir")")"
  if [ -n "$version" ] && [ "$version" != "$major" ]; then
    echo "WARN: postgres data is v$version but the image ships v$major; not starting (dump/restore needed)" >&2
    return 3
  fi
  if [ -z "$version" ] && [ -n "$(ls -A "$data" 2>/dev/null)" ]; then
    echo "WARN: $data is neither empty nor an initialized cluster; leaving it untouched" >&2
    return 4
  fi

  if [ -z "$version" ]; then
    if ! postgres_run_as "$identity_name" "$bindir/initdb" -D "$data" -U postgres \
           --auth-local=trust --auth-host=trust --encoding=UTF8 --locale=C.UTF-8 \
         >/dev/null 2>"$logfile"; then
      echo "WARN: postgres initdb failed (see $logfile)" >&2
      return 5
    fi
    echo "initialized postgres cluster in $data"
  fi

  # Managed settings: re-asserted at every boot through one included file, so
  # the cluster's own postgresql.conf is never rewritten; only the managed
  # include line is appended (ADR-0009).
  if ! grep -qF "include_if_exists = 'dev-server.conf'" "$data/postgresql.conf" 2>/dev/null; then
    printf "\n# dev-server managed settings\ninclude_if_exists = 'dev-server.conf'\n" >> "$data/postgresql.conf"
  fi
  cat > "$data/dev-server.conf" <<EOF
# Generated by dev-server at boot; edits are lost. (ADR-0009)
listen_addresses = 'localhost'
port = $port
unix_socket_directories = '$sockdir'
password_encryption = 'scram-sha-256'
EOF
  postgres_own "$data/dev-server.conf" "$identity_name"

  # A container recreation leaves the previous postmaster.pid behind; its PID
  # may even be reused in the new namespace, so clear it only when pg_ctl says
  # the cluster is not running.
  if [ -f "$data/postmaster.pid" ] && ! postgres_run_as "$identity_name" \
       "$bindir/pg_ctl" -D "$data" status >/dev/null 2>&1; then
    rm -f "$data/postmaster.pid"
    echo "cleared a stale postgres postmaster.pid"
  fi
  return 0
}
