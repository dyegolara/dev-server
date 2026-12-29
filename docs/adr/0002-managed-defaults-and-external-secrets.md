# Agent defaults are image-managed; secrets come from outside

**Amended by ADR-0016 and ADR-0022 (2026-12-24).** Provider keys now live in
the root-only settings database in the volume, and the generated settings API
token lives in the separate root-only file `/config/.dev-server/api/token` in
the same volume (ADR-0022); ADR-0016's dashboard exception is superseded. The
external-secrets rule below still applies to every injected key that is not a
provider key.

Two governance rules make the zero-touch posture maintainable without ever clobbering user state:

1. **Managed keys.** At every boot the entrypoint re-asserts only the keys the image owns: `permissions.defaultMode` in `~/.claude/settings.json` (the legacy `env.DISABLE_AUTOUPDATER` is deleted, not re-asserted), the v2 allow-all `permissions` rule in `~/.config/opencode/opencode.json` (the legacy string `permission` is deleted), `/config` membership in `~/.copilot/config.json`'s `trustedFolders` (the legacy `autoUpdate` key is deleted), `defaultProjectTrust` in `~/.pi/agent/settings.json`, and `[ui] permission_mode` plus `[ui] yolo` in `~/.grok/config.toml`. When `~/.cursor/cli-config.json` already exists, `approvalMode` is re-asserted to `unrestricted`. The merge is surgical. Every other key and file (including `~/.claude.json`, which holds auth and trust state) is user state, initialized only when missing. Fixes to the posture reach existing volumes on restart, and a user cannot locally opt out of a managed key. Rejected: strict never-overwrite (image fixes would never reach existing volumes) and full-file initialization at boot (would clobber user edits). Updaters stay enabled (ADR-0008).

2. **External secrets.** Per-instance API keys are supplied only from outside the container (deploy-time env file) and published into the session env file before sshd starts, skipping empty values. PAM reads that file on every session open. Unmanaged injected keys are never written to the volume: rotating one is editing the host-side env file and recreating the container. Provider keys are imported once into the root-only settings database in the volume and then managed through the settings API (ADR-0022; this supersedes ADR-0016's dashboard exception).
