# AGENTS.md

## Agent skills

### Issue tracker

Issues are tracked in GitHub Issues of `dyegolara/dev-server` (`gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Canonical triage labels with their default names (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout: `GLOSSARY.md` + `docs/adr/` at the repo root. See `docs/agents/domain.md`.

### Environment contract (`dev-server-environment` skill)

Sessions inside the container learn their environment from the baked `dev-server-environment` skill (linked into `~/.claude/skills` and `~/.agents/skills`). Reach for it on environment questions, permissions, filesystem safety, image gaps, verification with `doctor`, preview over SSH port-forward, and state that stopped resolving after an update (the path mirror).

### Public surfaces

Issues, pull requests, comments and CI logs are public. Never put house data, host names, private IPs, tokens or session IDs in them, or in repository files. The leak check scans repository files only; apply the same rule to every public message.
