# agent-browser and Maestro ship in the image

Repos that ask agents for browser or mobile UI work expect the tools to be
present at session start. A runtime `npm install -g agent-browser` or a
`curl | bash` Maestro install evaporates on the next recreation, exactly like
every other runtime install (PITFALLS #21). Both tools are therefore Initial
state: pinned in `toolchain.env`, installed by the Dockerfile, and asserted at
build.

**agent-browser** is the agent-native browser CLI. It drives the Debian
Chromium already on `PATH` (ADR-0003) through
`AGENT_BROWSER_EXECUTABLE_PATH`, so the image adds no third browser download.
The tool's own `agent-browser install` is deliberately not run: it would
download Chrome for Testing into the home and create a second browser that
only this CLI uses. Its documentation ships inside the CLI (`agent-browser skills get
core`), so the baked skill points there instead of copying a command list that
drifts with each release.

**Maestro** is a JVM application. The image installs a headless Java 17
runtime and the checksum-verified `cli-<version>` release zip under
`/opt/maestro`, with one symlink on `PATH`. The CLI and the JRE are toolchain;
flows live with the project, and device state is not baked.

**Devices are not baked.** A Linux container has no iOS simulator, and an
Android emulator needs the Android SDK, KVM and gigabytes of system images.
Mobile flows therefore need an Android device or emulator the container can
reach over ADB, or Maestro Cloud. Web flows (beta) run against the baked
Chromium. A missing device is an environment limit, not an image gap: the CLI
still authors and syntax-checks flows offline.

Two smaller decisions follow:

- **Chromium container flags are image-owned.** Debian's launcher sources
  `/etc/chromium.d/*`; a small image file appends
  `--no-sandbox --disable-dev-shm-usage`. The sandbox cannot start in the
  container, and Maestro's web driver launches Chromium without passing the
  flag itself. Playwright already launches unsandboxed, so this makes the
  posture identical for every driver and the raw CLI instead of adding a
  per-driver workaround.
- **The login profile carries the quiet defaults.** agent-browser's executable
  path and Chrome version check, and Maestro's analytics, notification and
  update checks, are exported from the image profile. Session env only reaches
  SSH sessions through that profile (PITFALLS #18); the image is the install
  channel, so the update checks have nothing useful to do.

The agent-facing contract is two baked skills — the extended
`dev-server-browsers` and the new `dev-server-maestro` — linked into the home
at boot and registered as OpenCode commands by the existing walk (ADR-0010).
The always-loaded `/config/AGENTS.md` names both tools and the device limit in
a few lines; the depth stays in the skills (ADR-0011).

Rejected: downloading Chrome for Testing (a second browser, a volume download,
and a second version to keep current), baking an Android SDK or emulator
(gigabytes of system images, KVM-dependent, and still no iOS), auto-registering
Maestro's MCP server in every agent config (four agent-specific config shapes
for an integration each user may not want), copying agent-browser's command
reference into a skill (it drifts from the installed CLI; the CLI already
serves its own version), and installing the upstream agent-browser skill stub
through skills.sh (the one-line pointer to `skills get core` is the same
discovery with one less build dependency).

Consequence: the image grows by roughly 680 MB — 116 MB for agent-browser, 379
MB for Maestro and 185 MB for the JRE. Mobile execution remains a deployment
and device decision; the image guarantees the CLI, the runtime and the docs,
not a device.
