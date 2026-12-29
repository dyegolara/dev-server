#!/usr/bin/env bash
# Environment AGENTS.md delivery (ADR-0011).
#
# The image owns a short environment contract source; the volume-root
# /config/AGENTS.md is where every agent's normal AGENTS.md discovery reads it.
# This library publishes the image source as a link and never clobbers user
# state: an existing regular file (or a symlink the user owns) is left alone.
# Sourced by entrypoint.sh and docker/doctor.sh, and exercised by
# scripts/test-environment-agents.sh.

# environment_contract_classify <source> <dest>
# Classify the volume-root path against the image source (ADR-0011). Prints one
# of:
#   image-link           a symlink into the image source directory
#   user-file            an existing regular file at the destination
#   other-entry          an existing entry that is neither a symlink nor a
#                        regular file (a directory, fifo, ...): not user state
#                        and not a delivery; boot keeps it, doctor is MISSING
#   user-link            a symlink outside the image source directory that
#                        resolves to a regular file (user state)
#   user-link-nonfile    a symlink outside the image source directory that
#                        resolves to something other than a regular file (a
#                        directory, fifo, ...): boot keeps it, doctor is
#                        MISSING
#   missing              nothing at the destination
#   dangling-image-link  a symlink into the image source directory that does
#                        not resolve (image-owned; boot repairs it)
#   dangling-user-link   a symlink outside the image source directory that does
#                        not resolve (user state; boot keeps it)
# A missing path, either dangling link, any other entry, or a user symlink that
# does not resolve to a regular file is a broken delivery for doctor.
environment_contract_classify() {
  local source="$1" dest="$2" srcdir target owner
  srcdir="$(dirname "$source")"
  if [ -L "$dest" ]; then
    target="$(readlink "$dest" 2>/dev/null || true)"
    case "$target" in
      "$srcdir"/*) owner=image ;;
      *)            owner=user ;;
    esac
    if [ ! -e "$dest" ]; then
      printf '%s\n' "dangling-${owner}-link"
    elif [ "$owner" = user ] && [ ! -f "$dest" ]; then
      printf '%s\n' user-link-nonfile
    else
      printf '%s\n' "${owner}-link"
    fi
  elif [ -e "$dest" ]; then
    if [ -f "$dest" ]; then
      printf '%s\n' user-file
    else
      printf '%s\n' other-entry
    fi
  else
    printf '%s\n' missing
  fi
}

# environment_contract_ensure <source> <dest>
# Returns 0 when the destination is ready (image link refreshed or created, or
# user state kept), 6 when the image source is missing.
environment_contract_ensure() {
  local source="$1" dest="$2" kind target
  [ -r "$source" ] || return 6
  kind="$(environment_contract_classify "$source" "$dest")"
  case "$kind" in
    image-link|dangling-image-link)
      ln -sfn "$source" "$dest"
      echo "refreshed environment AGENTS.md link at $dest"
      ;;
    user-file)
      echo "kept user file at $dest (image never overwrites user state)"
      ;;
    user-link|user-link-nonfile|dangling-user-link)
      target="$(readlink "$dest" 2>/dev/null || true)"
      echo "kept user symlink at $dest (target: ${target:-unreadable})"
      ;;
    other-entry)
      echo "kept non-regular entry at $dest (image never overwrites an existing path)"
      ;;
    missing)
      ln -s "$source" "$dest"
      echo "linked environment AGENTS.md at $dest"
      ;;
    *)
      echo "environment AGENTS.md classification failed at $dest" >&2
      return 1
      ;;
  esac
  return 0
}
