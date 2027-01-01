#!/usr/bin/env python3
"""Revive, Herdr layout, and N/N verification for upgrade-instance.sh."""
from __future__ import annotations

import copy
import json
import os
import shlex
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any, Callable, Literal, NamedTuple, NoReturn

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_contract import (  # noqa: E402
    DOC_AGENTS,
    NO_FALLBACK_EXIT,
    PHASE_ATTACH,
    PHASE_REPO_SPACE,
    RECORD_ADDRESS,
    RECORD_AGENT,
    RECORD_ARGV,
    RECORD_CWD,
    RECORD_LABELS,
    RECORD_NAME,
    RECORD_SESSION_ID,
    RECORD_SHELL,
    REPORT_TERMINALS,
    ROW_ADDRESS,
    ROW_ARGV,
    ROW_CWD,
    ROW_KEPLER_ID,
    ROW_LABELS,
    ROW_LIVE_ADDRESS,
    ROW_MODE,
    ROW_NAME,
    ROW_PID,
    parse_revived_line,
    row_is_hc,
    row_is_hc_shell,
    row_is_kepler,
    snapshot_agents,
)
from upgrade_hc_shared import (  # noqa: E402
    AGENTS,
    MATCH_LABELS,
    LaunchArgvError,
    RowSpecificity,
    assign_herdr_labels,
    basename_cmd,
    effective_agent_name,
    is_chain_stage_entry,
    is_shell_name,
    labels_from_terminal,
    launch_argv,
    launch_argv_plan,
    launch_block_reason,
    match_row_to_live,
    parse_resume,
    prepare_hc_run_argv,
    resume_row_as_agent,
    row_resume_id,
    row_specificity,
    sp_id,
    terminal_argv,
    terminal_cwd,
    terminal_mode,
)
from upgrade_layout_doc import (  # noqa: E402
    DocRpc,
    LayoutDoc,
    document_tab_of,
    hc_connect_rpc,
    layout_space_mismatches,
    remap_and_write,
    remap_layout,
    written_doc,
)
from upgrade_snapshot import load_live_gets  # noqa: E402
from hc_resume_watcher import foreground_agent  # noqa: E402
import upgrade_plan as plan_lib  # noqa: E402


def load_layout(path: str | None) -> LayoutDoc | None:
    """The herdr-layout.json at path; None when there is no path or file (the
    snapshot could not read the document), it does not parse, or its value is null."""
    try:
        with open(path or "", encoding="utf-8") as f:
            return written_doc(json.load(f))
    except (OSError, ValueError):
        return None


# Options of `hc attach`, pinned from `hc attach --help`: --json, --observe
# and -h/--help are flags; --history <HISTORY> is the only value-taking option.
ATTACH_FLAG_OPTIONS = frozenset({"--json", "--observe", "-h", "--help"})
# Source: `hc attach --help`. A new value-taking option in hc's CLI must be
# added here (and pinned in test-upgrade-instance.sh) or target parsing fails
# loudly instead of taking its value for the target.
ATTACH_VALUE_OPTIONS = frozenset({"--history"})
KIND_HC_RUN = "hc_run"
KIND_NOT_LIVE = "not_live"
KIND_MISSING_TARGET = "missing_target"
KIND_UNPARSEABLE_ATTACH = "unparseable_attach"
KIND_MISSING_PLAN_ENTRY = "missing_plan_entry"
KIND_NO_ADDRESS = "no_address"
KIND_NO_ARGV = "no_argv"
KIND_BUILDER_ERROR = "builder_error"
KIND_LIVE_REFRESH = "live_refresh"
# Revive error kinds whose error field is the MISSING reason as written;
# every other kind is reported as an hc run failure.
RAW_REASON_KINDS = frozenset({
    KIND_NOT_LIVE,
    KIND_MISSING_TARGET,
    KIND_UNPARSEABLE_ATTACH,
    KIND_MISSING_PLAN_ENTRY,
    KIND_NO_ADDRESS,
    KIND_NO_ARGV,
    KIND_BUILDER_ERROR,
    KIND_LIVE_REFRESH,
})
NOT_LIVE_REASON = "exited right after relaunch"
NO_ADDRESS_REASON = "hc run exited 0 without a parseable address"
NO_ARGV_REASON = "launch argv builder produced no argv"
LIVE_REFRESH_REASON = "live-list refresh failed"


class AttachInfo(NamedTuple):
    expected_argv: list[str]
    missing_target: str | None
    error: str | None = None


ResolvedKind = Literal["error", "none", "passthrough", "address", "name", "missing"]


class ResolvedTarget(NamedTuple):
    """An attach row's target resolved once for ordering and expected argv.

    kind is a ResolvedKind: "error" (unparseable argv), "none" (no target),
    "passthrough" (`machine/`-style target stays as written), "address"
    (snapshot address resolved to the row in row_indices), "name" (local
    terminal name with candidate rows in row_indices), or "missing" (matched
    nothing).
    """

    kind: ResolvedKind
    target_index: int | None = None
    target: str | None = None
    row_indices: tuple[int, ...] = ()
    error: str | None = None


def is_attach_argv(argv: list[str]) -> bool:
    return len(argv) >= 2 and basename_cmd(argv) == "hc" and argv[1] == "attach"


def is_attach_row(row: dict[str, Any]) -> bool:
    return is_attach_argv(row.get(ROW_ARGV) or [])


def attach_target_index(argv: list[str]) -> int | None:
    """Index of the target argument of `hc attach [OPTIONS] [TERMINAL]`."""
    if not is_attach_argv(argv):
        return None
    i = 2
    while i < len(argv):
        a = argv[i]
        if a == "--":
            return i + 1 if i + 1 < len(argv) else None
        if a in ATTACH_VALUE_OPTIONS:
            i += 2
            continue
        if "=" in a and a.split("=", 1)[0] in ATTACH_VALUE_OPTIONS:
            i += 1
            continue
        if a.startswith("-") and a != "-":
            if a not in ATTACH_FLAG_OPTIONS:
                raise ValueError(
                    f"unknown hc attach option {a!r}; update the option sets from `hc attach --help`"
                )
            i += 1
            continue
        return i
    return None


class AttachGraph:
    """Attach row targets and ordering within one snapshot row list."""

    def __init__(self, rows: list[dict[str, Any]]):
        self.rows = rows
        self.addr_idx: dict[str, int] = {}
        self.name_idx: dict[str, list[int]] = defaultdict(list)
        for i, r in enumerate(rows):
            a = r.get(ROW_ADDRESS)
            if a:
                self.addr_idx[str(a)] = i
            n = r.get(ROW_NAME)
            if n:
                self.name_idx[str(n)].append(i)
        # An unparseable attach argv degrades that row, not the whole plan.
        # attach_target_index itself still raises loudly for unknown options.
        self.errors: dict[int, str] = {}
        for i, r in enumerate(rows):
            if not is_attach_row(r):
                continue
            try:
                attach_target_index(r.get(ROW_ARGV) or [])
            except ValueError as e:
                self.errors[i] = str(e)

    def attach_indices(self) -> set[int]:
        return {i for i, r in enumerate(self.rows) if is_attach_row(r)}

    def resolve_target(self, i: int) -> ResolvedTarget:
        """Resolve row i's attach target through the cascade both callers share."""
        if i in self.errors:
            return ResolvedTarget("error", error=self.errors[i])
        argv = self.rows[i].get(ROW_ARGV) or []
        ti = attach_target_index(argv)
        if ti is None:
            return ResolvedTarget("none")
        target = str(argv[ti])
        if "/" in target:
            return ResolvedTarget("passthrough", target_index=ti, target=target)
        if target in self.addr_idx:
            return ResolvedTarget(
                "address",
                target_index=ti,
                target=target,
                row_indices=(self.addr_idx[target],),
            )
        name_rows = self.name_idx.get(target, [])
        if name_rows:
            return ResolvedTarget(
                "name", target_index=ti, target=target, row_indices=tuple(name_rows)
            )
        return ResolvedTarget("missing", target_index=ti, target=target)

    def deps(self, i: int, attach_idx: set[int]) -> set[int]:
        """Indices of the other attach rows row i points at."""
        resolved = self.resolve_target(i)
        return {j for j in resolved.row_indices if j in attach_idx and j != i}

    def deps_for(self, indices: set[int]) -> dict[int, set[int]]:
        return {i: self.deps(i, indices) for i in indices}

    def attach_info(self, i: int, found: dict[int, str]) -> AttachInfo:
        """Expected argv and missing target for attach row i given matched live addresses."""
        argv = list(self.rows[i].get(ROW_ARGV) or [])
        resolved = self.resolve_target(i)
        if resolved.kind == "error":
            return AttachInfo(expected_argv=argv, missing_target=None, error=resolved.error)
        if resolved.kind == "address":
            live = found.get(resolved.row_indices[0])
            ti = resolved.target_index
            if live and ti is not None:
                expected = list(argv)
                expected[ti] = live
                return AttachInfo(expected_argv=expected, missing_target=None)
            return AttachInfo(expected_argv=argv, missing_target=resolved.target)
        if resolved.kind == "name":
            if any(found.get(j) for j in resolved.row_indices):
                return AttachInfo(expected_argv=argv, missing_target=None)
            return AttachInfo(expected_argv=argv, missing_target=resolved.target)
        if resolved.kind == "missing":
            return AttachInfo(expected_argv=argv, missing_target=resolved.target)
        return AttachInfo(expected_argv=argv, missing_target=None)


def ordered_indices(
    indices: set[int],
    deps: dict[int, set[int]],
    key: Callable[[int], Any],
    *,
    reverse: bool = False,
) -> list[int]:
    """Topological order; ready rows layer by key, a cycle falls back to index order."""
    pending = set(indices)
    processed: set[int] = set()
    out: list[int] = []
    while pending:
        ready = [i for i in pending if deps.get(i, set()) <= processed]
        if ready:
            ready.sort(key=key, reverse=reverse)
        else:
            ready = sorted(pending)
        for i in ready:
            if i not in pending:
                continue
            pending.discard(i)
            processed.add(i)
            out.append(i)
    return out


def match_terminal(
    live_gets: dict[str, dict],
    snap: dict[str, Any],
    *,
    check_labels: bool | None = None,
) -> str | None:
    """Live address for a snapshot row under the shared same-session identity rule."""
    return match_row_to_live(live_gets, snap, check_labels=check_labels)


def revive_match(live_gets: dict[str, dict], row: dict[str, Any]) -> str | None:
    """The revive matches with the same identity rule as N/N and the layout map."""
    return match_terminal(live_gets, row)


def _report_term_to_get_body(term: dict[str, Any]) -> dict[str, Any]:
    argv = list(term.get(ROW_ARGV) or [])
    cwd = term.get(ROW_CWD) or ""
    base = basename_cmd(argv) if argv else ""
    return {
        "address": term.get(ROW_ADDRESS),
        "name": term.get(ROW_NAME) or "",
        "cwd": cwd,
        "labels": term.get(ROW_LABELS) or {},
        "foreground": {"argv": argv, "cwd": cwd, "name": base or "bash"},
    }


def _live_labels_required_in_snap(snap_labels: dict[str, Any], live_labels: dict[str, str]) -> bool:
    sl = snap_labels if isinstance(snap_labels, dict) else {}
    for key in MATCH_LABELS:
        live_val = live_labels.get(key)
        if not live_val:
            continue
        if str(sl.get(key, "")) != str(live_val):
            return False
    return True


def _snapshot_row_for_live_term(agents: list[dict[str, Any]], term: dict[str, Any]) -> dict[str, Any] | None:
    addr = term.get(ROW_ADDRESS)
    if addr:
        for row in agents:
            if row.get(ROW_ADDRESS) == addr:
                return row
    live_gets = {str(addr): _report_term_to_get_body(term)} if addr else {}
    if not live_gets:
        return None
    for row in agents:
        if match_terminal(live_gets, row, check_labels=False):
            return row
    return None


def snapshot_covers_live_labels(snap: dict[str, Any], report: dict[str, Any]) -> bool:
    """A fresh full snapshot must carry every Herdr label the live terminals have."""
    agents = [a for a in snapshot_agents(snap) if row_is_hc(a)]
    for term in report.get(REPORT_TERMINALS) or []:
        live_lb = labels_from_terminal(term)
        if not any(live_lb.get(k) for k in MATCH_LABELS):
            continue
        row = _snapshot_row_for_live_term(agents, term)
        if not row or not _live_labels_required_in_snap(row.get(ROW_LABELS) or {}, live_lb):
            return False
    return True


def match_attach_row(
    live_gets: dict[str, dict],
    row: dict[str, Any],
    detail: AttachInfo,
    used: set[str],
    match: Callable[[dict[str, dict], dict[str, Any]], str | None],
) -> str | None:
    """Live address for an attach row matched at its rewritten target address."""
    if detail.missing_target is not None or detail.error is not None:
        return None
    trial = dict(row)
    trial[ROW_ARGV] = detail.expected_argv
    return match({a: t for a, t in live_gets.items() if a not in used}, trial)


def match_snapshot_rows(
    live_gets: dict[str, dict],
    rows: list[dict[str, Any]],
    match: Callable[[dict[str, dict], dict[str, Any]], str | None],
    *,
    graph: AttachGraph | None = None,
) -> dict[int, str]:
    """{row index: live address}.

    One live terminal per row. Rows with a resume id, then rows with more Herdr
    labels, then rows the revive launches unchanged claim first, so a looser row
    does not take the terminal a stricter row needs. Attach rows are matched
    against the rewritten target address and require their local target to be
    matched too; attach rows resolve in target order for that resolution.
    """
    def specificity(i: int) -> RowSpecificity:
        return row_specificity(rows[i])

    graph = graph or AttachGraph(rows)
    attach_idx = graph.attach_indices()
    claimed: set[str] = set()
    found: dict[int, str] = {}
    for i in sorted((j for j in range(len(rows)) if j not in attach_idx), key=specificity, reverse=True):
        addr = match({a: t for a, t in live_gets.items() if a not in claimed}, rows[i])
        if addr:
            claimed.add(addr)
            found[i] = addr

    deps = graph.deps_for(attach_idx)
    for i in ordered_indices(
        attach_idx,
        deps,
        key=lambda i: (*specificity(i), -i),
        reverse=True,
    ):
        detail = graph.attach_info(i, found)
        addr = match_attach_row(live_gets, rows[i], detail, claimed, match)
        if addr:
            claimed.add(addr)
            found[i] = addr
    return found


class AttachPlan:
    """Attach-phase plan: revived rows, attach graph, matched live addresses and launch order."""

    def __init__(
        self,
        rows: list[dict[str, Any]],
        *,
        graph: AttachGraph | None = None,
        found: dict[int, str] | None = None,
        order: list[int] | None = None,
        pending: list[int] | None = None,
    ):
        self.rows = rows
        self.graph = graph or AttachGraph(rows)
        self.found = dict(found or {})
        self.order = list(order or [])
        self.pending = list(pending or [])

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> AttachPlan:
        rows = list(data.get("rows") or [])
        return cls(
            rows,
            found={int(k): str(v) for k, v in (data.get("found") or {}).items()},
            order=[int(i) for i in (data.get("order") or [])],
            pending=[i for i in (data.get("pending") or []) if isinstance(i, int)],
        )

    def to_dict(self) -> dict[str, Any]:
        return {
            "rows": self.rows,
            "found": {str(k): v for k, v in self.found.items()},
            "order": list(self.order),
            "pending": list(self.pending),
        }

    @classmethod
    def load(cls, path: str) -> AttachPlan:
        with open(path, encoding="utf-8") as f:
            return cls.from_dict(json.load(f))

    def save(self, path: str) -> None:
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.to_dict(), f)
        os.replace(tmp, path)

    def add_pending(self, i: int, path: str) -> None:
        """Record a pending index once and save the plan for attach-sync."""
        if i not in self.pending:
            self.pending.append(i)
        self.save(path)

    def attach_info(self, i: int) -> AttachInfo:
        return self.graph.attach_info(i, self.found)

    def target_awaits_sync(self, i: int, launched: list[dict[str, Any]]) -> bool:
        """Row i's target launched, but no live list was read since then.

        A pending target absent from launched failed its own launch.
        """
        addresses = {str((rec.get("row") or {}).get(ROW_ADDRESS)) for rec in launched}
        return any(
            j in self.pending and str(self.rows[j].get(ROW_ADDRESS)) in addresses
            for j in self.graph.resolve_target(i).row_indices
        )


def attach_phase_plan(snap: dict[str, Any], live_gets: dict[str, dict]) -> AttachPlan:
    """One attach-phase plan: revived rows, attach graph, matching and launch order."""
    revived = [a for a in snapshot_agents(snap) if is_revived_by_hc(a)]
    graph = AttachGraph(revived)
    found = match_snapshot_rows(live_gets, revived, match_terminal, graph=graph)
    attach_idx = graph.attach_indices()
    deps = graph.deps_for(attach_idx)
    order = ordered_indices(attach_idx, deps, lambda i: i)
    return AttachPlan(revived, graph=graph, found=found, order=order)


def _load_live_dict(live_path: str) -> dict[str, Any]:
    """Live gets map from a JSON file; a non-object body reads as empty."""
    with open(live_path, encoding="utf-8") as f:
        live = json.load(f)
    return live if isinstance(live, dict) else {}


def sync_attach_plan(plan_path: str, live_path: str) -> None:
    """Match attach rows launched since the last refresh against the live list."""
    plan = AttachPlan.load(plan_path)
    if not plan.pending:
        return
    live_gets = _load_live_dict(live_path)
    used = set(plan.found.values())
    for i in plan.pending:
        if not 0 <= i < len(plan.rows):
            continue
        detail = plan.attach_info(i)
        addr = match_attach_row(live_gets, plan.rows[i], detail, used, match_terminal)
        if addr:
            plan.found[i] = addr
            used.add(addr)
    plan.pending = []
    plan.save(plan_path)


def is_chain_stage_row(row: dict[str, Any]) -> bool:
    return is_chain_stage_entry(row)


def is_revived_by_hc(row: dict[str, Any]) -> bool:
    return (
        row_is_hc(row)
        and row.get(ROW_MODE) != "print"
        and not is_chain_stage_row(row)
    )


def is_deploy_excluded_shell(agent: dict[str, Any]) -> bool:
    """Plain hc shells with no Herdr labels: deploy N/N never reports them missing."""
    if not row_is_hc_shell(agent):
        return False
    lb = agent.get(ROW_LABELS) or {}
    if not isinstance(lb, dict):
        return True
    return not lb.get("herdr.space") and not lb.get("herdr.tab")


def nn_matches(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    acked_print: bool,
) -> tuple[list[dict], dict[int, str]]:
    """The N/N rows and {row index: live address}: the one matching the verifier and the layout map share."""
    expected = []
    for a in snapshot_agents(before):
        # Kepler rows are verified by the Kepler revive's own `revived N/M`.
        if row_is_kepler(a):
            continue
        # A chain stage is unrevivable end to end and is never required back.
        if is_chain_stage_row(a):
            continue
        if a.get(ROW_MODE) == "print" and not acked_print:
            continue
        expected.append(a)
    return expected, match_snapshot_rows(live_gets, expected, match_terminal)


def verify_nn(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    acked_print: bool,
    *,
    deploy_manual: bool = False,
) -> tuple[bool, list[dict]]:
    expected, found = nn_matches(before, live_gets, acked_print)
    # An excluded shell still takes part in matching: an attach row may point at it.
    missing = [
        a
        for i, a in enumerate(expected)
        if i not in found and not (deploy_manual and is_deploy_excluded_shell(a))
    ]
    return not missing, missing


def _row_base_key(row: dict[str, Any]) -> tuple[str, ...]:
    return plan_lib.item_key(plan_lib.entry_item(row))


def _approved_loss_rows(
    rows: list[dict[str, Any]], loss_items: list[dict[str, Any]]
) -> tuple[dict[int, dict[str, Any]], set[int]]:
    """Snapshot rows that are approved losses and their folded chain descendants."""
    primary: dict[int, dict[str, Any]] = {}
    used: set[int] = set()
    for item in loss_items:
        if item.get("kind") == "file":
            continue
        key = plan_lib.item_key(item)
        for i, row in enumerate(rows):
            if i in used:
                continue
            if _row_base_key(row) == key:
                used.add(i)
                primary[i] = item
                break
    stage_by_pid: dict[int, int] = {}
    for i, item in primary.items():
        row = rows[i]
        if item.get("kind") == "chain stage" and row_is_hc(row):
            try:
                stage_by_pid[int(row.get(ROW_PID))] = i
            except (TypeError, ValueError):
                continue
    folded = {
        i for i in plan_lib.fold_chain_descendants(rows, stage_by_pid) if i not in primary
    }
    return primary, folded


def _approved_nn_matches(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    loss_items: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], dict[int, str], list[dict[str, Any]], list[dict[str, Any]]]:
    agents = list(snapshot_agents(before))
    loss_map, folded = _approved_loss_rows(agents, loss_items)
    expected: list[dict[str, Any]] = []
    loss_rows: list[dict[str, Any]] = []
    loss_items_by_row: list[dict[str, Any]] = []
    for i, row in enumerate(agents):
        if row_is_kepler(row):
            continue
        if i in loss_map:
            loss_rows.append(row)
            loss_items_by_row.append(loss_map[i])
            continue
        if i in folded:
            continue
        expected.append(row)
    found = match_snapshot_rows(live_gets, expected, match_terminal) if expected else {}
    return expected, found, loss_rows, loss_items_by_row


def _kepler_csv_ids(path: str) -> set[str]:
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError:
        return set()
    ids: set[str] = set()
    for line in lines[1:]:
        if line.strip():
            ids.add(line.split(",", 1)[0])
    return ids


def _kepler_result_all_back(path: str) -> set[str] | None:
    if not path:
        return None
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or not isinstance(data.get("all_back"), list):
        return None
    return {str(x) for x in data["all_back"]}


def _kepler_fallback_verdict(
    csv_ids: set[str], expected_ids: set[str], approved_ids: set[str], line: str
) -> tuple[bool, set[str]]:
    # Without the id report (a test revive script), counts alone cannot tell an
    # approved loss from a real one: a shortfall with expected sessions stays 40.
    parsed = parse_revived_line(line or "")
    if parsed is None:
        return False, set(approved_ids)
    revived, total = parsed
    approved_in_csv = approved_ids & csv_ids
    if total >= len(csv_ids) and revived >= len(csv_ids):
        return True, set()
    if not expected_ids:
        return True, set(approved_in_csv)
    if total == len(expected_ids) and revived == total:
        return True, set(approved_ids)
    return False, set(approved_in_csv)


def verify_final(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    approved: dict[str, Any],
    final_plan: dict[str, Any],
    *,
    kepler_csv_path: str = "",
    kepler_result_path: str = "",
    kepler_revived_line: str = "",
) -> dict[str, Any]:
    """Final N/N and Kepler count with approved losses taken out of the expected set."""
    loss_items = plan_lib.approved_loss_items(approved, final_plan)
    expected, found, loss_rows, loss_items_by_row = _approved_nn_matches(
        before, live_gets, loss_items
    )
    missing = [row for i, row in enumerate(expected) if i not in found]
    claimed = set(found.values())
    leftover = {a: t for a, t in live_gets.items() if a not in claimed}
    loss_found = match_snapshot_rows(leftover, loss_rows, match_terminal) if loss_rows else {}
    hc_not_back = [loss_items_by_row[i] for i in range(len(loss_rows)) if i not in loss_found]

    kepler_items = [
        it for it in loss_items if it.get("kind") == "Kepler session" and it.get("id")
    ]
    csv_ids = _kepler_csv_ids(kepler_csv_path)
    approved_ids = {str(it["id"]) for it in kepler_items}
    expected_ids = {i for i in csv_ids if i not in approved_ids}
    missing_kepler_ids: set[str] = set()
    if not csv_ids:
        kepler_ok = True
        kepler_not_back = set(approved_ids)
    else:
        all_back = _kepler_result_all_back(kepler_result_path)
        if all_back is not None:
            missing_kepler_ids = expected_ids - all_back
            kepler_ok = not missing_kepler_ids
            kepler_not_back = approved_ids - all_back
        else:
            kepler_ok, kepler_not_back = _kepler_fallback_verdict(
                csv_ids, expected_ids, approved_ids, kepler_revived_line
            )
            parsed = parse_revived_line(kepler_revived_line or "")
            if parsed and parsed[0] == 0:
                missing_kepler_ids = set(expected_ids)
    kepler_rows = {
        str(row.get(ROW_KEPLER_ID)): row
        for row in snapshot_agents(before)
        if row_is_kepler(row)
        and row.get(ROW_KEPLER_ID) is not None
        and str(row.get(ROW_KEPLER_ID)) != ""
    }
    missing_kepler: list[dict[str, Any]] = []
    for kid in sorted(missing_kepler_ids):
        row = kepler_rows.get(kid)
        if row is not None:
            item = plan_lib.base_item(row, "Kepler session", kid)
        else:
            item = {"kind": "Kepler session", "id": kid, "agent": None, "name": None, "folder": None}
        missing_kepler.append(item)
    kepler_losses = [it for it in kepler_items if str(it.get("id")) in kepler_not_back]
    approved_losses = sorted(
        [it for it in hc_not_back + kepler_losses if it.get("kind") != "file"],
        key=plan_lib.item_key,
    )
    nn_ok = not missing
    return {
        "ok": nn_ok and kepler_ok,
        "nn_ok": nn_ok,
        "kepler_ok": kepler_ok,
        "missing": missing,
        "missing_kepler": missing_kepler,
        "approved_losses": approved_losses,
        "approved_losses_line": plan_lib.format_approved_losses(approved_losses),
    }


def approved_loss_items_from_env() -> list[dict[str, Any]] | None:
    approved_path = os.environ.get("UPGRADE_APPROVED_PLAN_FILE", "")
    final_path = os.environ.get("UPGRADE_FINAL_PLAN_FILE", "")
    if not approved_path or not final_path:
        return None
    try:
        with open(approved_path, encoding="utf-8") as f:
            approved = json.load(f)
        with open(final_path, encoding="utf-8") as f:
            final_plan = json.load(f)
    except (OSError, ValueError):
        return None
    try:
        return plan_lib.approved_loss_items(approved, final_plan)
    except Exception:  # noqa: BLE001 - a bad plan leaves the N/N to verify-nn
        return None


def revive_address_map(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    acked_print: bool,
    loss_items: list[dict[str, Any]] | None = None,
) -> dict[str, str]:
    """Snapshot address -> live address for every row the N/N verifier finds back."""
    if loss_items is not None:
        expected, found, _, _ = _approved_nn_matches(before, live_gets, loss_items)
    else:
        expected, found = nn_matches(before, live_gets, acked_print)
    return {str(expected[i][ROW_ADDRESS]): addr for i, addr in found.items() if expected[i].get(ROW_ADDRESS)}


REKEY_ADDRESS_PREFIX = "preupgrade-"


def rekey_resume_record(record: dict[str, Any]) -> dict[str, Any]:
    """Give every record row a unique address the new core cannot hand out.

    Only the address changes; every other field of the row is kept.
    """
    if not isinstance(record, dict) or not isinstance(record.get("rows"), list):
        raise ValueError("resume record has no rows list")
    seen: set[str] = set()
    rows: list[dict[str, Any]] = []
    for i, row in enumerate(record["rows"]):
        if not isinstance(row, dict):
            raise ValueError("resume record row is not an object")
        old = row.get(RECORD_ADDRESS)
        base = REKEY_ADDRESS_PREFIX + (
            str(old) if old not in (None, "") else f"row-{i}"
        )
        addr = base
        n = 1
        while addr in seen:
            addr = f"{base}-{n}"
            n += 1
        seen.add(addr)
        new_row = dict(row)
        new_row[RECORD_ADDRESS] = addr
        rows.append(new_row)
    result = dict(record)
    result["rows"] = rows
    return result


def record_row_for_terminal(addr: str, terminal: dict[str, Any]) -> dict[str, Any] | None:
    """One resume-record row for a live terminal, using the watcher's row shapes."""
    labels = {
        k: str(v)
        for k, v in labels_from_terminal(terminal).items()
        if k in MATCH_LABELS
    }
    raw_name = terminal.get(ROW_NAME)
    name = raw_name if isinstance(raw_name, str) else ""
    found = foreground_agent(terminal)
    if found is not None:
        row: dict[str, Any] = {
            RECORD_ADDRESS: addr,
            RECORD_AGENT: found[RECORD_AGENT],
            RECORD_SESSION_ID: found[RECORD_SESSION_ID],
            RECORD_CWD: found[RECORD_CWD],
            RECORD_ARGV: found[RECORD_ARGV],
        }
    else:
        if "herdr.space" not in labels:
            return None
        fg = terminal.get("foreground")
        fg_name = ""
        if isinstance(fg, dict) and isinstance(fg.get(ROW_NAME), str):
            fg_name = fg[ROW_NAME]
        if not fg_name:
            top_argv = terminal.get(ROW_ARGV)
            first = top_argv[0] if isinstance(top_argv, list) and top_argv else "bash"
            fg_name = basename_cmd([str(first)])
        if not is_shell_name(fg_name):
            return None
        if isinstance(fg, dict):
            argv = fg.get(ROW_ARGV) if isinstance(fg.get(ROW_ARGV), list) else ["bash"]
            cwd = fg.get(ROW_CWD) if isinstance(fg.get(ROW_CWD), str) else (
                terminal.get(ROW_CWD) if isinstance(terminal.get(ROW_CWD), str) else ""
            )
        else:
            argv = terminal.get(ROW_ARGV) if isinstance(terminal.get(ROW_ARGV), list) else ["bash"]
            cwd = terminal.get(ROW_CWD) if isinstance(terminal.get(ROW_CWD), str) else ""
        row = {
            RECORD_ADDRESS: addr,
            RECORD_AGENT: RECORD_SHELL,
            RECORD_CWD: cwd,
            RECORD_ARGV: list(argv),
        }
    if labels:
        row[RECORD_LABELS] = labels
    if name:
        row[RECORD_NAME] = name
    return row


def rewrite_resume_record(
    snap: dict[str, Any],
    live_gets: dict[str, dict[str, Any]],
    nn: dict[str, Any],
    old_record: dict[str, Any],
) -> dict[str, Any]:
    """Rebuild the resume record from live terminals after a revive.

    Only snapshot hc rows that are live get a row, built from the live terminal.
    An old row is kept only when its session is in the final N/N missing list.
    """
    if not isinstance(nn, dict) or not isinstance(nn.get("missing"), list):
        raise ValueError("N/N result has no missing list")
    old_rows = old_record.get("rows") if isinstance(old_record, dict) else None
    old_rows = (
        [r for r in old_rows if isinstance(r, dict)]
        if isinstance(old_rows, list)
        else []
    )
    agents = [
        a
        for a in snapshot_agents(snap)
        if isinstance(a, dict) and not row_is_kepler(a)
    ]
    found = match_snapshot_rows(live_gets, agents, match_terminal) if agents else {}
    live_rows: list[dict[str, Any]] = []
    written: set[str] = set()
    for i, a in enumerate(agents):
        if i not in found or not row_is_hc(a):
            continue
        addr = str(found[i])
        if addr in written:
            continue
        term = live_gets.get(addr)
        if not isinstance(term, dict):
            continue
        row = record_row_for_terminal(addr, term)
        if row is not None:
            live_rows.append(row)
            written.add(addr)
    kept: list[dict[str, Any]] = []
    missing = [r for r in nn.get("missing", []) if isinstance(r, dict)]
    if missing and old_rows:
        missing_terms: dict[str, dict[str, Any]] = {}
        for i, row in enumerate(missing):
            missing_terms[f"missing-{i}"] = {
                ROW_ADDRESS: row.get(ROW_ADDRESS) or f"missing-{i}",
                ROW_CWD: row.get(ROW_CWD) or "",
                ROW_ARGV: list(row.get(ROW_ARGV) or []),
                ROW_NAME: row.get(ROW_NAME) if isinstance(row.get(ROW_NAME), str) else None,
                ROW_LABELS: dict(row.get(ROW_LABELS) or {}),
            }
        old_agents = [resume_row_as_agent(r) for r in old_rows]
        kept_map = match_snapshot_rows(missing_terms, old_agents, match_terminal)
        for i, old_row in enumerate(old_rows):
            if i in kept_map:
                kept.append(old_row)
    return {"rows": live_rows + kept}


def label_mismatch_lines(
    before: dict[str, Any],
    live_gets: dict[str, dict],
    acked_print: bool,
    loss_items: list[dict[str, Any]] | None = None,
) -> list[str]:
    """One line per snapshot label a restored live terminal lacks or holds with another value.

    Uses the same expected rows and shared one-to-one identity matching as N/N:
    a missing session has no restored terminal to check, so it stays exit 40.
    """
    if loss_items is not None:
        expected, found, _, _ = _approved_nn_matches(before, live_gets, loss_items)
    else:
        expected, found = nn_matches(before, live_gets, acked_print)
    lines: list[str] = []
    for i, row in enumerate(expected):
        addr = found.get(i)
        if addr is None:
            continue
        have = labels_from_terminal(live_gets.get(addr, {}))
        row_labels = row.get(ROW_LABELS)
        if not isinstance(row_labels, dict):
            continue
        for key, value in row_labels.items():
            # herdr.seen is app read state the app changes or removes itself;
            # launch still restores it, but it is not required at the end.
            if key == "herdr.seen":
                continue
            want = str(value)
            if have.get(key) == want:
                continue
            if key in have:
                lines.append(
                    f"revive error: terminal {addr} label {key}={want} not restored "
                    f"(terminal has {have[key]})"
                )
            else:
                lines.append(f"revive error: terminal {addr} missing label {key}={want}")
    return lines


def format_layout_mismatch(m: dict[str, Any]) -> str:
    return (f"revive error: herdr layout pane {m.get('pane') or '-'} at {m.get('address')}: "
            f"space {m.get('space') or '-'}, terminal herdr.space {m.get('terminal_space') or '-'}")


def rewrite_and_check_layout(
    before: dict[str, Any],
    layout: LayoutDoc | None,
    live_gets: dict[str, dict],
    acked_print: bool,
    rpc: DocRpc,
    loss_items: list[dict[str, Any]] | None = None,
) -> tuple[str | None, list[str]]:
    """Rewrites the layout document from its snapshot copy onto the live addresses,
    then post-checks it (ADR-0021 addendum point 4).

    layout is $BK/herdr-layout.json as load_layout reads it. Nothing is read or
    written when the snapshot holds no document. Otherwise the remapped document
    is compared with the one the core holds right before the write, and doc.set
    is skipped only when they are equal (ADR-0021 addendum point 2).
    Returns the line to log (what was written, or the revive error) and one
    revive error line per pane of the resulting document, written or already in
    the core, that does not point at a live terminal of its space.
    A failed read or write is not post-checked: the core still holds another document.
    """
    if layout is None:
        return None, []
    done = remap_and_write(rpc, layout["value"], revive_address_map(before, live_gets, acked_print, loss_items),
                           against_core=True)
    if done.failed:
        return f"revive error: {done.failed}", []
    labels = {a: labels_from_terminal(g) for a, g in live_gets.items() if isinstance(g, dict)}
    return done.written, [format_layout_mismatch(m) for m in layout_space_mismatches(done.value, labels)]


MISSING_LINE_STYLE = {
    "upgrade": ("MISSING:", "revive"),
    "deploy": ("deploy: missing:", "recreate"),
}


def format_missing_line(a: dict[str, Any], style: str, error_reason: str | None = None) -> str:
    prefix, step = MISSING_LINE_STYLE[style]
    lb = a.get(ROW_LABELS) or {}
    labels_s = ",".join(f"{k}={v}" for k, v in sorted(lb.items()) if v) or "-"
    argv_s = " ".join(a.get(ROW_ARGV) or [])
    reason = error_reason or f"not live after {step}"
    line = (
        f"{prefix} address={a.get(ROW_ADDRESS) or '-'} name={a.get(ROW_NAME) or '-'} "
        f"labels={labels_s} cwd={a.get(ROW_CWD)} argv={argv_s} reason={reason}"
    )
    # One physical line per row, so grep keeps the reason when a prompt has newlines.
    return line.replace("\n", "\\n")


def run_output_address(output: str) -> str | None:
    """The address from a JSON `hc run --bg` payload, ignoring surrounding log lines."""
    decoder = json.JSONDecoder()
    for i, ch in enumerate(output):
        if ch != "{":
            continue
        try:
            obj, _ = decoder.raw_decode(output, i)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict) and obj.get("address"):
            return str(obj["address"])
    return None


def hc_run_error_text(output: str, rc: str) -> str:
    """hc's own error (kind: message) from a failed hc run, else its output, else the exit code."""
    for line in output.splitlines():
        try:
            err = json.loads(line).get("error")
        except (json.JSONDecodeError, AttributeError):
            continue
        if isinstance(err, dict):
            return f"{err.get('kind') or 'error'}: {err.get('message') or ''}".strip()
    text = " ".join(output.split())
    return text or f"exit {rc}"


def load_launched(launched_path: str) -> list[dict[str, Any]]:
    """The {"address", "row"} records launched-record wrote for one phase."""
    with open(launched_path, encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def settle_missing(launched_path: str, live_path: str) -> list[dict[str, Any]]:
    live = _load_live_dict(live_path)
    return [
        rec
        for rec in load_launched(launched_path)
        if not rec.get("address") or str(rec["address"]) not in live
    ]


def revive_errors_path() -> str:
    """The errors file every revive error producer writes to; required."""
    path = os.environ.get("UPGRADE_REVIVE_ERRORS")
    if not path:
        sys.exit("revive error needs UPGRADE_REVIVE_ERRORS")
    return path


def revive_error_record(address: Any, error: str, kind: str) -> dict[str, Any]:
    return {"address": address, "error": error, "kind": kind}


def write_revive_error(address: Any, error: str, kind: str) -> None:
    """Append one revive error record to the revive errors file."""
    record = revive_error_record(address, error, kind)
    with open(revive_errors_path(), "a", encoding="utf-8") as f:
        f.write(json.dumps(record) + "\n")


def live_refresh_reason(detail: str) -> str:
    """MISSING reason for a row whose live list could not be read."""
    return f"{LIVE_REFRESH_REASON}: {detail}" if detail else LIVE_REFRESH_REASON


def builder_error_reason(subcmd: str, rc: str, stderr: str) -> str:
    """MISSING reason naming the argv builder, its exit code and stderr."""
    reason = f"argv builder {subcmd} failed (exit {rc})"
    detail = " ".join(stderr.split())
    return f"{reason}: {detail}" if detail else reason


def load_run_errors(path: str | None) -> dict[str, str]:
    errors: dict[str, str] = {}
    if not path or not os.path.exists(path):
        return errors
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.strip():
                row = json.loads(line)
                err = str(row.get("error") or "")
                if row.get("kind") in RAW_REASON_KINDS:
                    reason = err
                else:
                    reason = f"hc run failed: {err}"
                errors[str(row.get("address"))] = reason
    return errors


def _terminal_agent(t: dict[str, Any]) -> dict[str, Any]:
    argv = terminal_argv(t)
    base = effective_agent_name(argv)
    agent = base if base in AGENTS else "shell"
    return {
        "cwd": terminal_cwd(t),
        "labels": labels_from_terminal(t),
        "argv": argv,
        "mode": terminal_mode(argv, agent),
        "agent": agent,
        "resume_id": parse_resume(argv),
        "name": t.get("name") or "",
    }


def herdr_fix_command(
    inst: str,
    user: str,
    t: dict[str, Any],
    hc_gets: dict[str, dict],
    labels: dict[str, str] | None = None,
    replaces: str | None = None,
) -> str:
    """The hc run that relaunches terminal t as itself (cwd, argv, name) with Herdr labels.

    labels overrides the terminal's own; a missing herdr.space joins the space another
    terminal holds on the same cwd, or a fresh one. With replaces, the live terminal at
    that address is killed first: Herdr places a terminal at launch, and hc refuses a
    second live terminal with the same name.
    """
    agent = _terminal_agent(t)
    if labels is not None:
        agent["labels"] = dict(labels)
    group = [_terminal_agent(o) for o in hc_gets.values() if o is not t] + [agent]
    try:
        parts = prepare_hc_run_argv(group, agent, outlive=False)
    except LaunchArgvError as e:
        return f"cannot relaunch safely: {e}"
    exec_prefix = f"docker exec -u {shlex.quote(user)} -e HOME=/config {shlex.quote(inst)}"
    run = f"{exec_prefix} {' '.join(shlex.quote(p) for p in parts)}"
    if replaces:
        return f"{exec_prefix} hc kill {shlex.quote(replaces)} && {run}"
    return run


def herdr_check_instance(
    inst: str,
    hc_gets: dict[str, dict],
    git_worktree: dict[str, str],
    user: str,
) -> list[str]:
    """Herdr layout problems on one instance, each with the command that fixes it."""
    problems: list[str] = []
    by_cwd: dict[str, list[str]] = defaultdict(list)
    mains_with_space: set[str] = set()
    missing_mains: set[str] = set()

    for addr, t in hc_gets.items():
        a = _terminal_agent(t)
        if is_repo_space_row(a, git_worktree):
            mains_with_space.add(a["cwd"])

    for addr, t in hc_gets.items():
        a = _terminal_agent(t)
        cwd = a["cwd"]
        sp = a["labels"].get("herdr.space")
        is_agent = a["mode"] in ("tui", "print") or (t.get("foreground") or {}).get("name") in AGENTS
        if is_agent and not sp:
            fix = herdr_fix_command(inst, user, t, hc_gets, replaces=addr)
            problems.append(f"{inst}: agent {addr} missing herdr.space | {fix}")
        main = git_worktree.get(cwd)
        if main and cwd != main:
            if sp:
                by_cwd[cwd].append(addr)
            if main not in mains_with_space and main not in missing_mains:
                missing_mains.add(main)
                shell = {"foreground": {"argv": ["bash"], "cwd": main}, "labels": {}}
                fix = herdr_fix_command(inst, user, shell, {})
                problems.append(f"{inst}: missing repo space for main checkout {main} | {fix}")

    for cwd, addrs in by_cwd.items():
        counts: dict[str, int] = defaultdict(int)
        for addr in addrs:
            counts[labels_from_terminal(hc_gets[addr])["herdr.space"]] += 1
        if len(counts) < 2:
            continue
        keep = sorted(counts, key=lambda s: (-counts[s], s))[0]
        kept_tabs = {
            labels_from_terminal(hc_gets[x]).get("herdr.tab")
            for x in addrs
            if labels_from_terminal(hc_gets[x])["herdr.space"] == keep
        }
        for addr in addrs:
            labels = labels_from_terminal(hc_gets[addr])
            if labels["herdr.space"] == keep:
                continue
            labels["herdr.space"] = keep
            if labels.get("herdr.tab") in kept_tabs:
                labels.pop("herdr.tab", None)
            fix = herdr_fix_command(inst, user, hc_gets[addr], {}, labels, replaces=addr)
            problems.append(
                f"{inst}: worktree {cwd} split across space ids {sorted(counts)}, {addr} moves to {keep} | {fix}"
            )

    return problems


def is_repo_space_row(a: dict[str, Any], git_worktree: dict[str, str]) -> bool:
    """A snapshot row in a main checkout that carries herdr.space: it is that repo's space.

    An hc attach row is never the repo space; its herdr.space still names the
    space a created repo space uses when no other row carries it.
    """
    if is_attach_row(a):
        return False
    cwd = a.get(ROW_CWD) or ""
    return bool(cwd) and git_worktree.get(cwd) == cwd and bool((a.get(ROW_LABELS) or {}).get("herdr.space"))


def repo_spaces_needed(
    snap: dict[str, Any],
    git_worktree: dict[str, str],
    live_gets: dict[str, dict] | None = None,
) -> list[dict[str, Any]]:
    live_gets = live_gets or {}
    by_main: dict[str, dict[str, Any]] = {}
    attach_spaces: dict[str, str] = {}

    def live_repo_space(main: str) -> str | None:
        for t in live_gets.values():
            if terminal_cwd(t) != main:
                continue
            if is_attach_argv(terminal_argv(t)):
                continue
            sp = labels_from_terminal(t).get("herdr.space")
            if sp:
                return sp
        return None

    agents = [a for a in snapshot_agents(snap) if not is_chain_stage_row(a)]
    for a in agents:
        if is_repo_space_row(a, git_worktree):
            main = a[ROW_CWD]
            by_main[main] = {"main": main, "space": a[ROW_LABELS]["herdr.space"], "from_snapshot": True}
        elif is_attach_row(a):
            main = a.get(ROW_CWD) or ""
            space = labels_from_terminal(a).get("herdr.space")
            if main and git_worktree.get(main) == main and space:
                attach_spaces.setdefault(main, space)

    needed: list[dict[str, Any]] = []
    worktree_groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for a in agents:
        cwd = a.get(ROW_CWD) or ""
        main = git_worktree.get(cwd)
        if not main or cwd == main:
            continue
        worktree_groups[main].append(a)

    for main, group_agents in worktree_groups.items():
        if main in by_main:
            space = by_main[main]["space"]
        else:
            live_sp = live_repo_space(main)
            if live_sp:
                space = live_sp
                by_main[main] = {"main": main, "space": space, "from_snapshot": True}
            else:
                space = attach_spaces.get(main) or sp_id()
                needed.append({"main": main, "space": space, "from_snapshot": False})
                by_main[main] = {"main": main, "space": space, "from_snapshot": False}
        for a in group_agents:
            assign_herdr_labels(agents, a)
            labels = dict(a.get(ROW_LABELS) or {})
            if labels.get("herdr.space") != space:
                labels["herdr.space"] = space
                a[ROW_LABELS] = labels
    return needed


def find_attach_row_index(rows: list[dict[str, Any]], row: dict[str, Any]) -> int | None:
    """Index of an attach row in rows: by address, else by cwd, name and argv."""
    addr = row.get(ROW_ADDRESS)
    if addr:
        for i, a in enumerate(rows):
            if is_attach_row(a) and str(a.get(ROW_ADDRESS)) == str(addr):
                return i
    for i, a in enumerate(rows):
        if (
            is_attach_row(a)
            and a.get(ROW_CWD) == row.get(ROW_CWD)
            and a.get(ROW_NAME) == row.get(ROW_NAME)
            and (a.get(ROW_ARGV) or []) == (row.get(ROW_ARGV) or [])
        ):
            return i
    return None


def print_argv_nul(argv: list[str]) -> None:
    """Print argv with each argument NUL-terminated, so an argument may hold newlines."""
    sys.stdout.write("".join(f"{arg}\0" for arg in argv))


def _argv_tail(parts: list[str]) -> list[str]:
    return parts[parts.index("--") + 1:] if "--" in parts else []


def cmd_fallback_cmd(args: list[str]) -> None:
    # The NUL-terminated snapshot-form argv when it differs from the launched
    # argv, else nothing.
    outlive = os.environ.get("UPGRADE_HC_OUTLIVE") == "1"
    with open(os.environ["UPGRADE_SNAPSHOT_FILE"], encoding="utf-8") as f:
        snap = json.load(f)
    row = json.load(sys.stdin)
    agents = list(snapshot_agents(snap))
    if launch_block_reason(row, agents) is not None or launch_argv_plan(row).had_prompt:
        sys.exit(NO_FALLBACK_EXIT)
    launched = prepare_hc_run_argv(
        copy.deepcopy(agents), copy.deepcopy(row), outlive=outlive
    )
    snapshot = prepare_hc_run_argv(
        copy.deepcopy(agents), copy.deepcopy(row), outlive=outlive, snapshot_form=True
    )
    if _argv_tail(launched) == _argv_tail(snapshot):
        sys.exit(NO_FALLBACK_EXIT)
    print_argv_nul(snapshot)


def cmd_attach_rewrite(args: list[str]) -> None:
    # The row with an attach target rewritten to the target's live address
    # from the attach phase plan, or an error record for a target that was
    # not revived, an unparseable option, or an attach row missing from the
    # plan (exit 1). UPGRADE_LIVE_REFRESH_ERROR is set when the last live-list
    # refresh failed: a target launched since the last good list then gets
    # that reason, because nobody knows whether it was revived. With
    # --no-live-list the phase never read a list, so no row launches; a row
    # that could not launch with a list either keeps its own reason.
    # It also mutates the shared plan through
    # AttachPlan.add_pending(): records the attach row index as pending and
    # saves the plan for the later `attach-sync` to consume after the launch.
    row = json.load(sys.stdin)
    if not is_attach_row(row):
        print(json.dumps(row))
        return
    plan_path = os.environ.get("UPGRADE_ATTACH_PLAN")
    if not plan_path:
        sys.exit("attach-rewrite needs UPGRADE_ATTACH_PLAN")
    plan = AttachPlan.load(plan_path)

    def fail(kind: str, message: str) -> NoReturn:
        write_revive_error(row.get(ROW_ADDRESS), message, kind)
        sys.exit(1)

    idx = find_attach_row_index(plan.rows, row)
    if idx is None:
        try:
            attach_target_index(row.get(ROW_ARGV) or [])
        except ValueError as e:
            fail(KIND_UNPARSEABLE_ATTACH, str(e))
        ident = row.get(ROW_ADDRESS) or row.get(ROW_NAME) or "-"
        fail(KIND_MISSING_PLAN_ENTRY, f"attach row {ident} has no entry in the attach plan")
    detail = plan.attach_info(idx)
    if detail.error is not None:
        fail(KIND_UNPARSEABLE_ATTACH, detail.error)
    refresh_error = os.environ.get("UPGRADE_LIVE_REFRESH_ERROR", "")
    if "--no-live-list" in args:
        list_unknown = plan.graph.resolve_target(idx).kind != "missing"
    else:
        list_unknown = bool(detail.missing_target and refresh_error) and plan.target_awaits_sync(
            idx, load_launched(os.environ["UPGRADE_ATTACH_LAUNCHED"])
        )
    if list_unknown:
        fail(KIND_LIVE_REFRESH, live_refresh_reason(refresh_error))
    if detail.missing_target:
        fail(KIND_MISSING_TARGET, f"target {detail.missing_target} was not revived")
    out = dict(row)
    out[ROW_ARGV] = list(detail.expected_argv)
    plan.add_pending(idx, plan_path)
    print(json.dumps(out))


def cmd_launched_record(args: list[str]) -> None:
    row = json.load(sys.stdin)
    addr = run_output_address(os.environ.get("UPGRADE_HC_OUTPUT", ""))
    if not addr:
        write_revive_error(row.get(ROW_ADDRESS), NO_ADDRESS_REASON, KIND_NO_ADDRESS)
        sys.exit(1)
    print(json.dumps({"address": addr, "row": row}))


def cmd_settle_dead_rows(args: list[str]) -> None:
    # Prints the snapshot rows of a launch batch that are no longer live.
    for rec in settle_missing(args[0], args[1]):
        print(json.dumps(rec.get("row") or {}))


def cmd_settle_not_live_errors(args: list[str]) -> None:
    # Records a not_live revive error for each launched row no longer live.
    for rec in settle_missing(args[0], args[1]):
        row = rec.get("row") or {}
        write_revive_error(row.get(ROW_ADDRESS), NOT_LIVE_REASON, KIND_NOT_LIVE)


def cmd_not_live_error(args: list[str]) -> None:
    row = json.load(sys.stdin)
    write_revive_error(row.get(ROW_ADDRESS), NOT_LIVE_REASON, KIND_NOT_LIVE)


def cmd_no_argv_error(args: list[str]) -> None:
    row = json.load(sys.stdin)
    write_revive_error(row.get(ROW_ADDRESS), NO_ARGV_REASON, KIND_NO_ARGV)


def cmd_builder_error(args: list[str]) -> None:
    # Single source of the builder failure reason: write the revive error
    # record and print the same reason for the launch helper's log line.
    row = json.load(sys.stdin)
    reason = builder_error_reason(
        os.environ.get("UPGRADE_BUILDER_SUBCMD", ""),
        os.environ.get("UPGRADE_BUILDER_RC", "?"),
        os.environ.get("UPGRADE_BUILDER_STDERR", ""),
    )
    write_revive_error(row.get(ROW_ADDRESS), reason, KIND_BUILDER_ERROR)
    print(reason)


def cmd_live_refresh_errors(args: list[str]) -> None:
    # Every launched row of a batch whose settle could not refresh the live
    # list gets this reason, so its MISSING line says why instead of the
    # generic not live after revive.
    reason = live_refresh_reason(args[1].strip() if len(args) > 1 else "")
    for rec in load_launched(args[0]):
        row = rec.get("row") or {}
        write_revive_error(row.get(ROW_ADDRESS), reason, KIND_LIVE_REFRESH)


def cmd_hc_cmd(args: list[str]) -> None:
    outlive = os.environ.get("UPGRADE_HC_OUTLIVE") == "1"
    with open(os.environ["UPGRADE_SNAPSHOT_FILE"], encoding="utf-8") as f:
        snap = json.load(f)
    agent = json.load(sys.stdin)
    agents = list(snapshot_agents(snap))
    reason = launch_block_reason(agent, agents)
    if reason is not None:
        print(reason, file=sys.stderr)
        sys.exit(1)
    parts = prepare_hc_run_argv(agents, agent, outlive=outlive)
    if "--nul" in args:
        print_argv_nul(parts)
    else:
        print(json.dumps(parts))


def _print_matched_labels(
    row: dict[str, Any],
    live_gets: dict[str, dict[str, Any]],
    addr: str,
    extra_labels: dict[str, str] | None = None,
) -> None:
    have = labels_from_terminal(live_gets.get(addr, {}))
    labels = dict(row.get(ROW_LABELS) or {})
    if extra_labels:
        labels.update(extra_labels)
    print("matched")
    print(addr)
    for k, v in labels.items():
        if have.get(k) != str(v):
            print(f"{k}={v}")


def _claimed_addresses() -> set[str]:
    claimed: set[str] = set()
    path = os.environ.get("UPGRADE_CLAIMED_FILE", "")
    if path:
        try:
            with open(path, encoding="utf-8") as f:
                claimed.update(line.strip() for line in f if line.strip())
        except OSError:
            pass
    for var in ("UPGRADE_LAUNCHED_FILE", "UPGRADE_FALLBACK_LAUNCHED_FILE"):
        launched_path = os.environ.get(var, "")
        if not launched_path:
            continue
        try:
            with open(launched_path, encoding="utf-8") as f:
                for line in f:
                    if line.strip():
                        rec = json.loads(line)
                        if rec.get(ROW_ADDRESS):
                            claimed.add(str(rec[ROW_ADDRESS]))
        except (OSError, ValueError):
            pass
    return claimed


def _other_reserved_for_row(row: dict[str, Any]) -> set[str]:
    path = os.environ.get("UPGRADE_RESERVED_FILE", "")
    if not path:
        return set()
    try:
        with open(path, encoding="utf-8") as f:
            reserved = json.load(f)
    except (OSError, ValueError):
        return set()
    if not isinstance(reserved, dict):
        return set()
    own = str(row.get(ROW_ADDRESS) or "")
    return {
        str(v)
        for k, v in reserved.items()
        if v and str(k) != own
    }


def _free_live_for_row(
    row: dict[str, Any], live_gets: dict[str, dict[str, Any]]
) -> dict[str, dict[str, Any]]:
    blocked = _claimed_addresses() | _other_reserved_for_row(row)
    return {a: t for a, t in live_gets.items() if a not in blocked}


def cmd_reserved_map(args: list[str]) -> None:
    # Snapshot -> {address: live_address} for the launch paths' reserved map.
    if not args:
        sys.exit("reserved-map needs a snapshot file")
    try:
        with open(args[0], encoding="utf-8") as f:
            snap = json.load(f)
    except Exception:
        snap = {}
    agents = snap.get(DOC_AGENTS, []) if isinstance(snap, dict) else []
    if not isinstance(agents, list):
        agents = []
    out: dict[str, str] = {}
    for a in agents:
        if not isinstance(a, dict):
            continue
        live_address = a.get(ROW_LIVE_ADDRESS)
        if a.get(ROW_ADDRESS) and live_address:
            out[str(a[ROW_ADDRESS])] = str(live_address)
    print(json.dumps(out))


def cmd_missing_labels(args: list[str]) -> None:
    # A row assign-labels matched: "matched", its live address, then each
    # row label the live terminal does not carry (k=v), one per line.
    row = json.load(sys.stdin)
    addr = row.get(ROW_LIVE_ADDRESS)
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    if addr and str(addr) in live_gets:
        _print_matched_labels(row, live_gets, str(addr))
    else:
        print("unmatched")


def cmd_match_row(args: list[str]) -> None:
    # Fresh same-session match for one row against the current live list,
    # excluding terminals already claimed or reserved by another row. Optional
    # --label k=v labels are restored too (repo-space adoption).
    row = json.load(sys.stdin)
    extra: dict[str, str] = {}
    i = 0
    while i < len(args):
        if args[i] == "--label" and i + 1 < len(args):
            k, _, v = args[i + 1].partition("=")
            if k:
                extra[k] = v
            i += 2
        else:
            i += 1
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    free = _free_live_for_row(row, live_gets)
    addr = match_terminal(free, row)
    if not addr:
        print("unmatched")
        return
    _print_matched_labels(row, live_gets, addr, extra)


def cmd_name_taken(args: list[str]) -> None:
    # A hc run failed with name_taken: read the live terminal holding the
    # wanted name. Adopt it when it is the same session and free; otherwise
    # record a revive error whose reason names what is running there.
    row = json.load(sys.stdin)
    output = os.environ.get("UPGRADE_HC_OUTPUT", "")
    rc = os.environ.get("UPGRADE_HC_RC", "?")
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    want_name = row.get(ROW_NAME) if isinstance(row.get(ROW_NAME), str) else ""
    holders = [
        (a, t)
        for a, t in live_gets.items()
        if isinstance(t, dict)
        and want_name
        and isinstance(t.get(ROW_NAME), str)
        and t.get(ROW_NAME) == want_name
    ]
    free = _free_live_for_row(row, live_gets)
    for addr, terminal in holders:
        if addr in free and match_terminal({addr: terminal}, row) == addr:
            _print_matched_labels(row, live_gets, addr)
            return
    err_text = hc_run_error_text(output, rc)
    if holders:
        addr, terminal = holders[0]
        argv_text = " ".join(
            str(x) for x in (terminal_argv(terminal) or []) if str(x) != ""
        )
        argv_text = " ".join(argv_text.split())
        suffix = f"live terminal {addr} runs {argv_text}" if argv_text else f"live terminal {addr}"
        err_text = f"{err_text}; {suffix}"
    write_revive_error(row.get(ROW_ADDRESS), err_text, KIND_HC_RUN)
    sys.exit(1)


def cmd_repo_spaces(args: list[str]) -> None:
    snap = json.load(sys.stdin)
    wt = json.loads(os.environ.get("UPGRADE_GIT_MAP", "{}"))
    live = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    for item in repo_spaces_needed(snap, wt, live):
        print(f"{item['main']}\t{item['space']}")


def cmd_row_name(_args: list[str]) -> None:
    try:
        row = json.load(sys.stdin)
    except ValueError:
        row = {}
    name = row.get(ROW_NAME) if isinstance(row, dict) else None
    print(name if isinstance(name, str) else "")


def cmd_repo_space_row(args: list[str]) -> None:
    # The unnamed shell row a missing repo space is matched and labeled with.
    if not args:
        sys.exit("repo-space-row needs the main checkout path")
    print(json.dumps({ROW_CWD: args[0], ROW_ARGV: ["bash"], ROW_LABELS: {}}))


def cmd_attach_plan(args: list[str]) -> None:
    snap = json.load(sys.stdin)
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    print(json.dumps(attach_phase_plan(snap, live_gets).to_dict()))


def cmd_attach_sync(args: list[str]) -> None:
    sync_attach_plan(args[0], args[1])


def cmd_revive_rows(args: list[str]) -> None:
    # Repo-space rows launch before any repo space is created; the rest launch
    # after; attach rows launch last, in target order from the attach plan.
    phase = args[0]
    if phase == PHASE_ATTACH:
        plan_path = os.environ.get("UPGRADE_ATTACH_PLAN")
        if not plan_path:
            sys.exit(f"revive-rows {PHASE_ATTACH} needs UPGRADE_ATTACH_PLAN")
        plan = AttachPlan.load(plan_path)
        for i in plan.order:
            print(json.dumps(plan.rows[i]))
        return
    wt = json.loads(os.environ.get("UPGRADE_GIT_MAP") or "{}")
    snap = json.load(sys.stdin)
    rows = [
        a
        for a in snapshot_agents(snap)
        if is_revived_by_hc(a)
        and not is_attach_row(a)
        and is_repo_space_row(a, wt) == (phase == PHASE_REPO_SPACE)
    ]
    for a in rows:
        print(json.dumps(a))


def cmd_snapshot_covers_labels(args: list[str]) -> None:
    with open(args[0], encoding="utf-8") as f:
        snap = json.load(f)
    with open(args[1], encoding="utf-8") as f:
        report = json.load(f)
    sys.exit(0 if snapshot_covers_live_labels(snap, report) else 1)


def cmd_has_revivable(_args: list[str]) -> None:
    snap = json.load(sys.stdin)
    print("yes" if any(is_revived_by_hc(a) for a in snapshot_agents(snap)) else "no")


def cmd_has_attach(_args: list[str]) -> None:
    snap = json.load(sys.stdin)
    agents = snap.get("agents")
    if not isinstance(agents, list):
        print("yes")
        return
    print("yes" if any(isinstance(a, dict) and is_attach_row(a) for a in agents) else "no")


def cmd_verify_final(_args: list[str]) -> None:
    before = json.load(sys.stdin)
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    approved_path = os.environ.get("UPGRADE_APPROVED_PLAN_FILE", "")
    final_path = os.environ.get("UPGRADE_FINAL_PLAN_FILE", "")
    try:
        with open(approved_path, encoding="utf-8") as f:
            approved = json.load(f)
        with open(final_path, encoding="utf-8") as f:
            final_plan = json.load(f)
        plan_lib.validate_plan(approved)
        plan_lib.validate_plan(final_plan, approved["container"])
    except (OSError, ValueError) as e:
        sys.exit(f"cannot read the approved or final plan: {e}")
    result = verify_final(
        before,
        live_gets,
        approved,
        final_plan,
        kepler_csv_path=os.environ.get("UPGRADE_KEPLER_CSV", ""),
        kepler_result_path=os.environ.get("UPGRADE_KEPLER_RESULT_FILE", ""),
        kepler_revived_line=os.environ.get("UPGRADE_KEPLER_REVIVED_LINE", ""),
    )
    print(json.dumps(result, indent=2))
    sys.exit(0 if result["ok"] else 1)


def cmd_verify_nn(args: list[str]) -> None:
    before = json.load(sys.stdin)
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    acked = os.environ.get("UPGRADE_ACKED_PRINT") == "1"
    deploy_manual = os.environ.get("UPGRADE_DEPLOY_VERIFY") == "1"
    ok, missing = verify_nn(before, live_gets, acked, deploy_manual=deploy_manual)
    print(json.dumps({"ok": ok, "missing": missing}, indent=2))
    sys.exit(0 if ok else 1)


def cmd_rekey_record(args: list[str]) -> None:
    if len(args) != 1:
        sys.exit("usage: upgrade_revive.py rekey-record <old-record>")
    try:
        with open(args[0], encoding="utf-8") as f:
            old_record = json.load(f)
        result = rekey_resume_record(old_record)
    except (OSError, ValueError) as e:
        sys.exit(f"cannot rekey record: {e}")
    print(json.dumps(result))


def cmd_rewrite_record(args: list[str]) -> None:
    # rewrite-record inputs: snapshot, live gets, N/N result and old record files.
    if len(args) != 4:
        sys.exit("usage: upgrade_revive.py rewrite-record <snapshot> <live-gets> <nn> <old-record>")
    try:
        with open(args[0], encoding="utf-8") as f:
            snap = json.load(f)
        with open(args[1], encoding="utf-8") as f:
            live_gets = json.load(f)
        with open(args[2], encoding="utf-8") as f:
            nn = json.load(f)
        with open(args[3], encoding="utf-8") as f:
            old_record = json.load(f)
        if not isinstance(snap, dict) or not isinstance(live_gets, dict) or not isinstance(old_record, dict):
            raise ValueError("bad record rewrite input")
        result = rewrite_resume_record(snap, live_gets, nn, old_record)
    except (OSError, ValueError) as e:
        sys.exit(f"cannot rewrite record: {e}")
    print(json.dumps(result))


def cmd_layout_map(args: list[str]) -> None:
    # stdin snapshot -> {snapshot address: live address}, the N/N matching.
    live_gets = load_live_gets("UPGRADE_LIVE_GETS_FILE")
    print(json.dumps(revive_address_map(json.load(sys.stdin), live_gets,
                                        os.environ.get("UPGRADE_ACKED_PRINT") == "1",
                                        approved_loss_items_from_env())))


def cmd_label_check(_args: list[str]) -> None:
    # stdin snapshot -> one revive error line per snapshot label not on its restored terminal.
    lines = label_mismatch_lines(
        json.load(sys.stdin),
        load_live_gets("UPGRADE_LIVE_GETS_FILE"),
        os.environ.get("UPGRADE_ACKED_PRINT") == "1",
        approved_loss_items_from_env(),
    )
    for line in lines:
        print(line)
    sys.exit(1 if lines else 0)


def cmd_remap_layout(args: list[str]) -> None:
    # remap-layout <map-json>: stdin layout document value -> the remapped value.
    print(json.dumps(remap_layout(json.load(sys.stdin), json.loads(args[0]))))


def cmd_write_layout(args: list[str]) -> None:
    # write-layout <herdr-layout.json> -- <hc connect argv...>: stdin snapshot.
    if args[1:2] != ["--"] or len(args) < 3:
        sys.exit("usage: upgrade_revive.py write-layout <layout-file> -- <connect argv...>")
    before = json.load(sys.stdin)
    line, errors = rewrite_and_check_layout(
        before, load_layout(args[0]), load_live_gets("UPGRADE_LIVE_GETS_FILE"),
        os.environ.get("UPGRADE_ACKED_PRINT") == "1", hc_connect_rpc(args[2:]),
        approved_loss_items_from_env())
    if line:
        print(line)
    # Post-check errors go to UPGRADE_LAYOUT_ERRORS, which print-missing reports.
    with open(os.environ["UPGRADE_LAYOUT_ERRORS"], "w", encoding="utf-8") as f:
        f.writelines(e + "\n" for e in errors)


def cmd_print_missing(args: list[str]) -> None:
    style = args[0]
    data = json.load(sys.stdin)
    run_errors = load_run_errors(os.environ.get("UPGRADE_REVIVE_ERRORS"))
    for a in data.get("missing", []):
        print(format_missing_line(a, style, run_errors.get(str(a.get(ROW_ADDRESS)))))
    prefix = MISSING_LINE_STYLE[style][0]
    for item in data.get("missing_kepler") or []:
        if isinstance(item, dict):
            print(f"{prefix} {plan_lib.plan_item_label(item)} reason=not live after reconnect")
    layout_errors = os.environ.get("UPGRADE_LAYOUT_ERRORS")
    if layout_errors and os.path.exists(layout_errors):
        with open(layout_errors, encoding="utf-8") as f:
            sys.stdout.write(f.read())
    label_errors = os.environ.get("UPGRADE_LABEL_ERRORS")
    if label_errors and os.path.exists(label_errors):
        with open(label_errors, encoding="utf-8") as f:
            sys.stdout.write(f.read())


def cmd_run_error(args: list[str]) -> None:
    row = json.loads(sys.stdin.read())
    err = hc_run_error_text(os.environ.get("UPGRADE_HC_OUTPUT", ""), os.environ.get("UPGRADE_HC_RC", "?"))
    write_revive_error(row.get(ROW_ADDRESS), err, KIND_HC_RUN)


def cmd_run_error_text(args: list[str]) -> None:
    print(hc_run_error_text(os.environ.get("UPGRADE_HC_OUTPUT", ""), os.environ.get("UPGRADE_HC_RC", "?")))


class DocumentPane(NamedTuple):
    space_id: str
    tab_id: str


class _RevivedLabelRow(NamedTuple):
    index: int
    row: dict[str, Any]
    cwd: str
    pane: DocumentPane
    snapshot_space: Any
    live_space: str | None


def assign_snapshot_labels(
    snap: dict[str, Any],
    live_gets: dict[str, dict],
    layout: LayoutDoc | None = None,
) -> dict[str, Any]:
    """Give revived hc rows their live address, document tab and folder space;
    mint Herdr labels for the rows the revive launches. Mutates and returns snap."""
    # Matching runs first, on the snapshot's own labels: a matched row gets the
    # live address that backs it.
    agents = list(snapshot_agents(snap))
    revived = [a for a in agents if is_revived_by_hc(a)]
    found = match_snapshot_rows(live_gets, revived, match_terminal)
    # A row without herdr.tab, launched or matched (the boot-time watcher may
    # have relaunched it with a minted one), takes the snapshot document tab that
    # held its pane, unless its space is not that tab's space.
    doc = layout["value"] if layout else None
    rows = []
    for i, a in enumerate(revived):
        a.pop(ROW_LIVE_ADDRESS, None)
        if i in found:
            a[ROW_LIVE_ADDRESS] = found[i]
        labels = a.get(ROW_LABELS) or {}
        if labels.get("herdr.tab"):
            pane = DocumentPane("", "")
        else:
            space_id, tab_id = document_tab_of(doc, a.get(ROW_ADDRESS) or "") or ("", "")
            pane = DocumentPane(space_id, tab_id)
        live_space = labels_from_terminal(live_gets[found[i]]).get("herdr.space") if i in found else None
        rows.append(_RevivedLabelRow(
            i, a, a.get(ROW_CWD) or "", pane, labels.get("herdr.space"), live_space
        ))
    # A row without herdr.space takes its folder's: a snapshot one (its
    # pane's when the folder has several), else a pane's, else one a matched
    # terminal has. This runs before any id is minted.
    folder_space: dict[str, str] = {}
    for r in rows:
        if r.snapshot_space:
            folder_space.setdefault(r.cwd, r.snapshot_space)
    for r in rows:
        if r.pane.space_id:
            folder_space.setdefault(r.cwd, r.pane.space_id)
    for r in rows:
        if r.live_space:
            folder_space.setdefault(r.cwd, r.live_space)
    snapshot_spaces = [(r.cwd, r.snapshot_space) for r in rows]
    for r in rows:
        labels = dict(r.row.get(ROW_LABELS) or {})
        space_id, tab_id = r.pane.space_id, r.pane.tab_id
        if not labels.get("herdr.space"):
            space = space_id if space_id and (r.cwd, space_id) in snapshot_spaces else folder_space.get(r.cwd)
            if space:
                labels["herdr.space"] = space
        if tab_id and (labels.get("herdr.space") or space_id) == space_id:
            labels["herdr.tab"] = tab_id
        r.row[ROW_LABELS] = labels
    # Ids are minted only for rows to launch.
    launch = [r.row for r in rows if r.index not in found]
    launch_ids = {id(a) for a in launch}
    group = [
        a
        for a in agents
        if not is_chain_stage_row(a)
        and (id(a) in launch_ids or (a.get(ROW_LABELS) or {}).get("herdr.space"))
    ]
    for a in launch:
        assign_herdr_labels(group, a)
    snap[DOC_AGENTS] = agents
    return snap


def cmd_assign_labels(args: list[str]) -> None:
    print(json.dumps(assign_snapshot_labels(
        json.load(sys.stdin),
        load_live_gets("UPGRADE_LIVE_GETS_FILE"),
        load_layout(os.environ.get("UPGRADE_LAYOUT_FILE")),
    )))


def cmd_gets_cwds(args: list[str]) -> None:
    # {"agents": [{"cwd"}]} for upgrade_git_worktree_map, from a live gets map on stdin.
    print(json.dumps({DOC_AGENTS: [{ROW_CWD: terminal_cwd(t)} for t in json.load(sys.stdin).values()]}))


def cmd_herdr_payload(args: list[str]) -> None:
    # One dir per instance (name, user, error or gets.json and git_map.json) -> the herdr-check input.
    payload: dict[str, dict[str, Any]] = {}
    for d in sorted(Path(args[0]).iterdir()):
        entry: dict[str, Any] = {"user": (d / "user").read_text(encoding="utf-8")}
        if (d / "error").exists():
            entry["error"] = (d / "error").read_text(encoding="utf-8").strip()
        else:
            entry["gets"] = json.loads((d / "gets.json").read_text(encoding="utf-8"))
            entry["git_map"] = json.loads((d / "git_map.json").read_text(encoding="utf-8") or "{}")
        payload[(d / "name").read_text(encoding="utf-8")] = entry
    print(json.dumps(payload))


def cmd_print_postcheck(args: list[str]) -> None:
    # herdr-check output -> one "post-check fail:" or "post-check warn:" line per problem.
    raw = sys.stdin.read().strip()
    try:
        found = json.loads(raw) if raw else {}
    except json.JSONDecodeError:
        print(f"post-check fail: herdr-check did not run: {raw}")
        sys.exit(0)
    for f in found.get("fail", []):
        print("post-check fail:", f)
    for w in found.get("warn", []):
        print("post-check warn:", w)


def cmd_herdr_check(args: list[str]) -> None:
    # The upgraded instance's problems fail the run; other instances' are warnings.
    upgraded = args[0]
    default_user = args[1] if len(args) > 1 else "dev"
    data = json.load(sys.stdin)
    found = {"fail": [], "warn": []}
    for inst, payload in data.items():
        bucket = found["fail" if inst == upgraded else "warn"]
        if payload.get("error"):
            bucket.append(f"{inst}: {payload['error']}")
            continue
        bucket.extend(
            herdr_check_instance(
                inst,
                payload.get("gets", {}),
                payload.get("git_map", {}),
                payload.get("user") or default_user,
            )
        )
    print(json.dumps(found, indent=2))
    sys.exit(1 if found["fail"] else 0)


_COMMAND_HANDLERS: dict[str, Callable[[list[str]], None]] = {
    "fallback-cmd": cmd_fallback_cmd,
    "attach-rewrite": cmd_attach_rewrite,
    "launched-record": cmd_launched_record,
    "settle-dead-rows": cmd_settle_dead_rows,
    "settle-not-live-errors": cmd_settle_not_live_errors,
    "not-live-error": cmd_not_live_error,
    "no-argv-error": cmd_no_argv_error,
    "builder-error": cmd_builder_error,
    "live-refresh-errors": cmd_live_refresh_errors,
    "hc-cmd": cmd_hc_cmd,
    "missing-labels": cmd_missing_labels,
    "reserved-map": cmd_reserved_map,
    "match-row": cmd_match_row,
    "name-taken": cmd_name_taken,
    "row-name": cmd_row_name,
    "repo-space-row": cmd_repo_space_row,
    "repo-spaces": cmd_repo_spaces,
    "attach-plan": cmd_attach_plan,
    "attach-sync": cmd_attach_sync,
    "revive-rows": cmd_revive_rows,
    "snapshot-covers-labels": cmd_snapshot_covers_labels,
    "has-revivable": cmd_has_revivable,
    "has-attach": cmd_has_attach,
    "verify-nn": cmd_verify_nn,
    "verify-final": cmd_verify_final,
    "rekey-record": cmd_rekey_record,
    "rewrite-record": cmd_rewrite_record,
    "layout-map": cmd_layout_map,
    "label-check": cmd_label_check,
    "remap-layout": cmd_remap_layout,
    "write-layout": cmd_write_layout,
    "print-missing": cmd_print_missing,
    "run-error": cmd_run_error,
    "run-error-text": cmd_run_error_text,
    "assign-labels": cmd_assign_labels,
    "gets-cwds": cmd_gets_cwds,
    "herdr-payload": cmd_herdr_payload,
    "print-postcheck": cmd_print_postcheck,
    "herdr-check": cmd_herdr_check,
}


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    handler = _COMMAND_HANDLERS.get(cmd)
    if handler is None:
        sys.exit(f"unknown {cmd}")
    handler(sys.argv[2:])


if __name__ == "__main__":
    main()