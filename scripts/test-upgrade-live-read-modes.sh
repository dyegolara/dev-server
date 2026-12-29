#!/usr/bin/env bash
# test-upgrade-live-read-modes.sh - pins the contract-owned live-read mode
# vocabulary and validation at the python subcommands and the bash lib.
set -u
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d /tmp/test-upgrade-live-read.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0; skip=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
skipd() { echo "SKIP: $1"; skip=$((skip+1)); }

if ! command -v python3 >/dev/null 2>&1; then
  skipd "python3 not available"
  echo "PASS=$pass FAIL=$fail SKIP=$skip"
  exit 0
fi

SNAP="$DIR/scripts/lib/upgrade_snapshot.py"
CONTRACT="$DIR/scripts/lib/upgrade_contract.py"

if python3 - "$DIR" >/dev/null 2>&1 <<'PY'
import sys

sys.path.insert(0, sys.argv[1] + "/scripts/lib")
import upgrade_contract as c

assert c.LIVE_READ_MODES == ("lenient", "strict", "strict-skip-ended")
lenient = c.parse_live_read_mode("lenient")
assert (lenient.name, lenient.strict, lenient.skip_finished) == ("lenient", False, False)
strict = c.parse_live_read_mode("strict")
assert (strict.name, strict.strict, strict.skip_finished) == ("strict", True, False)
skip = c.parse_live_read_mode("strict-skip-ended")
assert (skip.name, skip.strict, skip.skip_finished) == ("strict-skip-ended", True, True)
for mode, want in (
    ("skip-ended", "unknown live read mode: 'skip-ended'"),
    ("", "unknown live read mode: ''"),
):
    try:
        c.parse_live_read_mode(mode)
    except ValueError as e:
        assert str(e) == want, (mode, str(e))
    else:
        raise AssertionError(f"accepted unknown mode {mode!r}")
PY
then ok "contract owns the live-read mode vocabulary and its validation message"
else bad "contract live-read mode vocabulary and validation"
fi

run_py() {
  PY_RC=0
  PY_OUT="$(python3 "$@" 2>"$TMP/py.err")" || PY_RC=$?
  PY_ERR="$(cat "$TMP/py.err")"
}

GOOD_LS="$TMP/ls-good.json"
printf '%s' '{"terminals":[{"address":"t1"},{"address":"t2"}]}' >"$GOOD_LS"
BAD_LS="$TMP/ls-bad"
printf '%s' 'not json' >"$BAD_LS"

ls_ok=1
for mode in lenient strict strict-skip-ended __absent__; do
  if [ "$mode" = __absent__ ]; then
    run_py "$SNAP" ls-addresses "$GOOD_LS"
  else
    run_py "$SNAP" ls-addresses "$GOOD_LS" "$mode"
  fi
  if [ "$PY_RC" -ne 0 ] || [ "$PY_OUT" != $'t1\nt2' ] || [ -n "$PY_ERR" ]; then
    ls_ok=0
    ls_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"
  fi
done
[ "$ls_ok" -eq 1 ] \
  && ok "ls-addresses accepts lenient, strict, strict-skip-ended and the absent default" \
  || bad "ls-addresses valid modes: $ls_detail"

ls_bad_ok=1
for mode in lenient strict strict-skip-ended; do
  run_py "$SNAP" ls-addresses "$BAD_LS" "$mode"
  if [ "$mode" = lenient ]; then
    [ "$PY_RC" -eq 0 ] && [ -z "$PY_OUT" ] && [ -z "$PY_ERR" ] || {
      ls_bad_ok=0; ls_bad_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"; }
  else
    [ "$PY_RC" -ne 0 ] && [ -z "$PY_OUT" ] && [ "$PY_ERR" = "hc ls printed unparsable output" ] || {
      ls_bad_ok=0; ls_bad_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"; }
  fi
done
[ "$ls_bad_ok" -eq 1 ] \
  && ok "ls-addresses keeps lenient empty and strict unparsable failure" \
  || bad "ls-addresses unparsable matrix: $ls_bad_detail"

GETS_DIR="$TMP/gets"
mkdir -p "$GETS_DIR"
printf '%s' '{"terminals":[{"address":"t1"},{"address":"t2"},{"address":"t3"},{"address":"t4"}]}' >"$GETS_DIR/ls"
printf '%s' '{"state":"idle"}' >"$GETS_DIR/1"
printf '%s' '{"state":"finished"}' >"$GETS_DIR/2"
printf '%s' '{"name":"nostate"}' >"$GETS_DIR/3"

gets_ok=1
for mode in lenient strict strict-skip-ended __absent__; do
  if [ "$mode" = __absent__ ]; then
    run_py "$SNAP" gets-map "$GETS_DIR"
    want='{"t1": {"state": "idle"}, "t2": {"state": "finished"}, "t3": {"name": "nostate"}}'
  else
    run_py "$SNAP" gets-map "$GETS_DIR" "$mode"
    case "$mode" in
      strict-skip-ended) want='{"t1": {"state": "idle"}, "t3": {"name": "nostate"}}' ;;
      *) want='{"t1": {"state": "idle"}, "t2": {"state": "finished"}, "t3": {"name": "nostate"}}' ;;
    esac
  fi
  if [ "$PY_RC" -ne 0 ] || [ "$PY_OUT" != "$want" ] || [ -n "$PY_ERR" ]; then
    gets_ok=0
    gets_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"
  fi
done
[ "$gets_ok" -eq 1 ] \
  && ok "gets-map keeps finished bodies except in strict-skip-ended and leaves ended addresses out" \
  || bad "gets-map finished-body matrix: $gets_detail"

GETS_BAD="$TMP/gets-bad"
mkdir -p "$GETS_BAD"
printf '%s' '{"terminals":[{"address":"t1"}]}' >"$GETS_BAD/ls"
printf '%s' 'not json' >"$GETS_BAD/1"
gets_bad_ok=1
for mode in lenient strict strict-skip-ended; do
  run_py "$SNAP" gets-map "$GETS_BAD" "$mode"
  if [ "$mode" = lenient ]; then
    [ "$PY_RC" -eq 0 ] && [ "$PY_OUT" = '{"t1": {}}' ] && [ -z "$PY_ERR" ] || {
      gets_bad_ok=0; gets_bad_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"; }
  else
    [ "$PY_RC" -ne 0 ] && [ -z "$PY_OUT" ] && [ "$PY_ERR" = "hc get t1 printed unparsable output" ] || {
      gets_bad_ok=0; gets_bad_detail="mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"; }
  fi
done
[ "$gets_bad_ok" -eq 1 ] \
  && ok "gets-map keeps lenient empty bodies and strict unparsable failure" \
  || bad "gets-map unparsable matrix: $gets_bad_detail"

py_unknown_ok=1
for cmd in ls-addresses gets-map; do
  [ "$cmd" = ls-addresses ] && target="$GOOD_LS" || target="$GETS_DIR"
  for mode in skip-ended bogus ""; do
    run_py "$SNAP" "$cmd" "$target" "$mode"
    want="unknown live read mode: '$mode'"
    if [ "$PY_RC" -ne 1 ] || [ -n "$PY_OUT" ] || [ "$PY_ERR" != "$want" ]; then
      py_unknown_ok=0
      py_unknown_detail="$cmd mode=$mode rc=$PY_RC out=$PY_OUT err=$PY_ERR"
    fi
  done
done
[ "$py_unknown_ok" -eq 1 ] \
  && ok "python snapshot subcommands reject unknown live read modes with the contract message" \
  || bad "python subcommands reject unknown modes: $py_unknown_detail"

BIN="$TMP/bin"
mkdir -p "$BIN" "$TMP/hc/get"
REAL_PYTHON3="$(command -v python3)"
cat >"$BIN/docker" <<EOF
#!/usr/bin/env bash
TMP='$TMP'
REAL_PYTHON3='$REAL_PYTHON3'
printf '%s\n' "\$*" >>"\$TMP/calls.log"
case "\${1:-}" in
  exec)
    shift
    while [ \$# -gt 0 ]; do
      case "\$1" in
        -u|-e|-w) shift 2 ;;
        -i) shift ;;
        dev-box) shift; break ;;
        *) shift ;;
      esac
    done
    if [ "\${1:-}" = bash ] && [ "\${2:-}" = -c ]; then
      [ -f "\$TMP/core_down" ] && exit 1
      exit 0
    fi
    if [ "\${1:-}" = hc ]; then
      shift
      printf '%s\n' "\$*" >>"\$TMP/hc-calls.log"
      case "\${1:-}" in
        ls)
          [ -f "\$TMP/ls_fails" ] && { echo "hc: server not reachable" >&2; exit 1; }
          cat "\$TMP/ls.json"
          exit 0
          ;;
        get)
          addr="\$2"
          if [ -f "\$TMP/get_fail_\$addr" ]; then
            if [ -f "\$TMP/get_ended_\$addr" ]; then
              "\$REAL_PYTHON3" -c 'import json, sys
p, addr = sys.argv[1], sys.argv[2]
with open(p, encoding="utf-8") as f: d = json.load(f)
d["terminals"] = [t for t in d.get("terminals", []) if t.get("address") != addr]
with open(p, "w", encoding="utf-8") as f: json.dump(d, f)' "\$TMP/ls.json" "\$addr"
            fi
            echo "hc get failed" >&2
            exit 1
          fi
          cat "\$TMP/hc/get/\$addr.json"
          exit 0
          ;;
      esac
    fi
    ;;
esac
exit 0
EOF
chmod +x "$BIN/docker"

reset_hc() {
  : >"$TMP/calls.log"
  : >"$TMP/hc-calls.log"
  rm -f "$TMP/ls_fails" "$TMP/core_down" "$TMP"/get_fail_* "$TMP"/get_ended_*
  printf '%s' '{"terminals":[{"address":"t1"},{"address":"t2"}]}' >"$TMP/ls.json"
  printf '%s' '{"state":"idle"}' >"$TMP/hc/get/t1.json"
  printf '%s' '{"state":"idle"}' >"$TMP/hc/get/t2.json"
}

run_bash_mode() { # <out-file> <mode|__absent__>
  local out="$1" mode="$2" errfile="$TMP/bash.err"
  BASH_RC=0
  if [ "$mode" = __absent__ ]; then
    BASH_OUT="$(UPGRADE_NO_SUDO=1 PATH="$BIN:$PATH" bash -c '
      . "$1"
      upgrade_write_live_gets dev-box dev "$2"
    ' _ "$DIR/scripts/lib/agent-upgrade.sh" "$out" 2>"$errfile")" || BASH_RC=$?
  else
    BASH_OUT="$(UPGRADE_NO_SUDO=1 PATH="$BIN:$PATH" bash -c '
      . "$1"
      upgrade_write_live_gets dev-box dev "$2" "$3"
    ' _ "$DIR/scripts/lib/agent-upgrade.sh" "$out" "$mode" 2>"$errfile")" || BASH_RC=$?
  fi
  BASH_ERR="$(cat "$errfile")"
}

bash_unknown_ok=1
for mode in skip-ended "" bogus; do
  reset_hc
  out="$TMP/unknown.json"
  rm -f "$out"
  run_bash_mode "$out" "$mode"
  want="unknown live read mode: '$mode'"
  if [ "$BASH_RC" -ne 1 ] || [ -n "$BASH_OUT" ] || [ "$BASH_ERR" != "$want" ] \
    || [ -e "$out" ] || [ -s "$TMP/calls.log" ]; then
    bash_unknown_ok=0
    bash_unknown_detail="mode=$mode rc=$BASH_RC out=$BASH_OUT err=$BASH_ERR exists=$([ -e "$out" ] && echo yes || echo no) calls=$(wc -l <"$TMP/calls.log" | tr -d ' ')"
  fi
done
[ "$bash_unknown_ok" -eq 1 ] \
  && ok "upgrade_write_live_gets rejects unknown modes before any hc call with the contract message" \
  || bad "upgrade_write_live_gets unknown modes: $bash_unknown_detail"

bash_matrix_ok=1
bash_matrix=""
for mode in __absent__ lenient strict strict-skip-ended; do
  reset_hc
  printf '%s' '{"state":"finished"}' >"$TMP/hc/get/t2.json"
  out="$TMP/out-$mode.json"
  rm -f "$out"
  run_bash_mode "$out" "$mode"
  content="$(cat "$out" 2>/dev/null || echo MISSING)"
  bash_matrix="$bash_matrix[$mode $BASH_RC $content ${BASH_ERR:-none}]"
done
want='[__absent__ 0 {"t1": {"state": "idle"}, "t2": {"state": "finished"}} none]'
want="$want"'[lenient 0 {"t1": {"state": "idle"}, "t2": {"state": "finished"}} none]'
want="$want"'[strict 0 {"t1": {"state": "idle"}, "t2": {"state": "finished"}} none]'
want="$want"'[strict-skip-ended 0 {"t1": {"state": "idle"}} none]'
[ "$bash_matrix" = "$want" ] \
  && ok "upgrade_write_live_gets keeps the finished-body matrix for all modes" \
  || bad "upgrade_write_live_gets finished matrix: $bash_matrix"

bash_ended_ok=1
reset_hc
: >"$TMP/get_fail_t2"
: >"$TMP/get_ended_t2"
out="$TMP/ended-strict.json"
rm -f "$out"
run_bash_mode "$out" strict
[ "$BASH_RC" -eq 1 ] && [ -z "$BASH_OUT" ] && [ "$BASH_ERR" = "hc get t2 failed" ] && [ ! -e "$out" ] || {
  bash_ended_ok=0
  bash_ended_detail="strict rc=$BASH_RC out=$BASH_OUT err=$BASH_ERR exists=$([ -e "$out" ] && echo yes || echo no)"
}
reset_hc
: >"$TMP/get_fail_t2"
: >"$TMP/get_ended_t2"
out="$TMP/ended-skip.json"
rm -f "$out"
run_bash_mode "$out" strict-skip-ended
content="$(cat "$out" 2>/dev/null || echo MISSING)"
[ "$BASH_RC" -eq 0 ] && [ -z "$BASH_OUT" ] && [ -z "$BASH_ERR" ] \
  && [ "$content" = '{"t1": {"state": "idle"}}' ] || {
  bash_ended_ok=0
  bash_ended_detail="$bash_ended_detail skip rc=$BASH_RC out=$BASH_OUT err=$BASH_ERR content=$content"
}
[ "$bash_ended_ok" -eq 1 ] \
  && ok "upgrade_write_live_gets fails strict and skips ended terminals only in strict-skip-ended" \
  || bad "upgrade_write_live_gets ended terminals: $bash_ended_detail"

bash_ls_ok=1
reset_hc
: >"$TMP/ls_fails"
out="$TMP/ls-strict.json"
rm -f "$out"
run_bash_mode "$out" strict
[ "$BASH_RC" -eq 1 ] && [ -z "$BASH_OUT" ] && [ "$BASH_ERR" = "hc ls failed" ] && [ ! -e "$out" ] || {
  bash_ls_ok=0
  bash_ls_detail="strict rc=$BASH_RC out=$BASH_OUT err=$BASH_ERR"
}
reset_hc
: >"$TMP/ls_fails"
out="$TMP/ls-lenient.json"
rm -f "$out"
run_bash_mode "$out" lenient
content="$(cat "$out" 2>/dev/null || echo MISSING)"
[ "$BASH_RC" -eq 0 ] && [ -z "$BASH_OUT" ] && [ -z "$BASH_ERR" ] && [ "$content" = '{}' ] || {
  bash_ls_ok=0
  bash_ls_detail="$bash_ls_detail lenient rc=$BASH_RC out=$BASH_OUT err=$BASH_ERR content=$content"
}
[ "$bash_ls_ok" -eq 1 ] \
  && ok "upgrade_write_live_gets fails strict hc ls and reads lenient hc ls as empty" \
  || bad "upgrade_write_live_gets hc ls failure: $bash_ls_detail"

echo "PASS=$pass FAIL=$fail SKIP=$skip"
[ "$fail" -eq 0 ]
