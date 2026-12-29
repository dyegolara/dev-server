#!/usr/bin/env bash
# test-doc-links.sh - every relative link and heading anchor in README.md,
# CONTRIBUTING.md and docs/**/*.md resolves, and every scripts/*.sh file those
# documents name exists. Runs the real tree check and proves the check fails
# on a broken link, a broken anchor and a missing script in temp copies.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: documentation link and script check (python3 not installed here)"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi

check_root() { # <repo-root>
  python3 - "$1" <<'PY'
import os
import re
import sys
import urllib.parse
from pathlib import Path

root = Path(sys.argv[1]).resolve()
errors = []

main_files = ("README.md", "CONTRIBUTING.md")
files = []
for rel in main_files:
    path = root / rel
    if path.is_file():
        files.append(path)
    else:
        errors.append(f"{rel}: missing documentation file")
docs_dir = root / "docs"
if docs_dir.is_dir():
    files.extend(sorted(docs_dir.rglob("*.md")))
else:
    errors.append("docs/: missing documentation directory")


def is_fence(line):
    return re.match(r"^[ \t]*(`{3,}|~{3,})", line)


def slugify(text):
    text = re.sub(r"<[^>]*>", "", text)
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = text.replace("`", "")
    text = text.lower().strip()
    kept = []
    for ch in text:
        if ch.isalnum() or ch in "-_ ":
            kept.append(ch)
    return "".join(kept).replace(" ", "-")


def headings(path):
    result = []
    seen = {}
    text = path.read_text(encoding="utf-8")
    in_fence = False
    fence_char = ""
    fence_len = 0
    for line in text.splitlines():
        fm = is_fence(line)
        if fm:
            marker = fm.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
            continue
        if in_fence:
            continue
        hm = re.match(r"^[ \t]{0,3}(#{1,6})[ \t]+(.+?)[ \t]*#*[ \t]*$", line)
        if not hm:
            continue
        base = slugify(hm.group(2))
        if base in seen:
            seen[base] += 1
            slug = f"{base}-{seen[base]}"
        else:
            seen[base] = 0
            slug = base
        result.append(slug)
    return set(result)


heading_cache = {path: headings(path) for path in files}
link_re = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
scheme_re = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
script_re = re.compile(r"scripts/[A-Za-z0-9_.-]+\.sh\b")
inline_code_re = re.compile(r"`[^`]*`")

for path in files:
    rel = path.relative_to(root).as_posix()
    lines = path.read_text(encoding="utf-8").splitlines()
    in_fence = False
    fence_char = ""
    fence_len = 0
    for lineno, raw in enumerate(lines, 1):
        for match in script_re.finditer(raw):
            name = match.group(0)
            if not (root / name).is_file():
                errors.append(f"{rel}:{lineno}: missing script {name}")

        fm = is_fence(raw)
        if fm:
            marker = fm.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
            continue
        if in_fence:
            continue

        scan = inline_code_re.sub("", raw)
        for match in link_re.finditer(scan):
            target_ref = match.group(1).strip()
            if target_ref.startswith("<") and ">" in target_ref:
                target_ref = target_ref[1:target_ref.index(">")]
            else:
                target_ref = target_ref.split()[0] if target_ref.split() else ""
            if not target_ref or scheme_re.match(target_ref) or target_ref.startswith("//"):
                continue
            path_part, sep, anchor = target_ref.partition("#")
            if path_part:
                target = (path.parent / urllib.parse.unquote(path_part)).resolve()
            else:
                target = path.resolve()
            if not target.exists():
                errors.append(f"{rel}:{lineno}: broken link {target_ref}")
                continue
            if sep and anchor:
                if target.is_file() and target.suffix == ".md":
                    wanted = urllib.parse.unquote(anchor)
                    if wanted not in heading_cache.get(target, set()):
                        errors.append(f"{rel}:{lineno}: broken anchor {target_ref}")
                else:
                    errors.append(f"{rel}:{lineno}: anchor on non-markdown target {target_ref}")

if errors:
    for error in errors:
        print(error)
    sys.exit(1)
PY
}

out="$(check_root "$DIR" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "README.md, CONTRIBUTING.md and docs/**/*.md have valid relative links, anchors and scripts"
else
  bad "documentation link, anchor or script check"
  printf '%s\n' "$out"
fi

FIX="$(mktemp -d /tmp/test-doc-links.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
make_fixture() { # <dest>
  local dest="$1"
  mkdir -p "$dest"
  cp "$DIR/README.md" "$DIR/CONTRIBUTING.md" "$DIR/LICENSE" "$DIR/GLOSSARY.md" "$dest/"
  cp -R "$DIR/docs" "$dest/docs"
  cp -R "$DIR/scripts" "$dest/scripts"
}

base="$FIX/base"
if [ -f "$DIR/README.md" ] && [ -f "$DIR/CONTRIBUTING.md" ]; then
  make_fixture "$base"
  out="$(check_root "$base" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then
    ok "fixture baseline passes"
  else
    bad "fixture baseline passes"
    printf '%s\n' "$out"
  fi

  cp -R "$base" "$FIX/broken-link"
  printf '\n[broken link](docs/missing-target.md)\n' >> "$FIX/broken-link/README.md"
  out="$(check_root "$FIX/broken-link" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF 'broken link docs/missing-target.md'; then
    ok "check fails on a broken relative link"
  else
    bad "check does not fail on a broken relative link"
    printf '%s\n' "$out"
  fi

  cp -R "$base" "$FIX/broken-anchor"
  printf '\n[broken anchor](docs/install.md#no-such-heading)\n' >> "$FIX/broken-anchor/CONTRIBUTING.md"
  out="$(check_root "$FIX/broken-anchor" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF 'broken anchor docs/install.md#no-such-heading'; then
    ok "check fails on a broken heading anchor"
  else
    bad "check does not fail on a broken heading anchor"
    printf '%s\n' "$out"
  fi

  cp -R "$base" "$FIX/missing-script"
  printf '\nRun `./scripts/no-such-doc-check.sh` now.\n' >> "$FIX/missing-script/CONTRIBUTING.md"
  out="$(check_root "$FIX/missing-script" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF 'missing script scripts/no-such-doc-check.sh'; then
    ok "check fails on a missing scripts/*.sh file"
  else
    bad "check does not fail on a missing scripts/*.sh file"
    printf '%s\n' "$out"
  fi
fi

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
