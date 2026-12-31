#!/usr/bin/env python3
"""One busy check for hc agents, chain stages and kepler-server sessions."""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_hc_shared import (  # noqa: E402
    chain_launch_paths as _chain_paths,
    classify_argv,
    is_babysit_pr_terminal,
    is_chain_launch_argv,
    terminal_argv,
)
from upgrade_snapshot import ProcessTree, _pid_int, docker_top_processes  # noqa: E402

FREE_HC_STATES = frozenset({"idle", "done"})
FREE_KEPLER_STATES = frozenset({"idle", "unread", "errored", "initialized"})


def _terminal_status_state(t: dict[str, Any]) -> str:
    raw = t.get("status")
    if raw is None:
        raw = (t.get("foreground") or {}).get("status")
    if isinstance(raw, dict):
        state = raw.get("state")
    elif isinstance(raw, str):
        state = raw
    else:
        state = None
    return "" if state is None else str(state).strip()


def _hc_busy(gets: dict[str, dict[str, Any]]) -> tuple[list[str], list[dict[str, Any]]]:
    items: list[str] = []
    chain_terminals: list[dict[str, Any]] = []
    for addr, t in gets.items():
        argc = terminal_argv(t)
        fg = t.get("foreground") or {}
        program = fg.get("name") or ""
        pid = _pid_int(fg.get("pid") or t.get("pid"))
        babysit = is_babysit_pr_terminal(t)
        if babysit:
            chain_terminals.append(
                {"pid": pid, "paths": _chain_paths(argc), "babysit": True}
            )
            continue
        if is_chain_launch_argv(argc):
            chain_terminals.append(
                {"pid": pid, "paths": _chain_paths(argc), "babysit": False}
            )
            items.append(f"busy: hc terminal {addr}: chain stage running: {' '.join(argc)}")
            continue
        mode, _ = classify_argv(argc, program)
        if mode == "print":
            items.append(f"busy: hc terminal {addr}: print job running: {' '.join(argc)}")
            continue
        if mode != "tui":
            continue
        state = _terminal_status_state(t)
        if state in FREE_HC_STATES:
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
    return items, chain_terminals


def _top_chain_busy(
    procs: list[dict[str, Any]], chain_terminals: list[dict[str, Any]]
) -> list[str]:
    items: list[str] = []
    if not procs:
        return items
    tree = ProcessTree(procs)
    exempt_pids = {ct["pid"] for ct in chain_terminals if ct["babysit"] and ct["pid"] is not None}
    exempt_paths: set[str] = set()
    hc_pids: set[int] = set()
    hc_paths: set[str] = set()
    for ct in chain_terminals:
        hc_paths.update(ct["paths"])
        if ct["pid"] is not None:
            hc_pids.add(ct["pid"])
        if ct["babysit"]:
            exempt_paths.update(ct["paths"])
    for proc in procs:
        if proc["host_pid"] <= 1 or not is_chain_launch_argv(proc["argv"]):
            continue
        paths = _chain_paths(proc["argv"])
        chain = set(tree.container_ancestors(host_pid=proc["host_pid"]))
        if exempt_pids.intersection(chain) or exempt_paths.intersection(paths):
            continue
        if hc_pids.intersection(chain) or hc_paths.intersection(paths):
            continue
        items.append(f"busy: process {proc['pid']}: chain stage running: {proc['args']}")
    return items


def _kepler_busy(raw: str) -> list[str]:
    try:
        rows = json.loads(raw)
    except json.JSONDecodeError:
        rows = None
    if not isinstance(rows, list) or not all(isinstance(s, dict) for s in rows):
        return ["busy: kepler-server: did not answer with a session list"]
    items: list[str] = []
    for session in rows:
        if not session.get("process"):
            continue
        state = session.get("state")
        state = state.strip() if isinstance(state, str) else state
        sid = session.get("id") or "?"
        if state in FREE_KEPLER_STATES:
            continue
        if state == "running":
            reason = "running"
        elif state == "spawning":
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
