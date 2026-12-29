# resume-wrapper goldens

Characterization goldens for the herdr-resume wrapper terminal
`bash -lc '<agent> --resume <id>; exec bash -l'`.

**Wrapper marker:** the revive rules recognize the resume wrapper as its inner agent
and absorb its child by process ancestry, so these goldens pin the fixed
behaviour:

- the wrapper is one `source=hc` agent row (`mode=tui`) carrying the inner
  `resume_id`; there is no second `source=other` row and no unrevivable item;
- the deploy guard's post-recreate N/N exits 51 on the wrapper row until the
  revive launches it again;
- the revive succeeds and the upgrade exits 0.

Any drift is a failure; do not fix it here.

Files:

- `agents.json`: snapshot row for the wrapper terminal (including `sources`,
  `counts` and `live_agents`).
- `deploy-51.txt`: deploy guard post-recreate missing line (exit 51).
- `driver-0.log`: driver output with deploy 51, successful revive and exit 0.

Driver: `scripts/test-upgrade-golden-resume-wrapper.sh`.
