#!/usr/bin/env bash
# test-kepler-annex-session-env.sh - locks the Kepler annex session env
# wording on the environment skill.
# The Kepler annex lists Kepler tools and does not prefer them. PI_MODEL,
# PI_PROVIDER, and PI_REASONING_LEVEL stay deploy-time configuration for every
# session. The annex does not give those three to a pi session under
# kepler-server. "What is safe" keeps its deploy-time statement. The skill
# stays one file.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$DIR/docker/skill-packs/dev-server-environment/SKILL.md"
PACK="$DIR/docker/skill-packs/dev-server-environment"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

section() {
  awk -v name="$1" '
    $0 == "## " name { grab = 1; next }
    grab && /^## / { exit }
    grab { print }
  ' "$SKILL"
}

# One sentence can wrap. The contract is the sentence, not the line break.
flat() { tr '\n' ' ' | tr -s ' '; }

echo "== one skill file =="
file_count="$(find "$PACK" -type f | wc -l | tr -d ' ')"
if [ "$file_count" -eq 1 ] && [ -f "$SKILL" ]; then
  ok "the environment skill is a single file"
else
  bad "environment skill file count is $file_count"
fi

echo "== What is safe =="
safe="$(section "What is safe")"
if printf '%s\n' "$safe" | flat | grep -qF 'model, provider and reasoning level come from the deploy-time configuration'; then
  ok "What is safe keeps the deploy-time model, provider, and reasoning level"
else
  bad "What is safe lost the deploy-time model, provider, and reasoning level"
fi

echo "== every session =="
every='`PI_MODEL`, `PI_PROVIDER`, and `PI_REASONING_LEVEL` come from the deploy-time configuration for every session.'
if flat < "$SKILL" | grep -qF "$every"; then
  ok "the three settings come from the deploy-time configuration for every session"
else
  bad "the skill does not say the three settings come from the deploy-time configuration for every session"
fi

echo "== Kepler annex =="
kepler="$(section "Kepler")"
if printf '%s\n' "$kepler" | grep -qF 'kepler-workspace' \
  && printf '%s\n' "$kepler" | grep -qF 'tasks' \
  && printf '%s\n' "$kepler" | grep -qF 'sessions' \
  && printf '%s\n' "$kepler" | grep -qF 'terminals' \
  && printf '%s\n' "$kepler" | grep -qF 'worktrees'; then
  ok "the annex lists Kepler tools"
else
  bad "the annex does not list Kepler tools"
fi
if printf '%s\n' "$kepler" | grep -qi 'prefer'; then
  bad "the annex tells the reader to prefer Kepler tools"
else
  ok "the annex does not tell the reader to prefer Kepler tools"
fi

limited=0
para=""
check_para() {
  printf '%s\n' "$1" | grep -qi 'pi. session' || return 0
  printf '%s\n' "$1" | grep -q 'kepler-server' || return 0
  if printf '%s\n' "$1" | grep -qE 'PI_MODEL|PI_PROVIDER|PI_REASONING_LEVEL|PI_\*'; then
    limited=1
  fi
}
while IFS= read -r line || [ -n "$line" ]; do
  if [ -z "$line" ]; then
    [ -n "$para" ] && check_para "$para"
    para=""
  else
    para="${para}${line}"$'\n'
  fi
done <<EOF
$kepler
EOF
[ -n "$para" ] && check_para "$para"
if [ "$limited" -eq 0 ]; then
  ok "the annex does not limit the three settings to a pi session under kepler-server"
else
  bad "the annex limits the three settings to a pi session under kepler-server"
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
