#!/usr/bin/env bash
# leak-check.sh - scan the tree for leaked private data.
# Matches print only "file:line" (or a redacted path with :0 for a file name
# match), never the matched text or the pattern.
# Extra patterns come from LEAK_PATTERNS, one regular expression per line.
set -euo pipefail
DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="${1:-$DIR}"

if [ ! -d "$ROOT" ]; then
  echo "leak-check: root is not a directory" >&2
  exit 2
fi

python3 - "$ROOT" <<'PY'
import ipaddress
import os
import re
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()

DOC_NETS = (
    ipaddress.ip_network("192.0.2.0/24"),
    ipaddress.ip_network("198.51.100.0/24"),
    ipaddress.ip_network("203.0.113.0/24"),
    ipaddress.ip_network("2001:db8::/32"),
)
SHARED_NETS = (
    ipaddress.ip_network(".".join(("100", "64", "0", "0")) + "/10"),
)
PRIVATE_IPV6_NETS = (
    ipaddress.ip_network("".join(("fc00", "::/7"))),
    ipaddress.ip_network("".join(("fe80", "::/10"))),
)
HOME_PLACEHOLDERS = {"example", "user", "you", "yourname", "username", "shared"}
EMAIL_PLACEHOLDER_DOMAINS = {
    "example.com", "example.org", "example.net", "example.invalid",
}
EMAIL_PLACEHOLDER_LOCALS = {"git", "token", "user", "noreply", "fixture"}

# Explicit and small: the one private-range test fixture kept in the repo,
# allowed only at that path and value.
ALLOWLIST = {
    ("private-ip", "scripts/test-deploy-lib.sh", ".".join(("192", "168", "10", "20"))),
}


def flag_ipv4_private(addr):
    if addr.is_loopback or addr.is_unspecified:
        return False
    if any(addr in net for net in DOC_NETS if net.version == 4):
        return False
    return addr.is_private or any(addr in net for net in SHARED_NETS)


def flag_private_ip(match):
    try:
        addr = ipaddress.ip_address(match.group(0))
    except ValueError:
        return False
    if addr.is_loopback or addr.is_unspecified:
        return False
    if any(addr.version == net.version and addr in net for net in DOC_NETS):
        return False
    if addr.version == 4:
        return flag_ipv4_private(addr)
    if addr.ipv4_mapped is not None:
        return flag_ipv4_private(addr.ipv4_mapped)
    return any(addr in net for net in PRIVATE_IPV6_NETS)


def flag_home_path(match):
    name = match.group(1).lower()
    return name not in HOME_PLACEHOLDERS


def flag_email(match):
    text = match.group(0)
    local, domain = text.rsplit("@", 1)
    local = local.lower()
    domain = domain.lower()
    if local in EMAIL_PLACEHOLDER_LOCALS:
        return False
    if domain in EMAIL_PLACEHOLDER_DOMAINS:
        return False
    if domain.endswith(".invalid") or domain.endswith(".local"):
        return False
    if domain.startswith("example.") or domain.endswith(".example"):
        return False
    return True


GENERIC_RULES = [
    (
        "private-ip",
        re.compile(
            r"\b(?:\d{1,3}\.){3}\d{1,3}\b"
            r"|(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])"
        ),
        flag_private_ip,
    ),
    ("home-path", re.compile(r"(?<![A-Za-z0-9_$-])(?:/Users/|/home/|[A-Za-z]:\\Users\\)([A-Za-z0-9._-]+)"), flag_home_path),
    ("email", re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b"), flag_email),
    (
        "key-format",
        re.compile(
            r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----"
            r"|\bsk-proj-[A-Za-z0-9_-]{16,}"
            r"|\bsk-ant-[A-Za-z0-9_-]{16,}"
            r"|\bsk-or-v1-[A-Za-z0-9]{16,}"
            r"|\bsk-(?:svcacct|admin|live)[-_][A-Za-z0-9_-]{16,}"
            r"|\bsk-[A-Za-z0-9]{20,}"
            r"|\bxai-[A-Za-z0-9_-]{16,}"
            r"|\bgh[pousr]_[A-Za-z0-9]{30,}"
            r"|\bgithub_pat_[A-Za-z0-9_]{20,}"
            r"|\bxox[baprs]-[A-Za-z0-9-]{16,}"
            r"|\bAKIA[0-9A-Z]{16}\b"
            r"|\bAIza[0-9A-Za-z_-]{35}\b"
        ),
        None,
    ),
]

extra_raw = os.environ.get("LEAK_PATTERNS", "")
if not extra_raw.strip():
    print("leak-check: LEAK_PATTERNS is not set; running generic checks only", file=sys.stderr)
    extra_patterns = []
else:
    extra_patterns = []
    for lineno, line in enumerate(extra_raw.splitlines(), 1):
        if not line.strip():
            continue
        try:
            extra_patterns.append(re.compile(line))
        except re.error:
            print(f"leak-check: invalid extra pattern at line {lineno}", file=sys.stderr)
            sys.exit(2)

rules = list(GENERIC_RULES) + [("extra", pat, None) for pat in extra_patterns]


def is_allowlisted(rule_name, rel, text):
    return (rule_name, rel, text) in ALLOWLIST


def text_matches(rule_name, regex, validator, rel, text):
    for match in regex.finditer(text):
        if validator is not None and not validator(match):
            continue
        if is_allowlisted(rule_name, rel, match.group(0)):
            continue
        return True
    return False


def redact_path(rel):
    safe = rel
    for _rule_name, regex, validator in rules:
        def repl(match):
            if validator is not None and not validator(match):
                return match.group(0)
            return "<redacted>"
        safe = regex.sub(repl, safe)
    return safe


findings = []
seen = set()


def add_finding(rel, line, display=None):
    key = (rel, line)
    if key not in seen:
        seen.add(key)
        findings.append(f"{display or rel}:{line}")


unreadable = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = sorted(d for d in dirnames if d != ".git")
    for name in sorted(filenames):
        path = Path(dirpath) / name
        rel = path.relative_to(root).as_posix()
        for rule_name, regex, validator in rules:
            if text_matches(rule_name, regex, validator, rel, rel):
                add_finding(rel, 0, redact_path(rel))
                break
        try:
            data = path.read_bytes()
        except OSError:
            unreadable.append(rel)
            continue
        text = data.decode("utf-8", errors="ignore")
        for lineno, line in enumerate(text.splitlines(), 1):
            for rule_name, regex, validator in rules:
                if text_matches(rule_name, regex, validator, rel, line):
                    add_finding(rel, lineno)
                    break

for finding in findings:
    print(finding)
if unreadable:
    for rel in unreadable:
        print(f"leak-check: cannot read file: {redact_path(rel)}", file=sys.stderr)
    sys.exit(2)
sys.exit(1 if findings else 0)
PY
