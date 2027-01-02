#!/usr/bin/env bash
# test-untangle-codebase-skill-pack.sh - Dockerfile contract for caldoai/skills.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-untangle-codebase-skill-pack.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

dockerfile="$DIR/Dockerfile"
untangle_skill_md="$FIX/untangle-codebase/SKILL.md"
mkdir -p "$(dirname "$untangle_skill_md")"
cat > "$untangle_skill_md" <<'EOF'
---
name: untangle-codebase
description: fixture
---
EOF

untangle_skill_md_guard() { test -f "$1"; }

echo "== untangle-codebase skill pack install contract =="
grep -qF 'add caldoai/skills --global --skill untangle-codebase' "$dockerfile" \
  && ok "Dockerfile installs only untangle-codebase from caldoai/skills" \
  || bad "Dockerfile missing caldoai/skills untangle-codebase install line"
! grep -qF -- '--skill prune-tests' "$dockerfile" \
  && ok "Dockerfile does not install prune-tests" \
  || bad "Dockerfile installs prune-tests"
! grep -qF 'caldoai/skills@' "$dockerfile" \
  && ok "Dockerfile does not pin caldoai/skills to a commit ref" \
  || bad "Dockerfile pins caldoai/skills to a commit ref"

untangle_skill_md_guard "$untangle_skill_md" \
  && grep -qF 'test -f /opt/skill-packs/.claude/skills/untangle-codebase/SKILL.md' "$dockerfile" \
  && ok "Dockerfile fails build when untangle-codebase SKILL.md is missing" \
  || bad "Dockerfile missing untangle-codebase SKILL.md assertion"
grep -qF 'test ! -e /opt/skill-packs/.claude/skills/prune-tests' "$dockerfile" \
  && ok "Dockerfile fails build when prune-tests is present" \
  || bad "Dockerfile missing prune-tests exclusion assertion"

grep -qF 'has("untangle-codebase")' "$dockerfile" \
  && ok "Dockerfile asserts untangle-codebase in OpenCode command registry" \
  || bad "Dockerfile missing untangle-codebase command registry assertion"

grep -qF 'caldoai/skills' "$DIR/docs/tools.md" \
  && ok "docs/tools.md skill packs section names caldoai/skills" \
  || bad "docs/tools.md missing caldoai/skills in skill packs section"

if command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  mkdir -p "$FIX/skills/untangle-codebase"
  cp "$untangle_skill_md" "$FIX/skills/untangle-codebase/SKILL.md"
  registry="$FIX/registry.json"
  node "$DIR/docker/skill-commands.mjs" "$FIX/skills" "$registry" >/dev/null 2>&1 \
    && jq -e 'has("untangle-codebase")' "$registry" >/dev/null \
    && ok "skill-command generator registers untangle-codebase from fixture" \
    || bad "skill-command generator did not register untangle-codebase"
else
  skipd "node or jq not available"
fi

version="$(tr -d '[:space:]' <"$DIR/VERSION")"
printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
  && ok "VERSION is semver ($version)" \
  || bad "VERSION is not semver: $version"

grep -qxF "## $version" "$DIR/CHANGELOG.md" \
  && ok "CHANGELOG has $version section" \
  || bad "CHANGELOG missing $version section"

echo
if [ "$fail" -eq 0 ]; then
  echo "test-untangle-codebase-skill-pack: $pass passed, $fail failed, $skip skipped"
  exit 0
else
  echo "test-untangle-codebase-skill-pack: $pass passed, $fail failed, $skip skipped" >&2
  exit 1
fi