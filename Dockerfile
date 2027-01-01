# dev-server - replicable Dockerized SSH dev server with agent toolchain
# Base Debian (glibc) - Bun requires glibc, do NOT use alpine.
# Toolchain versions live in toolchain.env (single source of truth); each ARG
# below is an optional override that wins over the file.
FROM debian:12-slim

ARG DEBIAN_FRONTEND=noninteractive

# Optional overrides (empty = take the value from toolchain.env)
ARG NODE_VERSION
ARG GH_VERSION
ARG BUN_VERSION
ARG OPENCODE_PKG
ARG OPENCODE_VERSION
ARG PLAYWRIGHT_VERSION
ARG PLAYWRIGHT_BROWSERS_PATH
ARG COPILOT_PKG
ARG COPILOT_VERSION
ARG CLAUDE_CODE_PKG
ARG CLAUDE_CODE_VERSION
ARG PI_PKG
ARG PI_VERSION
ARG SKILLS_CLI_VERSION
ARG PONYTAIL_REF
ARG PONYTAIL_SKILL_PATH
ARG AGENT_BROWSER_VERSION
ARG MAESTRO_VERSION
ARG VERCEL_VERSION
ARG WRANGLER_VERSION
ARG PNPM_VERSION
ARG COREPACK_HOME
# Repo version baked by deploy.sh (git describe of the source checkout)
ARG DEVSERVER_VERSION=unknown

COPY toolchain.env /tmp/toolchain.env
COPY docker/verify-sha256.sh /usr/local/bin/verify-sha256

# Resolve versions ONCE (toolchain.env + any --build-arg override) and freeze
# them into the image, so every later step just sources that one file. The
# variable list is derived from toolchain.env itself — the single source of
# truth — so the freeze can never drift from the file.
RUN set -eu; \
    chmod +x /usr/local/bin/verify-sha256; \
    . /tmp/toolchain.env; \
    : > /etc/dev-server-toolchain; \
    for v in $(grep -oE '^[A-Z_0-9]+' /tmp/toolchain.env); do \
      eval "val=\${$v:-}"; \
      [ -n "$val" ] || { echo "missing toolchain value: $v" >&2; exit 1; }; \
      printf '%s="%s"\n' "$v" "$val" >> /etc/dev-server-toolchain; \
    done; \
    printf '%s\n' "$DEVSERVER_VERSION" > /etc/dev-server-version; \
    cat /etc/dev-server-toolchain

LABEL org.opencontainers.image.version="${DEVSERVER_VERSION}"

# ---- Base system + ssh + utilities ----
RUN apt-get update && apt-get install -y --no-install-recommends \
      openssh-server sudo git curl ca-certificates rsync wget less procps \
      python3 python3-pip python3-venv xz-utils unzip jq ripgrep fd-find tmux \
      build-essential \
    && rm -rf /var/lib/apt/lists/* \
    # fd-find installs the binary as fdfind; agents (and pi) call it fd
    && ln -sfn /usr/bin/fdfind /usr/local/bin/fd \
    && command -v rg >/dev/null && command -v fd >/dev/null && command -v tmux >/dev/null \
    && command -v gcc >/dev/null && command -v g++ >/dev/null && command -v make >/dev/null \
    && python3 -c 'import venv' \
    # pam_loginuid cannot set the audit loginuid inside containers when the
    # daemon tree already carries one (e.g. dockerd started from an SSH
    # session) -> every sshd session dies with "PAM: pam_open_session():
    # Cannot make/remove an entry for the specified session". Optional is the
    # standard container sshd posture; nothing on the image relies on loginuid.
    && sed -i 's/^session[[:space:]]*required[[:space:]]*pam_loginuid.so/session optional pam_loginuid.so/' /etc/pam.d/sshd \
    && printf '%s\n' 'session required pam_env.so readenv=1 envfile=/run/dev-server/env' >> /etc/pam.d/sshd

# ---- Local PostgreSQL: binaries only (ADR-0009) ----
# The cluster is created in the volume at boot and left stopped; baking one
# here would ship an empty database that the volume copy shadows. contrib
# carries the extensions projects create in migrations (uuid-ossp, pgcrypto,
# ...). There is one cluster on the standard port 5432 and no alias.
RUN apt-get update && apt-get install -y --no-install-recommends \
      postgresql postgresql-contrib \
    && rm -rf /var/lib/apt/lists/* \
    && pg_bin="$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)" \
    && pg_version="$(basename "$(dirname "$pg_bin")")" \
    # the package's default cluster belongs to /var, which is Initial state;
    # the real cluster lives in the volume and is managed by the entrypoint.
    # The drop tolerates an absent package cluster; the assertion after it does
    # not: pg_lsclusters lists every registered cluster by name, so any cluster
    # still registered (a renamed default cluster included) fails the build
    # instead of shipping silently.
    && (pg_dropcluster --stop "$pg_version" main 2>/dev/null || true) \
    && leftover="$(pg_lsclusters -h)" \
    && if [ -n "$leftover" ]; then \
         echo "PostgreSQL registered cluster still present after the drop:" >&2; \
         printf '%s\n' "$leftover" >&2; \
         exit 1; \
       fi \
    && "$pg_bin/psql" --version \
    && test -x "$pg_bin/pg_isready" \
    # The Debian client wrappers look for a cluster under /var/lib; the real
    # cluster lives in the volume. Pin the versioned clients ahead of
    # /usr/bin in the default PATH so every shell (login or not) reaches it.
    && for c in psql pg_isready pg_dump pg_dumpall pg_restore createdb createuser dropdb dropuser vacuumdb reindexdb pg_basebackup; do \
         [ -x "$pg_bin/$c" ] || continue; \
         ln -sfn "$pg_bin/$c" "/usr/local/bin/$c"; \
       done

# ---- Node (no host dependency), checksum-verified ----
RUN set -eu; . /etc/dev-server-toolchain; \
    case "$(dpkg --print-architecture)" in \
      amd64) node_arch=x64 ;; \
      arm64) node_arch=arm64 ;; \
      *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    base="https://nodejs.org/dist/v${NODE_VERSION}"; \
    tar_name="node-v${NODE_VERSION}-linux-${node_arch}.tar.xz"; \
    curl -fsSL "$base/$tar_name" -o /tmp/node.tar.xz; \
    curl -fsSL "$base/SHASUMS256.txt" -o /tmp/SHASUMS256.txt; \
    verify-sha256 /tmp/node.tar.xz /tmp/SHASUMS256.txt "$tar_name"; \
    tar xJf /tmp/node.tar.xz -C /usr/local --strip-components=1; \
    rm -f /tmp/node.tar.xz /tmp/SHASUMS256.txt; \
    node --version

# ---- Global CLI agents (one npm channel; versions frozen by
# resolver-then-freeze; self-updaters stay enabled so a Kepler Update lands
# through the same channel into the same target as the build) ----
RUN set -eu; . /etc/dev-server-toolchain; \
    npm install -g "${COPILOT_PKG}@${COPILOT_VERSION}" "${CLAUDE_CODE_PKG}@${CLAUDE_CODE_VERSION}" "${PI_PKG}@${PI_VERSION}" "${OPENCODE_PKG}@${OPENCODE_VERSION}"; \
    case "$(copilot --version)" in *"$COPILOT_VERSION"*) ;; *) echo "copilot not at frozen version" >&2; exit 1;; esac; \
    case "$(claude --version)" in *"$CLAUDE_CODE_VERSION"*) ;; *) echo "claude not at frozen version" >&2; exit 1;; esac; \
    case "$(pi --version)" in *"$PI_VERSION"*) ;; *) echo "pi not at frozen version" >&2; exit 1;; esac; \
    case "$(opencode --version)" in *"$OPENCODE_VERSION"*) ;; *) echo "opencode not at frozen version" >&2; exit 1;; esac

# ---- Project CLIs: vercel, wrangler, pnpm (ADR-0015) ----
# projects call these by name before a project install
# exists. A runtime npm install -g evaporates on recreation (PITFALLS #21).
# pnpm is the corepack shim, so a repo's packageManager field still wins;
# the prepared pin is the default. The wrapper sources the toolchain record
# so a non-login shell finds the baked cache without COREPACK_HOME already
# set (PITFALLS #18).
RUN set -eu; . /etc/dev-server-toolchain; \
    npm install -g "vercel@${VERCEL_VERSION}" "wrangler@${WRANGLER_VERSION}"; \
    case "$(vercel --version 2>/dev/null)" in *"$VERCEL_VERSION"*) ;; *) echo "vercel not at frozen version" >&2; vercel --version >&2 || true; exit 1;; esac; \
    case "$(wrangler --version 2>/dev/null)" in *"$WRANGLER_VERSION"*) ;; *) echo "wrangler not at frozen version" >&2; wrangler --version >&2 || true; exit 1;; esac; \
    export COREPACK_HOME COREPACK_ENABLE_DOWNLOAD_PROMPT=0; \
    mkdir -p "$COREPACK_HOME"; \
    corepack enable pnpm; \
    corepack prepare "pnpm@${PNPM_VERSION}" --activate; \
    shim="$(command -v pnpm)"; \
    mv "$shim" /usr/local/bin/pnpm.corepack; \
    printf '%s\n' \
      '#!/bin/sh' \
      'if [ -r /etc/dev-server-toolchain ]; then' \
      '  . /etc/dev-server-toolchain' \
      'fi' \
      'export COREPACK_HOME' \
      'exec /usr/local/bin/pnpm.corepack "$@"' \
      > /usr/local/bin/pnpm; \
    chmod 0755 /usr/local/bin/pnpm; \
    test "$(pnpm --version)" = "${PNPM_VERSION}"

# ---- Browser stack: Chromium system dependencies, derived from the pin ----
# Playwright's own dependency installer resolves the package list for the
# pinned version (fonts and Xvfb included), so bumping the pin re-derives the
# set from upstream instead of a frozen list in this repo. A missing package
# fails the build. No arch case is needed here (unlike the node/gh downloads):
# apt and Playwright resolve the host architecture themselves (amd64/arm64).
# Debian's `chromium` is the fallback browser (ADR-0003).
RUN set -eu; . /etc/dev-server-toolchain; \
    apt-get update; \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npx -y "playwright@${PLAYWRIGHT_VERSION}" install-deps chromium; \
    apt-get install -y --no-install-recommends chromium; \
    rm -rf /var/lib/apt/lists/*; \
    chromium --version

# ---- Chromium container flags, image-owned ----
# The browser sandbox cannot start in the container (no user namespaces), and
# a driver such as Maestro's web driver launches Debian's Chromium without
# passing the flag itself. Sourcing the flags here gives every driver and the
# raw CLI the same posture Playwright already uses (ADR-0003, ADR-0014).
COPY docker/chromium-flags /etc/chromium.d/dev-server

# ---- Playwright: pinned CLI + its browsers, image-owned ----
# The CLI is asserted against the pin like every other tool. Browsers download
# to the image-owned path (not a home cache) so every session and any project
# Playwright can use them; the entrypoint hands the directory to the dev user
# at boot. The build asserts the exact revision the pin expects (read from the
# installed Playwright's own browsers.json), so a partial or foreign download
# cannot pass — the same check verify.sh runs on live instances. Only
# Chromium: the other browsers would triple the size for no use case here, and
# the dependency block stays grouped so they can be added later (ADR-0003).
RUN set -eu; . /etc/dev-server-toolchain; \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install -g "playwright@${PLAYWRIGHT_VERSION}"; \
    case "$(playwright --version)" in *"$PLAYWRIGHT_VERSION"*) ;; *) echo "playwright not at pinned version" >&2; exit 1;; esac; \
    PLAYWRIGHT_BROWSERS_PATH="$PLAYWRIGHT_BROWSERS_PATH" playwright install chromium; \
    browsers_json="$(find /usr/local/lib/node_modules -name browsers.json -path '*playwright-core*' | head -1)"; \
    [ -n "$browsers_json" ] || { echo "cannot locate the installed playwright's browsers.json" >&2; exit 1; }; \
    chromium_rev="$(jq -r '.browsers[] | select(.name == "chromium") | .revision' "$browsers_json")"; \
    [ -n "$chromium_rev" ] || { echo "cannot read the chromium revision from $browsers_json" >&2; exit 1; }; \
    [ -d "$PLAYWRIGHT_BROWSERS_PATH/chromium-$chromium_rev" ] || { echo "browsers for the pin missing: expected $PLAYWRIGHT_BROWSERS_PATH/chromium-$chromium_rev" >&2; exit 1; }

# ---- agent-browser: agent-native browser CLI over the baked Chromium ----
# The npm package ships the native binary; it drives Debian's Chromium on PATH
# instead of downloading Chrome for Testing, so the image keeps one browser
# stack (ADR-0003, ADR-0014). The version is asserted like every other tool.
RUN set -eu; . /etc/dev-server-toolchain; \
    npm install -g "agent-browser@${AGENT_BROWSER_VERSION}"; \
    case "$(agent-browser --version)" in *"$AGENT_BROWSER_VERSION"*) ;; *) echo "agent-browser not at frozen version" >&2; exit 1 ;; esac

# ---- Maestro: mobile and web UI testing CLI (JVM) ----
# Maestro is a Java application; the headless JRE 17 is its only system
# dependency. The release zip is checksum-verified and installed image-owned
# under /opt/maestro (its launcher resolves its own home), with one symlink on
# PATH. Device state is deliberately not baked (ADR-0014): a Linux container
# has no iOS simulator, and an Android emulator is host/KVM state.
RUN set -eu; . /etc/dev-server-toolchain; \
    apt-get update; \
    apt-get install -y --no-install-recommends openjdk-17-jre-headless; \
    rm -rf /var/lib/apt/lists/*; \
    java -version 2>&1 | grep -q 'version "17\.' || { echo "java 17 missing" >&2; exit 1; }; \
    base="https://github.com/mobile-dev-inc/maestro/releases/download/cli-${MAESTRO_VERSION}"; \
    curl -fsSL "$base/maestro.zip" -o /tmp/maestro.zip; \
    curl -fsSL "$base/checksums_sha256.txt" -o /tmp/maestro.sums; \
    verify-sha256 /tmp/maestro.zip /tmp/maestro.sums maestro.zip; \
    unzip -oq /tmp/maestro.zip -d /opt; \
    ln -sfn /opt/maestro/bin/maestro /usr/local/bin/maestro; \
    rm -f /tmp/maestro.zip /tmp/maestro.sums; \
    case "$(MAESTRO_CLI_NO_ANALYTICS=1 MAESTRO_DISABLE_UPDATE_CHECK=true maestro --version 2>&1)" in *"$MAESTRO_VERSION"*) ;; *) echo "maestro not at frozen version" >&2; exit 1 ;; esac

# ---- herdr-core (hc): unpinned fallback multiplexer (ADR-0017) ----
# Latest core at build time, checksum-verified, not recorded in the toolchain.
# Boot refreshes the volume copy (ADR-0018); ~/.local/bin wins on PATH when present.
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) hc_target=linux-x86_64 ;; \
      arm64) hc_target=linux-aarch64 ;; \
      *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    curl -fsSL https://releases.herdr.dev/core/latest.json -o /tmp/hc-manifest.json; \
    url="$(jq -r --arg t "$hc_target" '.targets[$t].url' /tmp/hc-manifest.json)"; \
    want="$(jq -r --arg t "$hc_target" '.targets[$t].sha256' /tmp/hc-manifest.json)"; \
    [ -n "$url" ] && [ "$url" != null ] && [ -n "$want" ] || { echo "hc manifest missing $hc_target" >&2; exit 1; }; \
    curl -fsSL "$url" -o /tmp/hc.tar.gz; \
    printf '%s  hc.tar.gz\n' "$want" > /tmp/hc.sums; \
    verify-sha256 /tmp/hc.tar.gz /tmp/hc.sums hc.tar.gz; \
    mkdir -p /opt/herdr-core/bin; \
    tar xzf /tmp/hc.tar.gz -C /opt/herdr-core/bin; \
    chmod 755 /opt/herdr-core/bin/herdr-core; \
    ln -sfn herdr-core /opt/herdr-core/bin/hc; \
    ln -sfn /opt/herdr-core/bin/hc /usr/local/bin/hc; \
    /opt/herdr-core/bin/hc --version; \
    grep -q '^HC_' /etc/dev-server-toolchain && { echo "hc must not be in the toolchain record" >&2; exit 1; } || true; \
    rm -f /tmp/hc-manifest.json /tmp/hc.tar.gz /tmp/hc.sums

# ---- gh CLI, checksum-verified ----
RUN set -eu; . /etc/dev-server-toolchain; \
    case "$(dpkg --print-architecture)" in \
      amd64) gh_arch=amd64 ;; \
      arm64) gh_arch=arm64 ;; \
      *) echo "unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    base="https://github.com/cli/cli/releases/download/v${GH_VERSION}"; \
    asset="gh_${GH_VERSION}_linux_${gh_arch}.tar.gz"; \
    curl -fsSL "$base/$asset" -o /tmp/gh.tgz; \
    curl -fsSL "$base/gh_${GH_VERSION}_checksums.txt" -o /tmp/gh.sums; \
    verify-sha256 /tmp/gh.tgz /tmp/gh.sums "$asset"; \
    tar xzf /tmp/gh.tgz -C /opt; \
    install -m 0755 /opt/gh_*/bin/gh /usr/local/bin/gh; \
    rm -rf /tmp/gh.tgz /tmp/gh.sums /opt/gh_*; \
    gh --version

# ---- Bun (requires glibc) ----
RUN set -eu; . /etc/dev-server-toolchain; \
    curl -fsSL https://bun.sh/install -o /tmp/bun.sh; \
    BUN_INSTALL=/usr/local bash /tmp/bun.sh "bun-v${BUN_VERSION}"; \
    rm -f /tmp/bun.sh; \
    test "$(bun --version)" = "${BUN_VERSION}"

# ---- Skill packs (official skills.sh installer, image-owned) ----
# Both repos document one install path: the skills.sh CLI (npx skills add <repo>).
# The image runs it against a staged home so the skills are Initial state
# (--copy keeps them self-contained); the entrypoint links them into the user's
# home at boot, never overwriting an existing skill in the volume. The CLI
# version is pinned in toolchain.env; skill content is the repos' published
# state at build time - freshness comes from rebuilding, like every toolchain
# piece. The auth skills install from their own published channels, exactly as
# the skillbook's README documents.
RUN set -eu; . /etc/dev-server-toolchain; \
    export HOME=/opt/skill-packs npm_config_cache=/tmp/skills-npmcache; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add mattpocock/skills --global --skill '*' --agent claude-code --copy --yes; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add dyegolara/skillbook --global --skill '*' --agent claude-code --copy --yes; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add dyegolara/lnurl-auth-agents --global --skill lnurl-auth --agent claude-code --copy --yes; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add dyegolara/nostr-auth-agents --global --skill nostr-auth --agent claude-code --copy --yes; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add caldoai/skills --global --skill untangle-codebase --agent claude-code --copy --yes; \
    test -f /opt/skill-packs/.claude/skills/untangle-codebase/SKILL.md; \
    test ! -e /opt/skill-packs/.claude/skills/prune-tests; \
    rm -rf /tmp/skills-npmcache; \
    count=$(find /opt/skill-packs -name SKILL.md | wc -l); \
    echo "skill packs installed: $count skills"; \
    test "$count" -ge 50

# ---- Ponytail (chain-only skill; not linked into agent skill directories) ----
# Only the ponytail skill from DietrichGebert/ponytail at PONYTAIL_REF. Nothing
# else from that repository ships. The staged HOME keeps it outside skill-packs.
RUN set -eu; . /etc/dev-server-toolchain; \
    export HOME=/opt/ponytail npm_config_cache=/tmp/ponytail-npmcache; \
    npx -y "skills@${SKILLS_CLI_VERSION}" add "DietrichGebert/ponytail@${PONYTAIL_REF}" --global --skill ponytail --agent claude-code --copy --yes; \
    rm -rf /tmp/ponytail-npmcache; \
    test "$(jq -r '.skills.ponytail.ref' /opt/ponytail/.agents/.skill-lock.json)" = "$PONYTAIL_REF"; \
    test -f "$PONYTAIL_SKILL_PATH"; \
    ponytail_count="$(find /opt/ponytail -name SKILL.md | wc -l)"; \
    test "$ponytail_count" -eq 1

# ---- dev-server's own agent-facing skills (browser contract, ADR-0003) ----
# Ride in the same directory so the entrypoint's generic linker picks them up
# (never overwrites an existing skill in the volume); asserted so a missing
# file cannot ship silently.
COPY docker/skill-packs/ /opt/skill-packs/
RUN test -f /opt/skill-packs/dev-server-api/SKILL.md \
    && test -f /opt/skill-packs/dev-server-browsers/SKILL.md \
    && test -f /opt/skill-packs/dev-server-environment/SKILL.md \
    && test -f /opt/skill-packs/dev-server-maestro/SKILL.md

# ---- OpenCode skill commands: the ACP bridge (ADR-0010) ----
# OpenCode's ACP surface advertises commands, not skills, and Kepler's global
# skills list reads that surface - so each eligible baked skill becomes one
# command (a non-empty description and a command-shaped id; an ineligible skill
# warns and is skipped, ADR-0012). The registry is generated from the same
# packs the entrypoint links; the entrypoint merges it into the user's OpenCode
# config as an image-owned key.
COPY docker/skill-commands.mjs /usr/local/lib/dev-server/skill-commands.mjs
RUN node /usr/local/lib/dev-server/skill-commands.mjs /opt/skill-packs /opt/dev-server-skill-commands.json \
    && jq -e 'has("untangle-codebase")' /opt/dev-server-skill-commands.json >/dev/null \
    && ! jq -e '.commands.ponytail' /opt/dev-server-skill-commands.json >/dev/null 2>&1

# ---- profile defaults: Copilot allow-all wrapper (image-owned) ----
COPY docker/profile-dev-server.sh /etc/profile.d/dev-server.sh

# ---- doctor + dev-server-mirror: baked payloads with two entry points ----
# verify.sh pipes doctor over SSH after a deploy; the image bakes it on the
# PATH so any session can self-diagnose from inside (ADR-0004). The
# extractor copy lets doctor parse the whitelist from the same single place
# when the function is not already defined. dev-server-mirror is the path-
# mirror payload: the entrypoint applies it at boot, sessions repair a
# missed mirror live (ADR-0006).
COPY docker/doctor.sh /usr/local/bin/doctor
COPY docker/preview.sh /usr/local/bin/preview
COPY docker/mirror.sh /usr/local/bin/dev-server-mirror
COPY docker/postgres.sh /usr/local/lib/dev-server/postgres.sh
COPY docker/environment-contract.sh /usr/local/lib/dev-server/environment-contract.sh
COPY docker/skill-packs.sh /usr/local/lib/dev-server/skill-packs.sh
COPY docker/skill-commands.sh /usr/local/lib/dev-server/skill-commands.sh
COPY docker/agent-defaults.sh /usr/local/lib/dev-server/agent-defaults.sh
COPY docker/session-env.sh /usr/local/lib/dev-server/session-env.sh
COPY docker/hc-volume.sh /usr/local/lib/dev-server/hc-volume.sh
COPY docker/dev-profile.sh /usr/local/lib/dev-server/dev-profile.sh
COPY docker/dev-env-legacy.sh /usr/local/lib/dev-server/dev-env-legacy.sh
COPY docker/hc-refresh-lock.sh /usr/local/lib/dev-server/hc-refresh-lock.sh
COPY docker/hc-upgrade-hold.sh /usr/local/lib/dev-server/hc-upgrade-hold.sh
COPY docker/hc-core-snapshot.sh /usr/local/lib/dev-server/hc-core-snapshot.sh
COPY docker/dev-env-hc-refresh.sh /usr/local/lib/dev-server/dev-env-hc-refresh.sh
COPY docker/seam-clearing.sh /usr/local/lib/dev-server/seam-clearing.sh
COPY docker/settings-api/ /usr/local/lib/dev-server/settings-api/
COPY docker/settings-api-supervisor.sh /usr/local/bin/dev-server-settings-api
COPY docker/hc-resume-record.sh /usr/local/lib/dev-server/hc-resume-record.sh
COPY scripts/lib/hc_resume_watcher.py /usr/local/lib/dev-server/hc_resume_watcher.py
COPY scripts/lib/upgrade_hc_shared.py /usr/local/lib/dev-server/upgrade_hc_shared.py
COPY scripts/lib/upgrade_layout_doc.py /usr/local/lib/dev-server/upgrade_layout_doc.py
COPY scripts/lib/upgrade_contract.py /usr/local/lib/dev-server/upgrade_contract.py
COPY docker/hc-resume-watcher.sh /usr/local/bin/hc-resume-watcher
COPY docker/environment-AGENTS.md /usr/local/share/dev-server/environment-AGENTS.md
COPY scripts/extract-agent-keys.sh /usr/local/lib/dev-server/extract-agent-keys.sh
RUN chmod +x /usr/local/bin/doctor /usr/local/bin/preview /usr/local/bin/dev-server-mirror \
    /usr/local/bin/hc-resume-watcher \
    && touch /etc/dev-server-environment-contract \
    && bash -n /usr/local/bin/doctor \
    && bash -n /usr/local/bin/preview \
    && bash -n /usr/local/bin/dev-server-mirror \
    && bash -n /usr/local/lib/dev-server/session-env.sh \
    && bash -n /usr/local/lib/dev-server/hc-volume.sh \
    && bash -n /usr/local/lib/dev-server/dev-profile.sh \
    && bash -n /usr/local/lib/dev-server/dev-env-legacy.sh \
    && bash -n /usr/local/lib/dev-server/hc-refresh-lock.sh \
    && bash -n /usr/local/lib/dev-server/hc-upgrade-hold.sh \
    && bash -n /usr/local/lib/dev-server/hc-core-snapshot.sh \
    && bash -n /usr/local/lib/dev-server/dev-env-hc-refresh.sh \
    && bash -n /usr/local/lib/dev-server/seam-clearing.sh \
    && bash -n /usr/local/lib/dev-server/settings-api/hc-refresh-driver.sh \
    && bash -n /usr/local/lib/dev-server/hc-resume-record.sh \
    && bash -n /usr/local/bin/hc-resume-watcher \
    && chmod +x /usr/local/bin/dev-server-settings-api \
    && bash -n /usr/local/bin/dev-server-settings-api \
    && for f in /usr/local/lib/dev-server/settings-api/*.mjs; do node --check "$f"; done \
    && test -r /usr/local/lib/dev-server/settings-api/server.mjs \
    && test -r /usr/local/lib/dev-server/settings-api/catalog.mjs \
    && test -r /usr/local/lib/dev-server/settings-api/publish-env.mjs \
    && python3 -c 'import sys; sys.path.insert(0, "/usr/local/lib/dev-server"); import hc_resume_watcher' \
    && test -x /usr/local/bin/doctor \
    && test -x /usr/local/bin/preview \
    && test -x /usr/local/bin/dev-server-mirror \
    && test -r /usr/local/lib/dev-server/postgres.sh \
    && test -r /usr/local/lib/dev-server/environment-contract.sh \
    && test -r /usr/local/lib/dev-server/skill-packs.sh \
    && test -r /usr/local/lib/dev-server/skill-commands.sh \
    && test -r /usr/local/lib/dev-server/agent-defaults.sh \
    && test -s /usr/local/share/dev-server/environment-AGENTS.md \
    && test -r /usr/local/lib/dev-server/extract-agent-keys.sh \
    && test -r /usr/local/lib/dev-server/dev-profile.sh \
    && test -r /usr/local/lib/dev-server/seam-clearing.sh

# ---- sshd config + entrypoint ----
COPY sshd/99-devserver.conf /etc/ssh/sshd_config.d/99-devserver.conf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh && mkdir -p /run/sshd

# ---- Initial state: toolchain ONLY. Everything recoverable lives in /config ----
VOLUME /config
EXPOSE 22

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
