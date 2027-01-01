#!/usr/bin/env bash
# test-all.sh - run every repo shell/unit check without a Docker daemon.
# The image and a dev-server session both use this entry point; tests that need
# an absent host tool (make, a PostgreSQL binary, opencode) skip themselves.
set -u
export PYTHONDONTWRITEBYTECODE=1
DIR="$(cd "$(dirname "$0")/.." && pwd)"
fail=0

while IFS= read -r -d '' test; do
  echo
  echo "== $(basename "$test") =="
  # Each child gets a neutral stdin: the loop's stdin is the test list, and a
  # test that reads stdin (a fake curl, a prompt) would otherwise consume the
  # remaining tests and silently truncate the run.
  bash "$test" </dev/null || { echo "FAILED: $(basename "$test")" >&2; fail=1; }
done < <(find "$DIR/scripts" -maxdepth 1 -name 'test-*.sh' ! -name 'test-all.sh' -print0 | sort -z)

echo
echo "== check-consistency.sh =="
bash "$DIR/scripts/check-consistency.sh" || { echo "FAILED: check-consistency.sh" >&2; fail=1; }

echo
if [ "$fail" -eq 0 ]; then
  echo "test-all: all checks passed"
else
  echo "test-all: failures above" >&2
fi
exit "$fail"
