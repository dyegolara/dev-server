#!/usr/bin/env bash
# copy-repo.sh - copy the repository into a fixture without VCS or scratch
# state. Sourced by tests that mutate a copy and run its consistency checks;
# each test keeps its own ok/bad (ADR-0013).
#
# copy_repo_without_git_and_scratch <repo-root> <dest>

copy_repo_without_git_and_scratch() {
  local src="$1" dest="$2"
  mkdir -p "$dest"
  (cd "$src" && tar --exclude=.git --exclude=.scratch -cf - .) | (cd "$dest" && tar -xf -)
}
