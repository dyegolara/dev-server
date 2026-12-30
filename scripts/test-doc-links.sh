#!/usr/bin/env bash
# test-doc-links.sh - every relative link (inline, reference-style, or image)
# and heading anchor in README.md, CONTRIBUTING.md and docs/**/*.md resolves,
# and every scripts/*.sh file those documents name exists. Runs the real
# documentation tree check and proves the check fails on a broken inline link,
# a broken reference-style link, a broken anchor, a missing local image and a
# missing script in synthetic fixtures.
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

check_doc_tree() { # <repo-root>
  python3 - "$1" <<'PY'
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


def unfenced(lines):
    in_fence = False
    fence_char = ""
    fence_len = 0
    for lineno, line in enumerate(lines, 1):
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
        yield lineno, line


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
    for _, line in unfenced(path.read_text(encoding="utf-8").splitlines()):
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


heading_cache = {}


def headings_for(path):
    if path not in heading_cache:
        heading_cache[path] = headings(path)
    return heading_cache[path]


link_re = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
ref_def_re = re.compile(r"^[ ]{0,3}\[([^\]]+)\]:[ \t]*(<[^>]*>|[^\s]+)")
ref_use_re = re.compile(r"!?\[([^\]]*)\]\[([^\]]*)\]")
scheme_re = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
script_re = re.compile(r"scripts/[A-Za-z0-9_.-]+\.sh\b")
inline_code_re = re.compile(r"`[^`]*`")


def check_target(source, rel, lineno, target_ref):
    if target_ref.startswith("<") and ">" in target_ref:
        target_ref = target_ref[1:target_ref.index(">")]
    else:
        target_ref = target_ref.split()[0] if target_ref.split() else ""
    if not target_ref or scheme_re.match(target_ref) or target_ref.startswith("//"):
        return
    path_part, sep, anchor = target_ref.partition("#")
    if path_part:
        target = (source.parent / urllib.parse.unquote(path_part)).resolve()
    else:
        target = source.resolve()
    if not target.exists():
        errors.append(f"{rel}:{lineno}: broken link {target_ref}")
        return
    if sep and anchor:
        if target.is_file() and target.suffix == ".md":
            wanted = urllib.parse.unquote(anchor)
            if wanted not in headings_for(target):
                errors.append(f"{rel}:{lineno}: broken anchor {target_ref}")
        else:
            errors.append(f"{rel}:{lineno}: anchor on non-markdown target {target_ref}")


for path in files:
    rel = path.relative_to(root).as_posix()
    lines = path.read_text(encoding="utf-8").splitlines()
    for lineno, raw in enumerate(lines, 1):
        for match in script_re.finditer(raw):
            name = match.group(0)
            if not (root / name).is_file():
                errors.append(f"{rel}:{lineno}: missing script {name}")

    ref_defs = {}
    scannable = []
    for lineno, raw in unfenced(lines):
        scan = inline_code_re.sub("", raw)
        scannable.append((lineno, scan))
        dm = ref_def_re.match(scan)
        if dm:
            label = " ".join(dm.group(1).split()).casefold()
            ref_defs[label] = (lineno, dm.group(2).strip())
    for label, (lineno, target_ref) in ref_defs.items():
        check_target(path, rel, lineno, target_ref)
    for lineno, scan in scannable:
        for match in link_re.finditer(scan):
            check_target(path, rel, lineno, match.group(1).strip())
        for match in ref_use_re.finditer(scan):
            label = match.group(2) or match.group(1)
            label = " ".join(label.split()).casefold()
            if label not in ref_defs:
                errors.append(
                    f"{rel}:{lineno}: broken reference link [{match.group(1)}][{match.group(2)}]"
                )

if errors:
    for error in errors:
        print(error)
    sys.exit(1)
PY
}

expect_result() { # <label> <root> <should-fail: 0|1> [expected message]
  local label="$1" root="$2" want_failure="$3" want="${4:-}" out rc good=0
  out="$(check_doc_tree "$root" 2>&1)"; rc=$?
  if [ "$want_failure" -eq 0 ]; then
    [ "$rc" -eq 0 ] && good=1
  elif [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF -- "$want"; then
    good=1
  fi
  if [ "$good" -eq 1 ]; then
    ok "$label"
  else
    bad "$label"
    printf '%s\n' "$out"
  fi
}

expect_pass() { # <label> <root>
  expect_result "$1" "$2" 0
}

expect_failure() { # <label> <root> <expected message>
  expect_result "$1" "$2" 1 "$3"
}

expect_pass "README.md, CONTRIBUTING.md and docs/**/*.md have valid relative links, anchors and scripts" "$DIR"

FIX="$(mktemp -d /tmp/test-doc-links.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT

new_fixture() { # <dest>
  local dest="$1"
  mkdir -p "$dest/docs" "$dest/scripts"
  cat > "$dest/README.md" <<'EOF'
# Fixture

See [install](docs/install.md#install) and [term](GLOSSARY.md#term).

Run `scripts/present.sh`.
EOF
  cat > "$dest/CONTRIBUTING.md" <<'EOF'
# Contributing

See [fixture](README.md) and [install by reference][install].

[install]: docs/install.md#install
EOF
  cat > "$dest/docs/install.md" <<'EOF'
# Install

## Install

Text.
EOF
  cat > "$dest/GLOSSARY.md" <<'EOF'
# Glossary

## Term

Text.
EOF
  printf '#!/usr/bin/env bash\n' > "$dest/scripts/present.sh"
}

base="$FIX/base"
new_fixture "$base"
expect_pass "synthetic fixture baseline passes" "$base"

while IFS='|' read -r name file label want append; do
  [ -n "$name" ] || continue
  cp -R "$base" "$FIX/$name"
  printf '%b' "$append" >> "$FIX/$name/$file"
  expect_failure "$label" "$FIX/$name" "$want"
done <<'EOF'
broken-inline|README.md|check fails on a broken inline link|broken link docs/missing-target.md|\n[broken link](docs/missing-target.md)\n
broken-reference|CONTRIBUTING.md|check fails on a broken reference-style link|broken link docs/missing-ref.md|\n[broken reference][missing]\n\n[missing]: docs/missing-ref.md\n
broken-anchor|CONTRIBUTING.md|check fails on a broken heading anchor|broken anchor docs/install.md#no-such-heading|\n[broken anchor](docs/install.md#no-such-heading)\n
missing-image|README.md|check fails on a missing local image|broken link docs/assets/missing-banner.svg|\n![Missing banner](docs/assets/missing-banner.svg)\n
missing-script|CONTRIBUTING.md|check fails on a missing scripts/*.sh file|missing script scripts/no-such-doc-check.sh|\nRun `./scripts/no-such-doc-check.sh` now.\n
EOF

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
