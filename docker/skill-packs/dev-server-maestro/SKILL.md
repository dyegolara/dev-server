---
name: dev-server-maestro
description: Use when writing or running Maestro UI tests inside this dev-server container - authoring YAML flows, checking flow syntax without a device, running web flows against the baked Chromium, driving a reachable Android device or Maestro Cloud, or exposing Maestro to an agent as an MCP server. Explains what the image bakes (CLI plus Java 17, no emulator), the device requirement for mobile flows, and why runtime installs are image gaps.
---

# Maestro in this dev-server

Maestro is baked into the image: the CLI is on `PATH` and a Java 17 runtime is
installed. It is toolchain, like Playwright: the image is the install channel,
so do not update or reinstall it in a live container.

## What is baked, and what is not

- **Baked**: the Maestro CLI at the version in `/etc/dev-server-toolchain`
  (`grep MAESTRO /etc/dev-server-toolchain`), Java 17 headless, and the CLI's
  JARs under `/opt/maestro`.
- **Not baked**: an Android emulator or an iOS simulator. A Linux container has
  no iOS simulator, and an Android emulator needs the Android SDK, KVM and
  gigabytes of system images. `maestro start-device` is therefore not usable
  here by default.
- **Web flows** (beta) run against the baked Debian Chromium; the image
  supplies the container flags, so `--headless` works with no setup.

## Check flows without a device

A flow is a YAML file. `check-syntax` validates it offline, which is the right
loop while authoring:

```bash
maestro check-syntax flows/login.yaml
```

## Web flows

Replace `appId` with `url` and run headless:

```yaml
url: https://example.com
---
- launchApp
- assertVisible: "Example Domain"
```

```bash
maestro test flows/web.yaml --headless
```

The first web run downloads a matching `chromedriver` into
`~/.cache/selenium` (about 20 MB, volume state). Web support is beta; use
`agent-browser` or Playwright when you need the full browser API.

## Mobile flows need a device

A flow with `appId` needs a running Android device or emulator that the
container can reach:

```bash
maestro list-devices            # web target plus any Android devices
maestro test flows/login.yaml   # fails cleanly when no device is present
```

Options, in order of simplicity:

- an Android emulator or physical device reachable over ADB from the container
  (the device must be on a network path the container can reach; a phone on
  another network is not reachable);
- Maestro Cloud: `maestro cloud <app.apk> flows/` with
  `MAESTRO_CLOUD_API_KEY` or `maestro login` (the image injects neither).

A missing device is not an image gap: `maestro check-syntax` still works, and
mobile execution is a deployment or device decision. Never install an Android
SDK or emulator in the live container; it evaporates on recreation and belongs
in the image or the host.

## MCP server

`maestro mcp` starts a stdio MCP server that exposes Maestro's device and
automation commands. It needs the same device as `maestro test`. Example for
Claude Code:

```bash
claude mcp add maestro -- maestro mcp
```

## Limits and image gaps

- The CLI and Java are image-owned; a missing `maestro` or `java` is an image
  gap, not something to install at runtime.
- Analytics and update checks are disabled by the login profile; the image is
  the install channel.
- If a flow needs a device the container cannot reach, report the exact error
  with `doctor --report-gap` and treat it as an environment limit, not a
  broken Maestro install.
