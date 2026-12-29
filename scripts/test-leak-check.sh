#!/usr/bin/env bash
# test-leak-check.sh - generic leak rules, allowlist, extra patterns and output shape.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$DIR/scripts/leak-check.sh"
FIX="$(mktemp -d /tmp/test-leak-check.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not available"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi

# Build planted values from pieces so this test file is clean itself.
ip="10.20.$(printf '30.40')"
shared_ip="$(printf '%s.%s.%s.%s' 100 64 0 1)"
shared_ip2="$(printf '%s.%s.%s.%s' 100 127 255 254)"
home="/Users/$(printf 'alice')"
email="alice@$(printf 'corp.test')"
skey="sk-$(printf 'AbCdEfGhIjKlMnOpQrStUvWx')"
gkey="ghp_$(printf 'A%.0s' {1..30})"
xkey="xai-$(printf 'AbCdEfGhIjKlMnOpQrStUv')"
svckey="sk-$(printf 'svcacct-%s' 'AbCdEfGhIjKlMnOpQrSt')"
livekey="sk-$(printf 'live_%s' 'AbCdEfGhIjKlMnOpQrSt')"
ula6="$(printf 'fc00')::1"
fd6="$(printf 'fd12')::3456"
link6="$(printf 'fe80')::1"
enc_key="$(printf '%s' '-----BEGIN ')ENCRYPTED PRIVATE KEY-----"

root="$FIX/leaks"
mkdir -p "$root/docs"
printf '%s\n' \
  "first $ip address" \
  "second $home/project" \
  "third $email" \
  "fourth OPENAI=$skey" \
  "fifth GITHUB=$gkey" \
  "sixth 192.0.2.5 198.51.100.7 203.0.113.9 127.0.0.1" \
  "seventh XAI=$xkey" \
  "eighth SVC=$svckey" \
  "ninth LIVE=$livekey" \
  "tenth SHARED=$shared_ip and $shared_ip2" \
  "eleventh ULA=$ula6 FD=$fd6 LINK=$link6" \
  "twelfth $enc_key" \
  >"$root/content.txt"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$root" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] \
  && printf '%s\n' "$out" | grep -qx 'content.txt:1' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:2' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:3' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:4' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:5' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:7' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:8' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:9' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:10' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:11' \
  && printf '%s\n' "$out" | grep -qx 'content.txt:12' \
  && ! printf '%s\n' "$out" | grep -q 'content.txt:6' \
  && ! printf '%s\n' "$out" | grep -qF "$ip" \
  && ! printf '%s\n' "$out" | grep -qF "$home" \
  && ! printf '%s\n' "$out" | grep -qF "$email" \
  && ! printf '%s\n' "$out" | grep -qF "$skey" \
  && ! printf '%s\n' "$out" | grep -qF "$gkey" \
  && ! printf '%s\n' "$out" | grep -qF "$xkey" \
  && ! printf '%s\n' "$out" | grep -qF "$svckey" \
  && ! printf '%s\n' "$out" | grep -qF "$livekey" \
  && ! printf '%s\n' "$out" | grep -qF "$shared_ip" \
  && ! printf '%s\n' "$out" | grep -qF "$ula6" \
  && ! printf '%s\n' "$out" | grep -qF -- "$enc_key" \
  && ok "generic rules report only file and line, never the matched text" \
  || bad "leaks rc=$rc out=$out"

# A NUL byte in the first 4096 bytes does not hide a later line.
nul_root="$FIX/nul"
mkdir -p "$nul_root"
printf 'before\000after\n%s\n' "$ip" >"$nul_root/blob.dat"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$nul_root" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qx 'blob.dat:2' \
  && ok "a file with a NUL byte is scanned" \
  || bad "nul file rc=$rc out=$out"

# An unreadable entry fails closed instead of being skipped silently.
unreadable="$FIX/unreadable"
mkdir -p "$unreadable"
ln -s "$FIX/does-not-exist" "$unreadable/dangling-link"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$unreadable" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -q 'cannot read file: dangling-link' \
  && ok "an unreadable entry fails the check" \
  || bad "unreadable rc=$rc out=$out"

# File names are checked too, without printing the matched text.
name_root="$FIX/names"
mkdir -p "$name_root/nested"
: >"$name_root/nested/$ip.txt"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$name_root" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qx 'nested/<redacted>.txt:0' \
  && ! printf '%s\n' "$out" | grep -qF "$ip" \
  && ok "a private IP in a file name is reported with the name redacted" \
  || bad "file name rc=$rc out=$out"

# Documentation ranges and placeholder values pass.
clean="$FIX/clean"
mkdir -p "$clean"
printf '%s\n' \
  "docs 192.0.2.10 198.51.100.20 203.0.113.30 loopback 127.0.0.1" \
  "docs6 2001:db8::1 ::1 ::" \
  "placeholder /Users/example /home/user /Users/<user>" \
  "placeholder user@example.com fixture@example.invalid" \
  "placeholder git@github.com" \
  >"$clean/ok.txt"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$clean" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] \
  && printf '%s\n' "$out" | grep -q 'LEAK_PATTERNS is not set; running generic checks only' \
  && ok "documentation values pass and no-secret mode says so" \
  || bad "clean rc=$rc out=$out"

# The explicit allowlist covers only its declared fixture path and value.
allowed="$FIX/allowed"
mkdir -p "$allowed/scripts"
fixture_ip="$(printf '%s.%s.%s.%s' 192 168 10 20)"
printf 'bind=%s\n' "$fixture_ip" >"$allowed/scripts/test-deploy-lib.sh"
printf 'other=%s\n' "$ip" >>"$allowed/scripts/test-deploy-lib.sh"
printf 'other=%s\n' "$fixture_ip" >"$allowed/other.txt"
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" "$allowed" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] \
  && ! printf '%s\n' "$out" | grep -q 'scripts/test-deploy-lib.sh:1' \
  && printf '%s\n' "$out" | grep -qx 'scripts/test-deploy-lib.sh:2' \
  && printf '%s\n' "$out" | grep -qx 'other.txt:1' \
  && ok "the declared fixture is allowed only at its path and value" \
  || bad "allowlist rc=$rc out=$out"

# Extra patterns from LEAK_PATTERNS run beside the generic rules.
extra="$FIX/extra"
mkdir -p "$extra"
printf '%s\n' "contains house-alpha and neutral" "clean line" >"$extra/note.txt"
: >"$extra/house-alpha.txt"
out="$(LEAK_PATTERNS="$(printf 'house-alpha\n\n')" bash "$SCRIPT" "$extra" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] \
  && printf '%s\n' "$out" | grep -qx 'note.txt:1' \
  && printf '%s\n' "$out" | grep -qx '<redacted>.txt:0' \
  && ! printf '%s\n' "$out" | grep -qF 'house-alpha' \
  && ok "extra patterns report only file and line, redact names and never the pattern" \
  || bad "extra rc=$rc out=$out"

# An invalid pattern fails without printing the pattern.
out="$(LEAK_PATTERNS="$(printf 'house-alpha\n(\n')" bash "$SCRIPT" "$extra" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] \
  && printf '%s\n' "$out" | grep -q 'invalid extra pattern at line 2' \
  && ! printf '%s\n' "$out" | grep -qF 'house-alpha' \
  && ! printf '%s\n' "$out" | grep -qF '(' \
  && ok "an invalid extra pattern fails without printing it" \
  || bad "invalid rc=$rc out=$out"

# The repository itself passes the generic rules.
out="$(env -u LEAK_PATTERNS bash "$SCRIPT" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] \
  && ok "the repository passes the generic leak check" \
  || bad "repository rc=$rc out=$out"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
