# golden-test-helpers.sh - shared test-only helpers for the upgrade golden checks.
# Sourced by tests; does not define ok or bad (each check keeps its own, ADR-0013).

# write_fake_sudo <path>: a sudo that always fails, never the host's sudo.
write_fake_sudo() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n' '#!/bin/sh' 'exit 1' >"$1"
  chmod +x "$1"
}

# write_fake_sleep <path> <log-file>: logs its args and returns at once.
write_fake_sleep() {
  local path="$1" log="$2"
  mkdir -p "$(dirname "$path")"
  cat >"$path" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>'$log'
exit 0
EOF
  chmod +x "$path"
}

# golden_normalize <in-file> [from to]...: write <in-file> with the literal
# replacements applied in order, clock timestamps normalized, minted Herdr
# labels (sp/tb + 32 hex) replaced by <SP>/<TB>, and private dry-run work
# directories (upgrade-dry-run.XXXXXX) replaced by <DRY_RUN>.
golden_normalize() {
  local in="$1"
  shift
  local content
  IFS= read -r -d '' content <"$in" || true
  while [ "$#" -ge 2 ]; do
    content="${content//"$1"/"$2"}"
    shift 2
  done
  printf '%s' "$content" | sed -E \
    -e 's/\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/[HH:MM:SS]/g' \
    -e 's/sp[0-9a-f]{32}/<SP>/g' \
    -e 's/tb[0-9a-f]{32}/<TB>/g' \
    -e 's/upgrade-dry-run\.[A-Za-z0-9]+/<DRY_RUN>/g'
}

# golden_check <label> <golden-file> <actual-file>: diff -u via the caller's
# ok/bad; a missing golden fails the label and a drift prints the diff.
golden_check() {
  local label="$1" golden="$2" actual="$3" d
  if [ ! -f "$golden" ]; then
    bad "$label (golden missing: $golden)"
    return 0
  fi
  if d="$(diff -u "$golden" "$actual" 2>&1)"; then
    ok "$label"
  else
    bad "$label"
    printf '%s\n' "$d"
  fi
}

# golden_check_rc <label> <golden-file> <actual-file> <want-rc> <got-rc>:
# golden_check plus the seam exit code.
golden_check_rc() {
  local label="$1" golden="$2" actual="$3" want="$4" got="$5" d
  if d="$(diff -u "$golden" "$actual" 2>&1)" && [ "$got" -eq "$want" ]; then
    ok "$label"
  else
    bad "$label (exit want=$want got=$got)"
    printf '%s\n' "$d"
  fi
}
