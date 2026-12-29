# dev-server: Copilot runs with every tool, path and URL allowed.
# Lives in the image (not the volume) so it follows rebuilds and cannot
# collide with the user's own shell setup.
copilot() { command copilot --allow-all "$@"; }

# Browser stack: shared image-owned browsers (ADR-0003). Container env never
# reaches SSH sessions (PITFALLS #18), so the login profile exports them:
# every session - and any project's own Playwright - finds the baked browsers.
# The path is pinned in toolchain.env and read here from the image's toolchain
# record, so profile, entrypoint and verify.sh compare the same value.
_dev_server_toolchain="${DEV_SERVER_TOOLCHAIN:-/etc/dev-server-toolchain}"
if [ -r "$_dev_server_toolchain" ]; then
  # shellcheck disable=SC1090
  . "$_dev_server_toolchain"
  export PLAYWRIGHT_BROWSERS_PATH
  export PLAYWRIGHT_SKIP_BROWSER_GC=1
  # corepack's prepared pnpm lives here. The pnpm wrapper also sources the
  # record, so a non-login shell still resolves; this export covers
  # `corepack prepare` itself inside a login shell.
  export COREPACK_HOME
  export PONYTAIL_SKILL_PATH
fi

# Agent-facing UI tooling: agent-browser drives the baked Chromium (no Chrome
# download), and Maestro runs quiet, without its update check (the image is the
# install channel). Container env never reaches SSH sessions (PITFALLS #18), so
# the login profile exports them for every session.
export AGENT_BROWSER_EXECUTABLE_PATH=/usr/bin/chromium
export AGENT_BROWSER_NO_VERSION_CHECK=1
export MAESTRO_CLI_NO_ANALYTICS=1
export MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true
export MAESTRO_DISABLE_UPDATE_CHECK=true
