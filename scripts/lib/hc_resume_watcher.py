#!/usr/bin/env python3
"""Watcher helpers for hc resume record rows."""
from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
from pathlib import Path
from typing import Any, TypedDict

sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_contract import (
    RECORD_ADDRESS,
    RECORD_AGENT,
    RECORD_ARGV,
    RECORD_CWD,
    RECORD_LABELS,
    RECORD_SESSION_ID,
    RECORD_SHELL,
    parse_record_row,
)
from upgrade_hc_shared import (
    LaunchArgvError,
    assign_herdr_labels,
    basename_cmd,
    effective_agent_name,
    effective_argv,
    is_print_job,
    is_shell_name,
    labels_from_terminal,
    labels_match,
    launch_argv,
    launch_argv_plan,
    launch_block_reason,
    parse_resume,
    prepare_hc_run_argv,
    resume_row_as_agent,
    resume_wrapper_argv,
    row_specificity,
    select_live_terminal,
    terminal_argv,
    terminal_cwd,
)
from upgrade_layout_doc import (
    KIND_GATE,
    DocRpc,
    DocRpcError,
    LayoutDoc,
    hc_connect_rpc,
    read_doc,
    remap_and_write,
    written_doc,
)

RECORDED_AGENTS = ("claude", "grok")


def load_preassigned_rows() -> list[dict[str, Any]]:
    path = os.environ.get("HC_RESUME_ALL_ROWS_FILE")
    if path:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    return json.loads(os.environ.get("HC_RESUME_ALL_ROWS", "[]"))


def order_rows(rows: list[dict[str, Any]], git_map: dict[str, str]) -> list[dict[str, Any]]:
    parsed = [parse_record_row(r) for r in rows]
    if not git_map:
        shells = [r for r, p in zip(rows, parsed) if p[RECORD_AGENT] == RECORD_SHELL]
        others = [r for r, p in zip(rows, parsed) if p[RECORD_AGENT] != RECORD_SHELL]
        return shells + others

    def is_repo_main_shell(p: dict[str, Any]) -> bool:
        if p[RECORD_AGENT] != RECORD_SHELL:
            return False
        cwd = p[RECORD_CWD]
        main = git_map.get(cwd)
        return bool(main and cwd == main)

    repo_shells = [r for r, p in zip(rows, parsed) if is_repo_main_shell(p)]
    other_shells = [
        r for r, p in zip(rows, parsed)
        if p[RECORD_AGENT] == RECORD_SHELL and r not in repo_shells
    ]
    agents = [r for r, p in zip(rows, parsed) if p[RECORD_AGENT] != RECORD_SHELL]
    return repo_shells + agents + other_shells


def git_map_for_rows(rows: list[dict[str, Any]]) -> dict[str, str]:
    """{cwd: repo main checkout} for each unique row cwd that is inside git."""
    out: dict[str, str] = {}
    for row in rows:
        cwd = row.get(RECORD_CWD) or ""
        if not cwd or cwd in out:
            continue
        gitd = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
        )
        if gitd.returncode != 0:
            continue
        main = gitd.stdout.strip()
        if main.endswith("/.git"):
            main = main[:-5]
        out[cwd] = main
    return out


def foreground_agent(term: dict[str, Any]) -> dict[str, Any] | None:
    """Resumable agent in the foreground, else launch argv when foreground is not sampled yet.

    A resume wrapper terminal is its inner agent; the record keeps the raw
    wrapper argv so a relaunch uses that wrapper again.
    """
    fg = term.get("foreground")
    if isinstance(fg, dict):
        argv = list(fg.get("argv") or [])
        cwd = fg.get("cwd") or term.get("cwd") or ""
        if resume_wrapper_argv(argv) is None and is_shell_name(fg.get("name")):
            return None
    else:
        argv = terminal_argv(term)
        cwd = terminal_cwd(term)
    is_wrapper = resume_wrapper_argv(argv) is not None
    agent = effective_agent_name(argv)
    if not is_wrapper and agent not in RECORDED_AGENTS:
        return None
    session = parse_resume(argv)
    if not session:
        return None
    return {
        RECORD_AGENT: agent,
        RECORD_SESSION_ID: session,
        RECORD_CWD: cwd,
        RECORD_ARGV: argv,
    }


def foreground_matches_row(term: dict[str, Any], row: dict[str, Any]) -> bool:
    record = parse_record_row(row)
    row_agent = record[RECORD_AGENT]
    row_argv = record[RECORD_ARGV]
    row_session = record[RECORD_SESSION_ID]
    if row_agent == RECORD_SHELL:
        inner = resume_wrapper_argv(row_argv)
        if inner is None:
            return False
        row_agent = basename_cmd(inner)
        row_session = row_session or parse_resume(inner)
    fg = term.get("foreground")
    if isinstance(fg, dict):
        argv = list(fg.get("argv") or [])
    else:
        argv = terminal_argv(term)
    argv = effective_argv(argv)
    if basename_cmd(argv) != row_agent:
        return False
    return (parse_resume(argv) or "") == (row_session or "")


def _shell_live_match(
    want_cwd: str,
    want_argv: list[str],
    want_labels: dict[str, str],
    t: dict[str, Any],
    argv: list[str],
    cwd: str,
) -> bool:
    name = (t.get("foreground") or {}).get("name") or basename_cmd(argv)
    if not is_shell_name(name):
        return False
    if want_argv and argv != want_argv:
        return False
    if not labels_match(want_labels, labels_from_terminal(t)):
        return False
    return True


def match_live_address(row: dict[str, Any], live_gets: dict[str, dict[str, Any]]) -> str | None:
    record = parse_record_row(row)
    want_labels = record[RECORD_LABELS]
    want_cwd = record[RECORD_CWD]
    want_argv = record[RECORD_ARGV]
    normalized = resume_row_as_agent(record)
    want_session = normalized.get(RECORD_SESSION_ID)
    want_agent = normalized.get(RECORD_AGENT)

    if want_agent == RECORD_SHELL:
        for addr, t in live_gets.items():
            argv = terminal_argv(t)
            cwd = terminal_cwd(t)
            if cwd != want_cwd:
                continue
            if _shell_live_match(want_cwd, want_argv, want_labels, t, argv, cwd):
                return addr
        return None

    try:
        launched = launch_argv(normalized)
    except LaunchArgvError:
        launched = None
    return select_live_terminal(
        live_gets,
        matches=lambda argv, t: (
            terminal_cwd(t) == want_cwd
            and effective_agent_name(argv) == want_agent
            # A session id identifies the row without labels, as in revive_match.
            and (bool(want_session) or labels_match(want_labels, labels_from_terminal(t)))
        ),
        resume_id=want_session,
        exact_argv=want_argv,
        launched_argv=launched,
    )


def plan_rows(rows: list[dict[str, Any]], live_gets: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    """One action per row, in row order.

    live: the row's own terminal is live. rebind: its terminal is gone and a
    live terminal no other row holds runs the same thing; the row takes that
    address. drop: only a terminal another row holds runs it. launch: nothing
    live runs it. A live terminal backs at most one row, so no row is launched
    beside the terminal that already brought it back. Rows with a resume id,
    more Herdr labels, or an unchanged launch argv claim before looser rows,
    via the shared row_specificity helper.
    """
    parsed = [parse_record_row(r) for r in rows]
    claimed = {
        record[RECORD_ADDRESS] for record in parsed if record[RECORD_ADDRESS] in live_gets
    }
    actions: dict[int, dict[str, Any]] = {}
    pending: list[int] = []
    for i, record in enumerate(parsed):
        if record[RECORD_ADDRESS] in live_gets:
            actions[i] = {"action": "live", "row": rows[i]}
        else:
            pending.append(i)
    pending.sort(
        key=lambda i: row_specificity(resume_row_as_agent(parsed[i])),
        reverse=True,
    )
    for i in pending:
        row = rows[i]
        free = {a: t for a, t in live_gets.items() if a not in claimed}
        found = match_live_address(parsed[i], free)
        if found:
            claimed.add(found)
            actions[i] = {"action": "rebind", "row": row, "to": found}
        elif match_live_address(parsed[i], live_gets):
            actions[i] = {"action": "drop", "row": row}
        else:
            actions[i] = {"action": "launch", "row": row}
    return [actions[i] for i in range(len(rows))]


def preassign_row_labels(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Fill missing herdr.space/herdr.tab on every row, so the rows one tick
    launches share one space per cwd. Used for launches only."""
    parsed = [parse_record_row(r) for r in rows]
    agents = [resume_row_as_agent(p) for p in parsed]
    for ag in agents:
        assign_herdr_labels(agents, ag)
    for i, r in enumerate(rows):
        r[RECORD_LABELS] = dict(agents[i].get(RECORD_LABELS) or {})
    return rows


def _hc_resume_record_lib() -> str | None:
    """hc-resume-record.sh path: env, repo docker/, then image default."""
    candidates = [
        os.environ.get("HC_RESUME_WATCHER_LIB"),
        str(Path(__file__).resolve().parents[2] / "docker" / "hc-resume-record.sh"),
        "/usr/local/lib/dev-server/hc-resume-record.sh",
    ]
    for path in candidates:
        if path and Path(path).is_file():
            return path
    return None


def hc_client_allowed() -> bool:
    """Same gates as hc_resume_hc before hc ls/get/send/attach (ADR-0019)."""
    record_lib = _hc_resume_record_lib()
    if record_lib:
        r = subprocess.run(
            ["bash", "-c", f'. "{record_lib}"; hc_resume_hc_client_allowed'],
            env=os.environ,
            capture_output=True,
        )
        return r.returncode == 0
    flag = os.environ.get("HC_RESUME_CORE_RUNNING", "")
    if flag in ("0", "no", "false"):
        return False
    lock_lib = os.environ.get("HC_RESUME_REFRESH_LOCK_LIB")
    if lock_lib and Path(lock_lib).is_file():
        r = subprocess.run(
            ["bash", "-c", f'. "{lock_lib}"; hc_refresh_lock_active'],
            env=os.environ,
            capture_output=True,
        )
        if r.returncode == 0:
            return False
    return True


def gated_connect_rpc() -> DocRpc:
    """JSON-RPC over `hc connect`, behind the same gates as every other hc call:
    hc connect starts a core when none runs (ADR-0019)."""
    inner = hc_connect_rpc([os.environ.get("HC_RESUME_HC", "hc"), "connect"])

    def call(method: str, params: dict) -> dict:
        if not hc_client_allowed():
            raise DocRpcError(method, KIND_GATE, "hc core not running or refresh lock held")
        return inner(method, params)

    return call


class TickChange(TypedDict):
    """What one watcher tick did to terminal addresses, built by hc_resume_watcher_tick.

    live_before: the terminals live before the tick. moves: row address ->
    address, from the tick's rebinds and launches. unresolved: the addresses of
    rows the tick left in flight or launched with no address back.
    """

    live_before: list[str]
    moves: dict[str, str]
    unresolved: list[str]


def rewrite_layout_after_tick(layout: LayoutDoc, change: TickChange, rpc: DocRpc) -> str | None:
    """Puts every pane of the document read before the tick's relaunches on its
    terminal's live address. A terminal live before the tick
    keeps its address. The panes of an unresolved row keep its address unless
    the tick handed it to another terminal or it is live as another, then they
    go. Returns the line to log, or None when the document did not change."""
    addr_map = {a: a for a in change["live_before"]}
    taken = set(change["live_before"]) | set(change["moves"].values())
    addr_map.update({a: a for a in change["unresolved"] if a not in taken})
    addr_map.update(change["moves"])
    done = remap_and_write(rpc, layout["value"], addr_map)
    return done.written or done.failed


def print_job_block_reason(row: dict[str, Any]) -> str | None:
    """Print-job rows keep their argv for matching and record but never relaunch."""
    record = parse_record_row(row)
    if is_print_job(effective_argv(record[RECORD_ARGV])):
        return "print job (not relaunched)"
    return None


def hc_run_parts(row: dict[str, Any], *, outlive: bool, all_rows: list[dict[str, Any]]) -> dict[str, Any]:
    """The hc argv (without the leading hc) and labels that launch row.

    The labels are the ones preassigned to the row with the same address, so
    two rows that run the same thing in one cwd keep their own tabs. A row
    that must not launch raises LaunchArgvError with its reason.
    """
    reason = print_job_block_reason(row) or launch_block_reason(row, all_rows)
    if reason is not None:
        raise LaunchArgvError(reason)
    parsed_rows = [parse_record_row(r) for r in all_rows]
    record = parse_record_row(row)
    agents = [resume_row_as_agent(r) for r in parsed_rows]
    for ag in agents:
        assign_herdr_labels(agents, ag)
    agent = resume_row_as_agent(record)
    for r, ag in zip(parsed_rows, agents):
        if r[RECORD_ADDRESS] == record[RECORD_ADDRESS]:
            agent[RECORD_LABELS] = dict(ag.get(RECORD_LABELS) or {})
            break
    parts = prepare_hc_run_argv(agents, agent, outlive=outlive)
    return {"argv": parts[1:], "labels": agent[RECORD_LABELS]}


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "order-rows":
        rows = json.load(sys.stdin)
        git_map = json.loads(os.environ.get("HC_RESUME_GIT_MAP", "{}"))
        print(json.dumps(order_rows(rows, git_map)))
    elif cmd == "git-map":
        print(json.dumps(git_map_for_rows(json.load(sys.stdin))))
    elif cmd == "plan":
        rows = json.load(sys.stdin)
        with open(os.environ["HC_RESUME_LIVE_GETS_FILE"], encoding="utf-8") as f:
            live = json.load(f)
        for item in plan_rows(rows, live):
            print(json.dumps(item))
    elif cmd == "live-gets":
        if not hc_client_allowed():
            print("{}")
            return
        hc = os.environ.get("HC_RESUME_HC", "hc")
        gets: dict[str, Any] = {}
        for item in json.load(sys.stdin).get("terminals") or []:
            addr = item.get("address") if isinstance(item, dict) else item
            if not addr:
                continue
            try:
                raw = subprocess.check_output([hc, "get", addr, "--json"], stderr=subprocess.DEVNULL)
                gets[addr] = json.loads(raw)
            except (subprocess.CalledProcessError, json.JSONDecodeError):
                gets[addr] = {}
        print(json.dumps(gets))
    elif cmd == "read-layout":
        # read-layout <out>: the document to <out>; rc 1 and no file when there is none.
        try:
            doc = written_doc(read_doc(gated_connect_rpc()))
        except DocRpcError as e:
            print(f"hc-resume-watcher: herdr layout not read: {e}", file=sys.stderr)
            sys.exit(1)
        if doc is None:
            sys.exit(1)
        with open(sys.argv[2], "w", encoding="utf-8") as f:
            json.dump(doc, f)
    elif cmd == "write-layout":
        # write-layout <layout-file>: stdin the tick's TickChange as JSON.
        with open(sys.argv[2], encoding="utf-8") as f:
            layout = json.load(f)
        line = rewrite_layout_after_tick(layout, json.load(sys.stdin), gated_connect_rpc())
        if line:
            print(line)
    elif cmd == "is-shell":
        sys.exit(0 if is_shell_name(sys.argv[2] if len(sys.argv) > 2 else "") else 1)
    elif cmd == "foreground-agent":
        found = foreground_agent(json.loads(sys.stdin.read()))
        if not found:
            sys.exit(1)
        argv_json = json.dumps(found[RECORD_ARGV], separators=(",", ":"))
        print("\t".join([
            found[RECORD_AGENT], found[RECORD_SESSION_ID], found[RECORD_CWD], argv_json
        ]))
    elif cmd == "foreground-matches-row":
        term = json.loads(sys.stdin.read())
        row = json.loads(sys.argv[2])
        sys.exit(0 if foreground_matches_row(term, row) else 1)
    elif cmd == "preassign-labels":
        print(json.dumps(preassign_row_labels(json.load(sys.stdin))))
    elif cmd == "hc-run-parts":
        rows = load_preassigned_rows()
        row = json.loads(sys.stdin.read() if len(sys.argv) > 2 and sys.argv[2] == "-" else sys.argv[2])
        outlive = os.environ.get("HC_RESUME_OUTLIVE") == "1"
        try:
            out = hc_run_parts(row, outlive=outlive, all_rows=rows)
        except LaunchArgvError as e:
            print(str(e), file=sys.stderr)
            sys.exit(1)
        print(json.dumps(out))
    elif cmd == "typed-command":
        row = parse_record_row(json.loads(sys.stdin.read()))
        rows = [parse_record_row(r) for r in load_preassigned_rows()]
        reason = print_job_block_reason(row) or launch_block_reason(row, rows)
        if reason is not None:
            print(reason, file=sys.stderr)
            sys.exit(1)
        print(shlex.join(launch_argv_plan(row).argv))
    else:
        print("usage: hc_resume_watcher.py order-rows|git-map|plan|live-gets|preassign-labels|hc-run-parts|typed-command|read-layout|write-layout|is-shell|foreground-agent|foreground-matches-row", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()