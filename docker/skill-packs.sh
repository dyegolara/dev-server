#!/usr/bin/env bash
# Skill-pack discovery and legacy-copy adoption (ADR-0012).
#
# "A directory containing SKILL.md is a skill" has one shell implementation:
# the boot linker (entrypoint.sh) and Doctor's skill-command comparison both
# consume this walk, so the two runtime sites cannot drift apart. The
# build-time generator (docker/skill-commands.mjs) keeps its own walk because
# two languages cannot share one implementation.
#
# The linker's other decision -- is a legacy copy identical to the baked skill?
# -- lives here too, so the boot log can never claim a difference the boot did
# not measure. The comparison is a checksum walk over both trees (coreutils
# only, no `diff`): a host without diffutils still adopts an identical copy,
# and a host without a checksum tool reports "not compared", never "differs".

# skill_pack_leaf_dirs <root>
# Print the skill directories under <root>, sorted. The walk stops at a
# directory that contains SKILL.md: a skill that vendors its repository must
# not feed nested SKILL.md copies into the link or command comparison.
skill_pack_leaf_dirs() {
  find "$1" -type d \( -exec test -f '{}/SKILL.md' \; -prune -print \) 2>/dev/null | sort
}

# skill_pack_tree_manifest <dir>
# One sorted line per entry under <dir>: type, relative path, and a content
# fingerprint. Two trees compare with one string equality. Regular files hash
# their bytes, a symlink compares by its target (a copy whose link points
# elsewhere is a difference, never silently adopted), directories are listed
# so an added empty directory is a difference too, and any other entry (a FIFO
# or socket in a user copy) is listed by type so it can never hide behind an
# identical regular-file tree. Fails when no checksum tool is on PATH: the
# caller must not turn that into a difference.
skill_pack_tree_manifest() {
  local dir="$1" hash entry rel
  hash="$(command -v sha256sum 2>/dev/null)" || return 1
  (
    set -o pipefail
    cd "$dir" || exit 1
    find . -mindepth 1 -print0 \
      | sort -z \
      | while IFS= read -r -d '' entry; do
          rel="${entry#./}"
          if [ -L "$entry" ]; then
            printf 'l %s -> %s\n' "$rel" "$(readlink "$entry")"
          elif [ -d "$entry" ]; then
            printf 'd %s\n' "$rel"
          elif [ -f "$entry" ]; then
            printf 'f %s %s\n' "$rel" "$("$hash" < "$entry")"
          else
            printf 'o %s\n' "$rel"
          fi
        done
  )
}

# skill_pack_copy_state <copy-dir> <baked-dir>
# How a legacy copy compares to the baked skill:
#   identical  - the trees match; the copy carries no user edits
#   different  - a comparison ran and measured a difference
#   uncompared - no comparison could run (no checksum tool, or the walk failed)
skill_pack_copy_state() {
  local copy="$1" baked="$2" left right
  left="$(skill_pack_tree_manifest "$copy")" || { printf '%s\n' uncompared; return 0; }
  right="$(skill_pack_tree_manifest "$baked")" || { printf '%s\n' uncompared; return 0; }
  if [ "$left" = "$right" ]; then
    printf '%s\n' identical
  else
    printf '%s\n' different
  fi
}

# skill_pack_copy_reconcile <copy-dir> <baked-dir>
# Reconcile one legacy copy with the baked skill and print the state it
# measured: an identical copy is replaced by a link to the baked skill
# (adopted); a copy that differs, or one no comparison could measure, is left
# as user state. The caller reports the state, so its log can only claim a
# difference this function measured.
skill_pack_copy_reconcile() {
  local copy="$1" baked="$2" state
  state="$(skill_pack_copy_state "$copy" "$baked")"
  if [ "$state" = identical ]; then
    rm -rf "$copy" || return 1
    ln -sfn "$baked" "$copy" || return 1
  fi
  printf '%s\n' "$state"
}

# skill_pack_keep_reason <state>
# The boot log's reason for keeping a legacy copy in <state>. A measured
# difference and a comparison that never ran must never share wording, so the
# two reasons are one home and each says only what the boot knows.
skill_pack_keep_reason() {
  case "$1" in
    different)  printf '%s\n' 'differs from the baked skill' ;;
    uncompared) printf '%s\n' 'not compared: comparison unavailable' ;;
    *) return 1 ;;
  esac
}
