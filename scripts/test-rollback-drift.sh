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

load_fragment() { # <var> <label> <file> <start-regex> <end-regex>
  local var="$1" label="$2" file="$3" start="$4" end="$5" out
  if out="$(extract_block "$file" "$start" "$end")" && [ -n "$out" ]; then
    printf -v "$var" '%s' "$out"
  else
    printf -v "$var" ''
    bad "cannot extract $label"
  fi
}

block="$(rollback_block)"
if [ -n "$block" ]; then
  ok "docs/updating.md has the rollback bash block"
else
  bad "docs/updating.md has no rollback bash block"
fi
printf '%s\n' "$block" >"$FIX/doc-block.sh"

# scripts/deploy.sh owns the DNS, API-port and docker-run mechanics.
load_fragment deploy_dns "DNS block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^DNS_ARGS=""$' '^for d in .*--dns.*done$'
load_fragment deploy_api "API block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^API_PORT_ARGS=""$' '^fi$'
load_fragment deploy_run "docker run block from scripts/deploy.sh" "$DIR/scripts/deploy.sh" \
  '^docker run -d --name' '^  .*IMAGE.*>/dev/null$'

# upgrade_wait_boot in scripts/lib/agent-upgrade.sh powers deploy.sh's boot
# wait. Its first loop waits for sshd as PID 1.
load_fragment deploy_wait_fn "upgrade_wait_boot from scripts/lib/agent-upgrade.sh" \
  "$DIR/scripts/lib/agent-upgrade.sh" '^upgrade_wait_boot' '^}$'
printf '%s\n' "$deploy_wait_fn" >"$FIX/upgrade-wait-boot.sh"
load_fragment deploy_sshd "sshd wait loop from scripts/lib/agent-upgrade.sh" \
  "$FIX/upgrade-wait-boot.sh" '^  for .*seq 1 .*; do$' '^  done$'

# The documented snippet owns the operator-facing copies of the same mechanics.
load_fragment doc_dns "DNS block from docs/updating.md" "$FIX/doc-block.sh" \
  '^dns_args=[(][)]$' '^for d in .*--dns.*done$'
load_fragment doc_api "API block from docs/updating.md" "$FIX/doc-block.sh" \
  '^api_args=[(][)]$' '^fi$'
load_fragment doc_run "docker run block from docs/updating.md" "$FIX/doc-block.sh" \
  '^docker run -d --name' '^  --env-file .*$'
load_fragment doc_sshd "sshd wait loop from docs/updating.md" "$FIX/doc-block.sh" \
  '^for .*seq 1 .*; do$' '^done$'

fixture_script() { # <path> <line...>
  local path="$1" line
  shift
  {
    printf '%s\n' '#!/usr/bin/env bash'
    for line in "$@"; do
      printf '%s\n' "$line"
    done
  } >"$path"
}

docker_log_stub='docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'
docker_stdout_stub='docker() { printf "docker|%s\n" "$*" >>"${DOCKER_LOG:?}"; printf "%s" "${DOCKER_STDOUT:-}"; }'
sleep_log_stub='sleep() { printf "sleep|%s\n" "$*" >>"${DOCKER_LOG:?}"; }'

fixture_script "$FIX/deploy-dns.sh" "$deploy_dns" \
  'for a in $DNS_ARGS; do printf "%s\n" "$a"; done'
fixture_script "$FIX/doc-dns.sh" "$doc_dns" \
  'for a in "${dns_args[@]}"; do printf "%s\n" "$a"; done'

fixture_script "$FIX/deploy-api.sh" "$deploy_api" \
  'for a in $API_PORT_ARGS; do printf "%s\n" "$a"; done'
fixture_script "$FIX/doc-api.sh" "$doc_api" \
  'for a in "${api_args[@]}"; do printf "%s\n" "$a"; done'

fixture_script "$FIX/deploy-run.sh" "$docker_log_stub" \
  'CONTAINER_NAME=test-container' \
  'DEVSERVER_PORT=2222' \
  'VOLUME_PATH=/fake/vol' \
  'ENV_PATH=.env.my-server' \
  'IMAGE=dev-server:named-prev' \
  "$deploy_dns" "$deploy_api" "$deploy_run"
fixture_script "$FIX/doc-run.sh" "$docker_log_stub" \
  'CONTAINER_NAME=test-container' \
  'DEVSERVER_PORT=2222' \
  'VOLUME_PATH=/fake/vol' \
  'image=dev-server:named' \
  "$doc_dns" "$doc_api" "$doc_run"

fixture_script "$FIX/deploy-sshd.sh" "$docker_stdout_stub" "$sleep_log_stub" \
  '_upgrade_docker() { docker "$@"; }' \
  'c=test-container' \
  "$deploy_sshd"
fixture_script "$FIX/doc-sshd.sh" "$docker_stdout_stub" "$sleep_log_stub" \
  'CONTAINER_NAME=test-container' \
  "$doc_sshd"

case_seq=0
run_case_pair() { # <kind> <ok-label> <bad-label> <deploy-script> <doc-script> <unsets> [env assignment...]
  local kind="$1" ok_label="$2" bad_label="$3" deploy="$4" doc="$5" unsets="$6"
  shift 6
  local name rc_d=0 rc_o=0 equal=0 valid=0 log_kind=0 dep doc dep_log doc_log
  local -a unset_args=()
  for name in $unsets; do unset_args+=(-u "$name"); done
  case_seq=$((case_seq + 1))
  dep_log="$FIX/case-$case_seq-deploy.log"
  doc_log="$FIX/case-$case_seq-doc.log"
  : >"$dep_log"; : >"$doc_log"
  dep="$(env "${unset_args[@]}" "$@" DOCKER_LOG="$dep_log" bash "$deploy" 2>&1)" || rc_d=$?
  doc="$(env "${unset_args[@]}" "$@" DOCKER_LOG="$doc_log" bash "$doc" 2>&1)" || rc_o=$?
  case "$kind" in
    dns)
      [ "$dep" = "$doc" ] && equal=1
      printf '%s\n' "$dep" | grep -qx -- '--dns' && valid=1
      ;;
    api-empty)
      [ "$dep" = "$doc" ] && equal=1
      [ -z "$dep" ] && [ -z "$doc" ] && valid=1
      ;;
    api-flag)
      [ "$dep" = "$doc" ] && equal=1
      printf '%s\n' "$dep" | grep -qx -- '-p' && valid=1
      ;;
    docker-run)
      log_kind=1
      [ -s "$dep_log" ] && [ -s "$doc_log" ] && cmp -s "$dep_log" "$doc_log" && equal=1
      grep -q '^docker|run ' "$dep_log" && valid=1
      ;;
    sshd)
      log_kind=1
      [ -s "$dep_log" ] && [ -s "$doc_log" ] && cmp -s "$dep_log" "$doc_log" && equal=1
      grep -q '^docker|exec ' "$dep_log" && valid=1
      ;;
  esac
  if [ "$rc_d" -eq 0 ] && [ "$rc_o" -eq 0 ] && [ "$equal" -eq 1 ] && [ "$valid" -eq 1 ]; then
    ok "$ok_label"
  else
    bad "$bad_label"
    if [ "$kind" = sshd ]; then
      printf '  deploy (%s lines): %s\n' "$(wc -l <"$dep_log")" "$(head -3 "$dep_log" | tr '\n' '|')"
      printf '  docs (%s lines):   %s\n' "$(wc -l <"$doc_log")" "$(head -3 "$doc_log" | tr '\n' '|')"
    elif [ "$log_kind" -eq 1 ]; then
      printf '  deploy: %s\n' "$(tr '\n' '|' <"$dep_log")"
      printf '  docs:   %s\n' "$(tr '\n' '|' <"$doc_log")"
    else
      printf '  deploy: %s\n' "$(printf '%s' "$dep" | tr '\n' '|')"
      printf '  docs:   %s\n' "$(printf '%s' "$doc" | tr '\n' '|')"
    fi
  fi
}

run_dns_case() { # <label> [env assignment...]
  local label="$1"
  shift
  run_case_pair dns \
    "documented DNS arguments match deploy.sh ($label)" \
    "documented DNS arguments drifted from deploy.sh ($label)" \
    "$FIX/deploy-dns.sh" "$FIX/doc-dns.sh" DEVSERVER_DNS "$@"
}

run_api_case() { # <label> <empty|flag> [env assignment...]
  local label="$1" mode="$2"
  shift 2
  run_case_pair "api-$mode" \
    "documented API-port arguments match deploy.sh ($label)" \
    "documented API-port arguments drifted from deploy.sh ($label)" \
    "$FIX/deploy-api.sh" "$FIX/doc-api.sh" \
    "DEVSERVER_API_PORT DEVSERVER_API_BIND" "$@"
}

run_docker_run_case() { # <label> [env assignment...]
  local label="$1"
  shift
  run_case_pair docker-run \
    "documented docker run arguments match deploy.sh ($label)" \
    "documented docker run arguments drifted from deploy.sh ($label)" \
    "$FIX/deploy-run.sh" "$FIX/doc-run.sh" \
    "DEVSERVER_DNS DEVSERVER_API_PORT DEVSERVER_API_BIND" "$@"
}

run_sshd_case() { # <label> <PID 1 args output>
  local label="$1" fake="$2"
  run_case_pair sshd \
    "documented sshd wait matches deploy boot wait ($label)" \
    "documented sshd wait drifted from deploy boot wait ($label)" \
    "$FIX/deploy-sshd.sh" "$FIX/doc-sshd.sh" "" "DOCKER_STDOUT=$fake"
}

run_dns_case "default"
run_dns_case "comma-separated list" DEVSERVER_DNS=8.8.8.8,9.9.9.9
run_dns_case "single address" DEVSERVER_DNS=8.8.8.8

run_api_case "unset" empty
run_api_case "port set" flag DEVSERVER_API_PORT=17322
run_api_case "explicit bind" flag DEVSERVER_API_PORT=17322 DEVSERVER_API_BIND=192.0.2.1
run_api_case "empty port" empty DEVSERVER_API_PORT=

run_docker_run_case "defaults"
run_docker_run_case "DNS and API port" DEVSERVER_DNS=8.8.8.8,9.9.9.9 \
  DEVSERVER_API_PORT=17322 DEVSERVER_API_BIND=127.0.0.1

run_sshd_case "boot not finished" "bash"
run_sshd_case "PID 1 is sshd" "/usr/sbin/sshd -D"
run_sshd_case "sshd without path or flags" "sshd"

echo
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
