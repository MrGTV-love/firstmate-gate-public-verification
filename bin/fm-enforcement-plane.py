#!/usr/bin/env python3
"""Authoritative Vernant & Firstmate enforcement-plane path classifier and scope guard.

Single owner of:
  - Protected enforcement-plane path classification (Vernant & Firstmate + enclosing dirs,
    plus dynamic gate scripts invoked in `.github/workflows/pr-policy-gate.yml`).
  - Component-wise O_NOFOLLOW regular-file contract validation under data/<task>/
    and single-read SHA-256 verification against state/<task-id>.meta contract=<path>@<sha256>.
  - Fail-closed Scope: parser (`strict=True` required whenever any protected path is
    present; non-protected prose/template contracts reconcile to empty scope only when
    strict is not True and zero protected paths, dynamic/gate script tokens, or overbroad wildcards appear).
  - Connector normalization (`and`, `or`, `only`, etc., including trailing punctuation).
  - Sanitized merge_base..head git diff enforcement (--no-renames, zero two-dot misses).

CLI usage:
  bin/fm-enforcement-plane.py classify --target <path> [--repo DIR] [--worktree DIR] [--json]
  bin/fm-enforcement-plane.py check-scope --meta META --target <path> [--repo DIR] [--json]
  bin/fm-enforcement-plane.py check-diff --repo DIR --base SHA --head SHA [--meta META | --taskless] [--json]
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shlex
import stat
import subprocess
import sys
from pathlib import Path


FM_PROTECTED_FILES = frozenset({
    # Spawn / promote / control / DoD / hold gates
    "bin/fm-enforcement-plane.py",
    "bin/fm-dod-lib.sh",
    "bin/fm-dod-registry.py",
    "bin/fm-slot-provision-lib.sh",
    "bin/fm-spawn.sh",
    "bin/fm-promote.sh",
    "bin/fm-control.sh",
    "bin/fm-role-lib.sh",
    "bin/fm-afk-contract.sh",
    "bin/fm-lease-lib.sh",
    "bin/fm-captain-hold.sh",
    "bin/fm-procevent.sh",
    "bin/fm-procevent-lib.sh",
    "bin/fm-procevent-lavish.sh",
    "bin/fm_slack_watch.py",
    # Preflight / CI / static guard / lint gates (fm-test-size-guard.sh is advisory only)
    "bin/fm-prepush-check.sh",
    "bin/fm-prepush-hook.sh",
    "bin/fm-fast-guards.sh",
    "bin/fm-pr-guards.sh",
    "bin/fm-guard-readiness.py",
    "bin/fm-guard-lint.sh",
    "bin/fm-guard-sites.py",
    "bin/fm-guard-refcheck.sh",
    "bin/fm-guard-registry-lib.sh",
    "bin/fm-defaults-lint.py",
    "bin/fm-correct-lint.py",
    "bin/fm-sweep-config-lint.py",
    "bin/fm-doc-audience-check.sh",
    "bin/fm-lint.sh",
    "bin/fm-lint-workflows.sh",
    "bin/fm-test-run.sh",
    "bin/fm-test-fixed-waits.py",
    # Review / merge / Cold-Verifier gates & registries
    "bin/fm-pr-auto-review.py",
    "bin/fm-pr-ready-reconcile.sh",
    "bin/fm-pr-merge.sh",
    "bin/fm_pr_gate.py",
    "bin/fm_pr_policy.py",
    "bin/fm_pr_stack.py",
    "bin/fm-pr-rebase-child.py",
    "bin/fm-ci-rerun.py",
    ".github/CODEOWNERS",
    "bin/fm-merge-local.sh",
    "bin/fm-pr-check.sh",
    "bin/fm-pr-lib.sh",
    "bin/fm-review-record.py",
    "bin/fm-review-runner.py",
    "bin/fm-review-diff.sh",
    "bin/fm-premise-redesign-check.py",
    "bin/fm-evidence-receipt.py",
    "bin/fm-merge-authority-lib.sh",
    "ci/pr-gate.py",
    "docs/cold-verifier-constitution.md",
    "docs/guards/registry.json",
    "docs/defaults/registry.json",
    ".agents/skills/agent-skill-trigger-index/triggers.json",
})

STATIC_GATE_PREFIXES = (
    ".github/workflows",
    ".github/rulesets",
    ".github/v3",
    "ci/contracts",
    "scripts/ci",
)

STATIC_ENCLOSING_DIRS = frozenset({
    ".",
    ".github",
    ".github/workflows",
    ".github/rulesets",
    ".github/v3",
    "ci",
    "ci/contracts",
    "scripts/ci",
    "bin",
    "docs",
    "docs/guards",
    "docs/defaults",
    ".agents",
    ".agents/skills",
    ".agents/skills/agent-skill-trigger-index",
})

EXCLUSION_TOP_DIRS = frozenset({"bin", "ci", "docs", "scripts", ".github", ".agents"})

ALLOWED_SCOPE_CONNECTORS = frozenset({
    "and", "or", "only", "limited", "to", "files", "paths", "in", "under",
})

SAFE_PATH_RE = re.compile(r"^[A-Za-z0-9._/*?-]+$")
SAFE_EXCL_PATH_RE = re.compile(r"^[A-Za-z0-9._/*?\[\]^!-]+$")
ROOT_FILENAME_RE = re.compile(r"^\.?[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+$")
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$|^[0-9a-fA-F]{64}$")

SCOPE_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}Scope\*{0,2}[ \t]*:(.*)$"
)
SCOPE_HEADING_RE = re.compile(r"^#{1,6}[ \t]+Scope(?:\s*:)?[ \t]*$")
ANY_HEADING_RE = re.compile(r"^#{1,6}[ \t]+\S")
EXCL_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}(?:Excluded|Out[ \t]+of[ \t]+scope)\*{0,2}[ \t]*:(.*)$",
    re.I,
)
EXCL_HEADING_RE = re.compile(
    r"^#{1,6}[ \t]+(?:Excluded|Out[ \t]+of[ \t]+scope)(?:[ \t]*:|\b|$)",
    re.I,
)
ANY_NAMED_FIELD_RE = re.compile(
    r"^[ \t]*(?:[-*+][ \t]+)?\*{0,2}[A-Za-z][A-Za-z0-9 _/-]*\*{0,2}[ \t]*:"
)
INLINE_EXCL_SPLIT_RE = re.compile(
    r"(?i)(?:^|[.;\s])(?:Excluded|Out[ \t]+of[ \t]+scope)[ \t]*:"
)

POLICY_SCRIPT_EXT_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])(?:\./)?([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.(?:py|sh|bash|ts|js|mjs|cjs|rb|pl))(?![A-Za-z0-9_./-])"
)
POLICY_RUNNER_RE = re.compile(
    r"\b(?:python(?:\d+(?:\.\d+)*)?|bash|sh|node|bun|deno)(?:\s+(?!-[mc]\b)-\S+)*\s+(?:\./)?([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+)"
)
YAML_RUN_KEY_RE = re.compile(r"^([ \t]*(?:-[ \t]+)?)run[ \t]*:[ \t]*(.*)$")
YAML_BLOCK_SCALAR_RE = re.compile(r"^[|>][0-9+-]*$")
SHELL_SCRIPT_EXT_RE = re.compile(
    r"^(?:\./)?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\.(?:py|sh|bash|ts|js|mjs|cjs|rb|pl)$"
)
SHELL_SAFE_CMD_PATH_RE = re.compile(
    r"^(?:\./)?[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*$"
)
SHELL_INTERPRETER_RE = re.compile(
    r"^(?:python(?:\d+(?:\.\d+)*)?|bash|sh|zsh|dash|ksh|node|bun|deno|tsx|ts-node|ruby|perl|source|\.)$"
)
SHELL_RESERVED_WORDS = frozenset({
    "if", "then", "elif", "else", "do", "while", "until", "!", "{", "}",
})
POSIX_SHELLS = frozenset({"sh", "bash", "zsh", "dash", "ksh"})
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
URL_RE = re.compile(r"https?://\S+")
DYNAMIC_GATE_TOKEN_RE = re.compile(
    r"(?:^|/)[a-z0-9_.-]*(?:gate|guard|hook)[a-z0-9_.-]*\.(?:py|sh|bash|ts|js|mjs|cjs|rb|pl)\b"
)


class EnforcementPlaneError(Exception):
    """Structured fail-closed enforcement-plane refusal error."""

    def __init__(self, code: str, message: str, targets: list[str] | None = None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.targets = targets or []


def _clean_git_env() -> dict[str, str]:
    strip_exact = {
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_GRAFT_FILE",
    }
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in strip_exact
        and not k.startswith("GIT_CONFIG_KEY_")
        and not k.startswith("GIT_CONFIG_VALUE_")
    }
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "diff.renames"
    env["GIT_CONFIG_VALUE_0"] = "false"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def _git_run(repo_dir: str | Path, *args: str, decode: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=decode,
        check=False,
        env=_clean_git_env(),
    )


def normalize_repo_path(raw: str, *, allow_glob: bool = False) -> tuple[str, str, bool]:
    """Validate and normalize a repo-relative path or optional directory/glob spec."""
    if not isinstance(raw, str):
        raise EnforcementPlaneError("INVALID_PATH", f"non-string path target: {raw!r}")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw) or "\x00" in raw:
        raise EnforcementPlaneError("INVALID_PATH", f"path contains control characters: {raw!r}")
    text = raw.strip()
    if not text or "\\" in text:
        raise EnforcementPlaneError("INVALID_PATH", f"empty or backslash path: {raw!r}")
    if text.startswith("/") or text.startswith("~"):
        raise EnforcementPlaneError("INVALID_PATH", f"non-repo-relative path: {raw!r}")
    while text.startswith("./") and len(text) > 2:
        text = text[2:]
    if text in (".", "./"):
        return ".", ".", True
    is_dir = text.endswith("/")
    trimmed = text.rstrip("/")
    if not trimmed or "//" in trimmed:
        raise EnforcementPlaneError("INVALID_PATH", f"malformed path segments: {raw!r}")
    parts = trimmed.split("/")
    for seg in parts:
        if not seg or seg in (".", ".."):
            raise EnforcementPlaneError("INVALID_PATH", f"traversal or empty segment in path: {raw!r}")
        if not allow_glob and ("*" in seg or "?" in seg):
            continue
    norm = "/".join(parts)
    return norm, norm.lower(), is_dir


def _o_nofollow_open_under_root(root_dir: str | Path, rel_path: str) -> bytes | None:
    """Walk rel_path from root_dir using O_NOFOLLOW; return bytes or None if absent."""
    root_str = os.fspath(root_dir)
    if not os.path.isdir(root_str):
        return None
    parts = rel_path.split("/")
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    cur_fd = -1
    try:
        cur_fd = os.open(root_str, os.O_RDONLY | os.O_DIRECTORY)
        for idx, comp in enumerate(parts):
            last = idx == len(parts) - 1
            flags = os.O_RDONLY | nofollow | (0 if last else os.O_DIRECTORY)
            try:
                nxt_fd = os.open(comp, flags, dir_fd=cur_fd)
            except FileNotFoundError:
                return None
            except OSError as exc:
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNREADABLE",
                    f"blocked symlink or unreadable gate component {comp!r} under {root_str}: {exc}",
                ) from exc
            finally:
                os.close(cur_fd)
                cur_fd = -1
            cur_fd = nxt_fd
        info = os.fstat(cur_fd)
        if not stat.S_ISREG(info.st_mode):
            raise EnforcementPlaneError(
                "PR_POLICY_GATE_UNREADABLE",
                f"{rel_path} under {root_str} is not a regular file",
            )
        chunks = []
        while True:
            chunk = os.read(cur_fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)


def _strip_yaml_comment(text: str) -> str:
    """Strip an unquoted YAML inline comment (# preceded by whitespace)."""
    in_sq = False
    in_dq = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_sq:
            if ch == "'":
                if i + 1 < n and text[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch == "#" and (i == 0 or text[i - 1] in (" ", "\t")):
                return text[:i]
        i += 1
    return text


def _unquote_yaml_scalar(val: str) -> str:
    if len(val) >= 2 and val[0] == "'" and val[-1] == "'":
        return val[1:-1].replace("''", "'")
    if len(val) >= 2 and val[0] == '"' and val[-1] == '"':
        return val[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    return val


def _preprocess_shell_command(cmd_text: str) -> str:
    """Resolve POSIX line continuations outside single quotes and strip unquoted # comments."""
    text = cmd_text.replace("\r\n", "\n").replace("\r", "\n")
    out: list[str] = []
    i = 0
    n = len(text)
    in_sq = False
    in_dq = False
    at_boundary = True
    while i < n:
        ch = text[i]
        if in_sq:
            out.append(ch)
            if ch == "'":
                in_sq = False
                at_boundary = False
            i += 1
            continue
        if in_dq:
            if ch == "\\" and i + 1 < n:
                nxt = text[i + 1]
                if nxt == "\n":
                    i += 2
                    continue
                out.append(ch)
                out.append(nxt)
                i += 2
                continue
            out.append(ch)
            if ch == '"':
                in_dq = False
                at_boundary = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "\n":
                out.append(" ")
                at_boundary = True
                i += 2
                continue
            out.append(ch)
            out.append(nxt)
            at_boundary = False
            i += 2
            continue
        if ch == "#" and at_boundary:
            while i < n and text[i] != "\n":
                i += 1
            continue
        out.append(ch)
        if ch == "'":
            in_sq = True
            at_boundary = False
        elif ch == '"':
            in_dq = True
            at_boundary = False
        elif ch in (" ", "\t", "\n", ";", "&", "|", "(", ")"):
            at_boundary = True
        elif ch in ("{", "}") and at_boundary:
            at_boundary = True
        else:
            at_boundary = False
        i += 1
    return "".join(out)


def _split_with_shlex(text: str) -> list[list[str]]:
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|\n()")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    cmds: list[list[str]] = []
    cur: list[str] = []
    for tok in lexer:
        if tok and all(ch in ";&|\n()" for ch in tok):
            if cur:
                cmds.append(cur)
                cur = []
        else:
            cur.append(tok)
    if cur:
        cmds.append(cur)
    return cmds


def _split_shell_commands(cmd_text: str) -> list[list[str]]:
    """Split shell command text into token lists for each simple command."""
    joined = _preprocess_shell_command(cmd_text)
    try:
        return _split_with_shlex(joined)
    except ValueError:
        cmds: list[list[str]] = []
        raw_lines = cmd_text.replace("\r\n", "\n").replace("\r", "\n").splitlines()
        merged_lines: list[str] = []
        buf = ""
        for raw_line in raw_lines:
            candidate = f"{buf} {raw_line}" if buf else raw_line
            stripped = candidate.rstrip()
            if stripped.endswith("\\") and not stripped.lstrip().startswith("#"):
                bs_count = len(stripped) - len(stripped.rstrip("\\"))
                if bs_count % 2 == 1:
                    buf = stripped[:-1]
                    continue
            merged_lines.append(candidate)
            buf = ""
        if buf:
            merged_lines.append(buf)
        for line in merged_lines:
            prep_line = _preprocess_shell_command(line)
            if not prep_line.strip():
                continue
            try:
                cmds.extend(_split_with_shlex(prep_line))
            except ValueError:
                for seg in re.split(r"\s*(?:&&|\|\||;;|[;|&()])\s*", prep_line.strip()):
                    parts = [p.strip("\"'") for p in seg.split() if p.strip("\"'")]
                    if parts:
                        cmds.append(parts)
        return cmds


def _extract_scripts_from_shell_command(cmd_text: str) -> list[str]:
    """Extract repo-relative gate scripts (including root-level scripts) from run: shell commands."""
    found: list[str] = []
    runner_value_flags = {
        "-w", "-x", "-q", "-r", "-W", "--require", "--config", "--import-map",
        "--env-file", "--with", "-p", "--python", "--directory", "--project",
        "--from", "--index", "--group", "--only-group", "--extra", "--package",
        "-C", "--chdir",
    }
    xargs_value_flags = {
        "-I", "-J", "-L", "-n", "-P", "-s", "-E", "-d", "-a",
        "--arg-file", "--max-args", "--max-procs", "--replace",
        "--delimiter", "--eof", "--max-lines", "--max-chars",
        "--process-slot-var",
    }
    wrapper_value_flags = {
        "env": {"-u", "-C", "--unset", "--chdir"},
        "sudo": {"-u", "-g", "-h", "-p", "-C", "-r", "-t", "-U", "--user", "--group", "--host", "--prompt", "--role", "--type"},
        "exec": {"-a"},
        "command": set(),
        "nohup": set(),
        "time": set(),
    }
    for tokens in _split_shell_commands(cmd_text):
        i = 0
        n = len(tokens)
        used_wrapper = False
        while i < n:
            tok = tokens[i]
            if tok in SHELL_RESERVED_WORDS:
                i += 1
                continue
            if ENV_ASSIGN_RE.fullmatch(tok):
                i += 1
                continue
            base = os.path.basename(tok).lower()
            if base in wrapper_value_flags:
                used_wrapper = True
                val_flags = wrapper_value_flags[base]
                i += 1
                while i < n and tokens[i].startswith("-"):
                    flag = tokens[i]
                    if flag == "--":
                        i += 1
                        break
                    if base == "env" and flag in ("-S", "--split-string") and i + 1 < n:
                        found.extend(_extract_scripts_from_shell_command(tokens[i + 1]))
                        i = n
                        break
                    if flag in val_flags and i + 1 < n:
                        i += 2
                    else:
                        i += 1
                continue
            if base == "xargs":
                used_wrapper = True
                i += 1
                while i < n:
                    flag = tokens[i]
                    if flag == "--":
                        i += 1
                        break
                    if not flag.startswith("-"):
                        break
                    if flag in xargs_value_flags and i + 1 < n:
                        i += 2
                    else:
                        i += 1
                continue
            if base in ("nice", "timeout"):
                used_wrapper = True
                i += 1
                while i < n and (tokens[i].startswith("-") or re.fullmatch(r"\d+(?:\.\d+)?[smhd]?", tokens[i])):
                    if tokens[i] in ("-n", "-s", "--signal", "-k", "--kill-after", "--adjustment") and i + 1 < n:
                        i += 2
                    else:
                        i += 1
                continue
            if base in ("uv", "poetry", "pdm", "pipenv", "hatch"):
                k = i + 1
                while k < n and tokens[k].startswith("-"):
                    if tokens[k].lower() in runner_value_flags and k + 1 < n:
                        k += 2
                    else:
                        k += 1
                if k < n and tokens[k] == "run":
                    used_wrapper = True
                    i = k + 1
                    while i < n and tokens[i].startswith("-"):
                        if tokens[i].lower() in runner_value_flags and i + 1 < n:
                            i += 2
                        else:
                            i += 1
                    continue
            if base in ("npx", "bunx"):
                used_wrapper = True
                i += 1
                while i < n and tokens[i].startswith("-"):
                    if tokens[i].lower() in ("-p", "--package", "-c") and i + 1 < n:
                        i += 2
                    else:
                        i += 1
                continue
            break
        if i >= n:
            continue
        cmd = tokens[i]
        if "://" in cmd or "$" in cmd or ">" in cmd or "<" in cmd or cmd.startswith("/") or cmd.startswith("~"):
            continue
        if cmd.startswith("./") and len(cmd) > 2 and not cmd.endswith("/") and SHELL_SAFE_CMD_PATH_RE.fullmatch(cmd):
            found.append(cmd)
            continue
        if SHELL_SCRIPT_EXT_RE.fullmatch(cmd):
            found.append(cmd)
            continue
        base = os.path.basename(cmd).lower()
        if not SHELL_INTERPRETER_RE.fullmatch(base):
            if used_wrapper and "/" in cmd and not cmd.endswith("/") and SHELL_SAFE_CMD_PATH_RE.fullmatch(cmd):
                found.append(cmd)
            continue
        j = i + 1
        if base in ("deno", "bun") and j < n and tokens[j] in ("run", "test", "check", "bundle", "compile", "x"):
            j += 1
        is_posix_shell = base in POSIX_SHELLS
        stop_flags = False
        while j < n:
            arg = tokens[j]
            if not stop_flags and arg == "--":
                stop_flags = True
                j += 1
                continue
            if not stop_flags and (arg.startswith("-") or (is_posix_shell and arg.startswith("+"))):
                arg_low = arg.lower()
                if is_posix_shell:
                    if arg_low in ("-c", "--command") or (
                        arg_low.startswith("-") and not arg_low.startswith("--") and "c" in arg_low[1:]
                    ):
                        if j + 1 < n:
                            found.extend(_extract_scripts_from_shell_command(tokens[j + 1]))
                        break
                    if arg_low in ("-o", "+o") and j + 1 < n:
                        j += 2
                        continue
                    j += 1
                    continue
                if (
                    arg_low in ("-m", "-c", "--module", "--command", "-e", "--eval", "-p", "--print")
                    or arg_low.startswith("-m")
                    or arg_low.startswith("-c")
                    or arg_low.startswith("-e")
                ):
                    break
                if arg_low in runner_value_flags and j + 1 < n:
                    j += 2
                else:
                    j += 1
                continue
            if "://" in arg or "$" in arg or ">" in arg or "<" in arg or arg.startswith("/") or arg.startswith("~"):
                break
            if arg.startswith("./") and len(arg) > 2 and not arg.endswith("/") and SHELL_SAFE_CMD_PATH_RE.fullmatch(arg):
                found.append(arg)
            elif SHELL_SCRIPT_EXT_RE.fullmatch(arg):
                found.append(arg)
            elif "/" in arg and not arg.endswith("/") and SHELL_SAFE_CMD_PATH_RE.fullmatch(arg):
                found.append(arg)
            break
    return found


def _extract_gate_scripts_from_yaml(text: str, source_label: str) -> set[str]:
    scripts: set[str] = set()
    lines = text.splitlines()
    idx = 0
    total = len(lines)
    while idx < total:
        raw_line = lines[idx]
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue
        code = URL_RE.sub("", _strip_yaml_comment(stripped))
        candidates = set(POLICY_SCRIPT_EXT_RE.findall(code))
        candidates.update(POLICY_RUNNER_RE.findall(code))

        m_run = YAML_RUN_KEY_RE.match(raw_line)
        if m_run:
            key_col = len(m_run.group(1))
            val_raw = _strip_yaml_comment(m_run.group(2)).strip()
            if YAML_BLOCK_SCALAR_RE.fullmatch(val_raw):
                block_lines: list[str] = []
                idx += 1
                while idx < total:
                    nxt = lines[idx]
                    nxt_strip = nxt.strip()
                    if not nxt_strip:
                        block_lines.append("")
                        idx += 1
                        continue
                    nxt_indent = len(nxt) - len(nxt.lstrip(" \t"))
                    if nxt_indent <= key_col:
                        break
                    block_lines.append(nxt)
                    idx += 1
                block_text = "\n".join(block_lines)
                clean_block = URL_RE.sub("", _preprocess_shell_command(block_text))
                candidates.update(POLICY_SCRIPT_EXT_RE.findall(clean_block))
                candidates.update(POLICY_RUNNER_RE.findall(clean_block))
                candidates.update(_extract_scripts_from_shell_command(block_text))
            else:
                val = _unquote_yaml_scalar(val_raw)
                candidates.update(_extract_scripts_from_shell_command(val))
                idx += 1
        else:
            idx += 1

        for cand in candidates:
            norm, low, _ = normalize_repo_path(cand)
            if norm == ".":
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNSAFE_PATH",
                    f"unsafe script reference {cand!r} in {source_label}",
                )
            scripts.add(low)
    return scripts


def _collect_pr_policy_gate_scripts(
    repo_dirs: list[str | Path],
    refs: list[str] | None = None,
) -> set[str]:
    gate_rel = ".github/workflows/pr-policy-gate.yml"
    scripts: set[str] = set()
    seen_roots: list[str] = []
    for cand_dir in repo_dirs:
        if not cand_dir:
            continue
        cand_str = os.fspath(cand_dir)
        if cand_str in seen_roots or not os.path.isdir(cand_str):
            continue
        seen_roots.append(cand_str)
        raw = _o_nofollow_open_under_root(cand_str, gate_rel)
        if raw is not None:
            try:
                text = raw.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise EnforcementPlaneError(
                    "PR_POLICY_GATE_UNREADABLE",
                    f"{gate_rel} is not valid UTF-8: {exc}",
                ) from exc
            scripts.update(_extract_gate_scripts_from_yaml(text, gate_rel))
        if refs:
            for ref in refs:
                if not ref or re.fullmatch(r"0+", ref):
                    continue
                tree = _git_run(cand_str, "ls-tree", "-z", ref, "--", gate_rel)
                if tree.returncode == 0 and tree.stdout:
                    entry = tree.stdout.split("\x00", 1)[0]
                    if entry.startswith("120000 "):
                        raise EnforcementPlaneError(
                            "PR_POLICY_GATE_SYMLINK",
                            f"{gate_rel} at ref {ref} is a symlink (mode 120000)",
                        )
                    shown = _git_run(cand_str, "show", f"{ref}:{gate_rel}")
                    if shown.returncode != 0:
                        raise EnforcementPlaneError(
                            "PR_POLICY_GATE_UNREADABLE",
                            f"cannot read {gate_rel} at ref {ref}",
                        )
                    scripts.update(
                        _extract_gate_scripts_from_yaml(shown.stdout, f"{ref}:{gate_rel}")
                    )
    return scripts


def _is_baseline_or_allowlist(low_path: str) -> bool:
    return "baseline" in low_path or "allowlist" in low_path


def _add_ancestor_dirs(enclosing_dirs: set[str], low_path: str) -> None:
    parts = [p for p in low_path.split("/") if p]
    for i in range(1, len(parts)):
        enclosing_dirs.add("/".join(parts[:i]))


def _record_repo_rel_path(
    rel: str,
    has_vernant: bool,
    extra_dirs: set[str],
    extra_files: set[str],
) -> bool:
    clean = rel.replace("\\", "/").strip("/")
    if not clean:
        return has_vernant
    low = clean.lower()
    if (
        low == "scripts/ci"
        or low.startswith("scripts/ci/")
        or low == ".github/v3"
        or low.startswith(".github/v3/")
        or low == ".github/workflows/pr-policy-gate.yml"
    ):
        has_vernant = True
    if (
        _is_baseline_or_allowlist(low)
        or low in FM_PROTECTED_FILES
        or any(low == gp or low.startswith(gp + "/") for gp in STATIC_GATE_PREFIXES)
    ):
        extra_files.add(low)
        _add_ancestor_dirs(extra_dirs, low)
    return has_vernant


def _target_static_prefixes(targets: list[str]) -> list[str]:
    prefixes: list[str] = []
    for raw in targets:
        try:
            norm, _, _ = normalize_repo_path(raw, allow_glob=True)
        except EnforcementPlaneError:
            continue
        if norm == ".":
            continue
        static_parts: list[str] = []
        for seg in norm.split("/"):
            if "*" in seg or "?" in seg or "[" in seg:
                break
            static_parts.append(seg)
        if static_parts:
            pref = "/".join(static_parts)
            if pref not in prefixes:
                prefixes.append(pref)
    return prefixes


def _walk_repo_dir(
    root_dir: Path,
    sub_prefix: str,
    has_vernant: bool,
    extra_dirs: set[str],
    extra_files: set[str],
) -> bool:
    start = root_dir / sub_prefix if sub_prefix else root_dir
    if os.path.islink(str(start)) or not os.path.isdir(str(start)):
        return has_vernant
    skip_dirs = {".git", "node_modules", "__pycache__", ".venv"}
    for cur_root, dirnames, filenames in os.walk(str(start), followlinks=False):
        kept_dirs: list[str] = []
        for dname in dirnames:
            if dname in skip_dirs:
                continue
            dpath = os.path.join(cur_root, dname)
            if os.path.islink(dpath) or os.path.lexists(os.path.join(dpath, ".git")):
                continue
            rel_d = os.path.relpath(dpath, str(root_dir)).replace(os.sep, "/")
            has_vernant = _record_repo_rel_path(rel_d, has_vernant, extra_dirs, extra_files)
            kept_dirs.append(dname)
        dirnames[:] = kept_dirs
        for fname in filenames:
            fpath = os.path.join(cur_root, fname)
            rel_f = os.path.relpath(fpath, str(root_dir)).replace(os.sep, "/")
            has_vernant = _record_repo_rel_path(rel_f, has_vernant, extra_dirs, extra_files)
    return has_vernant


def _dir_has_vernant_markers(
    repo_dirs: list[str | Path],
    targets: list[str] | None = None,
    refs: list[str] | None = None,
) -> tuple[bool, set[str], set[str]]:
    """Detect Vernant repository markers and repo-wide tracked/local protected paths."""
    has_vernant = False
    extra_dirs: set[str] = set()
    extra_files: set[str] = set()
    target_prefixes = _target_static_prefixes(targets or [])
    for d in repo_dirs:
        if not d or not os.path.isdir(os.fspath(d)):
            continue
        p = Path(d)
        for marker in ("scripts/ci", ".github/v3", ".github/workflows/pr-policy-gate.yml"):
            if os.path.lexists(str(p / marker)):
                has_vernant = True
        listed = _git_run(p, "ls-files", "-z", decode=False)
        if listed.returncode == 0:
            if listed.stdout:
                for raw_rel in listed.stdout.split(b"\x00"):
                    if not raw_rel:
                        continue
                    rel = raw_rel.decode("utf-8", errors="replace")
                    has_vernant = _record_repo_rel_path(rel, has_vernant, extra_dirs, extra_files)
            if target_prefixes:
                untracked = _git_run(
                    p, "ls-files", "-z", "--others", "--exclude-standard", "--", *target_prefixes, decode=False
                )
                if untracked.returncode == 0 and untracked.stdout:
                    for raw_rel in untracked.stdout.split(b"\x00"):
                        if not raw_rel:
                            continue
                        rel = raw_rel.decode("utf-8", errors="replace")
                        has_vernant = _record_repo_rel_path(rel, has_vernant, extra_dirs, extra_files)
                for pref in target_prefixes:
                    has_vernant = _walk_repo_dir(p, pref, has_vernant, extra_dirs, extra_files)
        else:
            has_vernant = _walk_repo_dir(p, "", has_vernant, extra_dirs, extra_files)
        if refs:
            for ref in refs:
                if not ref or re.fullmatch(r"0+", ref):
                    continue
                tree = _git_run(p, "ls-tree", "-r", "-z", "--name-only", ref, decode=False)
                if tree.returncode == 0 and tree.stdout:
                    for raw_rel in tree.stdout.split(b"\x00"):
                        if not raw_rel:
                            continue
                        rel = raw_rel.decode("utf-8", errors="replace")
                        has_vernant = _record_repo_rel_path(rel, has_vernant, extra_dirs, extra_files)
    return has_vernant, extra_dirs, extra_files


def _target_looks_like_dir(norm: str, is_dir: bool, repo_dirs: list[str | Path], known_dirs: set[str]) -> bool:
    if is_dir or norm == "." or norm.lower() in known_dirs:
        return True
    for d in repo_dirs:
        if d and os.path.isdir(os.path.join(os.fspath(d), norm)):
            return True
    return False


def _match_prefix_wildcard(
    low_target: str,
    known_dirs: set[str],
    protected_files: set[str] | frozenset[str] = FM_PROTECTED_FILES,
) -> bool:
    if "*" not in low_target and "?" not in low_target:
        return False
    segs = low_target.split("/")
    for d in known_dirs:
        if d == ".":
            continue
        if _segment_glob_match(segs, d.split("/")):
            return True
    for pf in protected_files:
        if _segment_glob_match(segs, pf.split("/")):
            return True
    for gp in STATIC_GATE_PREFIXES:
        gp_segs = gp.split("/")
        if _segment_glob_match(segs, gp_segs) or _segment_glob_match(segs, gp_segs + ["placeholder"]):
            return True
    return False


def classify_enforcement_paths(
    targets: list[str],
    repo_dir: str | Path | None = None,
    worktree_dir: str | Path | None = None,
    refs: list[str] | None = None,
) -> dict[str, object]:
    """Classify repo-relative targets against Vernant and Firstmate enforcement-plane classes."""
    repo_dirs = [d for d in (repo_dir, worktree_dir) if d]
    normalized_targets = [normalize_repo_path(raw, allow_glob=True) for raw in targets]
    gate_scripts = _collect_pr_policy_gate_scripts(repo_dirs, refs)
    has_vernant, extra_dirs, extra_files = _dir_has_vernant_markers(
        repo_dirs, targets=targets, refs=refs
    )

    enclosing_dirs = set(STATIC_ENCLOSING_DIRS) | extra_dirs
    for pf in FM_PROTECTED_FILES:
        _add_ancestor_dirs(enclosing_dirs, pf)
    for script in gate_scripts:
        _add_ancestor_dirs(enclosing_dirs, script)
        if script.split("/", 1)[0] == "scripts":
            has_vernant = True
    if has_vernant:
        enclosing_dirs.add("scripts")

    protected_exact = set(FM_PROTECTED_FILES) | gate_scripts
    all_protected_files = protected_exact | extra_files
    results = []
    protected_targets = []
    dir_targets = set()

    for raw, (norm, low, is_dir) in zip(targets, normalized_targets):
        treat_as_dir = _target_looks_like_dir(norm, is_dir, repo_dirs, enclosing_dirs)
        reason = None
        if norm == ".":
            reason = "enclosing_root_dir"
        elif low in protected_exact:
            reason = "protected_file_or_gate_script"
        elif any(low == p or low.startswith(p + "/") for p in STATIC_GATE_PREFIXES):
            reason = "protected_subtree"
        elif _is_baseline_or_allowlist(low):
            reason = "protected_baseline_or_allowlist"
        elif low in enclosing_dirs and treat_as_dir:
            reason = "protected_parent_dir"
        elif _match_prefix_wildcard(low, enclosing_dirs, all_protected_files):
            reason = "protected_wildcard_target"
        elif any(low.startswith(s + "/") for s in gate_scripts):
            reason = "protected_gate_script"
        if reason is not None:
            protected_targets.append(norm)
            if treat_as_dir:
                dir_targets.add(low)
        results.append({
            "raw": raw,
            "norm": norm,
            "low": low,
            "is_dir": treat_as_dir,
            "protected": reason is not None,
            "reason": reason,
        })

    return {
        "entries": results,
        "protected": protected_targets,
        "dir_targets": sorted(dir_targets),
        "gate_scripts": sorted(gate_scripts),
        "enclosing_dirs": sorted(enclosing_dirs),
    }


def _strip_fences_and_comments(text: str) -> str:
    """Remove Markdown fenced blocks, HTML comments, and blank-line 4-space code blocks."""
    out_lines: list[str] = []
    in_fence = False
    fence_char = ""
    fence_len = 0
    for line in text.split("\n"):
        if not in_fence:
            m = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
            if m:
                marker = m.group(1)
                if marker[0] == "`" and "`" in line[m.end():]:
                    out_lines.append(line)
                    continue
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
                continue
            out_lines.append(line)
        else:
            m = re.match(rf"^ {{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ \t]*$", line)
            if m:
                in_fence = False
                fence_char = ""
                fence_len = 0
    if in_fence:
        raise EnforcementPlaneError(
            "CONTRACT_UNCLOSED_FENCE",
            "contract contains an unclosed fenced code block",
        )
    joined = "\n".join(out_lines)
    # Strip balanced HTML comments outside fenced blocks.
    cleaned_parts: list[str] = []
    pos = 0
    while True:
        start = joined.find("<!--", pos)
        if start == -1:
            cleaned_parts.append(joined[pos:])
            break
        cleaned_parts.append(joined[pos:start])
        end = joined.find("-->", start + 4)
        if end == -1:
            raise EnforcementPlaneError(
                "CONTRACT_UNCLOSED_COMMENT",
                "contract contains an unclosed HTML comment",
            )
        pos = end + 3
    lines = "".join(cleaned_parts).split("\n")
    # Drop standalone indented code blocks that appear immediately after a blank line.
    final_lines: list[str] = []
    prev_blank = True
    in_indented_code = False
    for line in lines:
        if not line.strip():
            in_indented_code = False
            prev_blank = True
            final_lines.append(line)
            continue
        is_indented = line.startswith("    ") or line.startswith("\t")
        if in_indented_code:
            if is_indented:
                continue
            in_indented_code = False
        elif prev_blank and is_indented and not re.match(r"^[ \t]*[-*+][ \t]+", line):
            in_indented_code = True
            continue
        prev_blank = False
        final_lines.append(line)
    return "\n".join(final_lines)


def _extract_scope_and_excluded_blocks(cleaned: str) -> tuple[str, list[str]]:
    """Extract the unique Scope: block and all Excluded / Out-of-scope text blocks."""
    lines = cleaned.split("\n")
    scope_blocks: list[str] = []
    excluded_blocks: list[str] = []
    idx = 0
    total = len(lines)
    while idx < total:
        line = lines[idx]
        m_scope_hdr = SCOPE_HEADING_RE.match(line)
        if m_scope_hdr:
            buf: list[str] = []
            idx += 1
            while idx < total and not ANY_HEADING_RE.match(lines[idx]):
                buf.append(lines[idx])
                idx += 1
            scope_blocks.append("\n".join(buf))
            continue

        m_excl_hdr = EXCL_HEADING_RE.match(line)
        if m_excl_hdr:
            buf = []
            idx += 1
            while idx < total and not ANY_HEADING_RE.match(lines[idx]):
                buf.append(lines[idx])
                idx += 1
            excluded_blocks.append("\n".join(buf))
            continue

        m_excl_field = EXCL_FIELD_RE.match(line)
        if m_excl_field:
            buf = [m_excl_field.group(1)]
            idx += 1
            while idx < total:
                nxt = lines[idx]
                if not nxt.strip():
                    idx += 1
                    break
                if ANY_HEADING_RE.match(nxt) or ANY_NAMED_FIELD_RE.match(nxt):
                    break
                if re.match(r"^[-*+][ \t]+", nxt):
                    break
                buf.append(nxt)
                idx += 1
            excluded_blocks.append("\n".join(buf))
            continue

        m_scope_field = SCOPE_FIELD_RE.match(line)
        if m_scope_field:
            buf = [m_scope_field.group(1)]
            idx += 1
            while idx < total:
                nxt = lines[idx]
                if not nxt.strip():
                    idx += 1
                    break
                if ANY_HEADING_RE.match(nxt) or ANY_NAMED_FIELD_RE.match(nxt):
                    break
                if re.match(r"^[-*+][ \t]+", nxt):
                    break
                buf.append(nxt)
                idx += 1
            scope_blocks.append("\n".join(buf))
            continue

        idx += 1

    if len(scope_blocks) == 0:
        raise EnforcementPlaneError("CONTRACT_SCOPE_EMPTY", "contract declares no Scope: block")
    if len(scope_blocks) > 1:
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"contract declares {len(scope_blocks)} Scope: blocks; expected exactly 1",
        )
    raw_scope = scope_blocks[0]
    m_split = INLINE_EXCL_SPLIT_RE.search(raw_scope)
    if m_split:
        scope_part = raw_scope[: m_split.start()]
        excluded_blocks.append(raw_scope[m_split.end():])
    else:
        scope_part = raw_scope
    return scope_part, excluded_blocks


def _tokenize_scope_text(text: str, *, strict_mode: bool) -> list[tuple[str, bool]]:
    """Tokenize Scope or Excluded text, preserving backtick delimiters for strict validation."""
    if strict_mode:
        if text.count("`") % 2 != 0:
            raise EnforcementPlaneError("CONTRACT_SCOPE_AMBIGUOUS", "unbalanced backticks in Scope:")
        if any(ch in text for ch in "()[]"):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_AMBIGUOUS",
                "parentheses or brackets are forbidden in strict Scope: grammar",
            )
    tokens: list[tuple[str, bool]] = []
    for raw_line in text.splitlines():
        line = re.sub(r"^[ \t]*[-*+][ \t]+", "", raw_line)
        pos = 0
        n = len(line)
        while pos < n:
            ch = line[pos]
            if ch.isspace() or ch in ",;":
                pos += 1
                continue
            if ch == "`":
                end = line.find("`", pos + 1)
                if end == -1:
                    pos += 1
                    continue
                inner = line[pos + 1:end]
                pos = end + 1
                while pos < n and line[pos] in ".,;:!?":
                    pos += 1
                if strict_mode:
                    if not inner or any(c.isspace() or c in ",;()[]" for c in inner):
                        raise EnforcementPlaneError(
                            "CONTRACT_SCOPE_AMBIGUOUS",
                            f"invalid backticked Scope token `{inner}`",
                        )
                if inner:
                    tokens.append((inner, True))
                continue
            start = pos
            while pos < n and not line[pos].isspace() and line[pos] not in ",;`":
                pos += 1
            raw_tok = line[start:pos]
            if raw_tok:
                tokens.append((raw_tok, False))
    return tokens


def _validate_scope_path_spec(tok: str, was_backticked: bool) -> tuple[str, bool]:
    """Validate and normalize one strict Scope path/glob pattern."""
    raw = tok
    if not was_backticked:
        if raw in (".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad wildcard/root token {tok!r} in Scope:",
            )
        raw = raw.rstrip(".,;:!?")
        if raw in ("", ".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad or empty path token {tok!r} in Scope:",
            )
    if not raw or "\\" in raw or raw.startswith("/") or raw.startswith("~") or "//" in raw:
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"invalid repo path spec {tok!r} in Scope:",
        )
    if not SAFE_PATH_RE.fullmatch(raw):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"unsupported characters in Scope token {tok!r}",
        )
    is_dir_spec = raw.endswith("/")
    trimmed = raw.rstrip("/")
    segs = trimmed.split("/")
    if any(not s or s in (".", "..") for s in segs):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_OVERBROAD" if trimmed in (".", "..") else "CONTRACT_SCOPE_AMBIGUOUS",
            f"invalid segment in Scope token {tok!r}",
        )
    seg0 = segs[0]
    if "*" in seg0 or "?" in seg0 or seg0 in (".", "..", ".*"):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_OVERBROAD",
            f"unanchored wildcard or overbroad first segment in Scope token {tok!r}",
        )
    if not was_backticked and not is_dir_spec and "/" not in trimmed and not ROOT_FILENAME_RE.fullmatch(trimmed):
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_AMBIGUOUS",
            f"unrecognized bare word {tok!r} violates strict Scope: whitelist grammar",
        )
    return trimmed.lower(), is_dir_spec


def _extract_excluded_spec(tok: str, was_backticked: bool) -> tuple[str, bool] | None:
    raw = tok if was_backticked else tok.rstrip(".,;:!?")
    if not raw or raw in (".", "./", "..") or "\\" in raw or "//" in raw:
        return None
    if not SAFE_EXCL_PATH_RE.fullmatch(raw) or raw.startswith("/") or raw.startswith("~"):
        return None
    is_dir_spec = raw.endswith("/")
    trimmed = raw.rstrip("/")
    segs = trimmed.split("/")
    if any(not s or s in (".", "..") for s in segs):
        return None
    low = trimmed.lower()
    if (
        was_backticked
        or "/" in low
        or "*" in low
        or "?" in low
        or ("[" in low and "]" in low)
        or ROOT_FILENAME_RE.fullmatch(low)
        or low in EXCLUSION_TOP_DIRS
    ):
        return low, is_dir_spec
    return None


def _assert_non_protected_prose_safe(
    scope_text: str,
    strict_err: EnforcementPlaneError,
    *,
    repo_root: str | Path | None = None,
) -> None:
    """Permit prose/template Scope: fallback only when strict is not True and zero protected, dynamic gate, or overbroad tokens appear."""
    if not scope_text.strip():
        raise EnforcementPlaneError(
            "CONTRACT_SCOPE_EMPTY",
            "contract Scope: contains zero authorized file or directory patterns",
        )
    if scope_text.count("`") % 2 != 0:
        raise EnforcementPlaneError("CONTRACT_SCOPE_AMBIGUOUS", "unbalanced backticks in Scope:") from strict_err

    # Check raw whitespace tokens before bullet-stripping so `- Scope: * ...` never disguises `*` as a list bullet.
    for raw_ws in scope_text.split():
        cand_ws = raw_ws.strip("`()[]{}\"'")
        if cand_ws in (".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad wildcard/root token {raw_ws!r} in Scope:",
            )
        cand_stripped = cand_ws.rstrip(".,;:!?")
        if cand_stripped in (".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad wildcard/root token {raw_ws!r} in Scope:",
            )
        seg0_ws = cand_stripped.lstrip("./").split("/", 1)[0] if cand_stripped else ""
        if "*" in seg0_ws or "?" in seg0_ws:
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"unanchored wildcard or overbroad first segment {raw_ws!r} in Scope:",
            )

    dynamic_gates: set[str] = set()
    probe_dirs: list[str | Path] = []
    if repo_root:
        probe_dirs.append(repo_root)
    else:
        cwd = Path.cwd()
        if (cwd / ".github" / "workflows" / "pr-policy-gate.yml").is_file():
            probe_dirs.append(cwd)
    if probe_dirs:
        try:
            dynamic_gates = _collect_pr_policy_gate_scripts(probe_dirs, None)
        except EnforcementPlaneError as exc:
            raise strict_err from exc

    # Also scan full prose text for embedded protected paths, dynamic gate scripts/dirs, or static prefixes inside parens/paths.
    dynamic_enclosing_dirs: set[str] = set()
    for dg in dynamic_gates:
        _add_ancestor_dirs(dynamic_enclosing_dirs, dg)
        if dg.split("/", 1)[0] == "scripts":
            dynamic_enclosing_dirs.add("scripts")
    enclosing_non_root = {d for d in (STATIC_ENCLOSING_DIRS | dynamic_enclosing_dirs) if d != "."}

    prose_low = scope_text.replace("\\", "/").lower()
    if "pr-policy-gate" in prose_low:
        raise strict_err
    for pf in FM_PROTECTED_FILES:
        if pf in prose_low:
            raise strict_err
    for dg in dynamic_gates:
        if re.search(rf"(?<![a-z0-9_.-]){re.escape(dg)}(?![a-z0-9_.-])", prose_low):
            raise strict_err
    if DYNAMIC_GATE_TOKEN_RE.search(prose_low):
        raise strict_err
    for gp in (*STATIC_GATE_PREFIXES, "scripts/hooks"):
        if re.search(rf"(?<![a-z0-9_-]){re.escape(gp)}(?:/|\b)", prose_low):
            raise strict_err
    for d in sorted(enclosing_non_root):
        if re.search(rf"(?<![a-z0-9_.-]){re.escape(d)}/(?!(?:[a-z0-9_-]|\.[a-z0-9_-]))", prose_low):
            raise strict_err
    for tok, was_bt in _tokenize_scope_text(scope_text, strict_mode=False):
        raw = tok if was_bt else tok.strip("()[]{}\"'")
        if not raw:
            continue
        if not was_bt and raw in (".", "./", "..", ".*", "*."):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"overbroad wildcard/root token {tok!r} in Scope:",
            )
        if not was_bt:
            raw = raw.rstrip(".,;:!?")
            if raw in (".", "./", "..", ".*", "*."):
                raise EnforcementPlaneError(
                    "CONTRACT_SCOPE_OVERBROAD",
                    f"overbroad wildcard/root token {tok!r} in Scope:",
                )
        if not raw:
            continue
        clean = raw.replace("\\", "/")
        while clean.startswith("./") and len(clean) > 2:
            clean = clean[2:]
        trimmed = clean.rstrip("/")
        segs = trimmed.split("/") if trimmed else []
        if segs and ("*" in segs[0] or "?" in segs[0] or segs[0] in (".", "..", ".*")):
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_OVERBROAD",
                f"unanchored wildcard or overbroad first segment {tok!r} in Scope:",
            )
        if "*" in clean or "?" in clean:
            if _match_prefix_wildcard(trimmed.lower(), enclosing_non_root, FM_PROTECTED_FILES | dynamic_gates):
                raise strict_err
            continue
        low = trimmed.lower()
        if (
            low in FM_PROTECTED_FILES
            or low in dynamic_gates
            or any(low.startswith(dg + "/") for dg in dynamic_gates)
            or any(low == gp or low.startswith(gp + "/") for gp in (*STATIC_GATE_PREFIXES, "scripts/hooks"))
            or low in enclosing_non_root
            or "pr-policy-gate" in low
            or bool(DYNAMIC_GATE_TOKEN_RE.search(low))
            or _is_baseline_or_allowlist(low)
        ):
            raise strict_err


def parse_contract_scope_bytes(
    raw_bytes: bytes,
    *,
    strict: bool | None = None,
    repo_root: str | Path | None = None,
) -> tuple[list[tuple[str, bool]], list[tuple[str, bool]]]:
    """Decode and parse Scope: and Excluded:/Out of scope from exact contract bytes."""
    if b"\x00" in raw_bytes:
        raise EnforcementPlaneError("CONTRACT_UNREADABLE", "contract contains NUL bytes")
    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise EnforcementPlaneError("CONTRACT_UNREADABLE", f"contract is not UTF-8: {exc}") from exc
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    cleaned = _strip_fences_and_comments(text)
    scope_text, excluded_blocks = _extract_scope_and_excluded_blocks(cleaned)

    excluded_patterns: list[tuple[str, bool]] = []
    for block in excluded_blocks:
        for tok, was_bt in _tokenize_scope_text(block, strict_mode=False):
            spec = _extract_excluded_spec(tok, was_bt)
            if spec is not None:
                excluded_patterns.append(spec)

    scope_patterns: list[tuple[str, bool]] = []
    try:
        for tok, was_bt in _tokenize_scope_text(scope_text, strict_mode=True):
            if not was_bt and tok != "." and tok.rstrip(".,;:!?").lower() in ALLOWED_SCOPE_CONNECTORS:
                continue
            scope_patterns.append(_validate_scope_path_spec(tok, was_bt))
        if not scope_patterns:
            raise EnforcementPlaneError(
                "CONTRACT_SCOPE_EMPTY",
                "contract Scope: contains zero authorized file or directory patterns",
            )
    except EnforcementPlaneError as exc:
        if strict is True:
            raise
        _assert_non_protected_prose_safe(scope_text, exc, repo_root=repo_root)
        return [], excluded_patterns

    return scope_patterns, excluded_patterns


def _segment_glob_match(pat_segs: list[str], path_segs: list[str]) -> bool:
    """Segment-aware glob matching supporting ** over zero or more path segments."""
    memo: dict[tuple[int, int], bool] = {}

    def dfs(pi: int, ti: int) -> bool:
        key = (pi, ti)
        if key in memo:
            return memo[key]
        if pi == len(pat_segs) and ti == len(path_segs):
            res = True
        elif pi == len(pat_segs):
            res = False
        elif pat_segs[pi] == "**":
            res = dfs(pi + 1, ti) or (ti < len(path_segs) and dfs(pi, ti + 1))
        elif ti == len(path_segs):
            res = False
        else:
            res = fnmatch.fnmatchcase(path_segs[ti], pat_segs[pi]) and dfs(pi + 1, ti + 1)
        memo[key] = res
        return res

    return dfs(0, 0)


def _parse_seg_glob(pat: str) -> list[tuple[str, object]]:
    """Parse a single segment glob (*, ?, [...]) into NFA tokens matching fnmatchcase."""
    tokens: list[tuple[str, object]] = []
    i = 0
    n = len(pat)
    while i < n:
        ch = pat[i]
        if ch == "*":
            if not tokens or tokens[-1][0] != "*":
                tokens.append(("*", None))
            i += 1
        elif ch == "?":
            tokens.append(("?", None))
            i += 1
        elif ch == "[":
            j = i + 1
            if j < n and pat[j] == "!":
                j += 1
            if j < n and pat[j] == "]":
                j += 1
            while j < n and pat[j] != "]":
                j += 1
            if j >= n:
                tokens.append(("lit", "["))
                i += 1
            else:
                body = pat[i + 1 : j]
                neg = False
                if body.startswith("!"):
                    neg = True
                    body = body[1:]
                chars: set[str] = set()
                ranges: list[tuple[int, int]] = []
                k = 0
                blen = len(body)
                while k < blen:
                    if k + 2 < blen and body[k + 1] == "-":
                        lo, hi = ord(body[k]), ord(body[k + 2])
                        if lo <= hi:
                            ranges.append((lo, hi))
                        k += 3
                    else:
                        chars.add(body[k])
                        k += 1
                tokens.append(("cls", (neg, frozenset(chars), tuple(ranges))))
                i = j + 1
        else:
            tokens.append(("lit", ch))
            i += 1
    return tokens


def _token_matches_char(tok: tuple[str, object], ch: str) -> bool:
    kind, data = tok
    if kind in ("*", "?"):
        return True
    if kind == "lit":
        return ch == data
    neg, chars, ranges = data  # type: ignore[misc]
    hit = ch in chars or any(lo <= ord(ch) <= hi for lo, hi in ranges)
    return (not hit) if neg else hit


def _tokens_char_overlap(t1: tuple[str, object], t2: tuple[str, object]) -> tuple[bool, bool]:
    """Return (can_match_dot, can_match_non_dot_valid_char) for two segment NFA tokens."""
    can_dot = _token_matches_char(t1, ".") and _token_matches_char(t2, ".")
    if t1[0] in ("*", "?") and t2[0] in ("*", "?"):
        return True, True
    cands: list[str] = ["a", "z", "0", "9", "_", "-", "A", "Z", "~"]
    for tok in (t1, t2):
        if tok[0] == "lit":
            cands.append(tok[1])  # type: ignore[arg-type]
        elif tok[0] == "cls":
            _, chars, ranges = tok[1]  # type: ignore[misc]
            cands.extend(chars)
            for lo, hi in ranges:
                cands.append(chr(lo))
                cands.append(chr(hi))
                if hi > lo:
                    cands.append(chr(lo + 1))
                if lo > 1:
                    cands.append(chr(lo - 1))
                if hi < 0x10FFFF:
                    cands.append(chr(hi + 1))
    for code in range(33, 127):
        ch = chr(code)
        if ch not in ("/", ".") and ch not in cands:
            cands.append(ch)
            break
    can_non_dot = any(
        ch not in ("/", "\x00", ".")
        and _token_matches_char(t1, ch)
        and _token_matches_char(t2, ch)
        for ch in cands
    )
    return can_dot, can_non_dot


def _single_seg_globs_overlap(p: str, q: str) -> bool:
    """True if segment globs p and q can match a common valid non-empty segment (not . or ..)."""
    p_has = any(ch in p for ch in "*?[")
    q_has = any(ch in q for ch in "*?[")
    if not p_has and not q_has:
        return p == q and p not in ("", ".", "..")
    if not p_has:
        return p not in ("", ".", "..") and fnmatch.fnmatchcase(p, q)
    if not q_has:
        return q not in ("", ".", "..") and fnmatch.fnmatchcase(q, p)

    tp = _parse_seg_glob(p)
    tq = _parse_seg_glob(q)
    lp, lq = len(tp), len(tq)
    table = [[_tokens_char_overlap(tp[ip], tq[iq]) for iq in range(lq)] for ip in range(lp)]

    start = (0, 0, 0)
    queue = [start]
    seen = {start}
    while queue:
        ip, iq, dot_state = queue.pop()
        if ip == lp and iq == lq and dot_state == 3:
            return True
        if ip < lp and tp[ip][0] == "*":
            nxt = (ip + 1, iq, dot_state)
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
        if iq < lq and tq[iq][0] == "*":
            nxt = (ip, iq + 1, dot_state)
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
        if ip < lp and iq < lq:
            nip = ip if tp[ip][0] == "*" else ip + 1
            niq = iq if tq[iq][0] == "*" else iq + 1
            can_dot, can_non_dot = table[ip][iq]
            if can_dot:
                ndot = 1 if dot_state == 0 else (2 if dot_state == 1 else 3)
                nxt = (nip, niq, ndot)
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
            if can_non_dot:
                nxt = (nip, niq, 3)
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
    return False


def _segments_globs_overlap(a_segs: list[str], b_segs: list[str]) -> bool:
    """True if segment globs a_segs and b_segs can match a common non-empty repo path."""
    na, nb = len(a_segs), len(b_segs)
    start = (0, 0, False)
    queue = [start]
    seen = {start}
    while queue:
        ia, ib, non_empty = queue.pop()
        if ia == na and ib == nb and non_empty:
            return True
        if ia < na and a_segs[ia] == "**":
            nxt = (ia + 1, ib, non_empty)
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
        if ib < nb and b_segs[ib] == "**":
            nxt = (ia, ib + 1, non_empty)
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
        if ia < na and ib < nb:
            sa, sb = a_segs[ia], b_segs[ib]
            if sa == "**" and sb == "**":
                nxt = (ia, ib, True)
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
            elif sa == "**":
                if _single_seg_globs_overlap(sb, "*"):
                    nxt = (ia, ib + 1, True)
                    if nxt not in seen:
                        seen.add(nxt)
                        queue.append(nxt)
            elif sb == "**":
                if _single_seg_globs_overlap(sa, "*"):
                    nxt = (ia + 1, ib, True)
                    if nxt not in seen:
                        seen.add(nxt)
                        queue.append(nxt)
            elif _single_seg_globs_overlap(sa, sb):
                nxt = (ia + 1, ib + 1, True)
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
    return False


def _exclusion_seg_patterns(excl: str, is_dir_spec: bool) -> list[list[str]]:
    segs = excl.split("/")
    has_glob = any(ch in excl for ch in "*?[")
    if is_dir_spec or not has_glob:
        return [segs + ["**"]]
    if "/" not in excl:
        return [["**", excl, "**"]]
    return [segs]


def _exclusion_matches_file(excl: str, is_dir_spec: bool, target_low: str) -> bool:
    target_segs = target_low.split("/")
    return any(
        _segment_glob_match(esegs, target_segs)
        for esegs in _exclusion_seg_patterns(excl, is_dir_spec)
    )


def _pattern_matches_file(pattern: str, is_dir_spec: bool, target_low: str) -> bool:
    if pattern == target_low:
        return True
    if "*" not in pattern and "?" not in pattern and "[" not in pattern:
        return target_low.startswith(pattern + "/")
    if is_dir_spec and _segment_glob_match(pattern.split("/") + ["**"], target_low.split("/")):
        return True
    return _segment_glob_match(pattern.split("/"), target_low.split("/"))


def _pattern_covers_directory(pattern: str, is_dir_spec: bool, dir_low: str) -> bool:
    """True only when Scope covers the entire directory dir_low (never just one child file)."""
    if dir_low == ".":
        return False
    if pattern == dir_low or pattern == f"{dir_low}/**":
        return True
    if "*" not in pattern and "?" not in pattern and "[" not in pattern:
        return dir_low.startswith(pattern + "/")
    dir_segs = dir_low.split("/")
    pat_segs = pattern.split("/")
    if pat_segs and pat_segs[-1] == "**":
        prefix_segs = pat_segs[:-1]
        if len(prefix_segs) <= len(dir_segs) and _segment_glob_match(prefix_segs, dir_segs[: len(prefix_segs)]):
            return True
    if is_dir_spec and len(pat_segs) == len(dir_segs):
        return _segment_glob_match(pat_segs, dir_segs)
    return _segment_glob_match(pat_segs, dir_segs + ["__any__"]) and _segment_glob_match(
        pat_segs, dir_segs + ["__sub__", "__any__"]
    )


def _pattern_covers_glob_target(pattern: str, is_dir_spec: bool, target_low: str) -> bool:
    if pattern == target_low:
        return True
    static_parts: list[str] = []
    for seg in target_low.split("/"):
        if "*" in seg or "?" in seg or "[" in seg:
            break
        static_parts.append(seg)
    if static_parts:
        return _pattern_covers_directory(pattern, is_dir_spec, "/".join(static_parts))
    return False


def _exclusion_blocks_directory(
    excl: str,
    is_dir_spec: bool,
    dir_low: str,
    known_descendants: set[str] | None = None,
) -> bool:
    if dir_low == ".":
        return True
    if excl == dir_low or excl.startswith(dir_low + "/"):
        return True
    if known_descendants:
        prefix = dir_low + "/"
        for kp in known_descendants:
            if (kp == dir_low or kp.startswith(prefix)) and _exclusion_matches_file(excl, is_dir_spec, kp):
                return True
    dir_segs = dir_low.split("/") + ["**"]
    return any(
        _segments_globs_overlap(dir_segs, esegs)
        for esegs in _exclusion_seg_patterns(excl, is_dir_spec)
    )


def _pattern_list_covers_target(
    scope_patterns: list[tuple[str, bool]],
    excluded_patterns: list[tuple[str, bool]],
    target_low: str,
    treat_as_dir: bool,
    known_protected_paths: set[str] | None = None,
) -> bool:
    if treat_as_dir:
        if any(
            _exclusion_blocks_directory(ep, ed, target_low, known_protected_paths)
            for ep, ed in excluded_patterns
        ):
            return False
        return any(_pattern_covers_directory(sp, sd, target_low) for sp, sd in scope_patterns)
    if any(ch in target_low for ch in "*?["):
        target_segs = target_low.split("/")
        if any(
            _segments_globs_overlap(target_segs, esegs)
            for ep, ed in excluded_patterns
            for esegs in _exclusion_seg_patterns(ep, ed)
        ):
            return False
        return any(_pattern_covers_glob_target(sp, sd, target_low) for sp, sd in scope_patterns)
    if any(_exclusion_matches_file(ep, ed, target_low) for ep, ed in excluded_patterns):
        return False
    return any(_pattern_matches_file(sp, sd, target_low) for sp, sd in scope_patterns)


def _resolve_meta_data_dir(meta_path: str | Path, data_dir: str | Path | None) -> Path:
    if data_dir:
        return Path(data_dir)
    env_data = os.environ.get("FM_DATA_OVERRIDE")
    if env_data:
        return Path(env_data)
    env_home = os.environ.get("FM_HOME")
    if env_home:
        return Path(env_home) / "data"
    return Path(meta_path).resolve().parent.parent / "data"


def _read_authoritative_meta_contract(meta_path: str | Path) -> str:
    """Open regular non-symlink meta_path and extract unique contract=<path>@<sha256>."""
    if not meta_path:
        raise EnforcementPlaneError("CONTRACT_META_MISSING", "missing state/<task-id>.meta path")
    meta_str = os.fspath(meta_path)
    if not os.path.lexists(meta_str):
        raise EnforcementPlaneError("CONTRACT_META_MISSING", f"task meta absent: {meta_str}")
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(meta_str, os.O_RDONLY | nofollow)
    except OSError as exc:
        raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"cannot open meta {meta_str}: {exc}") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"meta is not a regular file: {meta_str}")
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        content = b"".join(chunks).decode("utf-8", errors="strict")
    except (OSError, UnicodeDecodeError) as exc:
        raise EnforcementPlaneError("CONTRACT_META_UNREADABLE", f"unreadable meta {meta_str}: {exc}") from exc
    finally:
        os.close(fd)

    pins: list[str] = []
    for line in content.replace("\r\n", "\n").splitlines():
        if line.startswith("contract="):
            pins.append(line.split("=", 1)[1].strip())
    if not pins or not any(pins):
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MISSING",
            f"task meta {meta_str} pins no contract=<path>@<sha256>",
        )
    unique = list(dict.fromkeys(pins))
    if len(unique) != 1 or len(pins) != 1:
        raise EnforcementPlaneError(
            "CONTRACT_PIN_CONFLICT",
            f"task meta {meta_str} contains conflicting or duplicate contract= lines",
        )
    pin = unique[0]
    if "@" not in pin:
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MALFORMED",
            f"contract pin in {meta_str} must be <path>@<64-hex-sha256>: {pin!r}",
        )
    cpath, csha = pin.rsplit("@", 1)
    if not cpath or not HEX64_RE.fullmatch(csha):
        raise EnforcementPlaneError(
            "CONTRACT_PIN_MALFORMED",
            f"contract pin in {meta_str} lacks valid 64-hex SHA-256: {pin!r}",
        )
    return pin


def _open_verified_contract_bytes(contract_pin: str, data_dir: Path) -> bytes:
    """Walk component-by-component with O_NOFOLLOW inside data_dir and read+hash exact bytes once."""
    cpath_raw, expected_sha = contract_pin.rsplit("@", 1)
    if "\x00" in cpath_raw or not cpath_raw.strip():
        raise EnforcementPlaneError("CONTRACT_OUTSIDE_DATA_DIR", f"invalid contract path: {cpath_raw!r}")
    if not os.path.isdir(str(data_dir)):
        raise EnforcementPlaneError("CONTRACT_OUTSIDE_DATA_DIR", f"missing data directory: {data_dir}")

    abs_data = os.path.abspath(str(data_dir))
    if os.path.islink(abs_data):
        raise EnforcementPlaneError(
            "CONTRACT_SYMLINK_OR_UNREADABLE",
            f"data directory {data_dir} must not be a symlink",
        )
    canon_data = os.path.realpath(abs_data)
    abs_cpath = os.path.abspath(cpath_raw)
    rel = None
    if abs_cpath.startswith(abs_data + os.sep):
        rel = os.path.relpath(abs_cpath, abs_data)
    elif abs_cpath.startswith(canon_data + os.sep):
        rel = os.path.relpath(abs_cpath, canon_data)
    else:
        # Handle OS ancestor symlinks (e.g. /tmp vs /private/tmp) above data_dir without following links inside data_dir.
        cparts = Path(abs_cpath).parts
        dname = os.path.basename(canon_data)
        for i in range(1, len(cparts)):
            if cparts[i] != dname:
                continue
            cand_prefix = os.path.join(*cparts[: i + 1])
            if not os.path.islink(cand_prefix):
                try:
                    if os.path.samefile(cand_prefix, canon_data):
                        rel = os.path.join(*cparts[i + 1 :]) if i + 1 < len(cparts) else ""
                        break
                except OSError:
                    continue
    if not rel:
        raise EnforcementPlaneError(
            "CONTRACT_OUTSIDE_DATA_DIR",
            f"contract path {cpath_raw} is outside data directory {data_dir}",
        )
    rel_parts = rel.split(os.sep)
    if len(rel_parts) < 2 or any(p in ("", ".", "..") for p in rel_parts):
        raise EnforcementPlaneError(
            "CONTRACT_OUTSIDE_DATA_DIR",
            f"contract path {cpath_raw} must live inside a task subdirectory of {data_dir}",
        )

    nofollow = getattr(os, "O_NOFOLLOW", 0)
    cur_fd = -1
    leaf_fd = -1
    try:
        cur_fd = os.open(canon_data, os.O_RDONLY | os.O_DIRECTORY)
        for comp in rel_parts[:-1]:
            try:
                nxt_fd = os.open(comp, os.O_RDONLY | os.O_DIRECTORY | nofollow, dir_fd=cur_fd)
            except OSError as exc:
                raise EnforcementPlaneError(
                    "CONTRACT_SYMLINK_OR_UNREADABLE",
                    f"contract parent component {comp!r} under {data_dir} is a symlink or unreadable: {exc}",
                ) from exc
            finally:
                os.close(cur_fd)
                cur_fd = -1
            cur_fd = nxt_fd
        try:
            leaf_fd = os.open(rel_parts[-1], os.O_RDONLY | nofollow, dir_fd=cur_fd)
        except OSError as exc:
            raise EnforcementPlaneError(
                "CONTRACT_SYMLINK_OR_UNREADABLE",
                f"contract file {cpath_raw} is a symlink or unreadable: {exc}",
            ) from exc
        finally:
            os.close(cur_fd)
            cur_fd = -1

        st = os.fstat(leaf_fd)
        if not stat.S_ISREG(st.st_mode):
            raise EnforcementPlaneError("CONTRACT_UNREADABLE", f"{cpath_raw} is not a regular file")

        # Reject hard-link aliasing against sibling or task brief.md.
        brief_candidates = [
            os.path.join(canon_data, *rel_parts[:-1], "brief.md"),
            os.path.join(canon_data, rel_parts[0], "brief.md"),
        ]
        for brief_cand in dict.fromkeys(brief_candidates):
            try:
                bst = os.lstat(brief_cand)
            except OSError:
                continue
            if (bst.st_dev, bst.st_ino) == (st.st_dev, st.st_ino):
                raise EnforcementPlaneError(
                    "CONTRACT_HARDLINK_TO_BRIEF",
                    f"contract {cpath_raw} is hard-linked to {brief_cand}",
                )

        chunks = []
        while True:
            chunk = os.read(leaf_fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        raw_bytes = b"".join(chunks)
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)
        if leaf_fd >= 0:
            os.close(leaf_fd)

    actual_sha = hashlib.sha256(raw_bytes).hexdigest()
    if actual_sha != expected_sha.lower():
        raise EnforcementPlaneError(
            "CONTRACT_SHA256_MISMATCH",
            f"contract SHA-256 mismatch for {cpath_raw}: expected {expected_sha.lower()}, got {actual_sha}",
        )
    return raw_bytes


def format_remedy(code: str, detail: str, paths: list[str], task_id: str = "<task-id>") -> str:
    """Return consistent plain-English block diagnostic and contract-repin remedy."""
    listed = ", ".join(paths) if paths else "<protected enforcement-plane>"
    return (
        f"enforcement-plane refused ({code}): {detail} [targets: {listed}]. "
        f"Open a plain-English hold escalation (bin/fm-captain-hold.sh hold {task_id} ...); "
        f"once approved, have the unconfined supervisor amend contract.md (Scope: + - Amendment:) "
        f"and update contract=<path>@<new_sha256> in state/{task_id}.meta."
    )


def verify_contract_pin_scope(
    meta_path: str | Path | None,
    requested_paths: list[str],
    data_dir: str | Path | None = None,
    repo_dir: str | Path | None = None,
    worktree_dir: str | Path | None = None,
    gate_refs: list[str] | None = None,
) -> dict[str, object]:
    """Verify every protected requested_path against meta_path's pinned contract Scope:."""
    classified = classify_enforcement_paths(
        requested_paths,
        repo_dir=repo_dir,
        worktree_dir=worktree_dir,
        refs=gate_refs,
    )
    if os.environ.get("FM_SLOT_CONTRACT_PIN", "").strip():
        raise EnforcementPlaneError(
            "AMBIENT_CONTRACT_PIN_FORBIDDEN",
            "ambient FM_SLOT_CONTRACT_PIN environment override is forbidden; state/<task-id>.meta owns contract=",
        )
    protected = classified["protected"]
    if not protected:
        return {"ok": True, "status": "non_protected", "protected": [], "unauthorized": []}

    if not meta_path:
        raise EnforcementPlaneError(
            "CONTRACT_META_MISSING",
            f"protected path(s) {protected} require pinned task meta contract=<path>@<sha256>",
        )
    pin = _read_authoritative_meta_contract(meta_path)
    resolved_data = _resolve_meta_data_dir(meta_path, data_dir)
    raw_bytes = _open_verified_contract_bytes(pin, resolved_data)
    scope_patterns, excluded_patterns = parse_contract_scope_bytes(
        raw_bytes,
        strict=True,
        repo_root=repo_dir or worktree_dir,
    )

    known_protected_paths = (
        set(FM_PROTECTED_FILES)
        | set(classified["gate_scripts"])  # type: ignore[arg-type]
        | set(classified["enclosing_dirs"])  # type: ignore[arg-type]
    )
    unauthorized = []
    for entry in classified["entries"]:
        if not entry["protected"]:
            continue
        if not _pattern_list_covers_target(
            scope_patterns,
            excluded_patterns,
            entry["low"],
            entry["is_dir"],
            known_protected_paths=known_protected_paths,
        ):
            unauthorized.append(entry["norm"])

    if unauthorized:
        raise EnforcementPlaneError(
            "SCOPE_NOT_AUTHORIZED",
            f"protected enforcement-plane path(s) {unauthorized} are excluded or absent from pinned contract Scope:",
            targets=unauthorized,
        )
    return {
        "ok": True,
        "status": "authorized",
        "protected": protected,
        "unauthorized": [],
        "contract": pin,
    }


def _resolve_merge_base(repo_dir: Path, base_ref: str, head: str, fetch_missing: bool) -> str:
    if fetch_missing:
        for ref in (base_ref, head):
            chk = _git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}")
            if chk.returncode != 0:
                _git_run(repo_dir, "fetch", "--quiet", "--no-tags", "origin", ref)
    mb = _git_run(repo_dir, "merge-base", base_ref, head)
    mb_sha = mb.stdout.strip()
    if mb.returncode != 0 or not COMMIT_SHA_RE.fullmatch(mb_sha):
        raise EnforcementPlaneError(
            "GIT_MERGE_BASE_FAILED",
            f"failed to resolve git merge-base {base_ref}..{head} in {repo_dir}: {mb.stderr.strip() or f'exit {mb.returncode}'}",
        )
    return mb_sha


def check_git_diff(
    repo_dir: str | Path,
    base_ref: str,
    head: str,
    meta_path: str | Path | None = None,
    data_dir: str | Path | None = None,
    taskless: bool = False,
    fetch_missing: bool = True,
) -> dict[str, object]:
    """Diff merge_base..head with --no-renames and enforce contract Scope: on changed files."""
    if not repo_dir or not os.path.isdir(os.fspath(repo_dir)):
        raise EnforcementPlaneError("GIT_REPO_UNAVAILABLE", f"missing git checkout {repo_dir!r}")
    if not base_ref or not head:
        raise EnforcementPlaneError("GIT_REFS_MISSING", "both --base and --head are required")

    repo = Path(repo_dir)
    merge_base = _resolve_merge_base(repo, base_ref, head, fetch_missing)
    diff = _git_run(repo, "diff", "--name-only", "--no-renames", "-z", merge_base, head, decode=False)
    if diff.returncode != 0:
        err = diff.stderr.decode("utf-8", errors="replace").strip()
        raise EnforcementPlaneError(
            "GIT_DIFF_FAILED",
            f"git diff {merge_base}..{head} failed (exit {diff.returncode}): {err}",
        )
    raw_stdout = diff.stdout or b""
    changed_files = [
        chunk.decode("utf-8", errors="strict")
        for chunk in raw_stdout.split(b"\x00")
        if chunk
    ]
    if not changed_files:
        return {"ok": True, "status": "empty_diff", "changed": [], "protected": [], "merge_base": merge_base}

    effective_meta = None if taskless else meta_path
    refs = [r for r in (base_ref, merge_base, head) if r and not re.fullmatch(r"0+", r)]
    res = verify_contract_pin_scope(
        meta_path=effective_meta,
        requested_paths=changed_files,
        data_dir=data_dir,
        repo_dir=repo,
        gate_refs=refs,
    )
    res["changed"] = changed_files
    res["merge_base"] = merge_base
    return res


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Firstmate enforcement-plane owned-paths and PR-diff guard.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Modes & guarantees:\n"
            "  classify     Classify repo-relative targets (Firstmate, Vernant, enclosing dirs, dynamic workflow gates).\n"
            "  check-scope  Verify requested paths against O_NOFOLLOW + SHA-256 pinned contract Scope: (strict=True on protected targets).\n"
            "  check-diff   Inspect merge_base..head with --no-renames and enforce pinned contract Scope: on changed files.\n"
        ),
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_cls = sub.add_parser("classify", help="Classify target paths")
    p_cls.add_argument("--repo", default="")
    p_cls.add_argument("--worktree", default="")
    p_cls.add_argument("--ref", action="append", default=[])
    p_cls.add_argument("--target", action="append", required=True)
    p_cls.add_argument("--json", action="store_true")

    p_scope = sub.add_parser("check-scope", help="Check requested paths against pinned contract meta")
    p_scope.add_argument("--meta", default="")
    p_scope.add_argument("--data-dir", default="")
    p_scope.add_argument("--repo", default="")
    p_scope.add_argument("--worktree", default="")
    p_scope.add_argument("--task-id", default="<task-id>")
    p_scope.add_argument("--ref", action="append", default=[])
    p_scope.add_argument("--target", action="append", default=[])
    p_scope.add_argument("--targets-file", default="")
    p_scope.add_argument("--json", action="store_true")

    p_diff = sub.add_parser("check-diff", help="Check PR merge_base..head diff against pinned contract meta")
    p_diff.add_argument("--repo", required=True)
    p_diff.add_argument("--base", required=True)
    p_diff.add_argument("--head", required=True)
    p_diff.add_argument("--meta", default="")
    p_diff.add_argument("--data-dir", default="")
    p_diff.add_argument("--task-id", default="<task-id>")
    p_diff.add_argument("--taskless", action="store_true")
    p_diff.add_argument("--no-fetch", action="store_true")
    p_diff.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.cmd == "classify":
            res = classify_enforcement_paths(
                args.target,
                repo_dir=args.repo or None,
                worktree_dir=args.worktree or None,
                refs=args.ref or None,
            )
            if args.json:
                print(json.dumps(res))
            else:
                for p in res["protected"]:
                    print(p)
            return 0

        if args.cmd == "check-scope":
            targets = list(args.target)
            if args.targets_file:
                with open(args.targets_file, encoding="utf-8") as handle:
                    targets.extend(line.rstrip("\n") for line in handle if line.strip())
            res = verify_contract_pin_scope(
                meta_path=args.meta or None,
                requested_paths=targets,
                data_dir=args.data_dir or None,
                repo_dir=args.repo or None,
                worktree_dir=args.worktree or None,
                gate_refs=args.ref or None,
            )
            if args.json:
                print(json.dumps(res))
            return 0

        if args.cmd == "check-diff":
            res = check_git_diff(
                repo_dir=args.repo,
                base_ref=args.base,
                head=args.head,
                meta_path=args.meta or None,
                data_dir=args.data_dir or None,
                taskless=args.taskless,
                fetch_missing=not args.no_fetch,
            )
            if args.json:
                print(json.dumps(res))
            return 0

    except EnforcementPlaneError as exc:
        err_targets = exc.targets or getattr(args, "target", []) or []
        msg = format_remedy(exc.code, exc.message, err_targets, getattr(args, "task_id", "<task-id>"))
        if getattr(args, "json", False):
            print(json.dumps({"ok": False, "code": exc.code, "error": msg}))
        print(f"error: {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
