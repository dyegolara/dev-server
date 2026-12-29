#!/usr/bin/env bash
# test-hc-doctor.sh - doctor hc section against fixture homes.
# The built-image layout is this same doctor run. No second script.
# One host-conditional case builds the image and runs doctor on it.
# When docker is missing, that case prints one SKIP line (ADR-0013 pattern).
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
skip=0
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/fake-hc.sh"
FIX="$(mktemp -d /tmp/test-hc-doc.XXXXXX)"
hc_doctor_cleanup() {
  if [ -f "$FIX/VERSION.hidden" ]; then
    mv "$FIX/VERSION.hidden" "$DIR/VERSION"
  fi
  rm -rf "$FIX"
}
trap hc_doctor_cleanup EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# Prints docker build args on stdout. Exit 2=VERSION, 3=resolve-toolchain, 4=eval.
# Optional second argument names the resolver script (default: resolve-toolchain.sh).
# HC_DOCTOR_RESOLVER_STDERR redirects resolver stderr (default /dev/null).
hc_doctor_assemble_build_args() {
  local toolchain_env="$1" resolver="${2:-$DIR/scripts/resolve-toolchain.sh}"
  local resolver_stderr="${HC_DOCTOR_RESOLVER_STDERR:-/dev/null}"
  local version frozen args val v
  version="$(cat "$DIR/VERSION" 2>/dev/null)" || return 2
  frozen="$(bash "$resolver" "$toolchain_env" "" "" "$version" 2>"$resolver_stderr")" \
    || return 3
  eval "$frozen" || return 4
  args="--build-arg DEVSERVER_VERSION=$version"
  for v in $(grep -oE '^[A-Z_0-9]+' "$toolchain_env"); do
    eval "val=\${$v:-}"
    if [ -n "$val" ]; then
      args="$args --build-arg $v=$val"
    fi
  done
  printf '%s' "$args"
}

doctor_harness_build "$FIX/hc-harness.sh" --section hc \
  || bad "hc section harness build failed"
doctor_harness_build "$FIX/kepler-harness.sh" --section kepler \
  || bad "kepler section harness build failed"

echo "== hc on PATH =="
out="$(env -i PATH="/usr/bin:/bin" HOME="/tmp" HOME_DIR="$FIX/home" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING hc on PATH" \
  && ok "no hc on PATH -> MISSING" || bad "absent hc (rc=$rc): $out"

write_fake_hc "$FIX/image/bin/hc" "0.1.1-image" 0 0
out="$(HOME_DIR="$FIX/home2" PATH="$FIX/image/bin:$PATH" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    hc on PATH" \
  && ok "hc on PATH -> OK" || bad "present hc (rc=$rc): $out"

write_fake_hc "$FIX/newer/bin/hc" "9.9.9-volume" 0 0
out="$(HOME_DIR="$FIX/home3" PATH="$FIX/newer/bin:$PATH" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "9.9.9-volume" \
  && ok "newer volume hc still passes" || bad "newer hc (rc=$rc): $out"

write_fake_hc "$FIX/stopped/bin/hc" "0.1.1-image" 0 1
out="$(HOME_DIR="$FIX/home4" PATH="$FIX/stopped/bin:$PATH" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "hc server stopped (expected)" \
  && ok "stopped hc server is not a contract failure" || bad "stopped server (rc=$rc): $out"

echo "== hc resume-record library load =="
mkdir -p "$FIX/trap/bin" "$FIX/trap-inner/bin"
HC_DOCTOR_CALL_LOG="$FIX/hc-doctor-calls.log"
write_fake_hc "$FIX/trap-inner/bin/hc" "0.1.1-image" 0 9
cat > "$FIX/trap/bin/hc" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$HC_DOCTOR_CALL_LOG"
exec "$FIX/trap-inner/bin/hc" "\$@"
EOF
chmod +x "$FIX/trap/bin/hc"
if command -v python3 >/dev/null 2>&1; then
  sock="$FIX/home5/.local/state/herdr-core/default/default.sock"
  mkdir -p "$(dirname "$sock")"
  python3 - "$sock" <<'PY' &
import os, socket, sys, time
path = sys.argv[1]
try:
    os.unlink(path)
except FileNotFoundError:
    pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(1)
while True:
    time.sleep(3600)
PY
  listener_pid=$!
  ready=0
  for _ in $(seq 1 20); do
    if [ -S "$sock" ] && awk -v sock="$sock" '$4 == "00010000" && $6 == "01" && $NF == sock { found = 1 } END { exit !found }' /proc/net/unix; then
      ready=1
      break
    fi
    sleep 0.05
  done
  : >"$HC_DOCTOR_CALL_LOG"
  out="$(HOME_DIR="$FIX/home5" PATH="$FIX/trap/bin:$PATH" \
    DOCTOR_HC_RESUME_LIB=/nonexistent bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
  kill "$listener_pid" 2>/dev/null || true
  wait "$listener_pid" 2>/dev/null || true
  if [ "$ready" -ne 1 ]; then
    bad "socket listener for resume-lib miss running core"
  elif [ "$rc" -eq 0 ] && echo "$out" | grep -q "hc server status reachable" \
    && ! echo "$out" | grep -q "hc server stopped (expected)" \
    && ! grep -q '^server status' "$HC_DOCTOR_CALL_LOG" 2>/dev/null; then
    ok "missing resume-record library probes the socket and never calls hc server status"
  else
    bad "running core without resume lib (rc=$rc calls=$(cat "$HC_DOCTOR_CALL_LOG" 2>/dev/null)): $out"
  fi
else
  skipd "resume-library miss running core (python3 not available)"
fi
: >"$HC_DOCTOR_CALL_LOG"
out="$(HOME_DIR="$FIX/home6" PATH="$FIX/trap/bin:$PATH" \
  DOCTOR_HC_RESUME_LIB=/nonexistent bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "hc server stopped (expected)" \
  && ! grep -q '^server ' "$HC_DOCTOR_CALL_LOG" 2>/dev/null \
  && ok "missing resume-record library still reports a stopped core without hc server status" \
  || bad "stopped core without resume lib (rc=$rc calls=$(cat "$HC_DOCTOR_CALL_LOG" 2>/dev/null)): $out"
out="$(HOME_DIR="$FIX/home7" PATH="$FIX/stopped/bin:$PATH" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "hc server stopped (expected)" \
  && ok "checkout resume-record library resolves sibling-first for a stopped core" \
  || bad "checkout sibling resume lib (rc=$rc): $out"

echo "== built image layout =="
# Dockerfile layout: /usr/local/bin/hc -> /opt/herdr-core/bin/hc -> herdr-core.
# The server exits 1. Doctor still passes because that hc is on PATH.
write_fake_hc "$FIX/opt/herdr-core/bin/hc" "0.1.1-image" 0 1
mv "$FIX/opt/herdr-core/bin/hc" "$FIX/opt/herdr-core/bin/herdr-core"
ln -sfn herdr-core "$FIX/opt/herdr-core/bin/hc"
mkdir -p "$FIX/usr/local/bin"
ln -sfn "$FIX/opt/herdr-core/bin/hc" "$FIX/usr/local/bin/hc"
out="$(env -i PATH="$FIX/usr/local/bin:/usr/bin:/bin" HOME="/tmp" HOME_DIR="$FIX/image-home" bash "$FIX/hc-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    hc on PATH" \
  && echo "$out" | grep -q "hc server stopped (expected)" \
  && ok "built-image layout: hc on PATH, stopped server is not a contract failure" \
  || bad "built-image layout (rc=$rc): $out"

[ ! -e "$DIR/scripts/test-hc-built-image.sh" ] \
  && ok "no second script stands in for the doctor run" \
  || bad "scripts/test-hc-built-image.sh still takes the place of doctor"

echo "== docker build-arg assembly =="
stub_marker="$FIX/stub-resolver-ran"
fail_stub_marker="$FIX/stub-resolve-fail-ran"
cat > "$FIX/stub-resolve-toolchain.sh" <<EOS
#!/usr/bin/env bash
set -euo pipefail
: > '$stub_marker'
FILE="\$1"
[ -r "\$FILE" ] || { echo "stub resolve-toolchain: cannot read \$FILE" >&2; exit 1; }
cat <<'FROZEN'
NODE_VERSION=24.0.0
GH_VERSION=2.0.0
BUN_VERSION=1.0.0
OPENCODE_VERSION=2.0.0
PLAYWRIGHT_VERSION=1.0.0
AGENT_BROWSER_VERSION=1.0.0
MAESTRO_VERSION=2.0.0
COPILOT_VERSION=1.0.0
CLAUDE_CODE_VERSION=2.0.0
PI_VERSION=1.0.0
SKILLS_CLI_VERSION=1.0.0
VERCEL_VERSION=68.0.0
WRANGLER_VERSION=4.0.0
PNPM_VERSION=11.0.0
PONYTAIL_SKILL_PATH=
FROZEN
EOS
cat > "$FIX/stub-resolve-fail.sh" <<EOS
#!/usr/bin/env bash
: > '$fail_stub_marker'
echo "stub resolve-toolchain: deliberate failure" >&2
exit 1
EOS
chmod +x "$FIX/stub-resolve-toolchain.sh" "$FIX/stub-resolve-fail.sh"
asm_stub_resolver="$FIX/stub-resolve-toolchain.sh"
fixture_tc="$FIX/toolchain-fixture.env"
cp "$DIR/toolchain.env" "$fixture_tc"
printf '\nFIXTURE_TAIL_VAR="${FIXTURE_TAIL_VAR:-}"\n' >> "$fixture_tc"
args_file="$FIX/build-args.txt"
if hc_doctor_assemble_build_args "$fixture_tc" "$asm_stub_resolver" >"$args_file"; then
  grep -q -- '--build-arg FIXTURE_TAIL_VAR=' "$args_file" \
    && bad "empty FIXTURE_TAIL_VAR must not become a build-arg" \
    || { [ -f "$stub_marker" ] \
      && ok "fixture toolchain with unresolved tail var assembles build args" \
      || bad "assembly stub resolver was not used (fixture)"; }
else
  bad "fixture build-arg assembly failed (rc=$?)"
fi
rm -f "$stub_marker"
if hc_doctor_assemble_build_args "$DIR/toolchain.env" "$asm_stub_resolver" >"$args_file"; then
  grep -q -- '--build-arg PONYTAIL_SKILL_PATH=' "$args_file" \
    && bad "empty PONYTAIL_SKILL_PATH must not become a build-arg" \
    || { [ -f "$stub_marker" ] \
      && ok "repo toolchain.env assembles without empty tail build-args" \
      || bad "assembly stub resolver was not used (repo toolchain)"; }
else
  bad "repo toolchain.env build-arg assembly failed"
fi
rm -f "$stub_marker" "$fail_stub_marker"
hc_doctor_assemble_build_args "$DIR/toolchain.env" "$FIX/stub-resolve-fail.sh" \
  >/dev/null 2>&1; asm_rc=$?
if [ "$asm_rc" -eq 3 ] && [ -f "$fail_stub_marker" ]; then
  ok "resolve-toolchain failure is rc 3"
elif [ "$asm_rc" -ne 3 ]; then
  bad "expected resolve-toolchain failure rc 3 (got $asm_rc)"
else
  bad "assembly fail stub was not used (rc 3 resolve-toolchain)"
fi
if [ -r "$DIR/VERSION" ]; then
  mv "$DIR/VERSION" "$FIX/VERSION.hidden"
  hc_doctor_assemble_build_args "$DIR/toolchain.env" "$asm_stub_resolver" \
    >/dev/null 2>&1; asm_rc=$?
  mv "$FIX/VERSION.hidden" "$DIR/VERSION"
  [ "$asm_rc" -eq 2 ] \
    && ok "reading VERSION failure is rc 2" \
    || bad "expected VERSION read failure rc 2 (got $asm_rc)"
fi

echo "== built image from docker build =="
if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  skipd "built-image doctor (docker not available here)"
else
  image_tag="dev-server:hc-doctor-test-$$"
  build_log="$FIX/docker-build.log"
  resolver_stderr="$FIX/resolve-toolchain.stderr"
  : > "$resolver_stderr"
  asm_rc=0
  HC_DOCTOR_RESOLVER_STDERR="$resolver_stderr"
  args="$(hc_doctor_assemble_build_args "$DIR/toolchain.env")" || asm_rc=$?
  unset HC_DOCTOR_RESOLVER_STDERR
  if [ "$asm_rc" -eq 2 ]; then
    bad "built-image doctor: reading VERSION failed"
  elif [ "$asm_rc" -eq 3 ]; then
    last_resolver_err="$(tail -n 1 "$resolver_stderr" 2>/dev/null || true)"
    bad "built-image doctor: resolve-toolchain failed ($last_resolver_err; unauthenticated GitHub API quota may be exhausted; set GH_TOKEN)"
  elif [ "$asm_rc" -eq 4 ]; then
    bad "built-image doctor: eval of frozen toolchain failed"
  elif [ "$asm_rc" -ne 0 ]; then
    bad "built-image doctor: build-arg assembly failed (rc=$asm_rc)"
  elif docker build $args -t "$image_tag" "$DIR" >"$build_log" 2>&1; then
    out="$(docker run --rm --entrypoint doctor "$image_tag" --section hc 2>&1)"; rc=$?
    docker rmi -f "$image_tag" >/dev/null 2>&1 || true
    [ "$rc" -eq 0 ] && echo "$out" | grep -q "OK    hc on PATH" \
      && ok "doctor on a built image passes the hc check" \
      || bad "built-image doctor (rc=$rc): $out"
  else
    bad "docker build for built-image doctor failed (see $build_log)"
  fi
fi

echo "== kepler skip =="
mkdir -p "$FIX/no-kepler"
out="$(HOME_DIR="$FIX/no-kepler" bash "$FIX/kepler-harness.sh" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "SKIP  kepler install" \
  && ok "no ~/.kepler-server -> skip" || bad "kepler skip (rc=$rc): $out"

mkdir -p "$FIX/kepler/home/.kepler-server/bin" "$FIX/kepler/home/.kepler-server/server"
touch "$FIX/kepler/home/.kepler-server/bin/node" "$FIX/kepler/home/.kepler-server/server/index.js"
chmod +x "$FIX/kepler/home/.kepler-server/bin/node"
rm "$FIX/kepler/home/.kepler-server/server/index.js"
out="$(HOME_DIR="$FIX/kepler/home" bash "$FIX/kepler-harness.sh" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "MISSING kepler server readable" \
  && ok "incomplete kepler tree still fails" || bad "incomplete kepler (rc=$rc): $out"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
