#!/usr/bin/env bash
# dev-server-mirror - maps a foreign absolute home path onto /config so
# Recoverable state that references its old host keeps resolving here: a
# migrated volume (repos, git worktree metadata, a kepler database that
# records repos and worktrees by absolute path) stays usable after the
# machine under it changed. One payload, two entry points (ADR-0004):
# the entrypoint applies it at boot (from DEVSERVER_PATH_MIRROR/_TARGET or
# from the volume record this command writes), and a session repairs a
# missed mirror live with `sudo dev-server-mirror /Users/<old-home>`.
#
# The applied mirror is recorded in the volume (/config/.dev-server/
# path-mirror) so every recreation re-applies it: a live repair persists
# across updates with no deploy-env change. Remove a mirror by deleting
# the record file and the symlink.
#
# Usage: dev-server-mirror <absolute-foreign-home>
# Exit codes: 0 applied or already in place; 1 refused; 3 usage.
set -euo pipefail

TARGET="${1:?usage: dev-server-mirror <absolute-foreign-home> (e.g. /Users/example)}"
# override knob for tests; the real record lives in the volume
RECORD="${DEVSERVER_MIRROR_RECORD:-/config/.dev-server/path-mirror}"

case "$TARGET" in
  /*) ;;
  *) echo "dev-server-mirror: path must be absolute: $TARGET" >&2; exit 3 ;;
esac
TARGET="${TARGET%/}"
if [ "$TARGET" = /config ]; then
  echo "dev-server-mirror: /config is already the volume; nothing to mirror" >&2
  exit 3
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "dev-server-mirror: the parent directory and the link are root-owned; re-run as: sudo dev-server-mirror $TARGET" >&2
  exit 1
fi

if [ "$(readlink "$TARGET" 2>/dev/null || true)" = /config ]; then
  echo "dev-server-mirror: $TARGET -> /config already in place"
else
  if [ -e "$TARGET" ]; then
    echo "dev-server-mirror: refusing to replace $TARGET: it exists and is not the mirror link" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$TARGET")"
  ln -sfn /config "$TARGET"
  echo "dev-server-mirror: $TARGET -> /config"
fi

# Record in the volume so recreations re-apply it (the entrypoint reads this
# when the deploy env does not configure a mirror). Owned by the volume's
# user so it can be inspected and removed without sudo.
mkdir -p "$(dirname "$RECORD")"
printf '%s\n' "$TARGET" > "$RECORD"
chown "$(stat -c '%u:%g' /config)" "$(dirname "$RECORD")" "$RECORD" 2>/dev/null || true
echo "dev-server-mirror: recorded in $RECORD (re-applied at every boot)"
