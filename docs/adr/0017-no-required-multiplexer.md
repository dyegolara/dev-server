# The image does not require a multiplexer

The always-loaded contract used to tell every agent that orchestration goes through Kepler, and the glossary called the in-container server Kepler-for-dev-server. Orchestration is the role of the session that is already running. A multiplexer is an optional server of terminals and processes. kepler-server, hc, and Rex are multiplexers, and none is the default.

The product survey behind this decision found that none of the multiplexers requires a Docker socket. Their installers also differ in where state lives: hc and kepler-server install under the home (the volume), while Rex can install under `/usr` or keep state in `/var/lib/rex` outside the volume and its background service needs systemd, which this container does not run.

The image ships hc so a new volume has it, does not start it, and does not pin its version in the toolchain record. An `hc update` lives under `~/.local/bin` and takes PATH precedence over the image copy. Boot runs that update (ADR-0018). kepler-server stays installed by the Kepler client. Rex is not baked. `doctor` requires an `hc` on PATH because the image ships one, and skips kepler-server when `~/.kepler-server` is absent. Whoever recreates the container parks live sessions with the multiplexer they are using. `deploy.sh` does not stop one.

Rejected: making hc the required tool, freezing its version in the toolchain, baking Rex or kepler-server into the image, and a deploy hook that calls one product's stop command.
