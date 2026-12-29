#!/usr/bin/env bash
# test-sshd-doctor.sh - doctor --section sshd against fixture sshd and configs.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-sshd-doctor.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

doctor_harness_build "$FIX/harness.sh" --section sshd \
  || bad "harness build failed"

mkdir -p "$FIX/bin" "$FIX/nosudo" "$FIX/config/ro" "$FIX/config/ok" "$FIX/config/yes"
chmod 000 "$FIX/config/ro"

write_fake_sshd() {
  local dest="$1" passwordauthentication="$2" on_minus_T="${3:-success}"
  cat >"$dest" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-T" ]; then
  printf 'passwordauthentication %s\n' "$passwordauthentication"
  case "$on_minus_T" in
    nonzero) exit 1 ;;
  esac
  exit 0
fi
exit 1
EOF
  chmod +x "$dest"
}

write_fake_sshd "$FIX/bin/sshd" no
write_fake_sshd "$FIX/bin/sshd-yes" yes
write_fake_sshd "$FIX/bin/sshd-fail" no nonzero

cat >"$FIX/nosudo/sudo" <<'EOF'
#!/bin/sh
if [ "$1" = "-n" ]; then
  shift
  exec "$@"
fi
exit 1
EOF
chmod +x "$FIX/nosudo/sudo"

printf '%s\n' 'PasswordAuthentication no' >"$FIX/config/ok/99-devserver.conf"
chmod 644 "$FIX/config/ok/99-devserver.conf"
printf '%s\n' 'PasswordAuthentication yes' >"$FIX/config/yes/99-devserver.conf"
chmod 644 "$FIX/config/yes/99-devserver.conf"

run_sshd_section() {
  HOME_DIR="${HOME_DIR:-/tmp}" \
  PATH="$FIX/nosudo:/usr/bin:/bin" \
  DOCTOR_SSHD_BIN="$1" \
  DOCTOR_SSHD_CONFIG_DIR="${2:-$FIX/config/ro}" \
  bash "$FIX/harness.sh" 2>&1
}

out="$(run_sshd_section "$FIX/bin/sshd")"; rc=$?
echo "$out" | grep -q 'OK    password auth off' && [ "$rc" -eq 0 ] \
  && ok "fake sshd -T says no -> OK exit 0" \
  || bad "sshd no (rc=$rc): $out"

out="$(run_sshd_section "$FIX/bin/sshd-yes")"; rc=$?
echo "$out" | grep -q 'MISSING password auth off' && [ "$rc" -eq 1 ] \
  && ok "fake sshd -T says yes -> MISSING exit 1" \
  || bad "sshd yes (rc=$rc): $out"

out="$(run_sshd_section "$FIX/bin/sshd-fail" "$FIX/config/ro")"; rc=$?
echo "$out" | grep -q 'SKIP  password auth off (sshd config not readable as ' && [ "$rc" -eq 0 ] \
  && ok "sshd fails and drop-in dir unreadable -> SKIP exit 0" \
  || bad "sshd fail unreadable (rc=$rc): $out"

out="$(run_sshd_section "$FIX/bin/sshd-fail" "$FIX/config/ok")"; rc=$?
echo "$out" | grep -q 'OK    password auth off' && [ "$rc" -eq 0 ] \
  && ok "sshd fails and readable drop-in disables passwords -> OK exit 0" \
  || bad "sshd fail readable drop-in (rc=$rc): $out"

out="$(run_sshd_section "$FIX/bin/sshd-fail" "$FIX/config/yes")"; rc=$?
echo "$out" | grep -q 'MISSING password auth off' && [ "$rc" -eq 1 ] \
  && ok "sshd fails and readable drop-in allows passwords -> MISSING exit 1" \
  || bad "sshd fail readable yes (rc=$rc): $out"

echo ""
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ] || exit 1