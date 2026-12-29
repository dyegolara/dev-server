#!/usr/bin/env python3
"""The Herdr app layout document: model, remap, post-check and its RPC client.

The app keeps its spaces, tabs and panes in the core as the document "herdr-app"
(herdr-app src/mirror.rs); each pane names its terminal by address. Every walk of
that document lives here.
"""
from __future__ import annotations

import copy
import json
import subprocess
from typing import Any, Callable, Iterator, NamedTuple, TypedDict

LAYOUT_DOC_NAME = "herdr-app"
DOC_GET = "doc.get"
DOC_SET = "doc.set"

# DocRpcError kinds raised here or by a caller's gate, and the one hc kind acted
# on. hc can answer others, so kind stays a string.
KIND_CONNECT = "connect"  # hc connect did not run or exited non-zero
KIND_REPLY = "reply"  # it answered something that is not the expected reply
KIND_GATE = "gate"  # the caller did not let the call reach hc
KIND_CONFLICT = "conflict"  # hc: doc.set at a version that is no longer current


class LayoutDoc(TypedDict):
    """The document as doc.get answers it and herdr-layout.json stores it."""

    value: Any
    version: int


def written_doc(doc: Any) -> LayoutDoc | None:
    """doc when the app wrote the document; None for a null value (the app never
    did) and for no document at all (not read)."""
    return doc if isinstance(doc, dict) and doc.get("value") is not None else None


def _node_children(node: Any) -> list[Any] | None:
    c = node.get("children") if isinstance(node, dict) else None
    return c if isinstance(c, list) else None


def _content_terminal(holder: Any) -> str | None:
    """content.terminal of a block or a float: the only place a pane names an address."""
    content = holder.get("content") if isinstance(holder, dict) else None
    t = content.get("terminal") if isinstance(content, dict) else None
    return t if isinstance(t, str) else None


def _is_row_or_column(node: Any) -> bool:
    return isinstance(node, dict) and node.get("type") in ("row", "column")


def _size_weight(size: Any) -> float | None:
    """A slot's weight: none set is 1.0, a px size has none (herdr-app layout.rs)."""
    if size is None:
        return 1.0
    if isinstance(size, dict) and isinstance(size.get("weight"), (int, float)) and "px" not in size:
        return float(size["weight"])
    return None


def _remove_node(node: dict, target: dict) -> bool:
    """herdr-app Node::remove's remove_inner: the removed slot's weight goes to the
    sibling before it (else the next); a stack whose active child goes selects the
    neighbour that slides in (else the last)."""
    c = _node_children(node)
    if c is None:
        return False
    for i, n in enumerate(c):
        if n is not target:
            continue
        removed = c.pop(i)
        if _is_row_or_column(node) and c:
            j = max(i - 1, 0)
            gone, w = _size_weight(removed.get("size")), _size_weight(c[j].get("size"))
            if gone is not None and w is not None:
                c[j]["size"] = {"weight": w + gone}
        if node.get("type") == "stack" and node.get("active") == removed.get("id"):
            nxt = c[i] if i < len(c) else (c[-1] if c else None)
            node["active"] = nxt.get("id") if isinstance(nxt, dict) else None
        return True
    return any(_remove_node(n, target) for n in c if isinstance(n, dict))


def _collapse(node: dict) -> None:
    """herdr-app collapse: below the root an emptied row/column goes and one left with
    a single child gives way to it (the child takes its size); stacks stay."""
    c = _node_children(node)
    if c is None:
        return
    for n in c:
        if isinstance(n, dict):
            _collapse(n)
    if node.get("type") == "stack":
        return
    c[:] = [n for n in c if not (_is_row_or_column(n) and not _node_children(n))]
    for i, n in enumerate(c):
        kids = _node_children(n)
        if _is_row_or_column(n) and kids is not None and len(kids) == 1 and isinstance(kids[0], dict):
            only = kids[0]
            if "size" in n:
                only["size"] = n["size"]
            else:
                only.pop("size", None)
            c[i] = only


def _blocks(node: Any) -> list[dict]:
    """Every block naming a terminal, in tab order (children only, as herdr-app walks)."""
    if not isinstance(node, dict):
        return []
    if node.get("type") == "block":
        return [node] if _content_terminal(node) is not None else []
    return [b for n in (_node_children(node) or []) for b in _blocks(n)]


def _nodes(node: Any) -> list[dict]:
    if not isinstance(node, dict):
        return []
    return [node] + [m for n in (_node_children(node) or []) for m in _nodes(n)]


def _panes(root: Any) -> list[dict]:
    """Every pane of a tab naming a terminal: its blocks in tab order, then its floats."""
    floats = [f for n in _nodes(root) for f in (n.get("floating") or []) if _content_terminal(f) is not None]
    return _blocks(root) + floats


def _is_pane(node: dict) -> bool:
    """herdr-app is_pane: a block showing a terminal or a mod."""
    content = node.get("content")
    return node.get("type") == "block" and isinstance(content, dict) and ("terminal" in content or "mod" in content)


def _tabs(doc: Any) -> Iterator[tuple[dict, dict]]:
    """(space, tab) for every tab of the document value; whatever is not an object is skipped."""
    if not isinstance(doc, dict) or not isinstance(doc.get("spaces"), list):
        return
    for space in doc["spaces"]:
        if isinstance(space, dict) and isinstance(space.get("tabs"), list):
            for tab in space["tabs"]:
                if isinstance(tab, dict):
                    yield space, tab


def document_tab_of(doc: Any, address: str) -> tuple[str, str] | None:
    """(space id, tab id) of the layout document tab whose layout or floating
    panes show terminal `address`, else None. `doc` is the document value
    (the snapshot's herdr-layout.json "value"); None means none."""
    for space, tab in _tabs(doc):
        if any(_content_terminal(p) == address for p in _panes(tab.get("root"))):
            return space.get("id") or "", tab.get("id") or ""
    return None


def _remap_tab(tab: dict, addr_map: dict[str, str]) -> bool:
    """Remaps one tab in place; True when it lost a pane or float and has no pane or float left."""
    root = tab.get("root")
    if not isinstance(root, dict):
        return False
    lost = False
    for block in _blocks(root):
        if _content_terminal(block) not in addr_map:
            if block is root:
                # A dead root pane becomes an empty row, which can still hold floats.
                del root["content"]
                root.update(type="row", children=[])
            else:
                _remove_node(root, block)
                _collapse(root)
            lost = True
    for block in _blocks(root):
        block["content"]["terminal"] = addr_map[block["content"]["terminal"]]
    for node in _nodes(root):
        floats = node.get("floating")
        if not isinstance(floats, list):
            continue
        kept = []
        for f in floats:
            t = _content_terminal(f)
            if t is None:
                kept.append(f)
            elif t in addr_map:
                f["content"]["terminal"] = addr_map[t]
                kept.append(f)
            else:
                lost = True
        if kept:
            node["floating"] = kept
        else:
            node.pop("floating")
    return lost and not any(_is_pane(n) or n.get("floating") for n in _nodes(root))


def remap_layout(value: Any, addr_map: dict[str, str]) -> Any:
    """The layout document with every pane on its terminal's live address.

    value is the document as the snapshot read it; addr_map is snapshot address ->
    live address. A pane (block or float) whose terminal is not in the map goes, as
    herdr-app removes a pane; a tab left with no terminal or mod pane and no float
    goes, then a space left with no tab. Every other key, id, name, folder and size
    is copied as it was. A value that is not a document (null, the app never
    connected) comes back unchanged.
    """
    doc = copy.deepcopy(value)
    for space, tab in [(s, t) for s, t in _tabs(doc) if _remap_tab(t, addr_map)]:
        space["tabs"].remove(tab)
        if not space["tabs"]:
            doc["spaces"].remove(space)
    return doc


class DocRpcError(Exception):
    """A doc.get/doc.set that did not answer a result; kind is error.data.kind when hc gave one."""

    def __init__(self, method: str, kind: str, message: str):
        super().__init__(f"{method} failed: {kind}: {message}" if message else f"{method} failed: {kind}")
        self.method, self.kind, self.message = method, kind, message


DocRpc = Callable[[str, dict], dict]


def hc_connect_rpc(argv: list[str]) -> DocRpc:
    """JSON-RPC through `hc connect` (plain mode: one request line in, one reply line out).

    argv runs one connect per call, e.g. ["hc", "connect"]. The caller gates it:
    hc connect starts a core when none runs (ADR-0016, ADR-0019).
    """
    seq = iter(range(1, 1 << 30))

    def call(method: str, params: dict) -> dict:
        req = {"jsonrpc": "2.0", "id": next(seq), "method": method, "params": params}
        try:
            r = subprocess.run(argv, input=json.dumps(req) + "\n", capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise DocRpcError(method, KIND_CONNECT, str(e)) from None
        if r.returncode != 0:
            why = (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1]
            raise DocRpcError(method, KIND_CONNECT, why)
        try:
            reply = json.loads((r.stdout.strip().splitlines() or [""])[0])
        except ValueError:
            reply = None
        if not isinstance(reply, dict):
            raise DocRpcError(method, KIND_REPLY, "hc connect answered no JSON-RPC reply")
        err = reply.get("error")
        if err is not None:
            err = err if isinstance(err, dict) else {}
            data = err.get("data") if isinstance(err.get("data"), dict) else {}
            raise DocRpcError(method, str(data.get("kind") or err.get("code") or "error"), str(err.get("message") or ""))
        res = reply.get("result")
        if not isinstance(res, dict):
            raise DocRpcError(method, KIND_REPLY, "no result")
        return res

    return call


def write_doc(rpc: DocRpc, value: Any, unless_current: bool = False) -> int | None:
    """doc.set the layout document to value at the version read_doc returns right before; one conflict re-reads
    and retries once. With unless_current, nothing is set when that read, the
    retry's included, already answers value. Returns the new version, or None when
    nothing was set; raises DocRpcError otherwise."""
    for attempt in (1, 2):
        doc = read_doc(rpc, need_value=unless_current)
        if unless_current and doc["value"] == value:
            return None
        version = doc["version"]
        try:
            new = rpc(DOC_SET, {"name": LAYOUT_DOC_NAME, "value": value, "version": version}).get("version")
        except DocRpcError as e:
            if e.kind == KIND_CONFLICT and attempt == 1:
                continue
            raise
        return new if isinstance(new, int) else version + 1
    raise AssertionError("unreachable")


def read_doc(rpc: DocRpc, need_value: bool = True) -> LayoutDoc:
    """doc.get of the layout document; a null value (see written_doc) is a valid
    result. Raises DocRpcError when the reply has no value and version;
    need_value=False is for a write_doc that does not compare: the version only."""
    res = rpc(DOC_GET, {"name": LAYOUT_DOC_NAME})
    version = res.get("version")
    if (need_value and "value" not in res) or not isinstance(version, int) or isinstance(version, bool):
        raise DocRpcError(DOC_GET, KIND_REPLY, "no value and version" if need_value else "no version")
    return {"value": res.get("value"), "version": version}


class Rewrite(NamedTuple):
    """What remap_and_write did; neither line is set when nothing was to be written."""

    value: Any  # the remapped document value
    written: str | None = None  # the line to log for a write
    failed: str | None = None  # the line to log for a failed write


def remap_and_write(rpc: DocRpc, value: Any, addr_map: dict[str, str], against_core: bool = False) -> Rewrite:
    """Remaps the document value onto live addresses and writes the result.

    By default value is the core's document as the caller just read it (the
    watcher), and a remap that changes nothing writes nothing: a write would undo
    an edit made since that read. With against_core, value is an older copy (the
    upgrade snapshot) and the result is written unless the core's current
    document already equals it."""
    new = remap_layout(value, addr_map)
    if not against_core and new == value:
        return Rewrite(new)
    try:
        version = write_doc(rpc, new, unless_current=against_core)
    except DocRpcError as e:
        cause = f"{DOC_SET} conflict after one retry: {e.message}" if e.kind == KIND_CONFLICT else str(e)
        return Rewrite(new, failed=f"herdr layout not rewritten: {cause}")
    if version is None:
        return Rewrite(new)
    return Rewrite(new, written=f"herdr layout rewritten to live addresses (version {version})")


def layout_space_mismatches(value: Any, live_labels: dict[str, dict]) -> list[dict[str, str | None]]:
    """Panes of the layout document that do not point at a live terminal of their
    space. value is the document value; live_labels is live
    address -> that terminal's labels. Each mismatch is {pane, address, space,
    terminal_space}; terminal_space is None when the address has no live terminal
    or no herdr.space label. A value that is not a document has none."""
    out: list[dict[str, str | None]] = []
    for space, tab in _tabs(value):
        sp = space.get("id")
        for pane in _panes(tab.get("root")):
            addr = _content_terminal(pane)
            labels = live_labels.get(addr) if isinstance(live_labels.get(addr), dict) else {}
            got = labels.get("herdr.space") or None
            if got != sp:
                out.append({"pane": pane.get("id"), "address": addr, "space": sp, "terminal_space": got})
    return out
