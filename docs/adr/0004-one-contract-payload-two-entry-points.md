# The runtime contract check is one payload with two entry points

The checks that validate a live container (managed keys, pinned versions, browser stack, injected keys, git tuning) are one shared script: `verify.sh` pipes it over SSH after a deploy, and the image bakes the same file on the PATH as `doctor` so any agent session can self-diagnose from inside. The payload sources the injected-key extractor only when the function is not already defined, so both entry points parse the whitelist from one place.

Rejected alternatives: a separate, smaller doctor script inside the image (a second copy of the contract that drifts exactly the way PITFALLS #19-21 describe), and keeping the checks inline in `verify.sh` (no in-container self-diagnosis, which is the reason doctor exists).

Consequence: a contract change is a one-place edit. The baked copy is the contract for its own build, like every pinned toolchain piece; freshness comes from rebuilding. The in-container doctor keeps using passwordless sudo for the injected-key sweep, consistent with ADR-0001 (the container is the security boundary).
