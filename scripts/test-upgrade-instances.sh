#!/usr/bin/env bash
# test-upgrade-instances.sh - instance names from compose and env files.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-upgrade-instances.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

mkdir -p "$FIX/bin" "$FIX/inst"
cat >"$FIX/bin/docker" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in
  ps) exit 0 ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$FIX/bin/docker"

instances() { # <base>
  UPGRADE_NO_SUDO=1 UPGRADE_INSTANCES_BASE="$1" PATH="$FIX/bin:$PATH" \
    bash -c '. "$1"; upgrade_list_instances' _ "$DIR/scripts/lib/agent-upgrade.sh"
}

# Invented names: compose, .env.<name>-<host>, .env.<name> and .env.example.
: >"$FIX/inst/alpha-compose.yml"
: >"$FIX/inst/.env.alpha-host"
: >"$FIX/inst/.env.alpha"
: >"$FIX/inst/.env.bravo-host"
: >"$FIX/inst/.env.charlie"
: >"$FIX/inst/.env.delta-one"
: >"$FIX/inst/.env.delta-two"
printf 'CONTAINER_NAME=devserver-example\n' >"$FIX/inst/.env.example"

got="$(instances "$FIX/inst")"
want="$(printf '%s\n' alpha bravo charlie delta)"
[ "$got" = "$want" ] \
  && ok "env files map to instance names, merge duplicates and skip .env.example" \
  || bad "instances got=[$got] want=[$want]"

# A compose-only base and an absent base still work and do not duplicate names.
rm -f "$FIX/inst"/.env.*
got="$(instances "$FIX/inst")"
[ "$got" = "alpha" ] \
  && ok "a compose file alone supplies the instance name" \
  || bad "compose-only got=[$got]"

got="$(instances "$FIX/none")"
[ -z "$got" ] \
  && ok "an absent base lists no instances when docker ps is empty" \
  || bad "absent base got=[$got]"

# CONTAINER_NAME from the env file wins over the file name.
mkdir -p "$FIX/diff"
printf '%s\n' 'CONTAINER_NAME=devserver-my-server' >"$FIX/diff/.env.my-server"
got="$(instances "$FIX/diff")"
[ "$got" = "devserver-my-server" ] \
  && ok "CONTAINER_NAME different from the file name wins" \
  || bad "different container got=[$got]"

# Quoted CONTAINER_NAME values are read without the quotes.
mkdir -p "$FIX/quoted"
printf '%s\n' 'CONTAINER_NAME="devserver-quoted"' >"$FIX/quoted/.env.one"
printf '%s\n' "CONTAINER_NAME='devserver-single'" >"$FIX/quoted/.env.two"
got="$(instances "$FIX/quoted")"
want="$(printf '%s\n' devserver-quoted devserver-single | sort -u)"
[ "$got" = "$want" ] \
  && ok "quoted CONTAINER_NAME values are unquoted" \
  || bad "quoted got=[$got] want=[$want]"

# Two files naming the same container list it once.
mkdir -p "$FIX/same"
printf '%s\n' 'CONTAINER_NAME=devserver-shared' >"$FIX/same/.env.one-host"
printf '%s\n' 'CONTAINER_NAME="devserver-shared"' >"$FIX/same/.env.two-host"
got="$(instances "$FIX/same")"
[ "$got" = "devserver-shared" ] \
  && ok "two env files with the same container list it once" \
  || bad "same container got=[$got]"

# Missing CONTAINER_NAME falls back to the file name; the file is never sourced
# and its other values are not printed.
mkdir -p "$FIX/missing"
cat >"$FIX/missing/.env.fallback-host" <<EOS
DEVSERVER_USER=dev
OTHER=\$(touch "$FIX/sourced")
SECRET_VALUE=do-not-print
EOS
got="$(instances "$FIX/missing")"
[ "$got" = "fallback" ] && [ ! -e "$FIX/sourced" ] \
  && ! printf '%s\n' "$got" | grep -q 'do-not-print' \
  && ok "missing CONTAINER_NAME falls back to the file name without sourcing the file" \
  || bad "missing container got=[$got] sourced=$(ls "$FIX/sourced" 2>/dev/null)"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
