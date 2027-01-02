#!/usr/bin/env python3
"""One busy check for hc agents, chain stages and kepler-server sessions."""
from __future__ import annotations

import json
import os
import re
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_hc_shared import (  # noqa: E402
    AGENTS,
    OPTION_TABLES,
    LaunchArgvError,
    basename_cmd,
    chain_launch_paths as _chain_paths,
    classify_argv,
    effective_agent_name,
    is_chain_launch_argv,
    is_remote_control_argv,
    labels_from_terminal,
    launch_argv_plan,
    prompt_start_index,
    reaches_remote_control_subcommand,
    status_state,
    terminal_argv,
)
from upgrade_snapshot import ProcessTree, _pid_int, docker_top_processes  # noqa: E402

FREE_HC_STATES = frozenset({"idle", "done"})
FREE_KEPLER_STATES = frozenset({"idle", "unread", "errored", "initialized"})
THIRTY_MIN_MS = 30 * 60 * 1000
MS_THRESHOLD = 1e11  # epoch values above this are milliseconds, not seconds
CPU_SAMPLE_SEC = 0.05
# Wrappers can put the agent name a token or two past argv[0] (e.g. `bash -lc claude`).
AGENT_ARGV_SCAN = 3
BABYSIT_PR_STAGE = "babysit-pr"
GRILL_WITH_SPEC_STAGE = "grill-with-spec"
STAGE_PROMPT_RE = re.compile(r"^Run the ([A-Za-z0-9_-]+) skill\b", re.IGNORECASE)
STAGE_TOKEN_RE = re.compile(
    rf"(?:^|[/\\])({re.escape(BABYSIT_PR_STAGE)}|{re.escape(GRILL_WITH_SPEC_STAGE)})(?:[/\\]|$)"
)
CHAIN_STAGE_TITLE_RE = re.compile(r"^chain #\d+: (\S+)$")
CHAIN_STAGE_NAME_RE = re.compile(r"^chain-\d+-(.+)$")


def _terminal_status_state(t: dict[str, Any]) -> str:
    raw = t.get("status")
    if raw is None:
        raw = (t.get("foreground") or {}).get("status")
    if not isinstance(raw, (dict, str)):
        return ""
    return status_state(raw).strip()


@dataclass(frozen=True)
class Stage:
    """A stage identified by name, a title/name conflict, or no stage."""

    name: str | None = None
    conflict: bool = False


def _terminal_stage(entry: dict[str, Any]) -> Stage:
    """The stage named by title label and name, or a conflict when they differ."""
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
        return Stage(next(iter(stages)))
    if len(stages) > 1:
        return Stage(conflict=True)
    return Stage()


def _stage_from_argv(argv: list[str]) -> str | None:
    """The stage an agent argv names, ignoring prompts that only mention one.

    The launcher's prompt starts with `Run the <stage> skill`; an entry stage
    may be free text and names no stage. An explicit skill path token such as
    `--add-dir /skills/babysit-pr` also names the stage. A mention elsewhere
    in a prompt names nothing.
    """
    if not argv:
        return None
    raw_args = [str(a) for a in argv]
    args = raw_args[1:]
    start = prompt_start_index(raw_args)
    if start is not None and start < len(raw_args):
        prompt = " ".join(a.strip().strip("\"'") for a in raw_args[start:]).strip()
        m = STAGE_PROMPT_RE.match(prompt)
        if m:
            return m.group(1).lower()
    if basename_cmd(raw_args) not in OPTION_TABLES:
        i = 0
        while i < len(args) and args[i].startswith("-"):
            if args[i] == "--":
                i += 1
                break
            i += 1 if "=" in args[i] else 2
        if i < len(args):
            m = STAGE_PROMPT_RE.match(" ".join(args[i:]))
            if m:
                return m.group(1).lower()
    for arg in args:
        texts = [arg]
        if arg.startswith("-") and "=" in arg:
            texts.append(arg.split("=", 1)[1])
        for text in texts:
            text = text.strip().strip("\"'")
            if not text or any(ch.isspace() for ch in text):
                continue
            if "/" not in text and "\\" not in text:
                continue
            m = STAGE_TOKEN_RE.search(text)
            if m:
                return m.group(1)
    return None


def _consensus_stage(stages: set[str]) -> Stage:
    """The single agreed stage, or no stage when none or conflicting."""
    if len(stages) == 1:
        return Stage(next(iter(stages)))
    return Stage()


def _record_stage(
    record: dict[str, Any], assoc_procs: list[dict[str, Any]]
) -> Stage:
    term_stage = record.get("terminal_stage") or Stage()
    if term_stage.conflict:
        return Stage()
    if term_stage.name:
        return term_stage
    stages: set[str] = set()
    for argv in [record.get("argv") or []] + [
        list(p.get("argv") or []) for p in assoc_procs
    ]:
        stage = _stage_from_argv(argv)
        if stage:
            stages.add(stage)
    return _consensus_stage(stages)


def _neighborhood_stage(ctx: ProcessContext, host_pid: int) -> Stage:
    stages: set[str] = set()
    for host in ctx.graph.neighborhood_host(host_pid):
        proc = ctx.graph.by_host.get(host)
        if proc is None:
            continue
        stage = _stage_from_argv(list(proc.get("argv") or []))
        if stage:
            stages.add(stage)
    return _consensus_stage(stages)


def _chain_stage(
    ctx: ProcessContext,
    launch_procs: list[dict[str, Any]],
    records: list[dict[str, Any]],
) -> Stage:
    """One stage classifier for a chain launch tree: hc records first, else argv."""
    stages = {r["stage"].name for r in records if r["stage"].name}
    if stages:
        return _consensus_stage(stages)
    for proc in launch_procs:
        stage = _neighborhood_stage(ctx, proc["host_pid"])
        if stage.name:
            return stage
    return Stage()


def _is_agent_process(proc: dict[str, Any]) -> bool:
    argv = list(proc.get("argv") or [])
    if not argv:
        return False
    if effective_agent_name(argv) in AGENTS:
        return True
    return any(
        basename_cmd([str(arg)]) in AGENTS for arg in argv[:AGENT_ARGV_SCAN]
    )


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


@dataclass(frozen=True)
class ProcessContext:
    """The process graph, proc root, boot time and clock one busy check reads."""

    procs: list[dict[str, Any]]
    graph: ProcessTree
    proc_root: str
    btime: int | None
    now_ms: int


def _process_context(procs: list[dict[str, Any]]) -> ProcessContext:
    proc_root = _proc_root()
    return ProcessContext(
        procs=procs,
        graph=ProcessTree(procs),
        proc_root=proc_root,
        btime=_read_btime(proc_root),
        now_ms=int(time.time() * 1000),
    )


def _read_docker_top() -> tuple[list[dict[str, Any]], Exception | None]:
    """The docker top process list and its read failure, if any."""
    try:
        return docker_top_processes(), None
    except Exception as e:  # noqa: BLE001 - an unreadable top is busy
        return [], e


def _read_proc_metrics(
    host_pid: int, ctx: ProcessContext
) -> tuple[str, int, int | None] | None:
    try:
        text = Path(ctx.proc_root, str(host_pid), "stat").read_text(encoding="utf-8")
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
    if ctx.btime is not None:
        start_ms = ctx.btime * 1000 + start_ticks * 10
    return state, utime + stime, start_ms


def _cpu_active_now(host_pid: int, ctx: ProcessContext) -> bool | None:
    """Whether the process is using CPU now, None when unreadable.

    Compare two readings over a short interval; process state T is 0%.
    """
    first = _read_proc_metrics(host_pid, ctx)
    if first is None:
        return None
    state, cpu, _start = first
    if state in ("T", "t"):
        return False
    time.sleep(CPU_SAMPLE_SEC)
    second = _read_proc_metrics(host_pid, ctx)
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
    record: dict[str, Any], ctx: ProcessContext
) -> list[dict[str, Any]]:
    hosts: set[int] = set()
    pid = record.get("pid")
    if pid is not None:
        for proc in ctx.graph.container_processes(pid):
            hosts.update(ctx.graph.neighborhood_host(proc["host_pid"]))
    paths = record.get("paths") or set()
    if paths:
        for proc in ctx.procs:
            if not is_chain_launch_argv(proc["argv"]):
                continue
            if _chain_paths(proc["argv"]) & paths:
                hosts.update(ctx.graph.neighborhood_host(proc["host_pid"]))
    return [ctx.graph.by_host[h] for h in hosts if h in ctx.graph.by_host]


def _records_for_launch(
    records: list[dict[str, Any]],
    ctx: ProcessContext,
    host_pid: int,
    paths: set[str],
) -> list[dict[str, Any]]:
    pids = ctx.graph.neighborhood_pids(host_pid)
    out: list[dict[str, Any]] = []
    for record in records:
        rpid = record.get("pid")
        rpaths = record.get("paths") or set()
        if (rpid is not None and rpid in pids) or (rpaths & paths):
            out.append(record)
    return out


def _records_for_chain(
    record: dict[str, Any],
    launch_procs: list[dict[str, Any]],
    ctx: ProcessContext,
    records: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """The hc record plus the hc records its chain launch processes match."""
    out = [record]
    seen = {record.get("address")}
    for lp in launch_procs:
        for other in _records_for_launch(
            records, ctx, lp["host_pid"], _chain_paths(lp["argv"])
        ):
            addr = other.get("address")
            if addr in seen:
                continue
            seen.add(addr)
            out.append(other)
    return out


def _launch_rule_busy(
    ctx: ProcessContext,
    proc: dict[str, Any],
    records: list[dict[str, Any]],
) -> bool:
    if any(str(r.get("status") or "") == "working" for r in records):
        return True
    host_pid = proc["host_pid"]
    descendants = ctx.graph.descendants_host(host_pid)
    agents = [
        ctx.graph.by_host[h]
        for h in descendants
        if h in ctx.graph.by_host and _is_agent_process(ctx.graph.by_host[h])
    ]
    if not agents:
        agents = [proc]
    for agent in agents:
        metrics = _read_proc_metrics(agent["host_pid"], ctx)
        if metrics is None:
            return True
        _state, _cpu, start_ms = metrics
        if start_ms is None:
            return True
        if ctx.now_ms - start_ms < THIRTY_MIN_MS:
            return True
        active = _cpu_active_now(agent["host_pid"], ctx)
        if active is None or active:
            return True
    return False


def _chain_print_busy(
    ctx: ProcessContext,
    launch_procs: list[dict[str, Any]],
    records: list[dict[str, Any]],
) -> bool:
    """A live print job in the chain launch tree keeps the stage busy."""
    candidates = [
        (list(record.get("argv") or []), record.get("program") or "")
        for record in records
    ]
    candidates += [
        (list(child.get("argv") or []), None)
        for proc in launch_procs
        for host in ctx.graph.descendants_host(proc["host_pid"])
        for child in [ctx.graph.by_host.get(host)]
        if child is not None
    ]
    return any(
        classify_argv(argv, program)[0] == "print"
        for argv, program in candidates
    )


def _chain_stage_busy(
    ctx: ProcessContext,
    stage: Stage,
    launch_procs: list[dict[str, Any]],
    records: list[dict[str, Any]],
) -> bool:
    """One busy decision for a chain stage in the hc and docker-top checks."""
    if stage.name == BABYSIT_PR_STAGE or any(
        r["stage"].name == BABYSIT_PR_STAGE for r in records
    ):
        return False
    if _chain_print_busy(ctx, launch_procs, records):
        return True
    if stage.name == GRILL_WITH_SPEC_STAGE or any(
        r["stage"].name == GRILL_WITH_SPEC_STAGE for r in records
    ):
        return any(
            r["stage"].name == GRILL_WITH_SPEC_STAGE
            and str(r.get("status") or "") == "working"
            for r in records
        )
    if not launch_procs:
        return True
    return any(
        _launch_rule_busy(
            ctx,
            lp,
            _records_for_launch(
                records, ctx, lp["host_pid"], _chain_paths(lp["argv"])
            ),
        )
        for lp in launch_procs
    )


def _chain_stage_reason(args: str | list[str]) -> str:
    """The one "chain stage running:" busy reason builder."""
    text = " ".join(args) if isinstance(args, list) else args
    return f"chain stage running: {text}"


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
    ctx: ProcessContext,
) -> bool:
    rc_hosts: set[int] = set()
    for proc in assoc_procs:
        if is_remote_control_argv(list(proc.get("argv") or [])):
            rc_hosts.add(proc["host_pid"])
    if not rc_hosts and is_remote_control_argv(list(record.get("argv") or [])):
        pid = record.get("pid")
        if pid is not None:
            for proc in ctx.graph.container_processes(pid):
                rc_hosts.add(proc["host_pid"])
    for host in rc_hosts:
        for child_host in ctx.graph.descendants_host(host):
            if child_host == host:
                continue
            child = ctx.graph.by_host.get(child_host)
            if child is None or not _is_agent_process(child):
                continue
            active = _cpu_active_now(child_host, ctx)
            if active is None or active:
                return True
    return False


def _launch_procs_for_record(
    record: dict[str, Any], ctx: ProcessContext
) -> list[dict[str, Any]]:
    pid = record.get("pid")
    paths = record.get("paths") or set()
    found: list[dict[str, Any]] = []
    seen: set[int] = set()
    procs = ctx.procs
    pid_hosts = (
        {proc["host_pid"] for proc in ctx.graph.container_processes(pid)}
        if pid is not None
        else set()
    )
    for proc in procs:
        if proc["host_pid"] <= 1:
            continue
        if not is_chain_launch_argv(proc["argv"]):
            continue
        if proc["host_pid"] in pid_hosts or (_chain_paths(proc["argv"]) & paths):
            if proc["host_pid"] not in seen:
                seen.add(proc["host_pid"])
                found.append(proc)
    if found or pid is None:
        return found
    for proc in ctx.graph.container_processes(pid):
        if proc["host_pid"] not in seen:
            found.append(proc)
    return found


def _hc_busy(
    gets: dict[str, dict[str, Any]],
    ctx: ProcessContext,
) -> tuple[list[str], list[dict[str, Any]]]:
    items: list[str] = []
    records: list[dict[str, Any]] = []
    for addr, t in gets.items():
        record = _base_terminal_record(addr, t)
        assoc_procs = _associated_procs_for_record(record, ctx)
        record["stage"] = _record_stage(record, assoc_procs)
        record["assoc_procs"] = assoc_procs
        records.append(record)

    for record in records:
        addr = record["address"]
        argc = record["argv"]
        state = record["status"]
        stage = record["stage"]
        if stage.name == BABYSIT_PR_STAGE:
            continue
        if _remote_control_children_busy(
            record, record.get("assoc_procs") or [], ctx
        ):
            items.append(f"busy: hc terminal {addr}: remote-control child running")
            continue
        if reaches_remote_control_subcommand(argc):
            if _remote_control_equals_argv(argc):
                continue
            items.append(
                f"busy: hc terminal {addr}: remote-control argv cannot be relaunched unchanged"
            )
            continue
        if record["chain_launch"]:
            launch_procs = _launch_procs_for_record(record, ctx)
            chain_records = _records_for_chain(record, launch_procs, ctx, records)
            chain_stage = _chain_stage(ctx, launch_procs, chain_records)
            if _chain_stage_busy(ctx, chain_stage, launch_procs, chain_records):
                items.append(
                    f"busy: hc terminal {addr}: {_chain_stage_reason(argc)}"
                )
            continue
        mode, _ = classify_argv(argc, record.get("program") or "")
        if mode == "print":
            items.append(f"busy: hc terminal {addr}: print job running: {' '.join(argc)}")
            continue
        if stage.name == GRILL_WITH_SPEC_STAGE:
            if state == "working":
                items.append(f"busy: hc terminal {addr}: working")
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
    ctx: ProcessContext, chain_terminals: list[dict[str, Any]]
) -> list[str]:
    items: list[str] = []
    if not ctx.procs:
        return items
    for proc in ctx.procs:
        if proc["host_pid"] <= 1 or not is_chain_launch_argv(proc["argv"]):
            continue
        host_pid = proc["host_pid"]
        paths = _chain_paths(proc["argv"])
        records = _records_for_launch(chain_terminals, ctx, host_pid, paths)
        if any(r["chain_launch"] for r in records):
            continue
        stage = _chain_stage(ctx, [proc], records)
        if _chain_stage_busy(ctx, stage, [proc], records):
            items.append(
                f"busy: process {proc['pid']}: {_chain_stage_reason(proc['args'])}"
            )
    return items


def _parse_time_ms(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            value = float(text)
        except ValueError:
            value = text
    if isinstance(value, (int, float)):
        if value != value:  # NaN
            return None
        seconds = value / 1000 if abs(value) > MS_THRESHOLD else value
        return int(seconds * 1000)
    if not isinstance(value, str):
        return None
    iso = value[:-1] + "+00:00" if value.endswith(("Z", "z")) else value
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
    procs, top_failure = _read_docker_top()
    ctx = _process_context(procs)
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
            hc_items, chain_terminals = _hc_busy(gets, ctx)
            items.extend(hc_items)
    if top_error:
        items.append(f"busy: {top_error}")
    elif top_failure is not None:
        items.append(f"busy: docker top failed: {top_failure}")
    else:
        try:
            items.extend(_top_chain_busy(ctx, chain_terminals))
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
