#!/usr/bin/env bash
# no-node-path.sh - build a PATH bin dir without node for skip checks.
# Sourced by tests that verify node-dependent checks skip cleanly; each test
# keeps its own ok/bad (ADR-0013).
#
# build_no_node_path <dest>

build_no_node_path() {
  local dest="$1" tool src
  mkdir -p "$dest"
  for tool in bash sh sed tr grep sort uniq cut diff awk dirname cat head tail wc find ls mkdir; do
    src="$(command -v "$tool" 2>/dev/null || true)"
    if [ -n "$src" ]; then ln -sfn "$src" "$dest/$tool"; fi
  done
}
