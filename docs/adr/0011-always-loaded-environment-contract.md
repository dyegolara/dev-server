# The environment contract is always-loaded at the volume root

ADR-0005 put the agent-facing environment contract in a baked skill, on the
argument that a skill is loaded on demand and keeps the always-on cost low.
The cost showed up as the failure mode: an agent that never loaded the skill
tried to install Docker, looked for a Linear CLI, or patched the live
container — exactly the things the contract exists to prevent. A contract that
is only read after the mistake is not a contract.

The image therefore owns a short `environment-AGENTS.md` source and publishes
it at `/config/AGENTS.md`, the volume root. That path is the standard
`AGENTS.md` location every agent's normal discovery already reads, so no
per-agent injection machinery and no copy per agent is needed. The document
carries the rules that apply in every session: the container is disposable and
the volume is the truth; there is no Docker daemon or socket; Linear is reached
through the GitKraken MCP server; Local Postgres is installed, initialized and
stopped by default, with the exact `pg_ctl` start/status/stop commands and the
`localhost:5432` connection; baked skills are `/<name>` commands and
`/skills`; and `doctor`, `preview` and `doctor --report-gap` are the
verification and image-gap path. ADR-0017 supersedes the earlier rule that
routed orchestration through Kepler.

The document stays short on purpose. The **`dev-server-environment` skill
carries the depth** — paths, permissions, the path mirror, previews, image
gaps, the full Postgres playbook — and the contract names it as the disclosed
next step. Always-loaded material earns its context cost only when every branch
needs it; everything branch-specific lives behind the skill pointer.

Boot semantics protect user state. A missing `/config/AGENTS.md` is created as
a link to the image source. A link into the image's own source directory is
refreshed at every boot, so a rebuild lands its fixes on existing volumes. A
regular file, or a symlink the user owns outside the image's own source
directory, is left untouched. A user-created link into the source directory is
still image content: the refresh rule above applies. `doctor` hard-checks
delivery: the path is the image link, or an existing user file (or a user
symlink that resolves to one) is reported as user state; a missing path, a
dangling link, or an existing path that is not the image link and does not
resolve to a regular file is a broken contract, not a warning.

ADR-0005 is superseded in its skill-only conclusion. Its other reasoning — one
image-owned contract, versioned with the image, Global English wording — still
holds; the delivery location is what changed.

Rejected: keeping the contract as a skill only (the failure that started this
ADR), injecting the text into each agent separately (several copies, several
formats, and a new integration per agent), putting the full skill text in the
volume-root `AGENTS.md` (always-loaded cost on every turn, and the skill is the
right place for depth), copying the file instead of linking it (a rebuild
would not refresh it, and the copy would shadow the image), and letting the
image overwrite whatever is at `/config/AGENTS.md` (it would clobber user
state and violate the volume-is-the-truth rule).

Consequence: the image publishes one short file at one standard path. The
source is fixture-tested for its required sections and delivery behavior;
`doctor` and the repo's consistency check keep the runtime path in sync. A
user who writes their own `/config/AGENTS.md` keeps it and receives no image
updates to that file.
