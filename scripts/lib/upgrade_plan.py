#!/usr/bin/env python3
"""Build and compare the machine-readable upgrade plan."""
from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_contract import (  # noqa: E402
    ROW_ADDRESS,
    ROW_ARGV,
    ROW_CREATED_MS,
    ROW_CWD,
    ROW_KEPLER_ID,
    ROW_NAME,
    ROW_PID,
    ROW_RESUME_ID,
    SOURCE_HC,
    SOURCE_KEPLER,
    row_is_hc,
    row_is_kepler,
    row_is_other,
    snapshot_agents,
    validate_snapshot_document,
)
from upgrade_busy import (  # noqa: E402
    _hc_busy,
    _kepler_busy,
    _process_context,
    _top_chain_busy,
)
from upgrade_hc_shared import (  # noqa: E402
    effective_agent_name,
    is_chain_stage_entry,
)
from upgrade_snapshot import (  # noqa: E402
    ProcessTree,
    docker_top_processes,
    snapshot_chain_stage,
)

PLAN_FORMAT = 1
_TMP_RE = re.compile(r"/tmp/[^\s\"']+")


def _agent_tmp_paths(agent: dict[str, Any]) -> set[str]:
    paths: set[str] = set()
    for part in agent.get(ROW_ARGV) or []:
        for m in _TMP_RE.findall(str(part)):
            m = m.rstrip(".,;:)]}>`")
            if m:
                paths.add(m)
    return paths


def _reason(issue: dict[str, Any]) -> str:
    kind = issue.get("kind")
    if kind == "missing_cwd":
        return str(issue.get("detail") or "cwd missing")
    if kind == "print_job":
        return "print job (not auto-restarted)"
    if kind == "chain_stage":
        return "chain stage (not revived)"
    if kind == "bare_agent":
        return "bare agent process (not under hc or kepler-server)"
    if kind == "uncertain_prompt":
        return "prompt cannot be told apart with certainty"
    if kind == "continue_conflict":
        return "--" "continue cannot be told apart beside another row of the same agent in the same cwd"
    if kind == "tmp_argv":
        old = str(issue.get("old") or "").strip()
        return f"argv references {old}" if old else "argv references a /tmp path"
    if kind == "tmp_handoff":
        old = str(issue.get("old") or "").strip()
        return f"/tmp handoff: {old}" if old else "/tmp handoff file"
    return str(kind or "unrevivable")


def entry_kind(
    entry: dict[str, Any],
    agents: list[dict[str, Any]] | None = None,
    tree: ProcessTree | None = None,
) -> str:
    if row_is_kepler(entry):
        return "Kepler session"
    if (
        snapshot_chain_stage(entry, agents, tree)
        if agents is not None
        else is_chain_stage_entry(entry)
    ):
        return "chain stage"
    if row_is_hc(entry):
        return "hc terminal"
    return "agent process"


def _terminal_id(entry: dict[str, Any]) -> str | None:
    addr = entry.get(ROW_ADDRESS)
    created = entry.get(ROW_CREATED_MS)
    if addr is None or str(addr) == "" or created is None or str(created) == "":
        return None
    if isinstance(created, float) and created.is_integer():
        created = int(created)
    return f"{addr}@{created}"


def stable_id(entry: dict[str, Any], kind: str) -> str | None:
    if kind == "Kepler session":
        kid = entry.get(ROW_KEPLER_ID)
        return str(kid) if kid is not None and str(kid) != "" else None
    if kind == "chain stage":
        if row_is_other(entry):
            return None
        return _terminal_id(entry)
    if kind == "hc terminal":
        rid = entry.get(ROW_RESUME_ID)
        return str(rid) if rid else _terminal_id(entry)
    if kind == "agent process":
        rid = entry.get(ROW_RESUME_ID)
        return str(rid) if rid else None
    return None


def _agent_name(entry: dict[str, Any], kind: str) -> str | None:
    argv = list(entry.get(ROW_ARGV) or [])
    if kind in ("hc terminal", "chain stage", "agent process"):
        name = effective_agent_name(argv) if argv else ""
        name = name or str(entry.get(ROW_NAME) or "")
        return name or None
    if kind == "Kepler session":
        name = str(entry.get(ROW_NAME) or "") or (effective_agent_name(argv) if argv else "")
        return name or None
    return None


def _item_name(entry: dict[str, Any], kind: str) -> str | None:
    if kind in ("hc terminal", "chain stage"):
        name = entry.get(ROW_NAME)
        return str(name) if name else None
    return None


def _item_folder(entry: dict[str, Any]) -> str | None:
    cwd = entry.get(ROW_CWD)
    return str(cwd) if cwd else None


def base_item(entry: dict[str, Any], kind: str, sid: str | None) -> dict[str, Any]:
    return {
        "kind": kind,
        "id": sid,
        "agent": _agent_name(entry, kind),
        "name": _item_name(entry, kind),
        "folder": _item_folder(entry),
    }


def entry_item(entry: dict[str, Any]) -> dict[str, Any]:
    kind = entry_kind(entry)
    return base_item(entry, kind, stable_id(entry, kind))


_ITEM_KEY_FIELDS = ("kind", "id", "agent", "name", "folder")
_UNREAD_KEY_FIELDS = ("part", "cause") + _ITEM_KEY_FIELDS


def item_key(
    item: dict[str, Any], fields: tuple[str, ...] = _ITEM_KEY_FIELDS
) -> tuple[str, ...]:
    return tuple(
        "" if item.get(k) is None else str(item.get(k))
        for k in fields
    )


def _parse_unknown(path: str) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError:
        lines = []
    seen: set[tuple[str, str]] = set()
    for line in lines:
        if not line.strip():
            continue
        if "\t" in line:
            part, cause = line.split("\t", 1)
        else:
            part, cause = "unknown", line
        key = (part.strip(), cause.strip())
        if key[0] and key[1] and key not in seen:
            seen.add(key)
            rows.append({"part": key[0], "cause": key[1]})
    rows.sort(key=lambda r: (r["part"], r["cause"]))
    return rows


def _busy_lines(unknown: list[dict[str, str]]) -> list[str]:
    items: list[str] = []
    procs: list[dict[str, Any]] = []
    top_failed = False
    try:
        procs = docker_top_processes()
    except Exception:  # noqa: BLE001 - an unreadable top is busy
        top_failed = True
    ctx = _process_context(procs)
    hc_unknown = [u for u in unknown if u["part"] == SOURCE_HC]
    for u in hc_unknown:
        if u["cause"] == "hc core down":
            items.append("busy: hc core down")
        else:
            items.append(f"busy: hc read failed: {u['cause']}")
    if not any(u["cause"] == "hc core down" for u in hc_unknown):
        try:
            gets_path = os.environ.get("UPGRADE_HC_GETS_FILE", "")
            gets = json.loads(Path(gets_path).read_text(encoding="utf-8")) if gets_path else {}
            if not isinstance(gets, dict):
                gets = {}
        except (OSError, json.JSONDecodeError):
            gets = {}
        # A terminal that finished between hc ls and hc get is not busy
        # (the strict-skip-ended rule of the busy check).
        gets = {
            addr: t
            for addr, t in gets.items()
            if not (isinstance(t, dict) and t.get("state") == "finished")
        }
        try:
            hc_items, chain_terminals = _hc_busy(gets, ctx)
            items.extend(hc_items)
        except Exception:  # noqa: BLE001 - unreadable state is busy
            chain_terminals = []
            items.append("busy: hc read failed")
    else:
        chain_terminals = []
    if any(u["part"] == "docker top" for u in unknown) or top_failed:
        items.append("busy: docker top failed")
    else:
        try:
            items.extend(_top_chain_busy(ctx, chain_terminals))
        except Exception:  # noqa: BLE001 - unreadable top is busy
            items.append("busy: docker top failed")
    kepler_unknown = [u for u in unknown if u["part"] == SOURCE_KEPLER]
    for u in kepler_unknown:
        items.append(f"busy: {u['cause']}")
    if not kepler_unknown:
        kpath = os.environ.get("UPGRADE_KEPLER_FILE", "")
        try:
            raw = Path(kpath).read_text(encoding="utf-8") if kpath else "[]"
        except OSError:
            raw = ""
        items.extend(_kepler_busy(raw if raw.strip() else "[]"))
    if unknown and not items:
        for u in unknown:
            items.append(f"busy: {u['part']}: {u['cause']}")
    return items


def _plan_busy_reason(line: str) -> str:
    reason = line
    if reason.startswith("busy: "):
        reason = reason[len("busy: "):]
    reason = re.sub(r"^process \d+:", "process:", reason)
    reason = re.sub(r"(: (?:chain stage|print job) running): .*$", r"\1", reason)
    return reason


def _unread_hc_kepler_cause(unknown: list[dict[str, str]]) -> str | None:
    causes: list[str] = []
    for part in (SOURCE_HC, SOURCE_KEPLER):
        for u in unknown:
            if u.get("part") != part:
                continue
            cause = str(u.get("cause") or "")
            if cause and cause not in causes:
                causes.append(cause)
    return "; ".join(causes) if causes else None


def fold_chain_descendants(
    entries: list[dict[str, Any]], stage_by_pid: dict[int, Any]
) -> dict[int, Any]:
    """{source-other row index: stage value} for rows under a chain stage pid."""
    if not stage_by_pid:
        return {}
    try:
        tree = ProcessTree(docker_top_processes())
    except Exception:  # noqa: BLE001 - no top means no ancestry to fold
        return {}
    folded: dict[int, Any] = {}
    for i, entry in enumerate(entries):
        if not row_is_other(entry):
            continue
        try:
            pid = int(entry.get(ROW_PID))
        except (TypeError, ValueError):
            continue
        chain = tree.container_ancestors(container_pid=pid)
        for ancestor in chain[1:]:
            if ancestor in stage_by_pid:
                folded[i] = stage_by_pid[ancestor]
                break
    return folded


def build_plan(
    container: str,
    snapshot: dict[str, Any],
    issues: list[dict[str, Any]],
    unknown: list[dict[str, str]],
) -> tuple[dict[str, Any], list[str]]:
    agents = snapshot_agents(snapshot)
    try:
        procs = docker_top_processes()
        tree = ProcessTree(procs) if procs else None
    except Exception:  # noqa: BLE001 - no top means marker-only classification
        tree = None
    records: list[dict[str, Any]] = []
    by_entry_key: dict[str, dict[str, Any]] = {}
    for entry in agents:
        kind = entry_kind(entry, agents, tree)
        sid = stable_id(entry, kind)
        rec = {
            "entry": entry,
            "kind": kind,
            "id": sid,
            "base": base_item(entry, kind, sid),
            "reasons": set(),
            "folded_into": None,
        }
        records.append(rec)
        by_entry_key.setdefault(json.dumps(entry, sort_keys=True), rec)

    file_reasons: dict[str, set[str]] = {}
    for issue in issues:
        kind = issue.get("kind")
        if kind == "tmp_handoff":
            old = str(issue.get("old") or "").strip()
            if old:
                file_reasons.setdefault(old, set()).add(_reason(issue))
            continue
        if kind == "tmp_argv":
            old = str(issue.get("old") or "").strip()
            if not old:
                continue
            for rec in records:
                if old in _agent_tmp_paths(rec["entry"]):
                    rec["reasons"].add(f"argv references {old}")
            continue
        entry = issue.get("entry")
        if isinstance(entry, dict):
            rec = by_entry_key.get(json.dumps(entry, sort_keys=True))
            if rec is not None:
                rec["reasons"].add(_reason(issue))

    # Processes started by an in-hc chain stage belong to that stage's item.
    stage_by_pid: dict[int, int] = {}
    for i, rec in enumerate(records):
        entry = rec["entry"]
        if rec["kind"] != "chain stage" or not row_is_hc(entry):
            continue
        try:
            pid = int(entry.get(ROW_PID))
        except (TypeError, ValueError):
            continue
        stage_by_pid[pid] = i
    for i, stage_idx in fold_chain_descendants(agents, stage_by_pid).items():
        rec = records[i]
        stage = records[stage_idx]
        rec["folded_into"] = stage
        stage["reasons"].update(rec["reasons"])

    stops: list[dict[str, Any]] = []
    comes_back: list[dict[str, Any]] = []
    cannot_come_back: list[dict[str, Any]] = []
    unread_hc_kepler_cause = _unread_hc_kepler_cause(unknown)
    unread_items: list[dict[str, Any]] = []
    seen_unread: set[tuple[str, ...]] = set()
    for rec in records:
        if rec["folded_into"] is not None:
            continue
        if unread_hc_kepler_cause is not None and row_is_other(rec["entry"]):
            # While hc or kepler is unreadable, a top-only process cannot be
            # tied to a session that was read; it is unknown, never a loss.
            item = {"part": rec["kind"], "cause": unread_hc_kepler_cause, **rec["base"]}
            key = item_key(item, _UNREAD_KEY_FIELDS)
            if key not in seen_unread:
                seen_unread.add(key)
                unread_items.append(item)
            continue
        base = dict(rec["base"])
        stops.append(base)
        if rec["reasons"]:
            item = dict(base)
            item["reasons"] = sorted(rec["reasons"])
            item["approvable"] = rec["id"] is not None
            cannot_come_back.append(item)
        else:
            comes_back.append(base)
    for path, reasons in file_reasons.items():
        item = {"kind": "file", "id": path, "agent": None, "name": None, "folder": None}
        cannot = dict(item)
        cannot["reasons"] = sorted(reasons)
        cannot["approvable"] = True
        cannot_come_back.append(cannot)

    stops.sort(key=item_key)
    comes_back.sort(key=item_key)
    cannot_come_back.sort(key=item_key)
    unread_items.sort(key=lambda item: item_key(item, _UNREAD_KEY_FIELDS))

    busy = _busy_lines(unknown)
    plan = {
        "format": PLAN_FORMAT,
        "container": container,
        "stops": stops,
        "comes_back": comes_back,
        "cannot_come_back": cannot_come_back,
        "unknown": list(unknown) + unread_items,
        "busy": bool(busy),
        "busy_reasons": sorted(_plan_busy_reason(line) for line in busy),
    }
    return plan, busy


class PlanError(ValueError):
    """A plan file is not a plan this version can compare against."""


def _require_part(plan: dict[str, Any], key: str) -> Any:
    if key not in plan:
        raise PlanError(f"missing required part: {key}")
    return plan[key]


def _validate_item(item: Any, where: str, unrevivable: bool) -> None:
    if not isinstance(item, dict):
        raise PlanError(f"part '{where}' must hold objects")
    for key in ("kind", "id", "agent", "name", "folder"):
        if key not in item:
            raise PlanError(f"item in '{where}' is missing part: {key}")
    if not isinstance(item["kind"], str) or not item["kind"]:
        raise PlanError(f"item in '{where}' has a wrong type for 'kind'")
    for key in ("id", "agent", "name", "folder"):
        if item[key] is not None and not isinstance(item[key], str):
            raise PlanError(f"item in '{where}' has a wrong type for '{key}'")
    if unrevivable:
        reasons = _require_part(item, "reasons")
        if not isinstance(reasons, list) or not all(isinstance(r, str) for r in reasons):
            raise PlanError("item in 'cannot_come_back' has a wrong type for 'reasons'")
        approvable = _require_part(item, "approvable")
        if not isinstance(approvable, bool):
            raise PlanError("item in 'cannot_come_back' has a wrong type for 'approvable'")


def validate_plan(plan: Any, container: str | None = None) -> None:
    if not isinstance(plan, dict):
        raise PlanError("plan is not a JSON object")
    fmt = _require_part(plan, "format")
    if isinstance(fmt, bool) or not isinstance(fmt, int):
        raise PlanError("part 'format' has a wrong type")
    if fmt != PLAN_FORMAT:
        raise PlanError(f"unsupported format version {fmt} (expected {PLAN_FORMAT})")
    name = _require_part(plan, "container")
    if not isinstance(name, str):
        raise PlanError("part 'container' has a wrong type")
    if container is not None and name != container:
        raise PlanError(f"plan names container {name!r}, not {container!r}")
    for key in ("stops", "comes_back", "cannot_come_back"):
        value = _require_part(plan, key)
        if not isinstance(value, list):
            raise PlanError(f"part '{key}' has a wrong type")
        for item in value:
            _validate_item(item, key, key == "cannot_come_back")
    unknown = _require_part(plan, "unknown")
    if not isinstance(unknown, list):
        raise PlanError("part 'unknown' has a wrong type")
    for u in unknown:
        if not isinstance(u, dict) or not isinstance(u.get("part"), str) or not isinstance(u.get("cause"), str):
            raise PlanError("part 'unknown' has a wrong type")
        if "kind" in u and (not isinstance(u["kind"], str) or not u["kind"]):
            raise PlanError("item in 'unknown' has a wrong type for 'kind'")
        for key in ("id", "agent", "name", "folder"):
            if key in u and u[key] is not None and not isinstance(u[key], str):
                raise PlanError(f"item in 'unknown' has a wrong type for '{key}'")
    busy = _require_part(plan, "busy")
    if not isinstance(busy, bool):
        raise PlanError("part 'busy' has a wrong type")
    reasons = _require_part(plan, "busy_reasons")
    if not isinstance(reasons, list) or not all(isinstance(r, str) for r in reasons):
        raise PlanError("part 'busy_reasons' has a wrong type")
    if busy and not reasons:
        raise PlanError("part 'busy_reasons' must list a reason when 'busy' is true")
    if not busy and reasons:
        raise PlanError("part 'busy_reasons' must be empty when 'busy' is false")


def _read_plan_file(path: str) -> dict[str, Any]:
    try:
        raw = Path(path).read_text(encoding="utf-8")
    except OSError as e:
        raise PlanError(f"cannot read {path}: {e.strerror or e}") from None
    except UnicodeDecodeError:
        raise PlanError(f"cannot read {path}: not valid UTF-8") from None
    if not raw.strip():
        raise PlanError("plan file is empty")
    try:
        plan = json.loads(raw)
    except json.JSONDecodeError as e:
        raise PlanError(f"plan is not valid JSON: {e}") from None
    if not isinstance(plan, dict):
        raise PlanError("plan is not a JSON object")
    return plan


def plan_item_label(item: dict[str, Any]) -> str:
    parts = [str(item.get("kind") or "item")]
    sid = item.get("id")
    parts.append(f"id={sid}" if isinstance(sid, str) and sid else "id=(none)")
    for key in ("agent", "name", "folder"):
        if item.get(key):
            parts.append(f"{key}={item[key]}")
    return " ".join(parts)


def _has_stable_id(item: dict[str, Any]) -> bool:
    sid = item.get("id")
    return item.get("approvable") is not False and isinstance(sid, str) and sid != ""


def _match_key(item: Any) -> tuple[str, str] | None:
    if not isinstance(item, dict) or not _has_stable_id(item):
        return None
    return (str(item.get("kind")), str(item.get("id")))


def _approved_by_key(approved: dict[str, Any]) -> dict[tuple[str, str], list[dict[str, Any]]]:
    buckets: dict[tuple[str, str], list[dict[str, Any]]] = {}
    for item in approved.get("cannot_come_back") or []:
        key = _match_key(item)
        if key is not None:
            buckets.setdefault(key, []).append(item)
    return buckets


def compare_plans(approved: dict[str, Any], current: dict[str, Any]) -> list[str]:
    """Approved-plan comparison (ADR-0021 decision 11): one-to-one matches
    on kind plus stable id only."""
    approved_items = _approved_by_key(approved)
    stops: list[str] = []
    for u in current.get("unknown") or []:
        if isinstance(u, dict):
            if u.get("kind"):
                stops.append(f"stop: unknown {plan_item_label(u)}: {u.get('cause', '')}")
            else:
                stops.append(f"stop: unknown {u.get('part', '')}: {u.get('cause', '')}")
    for item in current.get("cannot_come_back") or []:
        if not isinstance(item, dict):
            continue
        reasons = "; ".join(str(r) for r in (item.get("reasons") or []))
        label = plan_item_label(item)
        key = _match_key(item)
        if key is None:
            stops.append(f"stop: {label}: {reasons}; no stable id, cannot be approved")
            continue
        bucket = approved_items.get(key)
        if bucket:
            bucket.pop(0)
        else:
            stops.append(f"stop: {label}: {reasons}; not in the approved plan")
    return stops


def approved_loss_items(approved: dict[str, Any], final_plan: dict[str, Any]) -> list[dict[str, Any]]:
    """Items under cannot_come_back in both plans, matched one to one on kind and stable id."""
    remaining = {key: len(items) for key, items in _approved_by_key(approved).items()}
    matched: list[dict[str, Any]] = []
    for item in final_plan.get("cannot_come_back") or []:
        key = _match_key(item)
        if key is None:
            continue
        if remaining.get(key, 0) > 0:
            remaining[key] -= 1
            matched.append(item)
    return matched


def format_approved_losses(items: list[dict[str, Any]]) -> str:
    """One line naming the approved losses that are not back; handoff files are not losses."""
    labels = [
        plan_item_label(i)
        for i in items
        if isinstance(i, dict) and i.get("kind") != "file" and _has_stable_id(i)
    ]
    return "approved losses: " + "; ".join(labels) if labels else ""


def main(argv: list[str]) -> int:
    if argv and argv[0] == "validate":
        if len(argv) != 3:
            sys.exit("usage: upgrade_plan.py validate <plan-file> <container>")
        try:
            plan = _read_plan_file(argv[1])
            validate_plan(plan, argv[2])
        except PlanError as e:
            sys.exit(f"invalid approved plan: {e}")
        print(json.dumps(plan, sort_keys=True, separators=(",", ":"), ensure_ascii=True))
        return 0
    if argv and argv[0] == "compare":
        if len(argv) != 3:
            sys.exit("usage: upgrade_plan.py compare <approved-plan> <current-plan>")
        try:
            approved = _read_plan_file(argv[1])
            validate_plan(approved)
            current = _read_plan_file(argv[2])
            validate_plan(current)
        except PlanError as e:
            sys.exit(f"cannot compare plans: {e}")
        if approved["container"] != current["container"]:
            sys.exit(
                f"cannot compare plans: approved plan names container {approved['container']!r}, "
                f"not {current['container']!r}"
            )
        stops = compare_plans(approved, current)
        for line in stops:
            print(line)
        return 13 if stops else 0
    if argv and argv[0] == "approved-losses":
        if len(argv) != 3:
            sys.exit("usage: upgrade_plan.py approved-losses <approved-plan> <final-plan>")
        try:
            approved = _read_plan_file(argv[1])
            validate_plan(approved)
            final_plan = _read_plan_file(argv[2])
            validate_plan(final_plan, approved["container"])
        except PlanError as e:
            sys.exit(f"cannot list approved losses: {e}")
        print(json.dumps(approved_loss_items(approved, final_plan), sort_keys=True,
                         separators=(",", ":"), ensure_ascii=True))
        return 0
    if argv and argv[0] == "check-plan":
        if len(argv) != 2:
            sys.exit("usage: upgrade_plan.py check-plan <plan-file>")
        try:
            _read_plan_file(argv[1])
        except PlanError as e:
            sys.exit(f"upgrade_plan.py check-plan: {e}")
        return 0
    if len(argv) < 6 or argv[0] != "build":
        sys.exit(
            "usage: upgrade_plan.py build <container> <snapshot> <issues> <unknown-tsv> <busy-out> | "
            "validate <plan-file> <container> | compare <approved-plan> <current-plan> | "
            "approved-losses <approved-plan> <final-plan> | check-plan <plan-file>"
        )
    _, container, snap_path, issues_path, unknown_path, busy_out = argv[:6]
    try:
        snapshot = json.loads(Path(snap_path).read_text(encoding="utf-8"))
        issues = json.loads(Path(issues_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as e:
        sys.exit(f"cannot read plan inputs: {e}")
    if not validate_snapshot_document(snapshot) or not isinstance(issues, list):
        sys.exit("cannot read plan inputs")
    unknown = _parse_unknown(unknown_path)
    plan, busy = build_plan(container, snapshot, issues, unknown)
    Path(busy_out).write_text("".join(line + "\n" for line in busy), encoding="utf-8")
    print(json.dumps(plan, sort_keys=True, separators=(",", ":"), ensure_ascii=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
