# fake-hc.sh - the one fake hc case stub.
# Sourced by the hc checks that need a fake binary.
# Answers --version, update, and server status.
# Does not define ok or bad. Each check keeps its own (ADR-0013).
#
# write_fake_hc <file> <version-label> <update-rc> <server-rc>

# fake_hc_run_payload <address>: the hc run success payload. The
# generated fixture hc and the upgrade-docker fake hc both print this one
# shape, so the two stubs cannot drift.
fake_hc_run_payload() {
  printf '{"address":"%s"}\n' "$1"
}

write_fake_hc() {
  local path="$1" ver="$2" update_rc="$3" server_rc="$4"
  mkdir -p "$(dirname "$path")"
  cat > "$path" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --version) echo "hc $ver"; exit 0 ;;
  update) exit $update_rc ;;
  server)
    [ "\${2:-}" = status ] || exit 3
    exit $server_rc
    ;;
esac
exit 0
EOF
  chmod +x "$path"
}

FAKE_HC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# `hc connect` for any fake hc: doc.get/doc.set with version CAS against
# <dir>/docs/<name>.json, each request logged to <dir>/connect.log.
# Knob files and shapes: scripts/lib/fake_hc_connect.py.
# fake_hc_connect_cmd <dir>: the command line a fake hc runs for `connect`.
fake_hc_connect_cmd() {
  printf "exec python3 '%s/fake_hc_connect.py' '%s'" "$FAKE_HC_LIB_DIR" "$1"
}

# fake_hc_doc_seed <dir> <name> <value-json> <version>
fake_hc_doc_seed() {
  mkdir -p "$1/docs"
  jq -c --argjson ver "$4" '{value: ., version: $ver}' <<<"$3" >"$1/docs/$2.json"
}

# Fixture tree under <dir>: ls.json, get/<address>.json, send.log, calls.log, docs/.
# Optional fixture files under <dir>:
#   run_exits_in       fixed substring of "<cwd> <argv...>": a matching launch
#                      still returns its address, then leaves ls and frees its
#                      name, as hc does when the launched program exits. A live
#                      name cannot be reused.
#   name_taken         a name a live terminal already holds
#   run_fails_in       a cwd whose run fails with spawn_failed
#   run_no_address_in  a cwd whose run exits 0 printing no address JSON
#   run_bad_address_in a cwd whose run exits 0 printing malformed address JSON
#   block_run          every run exits 1
#   ls_fails           ls exits 1 with a server error
#   ls_fails_after_run "<skip> <count> <substring>": once a run whose
#                      "<cwd> <argv...>" holds the substring returned, <skip>
#                      ls calls answer, then <count> fail, then ls recovers
#   get_fail           get exits 1 for addresses matching this shell pattern
#   get_fails_after_run "<skip> <address> <ended|listed|ls_fails|finished> <substring>":
#                      once a run whose "<cwd> <argv...>" holds the substring
#                      returned, the window opens. <address> is a shell
#                      pattern in every mode, and <skip> counts the gets of
#                      any address that matches it. After <skip> such gets
#                      answer, each later matching get acts by mode: ended
#                      drops the terminal from ls and fails, listed keeps it
#                      and fails, ls_fails fails once and also fails the next
#                      ls, finished drops the terminal from ls and answers
#                      its body with state "finished", as hc get does for a
#                      finished terminal launched without --rm
#   get_fail_window    "<skip> <address> <ended|listed|ls_fails|finished>": the
#                      same without waiting for a run
#   core_down_after_run  touches core_down after a run
#   run_addrs          the address each run hands out, one per line (hc hands out
#                      freed addresses again)
#   run_addr_from_ls   a run gets t<terminals in ls.json + 1>, so a cleared ls
#                      hands out freed addresses again
#   labels_as_list     get prints labels as the [{key,val}] list some hc payloads use
#   flip_status_after_get <state>: after one get answers, rewrite every get
#                      fixture's status to <state> and remove the knob
# Version line avoids the --version) echo "hc marker test-hc-fake-once.sh greps for.
write_fake_hc_resume_fixtures() {
  local path="$1" dir="$2" payload_fn
  # The fixture is standalone, so embed the one payload helper definition.
  payload_fn="$(declare -f fake_hc_run_payload)"
  mkdir -p "$dir/get"
  cat >"$path" <<EOF
#!/usr/bin/env bash
FIXTURE_DIR='$dir'
$payload_fn
# drop_address <address>: takes the terminal out of ls.json.
drop_address() {
  [ -f "\$FIXTURE_DIR/ls.json" ] || return 0
  jq --arg a "\$1" '.terminals |= map(select(.address != \$a))' "\$FIXTURE_DIR/ls.json" >"\$FIXTURE_DIR/ls.json.tmp" \\
    && mv "\$FIXTURE_DIR/ls.json.tmp" "\$FIXTURE_DIR/ls.json"
}
# arm_after_run <fixture> <window> <n> <launch>: once <launch> holds the
# substring after the fixture's first <n> fields, moves those fields to <window>.
arm_after_run() {
  local from="\$FIXTURE_DIR/\$1" pat
  [ -f "\$from" ] || return 0
  pat="\$(cut -d' ' -f"\$((\$3+1))-" "\$from")"
  printf '%s' "\$4" | grep -qF -- "\$pat" || return 0
  cut -d' ' -f"1-\$3" "\$from" >"\$FIXTURE_DIR/\$2"
  rm -f "\$from"
}
printf '%s\n' "\$*" >>"\$FIXTURE_DIR/calls.log"
case "\${1:-}" in
  --version) echo 'hc-fixture'; exit 0 ;;
  update) exit 0 ;;
  ls)
    shift
    [ "\${1:-}" = --json ] || exit 3
    echo ls >>"\$FIXTURE_DIR/ls.log"
    if [ -f "\$FIXTURE_DIR/ls_fails" ]; then echo "hc: server not reachable" >&2; exit 1; fi
    if [ -f "\$FIXTURE_DIR/ls_fail_window" ]; then
      read -r ls_skip ls_count <"\$FIXTURE_DIR/ls_fail_window"
      if [ "\$ls_skip" -gt 0 ]; then
        echo "\$((ls_skip-1)) \$ls_count" >"\$FIXTURE_DIR/ls_fail_window"
      elif [ "\$ls_count" -gt 0 ]; then
        echo "0 \$((ls_count-1))" >"\$FIXTURE_DIR/ls_fail_window"
        echo "hc: server not reachable" >&2; exit 1
      fi
    fi
    [ -f "\$FIXTURE_DIR/ls.json" ] || exit 1
    cat "\$FIXTURE_DIR/ls.json"
    exit \${HC_FIXTURE_LS_RC:-0}
    ;;
  get)
    addr="\$2"
    shift 2
    [ "\${1:-}" = --json ] || exit 3
    if [ -f "\$FIXTURE_DIR/get_fail" ]; then
      case "\$addr" in \$(cat "\$FIXTURE_DIR/get_fail")) echo "hc get failed" >&2; exit 1 ;; esac
    fi
    if [ -f "\$FIXTURE_DIR/get_fail_window" ]; then
      read -r get_skip get_addr get_mode <"\$FIXTURE_DIR/get_fail_window"
      case "\$addr" in
        \$get_addr)
          if [ "\$get_skip" -gt 0 ]; then
            echo "\$((get_skip-1)) \$get_addr \$get_mode" >"\$FIXTURE_DIR/get_fail_window"
          else
            case "\$get_mode" in
              finished)
                drop_address "\$addr"
                jq '.state = "finished"' "\$FIXTURE_DIR/get/\${addr}.json" >"\$FIXTURE_DIR/get/\${addr}.json.tmp" \\
                  && mv "\$FIXTURE_DIR/get/\${addr}.json.tmp" "\$FIXTURE_DIR/get/\${addr}.json"
                ;;
              ended)
                drop_address "\$addr"
                echo "hc get failed" >&2; exit 1
                ;;
              ls_fails)
                rm -f "\$FIXTURE_DIR/get_fail_window"
                echo "0 1" >"\$FIXTURE_DIR/ls_fail_window"
                echo "hc get failed" >&2; exit 1
                ;;
              *)
                echo "hc get failed" >&2; exit 1
                ;;
            esac
          fi
          ;;
      esac
    fi
    file="\$FIXTURE_DIR/get/\${addr}.json"
    [ -f "\$file" ] || exit 1
    if [ -f "\$FIXTURE_DIR/labels_as_list" ]; then
      jq '.labels |= ((. // {}) | to_entries | map({key,val:.value}))' "\$file"
    else
      cat "\$file"
    fi
    if [ -f "\$FIXTURE_DIR/flip_status_after_get" ]; then
      new_state="\$(cat "\$FIXTURE_DIR/flip_status_after_get")"
      for gf in "\$FIXTURE_DIR"/get/*.json; do
        [ -f "\$gf" ] || continue
        jq --arg s "\$new_state" '.status = {state:\$s}' "\$gf" >"\$gf.tmp" && mv "\$gf.tmp" "\$gf"
      done
      rm -f "\$FIXTURE_DIR/flip_status_after_get"
    fi
    exit \${HC_FIXTURE_GET_RC:-0}
    ;;
  send)
    addr="\$2"
    text="\$3"
    printf '%s\t%s\n' "\$addr" "\$text" >>"\$FIXTURE_DIR/send.log"
    exit \${HC_FIXTURE_SEND_RC:-0}
    ;;
  run)
    if [ "\${2:-}" = --help ]; then echo '--outlive-parent'; exit 0; fi
    [ -f "\$FIXTURE_DIR/block_run" ] && exit 1
    shift
    if [ -f "\$FIXTURE_DIR/run_hook" ] && [ ! -f "\$FIXTURE_DIR/run_hook.done" ]; then
      : >"\$FIXTURE_DIR/run_hook.done"
      bash "\$FIXTURE_DIR/run_hook" || true
    fi
    labels=() cwd=/config name= argv=()
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --bg|--outlive-parent) shift ;;
        --label) labels+=("\$2"); shift 2 ;;
        --name) name="\$2"; shift 2 ;;
        --cwd) cwd="\$2"; shift 2 ;;
        --) shift; argv=("\$@"); break ;;
        *) shift ;;
      esac
    done
    if [ -f "\$FIXTURE_DIR/run_fails_in" ] && [ "\$cwd" = "\$(cat "\$FIXTURE_DIR/run_fails_in" 2>/dev/null)" ]; then
      jq -nc --arg c "\$cwd" '{error:{kind:"spawn_failed",message:("cannot start a terminal in " + \$c)}}'
      exit 1
    fi
    if [ -f "\$FIXTURE_DIR/run_no_address_in" ] && [ "\$cwd" = "\$(cat "\$FIXTURE_DIR/run_no_address_in" 2>/dev/null)" ]; then
      echo 'hc: started without an address payload'
      exit 0
    fi
    if [ -f "\$FIXTURE_DIR/run_bad_address_in" ] && [ "\$cwd" = "\$(cat "\$FIXTURE_DIR/run_bad_address_in" 2>/dev/null)" ]; then
      echo '{"address": "t-run-trunc'
      exit 0
    fi
    name_held=0
    if [ -n "\$name" ]; then
      if [ -f "\$FIXTURE_DIR/name_taken" ] && [ "\$name" = "\$(cat "\$FIXTURE_DIR/name_taken" 2>/dev/null || true)" ]; then
        name_held=1
      fi
      if [ "\$name_held" = 0 ] && [ -f "\$FIXTURE_DIR/ls.json" ]; then
        while IFS= read -r la; do
          [ -n "\$la" ] || continue
          ln="\$(jq -r '.name // empty' "\$FIXTURE_DIR/get/\${la}.json" 2>/dev/null || true)"
          [ "\$ln" = "\$name" ] && { name_held=1; break; }
        done < <(jq -r '.terminals[].address' "\$FIXTURE_DIR/ls.json" 2>/dev/null || true)
      fi
    fi
    if [ "\$name_held" = 1 ]; then
      jq -nc --arg n "\$name" '{error:{hint:"pick another name, or kill the one holding it",kind:"name_taken",message:("a live terminal is already named \\"" + \$n + "\\"")}}'
      exit 1
    fi
    n=\$(wc -l <"\$FIXTURE_DIR/run.log" 2>/dev/null | tr -d ' ')
    n=\$((n+1))
    addr="t-run-\$n"
    if [ -f "\$FIXTURE_DIR/run_addr_from_ls" ]; then
      addr="t\$((\$(jq '.terminals | length' "\$FIXTURE_DIR/ls.json" 2>/dev/null || echo 0)+1))"
    fi
    # run_addrs: line n is the address this run gets (hc hands out freed addresses again).
    if [ -s "\$FIXTURE_DIR/run_addrs" ]; then
      addr="\$(sed -n "\${n}p" "\$FIXTURE_DIR/run_addrs")"
      addr="\${addr:-t-run-\$n}"
    fi
    echo "\$addr" >>"\$FIXTURE_DIR/run.log"
    fg_name="\${argv[0]:-bash}"
    fg_name="\${fg_name##*/}"
    jq -n --arg a "\$addr" --arg cwd "\$cwd" --arg name "\$name" --arg fg "\$fg_name" \\
      --argjson argv "\$(jq -nc '\$ARGS.positional' --args -- "\${argv[@]:-bash}")" \\
      --argjson labels "\$(printf '%s\\n' "\${labels[@]}" | awk -F= '{print "{\\"key\\":\\""\$1"\\",\\"val\\":\\""\$2"\\"}"}' | jq -s 'reduce .[] as \$i ({}; .[\$i.key]=\$i.val)' 2>/dev/null || echo '{}')" \\
      '{address:\$a,cwd:\$cwd,name:\$name,labels:\$labels,foreground:{name:\$fg,cwd:\$cwd,argv:\$argv}}' \\
      >"\$FIXTURE_DIR/get/\${addr}.json"
    if [ -f "\$FIXTURE_DIR/ls.json" ]; then
      jq --arg a "\$addr" '.terminals += [{address:\$a}]' "\$FIXTURE_DIR/ls.json" >"\$FIXTURE_DIR/ls.json.tmp" \\
        && mv "\$FIXTURE_DIR/ls.json.tmp" "\$FIXTURE_DIR/ls.json"
    fi
    dying=0
    if [ -f "\$FIXTURE_DIR/run_exits_in" ]; then
      pat="\$(cat "\$FIXTURE_DIR/run_exits_in" 2>/dev/null || true)"
      if [ -n "\$pat" ] && printf '%s' "\$cwd \${argv[*]}" | grep -qF -- "\$pat"; then dying=1; fi
    fi
    if [ "\$dying" = 1 ]; then
      rm -f "\$FIXTURE_DIR/get/\${addr}.json"
      drop_address "\$addr"
    fi
    arm_after_run ls_fails_after_run ls_fail_window 2 "\$cwd \${argv[*]}"
    arm_after_run get_fails_after_run get_fail_window 3 "\$cwd \${argv[*]}"
    [ -f "\$FIXTURE_DIR/core_down_after_run" ] && : >"\$FIXTURE_DIR/core_down"
    fake_hc_run_payload "\$addr"
    exit 0
    ;;
  label)
    addr="\$2"; kv="\$3"
    k="\${kv%%=*}"; v="\${kv#*=}"
    jq --arg k "\$k" --arg v "\$v" '.labels[\$k]=\$v' "\$FIXTURE_DIR/get/\${addr}.json" >"\$FIXTURE_DIR/get/\${addr}.json.tmp" \\
      && mv "\$FIXTURE_DIR/get/\${addr}.json.tmp" "\$FIXTURE_DIR/get/\${addr}.json"
    exit 0
    ;;
  attach)
    addr="\$2"
    printf '[attached %s]\n' "\$addr"
    sleep 0.05
    raw=\$(timeout 2 cat || true)
    payload="\${raw%%\$'\\034'*}"
    text="\${payload%\$'\\r'}"
    printf '%s\t%s\n' "\$addr" "\$text" >>"\$FIXTURE_DIR/send.log"
    printf '[detached from %s]\n' "\$addr"
    exit \${HC_FIXTURE_SEND_RC:-0}
    ;;
  connect)
    $(fake_hc_connect_cmd "$dir")
    ;;
  server)
    [ "\${2:-}" = status ] || exit 3
    ;;
esac
exit 0
EOF
  chmod +x "$path"
  : >"$dir/send.log"
  : >"$dir/ls.log"
  : >"$dir/calls.log"
  : >"$dir/run.log"
}
