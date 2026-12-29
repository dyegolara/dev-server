#!/usr/bin/env bash
# test-skill-packs.sh - proves the boot linker's legacy-copy decision is honest:
#   a. an identical legacy copy is adopted as a link with `diff` hidden from
#      PATH: the comparison must not depend on diffutils, so a host without it
#      still adopts an identical copy (the regression check for the false
#      "differs from the baked skill" keep reason)
#   b. a copy that differs is kept as user state, and the keep reason names
#      the measured difference
#   c. when no comparison can run, the copy is kept with a not-compared reason
#      and is never called different
# The comparison lives in docker/skill-packs.sh, the library the boot linker
# sources, so this test drives the code the image runs.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-skill-packs.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v sha256sum >/dev/null 2>&1; then
  skipd "sha256sum not available (the linker's comparison needs coreutils)"
  echo
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

# shellcheck disable=SC1091
. "$DIR/docker/skill-packs.sh"

# A PATH shim of symlinks to the named host tools. It hides every other tool,
# so a case proves the comparison works without `diff` (or without a checksum
# tool) without touching the host PATH.
shim() { # <dir> <tool...>
  local dir="$1" tool src
  shift
  mkdir -p "$dir"
  for tool in "$@"; do
    src="$(command -v "$tool")" || { echo "shim: $tool not on PATH" >&2; return 1; }
    ln -sfn "$src" "$dir/$tool"
  done
}

PACKS="$FIX/packs"
BAKED="$PACKS/demo"
mkdir -p "$BAKED/scripts"
printf 'name: demo\ndescription: a fixture skill\n' > "$BAKED/SKILL.md"
printf 'echo fixture\n' > "$BAKED/scripts/run.sh"

copy_of() { # <dest>: a fresh byte-identical copy of the baked skill
  mkdir -p "$(dirname "$1")"
  cp -a "$BAKED" "$1"
}

SHIM_NODIFF="$FIX/shim-no-diff"
shim "$SHIM_NODIFF" find sort sha256sum readlink rm ln \
  || bad "could not build the no-diff shim"
SHIM_NOSUM="$FIX/shim-no-checksum"
shim "$SHIM_NOSUM" find sort readlink rm ln \
  || bad "could not build the no-checksum shim"

# the shims must actually hide what each case is about
PATH="$SHIM_NODIFF" command -v diff >/dev/null 2>&1 \
  && bad "the no-diff shim still exposes diff" \
  || ok "the no-diff shim hides diff"
PATH="$SHIM_NOSUM" command -v sha256sum >/dev/null 2>&1 \
  && bad "the no-checksum shim still exposes sha256sum" \
  || ok "the no-checksum shim hides sha256sum"

reconcile() { # <copy> <baked> <path>: the state the linker measured
  local copy="$1" baked="$2" path="$3"
  PATH="$path" skill_pack_copy_reconcile "$copy" "$baked"
}

echo "== identical copy =="
COPY="$FIX/b/demo"
copy_of "$COPY"
out="$(reconcile "$COPY" "$BAKED" "$SHIM_NODIFF")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = identical ] && [ -L "$COPY" ] \
   && [ "$(readlink "$COPY")" = "$BAKED" ]; then
  ok "an identical copy is still adopted with diff hidden from PATH"
else
  bad "identical copy without diff (rc=$rc, state=$out, dest=$(readlink "$COPY" 2>/dev/null))"
fi

echo "== differing copy =="
COPY="$FIX/c/demo"
copy_of "$COPY"
printf 'user edit\n' >> "$COPY/SKILL.md"
out="$(reconcile "$COPY" "$BAKED" "$SHIM_NODIFF")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = different ] && [ -d "$COPY" ] && [ ! -L "$COPY" ] \
   && grep -q 'user edit' "$COPY/SKILL.md"; then
  ok "a differing copy is kept as user state"
else
  bad "differing copy (rc=$rc, state=$out)"
fi
reason="$(skill_pack_keep_reason different)"
case "$reason" in
  *"differs from the baked skill"*) ok "the measured-difference reason names the measured difference" ;;
  *) bad "measured-difference reason: $reason" ;;
esac

COPY="$FIX/c-extra/demo"
copy_of "$COPY"
printf 'extra\n' > "$COPY/extra.txt"
out="$(reconcile "$COPY" "$BAKED" "$SHIM_NODIFF")"
[ "$out" = different ] && ok "an added file measures as a difference" \
  || bad "added-file copy (state=$out)"

COPY="$FIX/c-missing/demo"
copy_of "$COPY"
rm -f "$COPY/scripts/run.sh"
out="$(reconcile "$COPY" "$BAKED" "$SHIM_NODIFF")"
[ "$out" = different ] && ok "a missing file measures as a difference" \
  || bad "missing-file copy (state=$out)"

echo "== no comparison =="
COPY="$FIX/d/demo"
copy_of "$COPY"
out="$(reconcile "$COPY" "$BAKED" "$SHIM_NOSUM")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = uncompared ] && [ -d "$COPY" ] && [ ! -L "$COPY" ] \
   && [ "$(cat "$COPY/SKILL.md")" = "$(cat "$BAKED/SKILL.md")" ]; then
  ok "with no checksum tool the copy is kept, not adopted"
else
  bad "no-comparison copy (rc=$rc, state=$out)"
fi
uncompared_reason="$(skill_pack_keep_reason uncompared)"
case "$uncompared_reason" in
  *"not compared"*) ok "the unmeasured case has a not-compared reason" ;;
  *) bad "not-compared reason: ${uncompared_reason:-<empty>}" ;;
esac
case "$uncompared_reason" in
  *differs*) bad "the not-compared reason claims a difference: $uncompared_reason" ;;
  *) ok "the not-compared reason never claims a difference" ;;
esac
[ "$uncompared_reason" != "$reason" ] && ok "the two keep reasons are distinct" \
  || bad "both keep reasons are the same: $reason"
skill_pack_keep_reason identical >/dev/null 2>&1 \
  && bad "an adopted copy still has a keep reason" \
  || ok "an adopted copy has no keep reason"

echo "== boot linker contract =="
LINKER="$DIR/entrypoint.sh"
grep -qF 'skill_pack_copy_reconcile' "$LINKER" \
  && ok "the linker's copy decision comes from the shared library" \
  || bad "the linker does not consume the shared copy decision"
if grep -qE 'command -v diff|diff -[rq]' "$LINKER"; then
  bad "the linker gates adoption on diff (the false-difference regression)"
else
  ok "the linker does not gate adoption on diff"
fi
grep -qF 'skill_pack_keep_reason' "$LINKER" \
  && ok "the linker's keep line takes its reason from the shared library" \
  || bad "the linker does not take its keep reason from the shared library"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
