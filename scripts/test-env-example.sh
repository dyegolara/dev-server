#!/usr/bin/env bash
# test-env-example.sh - .env.example must not put a comment after a value.
# scripts/deploy.sh sources the file, so bash drops an inline comment, but
# Docker's --env-file keeps everything after `=` as part of the value and the
# container receives the comment. The check fails on any assignment line,
# active or commented out, with a `#` after its value, and ignores prose
# comment lines. Runs the real .env.example and synthetic fixtures.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-env-example.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

check_env_example() { # <file>
  awk '
    {
      orig = $0
      s = orig
      sub(/^[ \t]+/, "", s)
      if (s ~ /^#/) {
        s = substr(s, 2)
        sub(/^[ \t]+/, "", s)
      }
      if (s !~ /^[A-Za-z_][A-Za-z0-9_]*=/) next
      eq = index(s, "=")
      val = substr(s, eq + 1)
      if (index(val, "#") > 0) {
        printf "%d:%s\n", NR, orig
        bad = 1
      }
    }
    END { if (bad) exit 1 }
  ' "$1"
}

expect_result() { # <label> <file> <want-failure: 0|1>
  local label="$1" file="$2" want="$3" out rc good=0
  out="$(check_env_example "$file" 2>&1)"; rc=$?
  if [ "$want" -eq 0 ]; then
    [ "$rc" -eq 0 ] && good=1
  else
    [ "$rc" -ne 0 ] && good=1
  fi
  if [ "$good" -eq 1 ]; then
    ok "$label"
  else
    bad "$label"
    printf '%s\n' "$out"
  fi
}

cat > "$FIX/clean.env" <<'EOF'
# Prose comments can name assignments without being one:
# Override a single build with e.g. NODE_VERSION=25.0.0 ./scripts/deploy.sh <env> <host>
# Comment above a commented-out assignment.
# DEVSERVER_IMAGE=dev-server-<name>
CONTAINER_NAME=devserver-<name>
DEVSERVER_PORT=2222
DEVSERVER_AUTHORIZED_KEYS_B64=
EOF
expect_result "clean fixture passes" "$FIX/clean.env" 0

cat > "$FIX/active.env" <<'EOF'
DEVSERVER_PORT=2222              # host SSH port
EOF
expect_result "active assignment with a trailing comment fails" "$FIX/active.env" 1

cat > "$FIX/commented.env" <<'EOF'
# DEVSERVER_PORT=2222            # host SSH port
EOF
expect_result "commented-out assignment with a trailing comment fails" "$FIX/commented.env" 1

cat > "$FIX/prose.env" <<'EOF'
# Override a single build with e.g. NODE_VERSION=25.0.0 ./scripts/deploy.sh <env> <host>
EOF
expect_result "prose comment naming an assignment passes" "$FIX/prose.env" 0

expect_result ".env.example has no comment after any assignment value" "$DIR/.env.example" 0

composed="$FIX/composed.env"
while IFS= read -r line; do
  case "$line" in
    CONTAINER_NAME=*) printf '%s\n' 'CONTAINER_NAME=my-server' ;;
    DEVSERVER_USER=*) printf '%s\n' 'DEVSERVER_USER=ana' ;;
    DEVSERVER_PORT=*) printf '%s\n' 'DEVSERVER_PORT=2222' ;;
    VOLUME_PATH=*) printf '%s\n' 'VOLUME_PATH=/srv/dev-server/ana' ;;
    DEVSERVER_AUTHORIZED_KEYS_B64=*) printf '%s\n' 'DEVSERVER_AUTHORIZED_KEYS_B64=c3NoLWVkMjU1MTk=' ;;
    *) printf '%s\n' "$line" ;;
  esac
done < "$DIR/.env.example" > "$composed"
expect_result "a copy with the five quick start values changed has no # in any value" "$composed" 0

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
