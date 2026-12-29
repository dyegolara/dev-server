#!/usr/bin/env bash
# seed.sh - clones the state of an existing server into the volume of a new dev-server.
# Usage:
#   ./scripts/seed.sh <src user@host> <dest user@host> <dest-volume> [--dirs a,b] [--uid N --gid N]
#   (src or dest may be '-' to mean the local machine)
#
# What it clones: the $HOME dirs listed in --dirs (default: dev) + CLI credentials
# (.gitconfig, .config/gh, .codex, .local/share/opencode) when they exist.
# Installed binaries/servers are NOT copied (they self-install on first use).
set -euo pipefail

SRC="${1:?usage: seed.sh <src|-> <dest|-> <dest-volume> [--dirs a,b] [--uid N --gid N]}"
DEST="${2:?}"
VOL="${3:?}"
shift 3

DIRS="dev"
OPT_UID=""
OPT_GID=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dirs) DIRS="${2//,/ }"; shift 2 ;;
    --uid) OPT_UID="$2"; shift 2 ;;
    --gid) OPT_GID="$2"; shift 2 ;;
    *) echo "unknown arg: $1"; exit 1 ;;
  esac
done
OPT_GID="${OPT_GID:-$OPT_UID}"

CREDS=".gitconfig .config/gh .codex .local/share/opencode"
RSYNC_SSH="ssh -o BatchMode=yes"

# "-" is the local machine (no ssh, paths relative to $HOME);
# otherwise "user@host" (rsync paths are relative to that host's home).
ssh_prefix() { [ "$1" = "-" ] && echo "" || echo "$RSYNC_SSH $1"; }
src_spec() {
  if [ "$SRC" = "-" ]; then echo "$HOME/$1"; else echo "$SRC:$1"; fi
}
dest_spec() {
  if [ "$DEST" = "-" ]; then echo "$VOL/$1"; else echo "$DEST:$VOL/$1"; fi
}

SRC_SSH="$(ssh_prefix "$SRC")"
DEST_SSH="$(ssh_prefix "$DEST")"
# DEST_PATH is the plain path on the target machine (no host prefix) - for mkdir/chown
DEST_PATH="$VOL"

# rsync cannot have both ends remote: run from one of the two machines (pass '-')
if [ "$SRC" != "-" ] && [ "$DEST" != "-" ]; then
  echo "ERROR: remote-to-remote seeding is not supported; run this script from the"
  echo "       source or the destination machine and pass '-' in its place."
  exit 1
fi

# shellcheck disable=SC2086
run_on_dest() { $DEST_SSH "$@"; }

echo "==> seed: $SRC -> $DEST (volume $VOL)"
echo "    dirs: $DIRS | creds: $CREDS"

run_on_dest mkdir -p "$DEST_PATH"

# home dirs
for d in $DIRS; do
  run_on_dest mkdir -p "$DEST_PATH/$d"
  rsync -a -e "$RSYNC_SSH" --exclude 'node_modules' \
    "$(src_spec "$d")/" "$(dest_spec "$d")/"
done

# credentials (skipped when absent on the source)
for c in $CREDS; do
  if [ "$SRC" = "-" ] && [ ! -e "$HOME/$c" ]; then
    echo "  skipped: $c (not on source)"
    continue
  fi
  run_on_dest mkdir -p "$DEST_PATH/$(dirname "$c")"
  if rsync -a -e "$RSYNC_SSH" "$(src_spec "$c")" "$(dest_spec "$c")" 2>/dev/null; then
    echo "  cred: $c"
  else
    echo "  skipped: $c (not on source)"
  fi
done

# volume ownership
if [ -n "$OPT_UID" ]; then
  run_on_dest chown -R "$OPT_UID:$OPT_GID" "$DEST_PATH"
fi
echo "==> done. Set DEVSERVER_PATH_MIRROR if the source uses its own absolute paths."
