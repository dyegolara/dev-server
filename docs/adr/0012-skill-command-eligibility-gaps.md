# A skill that cannot become a command is skipped with a warning, not a build failure

ADR-0010 promises one OpenCode command per baked skill but was silent about a
skill that cannot become one. A code review raised that gap, and this record
refines ADR-0010 at its edges.

**Eligibility.** A baked skill becomes a command when its description is
non-empty and its id is command-shaped (`^[a-z0-9][a-z0-9._-]*$`,
case-insensitive). A skill failing either is **skipped with a warning** naming
the skill and the reason, on the build's stderr; the build succeeds. The
promise "one command per baked skill" therefore means every *eligible* baked
skill, and ineligibility is visible, never silent. The warning surface is not
only the build log: `doctor` compares the baked skills on disk against the
image-owned command names in the marker and lists any skill left without a
command as a `WARN` line. The hard check stays the `grill-with-spec`
registration — a missing registration is still a broken contract.

**The skill's own `SKILL.md` is authoritative.** A directory containing
`SKILL.md` is a skill; no walk looks for skills inside a skill. The rule has
one shell implementation, `skill_pack_leaf_dirs` in `docker/skill-packs.sh`
(installed at `/usr/local/lib/dev-server/skill-packs.sh`), consumed by both the
boot linker in `entrypoint.sh` and `doctor`'s comparison. The build-time
generator (`docker/skill-commands.mjs`) keeps its own walk because two
languages cannot share one implementation. That split is the accepted shape:
one rule, one shared shell walk, one build-time generator walk; changing the
leaf semantics is a two-site edit (the shared shell function and the
generator). Each site is guarded by a behavior fixture — the command-surface
test's nested-copy case drives Doctor's consumer of the shared walk (the boot
linker consumes the same function, so the rule has one shell implementation),
while the generator test's nested-copy case drives the build walk and its
mixed-case fixture (`MixedCase`) pins the case-insensitive id rule — and the
consistency check pins the library's runtime path across the build and both
consumers, not the `find` expression. A skill directory that vendors its
repository (the auth skills ship nested `SKILL.md` copies) would otherwise feed
the walk several candidates per id, and the last sorted path — a vendored
copy's description — would describe a command whose template loads the root
skill, while the boot linker could point the home link at that same nested copy.
The leaf walk makes the command describe the skill the `skill` tool actually
loads.

**Duplicate ids** — two skill directories with the same basename in different
parents, reachable only if a future install layout or a root pack collides —
resolve to one command deterministically (last path wins) with a warning
naming both paths. The ambiguity is named at build, never resolved in silence.

Rejected: failing the build on ineligible skills (a new build gate hostage to
upstream skill hygiene — a third-party repo adding one description-less skill
would stop every image build), registering with an invented fallback
description (it contradicts "description = the skill's own description") or an
empty one (a suggestion entry with no prompt-matching text), failing the build
on duplicates (inconsistent with the warn-and-skip posture), and skipping both
duplicate commands (removes a working command over an ambiguity the warning
already names).

**Open-gap outcomes.**

- **Byte-identical duplicates still warn.** A duplicate id warns even when the
  two `SKILL.md` copies are byte-identical. The duplicate is an identity/path
  ambiguity — two distinct paths claim one command name — while the boot
  linker's "identical → adopt" rule decides file state (replace a legacy copy
  with a link). Collapsing identical copies in silence would hide the path
  ambiguity until one copy changed, and would make the build compare bytes to
  decide whether to speak. Rejected: silent collapse for byte-identical
  copies (the warning is cheap, and file-state equality is a different
  question from command identity).
- **Warning wording.** Build and doctor warnings name the skill and a reason
  keyword; duplicate warnings name both paths. The tests assert the skill and
  the reason keyword, never the full sentence, so rephrasing a warning around
  its keyword stays a test-safe refactor. Changing a keyword is a contract
  change: the tests pin it.

One gap is accepted rather than undecided: the skills.sh install silently
collapses cross-repo same-id skills (`tdd` and `teach` exist in both
mattpocock/skills and dyegolara/skillbook; the last install wins). The
generator never sees those; asserting no-overwrite at install time is a later
change if it hurts.
