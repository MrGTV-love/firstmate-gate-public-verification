#!/usr/bin/env python3
"""fm-sweep-config-lint.py - prevent local broad test sweeps in repo config and briefs.

Enforces two invariants:
  1. .no-mistakes.yaml never configures commands.test (broad deterministic
     regression sweeps belong to exact-head CI, never a local pipeline walk).
  2. Optional --brief <path> rejects task briefs that instruct running a broad
     local sweep (fm-test-run.sh --all|--changed|--family|--lane|--proven-isolated
     without --list, or wildcard tests/*<glob>*.test.sh sweeps such as
     tests/fm-pr-merge*.test.sh).

Usage:
  fm-sweep-config-lint.py [--root DIR] [--brief PATH ...] [-h|--help]

Exit: 0 clean; 1 violation; 2 usage or unreadable config error.
"""
import argparse
import os
import re
import sys

SWEEP_FLAGS = re.compile(
    r"fm-test-run\.sh\b[^\n;|&]*(?:^|\s)--(all|changed|family|lane|proven-isolated)(?:\s|=|$)"
)
LIST_FLAGS = re.compile(r"(?:^|\s)--(?:list|list-scheduled|list-lanes|check-coverage)(?:\s|$)")
TEST_WILDCARD = re.compile(r"(?:^|[\s'\"`/])tests/[A-Za-z0-9._-]*\*[A-Za-z0-9._*-]*\.test\.sh\b")
ALLOW_OVERRIDE_RE = re.compile(r"\bFM_TEST_ALLOW_LOCAL_SWEEP\s*=\s*1\b")
DOCKER_SWEEP_RE = re.compile(
    r"\bdocker(?:[\s-]+compose)?\b[^\n;|&]*(?:(?:^|[\s/_.-])(?:pytest|unittest|parity|shard|integration|e2e|vitest|jest|tests?)(?:$|[\s/_.:-])|run[-_]?tests?)",
    re.I,
)
EXPLICIT_TEST_PATH_RE = re.compile(r"(?:^|[\s'\"`/])tests/[A-Za-z0-9._/-]+\.test\.sh\b")


def strip_yaml_comment(line):
    quote = None
    for idx, ch in enumerate(line):
        if quote:
            if ch == quote and (idx == 0 or line[idx - 1] != "\\"):
                quote = None
        elif ch in ("'", '"'):
            quote = ch
        elif ch == "#" and (idx == 0 or line[idx - 1].isspace()):
            return line[:idx]
    return line


def check_no_mistakes_yaml(root):
    path = os.path.join(root, ".no-mistakes.yaml")
    if not os.path.isfile(path):
        return []
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError as exc:
        print(f"fm-sweep-config-lint: error reading {path}: {exc}", file=sys.stderr)
        sys.exit(2)

    findings = []
    in_commands = False
    commands_indent = -1
    for lineno, raw in enumerate(lines, 1):
        code = strip_yaml_comment(raw).rstrip("\r\n")
        if not code.strip():
            continue
        indent = len(code) - len(code.lstrip(" "))
        stripped = code.strip()
        if indent == 0:
            in_commands = stripped == "commands:" or stripped.startswith("commands:")
            commands_indent = indent if in_commands else -1
            if in_commands and stripped != "commands:":
                rest = stripped[len("commands:"):].strip()
                if re.search(r"\btest\s*:", rest):
                    findings.append((
                        ".no-mistakes.yaml",
                        lineno,
                        "commands.test is configured; remove commands.test from .no-mistakes.yaml so CI owns broad deterministic sweeps",
                    ))
            continue
        if in_commands:
            if indent <= commands_indent:
                in_commands = False
                continue
            if re.match(r"^test\s*:", stripped):
                val = stripped.split(":", 1)[1].strip().strip("'\"")
                if val and val.lower() not in ("null", "~", "none", "false"):
                    findings.append((
                        ".no-mistakes.yaml",
                        lineno,
                        f"commands.test is set ({val}); remove commands.test from .no-mistakes.yaml because exact-head CI is the regression evidence",
                    ))
    return findings


def check_brief(path):
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError as exc:
        print(f"fm-sweep-config-lint: error reading brief {path}: {exc}", file=sys.stderr)
        sys.exit(2)

    findings = []
    for lineno, raw in enumerate(lines, 1):
        line = raw.rstrip("\r\n")
        if ALLOW_OVERRIDE_RE.search(line):
            findings.append((
                path,
                lineno,
                "brief sets FM_TEST_ALLOW_LOCAL_SWEEP=1; Stage 1 workers must run only touched unit tests locally and rely on exact-head CI for sweeps",
            ))
        if "sweep-lint: allow" in line:
            continue
        m = SWEEP_FLAGS.search(line)
        if m and not LIST_FLAGS.search(line):
            flag = m.group(1)
            findings.append((
                path,
                lineno,
                f"brief instructs local broad test sweep (--{flag}); name only the specific touched tests/<subject>.test.sh scripts and rely on exact-head CI for sweeps",
            ))
        w = TEST_WILDCARD.search(line)
        if w:
            findings.append((
                path,
                lineno,
                f"brief instructs wildcard test sweep ({w.group(0).strip()}); name only the specific touched tests/<subject>.test.sh scripts and rely on exact-head CI for sweeps",
            ))
        if DOCKER_SWEEP_RE.search(line):
            findings.append((
                path,
                lineno,
                "brief instructs a local Docker test/shard sweep; run only touched unit tests in Stage 1 and rely on hosted CI for Docker/shard suites",
            ))
        explicit_tests = EXPLICIT_TEST_PATH_RE.findall(line)
        if len(explicit_tests) > 8:
            findings.append((
                path,
                lineno,
                f"brief lists {len(explicit_tests)} explicit test scripts in one command; keep Stage 1 local runs to touched unit tests (<=8) and rely on exact-head CI",
            ))
    return findings


def main(argv):
    parser = argparse.ArgumentParser(description="Reject broad local test sweeps in config and briefs.")
    parser.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")))
    parser.add_argument("--brief", action="append", default=[], help="Task brief file to scan for local sweep instructions")
    args = parser.parse_args(argv)

    findings = check_no_mistakes_yaml(args.root)
    for brief in args.brief:
        findings.extend(check_brief(brief))

    for path, lineno, msg in findings:
        print(f"SWEEP_VIOLATION {path}:{lineno}: {msg}")
    print(f"SWEEP_CONFIG_LINT findings={len(findings)}")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
