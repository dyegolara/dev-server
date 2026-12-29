#!/usr/bin/env bash
# The OpenCode skill-command registry merge (ADR-0010).
#
# Sourced by entrypoint.sh (the boot merge) and exercised by
# scripts/test-command-surface.sh, so the merge contract -- every non-image key
# preserved, the user's own commands kept, the image-owned names recorded in a
# volume marker, and a command whose skill left the image removed on the next
# boot -- runs the same code in the image and in the test.

# skill_commands_merge <config> <registry> <marker>
#
# Merge the generated registry into <config> under `commands`. The previous
# image-owned names recorded in <marker> are dropped from the user's commands
# first, then overlaid with the new registry; every other key and command is
# left as it was. The registry's names become the new marker. A missing
# registry or config is nothing to merge (returns 0); a jq failure returns 1.
skill_commands_merge() {
  local cfg="$1" registry="$2" marker="$3"
  [ -r "$registry" ] && [ -f "$cfg" ] || return 0
  mkdir -p "$(dirname "$marker")"
  local prev="[]" tmp new
  if [ -s "$marker" ]; then
    prev="$(jq -R -s 'split("\n") | map(select(length > 0))' "$marker")"
  fi
  tmp="$(mktemp)"
  new="$(mktemp)"
  if jq --argjson prev "$prev" --slurpfile reg "$registry" '
        (.commands // {}) as $cur
        | ($cur | with_entries(select(.key as $k | ($prev | index($k)) | not))) as $user
        | .commands = ($user + $reg[0])
      ' "$cfg" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$cfg"
    if jq -r 'keys[]' "$registry" > "$new"; then
      mv "$new" "$marker"
    else
      rm -f "$new"
    fi
    return 0
  fi
  rm -f "$tmp" "$new"
  return 1
}
