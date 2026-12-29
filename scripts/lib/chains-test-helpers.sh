#!/usr/bin/env bash
# chains-test-helpers.sh - shared fixture helpers for the GET /v1/chains shell
# tests. Source after settings-test-helpers.sh and after defining FIX, TOKEN,
# PORT and NODE_BIN (or before starting the API where noted). Tests define
# their fake hc/reset_hc and domain fixtures locally.

# Isolate from ambient host credentials, deploy env and test seams (names only).
chains_test_isolate_env() {
  local _var
  for _var in $(compgen -e); do
    case "$_var" in
      DEV_ENV_*|OPENROUTER_API_KEY|OPENCODE_API_KEY|OPENAI_API_KEY|XAI_API_KEY|\
      ANTHROPIC_API_KEY|COPILOT_GITHUB_TOKEN|OPENCODE_GO_API_KEY|GH_TOKEN|\
      GITHUB_TOKEN|GEMINI_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|COPILOT_PROVIDER_*|\
      COPILOT_MODEL|PI_*|DEVSERVER_*|SETTINGS_API_*|HC_REFRESH_LOCK_FILE|\
      SESSION_ENV_*|DEV_ENV_SYNC_*|DEV_ENV_HC_REFRESH_*|HC_RESUME_*|DOCTOR_*|\
      CHAINS_*|TARGET_BIN_DIR|env_source|environment_contract_lib|pg_bin|\
      ponytail_login_toolchain|ponytail_profile_file|postgres_lib|\
      skill_command_record|skill_commands_json|skill_packs|skill_packs_lib|\
      toolchain_file)
        unset "$_var" 2>/dev/null || true
        ;;
    esac
  done
}

# Stub every agent binary so no test path runs a real agent CLI; gh records
# calls so the test proves the endpoint makes no GitHub call.
chains_test_stub_tools() {
  local _tool
  mkdir -p "$FIX/cleanbin"
  for _tool in opencode pi grok claude copilot hermes codex; do
    printf '#!/bin/sh\nexit 1\n' > "$FIX/cleanbin/$_tool"
    chmod 755 "$FIX/cleanbin/$_tool"
  done
  cat > "$FIX/cleanbin/gh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$FIX/gh-calls.log"
exit 1
EOF
  chmod 755 "$FIX/cleanbin/gh"
  : > "$FIX/gh-calls.log"
}

# Fixture repositories and worktrees. Each worktree is a real git worktree on
# its own branch, with an origin URL the endpoint parses to owner/repo.
make_repo() { # <name> <remote-url> <branch>
  local name="$1" remote="$2" branch="$3"
  local repo="$FIX/repos/$name" wt="$FIX/worktrees/$name-wt"
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" checkout -q -b main
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" config user.name Fixture
  git -C "$repo" remote add origin "$remote"
  printf 'fixture\n' > "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -q -m initial
  git -C "$repo" worktree add -q -b "$branch" "$wt" >/dev/null 2>&1
  printf '%s\n' "$wt"
}

write_terminal() { # <addr> <name|-> <cwd> <state> <created_ms> <pid> <fgpid> [fgargv-json]
  local addr="$1" name="$2" cwd="$3" state="$4" created="$5" pid="$6" fgpid="$7" fgargv="${8:-}"
  [ -n "$fgargv" ] || fgargv='["bash"]'
  jq -n --arg addr "$addr" --arg name "$name" --arg cwd "$cwd" --arg state "$state" \
    --argjson created "$created" --argjson pid "$pid" --argjson fgpid "$fgpid" \
    --argjson fgargv "$fgargv" \
    '{address:$addr,
      name:(if $name == "-" then null else $name end),
      title:"fixture terminal",
      cwd:$cwd,
      state:$state,
      created_ms:$created,
      finished_ms:(if $state == "finished" then $created + 1000 else null end),
      pid:$pid,
      foreground:(if $fgpid == 0 then null
        else {argv:$fgargv,cwd:$cwd,name:($fgargv[0] // "bash"),pid:$fgpid} end),
      labels:{},
      exit_code:null,
      reason:null}' > "$FIX/hc/get/$addr.json"
}

add_ls() { # <addr> <name|-> <cwd> <state>
  local addr="$1" name="$2" cwd="$3" state="$4"
  if [ "$name" = "-" ]; then
    jq --arg addr "$addr" --arg cwd "$cwd" --arg state "$state" \
      '.terminals += [{address:$addr,cwd:$cwd,state:$state}]' \
      "$FIX/hc/ls.json" > "$FIX/hc/ls.json.tmp" \
      && mv "$FIX/hc/ls.json.tmp" "$FIX/hc/ls.json"
  else
    jq --arg addr "$addr" --arg name "$name" --arg cwd "$cwd" --arg state "$state" \
      '.terminals += [{address:$addr,name:$name,cwd:$cwd,state:$state}]' \
      "$FIX/hc/ls.json" > "$FIX/hc/ls.json.tmp" \
      && mv "$FIX/hc/ls.json.tmp" "$FIX/hc/ls.json"
  fi
}

add_terminal() { # <addr> <name|-> <cwd> <state> <created_ms> <pid> <fgpid> [fgargv-json]
  write_terminal "$@"
  add_ls "$1" "$2" "$3" "$4"
}

add_proc() { # <pid> <ppid> <arg...>
  local pid="$1" ppid="$2"
  shift 2
  mkdir -p "$FIX/proc/$pid"
  printf '%s (fixture) S %s 1 1 1 0 -1 0 0 0 0 0 0 0 20 0 0 0 0 0\n' "$pid" "$ppid" \
    > "$FIX/proc/$pid/stat"
  : > "$FIX/proc/$pid/cmdline"
  local arg
  for arg in "$@"; do
    printf '%s\0' "$arg" >> "$FIX/proc/$pid/cmdline"
  done
}

add_environ() { # <pid> <NAME=VALUE...>
  local pid="$1"
  shift
  : > "$FIX/proc/$pid/environ"
  local entry
  for entry in "$@"; do
    printf '%s\0' "$entry" >> "$FIX/proc/$pid/environ"
  done
}

# Gives a fake /proc/<pid>/stat a start time in clock ticks against a fixed
# /proc/stat btime; start_ms must be a positive multiple of 10 ms. Real /proc
# exposes starttime in 100 Hz ticks since btime.
set_proc_start_ms() { # <pid> <start_ms> [proc-root]
  local pid="$1" start_ms="$2" proc_root="${3:-$FIX/proc}"
  "${NODE_BIN:-node}" -e '
    const fs = require("node:fs");
    const path = require("node:path");
    const [procRoot, pid, raw] = process.argv.slice(1);
    const startMs = Number(raw);
    const btime = 1000000000;
    const ticks = (startMs - btime * 1000) / 10;
    if (!Number.isFinite(startMs) || !Number.isInteger(ticks) || ticks <= 0) {
      throw new Error("start time must be a positive 10 ms multiple after btime");
    }
    const statPath = path.join(procRoot, pid, "stat");
    const text = fs.readFileSync(statPath, "utf8");
    const close = text.lastIndexOf(")");
    if (close === -1) throw new Error("bad proc stat");
    const rest = text.slice(close + 1).trim().split(/\s+/);
    if (rest.length < 20) throw new Error("short proc stat");
    rest[19] = String(ticks);
    fs.writeFileSync(statPath, text.slice(0, close + 1) + " " + rest.join(" ") + "\n");
    const procStatPath = path.join(procRoot, "stat");
    let procStat = "";
    try { procStat = fs.readFileSync(procStatPath, "utf8"); } catch {}
    const lines = procStat.split(/\r?\n/).filter((line) => line !== "" && !line.startsWith("btime "));
    lines.unshift(`btime ${btime}`);
    fs.writeFileSync(procStatPath, lines.join("\n") + "\n");
  ' "$proc_root" "$pid" "$start_ms"
}

iso_ms() {
  "${NODE_BIN:-node}" -e 'process.stdout.write(new Date(Number(process.argv[1])).toISOString())' "$1"
}

HTTP_CODE=""
HTTP_BODY="${HTTP_BODY:-$FIX/http.body}"
HTTP_TIME_MS=0
do_request() { # <method> <path> <auth-or-dash> [body-file]
  local method="$1" path="$2" auth="$3" bodyfile="${4:-}"
  local -a args=(-sS --max-time 5 -o "$HTTP_BODY" -w '%{http_code}' -X "$method")
  if [ "$auth" != "-" ]; then
    args+=(-H "Authorization: Bearer $auth")
  fi
  if [ -n "$bodyfile" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$bodyfile")
  fi
  local start_ns end_ns
  start_ns="$(date +%s%N)"
  HTTP_CODE="$(curl "${args[@]}" "http://127.0.0.1:${PORT}${path}" 2>/dev/null || true)"
  end_ns="$(date +%s%N)"
  HTTP_TIME_MS=$(( (end_ns - start_ns) / 1000000 ))
}

body_size() { wc -c < "$HTTP_BODY" | tr -d ' '; }

assert_no_secrets_in() { # <label> <file> [secrets...]
  local label="$1" file="$2" secret leaked=0
  shift 2
  local -a secrets=()
  if [ "$#" -gt 0 ]; then
    secrets=("$@")
  elif [ "${#SENSITIVE[@]}" -gt 0 ]; then
    secrets=("${SENSITIVE[@]}")
  fi
  for secret in "${secrets[@]}"; do
    [ -n "$secret" ] || continue
    if grep -qF -- "$secret" "$file" 2>/dev/null; then
      leaked=1
    fi
  done
  [ "$leaked" -eq 0 ] && ok "$label" || bad "$label leaked a fixture secret"
}

assert_hc_read_only() { # <label>
  local extra
  extra="$(grep -vE '^(ls --json --all|get [^ ]+ --json|read [^ ]+ --json --lines 500)$' "$FIX/hc/calls.log" 2>/dev/null || true)"
  [ -z "$extra" ] && [ ! -f "$FIX/hc/unexpected.log" ] \
    && ok "$1: hc saw only read-only ls/get/read calls" \
    || bad "$1: hc saw a non-read call: ${extra:-unexpected command}"
}

repo_snapshot() {
  find "$FIX/repos" "$FIX/worktrees" -type f -print0 \
    | LC_ALL=C sort -z | xargs -0 -r sha256sum
}
