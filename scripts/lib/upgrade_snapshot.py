#!/usr/bin/env python3
"""Build agents.json from hc, kepler, and docker top inputs."""
from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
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
    terminal_argv,
    terminal_cwd,
)
from upgrade_layout_doc import KIND_CONNECT, DocRpcError, hc_connect_rpc, read_doc  # noqa: E402


def merge(entries: dict[Any, dict[str, Any]], e: dict[str, Any], key_override: Any = None) -> None:
    pid = e.get("pid")
    key: Any
    if key_override is not None:
        key = key_override
    elif pid is not None:
        key = ("pid", pid)
    else:
        key = ("nopid", e.get("source"), e.get("address"), e.get("kepler_id"))
    if key in entries:
        prev = entries[key]
        for field in ("labels", "argv", "cwd", "name", "address", "kepler_id"):
            # An unnamed hc terminal stays unnamed; a program name is not its name.
            if field == "name" and prev.get("source") in ("hc", "hc_shell"):
                continue
            if not prev.get(field) and e.get(field):
                prev[field] = e[field]
        prev.setdefault("sources", [prev.get("source")])
        if e.get("source") not in prev["sources"]:
            prev["sources"].append(e.get("source"))
        return
    e["sources"] = [e.get("source")]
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
        for p in processes:
            self.host_by_container.setdefault(p["pid"], p["host_pid"])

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
        out: list[int] = []
        seen: set[int] = set()
        current: int | None = host_pid
        while current is not None and current in self.by_host and current not in seen:
            seen.add(current)
            proc = self.by_host[current]
            out.append(proc["pid"])
            current = proc.get("host_ppid")
        return out


def _stage_child_entry(entry: dict[str, Any]) -> bool:
    argv = list(entry.get("argv") or [])
    return (
        is_chain_launch_argv(argv)
        or entry.get("source") == "other"
        or effective_agent_name(argv) in AGENTS
    )


def _stage_descendant_rows(
    entry: dict[str, Any], agents: list[dict[str, Any]], tree: ProcessTree
) -> list[dict[str, Any]]:
    try:
        pid = int(entry.get("pid"))
    except (TypeError, ValueError):
        return []
    rows: list[dict[str, Any]] = []
    for row in agents:
        if row is entry:
            continue
        try:
            row_pid = int(row.get("pid"))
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
    if entry.get("source") not in ("hc", "hc_shell") or not is_babysit_pr_terminal(entry):
        return False
    tree = _stage_tree(tree)
    return bool(tree is not None and _stage_descendant_rows(entry, agents, tree))


def has_launch_stage_child(
    entry: dict[str, Any], agents: list[dict[str, Any]], tree: ProcessTree | None = None
) -> bool:
    if entry.get("chain_launch_child") is True:
        return True
    if entry.get("source") not in ("hc", "hc_shell") or not is_babysit_pr_terminal(entry):
        return False
    tree = _stage_tree(tree)
    if tree is None:
        return False
    return any(
        is_chain_launch_argv(list(row.get("argv") or []))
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
    return entry.get("source") == "hc" and entry.get("mode") in ("tui", "print")


def hc_agent_ownership(
    entries: list[dict[str, Any]], tree: ProcessTree, agent_procs: list[dict[str, Any]]
) -> tuple[dict[int, dict[str, Any]], set[int]]:
    """Hc agent rows own their process and, for a wrapper, its matching top agent."""
    owned: dict[int, dict[str, Any]] = {}
    absorbed: set[int] = set()
    for entry in entries:
        if not _is_hc_agent_row(entry):
            continue
        pid = _pid_int(entry.get("pid"))
        if pid is not None:
            owned.setdefault(pid, entry)
        inner = resume_wrapper_argv(list(entry.get("argv") or []))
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


def ls_addresses(raw: str, strict: bool) -> list[str]:
    """Terminal addresses from an hc ls --json body; an unparsable body is no terminals unless strict."""
    try:
        d = json.loads(raw)
    except json.JSONDecodeError:
        d = None
    terms = d.get("terminals") if isinstance(d, dict) else d
    if not isinstance(terms, list):
        if strict:
            raise LiveListError("hc ls printed unparsable output")
        return []
    out = []
    for x in terms:
        a = x.get("address") if isinstance(x, dict) else x
        if a:
            out.append(str(a))
    return out


def gets_map(dirpath: str, strict: bool, skip_finished: bool = False) -> dict[str, dict[str, Any]]:
    """{address: hc get body} from upgrade_write_live_gets' dir: ls, then 1, 2, ... per address.

    An address without a body file ended before its hc get and is left out.
    With skip_finished, so is an address whose body has state "finished"; a
    body without state is live.
    """
    d = Path(dirpath)
    gets: dict[str, dict[str, Any]] = {}
    for i, addr in enumerate(ls_addresses((d / "ls").read_text(encoding="utf-8"), strict), start=1):
        body = d / str(i)
        if not body.exists():
            continue
        raw = body.read_text(encoding="utf-8")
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
    strict = mode in ("strict", "strict-skip-ended")
    skip_finished = mode == "strict-skip-ended"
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
        status = str(t.get("status") or fg.get("status") or "")
        # Every hc terminal is an hc entry, whatever program it runs.
        source = "hc_shell" if mode == "shell" else "hc"
        merge(
            entries,
            {
                "pid": pid,
                "source": source,
                "address": addr,
                "name": name,
                "cwd": cwd,
                "argv": argv,
                "labels": labels,
                "resume_id": resume,
                "mode": mode,
                "status": status,
                "created_ms": t.get("created_ms"),
            },
        )

    agent_procs = docker_top_agents(top_procs)
    hc_entries = [e for e in entries.values() if e.get("source") in ("hc", "hc_shell")]
    hc_owned, absorbed = hc_agent_ownership(hc_entries, tree, agent_procs)

    # A chain stage outside hc is a shell process that cannot be revived; keep
    # it in the snapshot so the unrevivable report names it. An hc terminal
    # with the same pid already represents its own stage.
    for proc in top_procs:
        if proc["host_pid"] <= 1 or not is_chain_launch_argv(proc["argv"]):
            continue
        if any(_pid_int(e.get("pid")) == proc["pid"] for e in entries.values()):
            continue
        merge(
            entries,
            {
                "pid": proc["pid"],
                "host_pid": proc["host_pid"],
                "source": "other",
                "name": None,
                "cwd": os.environ.get(f"UPGRADE_PROC_CWD_{proc['host_pid']}", ""),
                "argv": proc["argv"],
                "labels": {},
                "resume_id": None,
                "mode": "shell",
            },
        )

    for s, pid, owner, kepler_agent in kepler_session_ownership(
        kepler, hc_owned, tree, agent_procs
    ):
        proc = s.get("process") or {}
        if owner is not None:
            # hc wins: this is the hc row, with the Kepler id kept for the record.
            if not owner.get("kepler_id"):
                owner["kepler_id"] = s.get("id")
            continue
        if kepler_agent is not None:
            absorbed.add(kepler_agent["pid"])
        argv_s = list(proc.get("argv") or [])
        mode, resume = classify_argv(argv_s, s.get("adapterId"))
        merge(
            entries,
            {
                "pid": pid,
                "source": "kepler",
                "kepler_id": s.get("id"),
                "name": s.get("adapterId"),
                "cwd": proc.get("cwd") or "",
                "argv": argv_s,
                "labels": {},
                "resume_id": resume,
                "mode": mode,
                "kepler_label": s.get("label"),
            },
            key_override=("kepler", s.get("id") or pid),
        )

    for proc in agent_procs:
        pid = proc["pid"]
        if any(e.get("pid") == pid for e in entries.values()):
            continue
        if pid in absorbed:
            continue
        merge(
            entries,
            {
                **proc,
                "source": "other",
                "cwd": os.environ.get(f"UPGRADE_PROC_CWD_{proc['host_pid']}", ""),
                "labels": {},
            },
        )

    agents = list(entries.values())
    for entry in agents:
        if entry.get("source") not in ("hc", "hc_shell"):
            continue
        if not is_babysit_pr_terminal(entry) or is_chain_launch_argv(list(entry.get("argv") or [])):
            continue
        rows = _stage_descendant_rows(entry, agents, tree)
        if rows:
            entry["chain_stage"] = True
            if any(is_chain_launch_argv(list(row.get("argv") or [])) for row in rows):
                entry["chain_launch_child"] = True
    counts = {"kepler": 0, "hc": 0, "other": 0, "shells": 0}
    for a in agents:
        src = a.get("source")
        mode = a.get("mode")
        if src == "kepler":
            counts["kepler"] += 1
        elif mode == "shell" or src == "hc_shell":
            counts["shells"] += 1
        elif src == "hc":
            counts["hc"] += 1
        else:
            counts["other"] += 1

    live_agents = counts["kepler"] + counts["hc"] + counts["other"]
    return {
        "container": container,
        "stamp": stamp,
        "counts": counts,
        "live_agents": live_agents,
        "agents": agents,
    }


def snapshot_line(bk: str, snap: dict[str, Any]) -> str:
    c = snap["counts"]
    la = snap["live_agents"]
    return (
        f"snapshot: {la} live agent(s) (kepler {c['kepler']}, hc {c['hc']}, "
        f"other {c['other']}) shells {c['shells']} -> {bk}"
    )


def write_agents_txt(path: str, snap: dict[str, Any]) -> None:
    with open(path, "w", encoding="utf-8") as f:
        for a in snap.get("agents", []):
            labels = a.get("labels") or {}
            sp = labels.get("herdr.space", "-")
            tab = labels.get("herdr.tab", "-")
            argv = " ".join(a.get("argv") or [])
            f.write(
                f"{a.get('address', '-')}\t{a.get('name', '-')}\tpid={a.get('pid')}\t"
                f"mode={a.get('mode')}\tresume={a.get('resume_id') or '-'}\t"
                f"herdr.space={sp}\therdr.tab={tab}\t"
                f"cwd={a.get('cwd', '')}\targv={argv}\n"
            )


def relaunch_cmd(container: str, user: str, a: dict[str, Any], snap_agents: list[dict[str, Any]]) -> str:
    """The docker exec line that relaunches a as the instance's dev user, runnable as printed."""
    agents = list(snap_agents)
    agent = dict(a)
    if not agent.get("mode"):
        mode, _ = classify_argv(list(agent.get("argv") or []), agent.get("name"))
        agent["mode"] = mode
    base = basename_cmd(list(agent.get("argv") or []))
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
    agents = snap.get("agents", [])
    tree = _stage_tree()
    for a in agents:
        cwd = a.get("cwd") or ""
        argv = list(a.get("argv") or [])
        chain_stage = snapshot_chain_stage(a, agents, tree)
        if cwd and not cwd_ok.get(cwd, True):
            issues.append({"kind": "missing_cwd", "entry": a, "detail": f"cwd missing: {cwd}"})
        if a.get("mode") == "print":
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
            and a.get("source") in ("hc", "hc_shell")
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
        if a.get("source") == "other" and not chain_stage:
            argv_s = " ".join(argv)
            issues.append(
                {
                    "kind": "bare_agent",
                    "entry": a,
                    "detail": f"bare agent process (not under hc or kepler-server): {argv_s}",
                }
            )
        if a.get("source") in ("hc", "hc_shell") and a.get("mode") != "print":
            try:
                launch_argv_plan(a)
            except LaunchArgvError as e:
                issues.append({"kind": "uncertain_prompt", "entry": a, "detail": str(e)})
            else:
                conflict = continue_conflict_reason(a, snap.get("agents", []))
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
                "pid": pid,
                "argv": argv,
                "source": "hc_shell" if mode == "shell" else "hc",
                "mode": mode,
            }
        )
        terminals.append(
            {
                "address": addr,
                "name": t.get("name") or "",
                "labels": labels,
                "cwd": terminal_cwd(t),
                "argv": argv,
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
        "labeled": labeled,
        "live_agents": live_agents,
        "bare_agents": bare_agents,
        "kepler_live": kepler_live,
        "chain_stages": chain_stages,
        "terminals": terminals,
    }


def argv_tmp_paths(snap: dict[str, Any]) -> list[str]:
    paths: set[str] = set()
    for a in snap.get("agents", []):
        for part in a.get("argv") or []:
            for m in re.findall(r"/tmp/[^\s\"']+", str(part)):
                m = m.rstrip(".,;:)]}>`")
                if m:
                    paths.add(m)
    return sorted(paths)


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit("usage: upgrade_snapshot.py build|line|txt|issues|argv-tmp <args>")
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
        bk = sys.argv[2]
        snap = json.load(sys.stdin)
        print(snapshot_line(bk, snap))
    elif cmd == "txt":
        path = sys.argv[2]
        snap = json.load(sys.stdin)
        write_agents_txt(path, snap)
    elif cmd == "argv-tmp":
        snap = json.load(sys.stdin)
        for p in argv_tmp_paths(snap):
            print(p)
    elif cmd == "top-pids":
        for proc in docker_top_processes():
            print(proc["host_pid"])
    elif cmd in ("ls-addresses", "gets-map"):
        mode = sys.argv[3] if len(sys.argv) > 3 else ""
        strict = mode in ("strict", "strict-skip-ended")
        try:
            if cmd == "ls-addresses":
                with open(sys.argv[2], encoding="utf-8") as f:
                    for a in ls_addresses(f.read(), strict):
                        print(a)
            else:
                print(json.dumps(gets_map(sys.argv[2], strict, mode == "strict-skip-ended")))
        except LiveListError as e:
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
        except LiveListError as e:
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
        container, stamp, user = sys.argv[2:5]
        snap = json.load(sys.stdin)
        cwd_ok = json.loads(os.environ.get("UPGRADE_CWD_OK_JSON", "{}"))
        handoffs = [ln for ln in os.environ.get("UPGRADE_TMP_HANDOFFS", "").splitlines() if ln.strip()]
        argv_paths = [ln for ln in os.environ.get("UPGRADE_TMP_ARGV", "").splitlines() if ln.strip()]
        print(json.dumps(unrevivable_issues(snap, container, user, stamp, cwd_ok, handoffs, argv_paths), indent=2))
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()