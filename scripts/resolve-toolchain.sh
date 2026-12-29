#!/usr/bin/env bash
# resolve-toolchain.sh - resolver-then-freeze: resolves every ^major range in
# toolchain.env to the latest exact version at build start and prints frozen
# KEY=value lines. deploy.sh and `make build` eval this before building, so a
# second build always resolves equal-or-newer (never a silent downgrade); a
# major only moves when its range in toolchain.env moves (explicit decision).
#
# Usage: eval "$(scripts/resolve-toolchain.sh [toolchain.env [previous-record [previous-version current-version]]])"
# An exact version (env override or file value) passes through untouched, so a
# one-off override (OPENCODE_VERSION=2.0.26 ./scripts/deploy.sh ...) still
# works. Any resolution failure exits non-zero: fail closed, no build on
# stale or half-resolved data. Kept POSIX-ish (no arrays) so old bash runs it.
set -euo pipefail

FILE="${1:-toolchain.env}"
[ -r "$FILE" ] || { echo "resolve-toolchain: cannot read $FILE" >&2; exit 1; }
PREVIOUS_RECORD="${2:-}"
PREVIOUS_VERSION="${3:-}"
CURRENT_VERSION="${4:-}"
[ "$#" -ne 3 ] || { echo "resolve-toolchain: previous and current repository versions must be supplied together" >&2; exit 2; }
[ "$#" -le 4 ] || { echo "resolve-toolchain: too many arguments" >&2; exit 2; }
# file defaults first, environment overrides win (same precedence as deploy.sh)
# shellcheck disable=SC1090
set -a; . "$FILE"; set +a

command -v curl >/dev/null 2>&1 || { echo "resolve-toolchain: need curl on PATH" >&2; exit 1; }
# python3 powers the JSON picking and the downgrade check. A deploy target may
# be a docker host without python3 (an Unraid box) and the deploy is
# docker-based anyway, so fall back to the same interpreter inside a throwaway
# container instead of refusing. DEVSERVER_PYTHON=container|host|/path/to/python3
# overrides the choice.
PY3="${DEVSERVER_PYTHON:-}"
if [ -z "$PY3" ]; then
  if command -v python3 >/dev/null 2>&1; then PY3=host
  elif command -v docker >/dev/null 2>&1; then PY3=container
  else
    echo "resolve-toolchain: need python3 on PATH (or docker for the container fallback)" >&2
    exit 1
  fi
fi

# py <program> [args...]: run it with stdout forwarded. PY_STDIN=1 adds -i, for
# the one program that reads a piped document (the JSON picker); every other
# call must NOT attach stdin, because the docker CLI reads stdin eagerly and
# deploy.sh runs this script inside a payload whose stdin IS the script.
py() {
  local stdin_flag=""
  [ "${PY_STDIN:-}" = "1" ] && stdin_flag="-i"
  case "$PY3" in
    host) python3 "$@" ;;
    container) docker run --rm $stdin_flag -e PY_RECORD python:3-alpine python3 "$@" ;;
    *) "$PY3" "$@" ;;
  esac
}

fetch_json() { # <url>: raw JSON on stdout, fail closed on network error
  curl -fsSL --max-time 30 "$1"
}

gh_api() { # <url>: GitHub API with a token when one is bridged (rate limit),
  # anonymous otherwise; either way fail closed on error
  local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  if [ -n "$token" ]; then
    printf 'Authorization: token %s\n' "$token" | curl -fsSL --max-time 30 -H @- "$1"
  else
    curl -fsSL --max-time 30 "$1"
  fi
}

is_exact() { # 1.2.3 or v1.2.3
  [[ "$1" =~ ^v?[0-9]+[.][0-9]+[.][0-9]+$ ]]
}

is_range() { # ^2, ~1, or 2
  [[ "$1" =~ ^[~^]?[0-9]+$ ]]
}

major_of() { # ^2 / ~1 / 2 -> the major number
  case "$1" in
    ^*|~*) printf '%s' "${1#[~^]}" | cut -d. -f1 ;;
    *) printf '%s' "$1" | cut -d. -f1 ;;
  esac
}

pick_max() { # <mode> <major> <prefix>: max stable x.y.z in major from a JSON
  # document on stdin (npm registry / node dist index / GitHub releases).
  # The program travels via -c so stdin stays the piped JSON document (a
  # <<heredoc here would steal stdin from the pipe).
  PY_STDIN=1 py -c "$PICK_MAX_PY" "$1" "$2" "$3"
}

PICK_MAX_PY='
import json, sys
mode, major, prefix = sys.argv[1], int(sys.argv[2]), sys.argv[3]
raw = json.load(sys.stdin)
items = raw.get("versions", {}).keys() if mode == "npm" else \
    [r["version"] for r in raw] if mode == "node" else \
    [r.get("tag_name", "") for r in raw]
best = None
for it in items:
    v = it
    if prefix:
        if not v.startswith(prefix):
            continue
        v = v[len(prefix):]
    if v.startswith("v"):
        v = v[1:]
    p = v.split(".")
    if len(p) != 3 or not all(x.isdigit() for x in p):
        continue
    if int(p[0]) != major:
        continue
    t = tuple(int(x) for x in p)
    if best is None or t > best:
        best = t
if best is None:
    sys.exit("no stable version in major %d" % major)
print("%d.%d.%d" % best)
'

not_lower_than_previous() { # <record> <VERSION-var> <resolved-version> <same-repository-version>
  # A variable absent from the record is a tool added after that image was
  # built: there is no previous version to compare, so it passes. More than one
  # line is a corrupt record and still fails closed.
  [ -n "$1" ] || return 0
  PY_RECORD="$(cat "$1")" py -c '
import os, re, sys
name, current, same_version = sys.argv[1:4]
record = os.environ["PY_RECORD"]
pattern = re.compile(r"([0-9]+)\.([0-9]+)\.([0-9]+)")
matches = [line.rstrip("\n") for line in record.splitlines() if line.startswith(name + "=")]
if not matches:
    sys.exit(0)
if len(matches) > 1:
    sys.exit("previous toolchain record has more than one " + name)
match = re.fullmatch(re.escape(name) + r"=\"([0-9]+\.[0-9]+\.[0-9]+)\"", matches[0])
old = pattern.fullmatch(match.group(1)) if match else None
new = pattern.fullmatch(current)
if not old or not new:
    sys.exit("invalid version in previous toolchain record or resolver output for " + name)
if tuple(map(int, new.groups())) < tuple(map(int, old.groups())):
    sys.exit(name + " would downgrade from " + match.group(1) + " to " + current)
if same_version == "1" and match.group(1) != current:
    sys.exit(name + " changed from " + match.group(1) + " to " + current + " without a repository VERSION bump")
' "$2" "$3" "$4"
}

freeze() { # <VERSION-var> <kind> [npm package or release-tag prefix]: print the frozen KEY=value assignment
  local var="$1" kind="$2" pkg="${3:-}" cur val major
  eval "cur=\${$var:-}"
  [ -n "$cur" ] || { echo "resolve-toolchain: $var is empty" >&2; return 1; }
  if is_exact "$cur"; then
    val="${cur#v}"
  else
    if ! is_range "$cur"; then
      echo "resolve-toolchain: $var='$cur' is neither an exact version nor a major range" >&2
      return 1
    fi
    major="$(major_of "$cur")"
    case "$major" in ''|*[!0-9]*)
      echo "resolve-toolchain: $var='$cur' is neither an exact version nor a ^major range" >&2
      return 1 ;;
    esac
    case "$kind" in
      npm)
        [ -n "$pkg" ] || { echo "resolve-toolchain: no package for $var" >&2; return 1; }
        val="$(fetch_json "https://registry.npmjs.org/$pkg" | pick_max npm "$major" '')" ;;
      node)
        val="$(fetch_json "https://nodejs.org/dist/index.json" | pick_max node "$major" '')" ;;
      gh-cli)
        val="$(gh_api "https://api.github.com/repos/cli/cli/releases?per_page=100" | pick_max gh "$major" '')" ;;
      bun)
        val="$(gh_api "https://api.github.com/repos/oven-sh/bun/releases?per_page=100" | pick_max gh "$major" 'bun-v')" ;;
      maestro)
        [ -n "$pkg" ] || { echo "resolve-toolchain: no release tag prefix for $var" >&2; return 1; }
        val="$(gh_api "https://api.github.com/repos/mobile-dev-inc/maestro/releases?per_page=100" | pick_max gh "$major" "$pkg")" ;;
      *)
        echo "resolve-toolchain: unknown source '$kind' for $var" >&2
        return 1 ;;
    esac
  fi
  same_version=0
  if [ -n "$PREVIOUS_VERSION" ] && [ "$PREVIOUS_VERSION" = "$CURRENT_VERSION" ]; then
    same_version=1
  fi
  not_lower_than_previous "$PREVIOUS_RECORD" "$var" "$val" "$same_version" || return 1
  printf '%s=%s\n' "$var" "$val"
}

eval "pkg=\${COPILOT_PKG:-}";       freeze COPILOT_VERSION npm "$pkg"
eval "pkg=\${CLAUDE_CODE_PKG:-}";   freeze CLAUDE_CODE_VERSION npm "$pkg"
eval "pkg=\${PI_PKG:-}";            freeze PI_VERSION npm "$pkg"
eval "pkg=\${OPENCODE_PKG:-}";      freeze OPENCODE_VERSION npm "$pkg"
freeze NODE_VERSION node
freeze GH_VERSION gh-cli
freeze BUN_VERSION bun
freeze PLAYWRIGHT_VERSION npm playwright
freeze AGENT_BROWSER_VERSION npm agent-browser
freeze SKILLS_CLI_VERSION npm skills
freeze MAESTRO_VERSION maestro 'cli-'
freeze VERCEL_VERSION npm vercel
freeze WRANGLER_VERSION npm wrangler
freeze PNPM_VERSION npm pnpm
