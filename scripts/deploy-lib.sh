#!/usr/bin/env bash
# deploy-lib.sh - sourcable host-side helpers for scripts/deploy.sh.
# Sourcing this file is side-effect free; every behavior is a function the
# deploy heredoc calls on the target host. Kept POSIX-ish (no arrays, no
# associative structures) so old bash runs it too.
#
# Glossary: backing store, prune, quiescence gate (see GLOSSARY.md).

# deploy_preflight_space: refuse (return 1) when the daemon's backing store
# has less than DEVSERVER_MIN_FREE_GB (default 5) free. The gate is free
# space from df, never reclaim accounting: removal reports can read zero
# while layers stay shared. The daemon's system-df table always prints as
# advisory context.
deploy_preflight_space() {
  local floor_gb="${DEVSERVER_MIN_FREE_GB:-5}"
  local root free_kb free_gb
  if ! awk -v f="$floor_gb" 'BEGIN { exit !(f ~ /^([0-9]+([.][0-9]*)?|[.][0-9]+)$/ && f > 0) }'; then
    echo "deploy: DEVSERVER_MIN_FREE_GB must be a positive number; got '$floor_gb'" >&2
    return 1
  fi
  root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  if [ -z "$root" ]; then
    echo "deploy: cannot determine the daemon's storage root; refusing to build blind" >&2
    return 1
  fi
  free_kb="$(df -P "$root" 2>/dev/null | awk 'NR==2{print $4}' || true)"
  case "$free_kb" in
    ''|*[!0-9]*)
      # A containerised daemon (Docker Desktop, Colima) keeps its root inside a
      # VM, so this host's df cannot see the path; ask the daemon's own
      # filesystem through a throwaway container instead of refusing blind.
      free_kb="$(docker run --rm -v "$root:$root:ro" alpine df -P "$root" 2>/dev/null | awk 'NR==2{print $4}' || true)"
      ;;
  esac
  case "$free_kb" in
    ''|*[!0-9]*)
      echo "deploy: cannot read free space on $root; refusing to build blind" >&2
      return 1
      ;;
  esac
  free_gb="$(awk -v kb="$free_kb" 'BEGIN{printf "%.1f", kb/1024/1024}')"
  echo "deploy: backing store $root has ${free_gb} GB free (floor ${floor_gb} GB)"
  docker system df 2>/dev/null || true
  if awk -v kb="$free_kb" -v f="$floor_gb" 'BEGIN{exit !(kb < f*1024*1024)}'; then
    echo "deploy: refusing to build with less than ${floor_gb} GB free on $root; for daemon-wide reclaim run: docker builder prune -f && docker image prune -f" >&2
    return 1
  fi
  return 0
}

# deploy_docker runs docker for the image-tag helpers below. upgrade-instance.sh
# overrides it so the calls go through its sudo wrapper.
deploy_docker() { docker "$@"; }

# deploy_image_id <ref>: print the image id; return 0 when found, 1 when the
# tag does not exist, and 2 (with the reason on stderr) when inspect failed.
deploy_image_id() {
  local ref="$1" out rc=0
  out="$(deploy_docker image inspect -f '{{.Id}}' "$ref" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    printf '%s' "$out"
    return 0
  fi
  case "$out" in
    *"No such image"*) return 1 ;;
  esac
  echo "deploy: cannot inspect image $ref: ${out:-image inspect returned no id (exit $rc)}" >&2
  return 2
}

# deploy_image_tagged <id>: true when a tag points to <id> (and on an unreadable
# listing, so an unknown state never deletes an image).
deploy_image_tagged() {
  local id="$1" rows
  rows="$(deploy_docker images --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null)" || return 0
  printf '%s\n' "$rows" | awk -v id="$id" '$1 != "<none>:<none>" && $2 == id { found=1 } END { exit !found }'
}

# deploy_remove_generation <id>: delete an older generation image only when no
# tag points to its id, so another instance's tag on the same id survives.
deploy_remove_generation() {
  local id="$1"
  [ -n "$id" ] || return 0
  if deploy_image_tagged "$id"; then
    return 0
  fi
  deploy_docker rmi "$id" >/dev/null 2>&1 || true
}

# deploy_set_previous <image> [hold-required]: right before the recreate, point
# <image>-prev at the held last good image and verify it, then remove the older
# generation only when no tag points to its id. Runs even when the held image
# is the current build (an unchanged image), so -prev is still set and verified.
# When hold-required is 1 (the container existed or this is the upgrade path),
# a missing or unreadable hold tag fails with a reason before touching the
# container; on a first install a missing hold is a no-op.
deploy_set_previous() {
  local image="$1" required="${2:-0}" hold prevtag
  local hold_id oldprev newprev msg rc=0 oldprev_rc=0
  hold="${image}-prev-hold"
  prevtag="${image}-prev"
  hold_id="$(deploy_image_id "$hold")" || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$hold_id" ]; then
    if [ "$required" = 1 ]; then
      echo "deploy: cannot set $prevtag: held image tag $hold is missing or unreadable" >&2
      return 1
    fi
    return 0
  fi
  oldprev="$(deploy_image_id "$prevtag")" || oldprev_rc=$?
  if [ "$oldprev_rc" -eq 2 ]; then
    return 1
  fi
  if [ "$oldprev_rc" -ne 0 ]; then
    oldprev=""
  fi
  if ! msg="$(deploy_docker tag "$hold_id" "$prevtag" 2>&1)"; then
    echo "deploy: cannot set $prevtag to held image $hold_id: ${msg:-docker tag failed}" >&2
    return 1
  fi
  newprev="$(deploy_image_id "$prevtag")" || rc=$?
  if [ "$rc" -ne 0 ] || [ "$newprev" != "$hold_id" ]; then
    echo "deploy: $prevtag points to '${newprev:-nothing}', not held image $hold_id" >&2
    return 1
  fi
  if [ -n "$oldprev" ] && [ "$oldprev" != "$hold_id" ]; then
    deploy_remove_generation "$oldprev"
  fi
  return 0
}

# deploy_image_hold <container> <image>: before the build, tag the image the
# existing container runs under <image>-prev-hold so moving <image> to the new
# build never leaves it untagged. A first install (no container) has nothing to
# hold. An existing hold tag names the last good image from an earlier failed
# attempt and is kept. Fails with a reason when the running image cannot be
# held or the hold tag cannot be inspected; the caller stops before building or
# touching the container.
deploy_image_hold() {
  local c="$1" image="$2" hold names running_id hold_id msg rc=0
  hold="${image}-prev-hold"
  if ! names="$(deploy_docker ps -a --format '{{.Names}}' 2>&1)"; then
    echo "deploy: cannot list containers to hold the running image: $names" >&2
    return 1
  fi
  if ! printf '%s\n' "$names" | grep -qxF -- "$c"; then
    return 0
  fi
  hold_id="$(deploy_image_id "$hold")" || rc=$?
  if [ "$rc" -eq 2 ]; then
    return 1
  fi
  if [ "$rc" -eq 0 ] && [ -n "$hold_id" ]; then
    return 0
  fi
  if ! running_id="$(deploy_docker inspect -f '{{.Image}}' "$c" 2>/dev/null)"; then
    echo "deploy: cannot read the image of running container $c" >&2
    return 1
  fi
  if [ -z "$running_id" ]; then
    echo "deploy: running container $c has no image id to hold" >&2
    return 1
  fi
  if ! msg="$(deploy_docker tag "$running_id" "$hold" 2>&1)"; then
    echo "deploy: cannot hold the running image $running_id under $hold: ${msg:-docker tag failed}" >&2
    return 1
  fi
  rc=0
  hold_id="$(deploy_image_id "$hold")" || rc=$?
  if [ "$rc" -ne 0 ] || [ "$hold_id" != "$running_id" ]; then
    echo "deploy: cannot hold the running image: $hold points to '${hold_id:-nothing}', not $running_id" >&2
    return 1
  fi
  return 0
}

# deploy_promote_previous <image> [hold-required]: after a successful upgrade,
# drop the hold tag once -prev names the held image. -prev is already set
# before the recreate; this re-ensures it (a no-op when already right) before
# dropping the hold, and fails with a reason when an existing hold cannot be
# read, -prev cannot be set, or the hold tag cannot be dropped.
deploy_promote_previous() {
  local image="$1" required="${2:-0}" hold prevtag hold_id current_id msg rc=0
  hold="${image}-prev-hold"
  prevtag="${image}-prev"
  hold_id="$(deploy_image_id "$hold")" || rc=$?
  if [ "$rc" -eq 2 ]; then
    if [ "$required" = 1 ]; then
      echo "deploy: cannot promote $prevtag: held image tag $hold is unreadable after the upgrade" >&2
      return 1
    fi
    return 0
  fi
  if [ "$rc" -ne 0 ] || [ -z "$hold_id" ]; then
    return 0
  fi
  current_id="$(deploy_image_id "$image")" || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$current_id" ]; then
    echo "deploy: cannot read new image $image to rotate $prevtag" >&2
    return 1
  fi
  deploy_set_previous "$image" || return 1
  if ! msg="$(deploy_docker rmi "$hold" 2>&1)"; then
    echo "deploy: cannot drop $hold after the successful upgrade: ${msg:-docker rmi failed}" >&2
    return 1
  fi
  return 0
}

# deploy_image_from_env <env-file>: the image tag deploy.sh builds and runs for
# that env file (DEVSERVER_IMAGE, else dev-server:$DEVSERVER_USER).
deploy_image_from_env() {
  local env="$1"
  [ -f "$env" ] || return 1
  (
    set -a
    # shellcheck disable=SC1090
    . "$env" >/dev/null 2>&1 || exit 1
    if [ -n "${DEVSERVER_IMAGE:-}" ]; then
      printf '%s' "$DEVSERVER_IMAGE"
    elif [ -n "${DEVSERVER_USER:-}" ]; then
      printf 'dev-server:%s' "$DEVSERVER_USER"
    else
      exit 1
    fi
  ) 2>/dev/null
}

# deploy_prune_cache: builder cache is daemon-wide, so only prune it when
# DEVSERVER_PRUNE_ALL=1.
deploy_prune_cache() {
  if [ "${DEVSERVER_PRUNE_ALL:-0}" = "1" ]; then
    docker builder prune -a -f
  fi
  return 0
}

# >>> gate-container
# Container-side quiescence checks, streamed into the live container by
# deploy_gate (never copied: the block is extracted by its markers, the way
# doctor's occupant-state block is). Reads GATE_HOME (default /config): a
# login session, any agent process, uncommitted work, or commits unreachable
# from any remote each fail the gate with a named reason. Prints reasons on
# stdout; returns 1 when anything blocks.
gate_container_checks() {
  local fail=0 args cmd g r dirty ahead home
  home="${GATE_HOME:-/config}"
  if who 2>/dev/null | grep -q .; then
    echo "gate[live]: active login sessions:"
    who 2>/dev/null | sed 's/^/  /'
    fail=1
  fi
  while read -r args; do
    [ -n "$args" ] || continue
    cmd="${args%% *}"; cmd="${cmd##*/}"
    # Baked agents plus the user-installed ones Kepler adapters spawn from the
    # volume (~/.local/bin): a live cursor-agent/codex/gemini/grok session dies
    # on recreate exactly like an opencode one.
    case "$cmd" in
      opencode|claude|copilot|pi|cursor-agent|codex|gemini|grok)
        echo "gate[live]: active agent process: $args"
        fail=1
        ;;
    esac
  done < <(ps -eo args= 2>/dev/null)
  while read -r g; do
    [ -n "$g" ] || continue
    r="${g%/.git}"
    dirty="$(git -c safe.directory='*' -C "$r" status --porcelain 2>/dev/null || true)"
    if [ -n "$dirty" ]; then
      echo "gate[work]: uncommitted work in $r"
      fail=1
    fi
    ahead="$(git -c safe.directory='*' -C "$r" rev-list --count HEAD --branches --not --remotes 2>/dev/null || echo 0)"
    case "$ahead" in ''|*[!0-9]*) ahead=0 ;; esac
    if [ "$ahead" -gt 0 ]; then
      echo "gate[work]: $ahead unpushed commit(s) in $r"
      fail=1
    fi
  done < <(find "$home" \( -path '*/node_modules' -o -path '*/.cache' -o -path '*/.npm' -o -path '*/.bun' -o -path '*/.venv' -o -path '*/target' -o -path '*/.next' \) -prune -o -name .git -print 2>/dev/null)
  return "$fail"
}
# <<< gate-container

# deploy_gate <container> <uid> <lib-path>: quiescence gate on the target host.
# Passes vacuously on a fresh install (no such container yet). Reasons come in
# two classes, and ONLY one of them is waivable by --force:
#   gate[live]  an active login session or agent process. Recreating the
#               container kills those agents and the client then renders them
#               as Ended with no reopen action; restoring them costs the owner
#               a duplicate row and a model fallback. --force must never waive
#               this class. It needs DEVSERVER_KILL_SESSIONS=<container-name>
#               in the operator's environment, which the env-file cannot set.
#   gate[work]  uncommitted/unpushed work under the home. It survives a
#               recreate untouched, and it is the usual state of a working
#               home, so --force waives it.
# Fails closed: a gate that cannot evaluate and names no reason blocks.
deploy_gate() {
  local c="$1" uid="${2:-0}" src="$3" names out rc=0 live work
  if [ -n "${DEVSERVER_KILL_SESSIONS:-}" ] && [ "$DEVSERVER_KILL_SESSIONS" != "$c" ]; then
    echo "deploy: DEVSERVER_KILL_SESSIONS must be exactly '$c'; refusing (got '$DEVSERVER_KILL_SESSIONS')" >&2
    return 1
  fi
  names="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
  if ! printf '%s\n' "$names" | grep -qx "$c"; then
    echo "deploy: no running $c, quiescence gate vacuous"
    return 0
  fi
  echo "deploy: quiescence gate on $c ..."
  out="$({ sed -n '/^# >>> gate-container/,/^# <<< gate-container/p' "$src"; echo 'gate_container_checks'; } \
      | docker exec -i -u "$uid" "$c" bash -s 2>&1)" || rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  live="$(printf '%s\n' "$out" | grep -c '^gate\[live\]' || true)"
  work="$(printf '%s\n' "$out" | grep -c '^gate\[work\]' || true)"
  live="${live:-0}"; work="${work:-0}"
  if [ "$rc" -ne 0 ] && [ "$live" -eq 0 ] && [ "$work" -eq 0 ]; then
    echo "deploy: quiescence gate could not evaluate $c (exit $rc) and named no reason; refusing to build" >&2
    return 1
  fi
  if [ "$live" -gt 0 ]; then
    if [ -n "${DEVSERVER_KILL_SESSIONS:-}" ]; then
      echo "deploy: killing $live live session(s) — owner-authorized via DEVSERVER_KILL_SESSIONS=$c" >&2
    else
      echo "deploy: BLOCKED by $live live session(s). --force does NOT waive this: recreating kills those agents and the client cannot reopen them." >&2
      echo "deploy: wait until the owner closes them; only on his explicit order, re-run adding DEVSERVER_KILL_SESSIONS=$c" >&2
      return 1
    fi
  fi
  if [ "$work" -gt 0 ]; then
    if [ "${DEVSERVER_FORCE:-0}" = "1" ]; then
      echo "deploy: $work open-work reason(s) waived by --force (that work survives a recreate)" >&2
    else
      echo "deploy: BLOCKED by $work open-work reason(s); re-run with --force to waive them." >&2
      return 1
    fi
  fi
  echo "deploy: quiescence gate passed"
  return 0
}
