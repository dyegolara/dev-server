---
name: dev-server-browsers
description: Use when automating or verifying UI inside this dev-server container - driving agent-browser, running Playwright headless, launching Puppeteer or an MCP browser server, or hitting a "missing shared library" error for Chromium. Explains what is baked into the image, how agent-browser uses the baked Chromium, the executable-path fallback for other browser drivers, and why system libraries are never installed in a live container.
---

# Browsers in this dev-server

A working browser stack is baked into the image. Do not install browsers or
system libraries at runtime: installs in a live container evaporate when the
container is recreated.

## What is baked

- **Playwright** at the pinned version (`grep PLAYWRIGHT /etc/dev-server-toolchain`).
  `playwright screenshot` works headlessly with zero configuration.
- **Browsers**: Chromium under `/opt/ms-playwright` (session env exports
  `PLAYWRIGHT_BROWSERS_PATH` to point there and `PLAYWRIGHT_SKIP_BROWSER_GC=1`
  so the shared directory is never garbage-collected). The directory is
  writable, so a project's own Playwright version can add its revision there.
- **Debian Chromium**: `/usr/bin/chromium`, the fallback any driver can launch
  without configuration.
- **System dependencies**: the full set Playwright defines for Chromium,
  fonts included, so screenshots render real text.
- **agent-browser** at the pinned version (`grep AGENT_BROWSER
  /etc/dev-server-toolchain`). It drives `/usr/bin/chromium`, so no Chrome for
  Testing download is needed.

## agent-browser

`agent-browser` is the agent-native CLI: one short command per step, a
background daemon holding the page between calls, and `snapshot` returning the
accessibility tree with `@eN` refs.

Before the first command, load the guide that ships with the installed CLI:

```bash
agent-browser skills get core
```

Then use the snapshot-and-ref loop:

```bash
agent-browser open https://example.com
agent-browser snapshot -i       # interactive elements with refs
agent-browser click @e1
agent-browser get url
agent-browser close
```

- Refs describe the page at snapshot time. After navigation or a DOM change,
  take a new snapshot before using refs again.
- Use `--session <name>` to isolate parallel tasks; each session gets its own
  daemon and browser.
- Do not run `agent-browser install`: the image already wires
  `AGENT_BROWSER_EXECUTABLE_PATH` to `/usr/bin/chromium`. That command would
  only add a second Chrome to the volume.
- `agent-browser doctor --offline --quick` diagnoses the CLI, browser and
  daemons.
- The image owns the container-required Chromium flags (see
  `/etc/chromium.d/dev-server`); no `--no-sandbox` is needed on the command
  line.

## One-line fallback for other drivers

The baked browsers only serve the pinned Playwright version (each release
couples to an exact browser revision). Anything else - a project on another
Playwright version, Puppeteer, an MCP browser server - drives Debian's
Chromium with its executable-path option:

- Playwright: `chromium.launch({ executablePath: '/usr/bin/chromium' })`
- Puppeteer: `PUPPETEER_EXECUTABLE_PATH=/usr/bin/chromium` (or `executablePath`
  in `launch()`)
- MCP servers that wrap Playwright: pass the same path through whatever
  executable-path argument or config key they accept.

## Raw Chromium CLI

Chromium's sandbox needs user namespaces that containers do not provide. The
image already appends the container flags through `/etc/chromium.d/dev-server`,
so the raw CLI works as-is; the explicit flag below is harmless and keeps the
command portable outside this image:

```bash
chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank
```

## A missing library is an image gap

`error while loading shared libraries: libnss3.so` (or libglib, libatk, ...)
means the image is missing a dependency. Report it and let the image be
rebuilt - never `apt-get install` in the live container: the fix disappears
on the next recreation, and the next session hits the same failure. The
dependency set is derived at build from the Playwright pin
(`npx playwright install-deps chromium`), so the fix is a version bump or a
Dockerfile change, not a shell command.
