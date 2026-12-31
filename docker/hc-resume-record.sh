#!/usr/bin/env bash
# hc-resume-record.sh - volume record and sync for hc agent resume (ADR-0019).
set -euo pipefail

HC_RESUME_RECORD_FILE="${HC_RESUME_RECORD_FILE:-/config/.dev-server/hc-resume-record.json}"
HC_RESUME_HC="${HC_RESUME_HC:-hc}"
HC_RESUME_HOME="${HC_RESUME_HOME:-$HOME}"
HC_RESUME_REFRESH_LOCK_LIB="${HC_RESUME_REFRESH_LOCK_LIB:-/usr/local/lib/dev-server/hc-refresh-lock.sh}"
# shellcheck disable=SC1091
. "$HC_RESUME_REFRESH_LOCK_LIB"
_hc_resume_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -r "$_hc_resume_dir/hc-upgrade-hold.sh" ]; then
  # shellcheck disable=SC1091
  . "$_hc_resume_dir/hc-upgrade-hold.sh"
else
  # shellcheck disable=SC1091
  . /usr/local/lib/dev-server/hc-upgrade-hold.sh
fi
unset _hc_resume_dir

# True while the upgrade hold tells the watcher to stand aside. An invalid hold
# counts as no hold and is logged once per watcher state change. The production
# watcher reads the fixed volume path; tests and callers may pass a path.
hc_resume_upgrade_hold_blocked() {
  local file="${1:-/config/.dev-server/hc-upgrade-hold}" state
  state="$(hc_upgrade_hold_parse "$file")"
  case "$state" in
    active)
      HC_RESUME_HOLD_WARNED=""
      return 0 ;;
    none)
      HC_RESUME_HOLD_WARNED=""
      return 1 ;;
    *)
      if [ "${HC_RESUME_HOLD_WARNED:-}" != "$state" ]; then
        printf 'hc-resume-watcher: ignoring upgrade hold: %s\n' "$state" >&2
      fi
      HC_RESUME_HOLD_WARNED="$state"
      return 1 ;;
  esac
}

hc_resume_hc() {
  if ! hc_resume_core_running; then
    return 1
  fi
  if hc_refresh_lock_active; then
    return 1
  fi
  "$HC_RESUME_HC" "$@"
}

# True when hc ls/get/send/attach are allowed (ADR-0019 refresh lock and core).
hc_resume_hc_client_allowed() {
  hc_resume_core_running && ! hc_refresh_lock_active
}

hc_resume_core_socket() {
  local home="$1"
  local lock="$home/.local/state/herdr-core/default/core.lock"
  if [ -f "$lock" ]; then
    cat "$lock"
    return 0
  fi
  printf '%s/.local/state/herdr-core/default/default.sock\n' "$home"
}

# True only when a listener owns the hc socket. hc ls starts a core when none
# is up; sync must not treat that bootstrap list as a live empty terminal list.
# A listener is the /proc/net/unix row for this path with accept flag 00010000
# and state 01. awk is already in the image.
hc_resume_core_running() {
  case "${HC_RESUME_CORE_RUNNING:-}" in
    0|no|false) return 1 ;;
    1|yes|true) return 0 ;;
  esac
  local sock
  sock="$(hc_resume_core_socket "$HC_RESUME_HOME")"
  [ -S "$sock" ] || return 1
  awk -v sock="$sock" '
    $4 == "00010000" && $6 == "01" && $NF == sock { found = 1 }
    END { exit found ? 0 : 1 }
  ' /proc/net/unix
}

# The hc send command waits out an unfinished draft on hc 0.1.23
# (config draft_wait, else the core's HC_DRAFT_MS) and the quiet pause after
# the last key (the core's HC_QUIET_MS, default 3s). Those variables on this
# process do not change a running core, and draft_wait 0 keeps only the quiet
# pause. hc attach writes Ctrl-U, the argv, and Enter as they arrive. Ctrl-U
# is the terminal kill character, so the shell runs the saved argv and the
# draft is not part of that line. The bytes arrive during the draft and
# during the quiet pause. The detach chord closes the attach; the bytes
# already went in.
hc_resume_fixture_hc() {
  [ -f "$HC_RESUME_HC" ] && grep -q 'FIXTURE_DIR' "$HC_RESUME_HC"
}

hc_resume_emit_argv() {
  local addr="$1" cmd="$2"
  if hc_resume_fixture_hc; then
    hc_resume_hc send "$addr" "$cmd"
    return $?
  fi
  if hc_refresh_lock_active || ! hc_resume_core_running; then
    return 1
  fi
  HC_RESUME_EMIT_ADDR="$addr" HC_RESUME_EMIT_CMD="$cmd" python3 - << 'PY'
import fcntl, json, os, pty, select, struct, subprocess, sys, termios, time

hc = os.environ.get("HC_RESUME_HC", "hc")
addr = os.environ["HC_RESUME_EMIT_ADDR"]
cmd = os.environ["HC_RESUME_EMIT_CMD"]

def run_hc(*args):
    return subprocess.check_output([hc, *args], stderr=subprocess.DEVNULL)

info = json.loads(run_hc("get", addr, "--json"))
rows, cols = int(info.get("rows") or 24), int(info.get("cols") or 80)
target = str(info.get("address") or addr)
payload = b"\x15" + cmd.encode() + b"\r\x1c"
pid, fd = pty.fork()
if pid == 0:
    os.environ.pop("HC_TERMINAL_ID", None)
    os.environ.pop("HC_TERMINAL_SOCKET", None)
    if rows > 0 and cols > 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    os.execvp(hc, [hc, "attach", target])
buf = b""
try:
    time.sleep(0.15)
    os.write(fd, payload)
    deadline = time.time() + 2
    while time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.05)
        if not ready:
            continue
        try:
            chunk = os.read(fd, 8192)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if b"detached" in buf:
            break
finally:
    try:
        os.close(fd)
    except OSError:
        pass
_, status = os.waitpid(pid, 0)
if not (os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0):
    sys.stderr.write(buf.decode("utf-8", "replace")[-400:] + "\n")
    sys.exit(1)
PY
}

hc_resume_herdr_labels() {
  local term_json="$1"
  jq -c '
    (.labels // {}) as $raw |
    (if ($raw | type) == "object" then $raw
     elif ($raw | type) == "array" then
       ($raw | map(select(.key?)) | reduce .[] as $i ({}; .[$i.key] = $i.val))
     else {} end) |
    with_entries(select(.key == "herdr.space" or .key == "herdr.tab"))
  ' <<<"$term_json"
}

hc_resume_row_with_meta() {
  local addr="$1" agent="$2" session="$3" cwd="$4" argv_json="$5" term_json="$6"
  local labels_json name
  labels_json="$(hc_resume_herdr_labels "$term_json")"
  name="$(jq -r '.name // ""' <<<"$term_json")"
  if [ "$agent" = "shell" ]; then
    jq -nc \
      --arg addr "$addr" --arg cwd "$cwd" --argjson argv "$argv_json" \
      --argjson labels "$labels_json" --arg name "$name" \
      '{address:$addr,agent:"shell",cwd:$cwd,argv:$argv}
       + (if ($labels | length) > 0 then {labels:$labels} else {} end)
       + (if $name != "" then {name:$name} else {} end)'
    return
  fi
  jq -nc \
    --arg addr "$addr" --arg agent "$agent" --arg session "$session" \
    --arg cwd "$cwd" --argjson argv "$argv_json" \
    --argjson labels "$labels_json" --arg name "$name" \
    '{address:$addr,agent:$agent,session_id:$session,cwd:$cwd,argv:$argv}
     + (if ($labels | length) > 0 then {labels:$labels} else {} end)
     + (if $name != "" then {name:$name} else {} end)'
}

hc_resume_record_shell_row() {
  local addr="$1" term_json="$2"
  local labels_json cwd argv_json name fg_name shell_name
  labels_json="$(hc_resume_herdr_labels "$term_json")"
  jq -e 'has("herdr.space")' <<<"$labels_json" >/dev/null || return 1
  fg_name="$(jq -r '.foreground.name // ""' <<<"$term_json")"
  if [ -z "$fg_name" ]; then
    shell_name="$(jq -r '.argv[0] // "bash"' <<<"$term_json")"
    fg_name="$(basename "$shell_name")"
  fi
  # The shell name list lives in upgrade_hc_shared.py.
  python3 "$(hc_resume_watcher_lib)" is-shell "$fg_name" || return 1
  if jq -e '.foreground' <<<"$term_json" >/dev/null 2>&1; then
    cwd="$(jq -r '.foreground.cwd // .cwd // ""' <<<"$term_json")"
    argv_json="$(jq -c '.foreground.argv // ["bash"]' <<<"$term_json")"
  else
    cwd="$(jq -r '.cwd // ""' <<<"$term_json")"
    argv_json="$(jq -c '.argv // ["bash"]' <<<"$term_json")"
  fi
  hc_resume_row_with_meta "$addr" shell "" "$cwd" "$argv_json" "$term_json"
}

hc_resume_watcher_lib() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [ -f "$dir/hc_resume_watcher.py" ]; then
    printf '%s\n' "$dir/hc_resume_watcher.py"
  elif [ -f "$dir/../scripts/lib/hc_resume_watcher.py" ]; then
    printf '%s\n' "$dir/../scripts/lib/hc_resume_watcher.py"
  else
    printf '%s\n' /usr/local/lib/dev-server/hc_resume_watcher.py
  fi
}

# {address: hc get body} for the hc ls --json body on stdin.
hc_resume_build_live_gets() {
  python3 "$(hc_resume_watcher_lib)" live-gets
}

hc_resume_hc_supports_outlive() {
  hc_resume_hc run --help 2>&1 | grep -q outlive-parent
}

hc_resume_read_rows() {
  local file="${1:-$HC_RESUME_RECORD_FILE}"
  [ -f "$file" ] || return 0
  jq -c '.rows // []' "$file"
}

hc_resume_write_rows() {
  local rows_json="$1" file="${2:-$HC_RESUME_RECORD_FILE}"
  local dir tmp rows_in
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  rows_in="$(mktemp)"
  printf '%s' "$rows_json" >"$rows_in"
  tmp="$(mktemp "$dir/.hc-resume-record.XXXXXX")"
  jq -nc --slurpfile rows "$rows_in" '{rows:($rows[0] // [])}' >"$tmp"
  rm -f "$rows_in"
  mv "$tmp" "$file"
}

# True when the terminal at this address finished while its core kept
# running (the user closed it). A terminal that a core restart stopped
# (reason stopped_by_restart), or an address the core does not know, is not
# closed: its row stays for the watcher to launch.
hc_resume_terminal_closed() {
  local term_json
  term_json="$(hc_resume_hc get "$1" --json 2>/dev/null)" || return 1
  jq -e '.state == "finished" and .reason != "stopped_by_restart"' <<<"$term_json" >/dev/null 2>&1
}

hc_resume_sync_from_hc() {
  local hold_file="${1:-/config/.dev-server/hc-upgrade-hold}"
  local ls_json addr rows='[]' term_json parsed agent session cwd argv_json kept_row
  local existing new_row shell_row
  if hc_resume_upgrade_hold_blocked "$hold_file"; then
    return 0
  fi
  if hc_refresh_lock_active; then
    return 0
  fi
  if ! hc_resume_core_running; then
    return 0
  fi
  if ! ls_json="$(hc_resume_hc ls --json 2>/dev/null)"; then
    return 1
  fi
  existing="$(hc_resume_read_rows)"
  while IFS= read -r addr; do
    [ -n "$addr" ] || continue
    if ! term_json="$(hc_resume_hc get "$addr" --json 2>/dev/null)"; then
      kept_row="$(jq -c --arg addr "$addr" '.[] | select(.address==$addr)' <<<"$existing" | head -n1)"
      if [ -n "$kept_row" ]; then
        rows="$(jq -c --argjson row "$kept_row" '. + [$row]' <<<"$rows")"
      fi
      continue
    fi
    # Tab-separated agent, session_id, cwd, argv_json for a resumable foreground agent.
    # A resume wrapper terminal is recorded as its inner agent (raw wrapper argv kept).
    if parsed="$(printf '%s' "$term_json" | python3 "$(hc_resume_watcher_lib)" foreground-agent 2>/dev/null)"; then
      IFS=$'\t' read -r agent session cwd argv_json <<<"$parsed"
      new_row="$(hc_resume_row_with_meta "$addr" "$agent" "$session" "$cwd" "$argv_json" "$term_json")"
      rows="$(jq -c --argjson row "$new_row" '. + [$row]' <<<"$rows")"
      continue
    fi
    if shell_row="$(hc_resume_record_shell_row "$addr" "$term_json" 2>/dev/null)"; then
      rows="$(jq -c --argjson row "$shell_row" '. + [$row]' <<<"$rows")"
      continue
    fi
    kept_row="$(jq -c --arg addr "$addr" '.[] | select(.address==$addr)' <<<"$existing" | head -n1)"
    if [ -n "$kept_row" ]; then
      rows="$(jq -c --argjson row "$kept_row" '. + [$row]' <<<"$rows")"
    fi
  done < <(jq -r '.terminals[]?.address // empty' <<<"$ls_json")
  while IFS= read -r kept_row; do
    [ -n "$kept_row" ] || continue
    addr="$(jq -r '.address' <<<"$kept_row")"
    jq -e --arg a "$addr" '[.[].address] | index($a) != null' <<<"$rows" >/dev/null && continue
    printf '%s' "$ls_json" | jq -e --arg a "$addr" \
      '.terminals[]? | select(.address==$a)' >/dev/null && continue
    hc_resume_terminal_closed "$addr" && continue
    rows="$(jq -c --argjson row "$kept_row" '. + [$row]' <<<"$rows")"
  done < <(jq -c '.[]' <<<"$existing")
  hc_resume_write_rows "$rows"
  return 0
}

hc_resume_argv_to_command() {
  printf '%s' "$1" | python3 "$(hc_resume_watcher_lib)" typed-command
}

# Points the record row at another address. With labels_json, the row's
# labels become those (the ones its new terminal was launched with).
hc_resume_rebind_row() {
  local from="$1" to="$2" labels_json="${3:-}" rows
  rows="$(hc_resume_read_rows)"
  rows="$(jq -c --arg f "$from" --arg t "$to" --arg l "$labels_json" '
    map(if .address == $f
        then .address = $t | (if $l != "" then .labels = ($l | fromjson) else . end)
        else . end)' <<<"$rows")"
  hc_resume_write_rows "$rows"
}

hc_resume_drop_row() {
  local rows
  rows="$(hc_resume_read_rows)"
  rows="$(jq -c --arg a "$1" 'map(select(.address != $a))' <<<"$rows")"
  hc_resume_write_rows "$rows"
}

# Launches the row with hc run and its labels, then points the row at the new
# terminal so a later tick sees it live. hc label runs only on that new
# terminal, and only for a label that did not go on at hc run time.
# Returns 0 when it ran hc. HC_RESUME_LAUNCHED_ADDR is the new address, if hc gave one.
hc_resume_run_row() {
  local py="$1" row="$2" outlive="$3"
  local -a _hc_run _labels
  local launch out new_addr got kv labels_json
  HC_RESUME_LAUNCHED_ADDR=
  launch="$(printf '%s' "$row" | HC_RESUME_OUTLIVE="$outlive" python3 "$py" hc-run-parts - 2>/dev/null)" || return 1
  mapfile -t _hc_run < <(jq -r '.argv[]' <<<"$launch")
  [ "${#_hc_run[@]}" -gt 0 ] || return 1
  labels_json="$(jq -c '.labels' <<<"$launch")"
  mapfile -t _labels < <(jq -r '.labels | to_entries[] | "\(.key)=\(.value)"' <<<"$launch")
  out="$(hc_resume_hc "${_hc_run[@]}" 2>/dev/null)" || true
  new_addr="$(jq -r '.address // empty' <<<"$out" 2>/dev/null || true)"
  [ -n "$new_addr" ] || return 0
  HC_RESUME_LAUNCHED_ADDR="$new_addr"
  hc_resume_rebind_row "$(jq -r '.address' <<<"$row")" "$new_addr" "$labels_json"
  got="$(hc_resume_hc get "$new_addr" --json 2>/dev/null || echo '{}')"
  for kv in "${_labels[@]}"; do
    jq -e --arg k "${kv%%=*}" --arg v "${kv#*=}" '(.labels // {})[$k] == $v' <<<"$got" >/dev/null 2>&1 \
      || hc_resume_hc label "$new_addr" "$kv" >/dev/null 2>&1 || true
  done
  return 0
}

# One watcher tick. Pending addresses live in the associative array name
# passed as $1 (nameref): "1" while a saved argv typed into a shell awaits the
# agent in the foreground, or after a launch hc did not answer with an address.
# The tick never runs hc label on a terminal it did not launch.
hc_resume_watcher_tick() {
  local -n _pending="$1"
  local hold_file="${2:-/config/.dev-server/hc-upgrade-hold}"
  if hc_resume_upgrade_hold_blocked "$hold_file"; then
    return 0
  fi
  if hc_refresh_lock_active; then
    return 0
  fi
  hc_resume_sync_from_hc "$hold_file" || true
  if ! hc_resume_core_running; then
    return 0
  fi
  if hc_refresh_lock_active; then
    return 0
  fi
  local ls_json live_gets live_file rows_raw all_rows_file ordered item action row addr term_json cmd py outlive fg_name git_map
  local plan layout_file change to line
  py="$(hc_resume_watcher_lib)"
  ls_json="$(hc_resume_hc ls --json 2>/dev/null)" || return 0
  live_gets="$(printf '%s' "$ls_json" | hc_resume_build_live_gets)"
  # The live bodies reach python through a file: about 2 KB a terminal passes
  # the per-variable environment limit at about 60 terminals.
  live_file="$(mktemp)"
  printf '%s' "$live_gets" >"$live_file"
  rows_raw="$(hc_resume_read_rows)"
  git_map="${HC_RESUME_GIT_MAP:-}"
  if [ -z "$git_map" ] || [ "$git_map" = "{}" ]; then
    git_map="$(printf '%s' "$rows_raw" | python3 -c 'import json,sys,subprocess
rows=json.load(sys.stdin)
out={}
for r in rows:
    cwd=r.get("cwd") or ""
    if not cwd or cwd in out: continue
    gitd=subprocess.run(["git","-C",cwd,"rev-parse","--path-format=absolute","--git-common-dir"],
        capture_output=True,text=True)
    if gitd.returncode!=0: continue
    main=gitd.stdout.strip()
    if main.endswith("/.git"): main=main[:-5]
    out[cwd]=main
print(json.dumps(out))' 2>/dev/null || echo '{}')"
  fi
  # Labels a launch in this tick would get; never applied to a live terminal.
  all_rows_file="$(mktemp)"
  printf '%s' "$rows_raw" | python3 "$py" preassign-labels >"$all_rows_file"
  export HC_RESUME_ALL_ROWS_FILE="$all_rows_file"
  unset HC_RESUME_ALL_ROWS
  ordered="$(jq -c '.' <<<"$rows_raw" | HC_RESUME_GIT_MAP="$git_map" python3 "$py" order-rows)"
  outlive=0
  case "${HC_RESUME_OUTLIVE:-}" in
    1|yes|true) outlive=1 ;;
    0|no|false) outlive=0 ;;
    *) hc_resume_hc_supports_outlive && outlive=1 ;;
  esac
  plan="$(printf '%s' "$ordered" | HC_RESUME_LIVE_GETS_FILE="$live_file" python3 "$py" plan)" || plan=
  # The Herdr app layout document: read before any relaunch, only when
  # a row moves; after the relaunches its panes follow the rows. change is the
  # tick's one record of that (TickChange in hc_resume_watcher.py): a row left
  # unresolved (in flight, or launched with no address back) keeps its pane on
  # its old address while it is free.
  layout_file="$(mktemp)"
  : >"$layout_file"
  change="$(jq -c '{live_before: keys, moves: {}, unresolved: []}' "$live_file")"
  while IFS=$'\t' read -r action addr; do
    [ "$action" = launch ] && [ -n "${_pending[$addr]+x}" ] && continue
    python3 "$py" read-layout "$layout_file" || : >"$layout_file"
    break
  done < <(jq -r 'select(.action == "rebind" or .action == "launch") | [.action, .row.address] | @tsv' <<<"$plan")
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    action="$(jq -r '.action' <<<"$item")"
    row="$(jq -c '.row' <<<"$item")"
    addr="$(jq -r '.address' <<<"$row")"
    case "$action" in
      rebind)
        to="$(jq -r '.to' <<<"$item")"
        hc_resume_rebind_row "$addr" "$to"
        change="$(jq -c --arg a "$addr" --arg to "$to" '.moves[$a] = $to' <<<"$change")"
        continue
        ;;
      drop)
        hc_resume_drop_row "$addr"
        continue
        ;;
      launch)
        if [ -n "${_pending[$addr]+x}" ]; then
          change="$(jq -c --arg a "$addr" '.unresolved += [$a]' <<<"$change")"
          continue
        fi
        hc_resume_run_row "$py" "$row" "$outlive" && _pending[$addr]=1
        if [ -n "${HC_RESUME_LAUNCHED_ADDR:-}" ]; then
          change="$(jq -c --arg a "$addr" --arg to "$HC_RESUME_LAUNCHED_ADDR" '.moves[$a] = $to' <<<"$change")"
        else
          change="$(jq -c --arg a "$addr" '.unresolved += [$a]' <<<"$change")"
        fi
        continue
        ;;
    esac
    # live: the row's own terminal survived. Type the saved argv only when an
    # agent row's terminal is back at its shell prompt.
    term_json="$(jq -c --arg a "$addr" '.[$a] // {}' <<<"$live_gets")"
    if printf '%s' "$term_json" | python3 "$py" foreground-matches-row "$row"; then
      unset "_pending[$addr]" 2>/dev/null || true
      continue
    fi
    [ "$(jq -r '.agent' <<<"$row")" = "shell" ] && continue
    [ -n "${_pending[$addr]+x}" ] && continue
    fg_name="$(jq -r '.foreground.name // ""' <<<"$term_json")"
    if python3 "$py" is-shell "$fg_name" \
      && ! printf '%s' "$term_json" | python3 "$py" foreground-agent >/dev/null 2>&1; then
      cmd="$(hc_resume_argv_to_command "$row" 2>/dev/null)" || continue
      [ -n "$cmd" ] || continue
      hc_resume_emit_argv "$addr" "$cmd" >/dev/null 2>&1 || true
      _pending[$addr]=1
    fi
  done <<<"$plan"
  if [ -s "$layout_file" ]; then
    line="$(python3 "$py" write-layout "$layout_file" <<<"$change")" || true
    [ -n "$line" ] && printf 'hc-resume-watcher: %s\n' "$line" >&2
  fi
  rm -f "$live_file" "$all_rows_file" "$layout_file"
  unset HC_RESUME_ALL_ROWS_FILE
}
