#!/usr/bin/env python3
"""Shared data contract for the upgrade snapshot (agents.json) and hc resume record.

Single owner of the snapshot document shape, the per-source row schema, the
source enum and the resume-record row schema. Stdlib-only and imports no
upgrade modules, so every host module and the container-side watcher can
import it without a cycle.
"""
from __future__ import annotations

from typing import Any

SOURCE_HC = "hc"
SOURCE_HC_SHELL = "hc_shell"
SOURCE_KEPLER = "kepler"
SOURCE_OTHER = "other"
SOURCES = (SOURCE_HC, SOURCE_HC_SHELL, SOURCE_KEPLER, SOURCE_OTHER)
HC_SOURCES = frozenset((SOURCE_HC, SOURCE_HC_SHELL))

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


# Resume-record row schema (ADR-0019). The jq writer emits address, agent,
# cwd and argv, plus session_id for agent rows and optional labels/name.
# Shell rows carry no session_id; legacy rows may omit labels.
RECORD_ADDRESS = "address"
RECORD_AGENT = "agent"
RECORD_SESSION_ID = "session_id"
RECORD_CWD = "cwd"
RECORD_ARGV = "argv"
RECORD_LABELS = "labels"
RECORD_NAME = "name"
RECORD_SHELL = "shell"

RECORD_REQUIRED_FIELDS = (RECORD_ADDRESS, RECORD_AGENT, RECORD_CWD, RECORD_ARGV)
RECORD_OPTIONAL_FIELDS = (RECORD_SESSION_ID, RECORD_LABELS, RECORD_NAME)
RECORD_SHELL_OPTIONAL_FIELDS = (RECORD_LABELS, RECORD_NAME)
RECORD_FIELDS: dict[str, tuple[str, ...]] = {
    "agent": RECORD_REQUIRED_FIELDS + RECORD_OPTIONAL_FIELDS,
    RECORD_SHELL: RECORD_REQUIRED_FIELDS + RECORD_SHELL_OPTIONAL_FIELDS,
}
RECORD_LABEL_FIELDS = ("herdr.space", "herdr.tab")


def record_labels(row: Any) -> dict[str, str]:
    """The row's labels limited to the two record schema Herdr keys."""
    if not isinstance(row, dict):
        return {}
    raw = row.get(RECORD_LABELS)
    if not isinstance(raw, dict):
        return {}
    return {str(k): str(v) for k, v in raw.items() if k in RECORD_LABEL_FIELDS}


def validate_record_row(row: Any) -> bool:
    """A record row carries its kind's fields and shapes; optional fields may be absent.

    Agent rows may have session_id; shell rows have none. Labels and name are
    optional (legacy rows may omit labels), and labels hold only the two Herdr keys.
    """
    if not isinstance(row, dict):
        return False
    agent = row.get(RECORD_AGENT)
    if not isinstance(agent, str) or not agent:
        return False
    kind = RECORD_SHELL if agent == RECORD_SHELL else "agent"
    if any(field not in row for field in RECORD_REQUIRED_FIELDS):
        return False
    if any(field not in RECORD_FIELDS[kind] for field in row):
        return False
    if not isinstance(row[RECORD_ADDRESS], str) or not isinstance(row[RECORD_CWD], str):
        return False
    argv = row[RECORD_ARGV]
    if not isinstance(argv, list) or not all(isinstance(arg, str) for arg in argv):
        return False
    if RECORD_SESSION_ID in row and (
        kind == RECORD_SHELL or not isinstance(row[RECORD_SESSION_ID], str)
    ):
        return False
    if RECORD_NAME in row and not isinstance(row[RECORD_NAME], str):
        return False
    if RECORD_LABELS in row:
        labels = row[RECORD_LABELS]
        if not isinstance(labels, dict):
            return False
        if any(key not in RECORD_LABEL_FIELDS for key in labels):
            return False
    return True


def parse_record_row(row: Any) -> dict[str, Any]:
    """Read a record row into canonical schema fields with safe defaults.

    Tolerates legacy rows missing labels, shell/prompt rows without session_id
    and old rows carrying the session id under resume_id.
    """
    if not isinstance(row, dict):
        raise ValueError("resume-record row must be an object")
    return {
        RECORD_ADDRESS: row.get(RECORD_ADDRESS) or "",
        RECORD_AGENT: row.get(RECORD_AGENT) or "",
        RECORD_SESSION_ID: row.get(RECORD_SESSION_ID) or row.get(ROW_RESUME_ID) or None,
        RECORD_CWD: row.get(RECORD_CWD) or "",
        RECORD_ARGV: list(row.get(RECORD_ARGV) or []),
        RECORD_LABELS: record_labels(row),
        RECORD_NAME: row.get(RECORD_NAME) or "",
    }
