#!/usr/bin/env bash
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-resolve-toolchain.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

cat > "$FIX/toolchain.env" <<'EOF'
COPILOT_PKG=pkg
COPILOT_VERSION="${COPILOT_VERSION:-1.0.0}"
CLAUDE_CODE_PKG=pkg
CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION:-1.0.0}"
PI_PKG=pkg
PI_VERSION="${PI_VERSION:-1.0.0}"
OPENCODE_PKG=pkg
OPENCODE_VERSION="${OPENCODE_VERSION:-1.0.0}"
NODE_VERSION="${NODE_VERSION:-1.0.0}"
GH_VERSION="${GH_VERSION:-1.0.0}"
BUN_VERSION="${BUN_VERSION:-1.0.0}"
PLAYWRIGHT_VERSION="${PLAYWRIGHT_VERSION:-1.0.0}"
AGENT_BROWSER_VERSION="${AGENT_BROWSER_VERSION:-1.0.0}"
SKILLS_CLI_VERSION="${SKILLS_CLI_VERSION:-1.0.0}"
MAESTRO_VERSION="${MAESTRO_VERSION:-1.0.0}"
VERCEL_VERSION="${VERCEL_VERSION:-1.0.0}"
WRANGLER_VERSION="${WRANGLER_VERSION:-1.0.0}"
PNPM_VERSION="${PNPM_VERSION:-1.0.0}"
EOF
cat > "$FIX/previous" <<'EOF'
COPILOT_VERSION="1.0.0"
CLAUDE_CODE_VERSION="1.0.0"
PI_VERSION="1.0.0"
OPENCODE_VERSION="1.0.0"
NODE_VERSION="1.0.0"
GH_VERSION="1.0.0"
BUN_VERSION="1.0.0"
PLAYWRIGHT_VERSION="1.0.0"
AGENT_BROWSER_VERSION="1.0.0"
SKILLS_CLI_VERSION="1.0.0"
MAESTRO_VERSION="1.0.0"
VERCEL_VERSION="1.0.0"
WRANGLER_VERSION="1.0.0"
PNPM_VERSION="1.0.0"
EOF

out="$(OPENCODE_VERSION=v1.2.3 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q '^OPENCODE_VERSION=1.2.3$' \
  && ok "valid v-prefixed exact version is normalized" || bad "valid exact (rc=$rc): $out"

for invalid in '1x.2y.3z' '1.2.3;echo injected'; do
  out="$(OPENCODE_VERSION="$invalid" bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" 2>&1)"; rc=$?
  [ "$rc" -ne 0 ] && ok "malformed exact '$invalid' rejected" || bad "malformed exact accepted: $out"
done

out="$(OPENCODE_VERSION=1.0.0 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "same frozen version accepted" || bad "same version (rc=$rc): $out"
out="$(OPENCODE_VERSION=1.0.1 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "newer frozen version accepted" || bad "newer version (rc=$rc): $out"
out="$(OPENCODE_VERSION=0.9.9 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'would downgrade' \
  && ok "lower frozen version rejected" || bad "downgrade case (rc=$rc): $out"

# A tool added to toolchain.env after the previous image was built has no line
# in the previous record: that is a new tool, not a downgrade.
grep -v '^AGENT_BROWSER_VERSION=' "$FIX/previous" > "$FIX/previous-new-tool"
out="$(AGENT_BROWSER_VERSION=1.0.0 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous-new-tool" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "a tool absent from the previous record is new, not a downgrade" \
  || bad "new-tool case (rc=$rc): $out"
{ cat "$FIX/previous"; printf 'AGENT_BROWSER_VERSION="1.0.0"\n'; } > "$FIX/previous-duplicate"
out="$(AGENT_BROWSER_VERSION=1.0.0 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous-duplicate" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'more than one AGENT_BROWSER_VERSION' \
  && ok "a duplicated variable in the previous record is rejected" \
  || bad "duplicate previous variable (rc=$rc): $out"

out="$(OPENCODE_VERSION=1.0.1 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous" 1.0.0 1.0.0 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'without a repository VERSION bump' \
  && ok "changed toolchain rejected under the same repository version" || bad "same repository version case (rc=$rc): $out"
out="$(OPENCODE_VERSION=1.0.1 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous" 1.0.0 1.0.1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "changed toolchain accepted after a repository version bump" || bad "version bump case (rc=$rc): $out"

DOCKER_BIN="$FIX/docker-bin"; mkdir -p "$DOCKER_BIN"
cat > "$DOCKER_BIN/docker" <<'EOF'
#!/usr/bin/env bash
stdin=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rm) shift ;;
    -i) stdin=1; shift ;;
    -e) shift 2 ;;
    python:3-alpine) shift; break ;;
    *) shift ;;
  esac
done
if [ "$stdin" -eq 1 ]; then
  "$@"
  rc=$?
  cat >/dev/null
else
  "$@" </dev/null
  rc=$?
fi
exit "$rc"
EOF
chmod +x "$DOCKER_BIN/docker"
out="$(
  {
    printf 'bash %q %q %q >/dev/null\n' "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" "$FIX/previous"
    sleep 0.1
    printf 'echo resolver-payload-sentinel\n'
  } | DEVSERVER_PYTHON=container PATH="$DOCKER_BIN:$PATH" bash -s 2>&1
)"; rc=$?
if [ "$rc" -eq 0 ] && echo "$out" | grep -q '^resolver-payload-sentinel$'; then
  ok "container downgrade checks preserve a streamed bash payload"
else
  bad "container payload (rc=$rc): $out"
fi

CURL_BIN="$FIX/bin"; mkdir -p "$CURL_BIN"
cat > "$CURL_BIN/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CURL_ARGS"
cat > "$CURL_STDIN"
printf '[{"tag_name":"v2.1.0"},{"tag_name":"cli-2.9.0"},{"tag_name":"cli-2.12.1"}]'
EOF
chmod +x "$CURL_BIN/curl"
token="test-token-value"
out="$(PATH="$DOCKER_BIN:$CURL_BIN:$PATH" DEVSERVER_PYTHON=container CURL_ARGS="$FIX/curl-args" CURL_STDIN="$FIX/curl-stdin" \
  GH_TOKEN="$token" GH_VERSION=2 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && echo "$out" | grep -q '^GH_VERSION=2.1.0$'; then
  ok "container JSON picker resolves piped release data"
else
  bad "authenticated request (rc=$rc): $out"
fi
if ! grep -Fq "$token" "$FIX/curl-args" && grep -Fq "Authorization: token $token" "$FIX/curl-stdin" \
    && grep -Fq -- '-H' "$FIX/curl-args" && grep -Fq '@-' "$FIX/curl-args"; then
  ok "GitHub token is supplied to curl through stdin, not argv"
else
  bad "GitHub authorization header/arguments are incorrect"
fi

out="$(PATH="$DOCKER_BIN:$CURL_BIN:$PATH" DEVSERVER_PYTHON=container CURL_ARGS="$FIX/curl-args" CURL_STDIN="$FIX/curl-stdin" \
  MAESTRO_VERSION=2 bash "$DIR/scripts/resolve-toolchain.sh" "$FIX/toolchain.env" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q '^MAESTRO_VERSION=2.12.1$' \
  && ok "maestro resolves the cli-prefixed GitHub release line" \
  || bad "maestro release resolution (rc=$rc): $out"

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
