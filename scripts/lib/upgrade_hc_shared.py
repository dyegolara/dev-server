#!/usr/bin/env python3
"""Shared hc argv classification and Herdr label assignment."""
from __future__ import annotations

import os
import re
import secrets
import shlex
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any, Callable, Iterator, NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
from upgrade_contract import (  # noqa: E402
    RECORD_AGENT,
    RECORD_ARGV,
    RECORD_CWD,
    RECORD_LABELS,
    RECORD_NAME,
    RECORD_SESSION_ID,
    RECORD_SHELL,
    ROW_ADDRESS,
    ROW_ARGV,
    ROW_CHAIN_STAGE,
    ROW_CWD,
    ROW_LABELS,
    ROW_MODE,
    ROW_NAME,
    ROW_RESUME_ID,
)

AGENTS = frozenset(
    {
        "claude",
        "grok",
        "opencode",
        "codex",
        "cursor-agent",
        "gemini",
        "pi",
        "copilot",
        "hermes",
    }
)
SHELLS = frozenset({"bash", "sh", "zsh", "dash", "fish", "ksh", "tcsh", "csh"})
# The labels a restored terminal carries: the resume record keeps these two only.
# Other labels (where, herdr.seen) are passed at relaunch but do not decide a match.
MATCH_LABELS = ("herdr.space", "herdr.tab")

# Known option tables from each CLI's `--help`. Kinds:
# flag (no value), value (one value), optional ([value]), variadic (<values...>),
# prompt (the prompt option and its value, dropped from the launch form).
_FLAG = "flag"
_VALUE = "value"
_OPTIONAL = "optional"
_VARIADIC = "variadic"
_PROMPT = "prompt"


def _option_table(*, flags=(), values=(), optional=(), variadic=(), prompt=()):
    table: dict[str, str] = {}
    for names, kind in (
        (flags, _FLAG),
        (values, _VALUE),
        (optional, _OPTIONAL),
        (variadic, _VARIADIC),
        (prompt, _PROMPT),
    ):
        for name in names:
            table[name] = kind
    return table


CLAUDE_OPTIONS = _option_table(
    flags=(
        "--allow-account-switch",
        "--allow-dangerously-skip-permissions",
        "--ax-screen-reader",
        "--bg", "--background",
        "--bare",
        "--brief",
        "--chrome",
        "-c", "--continue",
        "--dangerously-skip-permissions",
        "--desktop",
        "--disable-slash-commands",
        "--exclude-dynamic-system-prompt-sections",
        "--fork-session",
        "--forward-subagent-text",
        "-h", "--help",
        "--ide",
        "--include-hook-events",
        "--include-partial-messages",
        "--no-chrome",
        "--no-session-persistence",
        "-p", "--print",
        "--replay-user-messages",
        "--restricted",
        "--safe-mode",
        "--strict-mcp-config",
        "--tmux",
        "--verbose",
        "-v", "--version",
    ),
    values=(
        "--agent",
        "--agents",
        "--append-system-prompt",
        "--autocompact",
        "--debug-file",
        "--effort",
        "--environment",
        "--fallback-model",
        "--input-format",
        "--json-schema",
        "--max-budget-usd",
        "--model",
        "-n", "--name",
        "--output-format",
        "--permission-mode",
        "--permission-prompts",
        "--plugin-dir",
        "--plugin-url",
        "--remote-control-session-name-prefix",
        "--session-id",
        "--setting-sources",
        "--settings",
        "--system-prompt",
        "--system-prompt-snapshot",
    ),
    optional=(
        "--cloud",
        "-d", "--debug",
        "--from-pr",
        "--prompt-suggestions",
        "--remote-control",
        "-r", "--resume",
        "--teleport",
        "-w", "--worktree",
    ),
    variadic=(
        "--add-dir",
        "--allowedTools", "--allowed-tools",
        "--betas",
        "--disallowedTools", "--disallowed-tools",
        "--file",
        "--mcp-config",
        "--tools",
    ),
)

GROK_OPTIONS = _option_table(
    flags=(
        "--always-approve",
        "-c", "--continue",
        "--debug",
        "--disable-web-search",
        "--fork-session",
        "--fullscreen",
        "-h", "--help",
        "--include-partial-messages",
        "--memory-flush",
        "--minimal",
        "--no-alt-screen",
        "--no-memory",
        "--no-plan",
        "--no-subagents",
        "--oauth",
        "--restore-code",
        "-v", "--version",
        "--verbatim",
    ),
    values=(
        "--add-dir",
        "--agent",
        "--agents",
        "--allow", "--allowedTools", "--allowed-tools",
        "--cwd",
        "--debug-file",
        "--deny", "--disallowedTools",
        "--disallowed-tools",
        "--json-schema",
        "--leader-socket",
        "-m", "--model",
        "--max-turns",
        "--output-format",
        "--permission-mode",
        "--reasoning-effort", "--effort",
        "--rules",
        "-s", "--session-id",
        "--sandbox",
        "--system-prompt",
        "--system-prompt-file",
        "--system-prompt-override",
        "--tools",
        "--worktree-ref", "--ref",
    ),
    optional=(
        "--fork",
        "-p", "--single",
        "-r", "--resume",
        "-w", "--worktree",
    ),
    prompt=(
        "--prompt-file",
        "--prompt-json",
    ),
)

OPENCODE_OPTIONS = _option_table(
    flags=(
        "--standalone",
        "--auto",
        "--continue", "-c",
        "--help", "-h",
        "--version", "-v",
        "--wizard",
        "--print-logs",
    ),
    values=(
        "--server",
        "--session", "-s",
        "--completions",
        "--log-level",
    ),
    prompt=(
        "--prompt", "-p",
    ),
)

# pi --help options, used only to tell an option's value from a print flag in
# is_print_job. pi is not in OPTION_TABLES, so prompt rows for pi are not
# launched through the shared table parser (ADR-0021 decision 4).
PI_OPTIONS = _option_table(
    flags=(
        "--print", "-p",
        "--continue", "-c",
        "--resume", "-r",
        "--no-session",
        "--no-tools", "-nt",
        "--no-builtin-tools", "-nbt",
        "--no-extensions", "-ne",
        "--no-mcp",
        "--no-skills", "-ns",
        "--no-prompt-templates", "-np",
        "--no-themes",
        "--no-context-files", "-nc",
        "--verbose",
        "--approve", "-a",
        "--no-approve", "-na",
        "--offline",
        "--help", "-h",
        "--version", "-v",
    ),
    values=(
        "--provider",
        "--model",
        "--api-key",
        "--system-prompt",
        "--append-system-prompt",
        "--mode",
        "--session",
        "--session-id",
        "--fork",
        "--session-dir",
        "--agent-dir",
        "--name", "-n",
        "--models",
        "--tools", "-t",
        "--exclude-tools", "-xt",
        "--thinking",
        "--extension", "-e",
        "--skill",
        "--prompt-template",
        "--theme",
        "--use-theme",
        "--export",
        "--tui-mode",
    ),
    optional=(
        "--list-models",
    ),
)

OPTION_TABLES = {
    "claude": CLAUDE_OPTIONS,
    "grok": GROK_OPTIONS,
    "opencode": OPENCODE_OPTIONS,
}
CONTINUE_AGENTS = frozenset(OPTION_TABLES)
_PRINT_OPTION_TABLES = {**OPTION_TABLES, "pi": PI_OPTIONS}
_PRINT_FLAGS = {
    "claude": frozenset({"-p", "--print"}),
    "grok": frozenset({"-p", "--single", "--prompt-file", "--prompt-json"}),
    "pi": frozenset({"-p", "--print"}),
}
_AGENT_ALIASES = {"claude-code": "claude", "grok-build": "grok"}


def labels_match(want_labels: Any, live_labels: dict[str, str]) -> bool:
    """Shared Herdr label match for a row and a live terminal (ADR-0021 decision 4).

    Only the MATCH_LABELS keys the row carries are compared, so a legacy row
    with no labels to compare matches any live terminal.
    """
    wanted = want_labels if isinstance(want_labels, dict) else {}
    for key in MATCH_LABELS:
        if key in wanted and live_labels.get(key) != str(wanted[key]):
            return False
    return True


def sp_id() -> str:
    return "sp" + secrets.token_hex(16)


def tab_id() -> str:
    return "tb" + secrets.token_hex(16)


def basename_cmd(argv: list[str]) -> str:
    return os.path.basename(argv[0]) if argv else ""


def terminal_argv(t: dict[str, Any]) -> list[str]:
    """The foreground argv, else the launch argv: real hc omits foreground until it samples one."""
    return list((t.get("foreground") or {}).get(ROW_ARGV) or t.get(ROW_ARGV) or [])


def terminal_cwd(t: dict[str, Any]) -> str:
    """The foreground cwd, else the launch cwd."""
    return (t.get("foreground") or {}).get(ROW_CWD) or t.get(ROW_CWD) or ""


def labels_from_terminal(t: dict[str, Any]) -> dict[str, str]:
    """A terminal's labels as {key: value}: hc payloads carry an object map or a
    list of {key, val} objects (or "k=v" strings)."""
    labels: dict[str, str] = {}
    raw = t.get(ROW_LABELS) or t.get("label") or {}
    if isinstance(raw, dict):
        labels = {str(k): str(v) for k, v in raw.items()}
    elif isinstance(raw, list):
        for item in raw:
            if isinstance(item, dict):
                key = item.get("key")
                val = item.get("val")
                if key is not None and val is not None:
                    labels[str(key)] = str(val)
                    continue
            s = str(item)
            if "=" in s:
                k, v = s.split("=", 1)
                labels[k] = v
    return labels


def status_state(value: Any) -> str:
    """hc's status state string from a status object (or a legacy string); empty when absent."""
    if isinstance(value, dict):
        value = value.get("state")
    return "" if value is None else str(value)


def is_shell_name(name: str | None) -> bool:
    return os.path.basename(name or "") in SHELLS


def _subcommand_after_options(
    argv: list[str],
    table: dict[str, str],
    *,
    reject_names: frozenset[str] = frozenset(),
) -> str | None:
    """The first non-option token after the table's options, or None when not reached.

    Returns None when an option in reject_names comes before that token.
    """
    for step in _walk_guarded_option_table(argv, table, reject_names=reject_names):
        if step.name is None:
            return step.token
    return None


def _opencode_runs(argv: list[str]) -> bool:
    """True when `run` is opencode's subcommand, skipping known global options and their values."""
    return _subcommand_after_options(argv, OPENCODE_OPTIONS) == "run"


def _print_flag_in_argv(
    argv: list[str], table: dict[str, str], names: frozenset[str]
) -> bool:
    """True when a print flag is an actual option, walking tokens like launch_argv."""
    for step in _walk_option_table(argv, table):
        if step.token == "--":
            return False
        if step.name is None:
            continue
        if step.name in names:
            return True
    return False


def is_remote_control_argv(argv: list[str]) -> bool:
    """True for the `claude remote-control ...` subcommand.

    The subcommand is relaunched with its argv unchanged, before the option
    table: its options (for example `--spawn`) are not table entries and
    `remote-control` is not a prompt word.
    """
    if not argv or basename_cmd(argv) != "claude":
        return False
    return (
        _subcommand_after_options(
            argv, CLAUDE_OPTIONS, reject_names=_PRINT_FLAGS["claude"]
        )
        == "remote-control"
    )


def reaches_remote_control_subcommand(argv: list[str]) -> bool:
    """True when a claude argv reaches the remote-control subcommand.

    Unlike is_remote_control_argv, an unknown option before the subcommand is
    skipped instead of ending the walk, so the busy check keeps an argv that
    launch planning refuses on the remote-control path. After an unknown
    option, a value token cannot be told apart from the subcommand, so keep
    looking for `remote-control` past positional tokens.
    """
    if not argv or basename_cmd(argv) != "claude":
        return False
    unknown_seen = False
    for step in _walk_guarded_option_table(
        argv,
        CLAUDE_OPTIONS,
        reject_names=_PRINT_FLAGS["claude"],
        skip_unknown=True,
    ):
        if step.name is not None:
            if step.kind is None:
                unknown_seen = True
            continue
        if step.token == "remote-control":
            return True
        if not unknown_seen:
            return False
    return False


def is_print_job(argv: list[str]) -> bool:
    if not argv:
        return False
    base = basename_cmd(argv)
    if base == "claude" and is_remote_control_argv(argv):
        return False
    if base == "opencode":
        return _opencode_runs(argv)
    names = _PRINT_FLAGS.get(base)
    if names is None:
        return False
    return _print_flag_in_argv(argv, _PRINT_OPTION_TABLES[base], names)


CHAIN_LAUNCH_RE = re.compile(r"skillbook-chain-[^/\s\"']+/launch\.sh")


def chain_launch_paths(argv: list[str]) -> set[str]:
    return {str(a) for a in argv[1:] if CHAIN_LAUNCH_RE.search(str(a))}


def is_chain_launch_argv(argv: list[str]) -> bool:
    """True for a shell running a skillbook-chain launch.sh."""
    return bool(argv) and basename_cmd(argv) in SHELLS and bool(chain_launch_paths(argv))


CHAIN_TITLE_RE = re.compile(r"^chain #\d+: ")
BABYSIT_TITLE_RE = re.compile(r"^chain #\d+: babysit-pr$")
CHAIN_NAME_RE = re.compile(r"^chain-\d+-")
BABYSIT_NAME_RE = re.compile(r"^chain-\d+-babysit-pr$")


def is_babysit_pr_terminal(entry: dict[str, Any]) -> bool:
    """True only when title label and name don't conflict on the babysit-pr stage."""
    labels = labels_from_terminal(entry)
    title = labels.get("title")
    if isinstance(title, str):
        title = title.strip()
    else:
        raw = entry.get("title")
        title = raw.strip() if isinstance(raw, str) else ""
    name = entry.get(ROW_NAME)
    name = name.strip() if isinstance(name, str) else ""
    yes = False
    if title:
        if BABYSIT_TITLE_RE.match(title):
            yes = True
        elif CHAIN_TITLE_RE.match(title):
            return False
    if name:
        if BABYSIT_NAME_RE.match(name):
            yes = True
        elif CHAIN_NAME_RE.match(name):
            return False
    return yes


def is_chain_stage_entry(entry: dict[str, Any]) -> bool:
    """True for launch.sh argv or a babysit-pr terminal with a stage process under its shell."""
    return bool(
        is_chain_launch_argv(terminal_argv(entry))
        or (is_babysit_pr_terminal(entry) and entry.get(ROW_CHAIN_STAGE) is True)
    )


WRAPPER_TAIL = "; exec bash -l"


def resume_wrapper_argv(argv: list[str]) -> list[str] | None:
    """The inner agent argv of `bash -lc '<agent> --resume <id>; exec bash -l'`.

    Only that exact wrapper shape counts: bash or its path, -lc, one agent in
    AGENTS, `--resume <id>`, and nothing else before the shell tail.
    """
    if (
        len(argv) != 3
        or basename_cmd(argv[:1]) != "bash"
        or argv[1] != "-lc"
        or not isinstance(argv[2], str)
        or not argv[2].endswith(WRAPPER_TAIL)
    ):
        return None
    try:
        inner = shlex.split(argv[2][:-len(WRAPPER_TAIL)])
    except ValueError:
        return None
    if (
        len(inner) != 3
        or inner[1] != "--resume"
        or basename_cmd(inner[:1]) not in AGENTS
        or not inner[2]
    ):
        return None
    return inner


def effective_argv(argv: list[str]) -> list[str]:
    inner = resume_wrapper_argv(argv)
    return inner if inner is not None else argv


def effective_agent_name(argv: list[str]) -> str:
    return basename_cmd(effective_argv(argv))


_LONG_RESUME_OPTIONS = ("--resume", "--session-id", "--session")
_SHORT_RESUME_OPTIONS = {
    "claude": ("-r",),
    "grok": ("-r", "-s"),
    "opencode": ("-s",),
}


def parse_resume(argv: list[str]) -> str | None:
    """The one resume id parser: --resume/--session-id/--session, with = or space.

    Parsing stops at `--`. Before it, the known option tables tell an option's
    value from prompt words, so a non-resume option's value is never taken as
    the resume id.
    """
    argv = effective_argv(argv)
    base = basename_cmd(argv)
    names = _LONG_RESUME_OPTIONS + _SHORT_RESUME_OPTIONS.get(base, ())
    table = OPTION_TABLES.get(base) or {}
    for step in _walk_option_table(argv, table, custom_names=frozenset(names)):
        if step.token == "--":
            break
        if step.name is None:
            continue
        if step.name in names:
            if step.inline_value is not None:
                if step.inline_value:
                    return step.inline_value
                continue
            j = step.index + 1
            if j < len(argv) and not _is_option_token(argv[j]) and argv[j]:
                return argv[j]
            continue
    return None


def classify_argv(argv: list[str], name: str | None) -> tuple[str, str | None]:
    inner = resume_wrapper_argv(argv)
    if inner is not None:
        return ("print" if is_print_job(inner) else "tui"), parse_resume(inner)
    base = basename_cmd(argv) if argv else (name or "")
    nm = name or base
    if not argv and nm in SHELLS:
        return "shell", None
    if base in SHELLS or nm in SHELLS:
        return "shell", parse_resume(argv)
    if base in AGENTS or nm in AGENTS:
        return ("print" if is_print_job(argv) else "tui"), parse_resume(argv)
    if argv:
        return "other", parse_resume(argv)
    return "shell", None


def cwd_terminal_groups(agents: list[dict[str, Any]]) -> dict[str, list[dict[str, Any]]]:
    groups: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for ag in agents:
        key = ag.get(ROW_CWD) or ""
        groups[key].append(ag)
    return groups


def assign_herdr_labels(agents: list[dict[str, Any]], agent: dict[str, Any]) -> dict[str, str]:
    """One herdr.space per cwd; one herdr.tab per terminal. Mutates agent dicts."""
    labels = dict(agent.get(ROW_LABELS) or {})
    cwd = agent.get(ROW_CWD) or ""
    group = cwd_terminal_groups(agents).get(cwd, [agent])

    space = labels.get("herdr.space")
    if not space:
        for g in group:
            sp = (g.get(ROW_LABELS) or {}).get("herdr.space")
            if sp:
                space = sp
                break
    if not space:
        space = sp_id()
        for g in group:
            gl = dict(g.get(ROW_LABELS) or {})
            if not gl.get("herdr.space"):
                gl["herdr.space"] = space
                g[ROW_LABELS] = gl

    labels["herdr.space"] = space
    if not labels.get("herdr.tab"):
        labels["herdr.tab"] = tab_id()
    al = dict(agent.get(ROW_LABELS) or {})
    al.update(labels)
    agent[ROW_LABELS] = al
    return labels


class LaunchArgvError(ValueError):
    """The launch argv cannot be built without guessing the prompt or session."""


class LaunchArgv(NamedTuple):
    argv: list[str]
    had_prompt: bool
    uses_continue: bool


def _split_opt_value(tok: str) -> tuple[str, str | None]:
    if "=" in tok and tok.startswith("-"):
        name, value = tok.split("=", 1)
        return name, value
    return tok, None


def _is_option_token(tok: str) -> bool:
    return tok.startswith("-") and tok != "-"


class _OptionStep(NamedTuple):
    """One argv token from the option-table walk."""

    index: int
    token: str
    name: str | None
    inline_value: str | None
    kind: str | None
    values: tuple[str, ...]


def _walk_option_table(
    argv: list[str],
    table: dict[str, str],
    *,
    custom_names: frozenset[str] = frozenset(),
    unknown_takes_next: bool = False,
) -> Iterator[_OptionStep]:
    """Walk argv[1:] with the option table's kinds and `--` handling.

    Each option token carries its split name, inline value and table kind, and
    the following tokens its kind consumes (`values`). A name in
    `custom_names` yields its option token without consuming values, so the
    caller can handle it itself. A value or prompt option with no value left
    (end or before `--`) yields `values=()`; callers decide whether that is an
    error, a stop or ignored. Unknown options consume no values, except with
    `unknown_takes_next`, where a bare unknown option consumes the next single
    argv token.
    """
    i, n = 1, len(argv)
    while i < n:
        tok = argv[i]
        if tok == "--" or not _is_option_token(tok):
            yield _OptionStep(i, tok, None, None, None, ())
            i += 1
            continue
        name, inline_value = _split_opt_value(tok)
        kind = table.get(name)
        values: list[str] = []
        if kind is None and unknown_takes_next and inline_value is None:
            if i + 1 < n:
                values.append(argv[i + 1])
        elif name not in custom_names and kind is not None and inline_value is None:
            if kind == _OPTIONAL:
                if i + 1 < n and not _is_option_token(argv[i + 1]):
                    values.append(argv[i + 1])
            elif kind == _VARIADIC:
                j = i + 1
                while j < n and not _is_option_token(argv[j]):
                    values.append(argv[j])
                    j += 1
            elif kind in (_VALUE, _PROMPT):
                if i + 1 < n and argv[i + 1] != "--":
                    values.append(argv[i + 1])
        yield _OptionStep(i, tok, name, inline_value, kind, tuple(values))
        i += 1 + len(values)


def _walk_guarded_option_table(
    argv: list[str],
    table: dict[str, str],
    *,
    reject_names: frozenset[str] = frozenset(),
    skip_unknown: bool = False,
) -> Iterator[_OptionStep]:
    """Walk argv[1:] and stop at the guards shared by subcommand walks.

    `--`, a name in reject_names and a value or prompt option with no value
    end the walk. An unknown option ends it too unless skip_unknown yields it
    so the caller can keep looking past the ambiguity.
    """
    for step in _walk_option_table(argv, table):
        if step.token == "--" or (
            step.name is not None and step.name in reject_names
        ):
            return
        if step.name is not None and step.kind is None:
            if skip_unknown:
                yield step
                continue
            return
        if (
            step.inline_value is None
            and step.kind in (_VALUE, _PROMPT)
            and not step.values
        ):
            return
        yield step


def prompt_start_index(argv: list[str]) -> int | None:
    """Index in argv where the first prompt token starts, or None when absent.

    Uses the known option table so option values are not taken for prompt
    tokens; a bare unknown option conservatively consumes the next token, as
    the no-table stage scan does.
    """
    table = OPTION_TABLES.get(basename_cmd(argv))
    if table is None or len(argv) < 2:
        return None
    for step in _walk_option_table(argv, table, unknown_takes_next=True):
        if step.token == "--":
            return step.index + 1 if step.index + 1 < len(argv) else None
        if step.name is None:
            return step.index
        if step.kind is None:
            continue
        if step.kind == _PROMPT:
            if step.inline_value is None:
                return step.index + 1 if step.index + 1 < len(argv) else None
            return None
        if (
            step.inline_value is None
            and step.kind in (_VALUE, _OPTIONAL, _VARIADIC)
            and not step.values
        ):
            return None
    return None


def _parse_table_argv(argv: list[str], table: dict[str, str]) -> LaunchArgv:
    out = [argv[0]]
    had_prompt = False
    for step in _walk_option_table(argv, table):
        tok = step.token
        if tok == "--":
            had_prompt = had_prompt or step.index + 1 < len(argv)
            break
        if step.name is None:
            had_prompt = True
            continue
        name, kind = step.name, step.kind
        if kind is None:
            raise LaunchArgvError(
                f"prompt cannot be told apart with certainty: unknown option {name}"
            )
        if kind == _PROMPT:
            had_prompt = True
            if step.inline_value is None and not step.values:
                raise LaunchArgvError(
                    f"prompt cannot be told apart with certainty: option {name} has no value"
                )
            continue
        if kind == _FLAG:
            out.append(tok)
            continue
        if step.inline_value is not None:
            out.append(tok)
            continue
        if kind == _VALUE:
            if not step.values:
                raise LaunchArgvError(
                    f"prompt cannot be told apart with certainty: option {name} has no value"
                )
            out.extend([tok, step.values[0]])
            continue
        if kind == _OPTIONAL:
            out.append(tok)
            out.extend(step.values)
            continue
        if kind == _VARIADIC:
            out.append(tok)
            if not step.values:
                raise LaunchArgvError(
                    f"prompt cannot be told apart with certainty: option {name} has no value"
                )
            out.extend(step.values)
            continue
        raise AssertionError(kind)
    return LaunchArgv(out, had_prompt, False)


def launch_argv_plan(agent: dict[str, Any]) -> LaunchArgv:
    """The launched argv, whether it dropped a prompt and whether it uses --continue.

    Raises LaunchArgvError when the prompt or options cannot be told apart with
    certainty. Print jobs, shells and other programs keep their argv.
    """
    argv = list(agent.get(ROW_ARGV) or [])
    if not argv:
        return LaunchArgv(["bash"], False, False)
    if resume_wrapper_argv(argv) is not None:
        return LaunchArgv(argv, False, False)
    base = basename_cmd(argv)
    if is_remote_control_argv(argv):
        return LaunchArgv(argv, False, False)
    if is_print_job(argv):
        return LaunchArgv(argv, False, False)
    table = OPTION_TABLES.get(base)
    if table is None:
        if base in AGENTS and len(argv) > 1:
            raise LaunchArgvError(
                f"prompt cannot be told apart with certainty: agent {base} has no option table and has arguments"
            )
        return LaunchArgv(argv, False, False)
    plan = _parse_table_argv(argv, table)
    kept = plan.argv
    has_id = bool(
        agent.get(ROW_RESUME_ID) or agent.get(RECORD_SESSION_ID) or parse_resume(kept)
    )
    uses_continue = base in CONTINUE_AGENTS and not has_id
    if uses_continue and not any(tok in ("--continue", "-c") for tok in kept[1:]):
        kept.insert(1, "--continue")
    return LaunchArgv(kept or ["bash"], plan.had_prompt, uses_continue)


def launch_argv(agent: dict[str, Any]) -> list[str]:
    """The argv the upgrade and the watcher launch for a row.

    The only place that knows the prompt and --continue rules: the known option
    tables tell an option's value from the prompt; prompt words and prompt
    options are dropped; options, values and the resume/session id stay in
    order; a claude, grok or opencode TUI row without an id gets --continue;
    print jobs, shells and other programs keep their argv. A row whose prompt
    cannot be told apart raises LaunchArgvError.
    """
    return launch_argv_plan(agent).argv


def row_agent_name(row: dict[str, Any]) -> str:
    """The agent binary a row runs: wrapper inner, argv[0], or the agent/name field."""
    argv = list(row.get(ROW_ARGV) or [])
    name = (
        effective_agent_name(argv)
        if argv
        else str(row.get(RECORD_AGENT) or row.get(ROW_NAME) or "")
    )
    return _AGENT_ALIASES.get(name, name)


def _same_row(a: dict[str, Any], b: dict[str, Any]) -> bool:
    if a is b:
        return True
    aa, ba = a.get(ROW_ADDRESS), b.get(ROW_ADDRESS)
    if aa is not None and ba is not None:
        return str(aa) == str(ba)
    return a == b


def continue_conflict_reason(row: dict[str, Any], rows: list[dict[str, Any]]) -> str | None:
    """Reason a no-id row cannot use --continue beside another row of its agent in its cwd."""
    try:
        plan = launch_argv_plan(row)
    except LaunchArgvError:
        return None
    if not plan.uses_continue:
        return None
    agent = row_agent_name(row)
    cwd = row.get(ROW_CWD) or ""
    for other in rows:
        if _same_row(row, other):
            continue
        if (other.get(ROW_CWD) or "") != cwd:
            continue
        if row_agent_name(other) != agent:
            continue
        return f"--continue cannot be told apart: another {agent} row has the same cwd {cwd}"
    return None


def launch_block_reason(row: dict[str, Any], rows: list[dict[str, Any]]) -> str | None:
    """The reason a row must not launch, or None when launch_argv can build it."""
    if is_chain_stage_entry(row):
        return "chain stage (not revived)"
    try:
        launch_argv_plan(row)
    except LaunchArgvError as e:
        return str(e)
    return continue_conflict_reason(row, rows)


def row_resume_id(row: dict[str, Any]) -> str | None:
    """The row's resume id: its resume/session id field, else parsed from argv."""
    return (
        row.get(ROW_RESUME_ID)
        or row.get(RECORD_SESSION_ID)
        or parse_resume(row.get(ROW_ARGV) or [])
    )


def row_has_own_name(row: dict[str, Any]) -> bool:
    name = row.get(ROW_NAME)
    return isinstance(name, str) and name != ""


def row_match_requires_labels(row: dict[str, Any]) -> bool:
    """Only an unnamed row without a resume id compares Herdr labels."""
    return not row_has_own_name(row) and not row_resume_id(row)


def _row_program(row: dict[str, Any]) -> tuple[str, bool]:
    """The program the row runs, and whether it is a shell."""
    agent = str(row.get(RECORD_AGENT) or "")
    if agent == RECORD_SHELL:
        return "", True
    argv = list(row.get(ROW_ARGV) or [])
    prog = effective_agent_name(argv) if argv else agent
    if prog == RECORD_SHELL:
        return "", True
    return prog, prog in SHELLS


def row_matches_terminal(
    row: dict[str, Any],
    terminal: dict[str, Any],
    *,
    argv: list[str] | None = None,
    check_labels: bool | None = None,
) -> bool:
    """Shared same-session identity rule (ADR-0021 addendum 2026-12-30 §2).

    Same folder and same program: the resume id when the row has one, else the
    snapshot/launched argv equality selected by select_live_terminal. A row
    with its own name also requires the live terminal name, and then Herdr
    labels are not identity. An unnamed row without a resume id keeps the
    label match. A name alone never proves a session.
    """
    targv = list(argv) if argv is not None else terminal_argv(terminal)
    resume_id = row_resume_id(row)
    scwd = row.get(ROW_CWD) or ""
    tcwd = terminal_cwd(terminal)
    if scwd:
        if tcwd != scwd:
            return False
    elif not resume_id:
        return False
    row_name = row.get(ROW_NAME) if isinstance(row.get(ROW_NAME), str) else ""
    if row_name:
        live_name = terminal.get(ROW_NAME) if isinstance(terminal.get(ROW_NAME), str) else ""
        if live_name != row_name:
            return False
    row_prog, row_is_shell = _row_program(row)
    live_prog = effective_agent_name(targv)
    live_is_shell = is_shell_name(live_prog) or basename_cmd(targv) in SHELLS
    if row_is_shell:
        if not live_is_shell:
            return False
    elif row_prog:
        if _AGENT_ALIASES.get(live_prog, live_prog) != _AGENT_ALIASES.get(row_prog, row_prog):
            return False
    if resume_id and parse_resume(targv) != resume_id:
        return False
    want_labels = row_match_requires_labels(row) if check_labels is not False else False
    if want_labels and not labels_match(row.get(ROW_LABELS), labels_from_terminal(terminal)):
        return False
    return True


def match_row_to_live(
    live_gets: dict[str, dict[str, Any]],
    row: dict[str, Any],
    *,
    check_labels: bool | None = None,
) -> str | None:
    """The live address for a row under the shared same-session identity rule."""
    try:
        launched = launch_argv(row)
    except LaunchArgvError:
        launched = None
    return select_live_terminal(
        live_gets,
        matches=lambda argv, t: row_matches_terminal(
            row, t, argv=argv, check_labels=check_labels
        ),
        resume_id=row_resume_id(row),
        exact_argv=list(row.get(ROW_ARGV) or []),
        launched_argv=launched,
    )


class RowSpecificity(NamedTuple):
    """Claim order for live-terminal matching: resume id, Herdr labels, unchanged launch argv."""

    has_resume_id: bool
    herdr_label_count: int
    unchanged_launch_argv: bool


def row_specificity(row: dict[str, Any]) -> RowSpecificity:
    """Compute the row's claim order as defined on `RowSpecificity`.

    Takes one row in the agent shape `launch_argv` expects: a snapshot row as
    it is, or a resume-record row through `resume_row_as_agent(row)`. The
    resume predicate, Herdr label count and launched argv all come from it.
    """
    raw_labels = row.get(ROW_LABELS)
    labels = raw_labels if isinstance(raw_labels, dict) else {}
    try:
        unchanged = launch_argv(row) == list(row.get(ROW_ARGV) or [])
    except LaunchArgvError:
        unchanged = False
    return RowSpecificity(
        has_resume_id=bool(row_resume_id(row)),
        herdr_label_count=sum(1 for k in MATCH_LABELS if k in labels),
        unchanged_launch_argv=unchanged,
    )


def select_live_terminal(
    live_gets: dict[str, dict[str, Any]],
    *,
    matches: Callable[[list[str], dict[str, Any]], bool],
    resume_id: str | None,
    exact_argv: list[str],
    launched_argv: list[str] | None,
) -> str | None:
    """The live address for a row: resume id first, else exact argv over launched argv.

    `matches(argv, terminal)` is the caller's terminal filter (cwd, agent or
    labels). A row with a resume id matches by that id alone among matching
    terminals. Without one, a terminal running `exact_argv` (the snapshot argv)
    wins over one running `launched_argv`; the launched form is the fallback
    when only it is live. launched_argv is None when the row has no launch form.
    """
    launched_addr: str | None = None
    for addr, t in live_gets.items():
        argv = terminal_argv(t)
        if not matches(argv, t):
            continue
        if resume_id:
            if parse_resume(argv) == resume_id:
                return addr
            continue
        if argv == exact_argv:
            return addr
        if launched_argv is not None and argv == launched_argv and launched_addr is None:
            launched_addr = addr
    return launched_addr


def prepare_hc_run_argv(
    agents: list[dict[str, Any]],
    agent: dict[str, Any],
    *,
    outlive: bool,
    snapshot_form: bool = False,
) -> list[str]:
    labels = assign_herdr_labels(agents, agent)
    cwd = agent.get(ROW_CWD) or "/config"
    parts = ["hc", "run", "--bg"]
    if outlive:
        parts.append("--outlive-parent")
    for k, v in sorted(labels.items()):
        parts.extend(["--label", f"{k}={v}"])
    # The terminal's own name; hc refuses a second live terminal with it.
    name = agent.get(ROW_NAME)
    if name:
        parts.extend(["--name", name])
    parts.extend(["--cwd", cwd, "--"])
    # snapshot_form leaves the row's own argv unchanged for the revive fallback.
    parts.extend(
        (list(agent.get(ROW_ARGV) or []) or ["bash"]) if snapshot_form else launch_argv(agent)
    )
    return parts


def terminal_mode(argv: list[str], agent: str) -> str:
    """print/tui/shell for a terminal: wrapper inner first, then shell, then print/tui by argv."""
    inner = resume_wrapper_argv(argv)
    if inner is not None:
        return "print" if is_print_job(inner) else "tui"
    if agent == "shell":
        return "shell"
    return "print" if is_print_job(argv) else "tui"


def resume_row_as_agent(row: dict[str, Any]) -> dict[str, Any]:
    argv = list(row.get(RECORD_ARGV) or [])
    inner = resume_wrapper_argv(argv)
    agent_name = row.get(RECORD_AGENT) or ""
    session_id = row.get(RECORD_SESSION_ID) or row.get(ROW_RESUME_ID)
    if inner is not None:
        agent_name = basename_cmd(inner)
        session_id = session_id or parse_resume(inner)
    return {
        ROW_CWD: row.get(RECORD_CWD) or "",
        ROW_LABELS: dict(row.get(RECORD_LABELS) or {}),
        ROW_ARGV: argv,
        ROW_MODE: terminal_mode(argv, agent_name),
        RECORD_AGENT: agent_name,
        RECORD_SESSION_ID: session_id,
        ROW_RESUME_ID: session_id,
        ROW_NAME: row.get(RECORD_NAME) or "",
    }
