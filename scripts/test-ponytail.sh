#!/usr/bin/env bash
# test-ponytail.sh - ponytail chain install contract.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$DIR/scripts/lib/doctor-harness.sh"
FIX="$(mktemp -d /tmp/test-ponytail.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

profile_ponytail_export() {
  local home="${1:?}" record="${2:?}" profile="${3:-$DIR/docker/profile-dev-server.sh}"
  env -i HOME="$home" DEV_SERVER_TOOLCHAIN="$record" bash -ce "
    . $(printf '%q' "$profile")
    bash -c 'printf %s \"\${PONYTAIL_SKILL_PATH:-}\"'
  " 2>/dev/null || true
}

run_ponytail_doctor() {
  local HOME_DIR="${1:?}" toolchain_file="${2:-}" skill_commands_json="" ponytail_login_toolchain=""
  local explicit_login=0
  case $# in
    2) ;;
    3) skill_commands_json="$3" ;;
    *)
      skill_commands_json="${3:-}"
      ponytail_login_toolchain="${4:-}"
      explicit_login=1
      ;;
  esac
  if [ "$explicit_login" -eq 0 ] && [ -n "$toolchain_file" ]; then
    ponytail_login_toolchain="$toolchain_file"
  fi
  local env_args=()
  [ -n "$toolchain_file" ] && env_args+=(toolchain_file="$toolchain_file")
  [ -n "$skill_commands_json" ] && env_args+=(skill_commands_json="$skill_commands_json")
  [ -n "$ponytail_login_toolchain" ] && env_args+=(ponytail_login_toolchain="$ponytail_login_toolchain")
  [ -n "$ponytail_login_toolchain" ] && env_args+=(ponytail_profile_file="$DIR/docker/profile-dev-server.sh")
  env HOME_DIR="$HOME_DIR" "${env_args[@]}" bash "$FIX/ponytail-harness.sh" 2>&1
}

doctor_harness_build "$FIX/ponytail-harness.sh" --section ponytail \
  || bad "ponytail section harness build failed"

home="$FIX/home"
mkdir -p "$home"
skill="$FIX/ponytail/SKILL.md"
mkdir -p "$(dirname "$skill")"
printf 'skill\n' > "$skill"
record="$FIX/record.env"
printf 'PONYTAIL_SKILL_PATH=%q\nPLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright\nCOREPACK_HOME=/opt/corepack\n' \
  "$skill" > "$record"

dockerfile="$DIR/Dockerfile"
entrypoint="$DIR/entrypoint.sh"

ponytail_skill_md_guard() {
  env PONYTAIL_SKILL_PATH="$1" test -f "$1"
}
ponytail_lock_ref_guard() {
  local lock="${1:?}" ref="${2:?}"
  test "$(jq -r '.skills.ponytail.ref' "$lock")" = "$ref"
}
ponytail_commands_guard() {
  ! jq -e '.commands.ponytail' "$1" >/dev/null 2>&1
}
skill_pack_leaf_roots() {
  grep -E 'skill_pack_leaf_dirs[[:space:]]+' "$entrypoint" \
    | sed -n 's/.*skill_pack_leaf_dirs[[:space:]]*\([^[:space:])]*\).*/\1/p'
}

echo "== toolchain and build contract =="
# shellcheck disable=SC1091
set -a; . "$DIR/toolchain.env"; set +a
[ -n "${PONYTAIL_REF:-}" ] \
  && ok "toolchain.env pins PONYTAIL_REF" || bad "toolchain.env missing PONYTAIL_REF"
[ -n "${PONYTAIL_SKILL_PATH:-}" ] \
  && ok "toolchain.env records PONYTAIL_SKILL_PATH" || bad "toolchain.env missing PONYTAIL_SKILL_PATH"

grep -qF 'DietrichGebert/ponytail@${PONYTAIL_REF}' "$dockerfile" \
  && ok "Dockerfile installs ponytail at toolchain PONYTAIL_REF" \
  || bad "Dockerfile missing DietrichGebert/ponytail@\${PONYTAIL_REF} install"
grep -qF -- '--skill ponytail' "$dockerfile" \
  && ! grep -qF -- '--skill ponytail-task' "$dockerfile" \
  && ok "Dockerfile selects only the ponytail skill" \
  || bad "Dockerfile does not scope --skill ponytail"
grep -q 'HOME=/opt/ponytail' "$dockerfile" \
  && ok "ponytail install uses staged HOME outside /opt/skill-packs" \
  || bad "ponytail staged HOME missing"
! grep -q 'ponytail-task-to-pr\|ponytail-review\|ponytail-audit' "$dockerfile" \
  && ok "Dockerfile does not install other ponytail repo artifacts" \
  || bad "Dockerfile mentions other ponytail artifacts"

ponytail_skill_md_guard "$skill" \
  && grep -qF 'test -f "$PONYTAIL_SKILL_PATH"' "$dockerfile" \
  && ok "Dockerfile fails build when ponytail SKILL.md is missing" \
  || bad "Dockerfile missing ponytail SKILL.md assertion"
! ponytail_skill_md_guard "$FIX/missing/SKILL.md" \
  || bad "ponytail SKILL.md guard does not fail on a missing file"

mkdir -p "$FIX/opt/ponytail/.claude/skills/ponytail"
printf 'only\n' > "$FIX/opt/ponytail/.claude/skills/ponytail/SKILL.md"
ponytail_count="$(find "$FIX/opt/ponytail" -name SKILL.md | wc -l)"
[ "$ponytail_count" -eq 1 ] && grep -q 'test "\$ponytail_count" -eq 1' "$dockerfile" \
  && ok "Dockerfile asserts a single ponytail SKILL.md under the staged HOME" \
  || bad "Dockerfile missing single-skill install assert"

printf '{"version":3,"skills":{"ponytail":{"ref":"%s"}}}\n' "$PONYTAIL_REF" \
  > "$FIX/lock-ok.json"
printf '{"version":3,"skills":{"ponytail":{"ref":"main"}}}\n' > "$FIX/lock-bad.json"
ponytail_lock_ref_guard "$FIX/lock-ok.json" "$PONYTAIL_REF" \
  && grep -qF '/opt/ponytail/.agents/.skill-lock.json' "$dockerfile" \
  && grep -qF '.skills.ponytail.ref' "$dockerfile" \
  && ok "Dockerfile asserts ponytail skill lock ref matches PONYTAIL_REF" \
  || bad "Dockerfile missing ponytail lock ref assert"
! ponytail_lock_ref_guard "$FIX/lock-bad.json" "$PONYTAIL_REF" \
  || bad "ponytail lock ref guard does not fail on mismatch"

printf '{"commands":{"a":{"template":"x"}}}\n' > "$FIX/commands-ok.json"
printf '{"commands":{"ponytail":{"template":"x"}}}\n' > "$FIX/commands-bad.json"
ponytail_commands_guard "$FIX/commands-ok.json" \
  && grep -qF '.commands.ponytail' "$dockerfile" \
  && ok "Dockerfile fails build when ponytail is a skill command" \
  || bad "Dockerfile missing ponytail skill-command guard"
! ponytail_commands_guard "$FIX/commands-bad.json" \
  || bad "ponytail skill-command guard does not fail when ponytail is registered"

echo "== login profile and doctor wiring =="
got="$(profile_ponytail_export "$home" "$record")"
[ "$got" = "$skill" ] \
  && ok "login profile exports PONYTAIL_SKILL_PATH to a child shell" \
  || bad "profile export in child (got ${got:-<empty>})"

out="$(run_ponytail_doctor "$home" "$record")"; rc=$?
[ "$rc" -eq 0 ] \
  && echo "$out" | grep -q 'OK    ponytail skill readable' \
  && echo "$out" | grep -q 'OK    ponytail path exported (login shell)' \
  && ok "doctor ponytail section runs file and login export checks" \
  || bad "doctor ponytail wiring (rc=$rc): $out"

link_home="$FIX/link-empty"
mkdir -p "$link_home/.claude/skills" "$link_home/.agents/skills"
out="$(run_ponytail_doctor "$link_home" "$record")"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q 'OK    ponytail not linked as agent skill' \
  && ok "doctor checks ponytail is not linked into agent skill dirs" \
  || bad "doctor link guard happy path (rc=$rc): $out"

printf '{"commands":{"ponytail":{"template":"x"}}}\n' > "$FIX/commands.json"
out="$(run_ponytail_doctor "$home" "$record" "$FIX/commands.json")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail not registered as skill command' \
  && ok "doctor rejects ponytail as a skill command" \
  || bad "doctor command guard (rc=$rc): $out"

echo "== boot linker and skill-command surface =="
# shellcheck disable=SC1091
. "$DIR/docker/skill-packs.sh"
mkdir -p "$FIX/skill-packs/a" "$FIX/skill-packs/b"
cat > "$FIX/skill-packs/a/SKILL.md" <<'EOF'
---
name: a
---
EOF
cat > "$FIX/skill-packs/b/SKILL.md" <<'EOF'
---
name: b
---
EOF
count=0
while IFS= read -r _; do count=$((count + 1)); done < <(skill_pack_leaf_dirs "$FIX/skill-packs")
[ "$count" -eq 2 ] || bad "skill_pack_leaf_dirs fixture count (got $count)"

leaf_ok=1
while IFS= read -r root; do
  [ -n "$root" ] || continue
  [ "$root" = /opt/skill-packs ] || leaf_ok=0
done < <(skill_pack_leaf_roots)
[ "$leaf_ok" -eq 1 ] && [ "$(skill_pack_leaf_roots | wc -l)" -ge 1 ] \
  && ok "entrypoint links only /opt/skill-packs" \
  || bad "entrypoint skill_pack_leaf_dirs root is not /opt/skill-packs"

gen_instr='node /usr/local/lib/dev-server/skill-commands.mjs /opt/skill-packs /opt/dev-server-skill-commands.json'
grep -qF "$gen_instr" "$dockerfile" \
  && ok "Dockerfile passes /opt/skill-packs to the skill-command generator" \
  || bad "Dockerfile missing skill-command generator /opt/skill-packs argument"

if command -v node >/dev/null 2>&1; then
  node "$DIR/docker/skill-commands.mjs" "$FIX/skill-packs" "$FIX/commands.out" >/dev/null 2>&1 \
    && ! jq -e '.commands.ponytail' "$FIX/commands.out" >/dev/null 2>&1 \
    && ok "skill-command generator roots on /opt/skill-packs and omits ponytail" \
    || bad "skill-command generator run from fixture root"
else
  skipd "node not available"
fi

echo "== doctor ponytail failures =="
printf 'PONYTAIL_SKILL_PATH=/no/such/ponytail/SKILL.md\n' > "$FIX/missing.env"
out="$(run_ponytail_doctor "$home" "$FIX/missing.env")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail skill readable' \
  && ok "doctor fails when the skill file is missing" \
  || bad "missing skill file (rc=$rc): $out"

other_skill="$FIX/other-ponytail/SKILL.md"
mkdir -p "$(dirname "$other_skill")"
printf 'skill\n' > "$other_skill"
printf 'PONYTAIL_SKILL_PATH=%q\nPLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright\nCOREPACK_HOME=/opt/corepack\n' \
  "$other_skill" > "$FIX/other-record.env"
out="$(run_ponytail_doctor "$home" "$FIX/other-record.env" "" "")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail path exported' \
  && echo "$out" | grep -q 'OK    ponytail skill readable' \
  && ok "doctor fails when the login export disagrees with the record" \
  || bad "export mismatch (rc=$rc): $out"

echo "== agent skill dir symlink fixtures =="
link_home="$FIX/link-home"
mkdir -p "$link_home/.claude/skills" "$link_home/.agents/skills"

ln -sfn "$skill" "$link_home/.claude/skills/ponytail"
out="$(run_ponytail_doctor "$link_home" "$record")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail not linked as agent skill' \
  && ok "symlink at .claude/skills/ponytail fails doctor" \
  || bad "claude symlink (rc=$rc): $out"
rm -f "$link_home/.claude/skills/ponytail"

ln -sfn "$skill" "$link_home/.agents/skills/ponytail"
out="$(run_ponytail_doctor "$link_home" "$record")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail not linked as agent skill' \
  && ok "symlink at .agents/skills/ponytail fails doctor" \
  || bad "agents symlink (rc=$rc): $out"
rm -f "$link_home/.agents/skills/ponytail"

ln -sfn /no/such/ponytail-target "$link_home/.claude/skills/ponytail"
out="$(run_ponytail_doctor "$link_home" "$record")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q 'MISSING ponytail not linked as agent skill' \
  && ok "dangling symlink at .claude/skills/ponytail fails doctor" \
  || bad "dangling symlink (rc=$rc): $out"

echo
if [ "$fail" -eq 0 ]; then
  echo "test-ponytail: $pass passed, $fail failed, $skip skipped"
  exit 0
else
  echo "test-ponytail: $pass passed, $fail failed, $skip skipped" >&2
  exit 1
fi