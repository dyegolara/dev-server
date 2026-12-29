#!/usr/bin/env python3
"""Shared data contract for the upgrade snapshot (agents.json).

Single owner of the snapshot document shape, the per-source row schema, the
source enum and the live-read mode vocabulary. Stdlib-only and imports no
upgrade modules, so every host module and the container-side watcher can
import it without a cycle.
"""
from __future__ import annotations

import re
import shlex
import sys
from typing import Any, NamedTuple

SOURCE_HC = "hc"
SOURCE_HC_SHELL = "hc_shell"
SOURCE_KEPLER = "kepler"
SOURCE_OTHER = "other"
SOURCES = (SOURCE_HC, SOURCE_HC_SHELL, SOURCE_KEPLER, SOURCE_OTHER)
HC_SOURCES = frozenset((SOURCE_HC, SOURCE_HC_SHELL))

LIVE_READ_LENIENT = "lenient"
LIVE_READ_STRICT = "strict"
LIVE_READ_STRICT_SKIP_ENDED = "strict-skip-ended"
LIVE_READ_MODES = (LIVE_READ_LENIENT, LIVE_READ_STRICT, LIVE_READ_STRICT_SKIP_ENDED)


class LiveReadMode(NamedTuple):
    name: str
    strict: bool
    skip_finished: bool


class LiveReadModeError(ValueError):
    """An unknown live-read mode name."""


_LIVE_READ_MODE_TABLE = {
    LIVE_READ_LENIENT: LiveReadMode(LIVE_READ_LENIENT, False, False),
    LIVE_READ_STRICT: LiveReadMode(LIVE_READ_STRICT, True, False),
    LIVE_READ_STRICT_SKIP_ENDED: LiveReadMode(LIVE_READ_STRICT_SKIP_ENDED, True, True),
}


def parse_live_read_mode(mode: str) -> LiveReadMode:
    """Validate a live-read mode name and return its strict/skip-ended flags."""
    entry = _LIVE_READ_MODE_TABLE.get(mode) if isinstance(mode, str) else None
    if entry is None:
        raise LiveReadModeError(f"unknown live read mode: '{mode}'")
    return entry


# Snapshot document: {container, stamp, counts, live_agents, agents}.
DOC_CONTAINER = "container"
DOC_STAMP = "stamp"
DOC_COUNTS = "counts"
DOC_LIVE_AGENTS = "live_agents"
DOC_AGENTS = "agents"
DOCUMENT_FIELDS = (DOC_CONTAINER, DOC_STAMP, DOC_COUNTS, DOC_LIVE_AGENTS, DOC_AGENTS)
COUNT_SHELLS = "shells"
COUNT_FIELDS = (SOURCE_KEPLER, SOURCE_HC, SOURCE_OTHER, COUNT_SHELLS)

# Row fields written by the snapshot builder, per source.
ROW_PID = "pid"
ROW_SOURCE = "source"
ROW_ADDRESS = "address"
ROW_NAME = "name"
ROW_CWD = "cwd"
ROW_ARGV = "argv"
ROW_LABELS = "labels"
ROW_RESUME_ID = "resume_id"
ROW_MODE = "mode"
ROW_STATUS = "status"
ROW_CREATED_MS = "created_ms"
ROW_SOURCES = "sources"
ROW_KEPLER_ID = "kepler_id"
ROW_KEPLER_LABEL = "kepler_label"
ROW_CHAIN_STAGE = "chain_stage"
ROW_CHAIN_LAUNCH_CHILD = "chain_launch_child"
ROW_HOST_PID = "host_pid"
ROW_LIVE_ADDRESS = "live_address"

_HC_ROW_FIELDS = (
    ROW_PID,
    ROW_SOURCE,
    ROW_ADDRESS,
    ROW_NAME,
    ROW_CWD,
    ROW_ARGV,
    ROW_LABELS,
    ROW_RESUME_ID,
    ROW_MODE,
    ROW_STATUS,
    ROW_CREATED_MS,
)
ROW_FIELDS: dict[str, tuple[str, ...]] = {
    SOURCE_HC: _HC_ROW_FIELDS,
    SOURCE_HC_SHELL: _HC_ROW_FIELDS,
    SOURCE_KEPLER: (
        ROW_PID,
        ROW_SOURCE,
        ROW_KEPLER_ID,
        ROW_NAME,
        ROW_CWD,
        ROW_ARGV,
        ROW_LABELS,
        ROW_RESUME_ID,
        ROW_MODE,
        ROW_KEPLER_LABEL,
    ),
    SOURCE_OTHER: (
        ROW_PID,
        ROW_HOST_PID,
        ROW_SOURCE,
        ROW_NAME,
        ROW_CWD,
        ROW_ARGV,
        ROW_LABELS,
        ROW_RESUME_ID,
        ROW_MODE,
    ),
}

# Revive phases of the hc revive, in launch order.
PHASE_REPO_SPACE = "repo-space"
PHASE_REST = "rest"
PHASE_ATTACH = "attach"
PHASES = (PHASE_REPO_SPACE, PHASE_REST, PHASE_ATTACH)

# `revive-sessions.sh` ends its output with the Kepler verdict `revived N/M`.
REVIVED_LINE_RE = re.compile(r"revived\s+(\d+)/(\d+)")
REVIVED_LINE_TEMPLATE = "revived {revived}/{total}"
# fallback-cmd exits this when the row has no snapshot-form fallback.
NO_FALLBACK_EXIT = 4

# Fields merge() fills on an existing row, and the field it adds to every row.
ROW_MERGE_FIELDS = (ROW_LABELS, ROW_ARGV, ROW_CWD, ROW_NAME, ROW_ADDRESS, ROW_KEPLER_ID)
ROW_MERGE_ADDED_FIELDS = (ROW_SOURCES,)

# Additions a later snapshot pass or the revive may put on a row. A row need
# not carry all its fields: tests hand-build minimal snapshot rows.
ROW_OPTIONAL_FIELDS: dict[str, tuple[str, ...]] = {
    SOURCE_HC: (
        ROW_SOURCES,
        ROW_KEPLER_ID,
        ROW_CHAIN_STAGE,
        ROW_CHAIN_LAUNCH_CHILD,
        ROW_LIVE_ADDRESS,
    ),
    SOURCE_HC_SHELL: (
        ROW_SOURCES,
        ROW_KEPLER_ID,
        ROW_CHAIN_STAGE,
        ROW_CHAIN_LAUNCH_CHILD,
        ROW_LIVE_ADDRESS,
    ),
    SOURCE_KEPLER: (ROW_SOURCES,),
    SOURCE_OTHER: (ROW_SOURCES,),
}


def hc_source(mode: str | None) -> str:
    """The hc row source for a classified terminal mode."""
    return SOURCE_HC_SHELL if mode == "shell" else SOURCE_HC


def is_hc_source(source: Any) -> bool:
    return source in HC_SOURCES


def is_kepler_source(source: Any) -> bool:
    return source == SOURCE_KEPLER


def is_other_source(source: Any) -> bool:
    return source == SOURCE_OTHER


def row_is_hc(row: dict[str, Any]) -> bool:
    return is_hc_source(row.get(ROW_SOURCE))


def row_is_hc_shell(row: dict[str, Any]) -> bool:
    return row.get(ROW_SOURCE) == SOURCE_HC_SHELL


def row_is_kepler(row: dict[str, Any]) -> bool:
    return is_kepler_source(row.get(ROW_SOURCE))


def row_is_other(row: dict[str, Any]) -> bool:
    return is_other_source(row.get(ROW_SOURCE))


def snapshot_agents(snapshot: Any) -> list[dict[str, Any]]:
    """The document's agent rows; [] when absent or null (minimal snapshots tolerated)."""
    if not isinstance(snapshot, dict):
        return []
    agents = snapshot.get(DOC_AGENTS)
    if agents is None:
        return []
    if not isinstance(agents, list):
        raise ValueError("snapshot agents must be a list")
    return agents


def validate_snapshot_document(snapshot: Any) -> bool:
    """A snapshot document is an object with an agents list; the other parts stay optional."""
    return isinstance(snapshot, dict) and isinstance(snapshot.get(DOC_AGENTS), list)


def snapshot_document(
    container: Any,
    stamp: Any,
    counts: dict[str, int],
    live_agents: int,
    agents: list[dict[str, Any]],
) -> dict[str, Any]:
    return {
        DOC_CONTAINER: container,
        DOC_STAMP: stamp,
        DOC_COUNTS: counts,
        DOC_LIVE_AGENTS: live_agents,
        DOC_AGENTS: agents,
    }


def validate_snapshot_row(row: Any) -> bool:
    """A row is a known source and carries only that source's schema fields; missing fields are allowed."""
    if not isinstance(row, dict):
        return False
    source = row.get(ROW_SOURCE)
    if source not in SOURCES:
        return False
    allowed = set(ROW_FIELDS[source]) | set(ROW_OPTIONAL_FIELDS[source])
    return all(key in allowed for key in row)


def hc_row(
    *,
    pid: Any,
    address: Any,
    name: Any,
    cwd: Any,
    argv: list[str],
    labels: dict[str, Any],
    resume_id: Any,
    mode: str,
    status: Any,
    created_ms: Any,
) -> dict[str, Any]:
    return {
        ROW_PID: pid,
        ROW_SOURCE: hc_source(mode),
        ROW_ADDRESS: address,
        ROW_NAME: name,
        ROW_CWD: cwd,
        ROW_ARGV: argv,
        ROW_LABELS: labels,
        ROW_RESUME_ID: resume_id,
        ROW_MODE: mode,
        ROW_STATUS: status,
        ROW_CREATED_MS: created_ms,
    }


def kepler_row(
    *,
    pid: Any,
    kepler_id: Any,
    name: Any,
    cwd: Any,
    argv: list[str],
    labels: dict[str, Any],
    resume_id: Any,
    mode: str,
    kepler_label: Any,
) -> dict[str, Any]:
    return {
        ROW_PID: pid,
        ROW_SOURCE: SOURCE_KEPLER,
        ROW_KEPLER_ID: kepler_id,
        ROW_NAME: name,
        ROW_CWD: cwd,
        ROW_ARGV: argv,
        ROW_LABELS: labels,
        ROW_RESUME_ID: resume_id,
        ROW_MODE: mode,
        ROW_KEPLER_LABEL: kepler_label,
    }


def other_row(
    *,
    pid: Any,
    host_pid: Any,
    name: Any,
    cwd: Any,
    argv: list[str],
    labels: dict[str, Any],
    resume_id: Any,
    mode: str,
) -> dict[str, Any]:
    return {
        ROW_PID: pid,
        ROW_HOST_PID: host_pid,
        ROW_SOURCE: SOURCE_OTHER,
        ROW_NAME: name,
        ROW_CWD: cwd,
        ROW_ARGV: argv,
        ROW_LABELS: labels,
        ROW_RESUME_ID: resume_id,
        ROW_MODE: mode,
    }


def format_revived_line(revived: int, total: int) -> str:
    return REVIVED_LINE_TEMPLATE.format(revived=revived, total=total)


def parse_revived_line(line: str) -> tuple[int, int] | None:
    """(revived, total) from a `revived N/M` line, or None when there is none."""
    match = REVIVED_LINE_RE.search(line or "")
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def _print_shell_vars() -> None:
    # Values the bash lib reads at load time instead of keeping its own copy.
    for name, value in (
        ("UPGRADE_LAUNCH_NO_FALLBACK", str(NO_FALLBACK_EXIT)),
        ("UPGRADE_PHASE_REPO_SPACE", PHASE_REPO_SPACE),
        ("UPGRADE_PHASE_REST", PHASE_REST),
        ("UPGRADE_PHASE_ATTACH", PHASE_ATTACH),
    ):
        print(f"{name}={shlex.quote(value)}")


def main(argv: list[str] | None = None) -> int:
    """CLI for the bash lib: shell vars, revive lines and live-read mode flags."""
    args = sys.argv[1:] if argv is None else argv
    if args and args[0] == "shell-vars":
        _print_shell_vars()
        return 0
    if len(args) == 2 and args[0] == "live-read-mode":
        try:
            read = parse_live_read_mode(args[1])
        except LiveReadModeError as e:
            print(str(e), file=sys.stderr)
            return 1
        print(f"{int(read.strict)} {int(read.skip_finished)}")
        return 0
    if args and args[0] == "revived-line" and len(args) == 3:
        print(format_revived_line(int(args[1]), int(args[2])))
        return 0
    if args and args[0] == "revived-ok" and len(args) >= 2:
        parsed = parse_revived_line(args[1])
        return 0 if parsed is not None and parsed[0] == parsed[1] else 1
    print(
        "usage: upgrade_contract.py shell-vars | live-read-mode <mode> | "
        "revived-line <revived> <total> | revived-ok <line>",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
