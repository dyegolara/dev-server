#!/usr/bin/env bash
# test-provider-key-pin.sh - doctor's managed provider-key list stays pinned
# to the settings API provider key variables and aliases.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed here"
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

FIX="$(mktemp -d /tmp/test-provider-key-pin.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT

make_fixture() { # <name>
  local dest="$FIX/$1"
  copy_repo_without_git_and_scratch "$DIR" "$dest"
  printf '%s\n' "$dest"
}

drift_err="check-consistency: doctor MANAGED_PROVIDER_KEYS drifted from settings.mjs provider keys/aliases"

echo "== current provider-key lists =="
base="$(make_fixture base)"
if out="$(bash "$base/scripts/check-consistency.sh" 2>&1)"; then
  ok "current provider-key lists are in sync"
else
  bad "current repository fails check-consistency: $out"
fi

echo "== doctor drops a provider key alias =="
f="$(make_fixture doctor-drop-alias)"
sed -i 's/ OPENCODE_GO_API_KEY//' "$f/docker/doctor.sh"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "doctor list missing OPENCODE_GO_API_KEY was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$drift_err"; then
  ok "doctor list missing OPENCODE_GO_API_KEY fails the pin"
else
  bad "pin failed for the wrong reason: $out"
fi

echo "== settings adds a provider key alias only =="
f="$(make_fixture settings-add-alias)"
sed -i "s/'opencode-go': Object.freeze(\['OPENCODE_GO_API_KEY'\])/'opencode-go': Object.freeze(['OPENCODE_GO_API_KEY', 'OPENCODE_GO_ALT_API_KEY'])/" \
  "$f/docker/settings-api/settings.mjs"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "settings alias absent from doctor list was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$drift_err"; then
  ok "new settings alias missing from doctor fails the pin"
else
  bad "pin failed for the wrong reason: $out"
fi

echo "== doctor adds a managed provider key only =="
f="$(make_fixture doctor-add-key)"
sed -i 's/MANAGED_PROVIDER_KEYS="\([^"]*\)"/MANAGED_PROVIDER_KEYS="\1 EXTRA_API_KEY"/' "$f/docker/doctor.sh"
if out="$(bash "$f/scripts/check-consistency.sh" 2>&1)"; then
  bad "extra doctor-only managed key was accepted"
elif printf '%s\n' "$out" | grep -qF -- "$drift_err"; then
  ok "extra doctor-only managed key fails the pin"
else
  bad "pin failed for the wrong reason: $out"
fi

echo "== check-consistency without node =="
no_node="$FIX/no-node-bin"
build_no_node_path "$no_node"
if PATH="$no_node" command -v node >/dev/null 2>&1; then
  bad "no-node PATH shim still exposes node"
else
  bash_bin="$(command -v bash)"
  if out="$(PATH="$no_node" "$bash_bin" "$base/scripts/check-consistency.sh" 2>&1)"; then
    printf '%s\n' "$out" | grep -qF -- 'SKIP: doctor MANAGED_PROVIDER_KEYS pin (node not installed here)' \
      && ok "check-consistency skips the provider-key pin without node" \
      || bad "check-consistency without node did not print the named skip: $out"
  else
    bad "check-consistency without node failed: $out"
  fi
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
