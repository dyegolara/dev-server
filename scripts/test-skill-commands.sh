#!/usr/bin/env bash
# test-skill-commands.sh - unit test for the OpenCode skill-command generator
# (ADR-0010, ADR-0012). Fixture skills cover quoted, plain, folded and literal
# descriptions, an empty description, a non-command-shaped id, a mixed-case id,
# a vendored nested SKILL.md copy and a duplicate id; the assertions are the
# registry shape (name = skill id, description = the skill's own description,
# template loads the skill by name), the visible skip/duplicate warnings and
# deterministic ordering.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-skill-commands.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v node >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  skipd "node or jq not available"
  echo; echo "PASS=$pass FAIL=$fail SKIP=$skip"; exit 0
fi

ROOT="$FIX/skills"
mkdir -p "$ROOT/quoted" "$ROOT/plain" "$ROOT/folded" "$ROOT/literal" "$ROOT/missing" \
  "$ROOT/bad-id!" "$ROOT/MixedCase" \
  "$ROOT/root-skill/vendor/skills/root-skill" \
  "$ROOT/dup-a/same" "$ROOT/dup-b/same"
cat > "$ROOT/quoted/SKILL.md" <<'EOF'
---
name: quoted
description: "Quoted: a description with a colon"
---
body
EOF
cat > "$ROOT/plain/SKILL.md" <<'EOF'
---
name: plain
description: Plain description without quotes
---
body
EOF
cat > "$ROOT/folded/SKILL.md" <<'EOF'
---
name: folded
description: >-
  folded
  across
  lines
---
body
EOF
cat > "$ROOT/literal/SKILL.md" <<'EOF'
---
name: literal
description: |-
  literal
  lines
---
body
EOF
cat > "$ROOT/missing/SKILL.md" <<'EOF'
---
name: missing
---
body
EOF
cat > "$ROOT/bad-id!/SKILL.md" <<'EOF'
---
name: bad-id!
description: an exclamation mark is not command-shaped
---
body
EOF
# mixed-case id: the id rule is case-insensitive, so this skill is eligible
cat > "$ROOT/MixedCase/SKILL.md" <<'EOF'
---
name: MixedCase
description: Mixed-case id description
---
body
EOF
# the live auth-skills shape: the skill vendors its repo, so a nested copy has
# the same id and a different description
cat > "$ROOT/root-skill/SKILL.md" <<'EOF'
---
name: root-skill
description: root skill description
---
body
EOF
cat > "$ROOT/root-skill/vendor/skills/root-skill/SKILL.md" <<'EOF'
---
name: root-skill
description: vendored copy description
---
body
EOF
cat > "$ROOT/dup-a/same/SKILL.md" <<'EOF'
---
name: same
description: first copy
---
body
EOF
cat > "$ROOT/dup-b/same/SKILL.md" <<'EOF'
---
name: same
description: second copy
---
body
EOF

out="$FIX/registry.json"
node "$DIR/docker/skill-commands.mjs" "$ROOT" "$out" 2>"$FIX/gen.err"
rc=$?
[ "$rc" -eq 0 ] && ok "generator exits 0 (stderr: $(tr '\n' ' ' <"$FIX/gen.err"))" || bad "generator exit $rc"

jq -e . "$out" >/dev/null 2>&1 && ok "output is valid JSON" || bad "output is not valid JSON"

# The order is asserted as the generator wrote it (keys_unsorted), not a
# re-sorted view: jq's `keys` sorts whatever it reads, which would hide a
# generator that emits a different order. The expected string is
# codepoint order -- uppercase before lowercase -- so a locale-sensitive
# comparison in the generator fails here.
keys="$(jq -r 'keys_unsorted[]' "$out" 2>/dev/null | tr '\n' ' ')"
[ "$keys" = "MixedCase folded literal plain quoted root-skill same " ] \
  && ok "keys are the skill ids in the generator's own codepoint-stable order" \
  || bad "key set/order (got: $keys)"

desc() { jq -r --arg k "$1" '.[$k].description // "<absent>"' "$out" 2>/dev/null; }
tmpl() { jq -r --arg k "$1" '.[$k].template // "<absent>"' "$out" 2>/dev/null; }

[ "$(desc quoted)" = "Quoted: a description with a colon" ] \
  && ok "quoted description is unwrapped" || bad "quoted description: $(desc quoted)"
[ "$(desc plain)" = "Plain description without quotes" ] \
  && ok "plain description is preserved" || bad "plain description: $(desc plain)"
[ "$(desc folded)" = "folded across lines" ] \
  && ok "folded description is joined" || bad "folded description: $(desc folded)"
[ "$(desc literal)" = $'literal\nlines' ] \
  && ok "literal description keeps its newlines" || bad "literal description: $(desc literal | od -c | head -2)"

# empty description: exit 0 (asserted above), a warning naming the skill and
# the reason, and no command
[ "$(desc missing)" = "<absent>" ] \
  && ok "a skill with an empty description gets no command" || bad "empty-description command exists"
grep -qF -- "missing" "$FIX/gen.err" && grep -qi "description" "$FIX/gen.err" \
  && ok "the empty-description skip warns with the skill and the reason" \
  || bad "empty-description warning: $(cat "$FIX/gen.err")"

# non-command-shaped id: the same warn-and-skip contract
[ "$(desc "bad-id!")" = "<absent>" ] \
  && ok "a skill whose id is not command-shaped gets no command" || bad "non-conforming-id command exists"
grep -qF -- "bad-id!" "$FIX/gen.err" && grep -qi "command-shaped" "$FIX/gen.err" \
  && ok "the non-conforming-id skip warns with the skill and the reason" \
  || bad "non-conforming-id warning: $(cat "$FIX/gen.err")"

# mixed-case id: eligible (the rule is case-insensitive), with its own
# description and no skip/duplicate warning naming it
[ "$(desc MixedCase)" = "Mixed-case id description" ] \
  && ok "a mixed-case id is eligible and keeps its own description" \
  || bad "mixed-case command: $(desc MixedCase)"
! grep -qF -- "MixedCase" "$FIX/gen.err" \
  && ok "the mixed-case skill produces no skip or duplicate warning" \
  || bad "mixed-case warning: $(cat "$FIX/gen.err")"

# leaf walk: the root SKILL.md is the skill; the vendored nested copy is not
# a second candidate and never describes the command
[ "$(desc root-skill)" = "root skill description" ] \
  && [ "$(jq '[keys[] | select(. == "root-skill")] | length' "$out")" = "1" ] \
  && [ "$(jq 'length' "$out")" = "7" ] \
  && ok "a vendored nested SKILL.md copy yields exactly one command with the root description" \
  || bad "nested-copy command/count (got: $(desc root-skill); total $(jq 'length' "$out"))"
! grep -qF -- "vendored copy description" "$out" \
  && ok "the nested copy contributes no command text" || bad "nested copy text in the registry"

# duplicate id: one command, last sorted path wins, warning names both paths
[ "$(desc same)" = "second copy" ] && [ "$(jq '[keys[] | select(. == "same")] | length' "$out")" = "1" ] \
  && ok "duplicate id collapses to one deterministic command (last path wins)" \
  || bad "duplicate id (got: $(desc same))"
grep -q "duplicate" "$FIX/gen.err" \
  && grep -qF -- "$ROOT/dup-a/same" "$FIX/gen.err" \
  && grep -qF -- "$ROOT/dup-b/same" "$FIX/gen.err" \
  && ok "the duplicate warning names both paths" \
  || bad "duplicate warning: $(cat "$FIX/gen.err")"

for k in quoted plain folded literal MixedCase root-skill same; do
  [ "$(tmpl "$k")" = "Load the \"$k\" skill with the skill tool, then follow its instructions.

\$ARGUMENTS" ] && ok "template for $k loads the skill by name" || bad "template for $k: $(tmpl "$k")"
done

cp "$out" "$FIX/first.json"
node "$DIR/docker/skill-commands.mjs" "$ROOT" "$out" >/dev/null 2>&1
cmp -s "$FIX/first.json" "$out" && ok "two runs are byte-identical" || bad "generator output is not deterministic"

echo
echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
