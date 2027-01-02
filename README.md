![dev-server: a remote development machine for coding agents, in one Docker container](docs/assets/banner.svg)

# dev-server

[![test-all workflow status](https://img.shields.io/github/actions/workflow/status/dyegolara/dev-server/test.yml?label=test-all)](https://github.com/dyegolara/dev-server/actions/workflows/test.yml) [![version 2.6.5](https://img.shields.io/badge/version-2.6.5-blue.svg)](VERSION) [![MIT license](https://img.shields.io/github/license/dyegolara/dev-server?label=license)](LICENSE)

A remote development machine for coding agents, in one Docker container.

You connect over SSH and find Claude Code, OpenCode, GitHub Copilot CLI and pi already installed, together with Node.js, Python, Chromium, Playwright and PostgreSQL. Your repos, sessions and logins live in a volume, so you can rebuild the container without losing them.

Use it to keep agents working on a server while your laptop is closed, or to give each project or person a separate machine on the same host.

## Before you start

You need:

- A Linux host with Docker, on amd64 or arm64. The image takes about 11 GB of disk.
- An SSH key.
- Bash and standard Unix tools on the computer that runs the deploy. To deploy to another host, you also need `rsync` and SSH access to it.

> **Agents run without asking for permission.** The container is the security boundary: an agent can change anything inside it, including your repos and the credentials you put there. Give each container only the access that its work needs. [ADR-0001](docs/adr/0001-agent-permissions-allowed-by-default.md) explains why.

## Quick start

```mermaid
flowchart LR
  computer["Your computer"]
  subgraph host["Docker host"]
    container["Container"] --> agents["Agents work here"]
  end
  computer -->|"SSH"| container
```

1. Clone the repo and create a settings file:

	```bash
	git clone https://github.com/dyegolara/dev-server.git
	cd dev-server
	cp .env.example .env.my-server
	```

2. Encode your public SSH key:

	```bash
	base64 < ~/.ssh/id_ed25519.pub | tr -d '\n'
	```

3. Edit `.env.my-server`:

	| Variable | Example | What it is |
	|---|---|---|
	| `CONTAINER_NAME` | `my-server` | Name of the container |
	| `DEVSERVER_USER` | `ana` | Your user inside the container |
	| `DEVSERVER_PORT` | `2222` | SSH port on the host |
	| `VOLUME_PATH` | `/srv/dev-server/ana` | Folder on the host that keeps your data |
	| `DEVSERVER_AUTHORIZED_KEYS_B64` | output of step 2 | Who can connect |

4. Build the image and start the container:

	```bash
	./scripts/deploy.sh .env.my-server              # on this machine
	./scripts/deploy.sh .env.my-server user@host    # on another host
	```

5. The first boot can take about a minute before SSH answers. Then connect and check that everything works:

	```bash
	ssh -p 2222 ana@localhost
	doctor --quick
	```

Then log in to the agent you want to use and clone your repos under `/config`, which is your home directory. Everything there survives an update. See [Install and configure](docs/install.md) for the other settings.

## What is inside

| For | Included |
|---|---|
| Coding agents | Claude Code, OpenCode, GitHub Copilot CLI, pi, and a set of [agent skills](docs/tools.md#agent-skills) |
| Languages and build tools | Node.js, npm, pnpm, Bun, Python 3, Java 17, C and C++ compilers |
| Browser and UI tests | Chromium, Playwright, agent-browser, Maestro |
| Data | PostgreSQL, stopped until you start it |
| Deploy and Git | git, `gh`, Vercel CLI, Wrangler |
| Checks | `doctor` reports the state of the machine, and `preview <port>` prints the command that opens your app on your computer |

There is no Docker inside the container.

## How it works

The container is disposable and the volume is not. An update builds a new image, replaces the container and mounts the same volume.

```mermaid
flowchart LR
  update["An update builds a new image"] --> replaced["The update replaces the container"]
  replaced -->|"mounts the same volume"| volume[("The volume stays<br/>repos, sessions, logins, settings")]
```

| Kept in the volume | Replaced with the image |
|---|---|
| Repos, agent sessions, logins, SSH host keys, PostgreSQL data, settings | Tools and their versions |

An update ends the running processes. `scripts/upgrade-instance.sh` first lists which sessions would come back and which would not, and then restores the ones it can. See [Update a server](docs/updating.md).

## Settings API

Each dev-server has an HTTP API that stores which agent and model runs each step of an automated workflow, together with the provider keys. It also reports the state of those workflows. You do not need it to use the machine over SSH. See the [API reference](docs/api.md).
It also serves [MCP](docs/api.md#mcp) at `POST /mcp` with a read token.

## Documentation

| Read | To |
|---|---|
| [Install and configure](docs/install.md) | Set up a server, its network, keys and secrets, or move data from another machine |
| [Update a server](docs/updating.md) | Preview an update, run it, and go back to the previous image |
| [Tools](docs/tools.md) | Use the browsers, Maestro, PostgreSQL, `doctor` and `preview` |
| [API reference](docs/api.md) | Read or change settings, keys and chains |
| [Troubleshooting](docs/troubleshooting.md) | Fix common problems |
| [Upgrade reference](docs/upgrade-reference.md) | Look up exit codes, the plan format and what is restored |
| [Glossary](GLOSSARY.md) and [decisions](docs/adr/) | Learn the terms and why it is built this way |

## Contribute

Pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers the checks, the version rule and what not to post in a public repo.

## License

[MIT](LICENSE)
