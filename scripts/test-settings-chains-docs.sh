#!/usr/bin/env bash
# test-settings-chains-docs.sh - docs/api.md, GLOSSARY, VERSION and CHANGELOG docs
# for GET /v1/chains.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed here"
  echo "PASS=0 FAIL=0 SKIP=1"
  exit 0
fi
FIX="$(mktemp -d /tmp/test-settings-chains-docs.XXXXXX)"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# shellcheck disable=SC1091
. "$DIR/scripts/lib/settings-test-helpers.sh"
settings_test_cleanup_on_exit "$FIX"

api="$DIR/docs/api.md"
glossary="$DIR/GLOSSARY.md"
changelog="$DIR/CHANGELOG.md"

section_of() { # <file> <exact heading>
  awk -v heading="$2" '
    $0 == heading { found = 1; next }
    found && /^### / { exit }
    found { print }
  ' "$1"
}

expect() { # <label> <text> <literal>
  if printf '%s\n' "$2" | grep -qF -- "$3"; then
    ok "$1"
  else
    bad "$1 (missing: $3)"
  fi
}

# ---- docs/api.md endpoint table and GET /v1/chains section ----------------
if grep -qF '| `GET /v1/chains` |' "$api"; then
  ok "docs/api.md endpoint table lists GET /v1/chains"
else
  bad "docs/api.md endpoint table lacks GET /v1/chains"
fi

chains="$(section_of "$api" '### Chains')"
if [ -n "$chains" ]; then
  ok "docs/api.md has a Chains API section"
else
  bad "docs/api.md lacks a Chains API section"
fi

expect "Chains section documents bearer auth and 401 with no detail" "$chains" '401'
expect "Chains section documents Authorization: Bearer" "$chains" 'Authorization: Bearer'
expect "Chains section documents ?all=true" "$chains" '?all=true'
expect "Chains section documents the default 7-day filter" "$chains" '7 days'
expect "Chains section documents newest-first order" "$chains" 'newest Stage first'
expect "Chains section documents the checkedAt field" "$chains" 'checkedAt'
for field in spec repo branch worktree state stage stageStartedAt startedAt slot preset waitingUntil problem; do
  expect "Chains section documents the $field field" "$chains" "\`$field\`"
done
for state in working waiting_limit failed idle; do
  expect "Chains section documents the $state state" "$chains" "\`$state\`"
done
expect "Chains section documents waitingUntil for waiting_limit" "$chains" 'only for `waiting_limit`'
expect "Chains section documents a short sanitized problem for failed" "$chains" 'short sanitized'
expect "Chains section documents that preset has all six Stages" "$chains" 'six Stages'
expect "Chains section documents only filled positions in preset" "$chains" 'only its filled positions'
expect "Chains section says empty positions are absent" "$chains" 'empty position is absent'
expect "Chains section matches GET /v1/settings slot representation" "$chains" 'same slot shape and model-id/mode representation as `GET /v1/settings`'
expect "Chains section reads values from the Stage process environment" "$chains" 'process environment'
expect "Chains section says settings changes do not rewrite a running Stage" "$chains" 'not the current Settings'
expect "Chains section documents fallback Slots" "$chains" 'fallback'
expect "Chains section documents slot and preset null when the Stage ended" "$chains" 'never filled in from the current Settings'
expect "Chains section documents slot null when it cannot be settled" "$chains" 'cannot be settled'
expect "Chains section documents the 10-second cache" "$chains" '10 seconds'
expect "Chains section documents shared concurrent reads" "$chains" 'share one read'
expect "Chains section documents the hc timeout" "$chains" 'timeout'
expect "Chains section documents 503 when hc cannot be read" "$chains" '503'
expect "Chains section documents 200 with empty chains" "$chains" 'chains: []'
expect "Chains section documents unreadable chain containment" "$chains" 'one unreadable Chain'
expect "Chains section documents read-only behavior" "$chains" 'read-only'
expect "Chains section says it never calls GitHub" "$chains" 'never calls GitHub'
expect "Chains section says no prompts, command lines, output, resume commands or keys" "$chains" 'prompts, command lines, terminal output, resume commands or keys'
expect "Chains section documents detached HEAD branch null" "$chains" 'detached HEAD'
expect "Chains section documents the env helper as the dev user" "$chains" 'dev user'
expect "Chains section documents ended live Stage start line" "$chains" 'CHAIN-STAGE-START'
expect "Chains section documents the launch script process start time" "$chains" 'launch script process'
expect "Chains section documents ended Stage hc timestamps and created_ms fallback" "$chains" 'created_ms'
expect "Chains section documents status_ms" "$chains" 'status_ms'
expect "Chains section documents finished_ms" "$chains" 'finished_ms'
expect "Chains section says finished_ms only orders ended Stages" "$chains" 'only orders ended Stages'
expect "Chains section documents reused-terminal created_ms caveat" "$chains" 'reused terminal'
expect "Chains section documents the first filled position rule" "$chains" 'first filled position'
expect "Chains section documents hc get only for Stage terminals" "$chains" 'only for Stage terminals'
expect "Chains section documents the hc refresh lock" "$chains" 'hc refresh lock'
expect "Chains section documents the cached snapshot while locked" "$chains" 'cached snapshot'

# ---- docs/api.md internal/test overrides chain flags -----------------------
overrides="$(awk '/^### Internal and test overrides/{inside=1; next} /^##/{inside=0} inside' "$api")"
for flag in --chains-proc-root --chains-cache-ttl-ms --chains-hc-timeout-ms; do
  if printf '%s\n' "$overrides" | grep -qF -- "\`$flag\`"; then
    ok "Internal and test overrides documents $flag"
  else
    bad "Internal and test overrides lacks $flag"
  fi
done
expect "Internal and test overrides calls chain flags test-only CLI flags" "$overrides" 'test-only CLI flags'
expect "Internal and test overrides says chain flags are not deploy-env knobs" "$overrides" 'not deploy-env knobs'

# ---- GLOSSARY terms --------------------------------------------------------
entry_of() { # <file> <exact term prefix like **Chain**:>
  awk -v term="$2" '
    index($0, term) == 1 { found = 1; print; next }
    found && /^\*\*[^*]+\*\*:/ { exit }
    found { print }
  ' "$1"
}

chain_term="$(entry_of "$glossary" '**Chain**:')"
if [ -n "$chain_term" ]; then
  ok "GLOSSARY defines Chain"
else
  bad "GLOSSARY lacks the Chain term"
fi
expect "Chain points to skillbook/GLOSSARY.md" "$chain_term" 'skillbook/GLOSSARY.md'
expect "Chain is one development going through the Stages" "$chain_term" 'One development going through the Stages'
expect "Chain says dev-flow is one Stage" "$chain_term" 'dev-flow'
expect "Chain avoids flow, workflow and devflow" "$chain_term" '_Avoid_: flow, workflow, devflow'

preset_term="$(entry_of "$glossary" '**Preset values**:')"
if [ -n "$preset_term" ]; then
  ok "GLOSSARY defines Preset values"
else
  bad "GLOSSARY lacks the Preset values term"
fi
expect "Preset values names agent, provider, model, effort and modes" "$preset_term" 'agent, provider, model, effort and modes'
expect "Preset values names DEV_ENV_* variables" "$preset_term" 'DEV_ENV_*'
expect "Preset values names the preset response field" "$preset_term" '`preset`'
expect "Preset values excludes the dashboard Preset name" "$preset_term" "dashboard's Preset name is not part of this"
expect "Preset values has an Avoid line" "$preset_term" '_Avoid_:'

# ---- VERSION and CHANGELOG top section ------------------------------------
version="$(tr -d '[:space:]' < "$DIR/VERSION")"
if printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  ok "VERSION is a semver version"
else
  bad "VERSION is not semver: $version"
fi
if printf '2.3.0\n%s\n' "$version" | sort -V -C; then
  ok "VERSION is 2.3.0 or the next free minor"
else
  bad "VERSION $version is below 2.3.0"
fi
top_heading="$(awk '/^## / { print; exit }' "$changelog")"
if [ "$top_heading" = "## $version" ]; then
  ok "CHANGELOG top section matches VERSION ($version)"
else
  bad "CHANGELOG top section '$top_heading' does not match VERSION '$version'"
fi
top_section="$(awk -v heading="## $version" '
  $0 == heading { found = 1; next }
  found && /^## / { exit }
  found { print }
' "$changelog")"
if [ -n "$(printf '%s\n' "$top_section" | tr -d '[:space:]')" ]; then
  ok "CHANGELOG top section has content"
else
  bad "CHANGELOG top section is empty"
fi
expect "CHANGELOG top section describes GET /v1/chains" "$top_section" 'GET /v1/chains'

# ---- No real fixture secrets, ids or live-instance paths in new docs ------
license_holder="$(sed -n 's/^Copyright (c) [0-9][0-9][0-9][0-9] //p' "$DIR/LICENSE" | head -n 1)"
new_docs="$chains
$overrides
$chain_term
$preset_term
$top_section"
leak=0
for pattern in '\.herdr/' "$license_holder" 'untangle' 'PLANTED_' 'fixture-' 'sk-[A-Za-z0-9]'; do
  if printf '%s\n' "$new_docs" | grep -Eq -- "$pattern"; then
    bad "new docs match forbidden real/fixture pattern: $pattern"
    leak=1
  fi
done
[ "$leak" -eq 0 ] && ok "new docs carry no real fixture secrets, ids or live-instance paths"

echo
echo "PASS=$pass FAIL=$fail"
exit "$fail"
