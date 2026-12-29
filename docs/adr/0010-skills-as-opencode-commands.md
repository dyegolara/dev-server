# Baked skills are published as OpenCode commands

**Refined by ADR-0012** on eligibility, the leaf-shaped walk and duplicate ids.

OpenCode discovers every `SKILL.md`, but its Agent Client Protocol surface
advertises **commands**, not skills. Kepler's global-skills list (the
`kepler-global-skills` repo) reads exactly that surface, so a skill that is not
a command never reaches the operator's composer and is never suggested. The
symptom that exposed this: `/grill-with-spec` was installed, loadable by the
model through the `skill` tool, and still absent from the suggestions. A skill
marked `disable-model-invocation: true` is hidden from the model's skill
guidance as well, so nothing else surfaced it.

The image bridges the two. At build, `docker/skill-commands.mjs` walks the
baked packs and generates one OpenCode command per skill: the command name is
the skill directory (the identifier OpenCode and `/api/skill` use), its
description is the skill's own description (so prompt matching sees the same
text), and its template tells the model to load that skill with the `skill`
tool. At boot the entrypoint merges the registry into
`~/.config/opencode/opencode.json` under `commands` - an image-owned key,
surgically merged so the rest of the file is untouched. The names the image
owns are recorded in `/config/.dev-server/opencode-skill-commands`; a skill
leaving the image removes its command on the next boot, and a user command
with a different name is never touched.

This also makes the chain skills work: `grill-with-spec`, `dev-flow`,
`implement-spec`, `code-review-loop` and `create-pr` are user-invocable only
by design, and the command is now that user-invocable entry point. The model
can load them by name once the command asks for it (verified against
`opencode` 2.1.4).

Rejected: patching Kepler to read `/api/skill` (a client-side change, outside
this image, and it would only fix one client), setting
`metadata.opencode/autoinvoke: true` on the skills (it defeats
`disable-model-invocation` and still does not create a slash command), copying
command files into `~/.config/opencode/command/` (OpenCode v2 does not load
file-based commands; verified), exposing only the user-invocable skills
(model-invocable skills would still be absent from the operator's suggestion
list, and the list would split by an implementation detail), and project-level
commands (skills are global, not per-repository).

Consequence: the OpenCode `/` menu carries one entry per baked skill. Command
names are image-owned: a user command that collides with a baked skill name is
replaced, and a skill the user adds to their home needs its own command (the
image only bridges what it bakes). Freshness follows the image: a rebuild
regenerates the registry, and the boot merge re-asserts it on existing
volumes. `doctor` checks that `/grill-with-spec` is registered, which is the
observable contract - a skill that is loaded but not advertised is invisible
to the operator.
