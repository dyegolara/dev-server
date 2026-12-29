# Boot runs hc update

The image publishes `/usr/local/bin/hc`, a symlink to the binary under `/opt/herdr-core`. The public installer writes `~/.local/bin/herdr-core` and adds `~/.local/bin/hc` only when `command -v hc` fails. That image name is already on PATH, so the home name never appears. An update then sits in the home while the shell keeps running the image binary. A recreate restores that image binary, and the home file is never the one on PATH.

Every container start runs `hc update` as the dev user, with home `/config`, so the new binary lands in `~/.local/bin` on the volume. If `~/.local/bin/hc` is missing after that, boot creates a symlink there to `~/.local/bin/herdr-core`. A person can run `hc update` later. Boot does not start a timer. The entrypoint does not call `hc server start`. A successful settings API background refresh may start the core, because `hc server restart --fresh` starts a stopped core with that shell's environment (ADR-0016, ADR-0022); before 2.0.0 dev-env sync did that refresh. If the network fails, boot continues. A volume with no home copy still runs `/usr/local/bin/hc`. This replaces the sentence in ADR-0017 that said boot does not run `hc update`.

Rejected: relying on the installer to create `~/.local/bin/hc` while `/usr/local/bin/hc` is on PATH, copying a home binary without running `hc update`, and scheduling the update on a timer.

**Bootstrap when `~/.local/bin/herdr-core` is missing.** Boot copies `/opt/herdr-core/bin/herdr-core` into `~/.local/bin/herdr-core` as the dev user, then runs `hc update` with `PATH` set to `~/.local/bin` ahead of `/usr/bin` and `/bin` so the update targets the volume copy.

**Dev-user PATH.** Boot copies `/etc/skel/.profile` to `~/.profile` when `~/.profile` is absent. An existing `~/.profile` stays. The skel file prepends `~/.local/bin` when that directory exists. SSH sessions are login shells. Bash reads `~/.bash_profile` when that file exists, and it reads `~/.bash_login` when `~/.bash_profile` is absent. In both cases bash skips `~/.profile`. When the file bash will read is a regular file and does not source `~/.profile`, boot appends this block and no other line:

```sh
if [ -f "$HOME/.profile" ]; then
  . "$HOME/.profile"
fi
```

Boot leaves a symlink or a directory as it is. If the write fails, boot logs a warning and still reaches sshd. Boot does not replace the file. When the source line is already present, boot leaves it where it is. A `PATH` assignment below that line can make `command -v hc` resolve `/usr/local/bin/hc` while `~/.local/bin/hc` exists. That case is outside the image. Startup files for other shells are outside this decision. On this volume `~/.bash_profile` already sources `~/.bashrc`, and the skel profile sources `~/.bashrc` for bash, so that login sources `~/.bashrc` twice.

Rejected: prepending `~/.local/bin` from `/etc/profile.d`. That would drop `~/.profile` as the login mechanism.

Boot treats a login file as already sourcing `~/.profile` when `dev_profile_sources_profile` finds `. "$HOME/.profile"`, `. ~/.profile`, or another `.` / `source` line whose target ends in `.profile`. When the login path is a symlink or a directory, boot logs `[dev-server] WARN: login profile <name> is not a regular file; left unchanged`. When the append fails, boot logs `[dev-server] WARN: could not append .profile source to <name>`.

**Update failure.** Boot logs `[dev-server] WARN: hc update failed; image /usr/local/bin/hc remains on PATH when no home copy` and continues to sshd.

When `~/.local/bin/hc` exists, `command -v hc` resolves to it, unless a `PATH` assignment below the source line hides `~/.local/bin`. When the update fails before a home copy exists, `/usr/local/bin/hc` remains the binary on PATH.
