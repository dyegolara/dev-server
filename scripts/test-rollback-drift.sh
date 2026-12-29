#!/usr/bin/env bash
# test-rollback-drift.sh - the manual rollback snippet in docs/updating.md
# must keep the DNS argument building, Settings API port publication, docker
# run arguments and sshd readiness wait of scripts/deploy.sh. The rollback
# test runs the snippet; this check executes the documented mechanics next to
# the deploy fragments and fails when either side drifts. Runs no Docker.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
FIX="$(mktemp -d /tmp/test-rollback-drift.XXXXXX)"
trap 'rm -rf "$FIX"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

extract_block() { # <file> <start-regex> <end-regex>
  awk -v start="$2" -v end="$3" '
    !started && $0 ~ start { started = 1 }
    started {
      print
      if ($0 ~ end) { ended = 1; exit }
    }
    END { if (!started || !ended) exit 2 }
  ' "$1"
}

rollback_block() {
  awk '
    /^## Go back to the previous image$/ { p=1 }
    p && /^## / && !/^## Go back to the previous image$/ { exit }
    p { print }
  ' "$DIR/docs/updating.md" | awk '
    /^```bash$/ { p=1; next }
    p && /^```$/ { exit }
    p { print }
  '
}

fragment() { # <label> <file> <start-regex> <end-regex>
  local out
  if out="$(extract_block "$2" "$3" "$4")" && [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  bad "cannot extract $1"
  return 1
}

block="$(rollback_block)"
if [ -n "$block" ]; then
  ok "docs/updating.md has the rollback bash block"
else
  bad "docs/updating.md has no rollback bash block"
fi
printf '%s\n' "$block" >"$FIX/doc-block.sh"

# scripts/deploy.sh owns the DNS, API-port and docker-run mechanics.
deploy_dns="$(fragment "DNS block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^DNS_ARGS=""$' '^for d in .*--dns.*done$')"
deploy_api="$(fragment "API block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^API_PORT_ARGS=""$' '^fi$')"
deploy_run="$(fragment "docker run block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^docker run -d --name' '^  .*IMAGE.*>/dev/null$')"

# upgrade_wait_boot in scripts/lib/agent-upgrade.sh powers deploy.sh's boot
# wait. Its first loop waits for sshd as PID 1.
deploy_wait_fn="$(fragment "upgrade_wait_boot from scripts/lib/agent-upgrade.sh" \
  "$DIR/scripts/lib/agent-upgrade.sh" '^upgrade_wait_boot' '^}$')"
printf '%s\n' "$deploy_wait_fn" >"$FIX/upgrade-wait-boot.sh"
deploy_sshd="$(fragment "sshd wait loop from scripts/lib/agent-upgrade.sh" \
  "$FIX/upgrade-wait-boot.sh" '^  for .*seq 1 .*; do$' '^  done$')"

# The documented snippet owns the operator-facing copies of the same mechanics.
doc_dns="$(fragment "DNS block from docs/updating.md" "$FIX/doc-block.sh" \
  '^dns_args=\(\)$' '^for d in .*--dns.*done$')"
doc_api="$(fragment "API block from docs/updating.md" "$FIX/doc-block.sh" \
  '^api_args=\(\)$' '^fi$')"
doc_run="$(fragment "docker run block from docs/updating.md" "$FIX/doc-block.sh" \
  '^docker run -d --name' '^  --env-file .*$')"
doc_sshd="$(fragment "sshd wait loop from docs/updating.md" "$FIX/doc-block.sh" \
  '^for .*seq 1 .*; do$' '^done$')"

{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' "$deploy_dns"
  printf '%s\n' 'for a in $DNS_ARGS; do printf "%s\n" "$a"; done'
} >"$FIX/deploy-dns.sh"
{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' "$doc_dns"
  printf '%s\n' 'for a in "${dns_args[@]}"; do printf "%s\n" "$a"; done'
} >"$FIX/doc-dns.sh"

{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' "$deploy_api"
  printf '%s\n' 'for a in $API_PORT_ARGS; do printf "%s\n" "$a"; done'
} >"$FIX/deploy-api.sh"
{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' "$doc_api"
  printf '%s\n' 'for a in "${api_args[@]}"; do printf "%s\n" "$a"; done'
} >"$FIX/doc-api.sh"

{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' 'docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'
  printf '%s\n' 'CONTAINER_NAME=test-container'
  printf '%s\n' 'DEVSERVER_PORT=2222'
  printf '%s\n' 'VOLUME_PATH=/fake/vol'
  printf '%s\n' 'ENV_PATH=.env.my-server'
  printf '%s\n' 'IMAGE=dev-server:named-prev'
  printf '%s\n' "$deploy_dns"
  printf '%s\n' "$deploy_api"
  printf '%s\n' "$deploy_run"
} >"$FIX/deploy-run.sh"
{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' 'docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'
  printf '%s\n' 'CONTAINER_NAME=test-container'
  printf '%s\n' 'DEVSERVER_PORT=2222'
  printf '%s\n' 'VOLUME_PATH=/fake/vol'
  printf '%s\n' 'image=dev-server:named'
  printf '%s\n' "$doc_dns"
  printf '%s\n' "$doc_api"
  printf '%s\n' "$doc_run"
} >"$FIX/doc-run.sh"

{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' 'docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; printf "%s" "${DOCKER_STDOUT:-}"; }'
  printf '%s\n' 'sleep() { printf "sleep|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'
  printf '%s\n' '_upgrade_docker() { docker "$@"; }'
  printf '%s\n' 'c=test-container'
  printf '%s\n' "$deploy_sshd"
} >"$FIX/deploy-sshd.sh"
{
  printf '%s\n' '#!/usr/bin/env bash'
  printf '%s\n' 'docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; printf "%s" "${DOCKER_STDOUT:-}"; }'
  printf '%s\n' 'sleep() { printf "sleep|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'
  printf '%s\n' 'CONTAINER_NAME=test-container'
  printf '%s\n' "$doc_sshd"
} >"$FIX/doc-sshd.sh"

run_dns_case() { # <label> [env assignment...]
  local label="$1" dep doc rc_d=0 rc_o=0
  shift
  dep="$(env -u DEVSERVER_DNS "$@" bash "$FIX/deploy-dns.sh" 2>&1)" || rc_d=$?
  doc="$(env -u DEVSERVER_DNS "$@" bash "$FIX/doc-dns.sh" 2>&1)" || rc_o=$?
  if [ "$rc_d" -eq 0 ] && [ "$rc_o" -eq 0 ] && [ "$dep" = "$doc" ] \
    && printf '%s\n' "$dep" | grep -qx -- '--dns'; then
    ok "documented DNS arguments match deploy.sh ($label)"
  else
    bad "documented DNS arguments drifted from deploy.sh ($label)"
    printf '  deploy: %s\n' "$(printf '%s' "$dep" | tr '\n' '|')"
    printf '  docs:   %s\n' "$(printf '%s' "$doc" | tr '\n' '|')"
  fi
}

run_api_case() { # <label> <empty|flag> [env assignment...]
  local label="$1" mode="$2" dep doc rc_d=0 rc_o=0 valid=0
  shift 2
  dep="$(env -u DEVSERVER_API_PORT -u DEVSERVER_API_BIND "$@" bash "$FIX/deploy-api.sh" 2>&1)" || rc_d=$?
  doc="$(env -u DEVSERVER_API_PORT -u DEVSERVER_API_BIND "$@" bash "$FIX/doc-api.sh" 2>&1)" || rc_o=$?
  if [ "$mode" = empty ]; then
    [ -z "$dep" ] && [ -z "$doc" ] && valid=1
  else
    printf '%s\n' "$dep" | grep -qx -- '-p' && valid=1
  fi
  if [ "$rc_d" -eq 0 ] && [ "$rc_o" -eq 0 ] && [ "$dep" = "$doc" ] && [ "$valid" -eq 1 ]; then
    ok "documented API-port arguments match deploy.sh ($label)"
  else
    bad "documented API-port arguments drifted from deploy.sh ($label)"
    printf '  deploy: %s\n' "$(printf '%s' "$dep" | tr '\n' '|')"
    printf '  docs:   %s\n' "$(printf '%s' "$doc" | tr '\n' '|')"
  fi
}

run_cases=0
run_run_case() { # <label> [env assignment...]
  local label="$1" dep_log doc_log rc_d=0 rc_o=0
  shift
  run_cases=$((run_cases + 1))
  dep_log="$FIX/run-deploy-$run_cases.log"
  doc_log="$FIX/run-doc-$run_cases.log"
  : >"$dep_log"; : >"$doc_log"
  env -u DEVSERVER_DNS -u DEVSERVER_API_PORT -u DEVSERVER_API_BIND "$@" \
    DOCKER_LOG="$dep_log" bash "$FIX/deploy-run.sh" >/dev/null 2>&1 || rc_d=$?
  env -u DEVSERVER_DNS -u DEVSERVER_API_PORT -u DEVSERVER_API_BIND "$@" \
    DOCKER_LOG="$doc_log" bash "$FIX/doc-run.sh" >/dev/null 2>&1 || rc_o=$?
  if [ "$rc_d" -eq 0 ] && [ "$rc_o" -eq 0 ] && [ -s "$dep_log" ] && [ -s "$doc_log" ] \
    && cmp -s "$dep_log" "$doc_log" && grep -q '^docker|run ' "$dep_log"; then
    ok "documented docker run arguments match deploy.sh ($label)"
  else
    bad "documented docker run arguments drifted from deploy.sh ($label)"
    printf '  deploy: %s\n' "$(tr '\n' '|' <"$dep_log")"
    printf '  docs:   %s\n' "$(tr '\n' '|' <"$doc_log")"
  fi
}

sshd_cases=0
run_sshd_case() { # <label> <PID 1 args output>
  local label="$1" fake="$2" dep_log doc_log rc_d=0 rc_o=0
  sshd_cases=$((sshd_cases + 1))
  dep_log="$FIX/sshd-deploy-$sshd_cases.log"
  doc_log="$FIX/sshd-doc-$sshd_cases.log"
  : >"$dep_log"; : >"$doc_log"
  DOCKER_LOG="$dep_log" DOCKER_STDOUT="$fake" bash "$FIX/deploy-sshd.sh" >/dev/null 2>&1 || rc_d=$?
  DOCKER_LOG="$doc_log" DOCKER_STDOUT="$fake" bash "$FIX/doc-sshd.sh" >/dev/null 2>&1 || rc_o=$?
  if [ "$rc_d" -eq 0 ] && [ "$rc_o" -eq 0 ] && [ -s "$dep_log" ] && [ -s "$doc_log" ] \
    && cmp -s "$dep_log" "$doc_log" && grep -q '^docker|exec ' "$dep_log"; then
    ok "documented sshd wait matches deploy boot wait ($label)"
  else
    bad "documented sshd wait drifted from deploy boot wait ($label)"
    printf '  deploy (%s lines): %s\n' "$(wc -l <"$dep_log")" "$(head -3 "$dep_log" | tr '\n' '|')"
    printf '  docs (%s lines):   %s\n' "$(wc -l <"$doc_log")" "$(head -3 "$doc_log" | tr '\n' '|')"
  fi
}

run_dns_case "default"
run_dns_case "comma-separated list" DEVSERVER_DNS=8.8.8.8,9.9.9.9
run_dns_case "single address" DEVSERVER_DNS=8.8.8.8

run_api_case "unset" empty
run_api_case "port set" flag DEVSERVER_API_PORT=17322
run_api_case "explicit bind" flag DEVSERVER_API_PORT=17322 DEVSERVER_API_BIND=192.0.2.1
run_api_case "empty port" empty DEVSERVER_API_PORT=

run_run_case "defaults"
run_run_case "DNS and API port" DEVSERVER_DNS=8.8.8.8,9.9.9.9 \
  DEVSERVER_API_PORT=17322 DEVSERVER_API_BIND=127.0.0.1

run_sshd_case "boot not finished" "bash"
run_sshd_case "PID 1 is sshd" "/usr/sbin/sshd -D"
run_sshd_case "sshd without path or flags" "sshd"

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
