#!/usr/bin/env python3
"""One busy check for hc agents, chain stages and kepler-server sessions."""
from __future__ import annotations

import json
import os
import re
import sys
import time
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_hc_shared import (  # noqa: E402
    AGENTS,
    LaunchArgvError,
    basename_cmd,
    chain_launch_paths as _chain_paths,
    classify_argv,
    effective_agent_name,
    is_chain_launch_argv,
    is_remote_control_argv,
    labels_from_terminal,
    launch_argv_plan,
    status_state,
    terminal_argv,
)
from upgrade_snapshot import _pid_int, docker_top_processes  # noqa: E402

FREE_HC_STATES = frozenset({"idle", "done"})
FREE_KEPLER_STATES = frozenset({"idle", "unread", "errored", "initialized"})
THIRTY_MIN_MS = 30 * 60 * 1000
CPU_SAMPLE_SEC = 0.05
STAGE_PROMPT_RE = re.compile(r"^Run the ([A-Za-z0-9_-]+) skill\b", re.IGNORECASE)
STAGE_TOKEN_RE = re.compile(r"(?:^|[/\\])(babysit-pr|grill-with-spec)(?:[/\\]|$)")
CHAIN_STAGE_TITLE_RE = re.compile(r"^chain #\d+: (\S+)$")
CHAIN_STAGE_NAME_RE = re.compile(r"^chain-\d+-(.+)$")


def _terminal_status_state(t: dict[str, Any]) -> str:
    raw = t.get("status")
    if raw is None:
        raw = (t.get("foreground") or {}).get("status")
    if not isinstance(raw, (dict, str)):
        return ""
    return status_state(raw).strip()


def _terminal_stage(entry: dict[str, Any]) -> str | None:
    """The stage named by title label and name, or '__conflict__' when they differ."""
    labels = labels_from_terminal(entry)
    title = labels.get("title")
    if isinstance(title, str):
        title = title.strip()
    else:
        raw = entry.get("title")
        title = raw.strip() if isinstance(raw, str) else ""
    name = entry.get("name")
    name = name.strip() if isinstance(name, str) else ""
    stages: set[str] = set()
    if title:
        m = CHAIN_STAGE_TITLE_RE.match(title)
        if m:
            stages.add(m.group(1).lower())
    if name:
        m = CHAIN_STAGE_NAME_RE.match(name)
        if m:
            stages.add(m.group(1).lower())
    if len(stages) == 1:
        return next(iter(stages))
    if len(stages) > 1:
        return "__conflict__"
    return None


def _stage_terminal(entry: dict[str, Any], stage: str) -> bool:
    """True only when title label and name don't conflict on the stage."""
    return _terminal_stage(entry) == stage


def _stage_from_argv(argv: list[str]) -> str | None:
    """The stage an agent argv names, ignoring prompts that only mention one.

    The launcher's prompt starts with `Run the <stage> skill`; an entry stage
    may be free text and names no stage. An explicit skill path token such as
    `--add-dir /skills/babysit-pr` also names the stage. A mention elsewhere
    in a prompt names nothing.
    """
    if not argv:
        return None
    args = [str(a) for a in argv[1:]]
    for arg in args:
        text = arg.strip().strip("\"'")
        m = STAGE_PROMPT_RE.match(text)
        if m:
            return m.group(1).lower()
    for i in range(len(args) - 3):
        toks = [args[i + j].strip("\"'") for j in range(4)]
        if (
            toks[0] == "Run"
            and toks[1] == "the"
            and toks[3].lower().startswith("skill")
            and re.fullmatch(r"[A-Za-z0-9_-]+", toks[2])
        ):
            return toks[2].lower()
    for idx, arg in enumerate(args):
        text = arg.strip().strip("\"'")
        if not text or any(ch.isspace() for ch in text):
            continue
        candidates = [text]
        if text.startswith("-") and "=" in text:
            candidates.append(text.split("=", 1)[1])
        for candidate in candidates:
            candidate = candidate.strip().strip("\"'")
            if not candidate or any(ch.isspace() for ch in candidate):
                continue
            m = STAGE_TOKEN_RE.search(candidate)
            if not m:
                continue
            if "/" in candidate or "\\" in candidate:
                return m.group(1)
            if text.startswith("-") and "=" in text:
                return m.group(1)
            if idx > 0 and args[idx - 1].startswith("-") and "=" not in args[idx - 1]:
                return m.group(1)
    return None


def _record_stage(
    record: dict[str, Any], assoc_procs: list[dict[str, Any]]
) -> str | None:
    term_stage = record.get("terminal_stage")
    if term_stage == "__conflict__":
        return None
    if isinstance(term_stage, str) and term_stage:
        return term_stage
    stages: set[str] = set()
    for argv in [record.get("argv") or []] + [
        list(p.get("argv") or []) for p in assoc_procs
    ]:
        stage = _stage_from_argv(argv)
        if stage:
            stages.add(stage)
    if len(stages) == 1:
        return next(iter(stages))
    return None


def _neighborhood_stage(graph: "_ProcGraph", host_pid: int) -> str | None:
    stages: set[str] = set()
    for host in graph.neighborhood_host(host_pid):
        proc = graph.by_host.get(host)
        if proc is None:
            continue
        stage = _stage_from_argv(list(proc.get("argv") or []))
        if stage:
            stages.add(stage)
    if len(stages) == 1:
        return next(iter(stages))
    return None


def _is_agent_process(proc: dict[str, Any]) -> bool:
    argv = list(proc.get("argv") or [])
    if not argv:
        return False
    if effective_agent_name(argv) in AGENTS:
        return True
    return any(
        basename_cmd([str(arg)]) in AGENTS for arg in argv[:3]
    )


class _ProcGraph:
    def __init__(self, procs: list[dict[str, Any]]):
        self.procs = procs
        self.by_host = {p["host_pid"]: p for p in procs}
        self.children: dict[int, list[int]] = defaultdict(list)
        for p in procs:
            ppid = p.get("host_ppid")
            if ppid is not None:
                self.children[ppid].append(p["host_pid"])

    def ancestors_host(self, host_pid: int) -> list[int]:
        out: list[int] = []
        seen: set[int] = set()
        current: int | None = host_pid
        while current is not None and current in self.by_host and current not in seen:
            seen.add(current)
            out.append(current)
            current = self.by_host[current].get("host_ppid")
        return out

    def descendants_host(self, host_pid: int) -> list[int]:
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

    def hosts_pids(self, hosts: set[int]) -> set[int]:
        return {self.by_host[h]["pid"] for h in hosts if h in self.by_host}


def _load_procs() -> list[dict[str, Any]]:
    try:
        return docker_top_processes()
    except Exception:  # noqa: BLE001 - no readable top means no process evidence
        return []


def _proc_root() -> str:
    return os.environ.get("UPGRADE_HOST_PROC") or "/proc"


def _read_btime(proc_root: str) -> int | None:
    try:
        text = Path(proc_root, "stat").read_text(encoding="utf-8")
    except OSError:
        return None
    for line in text.splitlines():
        if not line.startswith("btime "):
            continue
        try:
            return int(line.split()[1])
        except (IndexError, ValueError):
            return None
    return None


def _read_proc_metrics(
    host_pid: int, proc_root: str, btime: int | None
) -> tuple[str, int, int | None] | None:
    try:
        text = Path(proc_root, str(host_pid), "stat").read_text(encoding="utf-8")
    except OSError:
        return None
    close = text.rfind(")")
    if close < 0:
        return None
    rest = text[close + 1 :].strip().split()
    if len(rest) < 20:
        return None
    try:
        state = rest[0]
        utime = int(rest[11])
        stime = int(rest[12])
        start_ticks = int(rest[19])
    except (IndexError, ValueError):
        return None
    start_ms = None
    if btime is not None:
        start_ms = btime * 1000 + start_ticks * 10
    return state, utime + stime, start_ms


def _cpu_active_now(host_pid: int, proc_root: str, btime: int | None) -> bool | None:
    """Whether the process is using CPU now, None when unreadable.

    Compare two readings over a short interval; process state T is 0%.
    """
    first = _read_proc_metrics(host_pid, proc_root, btime)
    if first is None:
        return None
    state, cpu, _start = first
    if state in ("T", "t"):
        return False
    time.sleep(CPU_SAMPLE_SEC)
    second = _read_proc_metrics(host_pid, proc_root, btime)
    if second is None:
        return None
    state2, cpu2, _start2 = second
    if state2 in ("T", "t"):
        return False
    return cpu2 > cpu


def _terminal_pid(t: dict[str, Any]) -> int | None:
    fg = t.get("foreground") or {}
    return _pid_int(fg.get("pid") or t.get("pid"))


def _base_terminal_record(addr: str, t: dict[str, Any]) -> dict[str, Any]:
    argc = terminal_argv(t)
    pid = _terminal_pid(t)
    return {
        "address": addr,
        "pid": pid,
        "paths": _chain_paths(argc),
        "argv": list(argc),
        "program": (t.get("foreground") or {}).get("name") or "",
        "status": _terminal_status_state(t),
        "terminal_stage": _terminal_stage(t),
        "chain_launch": is_chain_launch_argv(argc),
    }


def _associated_procs_for_record(
    record: dict[str, Any], graph: _ProcGraph, procs: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    hosts: set[int] = set()
    pid = record.get("pid")
    if pid is not None:
        for proc in procs:
            if proc["pid"] == pid:
                hosts.update(graph.neighborhood_host(proc["host_pid"]))
    paths = record.get("paths") or set()
    if paths:
        for proc in procs:
            if not is_chain_launch_argv(proc["argv"]):
                continue
            if _chain_paths(proc["argv"]) & paths:
                hosts.update(graph.neighborhood_host(proc["host_pid"]))
    return [graph.by_host[h] for h in hosts if h in graph.by_host]


def _records_for_launch(
    records: list[dict[str, Any]],
    graph: _ProcGraph,
    host_pid: int,
    paths: set[str],
) -> list[dict[str, Any]]:
    pids = graph.neighborhood_pids(host_pid)
    out: list[dict[str, Any]] = []
    for record in records:
        rpid = record.get("pid")
        rpaths = record.get("paths") or set()
        if (rpid is not None and rpid in pids) or (rpaths & paths):
            out.append(record)
    return out


def _record_is_babysit(record: dict[str, Any]) -> bool:
    return bool(record.get("babysit"))


def _record_is_grill(record: dict[str, Any]) -> bool:
    return bool(record.get("grill"))


def _record_is_chain_launch(record: dict[str, Any]) -> bool:
    if "chain_launch" in record:
        return bool(record.get("chain_launch"))
    # Old callers only passed chain-stage records.
    return True


def _launch_rule_busy(
    graph: _ProcGraph,
    proc: dict[str, Any],
    records: list[dict[str, Any]],
    proc_root: str,
    btime: int | None,
    now_ms: int,
) -> bool:
    if any(str(r.get("status") or "") == "working" for r in records):
        return True
    host_pid = proc["host_pid"]
    descendants = graph.descendants_host(host_pid)
    agents = [
        graph.by_host[h]
        for h in descendants
        if h in graph.by_host and _is_agent_process(graph.by_host[h])
    ]
    if not agents:
        agents = [proc]
    for agent in agents:
        metrics = _read_proc_metrics(agent["host_pid"], proc_root, btime)
        if metrics is None:
            return True
        _state, _cpu, start_ms = metrics
        if start_ms is None:
            return True
        if now_ms - start_ms < THIRTY_MIN_MS:
            return True
        active = _cpu_active_now(agent["host_pid"], proc_root, btime)
        if active is None or active:
            return True
    return False


def _remote_control_equals_argv(argv: list[str]) -> bool:
    try:
        plan = launch_argv_plan({"argv": list(argv)})
    except LaunchArgvError:
        return False
    return (
        plan.argv == list(argv)
        and not plan.had_prompt
        and not plan.uses_continue
    )


def _remote_control_children_busy(
    record: dict[str, Any],
    assoc_procs: list[dict[str, Any]],
    graph: _ProcGraph,
    proc_root: str,
    btime: int | None,
) -> bool:
    rc_hosts: set[int] = set()
    for proc in assoc_procs:
        if is_remote_control_argv(list(proc.get("argv") or [])):
            rc_hosts.add(proc["host_pid"])
    if not rc_hosts and is_remote_control_argv(list(record.get("argv") or [])):
        pid = record.get("pid")
        if pid is not None:
            for proc in graph.procs:
                if proc["pid"] == pid:
                    rc_hosts.add(proc["host_pid"])
    for host in rc_hosts:
        for child_host in graph.descendants_host(host):
            if child_host == host:
                continue
            child = graph.by_host.get(child_host)
            if child is None or not _is_agent_process(child):
                continue
            active = _cpu_active_now(child_host, proc_root, btime)
            if active is None or active:
                return True
    return False


def _launch_procs_for_record(
    record: dict[str, Any], graph: _ProcGraph, procs: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    pid = record.get("pid")
    paths = record.get("paths") or set()
    found: list[dict[str, Any]] = []
    seen: set[int] = set()
    for proc in procs:
        if proc["host_pid"] <= 1:
            continue
        if not is_chain_launch_argv(proc["argv"]):
            continue
        if (pid is not None and proc["pid"] == pid) or (_chain_paths(proc["argv"]) & paths):
            if proc["host_pid"] not in seen:
                seen.add(proc["host_pid"])
                found.append(proc)
    if found or pid is None:
        return found
    for proc in procs:
        if proc["pid"] == pid and proc["host_pid"] not in seen:
            found.append(proc)
    return found


def _hc_busy(
    gets: dict[str, dict[str, Any]],
    procs: list[dict[str, Any]] | None = None,
) -> tuple[list[str], list[dict[str, Any]]]:
    items: list[str] = []
    if procs is None:
        procs = _load_procs()
    graph = _ProcGraph(procs)
    proc_root = _proc_root()
    btime = _read_btime(proc_root)
    now_ms = int(time.time() * 1000)

    records: list[dict[str, Any]] = []
    for addr, t in gets.items():
        record = _base_terminal_record(addr, t)
        assoc_procs = _associated_procs_for_record(record, graph, procs)
        stage = _record_stage(record, assoc_procs)
        record["stage"] = stage
        record["babysit"] = stage == "babysit-pr"
        record["grill"] = stage == "grill-with-spec"
        record["assoc_procs"] = assoc_procs
        records.append(record)

    for record in records:
        addr = record["address"]
        argc = record["argv"]
        state = record["status"]
        if _record_is_babysit(record):
            continue
        if _remote_control_children_busy(
            record, record.get("assoc_procs") or [], graph, proc_root, btime
        ):
            items.append(f"busy: hc terminal {addr}: remote-control child running")
            continue
        if is_remote_control_argv(argc) and _remote_control_equals_argv(argc):
            continue
        if record["chain_launch"]:
            launch_procs = _launch_procs_for_record(record, graph, procs)
            if _record_is_grill(record):
                working = state == "working" or any(
                    str(r.get("status") or "") == "working"
                    for lp in launch_procs
                    for r in _records_for_launch(
                        records, graph, lp["host_pid"], _chain_paths(lp["argv"])
                    )
                    if _record_is_grill(r)
                )
                if working:
                    items.append(
                        f"busy: hc terminal {addr}: chain stage running: {' '.join(argc)}"
                    )
                continue
            busy = False
            if not launch_procs:
                busy = True
            else:
                for lp in launch_procs:
                    rel = _records_for_launch(
                        records, graph, lp["host_pid"], _chain_paths(lp["argv"])
                    )
                    if _launch_rule_busy(graph, lp, rel, proc_root, btime, now_ms):
                        busy = True
                        break
            if busy:
                items.append(
                    f"busy: hc terminal {addr}: chain stage running: {' '.join(argc)}"
                )
            continue
        if _record_is_grill(record):
            if state == "working":
                items.append(f"busy: hc terminal {addr}: working")
            continue
        mode, _ = classify_argv(argc, record.get("program") or "")
        if mode == "print":
            items.append(f"busy: hc terminal {addr}: print job running: {' '.join(argc)}")
            continue
        if mode == "shell":
            continue
        if mode == "other" and state:
            continue
        if mode == "tui" and state in FREE_HC_STATES:
            continue
        if not state:
            reason = "state missing"
        elif state == "working":
            reason = "working"
        elif state == "blocked":
            reason = "blocked"
        elif state == "error":
            reason = "state error"
        else:
            reason = f"state unknown ({state})"
        items.append(f"busy: hc terminal {addr}: {reason}")
    return items, records


def _top_chain_busy(
    procs: list[dict[str, Any]], chain_terminals: list[dict[str, Any]]
) -> list[str]:
    items: list[str] = []
    if not procs:
        return items
    graph = _ProcGraph(procs)
    proc_root = _proc_root()
    btime = _read_btime(proc_root)
    now_ms = int(time.time() * 1000)
    for proc in procs:
        if proc["host_pid"] <= 1 or not is_chain_launch_argv(proc["argv"]):
            continue
        host_pid = proc["host_pid"]
        paths = _chain_paths(proc["argv"])
        records = _records_for_launch(chain_terminals, graph, host_pid, paths)
        record_stages = {r.get("stage") for r in records if r.get("stage")}
        stage = next(iter(record_stages)) if len(record_stages) == 1 else None
        if not record_stages:
            stage = _neighborhood_stage(graph, host_pid)
        babysit = (
            stage == "babysit-pr"
            or any(_record_is_babysit(r) for r in records)
        )
        if babysit:
            continue
        if any(_record_is_chain_launch(r) for r in records):
            continue
        grill = (
            stage == "grill-with-spec"
            or any(_record_is_grill(r) for r in records)
        )
        if grill:
            if any(
                _record_is_grill(r) and str(r.get("status") or "") == "working"
                for r in records
            ):
                items.append(
                    f"busy: process {proc['pid']}: chain stage running: {proc['args']}"
                )
            continue
        if _launch_rule_busy(graph, proc, records, proc_root, btime, now_ms):
            items.append(f"busy: process {proc['pid']}: chain stage running: {proc['args']}")
    return items


def _parse_time_ms(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        if value != value:  # NaN
            return None
        seconds = value / 1000 if abs(value) > 1e11 else value
        return int(seconds * 1000)
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    try:
        seconds = float(text)
    except ValueError:
        seconds = None
    if seconds is not None:
        if seconds != seconds:
            return None
        return int((seconds / 1000 if abs(seconds) > 1e11 else seconds) * 1000)
    iso = text[:-1] + "+00:00" if text.endswith(("Z", "z")) else text
    try:
        dt = datetime.fromisoformat(iso)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def _kepler_busy(raw: str) -> list[str]:
    try:
        rows = json.loads(raw)
    except json.JSONDecodeError:
        rows = None
    if not isinstance(rows, list) or not all(isinstance(s, dict) for s in rows):
        return ["busy: kepler-server: did not answer with a session list"]
    items: list[str] = []
    now_ms = int(time.time() * 1000)
    for session in rows:
        if not session.get("process"):
            continue
        state = session.get("state")
        state = state.strip() if isinstance(state, str) else state
        sid = session.get("id") or "?"
        if state in FREE_KEPLER_STATES:
            continue
        if state == "running":
            sent = _parse_time_ms(session.get("lastSentAt"))
            received = _parse_time_ms(session.get("lastReceivedAt"))
            if sent is not None and received is not None:
                if sent > received:
                    items.append(f"busy: kepler session {sid}: running")
                continue
            active = _parse_time_ms(session.get("lastActiveAt"))
            if active is not None and now_ms - active > THIRTY_MIN_MS:
                continue
            items.append(f"busy: kepler session {sid}: running")
            continue
        if state == "spawning":
            reason = "spawning"
        elif not state or not isinstance(state, str):
            reason = "state missing"
        else:
            reason = f"state unknown ({state})"
        items.append(f"busy: kepler session {sid}: {reason}")
    return items


def _load_gets(path: str) -> dict[str, dict[str, Any]]:
    if not path:
        return {}
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    return data if isinstance(data, dict) else {}


def _read_text(path: str) -> str:
    if not path:
        return ""
    try:
        return Path(path).read_text(encoding="utf-8")
    except OSError:
        return ""


def main() -> int:
    hc_error = os.environ.get("UPGRADE_BUSY_HC_ERROR", "")
    top_error = os.environ.get("UPGRADE_BUSY_TOP_ERROR", "")
    kepler_mode = os.environ.get("UPGRADE_BUSY_KEPLER", "none")
    kepler_error = os.environ.get("UPGRADE_BUSY_KEPLER_ERROR", "")
    items: list[str] = []
    chain_terminals: list[dict[str, Any]] = []
    if hc_error:
        if "core down" in hc_error:
            items.append("busy: hc core down")
        else:
            items.append(f"busy: hc read failed: {hc_error}")
    else:
        try:
            gets = _load_gets(os.environ.get("UPGRADE_HC_GETS_FILE", ""))
        except (OSError, json.JSONDecodeError) as e:
            items.append(f"busy: hc read failed: {e}")
        else:
            hc_items, chain_terminals = _hc_busy(gets)
            items.extend(hc_items)
    if top_error:
        items.append(f"busy: {top_error}")
    else:
        try:
            items.extend(_top_chain_busy(docker_top_processes(), chain_terminals))
        except Exception as e:  # noqa: BLE001 - an unreadable top is busy
            items.append(f"busy: docker top failed: {e}")
    if kepler_error:
        items.append(f"busy: {kepler_error}")
    elif kepler_mode == "running":
        items.extend(_kepler_busy(_read_text(os.environ.get("UPGRADE_KEPLER_FILE", ""))))
    for line in items:
        print(line)
    return 1 if items else 0


if __name__ == "__main__":
    sys.exit(main())
