#!/usr/bin/env python3
"""Fake `hc connect` for the test suites: plain JSON-RPC, one request per
stdin line, one reply per stdout line, in order.

Usage: fake_hc_connect.py <fixture-dir>

Answers doc.get / doc.set the way herdr-core does (crates/herdr-core/src/api/doc.rs):
- a never-written name reads {"value": null, "version": 0};
- doc.set is a compare-and-set: a version other than the stored one answers
  error.data.kind "conflict"; a match stores the value and answers version + 1.

Fixture files under <fixture-dir>:
- docs/<name>.json      {"value": ..., "version": N}, read and written here
- connect.log           each request line, appended as compact JSON
- connect_fails         present: print an error on stderr, exit 1, answer nothing
- connect_raw           present: print its contents instead of any reply
- doc_set_races         an integer N: the next N doc.set calls find another
                        writer bumped the version first (so they conflict)
- doc_set_race_value    present: that other writer also stores this JSON value
"""

import json
import os
import sys


def rpc_error(rid, code, kind, message, hint):
    return {"jsonrpc": "2.0", "id": rid,
            "error": {"code": code, "message": message, "data": {"kind": kind, "hint": hint}}}


def doc_path(root, name):
    return os.path.join(root, "docs", name + ".json")


def load_doc(root, name):
    try:
        with open(doc_path(root, name)) as f:
            return json.load(f)
    except FileNotFoundError:
        return {"value": None, "version": 0}


def store_doc(root, name, doc):
    path = doc_path(root, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(doc, f)
    os.replace(path + ".tmp", path)


def take_race(root):
    path = os.path.join(root, "doc_set_races")
    try:
        with open(path) as f:
            n = int(f.read().strip() or 0)
    except (FileNotFoundError, ValueError):
        return False
    if n <= 0:
        return False
    with open(path, "w") as f:
        f.write(str(n - 1))
    return True


def answer(root, req):
    rid = req.get("id")
    method = req.get("method")
    params = req.get("params") or {}
    name = params.get("name")
    if method not in ("doc.get", "doc.set"):
        return rpc_error(rid, -32601, "unknown_method", f'unknown method "{method}"', "see `hc schema`")
    if not isinstance(name, str) or not name:
        return rpc_error(rid, -32602, "invalid_params", "missing document name", "see `hc schema`")
    doc = load_doc(root, name)
    if method == "doc.get":
        return {"jsonrpc": "2.0", "id": rid, "result": doc}
    if take_race(root):
        doc = {"value": doc["value"], "version": doc["version"] + 1}
        try:
            with open(os.path.join(root, "doc_set_race_value")) as f:
                doc["value"] = json.load(f)
        except FileNotFoundError:
            pass
        store_doc(root, name, doc)
    if params.get("version") != doc["version"]:
        return rpc_error(rid, -32000, "conflict",
                         f'document "{name}" is at version {doc["version"]}, not {params.get("version")}',
                         "read doc.get and retry with its version")
    new = {"value": params.get("value"), "version": doc["version"] + 1}
    store_doc(root, name, new)
    return {"jsonrpc": "2.0", "id": rid, "result": {"version": new["version"]}}


def main():
    root = sys.argv[1]
    if os.path.exists(os.path.join(root, "connect_fails")):
        print("hc: cannot reach the core", file=sys.stderr)
        sys.exit(1)
    raw = os.path.join(root, "connect_raw")
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except ValueError:
            req = None
        with open(os.path.join(root, "connect.log"), "a") as f:
            f.write((json.dumps(req, separators=(",", ":")) if req is not None else line) + "\n")
        if os.path.exists(raw):
            with open(raw) as f:
                sys.stdout.write(f.read())
            continue
        if not isinstance(req, dict):
            reply = rpc_error(None, -32700, "parse_error", "request is not JSON", "send one JSON-RPC request per line")
        else:
            reply = answer(root, req)
        if isinstance(req, dict) and "id" not in req:
            continue
        print(json.dumps(reply, separators=(",", ":")), flush=True)


if __name__ == "__main__":
    main()
