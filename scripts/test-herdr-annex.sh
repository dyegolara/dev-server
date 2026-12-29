#!/usr/bin/env bash
# test-herdr-annex.sh - locks the Herdr annex wording on the environment skill.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="$DIR/docker/skill-packs/dev-server-environment/SKILL.md"
PACK="$DIR/docker/skill-packs/dev-server-environment"
SHORT="$DIR/docker/environment-AGENTS.md"
GLOSSARY="$DIR/GLOSSARY.md"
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

flat() { tr '\n' ' ' | tr -s ' '; }

echo "== one skill file =="
file_count="$(find "$PACK" -type f | wc -l | tr -d ' ')"
if [ "$file_count" -eq 1 ] && [ -f "$SKILL" ]; then
  ok "the environment skill is a single file"
else
  bad "environment skill file count is $file_count"
fi

echo "== Herdr beside Kepler =="
if awk '
  /^## Herdr$/ { in_h = 1; next }
  in_h && /^## Kepler$/ { found = 1; exit }
  in_h && /^## / { bad = 1; exit }
  END { exit (found && !bad) ? 0 : 1 }
' "$SKILL"; then
  ok "Herdr and Kepler annex sections are adjacent"
else
  bad "Herdr and Kepler annex sections are not adjacent"
fi

echo "== short contract has no hc or Herdr =="
if grep -qiE '\bhc\b|herdr' "$SHORT"; then
  bad "environment-AGENTS.md names hc or Herdr"
else
  ok "environment-AGENTS.md names neither hc nor Herdr"
fi

echo "== glossary unchanged for this annex =="
if git -C "$DIR" status --porcelain -- "$GLOSSARY" | grep -q .; then
  bad "GLOSSARY.md was modified (no new glossary term for the Herdr annex)"
else
  ok "GLOSSARY.md was not modified"
fi

echo "== Herdr annex =="
herdr="$(section "Herdr")"
if [ -n "$herdr" ]; then
  ok "the skill has a Herdr section"
else
  bad "the skill has no Herdr section"
fi

check_herdr() {
  if printf '%s\n' "$herdr" | grep -qF "$1"; then
    ok "$2"
  else
    bad "$2"
  fi
}

check_herdr 'HC_TERMINAL_ID' 'Herdr applies when HC_TERMINAL_ID is set'
check_herdr 'address of this hc terminal' 'HC_TERMINAL_ID is the hc terminal address'
check_herdr 'The multiplexer is hc' 'the annex calls the multiplexer hc'
check_herdr 'hc --skill' 'the annex points at hc --skill'
if printf '%s\n' "$herdr" | grep -qi 'Herdr TUI'; then
  bad 'the annex mentions Herdr TUI'
else
  ok 'the annex does not mention Herdr TUI'
fi
check_herdr 'home copy of hc wins on PATH' 'home hc wins on PATH'
check_herdr 'image copy is the fallback' 'image copy is the fallback'
check_herdr 'recreate kills the processes' 'recreate kills processes'
check_herdr 'hc state in the home remains' 'hc state in the home survives recreate'
check_herdr 'linger does not keep the core' 'linger does not keep the core'
check_herdr 'templates do not install agents' 'hc templates do not install agents'
check_herdr 'hc does not draw windows' 'hc does not draw windows'
check_herdr 'the Herdr app does' 'the Herdr app draws windows'
check_herdr 'path mirror' 'the path mirror stays in the contract'
check_herdr 'hc does not store repo paths' 'hc does not claim to store repo paths'
check_herdr 'reopens the agents' 'the image reopens the agents'
check_herdr "hc's stop command" 'the person parks with hc stop command'
check_herdr 'stopped core is healthy' 'a stopped core is healthy'
check_herdr 'hc server start' 'the annex names hc server start'
check_herdr 'hc server stop' 'the annex names hc server stop'
if printf '%s\n' "$herdr" | flat | grep -qE 'Do not run .hc server start. or .hc server stop'; then
  ok 'the agent must not run hc server start or stop'
else
  bad 'the annex does not forbid hc server start and stop'
fi
check_herdr 'on PATH is not the door' 'hc on PATH is not the door'
check_herdr 'kepler-server directory' 'kepler-server directory is not the door'

echo "== Kepler annex door unchanged =="
kepler="$(section "Kepler")"
if printf '%s\n' "$kepler" | grep -qF 'when this session has those tools'; then
  ok 'Kepler annex still uses the session tools door'
else
  bad 'Kepler annex lost the session tools door'
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]