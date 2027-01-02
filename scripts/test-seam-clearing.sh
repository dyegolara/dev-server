#!/usr/bin/env bash
# test-seam-clearing.sh - the entrypoint clears internal test seams through
# the generated artifact of the seam registry, and check-consistency keeps the
# committed artifact fresh without parsing entrypoint bash or docs/api.md.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
# shellcheck disable=SC1091
. "$DIR/scripts/lib/copy-repo.sh"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/no-node-path.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

FIX="$(mktemp -d /tmp/test-seam-clearing.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT

make_fixture() { # <name>
  local dest="$FIX/$1"
  copy_repo_without_git_and_scratch "$DIR" "$dest"
  printf '%s\n' "$dest"
}

stale_err="check-consistency: docker/seam-clearing.sh is stale"

echo "== committed clearing artifact is fresh =="
base="$(make_fixture base)"
if out="$(bash "$base/scripts/check-consistency.sh" 2>&1)"; then
  ok "current repository passes check-consistency with the committed clearing artifact"
else
  bad "current repository fails check-consistency: $out"
fi
if node "$DIR/scripts/generate-seam-clearing.mjs" | cmp -s - "$DIR/docker/seam-clearing.sh"; then
  ok "generator reproduces the committed clearing artifact byte for byte"
else
  bad "generator output differs from docker/seam-clearing.sh"
fi

echo "== registry change without regenerating fails freshness =="
f="$(make_fixture registry-add)"
sed -i "s/^  'toolchain_file',$/  'toolchain_file',\n  'NEW_SEAM_KEY',/" "$f/docker/settings-api/seams.mjs"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "unregenerated clearing artifact was accepted after registry change"
elif printf '%s\n' "$out" | grep -qF -- "$stale_err"; then
  ok "registry change without regenerating the clearing artifact fails freshness"
else
  bad "freshness check failed for the wrong reason: $out"
fi

echo "== stale committed artifact fails freshness =="
f="$(make_fixture artifact-stale)"
sed -i '/^  DEVSERVER_HOME \\$/d' "$f/docker/seam-clearing.sh"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "clearing artifact missing DEVSERVER_HOME was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$stale_err"; then
  ok "stale clearing artifact fails freshness"
else
  bad "freshness check failed for the wrong reason: $out"
fi

echo "== entrypoint has no hand-maintained seam list =="
if grep -qE '^[[:space:]]*unset[[:space:]]' "$DIR/entrypoint.sh"; then
  bad "entrypoint.sh still carries a hand-maintained unset block"
elif grep -qF -- '. /usr/local/lib/dev-server/seam-clearing.sh 2>/dev/null || true' "$DIR/entrypoint.sh" \
  && grep -qF -- 'COPY docker/seam-clearing.sh /usr/local/lib/dev-server/seam-clearing.sh' "$DIR/Dockerfile"; then
  ok "entrypoint sources the generated artifact copied by the image build"
else
  bad "entrypoint or Dockerfile does not wire the seam clearing artifact"
fi

echo "== generated artifact clears every registry seam under set -euo pipefail =="
cat > "$FIX/clearing.mjs" <<'NODE'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [dir, fix] = process.argv.slice(2);
const { TEST_SEAM_ENV_KEYS } = await import(
  pathToFileURL(path.join(dir, 'docker/settings-api/seams.mjs')).href
);
const env = {
  PATH: process.env.PATH,
  SESSION_ENV_MAX_LINE: '64',
  KEEP_ME: 'ok',
};
for (const key of TEST_SEAM_ENV_KEYS) env[key] = 'poison';
const check = TEST_SEAM_ENV_KEYS.map(
  (key) => `[ "\${${key}+x}" != x ] || { echo "survived ${key}" >&2; exit 1; }`
).join('\n');
const res = spawnSync('bash', ['-c', `
  set -euo pipefail
  . "$1"
  ${check}
  [ "$SESSION_ENV_MAX_LINE" = 64 ]
  [ "$KEEP_ME" = ok ]
`, '_', path.join(dir, 'docker/seam-clearing.sh')], { env, encoding: 'utf8' });
assert.equal(res.status, 0, res.stderr || res.stdout);
// The entrypoint's guarded source tolerates a missing or empty artifact.
for (const content of [null, '']) {
  const file = content === null
    ? path.join(fix, 'missing-seam-clearing.sh')
    : path.join(fix, 'empty-seam-clearing.sh');
  if (content !== null) fs.writeFileSync(file, content);
  const boot = spawnSync('bash', ['-c', `
    set -euo pipefail
    . "$1" 2>/dev/null || true
    echo boot-ok
  `, '_', file], { env: { PATH: process.env.PATH }, encoding: 'utf8' });
  assert.equal(boot.status, 0, boot.stderr || boot.stdout);
  assert.equal(boot.stdout.trim(), 'boot-ok');
}
NODE
if out="$(node "$FIX/clearing.mjs" "$DIR" "$FIX" 2>&1)"; then
  ok "artifact clears all registry seams and survives a missing or empty file"
else
  bad "artifact clearing check failed: $out"
fi

echo "== check-consistency without node skips the freshness check =="
no_node="$FIX/no-node-bin"
build_no_node_path "$no_node"
if PATH="$no_node" command -v node >/dev/null 2>&1; then
  bad "no-node PATH shim still exposes node"
else
  bash_bin="$(command -v bash)"
  if out="$(PATH="$no_node" "$bash_bin" "$base/scripts/check-consistency.sh" 2>&1)"; then
    printf '%s\n' "$out" | grep -qF -- 'SKIP: internal test-seam clearing artifact freshness (node not installed)' \
      && ok "check-consistency skips the seam freshness check without node by name" \
      || bad "check-consistency without node did not print the named seam skip: $out"
  else
    bad "check-consistency without node failed: $out"
  fi
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
