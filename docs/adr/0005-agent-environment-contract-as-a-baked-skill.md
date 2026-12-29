# The agent-facing environment contract ships as a baked skill

What a session needs to know about its environment — where it is (disposable container, the volume is the truth), what is safe (filesystem freedom, passwordless sudo), its limits (image gaps are reported, never patched at runtime; runtime installs evaporate; versions are pinned; baked skills are image-owned), how to verify itself (doctor), and how to preview work over SSH — lives in an image-owned skill installed beside the browser-contract skill and linked into the agent homes at boot. Repo docs stay maintainer-facing; AGENTS.md carries only a context pointer that names the skill and its trigger branches.

Rejected alternatives: documenting it only in the repo-facing docs (sessions never load them), a man page or external wiki (nothing puts the wording into the agent's context), the full text inside AGENTS.md (always-loaded cost on every turn; a pointer's wording decides retrieval), and hosting it in the skillbook repo (it is this image's own contract, versioned with this image like the browser skill).

Consequence: the skill is Initial state — rebuildable, and edits to a linked skill inside a live container evaporate with the container. Content is Global English per the technical-writing standard, as is the AGENTS.md pointer.

**Superseded in part by ADR-0011.** The environment contract is now
always-loaded at the volume root (`/config/AGENTS.md`); the
`dev-server-environment` skill carries the detailed playbook. The decision to
keep one image-owned contract, versioned with the image, still holds.
