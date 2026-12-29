# Project CLIs and a C toolchain ship in the image

Projects deploy through the Vercel CLI and pin pnpm in `packageManager`.
Cloudflare Worker projects run `wrangler deploy` and `wrangler dev`. Native
Node addons need a compiler, and a Python project needs `venv`. None of
these were on `PATH`. A runtime `npm install -g` or `apt-get install`
evaporates on the next recreation (PITFALLS #21), so the next session hits
the same gap.

They are Initial state, same as the agent CLIs.

- **vercel** and **wrangler** are npm globals. Their majors are ranges in
  `toolchain.env` (`^68`, `^4`). The resolver freezes the latest exact at
  build start, and the Dockerfile asserts the frozen version.
- **pnpm is corepack**, not a second copy installed by npm. A repo's
  `packageManager` field stays authoritative. The build runs
  `corepack prepare pnpm@<pin> --activate` into `COREPACK_HOME`
  (`/opt/corepack`, named once in `toolchain.env`). A wrapper at
  `/usr/local/bin/pnpm` sources the toolchain record before exec, because a
  non-login shell never sees the login profile (PITFALLS #18). The login
  profile still exports `COREPACK_HOME` so `corepack prepare` writes to the
  same cache. The entrypoint chowns that directory to the dev user: a
  `packageManager` pin that differs from the baked default can be prepared
  there, and a recreation restores the prepared pin.
- **`build-essential`** and **`python3-venv`** are Debian packages in the
  base layer. `doctor` checks `gcc`, `g++`, `make` and `import venv`.

Left out on purpose: yarn, Deno, Go, Rust, Docker, kubectl, Terraform, and
the cloud CLIs. No repo in this home calls them, and this container has no
Docker daemon to talk to.
