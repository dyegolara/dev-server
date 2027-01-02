# hc-fixtures.sh - hc get bodies, record rows and the plain/--continue pair scenario.
# Sourced by the hc resume record and upgrade instance checks.
# Does not define ok or bad. Each check keeps its own (ADR-0013).

# hc_get_body <address> <cwd> <argv-json> [labels-json] [status-state|none]:
# an hc get body with the given labels, defaulting to sp1/tb1, and a status
# of idle unless "none" leaves status out.
hc_get_body() {
  local labels="${4:-}" status="${5:-idle}"
  [ -n "$labels" ] || labels='{"herdr.space":"sp1","herdr.tab":"tb1"}'
  if [ "$status" = none ]; then
    jq -nc --arg a "$1" --arg c "$2" --argjson v "$3" --argjson l "$labels" \
      '{address:$a,cwd:$c,name:null,labels:$l,
        foreground:{name:$v[0],cwd:$c,argv:$v}}'
  else
    jq -nc --arg a "$1" --arg c "$2" --argjson v "$3" --argjson l "$labels" --arg st "$status" \
      '{address:$a,cwd:$c,name:null,labels:$l,status:{state:$st},
        foreground:{name:$v[0],cwd:$c,argv:$v}}'
  fi
}

# hc_record_row <address> <agent> <cwd> <argv-json> [labels-json]: one hc
# resume record row with the given labels ({} by default).
hc_record_row() {
  local labels="${5:-}"
  [ -n "$labels" ] || labels='{}'
  jq -nc --arg a "$1" --arg g "$2" --arg c "$3" --argjson v "$4" --argjson l "$labels" \
    '{address:$a,agent:$g,cwd:$c,argv:$v,labels:$l}'
}

# The plain/--continue pair scenario: a grok row started with
# a prompt and the same row in the --continue form the revive launches (the
# prompt dropped), in one cwd.
HC_PAIR_PLAIN_ARGV='["grok","p one"]'
HC_PAIR_CONTINUE_ARGV='["grok","--continue"]'

# hc_pair_rows <plain-first|continue-first> [plain-labels-json] [continue-labels-json]:
# the pair's record rows as a JSON array, in that row order, with those labels
# ({} by default).
hc_pair_rows() {
  local order="${1:-}" plain_labels="${2:-}" cont_labels="${3:-}" plain cont
  plain="$(hc_record_row a1 grok /wt "$HC_PAIR_PLAIN_ARGV" "$plain_labels")"
  cont="$(hc_record_row a2 grok /wt "$HC_PAIR_CONTINUE_ARGV" "$cont_labels")"
  case "$order" in
    plain-first) jq -nc --argjson a "$plain" --argjson b "$cont" '[$a,$b]' ;;
    continue-first) jq -nc --argjson a "$cont" --argjson b "$plain" '[$a,$b]' ;;
    *) echo "hc_pair_rows: unknown order '$order'" >&2; return 2 ;;
  esac
}

# hc_pair_live_gets <pc|cp|only-c> [labels-json]: the pair's live terminals as
# an hc get map, in that address order ("only-c" keeps just the --continue
# terminal live), with the given labels (sp1/tb1 by default).
hc_pair_live_gets() {
  local order="${1:-}" labels="${2:-}" p c
  p="$(hc_get_body p /wt "$HC_PAIR_PLAIN_ARGV" "$labels")"
  c="$(hc_get_body c /wt "$HC_PAIR_CONTINUE_ARGV" "$labels")"
  case "$order" in
    pc) jq -nc --argjson p "$p" --argjson c "$c" '{p:$p,c:$c}' ;;
    cp) jq -nc --argjson p "$p" --argjson c "$c" '{c:$c,p:$p}' ;;
    only-c) jq -nc --argjson c "$c" '{c:$c}' ;;
    *) echo "hc_pair_live_gets: unknown order '$order'" >&2; return 2 ;;
  esac
}

# Resume wrapper shape: `bash -lc '<agent> --resume <id>; exec bash -l'`.
hc_wrapper_script() {
  printf '%s --resume %s; exec bash -l' "$1" "$2"
}

# hc_wrapper_argv <agent> <session-id>: the wrapper's raw argv JSON.
hc_wrapper_argv() {
  jq -nc --arg s "$(hc_wrapper_script "$1" "$2")" '["bash","-lc",$s]'
}

# hc_wrapper_get_body <address> <cwd> <agent> <session-id> [labels-json] [pid] [status-state|none]:
# an hc get body for the resume wrapper terminal (default labels sp1/tb1,
# status idle).
hc_wrapper_get_body() {
  local labels="${5:-}" pid="${6:-}" status="${7:-idle}" argv
  [ -n "$labels" ] || labels='{"herdr.space":"sp1","herdr.tab":"tb1"}'
  argv="$(hc_wrapper_argv "$3" "$4")"
  if [ "$status" = none ]; then
    jq -nc --arg a "$1" --arg c "$2" --argjson v "$argv" --argjson l "$labels" --arg pid "$pid" \
      '{address:$a,cwd:$c,name:null,labels:$l,
        foreground:({name:"bash",cwd:$c,argv:$v}
          + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}'
  else
    jq -nc --arg a "$1" --arg c "$2" --argjson v "$argv" --argjson l "$labels" --arg pid "$pid" --arg st "$status" \
      '{address:$a,cwd:$c,name:null,labels:$l,status:{state:$st},
        foreground:({name:"bash",cwd:$c,argv:$v}
          + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}'
  fi
}

# hc_wrapper_record_row <address> <agent> <session-id> <cwd> [labels-json]:
# one resume record row for a wrapper terminal.
hc_wrapper_record_row() {
  local labels="${5:-}" argv
  [ -n "$labels" ] || labels='{}'
  argv="$(hc_wrapper_argv "$2" "$3")"
  jq -nc --arg a "$1" --arg g "$2" --arg s "$3" --arg c "$4" --argjson v "$argv" --argjson l "$labels" \
    '{address:$a,agent:$g,session_id:$s,cwd:$c,argv:$v,labels:$l}'
}

# hc_legacy_wrapper_shell_row <address> <cwd> <agent> <session-id> [labels-json]:
# an old record row stored as agent: shell carrying the wrapper argv.
hc_legacy_wrapper_shell_row() {
  local labels="${5:-}" argv
  [ -n "$labels" ] || labels='{}'
  argv="$(hc_wrapper_argv "$3" "$4")"
  jq -nc --arg a "$1" --arg c "$2" --argjson v "$argv" --argjson l "$labels" \
    '{address:$a,agent:"shell",cwd:$c,argv:$v,labels:$l}'
}

# Plain shell terminal shape: a shell hc terminal whose agent child
# may be suspended, backgrounded or started by a script and so must stay other.
hc_plain_shell_get_body() {
  local labels="${3:-}" pid="${4:-}"
  [ -n "$labels" ] || labels='{"herdr.space":"sp1","herdr.tab":"tb1"}'
  jq -nc --arg a "$1" --arg c "$2" --argjson l "$labels" --arg pid "$pid" \
    '{address:$a,cwd:$c,name:null,labels:$l,
      foreground:({name:"bash",cwd:$c,argv:["bash"]}
        + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}'
}

# Descendant process shape: `docker top -eo pid,ppid,args`
# header and rows with the parent pid.
hc_top_header() {
  printf 'PID PPID ARGS\n'
}

hc_descendant_top_row() {
  local pid="$1" ppid="$2"
  shift 2
  printf '%s %s %s\n' "$pid" "$ppid" "$*"
}

# Nested agent shape: an agent process below another agent process.
hc_nested_agent_top_row() {
  local pid="$1" ppid="$2" agent="$3"
  shift 3
  hc_descendant_top_row "$pid" "$ppid" "$agent" "$@"
}

# Chain stage process shape: bash <...>/skillbook-chain-<spec>/launch.sh.
# The fixture path is an explicit non-/tmp path so the /tmp argv rule does not
# mask the chain-stage unrevivable item.
hc_chain_launch_top_row() {
  local pid="$1" ppid="$2" spec="$3"
  hc_descendant_top_row "$pid" "$ppid" bash "/opt/skillbook-chain-$spec/launch.sh"
}

# hc_chain_stage_get_body <address> <cwd> <spec> <stage> [pid]: an hc get
# body for a chain stage terminal whose title label and name carry the stage.
hc_chain_stage_get_body() {
  local addr="$1" cwd="$2" spec="$3" stage="$4" pid="${5:-}"
  jq -nc --arg a "$addr" --arg c "$cwd" --arg script "/opt/skillbook-chain-$spec/launch.sh" \
    --arg title "chain #$spec: $stage" --arg name "chain-$spec-$stage" --arg pid "$pid" \
    '{address:$a,cwd:$c,name:$name,labels:{"title":$title,"herdr.space":"sp1","herdr.tab":"tb1"},
      foreground:({name:"bash",cwd:$c,argv:["bash",$script]}
        + (if $pid == "" then {} else {pid:($pid|tonumber)} end))}'
}

# Overlapping hc/kepler-server shape: a kepler-server session whose
# process pid is an hc process or one of its descendants.
hc_kepler_overlap_session() {
  local id="$1" pid="$2" adapter="${3:-claude-code}" state="${4:-idle}" label="${5:-}"
  jq -nc --arg id "$id" --arg a "$adapter" --arg st "$state" --arg l "$label" --argjson pid "$pid" \
    '{id:$id,adapterId:$a,state:$st,label:$l,process:{pid:$pid}}'
}

# `--` prompt shapes whose words look like a resume option and id:
# agent|argv-json|lookalike-argv-json. None is a resume id and the launch form
# is `--continue`; the lookalike is the same option without the `--`.
hc_dash_prompt_cases() {
  cat <<'CASES'
claude|["claude","--","--session-id","abc"]|["claude","--session-id","abc"]
grok|["grok","--","--resume","sess-1"]|["grok","--resume","sess-1"]
opencode|["opencode","--","--session","sess-1"]|["opencode","--session","sess-1"]
CASES
}

# Print-job classification shapes:
#   what|agent|mode|argv-json|launch-json
# Real print jobs keep their argv unchanged for matching, record and launch.
# TUI rows whose prompt word or option value looks like a print flag drop the
# prompt and launch with the shared form; "-" means the agent has no launch
# option table, not that it is a print job.
hc_print_job_cases() {
  cat <<'CASES'
claude -p|claude|print|["claude","-p","fix the login bug"]|["claude","-p","fix the login bug"]
claude --print|claude|print|["claude","--print","fix the login bug"]|["claude","--print","fix the login bug"]
claude -p remote-control|claude|print|["claude","-p","remote-control"]|["claude","-p","remote-control"]
claude --print remote-control|claude|print|["claude","--print","remote-control"]|["claude","--print","remote-control"]
claude -p resume id|claude|print|["claude","-p","fix the login bug","--resume","sess-1"]|["claude","-p","fix the login bug","--resume","sess-1"]
grok -p|grok|print|["grok","-p","fix the login bug"]|["grok","-p","fix the login bug"]
grok --single|grok|print|["grok","--single","fix the login bug"]|["grok","--single","fix the login bug"]
grok --prompt-file|grok|print|["grok","--prompt-file","/config/p.txt"]|["grok","--prompt-file","/config/p.txt"]
grok --prompt-json|grok|print|["grok","--prompt-json","/config/p.json"]|["grok","--prompt-json","/config/p.json"]
grok --prompt-file=value|grok|print|["grok","--prompt-file=/config/p.txt"]|["grok","--prompt-file=/config/p.txt"]
pi -p before --|pi|print|["pi","-p","--","- Summarize"]|["pi","-p","--","- Summarize"]
pi -p|pi|print|["pi","-p","fix the login bug"]|["pi","-p","fix the login bug"]
pi --print|pi|print|["pi","--print","fix the login bug"]|["pi","--print","fix the login bug"]
opencode run|opencode|print|["opencode","run","fix the login bug"]|["opencode","run","fix the login bug"]
opencode --standalone run|opencode|print|["opencode","--standalone","run","fix the login bug"]|["opencode","--standalone","run","fix the login bug"]
opencode --auto run|opencode|print|["opencode","--auto","run","fix the login bug"]|["opencode","--auto","run","fix the login bug"]
opencode --server value run|opencode|print|["opencode","--server","localhost","run","fix the login bug"]|["opencode","--server","localhost","run","fix the login bug"]
claude -- prompt starts with -p|claude|tui|["claude","--","-p","hi"]|["claude","--continue"]
claude option value looks like -p|claude|tui|["claude","--model","-p","hi"]|["claude","--continue","--model","-p"]
grok -- prompt starts with -p|grok|tui|["grok","--","-p","fix bug"]|["grok","--continue"]
grok option value looks like --single|grok|tui|["grok","--rules","--single","fix bug"]|["grok","--continue","--rules","--single"]
pi -- prompt starts with -p|pi|tui|["pi","--","-p","hi"]|-
pi option value looks like -p|pi|tui|["pi","--model","-p","hi"]|-
opencode -- run is not subcommand|opencode|tui|["opencode","--","run","fix the login bug"]|["opencode","--continue"]
opencode option value run is not subcommand|opencode|tui|["opencode","--server","run","fix the login bug"]|["opencode","--continue","--server","run"]
CASES
}

# Prompt shapes for the upgrade checks.
# hc_prompt_cases prints one line per case:
#   case|agent|mode|argv-json|launch-json|had_prompt|reason
# launch-json is "-" when the row must not launch; reason then says why.
# Print jobs are unchanged. Prompt options and positional prompt words are
# dropped; options, values and the resume/session id stay in order.
hc_prompt_cases() {
  cat <<'CASES'
claude prompt last|claude|tui|["claude","--model","opus","fix the login bug"]|["claude","--continue","--model","opus"]|1|-
claude prompt before options|claude|tui|["claude","fix the login bug","--model","opus"]|["claude","--continue","--model","opus"]|1|-
claude option value looks like prompt|claude|tui|["claude","--append-system-prompt","fix the login bug","--model","opus","real prompt"]|["claude","--continue","--append-system-prompt","fix the login bug","--model","opus"]|1|-
claude optional value looks like prompt|claude|tui|["claude","--resume","fix the login bug"]|["claude","--resume","fix the login bug"]|0|-
claude --|claude|tui|["claude","--model","opus","--","--not-an-option"]|["claude","--continue","--model","opus"]|1|-
claude -- prompt starts with -p|claude|tui|["claude","--","-p","hi"]|["claude","--continue"]|1|-
claude option value looks like -p|claude|tui|["claude","--model","-p","hi"]|["claude","--continue","--model","-p"]|1|-
claude -- before resume-looking words|claude|tui|["claude","--","--session-id","abc"]|["claude","--continue"]|1|-
claude resume id kept|claude|tui|["claude","--resume","sess-1","fix the login bug"]|["claude","--resume","sess-1"]|1|-
claude resume id before --|claude|tui|["claude","--resume","sess-1","--","--session-id","abc"]|["claude","--resume","sess-1"]|1|-
claude session-id= kept|claude|tui|["claude","--session-id=sess-2","fix"]|["claude","--session-id=sess-2"]|1|-
claude variadic values kept|claude|tui|["claude","--add-dir","/a","/b","--model","opus","fix the login bug"]|["claude","--continue","--add-dir","/a","/b","--model","opus"]|1|-
claude optional flag|claude|tui|["claude","--debug","--model","opus","fix"]|["claude","--continue","--debug","--model","opus"]|1|-
claude no prompt|claude|tui|["claude"]|["claude","--continue"]|0|-
claude prompt-free options|claude|tui|["claude","--model","opus"]|["claude","--continue","--model","opus"]|0|-
claude unknown option|claude|tui|["claude","--newopt","x"]|-|0|unknown option --newopt
claude unknown option=value|claude|tui|["claude","--newopt=x"]|-|0|unknown option --newopt
claude missing option value|claude|tui|["claude","--model"]|-|0|option --model has no value
claude print job|claude|print|["claude","-p","fix the login bug","--resume","sess-p"]|["claude","-p","fix the login bug","--resume","sess-p"]|0|-
claude print job --print|claude|print|["claude","--print","fix the login bug"]|["claude","--print","fix the login bug"]|0|-
claude print job remote-control prompt|claude|print|["claude","-p","remote-control"]|["claude","-p","remote-control"]|0|-
claude print job --print remote-control prompt|claude|print|["claude","--print","remote-control"]|["claude","--print","remote-control"]|0|-
claude remote-control|claude|tui|["claude","remote-control","--name","rc-1","--spawn","worktree"]|["claude","remote-control","--name","rc-1","--spawn","worktree"]|0|-
grok prompt last|grok|tui|["grok","--model","grok-1","fix the login bug"]|["grok","--continue","--model","grok-1"]|1|-
grok prompt before options|grok|tui|["grok","fix the login bug","--model","grok-1"]|["grok","--continue","--model","grok-1"]|1|-
grok multi-word prompt|grok|tui|["grok","fix","the","login","bug"]|["grok","--continue"]|1|-
grok multi-word prompt with options|grok|tui|["grok","--model","grok-1","fix","the","login","bug"]|["grok","--continue","--model","grok-1"]|1|-
grok option value looks like prompt|grok|tui|["grok","--rules","fix the login bug","real prompt"]|["grok","--continue","--rules","fix the login bug"]|1|-
grok --|grok|tui|["grok","--","fix the login bug"]|["grok","--continue"]|1|-
grok -- prompt starts with -p|grok|tui|["grok","--","-p","fix bug"]|["grok","--continue"]|1|-
grok option value looks like --single|grok|tui|["grok","--rules","--single","fix bug"]|["grok","--continue","--rules","--single"]|1|-
grok -- before resume-looking words|grok|tui|["grok","--","--resume","sess-1"]|["grok","--continue"]|1|-
grok resume id kept|grok|tui|["grok","--resume","sess-1","fix the login bug"]|["grok","--resume","sess-1"]|1|-
grok session id before --|grok|tui|["grok","--session-id","sess-2","--","--resume","sess-1"]|["grok","--session-id","sess-2"]|1|-
grok short session id kept|grok|tui|["grok","-s","sess-2","fix"]|["grok","-s","sess-2"]|1|-
grok resume= kept|grok|tui|["grok","--resume=sess-3","fix"]|["grok","--resume=sess-3"]|1|-
grok print job prompt-file|grok|print|["grok","--prompt-file","/config/p.txt"]|["grok","--prompt-file","/config/p.txt"]|0|-
grok print job prompt-json|grok|print|["grok","--prompt-json","/config/p.json"]|["grok","--prompt-json","/config/p.json"]|0|-
grok print job prompt-file=value|grok|print|["grok","--prompt-file=/config/p.txt"]|["grok","--prompt-file=/config/p.txt"]|0|-
grok no prompt|grok|tui|["grok"]|["grok","--continue"]|0|-
grok unknown option|grok|tui|["grok","--newopt"]|-|0|unknown option --newopt
grok print job|grok|print|["grok","--single","fix the login bug"]|["grok","--single","fix the login bug"]|0|-
grok print job -p|grok|print|["grok","-p","fix the login bug"]|["grok","-p","fix the login bug"]|0|-
opencode prompt last|opencode|tui|["opencode","--session","sess-1","--prompt","fix the login bug"]|["opencode","--session","sess-1"]|1|-
opencode prompt before options|opencode|tui|["opencode","--prompt","fix the login bug","--session","sess-1"]|["opencode","--session","sess-1"]|1|-
opencode short prompt|opencode|tui|["opencode","-p","fix the login bug","--auto"]|["opencode","--continue","--auto"]|1|-
opencode prompt=value|opencode|tui|["opencode","--prompt=fix the login bug","--session=sess-2"]|["opencode","--session=sess-2"]|1|-
opencode option value looks like prompt|opencode|tui|["opencode","--server","fix the login bug","--prompt","real"]|["opencode","--continue","--server","fix the login bug"]|1|-
opencode --|opencode|tui|["opencode","--","fix the login bug"]|["opencode","--continue"]|1|-
opencode -- before session words|opencode|tui|["opencode","--","--session","sess-1"]|["opencode","--continue"]|1|-
opencode short session before --|opencode|tui|["opencode","-s","sess-3","--","--session","sess-1"]|["opencode","-s","sess-3"]|1|-
opencode -- after prompt|opencode|tui|["opencode","--prompt","fix the login bug","--"]|["opencode","--continue"]|1|-
opencode no prompt|opencode|tui|["opencode","--auto"]|["opencode","--continue","--auto"]|0|-
opencode unknown option|opencode|tui|["opencode","--newopt"]|-|0|unknown option --newopt
opencode print job|opencode|print|["opencode","run","fix the login bug"]|["opencode","run","fix the login bug"]|0|-
opencode print job global flag|opencode|print|["opencode","--standalone","run","fix the login bug"]|["opencode","--standalone","run","fix the login bug"]|0|-
opencode print job auto flag|opencode|print|["opencode","--auto","run","fix the login bug"]|["opencode","--auto","run","fix the login bug"]|0|-
opencode print job option value|opencode|print|["opencode","--server","localhost","run","fix the login bug"]|["opencode","--server","localhost","run","fix the login bug"]|0|-
opencode option value run is not subcommand|opencode|tui|["opencode","--server","run","fix the login bug"]|["opencode","--continue","--server","run"]|1|-
opencode -- run is not subcommand|opencode|tui|["opencode","--","run","fix the login bug"]|["opencode","--continue"]|1|-
pi print job|pi|print|["pi","--print","fix the login bug"]|["pi","--print","fix the login bug"]|0|-
pi short print job|pi|print|["pi","-p","fix the login bug"]|["pi","-p","fix the login bug"]|0|-
pi -- prompt starts with -p|pi|tui|["pi","--","-p","hi"]|-|0|agent pi has no option table
pi option value looks like -p|pi|tui|["pi","--model","-p","hi"]|-|0|agent pi has no option table
codex without a table|codex|tui|["codex","fix the login bug"]|-|0|agent codex has no option table
codex no arguments|codex|tui|["codex"]|["codex"]|0|-
CASES
}
