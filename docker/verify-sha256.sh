#!/bin/sh
# verify-sha256 <file> <sums-file> <name-as-listed>
# Fails with a clear message if the checksum is missing or does not match.
set -eu

file="$1"
sums="$2"
name="$3"

expected=$(awk -v f="$name" '$2==f{print $1}' "$sums")
[ -n "$expected" ] || { echo "verify-sha256: no checksum for '$name' in $sums" >&2; exit 1; }

actual=$(sha256sum "$file" | cut -d' ' -f1)
[ "$expected" = "$actual" ] || {
  echo "verify-sha256: checksum mismatch for '$name' (expected $expected, got $actual)" >&2
  exit 1
}
