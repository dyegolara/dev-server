#!/usr/bin/env python3
"""Build the upgrade snapshot and serve its view, validation and deploy commands.

Snapshot build: `build` writes agents.json from hc live gets, Kepler sessions,
`docker top` process ancestry and ownership, merging sources into the contract
row schema and counting live agents and shells. Live-read helpers (`ls-addresses`,
`gets-map`, `live-refresh-plan`, `live-refresh-merge`), process ancestry
(`top-pids`) and the Herdr layout document
(`layout-doc`) are shared from here.

Views: `line` prints the snapshot summary, `txt` writes agents.txt, `kepler-csv`
emits Kepler sessions that hc does not win, `snapshot-cwds` lists snapshot cwds,
`argv-tmp` lists /tmp paths in argv, `snapshot-stamp` reads or defaults the
snapshot stamp, and `cwd-main-map` maps cwd/main argument pairs.

Validation and issues: `validate-hc-get`, `validate-kepler`,
`validate-snapshot` and `validate-issues` check JSON payload shapes,
`snapshot-matches-container` checks the snapshot belongs to the container,
`cwd-ok-json` converts cwd availability lines, and `issues`/`copy-issue-rows`
report unrevivable rows and emit rows to copy into the preupgrade handoff.

Deploy report: `deploy-report` counts labeled hc terminals, live agents, bare
agents, Kepler sessions and chain stages; `deploy-report-needs-guard` reports
whether the deploy must refuse recreate without a fresh snapshot, and
`deploy-report-block` prints its block text.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from typing import Any, NoReturn

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_contract import (  # noqa: E402
    COUNT_SHELLS,
    DOC_CONTAINER,
    DOC_COUNTS,
    DOC_LIVE_AGENTS,
    DOC_STAMP,
    LIVE_READ_LENIENT,
    REPORT_BARE_AGENTS,
    REPORT_CHAIN_STAGES,
    REPORT_KEPLER_LIVE,
    REPORT_LABELED,
    REPORT_LIVE_AGENTS,
    REPORT_TERMINALS,
    ROW_ADDRESS,
    ROW_ARGV,
    ROW_CHAIN_LAUNCH_CHILD,
    ROW_CHAIN_STAGE,
    ROW_CWD,
    ROW_KEPLER_ID,
    ROW_LABELS,
    ROW_MERGE_FIELDS,
    ROW_MODE,
    ROW_NAME,
    ROW_PID,
    ROW_RESUME_ID,
    ROW_SOURCE,
    ROW_SOURCES,
    SOURCE_HC,
    SOURCE_HC_SHELL,
    SOURCE_KEPLER,
    SOURCE_OTHER,
    LiveReadModeError,
    RowBase,
    hc_row,
    hc_source,
    kepler_row,
    other_row,
    parse_live_read_mode,
    row_is_hc,
    row_is_other,
    snapshot_agents,
    snapshot_document,
    validate_snapshot_document,
    validate_snapshot_row,
)
from upgrade_hc_shared import (  # noqa: E402
    AGENTS,
    LaunchArgvError,
    basename_cmd,
    classify_argv,
    continue_conflict_reason,
    effective_agent_name,
    is_babysit_pr_terminal,
    is_chain_launch_argv,
    is_chain_stage_entry,
    labels_from_terminal,
    launch_argv_plan,
    parse_resume,
    prepare_hc_run_argv,
    resume_wrapper_argv,
    status_state,
    terminal_argv,
    terminal_cwd,
)
from upgrade_layout_doc import KIND_CONNECT, DocRpcError, hc_connect_rpc, read_doc  # noqa: E402


def merge(entries: dict[Any, dict[str, Any]], e: dict[str, Any], key_override: Any = None) -> None:
    pid = e.get(ROW_PID)
    key: Any
    if key_override is not None:
        key = key_override
    elif pid is not None:
        key = (ROW_PID, pid)
    else:
        key = ("nopid", e.get(ROW_SOURCE), e.get(ROW_ADDRESS), e.get(ROW_KEPLER_ID))
    if key in entries:
        prev = entries[key]
        for field in ROW_MERGE_FIELDS:
            # An unnamed hc terminal stays unnamed; a program name is not its name.
            if field == ROW_NAME and row_is_hc(prev):
                continue
            if not prev.get(field) and e.get(field):
                prev[field] = e[field]
        prev.setdefault(ROW_SOURCES, [prev.get(ROW_SOURCE)])
        if e.get(ROW_SOURCE) not in prev[ROW_SOURCES]:
            prev[ROW_SOURCES].append(e.get(ROW_SOURCE))
        return
    e[ROW_SOURCES] = [e.get(ROW_SOURCE)]
    entries[key] = e


def load_docker_top_text() -> str:
    """`docker top -eo pid,ppid,args` body from UPGRADE_DOCKER_TOP_FILE or UPGRADE_DOCKER_TOP."""
    path = os.environ.get("UPGRADE_DOCKER_TOP_FILE")
    if path:
        with open(path, encoding="utf-8") as f:
            return f.read()
    return os.environ.get("UPGRADE_DOCKER_TOP", "")


def _top_pid_map() -> dict[int, int]:
    """Host pid -> container pid pairs saved while the snapshot container ran."""
    paths: list[str] = []
    explicit = os.environ.get("UPGRADE_DOCKER_PIDS_FILE")
    if explicit:
        paths.append(explicit)
    top = os.environ.get("UPGRADE_DOCKER_TOP_FILE")
    if top:
        sibling = str(Path(top).with_name("docker-pids"))
        if sibling not in paths:
            paths.append(sibling)
    out: dict[int, int] = {}
    for path in paths:
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    parts = line.split()
                    if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                        out.setdefault(int(parts[0]), int(parts[1]))
        except OSError:
            continue
    return out


def _container_pid(host_pid: int, pid_map: dict[int, int] | None = None) -> int:
    if pid_map and host_pid in pid_map:
        return pid_map[host_pid]
    raw = os.environ.get(f"UPGRADE_CONTAINER_PID_{host_pid}")
    try:
        return int(raw) if raw else host_pid
    except ValueError:
        return host_pid


def docker_top_processes() -> list[dict[str, Any]]:
    """Every process in `docker top -eo pid,ppid,args` (old `pid,args` bodies too).

    `host_pid` is the host pid for /proc reads and `pid` is the container pid
    from the snapshot's saved pid map, else UPGRADE_CONTAINER_PID_<host pid>:
    the namespace hc and kepler-server report in.
    """
    lines = [ln for ln in load_docker_top_text().splitlines() if ln.strip()]
    pid_map = _top_pid_map()
    procs: list[dict[str, Any]] = []
    for ln in lines[1:]:
        text = ln.strip()
        fields = text.split(None, 2)
        if len(fields) < 2 or not fields[0].isdigit():
            continue
        host_pid = int(fields[0])
        if len(fields) == 3 and fields[1].isdigit():
            host_ppid: int | None = int(fields[1])
            args = fields[2]
        else:
            host_ppid = None
            args = text.split(None, 1)[1]
        procs.append(
            {
                "pid": _container_pid(host_pid, pid_map),
                "host_pid": host_pid,
                "host_ppid": host_ppid,
                "args": args,
                "argv": args.split(),
            }
        )
    return procs


class ProcessTree:
    """Parent links from `docker top`, keyed by host pid and container pid.

    A parent that is not in the `docker top` output is unknown: walks stop
    there, so an agent with an incomplete chain stays an `other` row.
    """

    def __init__(self, processes: list[dict[str, Any]]):
        self.by_host = {p["host_pid"]: p for p in processes}
        self.host_by_container: dict[int, int] = {}
        self.by_container_pid: dict[int, list[dict[str, Any]]] = {}
        self.children: dict[int, list[int]] = {}
        for p in processes:
            self.host_by_container.setdefault(p["pid"], p["host_pid"])
            self.by_container_pid.setdefault(p["pid"], []).append(p)
            ppid = p.get("host_ppid")
            if ppid is not None:
                self.children.setdefault(ppid, []).append(p["host_pid"])

    def container_processes(self, container_pid: int) -> list[dict[str, Any]]:
        """Every `docker top` process carrying that container pid."""
        return self.by_container_pid.get(container_pid, [])

    def ancestors_host(self, host_pid: int) -> list[int]:
        """Host pids from the process itself up the known parent chain."""
        out: list[int] = []
        seen: set[int] = set()
        current: int | None = host_pid
        while current is not None and current in self.by_host and current not in seen:
            seen.add(current)
            out.append(current)
            current = self.by_host[current].get("host_ppid")
        return out

    def descendants_host(self, host_pid: int) -> list[int]:
        """Known host pids below the process, including the process itself."""
        out: list[int] = []
        seen: set[int] = set()
        stack = [host_pid]
        while stack:
            current = stack.pop()
            if current in seen:
                continue
            seen.add(current)
            if current in self.by_host:
                out.append(current)
            for child in self.children.get(current, []):
                if child not in seen:
                    stack.append(child)
        return out

    def neighborhood_host(self, host_pid: int) -> set[int]:
        return set(self.ancestors_host(host_pid)) | set(self.descendants_host(host_pid))

    def neighborhood_pids(self, host_pid: int) -> set[int]:
        return {
            self.by_host[host]["pid"]
            for host in self.neighborhood_host(host_pid)
            if host in self.by_host
        }

    def container_ancestors(
        self, *, host_pid: int | None = None, container_pid: int | None = None
    ) -> list[int]:
        """Container pids from the process itself up the known parent chain."""
        if host_pid is None and container_pid is not None:
            host_pid = self.host_by_container.get(container_pid)
            if host_pid is None:
                return [container_pid]
        if host_pid is None or host_pid not in self.by_host:
            return [container_pid] if container_pid is not None else []
        return [self.by_host[host]["pid"] for host in self.ancestors_host(host_pid)]


def _stage_child_entry(entry: dict[str, Any]) -> bool:
    argv = list(entry.get(ROW_ARGV) or [])
    return (
        is_chain_launch_argv(argv)
        or row_is_other(entry)
        or effective_agent_name(argv) in AGENTS
    )


def _stage_descendant_rows(
    entry: dict[str, Any], agents: list[dict[str, Any]], tree: ProcessTree
) -> list[dict[str, Any]]:
    try:
        pid = int(entry.get(ROW_PID))
    except (TypeError, ValueError):
        return []
    rows: list[dict[str, Any]] = []
    for row in agents:
        if row is entry:
            continue
        try:
            row_pid = int(row.get(ROW_PID))
        except (TypeError, ValueError):
            continue
        if row_pid == pid or not _stage_child_entry(row):
            continue
        if pid in tree.container_ancestors(container_pid=row_pid)[1:]:
            rows.append(row)
    return rows


def _stage_tree(tree: ProcessTree | None = None) -> ProcessTree | None:
    if tree is not None:
        return tree
    try:
        procs = docker_top_processes()
    except Exception:  # noqa: BLE001 - no top means no ancestry
        return None
    return ProcessTree(procs) if procs else None


def snapshot_chain_stage(
    entry: dict[str, Any], agents: list[dict[str, Any]], tree: ProcessTree | None = None
) -> bool:
    """A launch.sh entry or a babysit-pr terminal with an agent/launch.sh row under its shell."""
    if is_chain_stage_entry(entry):
        return True
    if not row_is_hc(entry) or not is_babysit_pr_terminal(entry):
        return False
    tree = _stage_tree(tree)
    return bool(tree is not None and _stage_descendant_rows(entry, agents, tree))


def has_launch_stage_child(
    entry: dict[str, Any], agents: list[dict[str, Any]], tree: ProcessTree | None = None
) -> bool:
    if entry.get(ROW_CHAIN_LAUNCH_CHILD) is True:
        return True
    if not row_is_hc(entry) or not is_babysit_pr_terminal(entry):
        return False
    tree = _stage_tree(tree)
    if tree is None:
        return False
    return any(
        is_chain_launch_argv(list(row.get(ROW_ARGV) or []))
        for row in _stage_descendant_rows(entry, agents, tree)
    )


def docker_top_agents(processes: list[dict[str, Any]] | None = None) -> list[dict[str, Any]]:
    """The one `docker top` walk: agent processes from UPGRADE_DOCKER_TOP.

    Skips the header, PID 1, kepler-server and its /index.js, non-agents,
    shells that only name an agent in their argv, and resume wrapper shells
    (their inner agent is the agent process).
    """
    found: list[dict[str, Any]] = []
    for proc in processes if processes is not None else docker_top_processes():
        host_pid = proc["host_pid"]
        args = proc["args"]
        argv = proc["argv"]
        if host_pid <= 1 or "kepler-server" in args or "/index.js" in args:
            continue
        if resume_wrapper_argv(argv) is not None:
            continue
        base = basename_cmd(argv)
        if base not in AGENTS and not any(a in AGENTS for a in argv):
            continue
        mode, resume = classify_argv(argv, base)
        if mode == "shell":
            continue
        found.append(
            {
                "pid": proc["pid"],
                "host_pid": host_pid,
                "argv": argv,
                "name": base,
                "mode": mode,
                "resume_id": resume,
            }
        )
    return found


def _topmost_agent_below(
    tree: ProcessTree, agent_procs: list[dict[str, Any]], session_pid: int
) -> dict[str, Any] | None:
    """Unique agent process closest below session_pid; ambiguous ties absorb none."""
    candidates: list[tuple[int, dict[str, Any]]] = []
    for proc in agent_procs:
        chain = tree.container_ancestors(host_pid=proc["host_pid"])
        if session_pid not in chain[1:]:
            continue
        candidates.append((chain.index(session_pid), proc))
    if not candidates:
        return None
    min_depth = min(depth for depth, _ in candidates)
    top = [proc for depth, proc in candidates if depth == min_depth]
    return top[0] if len(top) == 1 else None


def _is_hc_agent_row(entry: dict[str, Any]) -> bool:
    return entry.get(ROW_SOURCE) == SOURCE_HC and entry.get(ROW_MODE) in ("tui", "print")


def hc_agent_ownership(
    entries: list[dict[str, Any]], tree: ProcessTree, agent_procs: list[dict[str, Any]]
) -> tuple[dict[int, dict[str, Any]], set[int]]:
    """Hc agent rows own their process and, for a wrapper, its matching top agent."""
    owned: dict[int, dict[str, Any]] = {}
    absorbed: set[int] = set()
    for entry in entries:
        if not _is_hc_agent_row(entry):
            continue
        pid = _pid_int(entry.get(ROW_PID))
        if pid is not None:
            owned.setdefault(pid, entry)
        inner = resume_wrapper_argv(list(entry.get(ROW_ARGV) or []))
        if inner is None or pid is None:
            continue
        proc = _topmost_agent_below(tree, agent_procs, pid)
        if proc is None:
            continue
        if (
            effective_agent_name(proc["argv"]) != basename_cmd(inner)
            or parse_resume(proc["argv"]) != parse_resume(inner)
        ):
            continue
        absorbed.add(proc["pid"])
        owned.setdefault(proc["pid"], entry)
    return owned, absorbed


def _kepler_session_agent(
    tree: ProcessTree, agent_procs: list[dict[str, Any]], session_pid: int
) -> dict[str, Any] | None:
    """The session process if it is an agent, else the topmost agent below it."""
    for proc in agent_procs:
        if proc["pid"] == session_pid:
            return proc
    return _topmost_agent_below(tree, agent_procs, session_pid)


def kepler_session_ownership(
    kepler: list[dict[str, Any]],
    hc_owned: dict[int, dict[str, Any]],
    tree: ProcessTree,
    agent_procs: list[dict[str, Any]],
) -> list[tuple[dict[str, Any], int, dict[str, Any] | None, dict[str, Any] | None]]:
    """(session, pid, hc owner, absorbed agent) for each Kepler session with a process."""
    rows: list[tuple[dict[str, Any], int, dict[str, Any] | None, dict[str, Any] | None]] = []
    for s in kepler:
        pid = _pid_int((s.get("process") or {}).get("pid"))
        if pid is None:
            continue
        owner = hc_owned.get(pid)
        agent = None if owner is not None else _kepler_session_agent(tree, agent_procs, pid)
        rows.append((s, pid, owner, agent))
    return rows


class SnapshotError(Exception):
    """The snapshot inputs cannot be read; the upgrade must stop before the deploy."""


def load_kepler_sessions() -> list[dict[str, Any]]:
    """Kepler GET /agent/sessions rows.

    Read from the file at UPGRADE_KEPLER_FILE (the body can exceed the
    per-variable environment limit). No file or an empty body means no
    kepler-server; anything else must be a JSON list of objects.
    """
    path = os.environ.get("UPGRADE_KEPLER_FILE")
    raw = ""
    if path:
        with open(path, encoding="utf-8") as f:
            raw = f.read()
    if not raw.strip():
        return []
    try:
        rows = json.loads(raw)
    except json.JSONDecodeError as e:
        raise SnapshotError(f"kepler-server /agent/sessions body is not JSON: {e}") from None
    if not isinstance(rows, list) or not all(isinstance(r, dict) for r in rows):
        raise SnapshotError(
            f"kepler-server /agent/sessions body is not a list of sessions: {raw.strip()[:120]}"
        )
    return rows


class LiveListError(Exception):
    """hc ls or hc get printed something that is not a terminal list or a terminal."""


def ls_addresses(raw: str, mode: str = LIVE_READ_LENIENT) -> list[str]:
    """Terminal addresses from an hc ls --json body; an unparsable body is no terminals unless strict."""
    read = parse_live_read_mode(mode)
    try:
        d = json.loads(raw)
    except json.JSONDecodeError:
        d = None
    terms = d.get("terminals") if isinstance(d, dict) else d
    if not isinstance(terms, list):
        if read.strict:
            raise LiveListError("hc ls printed unparsable output")
        return []
    out = []
    for x in terms:
        a = x.get("address") if isinstance(x, dict) else x
        if a:
            out.append(str(a))
    return out


def gets_map(dirpath: str, mode: str = LIVE_READ_LENIENT) -> dict[str, dict[str, Any]]:
    """{address: hc get body} from upgrade_write_live_gets' dir: ls, then 1, 2, ... per address.

    An address without a body file ended before its hc get and is left out.
    With strict-skip-ended, so is an address whose body has state "finished";
    a body without state is live.
    """
    read = parse_live_read_mode(mode)
    d = Path(dirpath)
    gets: dict[str, dict[str, Any]] = {}
    for i, addr in enumerate(ls_addresses((d / "ls").read_text(encoding="utf-8"), read.name), start=1):
        body = d / str(i)
        if not body.exists():
            continue
        raw = body.read_text(encoding="utf-8")
        try:
            t = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError:
            t = None
        if not isinstance(t, dict):
            if read.strict:
                raise LiveListError(f"hc get {addr} printed unparsable output")
            t = {}
        if read.skip_finished and t.get("state") == "finished":
            continue
        gets[addr] = t
    return gets


def load_live_gets(var: str) -> dict[str, dict[str, Any]]:
    """The {address: hc get body} map in the file the environment variable var names."""
    path = os.environ.get(var)
    if not path:
        return {}
    with open(path, encoding="utf-8") as f:
        raw = f.read()
    return json.loads(raw) if raw.strip() else {}


def ls_entries(raw: str) -> list[dict[str, str]]:
    """Terminal entries from an hc ls --json body; unparsable is a live-list error."""
    try:
        d = json.loads(raw)
    except json.JSONDecodeError:
        raise LiveListError("hc ls printed unparsable output") from None
    terms = d.get("terminals") if isinstance(d, dict) else d
    if not isinstance(terms, list):
        raise LiveListError("hc ls printed unparsable output")
    out: list[dict[str, str]] = []
    for x in terms:
        if isinstance(x, dict):
            a = x.get("address")
            if a:
                out.append({"address": str(a), "name": str(x.get("name") or "")})
        elif x:
            out.append({"address": str(x), "name": ""})
    return out


def _load_old_live(path: str) -> dict[str, dict[str, Any]]:
    try:
        with open(path, encoding="utf-8") as f:
            raw = f.read()
    except OSError:
        return {}
    if not raw.strip():
        return {}
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return {}
    return data if isinstance(data, dict) else {}


def live_refresh_plan(
    old_path: str, ls_path: str, need_path: str, wanted_name: str = ""
) -> None:
    """Write "index<TAB>address" lines for addresses needing an hc get.

    An address is fetched only when it is new since the last read or holds the
    wanted name.
    """
    old = _load_old_live(old_path)
    entries = ls_entries(Path(ls_path).read_text(encoding="utf-8"))
    lines: list[str] = []
    for i, entry in enumerate(entries, start=1):
        addr = entry["address"]
        old_t = old.get(addr)
        old_name = old_t.get("name") if isinstance(old_t, dict) else ""
        if not isinstance(old_name, str):
            old_name = ""
        ls_name = entry.get("name") or ""
        need = addr not in old
        if wanted_name and (ls_name == wanted_name or old_name == wanted_name):
            need = True
        if need:
            lines.append(f"{i}\t{addr}\n")
    Path(need_path).write_text("".join(lines), encoding="utf-8")


def live_refresh_merge(
    old_path: str,
    ls_path: str,
    need_path: str,
    get_dir: str,
    out_path: str,
    mode: str,
) -> None:
    """Merge fetched bodies onto the old live map in hc ls order."""
    read = parse_live_read_mode(mode)
    old = _load_old_live(old_path)
    entries = ls_entries(Path(ls_path).read_text(encoding="utf-8"))
    needed: dict[str, int] = {}
    try:
        need_lines = Path(need_path).read_text(encoding="utf-8").splitlines()
    except OSError:
        need_lines = []
    for line in need_lines:
        if not line.strip():
            continue
        idx, addr = line.split("\t", 1)
        needed[addr] = int(idx)
    strict = read.strict
    skip_finished = read.skip_finished
    gets: dict[str, dict[str, Any]] = {}
    for entry in entries:
        addr = entry["address"]
        if addr in needed:
            body_path = Path(get_dir) / str(needed[addr])
            if not body_path.exists():
                if skip_finished:
                    continue
                if strict:
                    raise LiveListError(f"hc get {addr} failed")
                gets[addr] = {}
                continue
            raw = body_path.read_text(encoding="utf-8")
            try:
                t = json.loads(raw) if raw.strip() else {}
            except json.JSONDecodeError:
                t = None
            if not isinstance(t, dict):
                if strict:
                    raise LiveListError(f"hc get {addr} printed unparsable output")
                t = {}
            if skip_finished and t.get("state") == "finished":
                continue
            gets[addr] = t
        else:
            old_t = old.get(addr)
            if isinstance(old_t, dict):
                gets[addr] = old_t
    Path(out_path).write_text(json.dumps(gets), encoding="utf-8")


def _pid_int(value: Any) -> int | None:
    try:
        return int(value) if value is not None else None
    except (TypeError, ValueError):
        return None


def build_snapshot(container: str, stamp: str) -> dict[str, Any]:
    kepler = load_kepler_sessions()
    entries: dict[Any, dict[str, Any]] = {}
    top_procs = docker_top_processes()
    tree = ProcessTree(top_procs)

    for addr, t in load_live_gets("UPGRADE_HC_GETS_FILE").items():
        fg = t.get("foreground") or {}
        argv = terminal_argv(t)
        program = fg.get("name") or basename_cmd(argv)
        # The terminal's own name (unique among live terminals), never the program.
        name = t.get("name") or None
        cwd = terminal_cwd(t)
        labels = labels_from_terminal(t)
        mode, resume = classify_argv(argv, program)
        pid = fg.get("pid") or t.get("pid")
        status = status_state(t.get("status") or fg.get("status"))
        # Every hc terminal is an hc entry, whatever program it runs.
        merge(
            entries,
            hc_row(
                RowBase(
                    pid=pid,
                    name=name,
                    cwd=cwd,
                    argv=argv,
                    labels=labels,
                    resume_id=resume,
                    mode=mode,
                ),
                address=addr,
                status=status,
                created_ms=t.get("created_ms"),
            ),
        )

    agent_procs = docker_top_agents(top_procs)
    hc_entries = [e for e in entries.values() if row_is_hc(e)]
    hc_owned, absorbed = hc_agent_ownership(hc_entries, tree, agent_procs)

    # A chain stage outside hc is a shell process that cannot be revived; keep
    # it in the snapshot so the unrevivable report names it. An hc terminal
    # with the same pid already represents its own stage.
    for proc in top_procs:
        if proc["host_pid"] <= 1 or not is_chain_launch_argv(proc["argv"]):
            continue
        if any(_pid_int(e.get(ROW_PID)) == proc["pid"] for e in entries.values()):
            continue
        merge(
            entries,
            other_row(
                RowBase(
                    pid=proc["pid"],
                    name=None,
                    cwd=os.environ.get(f"UPGRADE_PROC_CWD_{proc['host_pid']}", ""),
                    argv=proc["argv"],
                    labels={},
                    resume_id=None,
                    mode="shell",
                ),
                host_pid=proc["host_pid"],
            ),
        )

    for s, pid, owner, kepler_agent in kepler_session_ownership(
        kepler, hc_owned, tree, agent_procs
    ):
        proc = s.get("process") or {}
        if owner is not None:
            # hc wins: this is the hc row, with the Kepler id kept for the record.
            if not owner.get(ROW_KEPLER_ID):
                owner[ROW_KEPLER_ID] = s.get("id")
            continue
        if kepler_agent is not None:
            absorbed.add(kepler_agent["pid"])
        argv_s = list(proc.get("argv") or [])
        mode, resume = classify_argv(argv_s, s.get("adapterId"))
        merge(
            entries,
            kepler_row(
                RowBase(
                    pid=pid,
                    name=s.get("adapterId"),
                    cwd=proc.get("cwd") or "",
                    argv=argv_s,
                    labels={},
                    resume_id=resume,
                    mode=mode,
                ),
                kepler_id=s.get("id"),
                kepler_label=s.get("label"),
            ),
            key_override=(SOURCE_KEPLER, s.get("id") or pid),
        )

    for proc in agent_procs:
        pid = proc["pid"]
        if any(e.get(ROW_PID) == pid for e in entries.values()):
            continue
        if pid in absorbed:
            continue
        merge(
            entries,
            other_row(
                RowBase(
                    pid=proc["pid"],
                    name=proc["name"],
                    cwd=os.environ.get(f"UPGRADE_PROC_CWD_{proc['host_pid']}", ""),
                    argv=proc["argv"],
                    labels={},
                    resume_id=proc["resume_id"],
                    mode=proc["mode"],
                ),
                host_pid=proc["host_pid"],
            ),
        )

    agents = list(entries.values())
    for entry in agents:
        if not row_is_hc(entry):
            continue
        if not is_babysit_pr_terminal(entry) or is_chain_launch_argv(list(entry.get(ROW_ARGV) or [])):
            continue
        rows = _stage_descendant_rows(entry, agents, tree)
        if rows:
            entry[ROW_CHAIN_STAGE] = True
            if any(is_chain_launch_argv(list(row.get(ROW_ARGV) or [])) for row in rows):
                entry[ROW_CHAIN_LAUNCH_CHILD] = True
    for entry in agents:
        if not validate_snapshot_row(entry):
            raise SnapshotError(f"snapshot row does not match the contract schema: {entry!r}")
    counts = {SOURCE_KEPLER: 0, SOURCE_HC: 0, SOURCE_OTHER: 0, COUNT_SHELLS: 0}
    for a in agents:
        src = a.get(ROW_SOURCE)
        mode = a.get(ROW_MODE)
        if src == SOURCE_KEPLER:
            counts[SOURCE_KEPLER] += 1
        elif mode == "shell" or src == SOURCE_HC_SHELL:
            counts[COUNT_SHELLS] += 1
        elif src == SOURCE_HC:
            counts[SOURCE_HC] += 1
        else:
            counts[SOURCE_OTHER] += 1

    live_agents = counts[SOURCE_KEPLER] + counts[SOURCE_HC] + counts[SOURCE_OTHER]
    return snapshot_document(container, stamp, counts, live_agents, agents)


def snapshot_line(bk: str, snap: dict[str, Any]) -> str:
    c = snap[DOC_COUNTS]
    la = snap[DOC_LIVE_AGENTS]
    return (
        f"snapshot: {la} live agent(s) ({SOURCE_KEPLER} {c[SOURCE_KEPLER]}, {SOURCE_HC} {c[SOURCE_HC]}, "
        f"{SOURCE_OTHER} {c[SOURCE_OTHER]}) {COUNT_SHELLS} {c[COUNT_SHELLS]} -> {bk}"
    )


def agents_txt(snap: dict[str, Any]) -> str:
    lines: list[str] = []
    for a in snapshot_agents(snap):
        labels = a.get(ROW_LABELS) or {}
        sp = labels.get("herdr.space", "-")
        tab = labels.get("herdr.tab", "-")
        argv = " ".join(a.get(ROW_ARGV) or [])
        lines.append(
            f"{a.get(ROW_ADDRESS, '-')}\t{a.get(ROW_NAME, '-')}\tpid={a.get(ROW_PID)}\t"
            f"mode={a.get(ROW_MODE)}\tresume={a.get(ROW_RESUME_ID) or '-'}\t"
            f"herdr.space={sp}\therdr.tab={tab}\t"
            f"cwd={a.get(ROW_CWD, '')}\targv={argv}\n"
        )
    return "".join(lines)


def write_agents_txt(path: str, snap: dict[str, Any]) -> None:
    text = agents_txt(snap)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def relaunch_cmd(container: str, user: str, a: dict[str, Any], snap_agents: list[dict[str, Any]]) -> str:
    """The docker exec line that relaunches a as the instance's dev user, runnable as printed."""
    agents = list(snap_agents)
    agent = dict(a)
    if not agent.get(ROW_MODE):
        mode, _ = classify_argv(list(agent.get(ROW_ARGV) or []), agent.get(ROW_NAME))
        agent[ROW_MODE] = mode
    base = basename_cmd(list(agent.get(ROW_ARGV) or []))
    if base in AGENTS:
        agent.setdefault("agent", base)
    parts = prepare_hc_run_argv(agents, agent, outlive=True)
    inner = " ".join(shlex.quote(p) for p in parts)
    return f"docker exec -u {shlex.quote(user)} -e HOME=/config {shlex.quote(container)} {inner}"


def unrevivable_issues(
    snap: dict[str, Any],
    container: str,
    user: str,
    stamp: str,
    cwd_ok: dict[str, bool],
    tmp_handoffs: list[str],
    tmp_argv_paths: list[str],
) -> list[dict[str, Any]]:
    issues: list[dict[str, Any]] = []
    agents = snapshot_agents(snap)
    tree = _stage_tree()
    for a in agents:
        cwd = a.get(ROW_CWD) or ""
        argv = list(a.get(ROW_ARGV) or [])
        chain_stage = snapshot_chain_stage(a, agents, tree)
        if cwd and not cwd_ok.get(cwd, True):
            issues.append({"kind": "missing_cwd", "entry": a, "detail": f"cwd missing: {cwd}"})
        if a.get(ROW_MODE) == "print":
            issues.append(
                {
                    "kind": "print_job",
                    "entry": a,
                    "detail": "print job (not auto-restarted)",
                    "relaunch": relaunch_cmd(container, user, a, agents),
                }
            )
        # A title/name-only stage terminal and its launch.sh row are one item:
        # report the launch row that names the stage process.
        covered_by_launch = (
            chain_stage
            and row_is_hc(a)
            and not is_chain_launch_argv(argv)
            and has_launch_stage_child(a, agents, tree)
        )
        if chain_stage and not covered_by_launch:
            issues.append(
                {
                    "kind": "chain_stage",
                    "entry": a,
                    "detail": f"chain stage (not revived): {' '.join(argv)}",
                }
            )
        if row_is_other(a) and not chain_stage:
            argv_s = " ".join(argv)
            issues.append(
                {
                    "kind": "bare_agent",
                    "entry": a,
                    "detail": f"bare agent process (not under hc or kepler-server): {argv_s}",
                }
            )
        if row_is_hc(a) and a.get(ROW_MODE) != "print":
            try:
                launch_argv_plan(a)
            except LaunchArgvError as e:
                issues.append({"kind": "uncertain_prompt", "entry": a, "detail": str(e)})
            else:
                conflict = continue_conflict_reason(a, agents)
                if conflict:
                    issues.append({"kind": "continue_conflict", "entry": a, "detail": conflict})
    for path in tmp_handoffs:
        path = path.strip()
        if path:
            rel = path.removeprefix("/tmp/")
            dest = f"/config/.dev-server/preupgrade-{stamp}/tmp/{rel}"
            issues.append(
                {
                    "kind": "tmp_handoff",
                    "detail": f"/tmp handoff: {path}",
                    "old": path,
                    "new": dest,
                }
            )
    for path in tmp_argv_paths:
        path = path.strip()
        if path:
            rel = path.removeprefix("/tmp/")
            dest = f"/config/.dev-server/preupgrade-{stamp}/tmp/{rel}"
            issues.append(
                {
                    "kind": "tmp_argv",
                    "detail": f"argv references {path}",
                    "old": path,
                    "new": dest,
                }
            )
    return issues


def deploy_hc_report() -> dict[str, Any]:
    try:
        kepler = load_kepler_sessions()
    except SnapshotError:
        kepler = []
    top_procs = docker_top_processes()
    tree = ProcessTree(top_procs)

    agent_procs = docker_top_agents(top_procs)
    terminals: list[dict[str, Any]] = []
    hc_entries: list[dict[str, Any]] = []
    labeled = False
    live_agents = 0
    for addr, t in load_live_gets("UPGRADE_HC_GETS_FILE").items():
        labels = labels_from_terminal(t)
        fg = t.get("foreground") or {}
        argv = terminal_argv(t)
        mode, _ = classify_argv(argv, fg.get("name"))
        base = effective_agent_name(argv)
        if labels.get("herdr.space"):
            labeled = True
        if mode in ("tui", "print") and (base in AGENTS or fg.get("name") in AGENTS):
            live_agents += 1
        pid = _pid_int(fg.get("pid") or t.get("pid"))
        hc_entries.append(
            {
                ROW_PID: pid,
                ROW_ARGV: argv,
                ROW_SOURCE: hc_source(mode),
                ROW_MODE: mode,
            }
        )
        terminals.append(
            {
                ROW_ADDRESS: addr,
                ROW_NAME: t.get("name") or "",
                ROW_LABELS: labels,
                ROW_CWD: terminal_cwd(t),
                ROW_ARGV: argv,
            }
        )

    hc_owned, absorbed = hc_agent_ownership(hc_entries, tree, agent_procs)
    kepler_live = 0
    for s, _pid, owner, kepler_agent in kepler_session_ownership(
        kepler, hc_owned, tree, agent_procs
    ):
        if owner is not None:
            continue
        if s.get("state") == "running":
            kepler_live += 1
        if kepler_agent is not None:
            absorbed.add(kepler_agent["pid"])

    bare_agents = sum(
        1 for proc in agent_procs if proc["pid"] not in hc_owned and proc["pid"] not in absorbed
    )
    chain_stages = sum(
        1
        for proc in top_procs
        if proc["host_pid"] > 1 and is_chain_launch_argv(proc["argv"])
    )

    return {
        REPORT_LABELED: labeled,
        REPORT_LIVE_AGENTS: live_agents,
        REPORT_BARE_AGENTS: bare_agents,
        REPORT_KEPLER_LIVE: kepler_live,
        REPORT_CHAIN_STAGES: chain_stages,
        REPORT_TERMINALS: terminals,
    }


def deploy_report_needs_guard(report: dict[str, Any]) -> bool:
    return bool(
        report.get(REPORT_LABELED)
        or report.get(REPORT_LIVE_AGENTS, 0) > 0
        or report.get(REPORT_BARE_AGENTS, 0) > 0
        or report.get(REPORT_KEPLER_LIVE, 0) > 0
        or report.get(REPORT_CHAIN_STAGES, 0) > 0
    )


def deploy_report_block_lines(report: dict[str, Any]) -> list[str]:
    lines = [
        "deploy: refusing recreate without a fresh upgrade snapshot for this container",
        "deploy: snapshot must include hc terminals with labels and live agent counts",
    ]
    for t in report.get(REPORT_TERMINALS, []):
        lb = t.get(ROW_LABELS) or {}
        lab = ",".join("%s=%s" % (k, v) for k, v in sorted(lb.items()) if v)
        argv = " ".join(t.get(ROW_ARGV) or [])
        addr = t.get(ROW_ADDRESS) or "-"
        name = t.get(ROW_NAME) or "-"
        cwd = t.get(ROW_CWD) or ""
        lines.append(
            "  terminal %s name=%s labels=%s cwd=%s argv=%s" % (addr, name, lab or "-", cwd, argv)
        )
    return lines


def argv_tmp_paths(snap: dict[str, Any]) -> list[str]:
    paths: set[str] = set()
    for a in snapshot_agents(snap):
        for part in a.get(ROW_ARGV) or []:
            for m in re.findall(r"/tmp/[^\s\"']+", str(part)):
                m = m.rstrip(".,;:)]}>`")
                if m:
                    paths.add(m)
    return sorted(paths)


def _fail(command: str, cause: object) -> NoReturn:
    sys.exit(f"upgrade_snapshot.py {command}: {cause}")


def _read_json(command: str, source: str | None = None) -> Any:
    """JSON from a file path, or stdin when source is None or '-'."""
    try:
        raw = sys.stdin.read() if source in (None, "-") else Path(source).read_text(encoding="utf-8")
        return json.loads(raw)
    except (OSError, UnicodeError, json.JSONDecodeError) as e:
        _fail(command, e)


def _snapshot_rows(command: str, source: str | None = None) -> list[dict[str, Any]]:
    """Validated agent rows from a snapshot document (stdin unless source is given)."""
    snap = _read_json(command, source)
    if not validate_snapshot_document(snap):
        _fail(command, "snapshot is not an object with an agents list")
    rows = snapshot_agents(snap)
    if not all(isinstance(row, dict) for row in rows):
        _fail(command, "snapshot agent row is not an object")
    return rows


def _json_object(command: str, value: Any) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(command, "expected a JSON object")
    return value


def _json_object_list(command: str, value: Any, expected: str) -> list[dict[str, Any]]:
    if not isinstance(value, list) or not all(isinstance(item, dict) for item in value):
        _fail(command, expected)
    return value


def _one_arg(command: str, spec: str) -> str:
    if len(sys.argv) != 3:
        sys.exit(f"usage: upgrade_snapshot.py {command} {spec}")
    return sys.argv[2]


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit(
            "usage: upgrade_snapshot.py build|line|txt|issues|argv-tmp|kepler-csv|"
            "validate-hc-get|validate-kepler|validate-snapshot|validate-issues|"
            "snapshot-cwds|cwd-ok-json|copy-issue-rows|cwd-main-map|"
            "snapshot-matches-container|snapshot-stamp|deploy-report-needs-guard|"
            "deploy-report-block <args>"
        )
    cmd = sys.argv[1]
    if cmd == "build":
        container = sys.argv[2]
        stamp = sys.argv[3]
        try:
            snap = build_snapshot(container, stamp)
        except SnapshotError as e:
            sys.exit(str(e))
        print(json.dumps(snap, indent=2, sort_keys=True))
    elif cmd == "line":
        bk = _one_arg(cmd, "<backup-dir>")
        try:
            print(snapshot_line(bk, _read_json(cmd)))
        except (OSError, UnicodeError, ValueError, TypeError, KeyError, AttributeError) as e:
            _fail(cmd, e)
    elif cmd == "txt":
        path = _one_arg(cmd, "<out-file>")
        snap = _read_json(cmd)
        try:
            write_agents_txt(path, snap)
        except (OSError, UnicodeError, ValueError, TypeError, AttributeError) as e:
            _fail(cmd, e)
    elif cmd == "argv-tmp":
        try:
            for p in argv_tmp_paths(_read_json(cmd)):
                print(p)
        except (OSError, UnicodeError, ValueError, TypeError, KeyError, AttributeError) as e:
            _fail(cmd, e)
    elif cmd == "top-pids":
        for proc in docker_top_processes():
            print(proc["host_pid"])
    elif cmd in ("ls-addresses", "gets-map"):
        # A missing mode argument keeps the historical lenient default; an
        # explicit mode is validated by the contract owner.
        mode = sys.argv[3] if len(sys.argv) > 3 else LIVE_READ_LENIENT
        try:
            if cmd == "ls-addresses":
                with open(sys.argv[2], encoding="utf-8") as f:
                    for a in ls_addresses(f.read(), mode):
                        print(a)
            else:
                print(json.dumps(gets_map(sys.argv[2], mode)))
        except (LiveReadModeError, LiveListError) as e:
            sys.exit(str(e))
    elif cmd == "live-refresh-plan":
        wanted = sys.argv[5] if len(sys.argv) > 5 else ""
        try:
            live_refresh_plan(sys.argv[2], sys.argv[3], sys.argv[4], wanted)
        except LiveListError as e:
            sys.exit(str(e))
    elif cmd == "live-refresh-merge":
        try:
            live_refresh_merge(
                sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7]
            )
        except (LiveReadModeError, LiveListError) as e:
            sys.exit(str(e))
    elif cmd == "layout-doc":
        # layout-doc <out> -- <hc connect argv...>: the layout document to <out>.
        if sys.argv[3:4] != ["--"] or len(sys.argv) < 5:
            sys.exit("usage: upgrade_snapshot.py layout-doc <out> -- <connect argv...>")
        try:
            doc = read_doc(hc_connect_rpc(sys.argv[4:]))
        except DocRpcError as e:
            # A connect failure is the connect's own last stderr line ("hc core not running").
            sys.exit(e.message if e.kind == KIND_CONNECT else str(e))
        with open(sys.argv[2], "w", encoding="utf-8") as f:
            json.dump(doc, f)
            f.write("\n")
    elif cmd == "deploy-report":
        print(json.dumps(deploy_hc_report(), indent=2, sort_keys=True))
    elif cmd == "issues":
        if len(sys.argv) != 5:
            sys.exit("usage: upgrade_snapshot.py issues <container> <stamp> <user>")
        container, stamp, user = sys.argv[2:5]
        try:
            snap = _read_json(cmd)
            cwd_ok = json.loads(os.environ.get("UPGRADE_CWD_OK_JSON", "{}"))
            handoffs = [ln for ln in os.environ.get("UPGRADE_TMP_HANDOFFS", "").splitlines() if ln.strip()]
            argv_paths = [ln for ln in os.environ.get("UPGRADE_TMP_ARGV", "").splitlines() if ln.strip()]
            print(json.dumps(
                unrevivable_issues(snap, container, user, stamp, cwd_ok, handoffs, argv_paths),
                indent=2,
            ))
        except (OSError, UnicodeError, ValueError, TypeError, KeyError, AttributeError) as e:
            _fail(cmd, e)
    elif cmd == "kepler-csv":
        path = _one_arg(cmd, "<snapshot-file>")
        try:
            agents = _snapshot_rows(cmd, path)
            raw = sys.stdin.read()
            sessions = [] if not raw.strip() else json.loads(raw)
            if not isinstance(sessions, list) or not all(isinstance(s, dict) for s in sessions):
                raise ValueError("kepler sessions must be a JSON list of objects")
            excluded = set()
            for a in agents:
                if row_is_hc(a) and a.get(ROW_KEPLER_ID):
                    excluded.add(str(a[ROW_KEPLER_ID]))
            rows = []
            for s in sessions:
                if not s.get("process"):
                    continue
                try:
                    sid, adapter, state = s["id"], s["adapterId"], s["state"]
                except KeyError as e:
                    raise ValueError(f"kepler session missing field {e.args[0]!r}") from None
                label = (s.get("label") or "").replace(",", " ")
                if str(sid) not in excluded:
                    rows.append((sid, adapter, state, label))
        except (OSError, UnicodeError, json.JSONDecodeError, ValueError, TypeError, AttributeError) as e:
            _fail(cmd, e)
        print("id,adapter,state,label")
        for row in rows:
            print(*row, sep=",")
    elif cmd == "validate-hc-get":
        _json_object(cmd, _read_json(cmd, _one_arg(cmd, "<file>")))
    elif cmd == "validate-kepler":
        body = _read_json(cmd, _one_arg(cmd, "<file>"))
        _json_object_list(cmd, body, "expected a JSON list of session objects")
    elif cmd == "validate-snapshot":
        args = sys.argv[2:]
        if len(args) > 1:
            sys.exit("usage: upgrade_snapshot.py validate-snapshot [<file>|-]")
        snap = _read_json(cmd, args[0] if args else "-")
        if not validate_snapshot_document(snap):
            _fail(cmd, "expected a JSON object with an agents list")
    elif cmd == "validate-issues":
        issues = _read_json(cmd, _one_arg(cmd, "<file>"))
        _json_object_list(cmd, issues, "expected a JSON list of issue objects")
    elif cmd == "snapshot-cwds":
        args = sys.argv[2:]
        if args not in ([], ["--unique"]):
            sys.exit("usage: upgrade_snapshot.py snapshot-cwds [--unique]")
        try:
            cwds = []
            for a in _snapshot_rows(cmd):
                cwd = a.get(ROW_CWD) or ""
                if cwd:
                    cwds.append(cwd)
            if args == ["--unique"]:
                cwds = list(dict.fromkeys(cwds))
        except (UnicodeError, ValueError, TypeError, AttributeError) as e:
            _fail(cmd, e)
        for cwd in cwds:
            print(cwd)
    elif cmd == "cwd-ok-json":
        path = _one_arg(cmd, "<cwd-file>")
        out: dict[str, bool] = {}
        try:
            with open(path, encoding="utf-8") as f:
                for lineno, line in enumerate(f, 1):
                    line = line.strip()
                    if not line:
                        continue
                    if "\t" not in line:
                        raise ValueError(f"line {lineno} is not cwd<TAB>0|1: {line!r}")
                    cwd, ok = line.split("\t", 1)
                    out[cwd] = ok == "1"
            print(json.dumps(out))
        except (OSError, UnicodeError, ValueError) as e:
            _fail(cmd, e)
    elif cmd == "copy-issue-rows":
        try:
            issues = _json_object_list(
                cmd, _read_json(cmd), "expected a JSON list of issue objects"
            )
            rows = []
            for i in issues:
                if i.get("old") and i.get("new"):
                    rows.append((i.get("kind") or "") + "\t" + i["old"] + "\t" + i["new"])
        except (UnicodeError, ValueError, TypeError, KeyError, AttributeError) as e:
            _fail(cmd, e)
        for row in rows:
            print(row)
    elif cmd == "snapshot-matches-container":
        if len(sys.argv) != 4:
            sys.exit("usage: upgrade_snapshot.py snapshot-matches-container <file> <container>")
        snap = _json_object(cmd, _read_json(cmd, sys.argv[2]))
        if not validate_snapshot_document(snap):
            sys.exit(1)
        sys.exit(0 if snap.get(DOC_CONTAINER) == sys.argv[3] and snapshot_agents(snap) else 1)
    elif cmd == "snapshot-stamp":
        if len(sys.argv) != 4:
            sys.exit("usage: upgrade_snapshot.py snapshot-stamp <file> <default>")
        snap = _json_object(cmd, _read_json(cmd, sys.argv[2]))
        print(snap.get(DOC_STAMP) or sys.argv[3])
    elif cmd == "deploy-report-needs-guard":
        path = _one_arg(cmd, "<report-file>")
        try:
            report = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, UnicodeError, json.JSONDecodeError):
            sys.exit(2)
        if not isinstance(report, dict):
            sys.exit(2)
        try:
            needed = deploy_report_needs_guard(report)
        except (TypeError, ValueError, KeyError, AttributeError):
            sys.exit(2)
        sys.exit(0 if needed else 1)
    elif cmd == "deploy-report-block":
        report = _json_object(cmd, _read_json(cmd, _one_arg(cmd, "<report-file>")))
        for line in deploy_report_block_lines(report):
            print(line)
    elif cmd == "cwd-main-map":
        a = sys.argv[2:]
        if len(a) % 2:
            sys.exit("upgrade_snapshot.py cwd-main-map: odd number of arguments (expected cwd/main pairs)")
        print(json.dumps(dict(zip(a[::2], a[1::2]))))
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()